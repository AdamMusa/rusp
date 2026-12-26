# Soak test: an app under steady, modest load for a long time, sampling
# every process's memory, to find what grows without bound (a leak, a cache
# or table without a limit) as opposed to what plateaus.
#
#   ruby bench/soak.rb WORKLOAD [options]
#
#   WORKLOAD  hello | page | crud | chat | jobs | files | campfire
#   --minutes M     total length (default 30)
#   --warmup M      minutes left out of the growth fit (default 5)
#   --interval S    seconds between samples (default 10)
#   --rate N        operations per second, all load threads together (default per workload)
#   --workers N     RUSP_WORKERS (default 2)
#   --port P        (default 8490; the app may also use P+1..P+5)
#   --bin PATH      the app binary (default: the example's bin/)
#   --out DIR       samples (samples.jsonl), server log and summary (default tmp/soak-WORKLOAD-<time>)
#
# Every sample records, per process of the server's tree (supervisor,
# workers, job runner): RSS (ps), phys_footprint (footprint; bench/mem.rb),
# and the latest SPINEL_GC_STATS line ("live N MB obj") the processes
# printed since the previous sample (those lines carry no PID: the highest
# and lowest of them are kept). Worker recycling is off (RUSP_RECYCLE_MB=0)
# so a worker lives the whole run. The summary fits a line to each series
# after the warm-up and reports its slope in MB per hour, with the first and
# last values: a steady slope is a suspect, a plateau is not.
#
# The load is a handful of Ruby threads paced to --rate (not CPU-bound on
# purpose; this is not a throughput benchmark, and it runs without the
# benchmark lock). Each workload exercises the paths that keep per-request,
# per-connection or per-subscription state:
#
#   hello     GET / and /json, every connection closed after 1-5 requests
#   page      the page app's HTML room and JSON messages (examples/page)
#   crud      the CRUD mix with writes: list, show, create, update, delete
#   chat      WebSocket churn: sign up, connect, subscribe to a random room,
#             speak, unsubscribe, disconnect; plus REST posts and reads
#   jobs      enqueue a job and let the runner run it (examples/ops)
#   files     multipart uploads (create a user with an avatar and photos),
#             downloads and streamed bodies (examples/files)
#   (SOAK_UNIQUE=1: hello asks for a new path or query each time, chat
#   uses a new room for each connection -- tables keyed by those must not grow)
#   campfire  reads, posting, and WebSocket clients subscribing and leaving
#             (examples/campfire on the verification seed: needs
#             CAMPFIRE_PORTS, see bench/campfire/README.md)
require "json"
require "socket"
require "net/http"
require "uri"
require "securerandom"
require "fileutils"
require "base64"
require "digest"
require "timeout"
require "optparse"
require_relative "mem"

ROOT = File.expand_path("..", __dir__)
# The seeds (bench/page/campfire.sqlite3, bench/crud/seed.sqlite3) are built
# files, not in git: this checkout's, else the main checkout's (a worktree).
def seed_file(rel)
  here = File.join(ROOT, rel)
  return here if File.exist?(here)
  common = `git -C #{ROOT.dump} rev-parse --path-format=absolute --git-common-dir 2>/dev/null`.strip
  main = File.join(File.dirname(common), rel)
  return main if !common.empty? && File.exist?(main)
  abort "#{rel} missing (build it: ruby #{File.dirname(rel)}/seed.rb)"
end

opts = { minutes: 30.0, warmup: 5.0, interval: 10.0, rate: nil, workers: 2, port: 8490, bin: nil, out: nil }
OptionParser.new do |o|
  o.on("--minutes M", Float) { |v| opts[:minutes] = v }
  o.on("--warmup M", Float) { |v| opts[:warmup] = v }
  o.on("--interval S", Float) { |v| opts[:interval] = v }
  o.on("--rate N", Float) { |v| opts[:rate] = v }
  o.on("--workers N", Integer) { |v| opts[:workers] = v }
  o.on("--port P", Integer) { |v| opts[:port] = v }
  o.on("--bin PATH") { |v| opts[:bin] = File.expand_path(v) }
  o.on("--out DIR") { |v| opts[:out] = File.expand_path(v) }
end.parse!
WORKLOAD = ARGV.shift or abort "usage: ruby bench/soak.rb WORKLOAD [options] (see the header)"
PORT = opts[:port]
OUT = opts[:out] || File.join(ROOT, "tmp", "soak-#{WORKLOAD}-#{Time.now.strftime("%Y%m%d-%H%M%S")}")
FileUtils.mkdir_p(OUT)
DATA = File.join(OUT, "data")
FileUtils.mkdir_p(DATA)

# ---- HTTP and WebSocket clients -------------------------------------------------

$soak_bad = 0 # 5xx answers and dropped connections (reported with the samples)

# Keep-alive HTTP/1.1 over one socket; reopened when the server closes it.
class Conn
  def initialize(port)
    @port = port
    @sock = nil
  end

  def close
    @sock&.close
  rescue IOError
    nil
  ensure
    @sock = nil
  end

  # [status, headers, body]
  def request(verb, path, body: nil, headers: {}, close: false)
    @sock ||= TCPSocket.new("127.0.0.1", @port)
    h = +"#{verb} #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{@port}\r\n"
    headers.each { |k, v| h << "#{k}: #{v}\r\n" }
    h << "Content-Length: #{body.bytesize}\r\n" if body
    h << "Connection: close\r\n" if close
    h << "\r\n"
    @sock.write(body ? h + body : h)
    status = @sock.gets("\r\n").to_s.split(" ")[1].to_i
    hdrs = {}
    while (l = @sock.gets("\r\n")) && l != "\r\n"
      k, v = l.chomp.split(": ", 2)
      (hdrs[k.downcase] ||= []) << v.to_s
    end
    data = +""
    if (te = hdrs["transfer-encoding"]) && te.first.include?("chunked")
      loop do
        n = @sock.gets("\r\n").to_s.to_i(16)
        if n.zero?
          @sock.gets("\r\n")
          break
        end
        data << @sock.read(n)
        @sock.read(2)
      end
    elsif (cl = hdrs["content-length"])
      data = @sock.read(cl.first.to_i).to_s
    elsif verb != "HEAD"
      data = @sock.read.to_s
      close = true
    end
    self.close if close || hdrs["connection"]&.first == "close"
    $soak_bad += 1 if status >= 500 || status.zero?
    [status, hdrs, data]
  rescue SystemCallError, IOError, NoMethodError
    self.close
    $soak_bad += 1
    [0, {}, ""]
  end
end

# RFC 6455 client (actioncable-v1-json), enough for subscribe/send/read.
class WS
  def initialize(port, path, headers = {})
    @sock = TCPSocket.new("127.0.0.1", port)
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    h = +"GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
         "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n"
    headers.each { |k, v| h << "#{k}: #{v}\r\n" }
    @sock.write(h + "\r\n")
    @status = @sock.gets("\r\n").to_s.split(" ")[1].to_i
    while (l = @sock.gets("\r\n")) && l != "\r\n"
    end
    @buf = +"".b
  end

  attr_reader :status

  def send_json(obj)
    payload = JSON.generate(obj).b
    mask = SecureRandom.random_bytes(4).bytes
    n = payload.bytesize
    f = [0x81].pack("C")
    f << (n < 126 ? [0x80 | n].pack("C") : [0x80 | 126, n].pack("Cn"))
    f << mask.pack("C*") << payload.bytes.each_with_index.map { |b, i| b ^ mask[i % 4] }.pack("C*")
    @sock.write(f)
  end

  # The next cable message that is not a ping (nil on timeout or close).
  def message(timeout = 2)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return nil if left <= 0
      f = frame(left)
      return nil if f.nil? || f[0] == 8
      next unless f[0] == 1
      m = JSON.parse(f[1]) rescue nil
      next if m.nil? || m["type"] == "ping"
      return m
    end
  end

  def frame(timeout)
    Timeout.timeout(timeout) do
      need = ->(n) { @buf << @sock.readpartial(65_536).b while @buf.bytesize < n }
      need.call(2)
      b0, b1 = @buf.byteslice(0, 2).bytes
      len = b1 & 0x7f
      hdr = 2
      if len == 126
        need.call(4)
        len = @buf.byteslice(2, 2).unpack1("n")
        hdr = 4
      elsif len == 127
        need.call(10)
        len = @buf.byteslice(2, 8).unpack1("Q>")
        hdr = 10
      end
      need.call(hdr + len)
      payload = @buf.byteslice(hdr, len)
      @buf = @buf.byteslice(hdr + len, @buf.bytesize - hdr - len) || +"".b
      [b0 & 0x0f, payload]
    end
  rescue Timeout::Error, EOFError, SystemCallError, IOError
    nil
  end

  # Reads and drops what has arrived (a client that keeps up, as a browser
  # does, without parsing every broadcast).
  def drain
    loop { @sock.read_nonblock(65_536) }
  rescue IO::WaitReadable
    nil
  rescue EOFError, SystemCallError, IOError
    nil
  end

  def close
    @sock.write([0x88, 0x80, 0, 0, 0, 0].pack("C*")) rescue nil
    @sock.close
  rescue IOError
    nil
  end
end

def multipart(fields, files)
  b = "----soak#{SecureRandom.hex(8)}"
  body = +"".b
  fields.each { |k, v| body << "--#{b}\r\nContent-Disposition: form-data; name=\"#{k}\"\r\n\r\n#{v}\r\n" }
  files.each do |k, (name, type, data)|
    body << "--#{b}\r\nContent-Disposition: form-data; name=\"#{k}\"; filename=\"#{name}\"\r\nContent-Type: #{type}\r\n\r\n".b
    body << data.b << "\r\n"
  end
  body << "--#{b}--\r\n"
  [body, "multipart/form-data; boundary=#{b}"]
end

def cookie_of(hdrs)
  (hdrs["set-cookie"] || []).map { |c| c.split(";", 2).first }.join("; ")
end

def csrf_of(html)
  html[/name="authenticity_token" value="([^"]+)"/, 1] || html[/<meta name="csrf-token" content="([^"]+)"/, 1]
end

# A tiny PNG (1x1), so uploads are real images for the variant code.
PNG = Base64.decode64("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")

# ---- workloads --------------------------------------------------------------------
# Each: binary, extra env, default rate, threads, and step(state) doing one operation.

SECRET = "s" * 64
# SOAK_UNIQUE=1: every request names something new (a path, a query, a room),
# so a table keyed by it would grow without end unless it is cleaned up.
UNIQUE = ENV["SOAK_UNIQUE"] == "1"
W = {}

W["hello"] = {
  bin: "build/soak-hello", rate: 300, threads: 8,
  build: ["bin/rusp", "build", "examples/hello/app.rb", "-o", "build/soak-hello"],
  step: lambda do |st|
    st[:c] ||= Conn.new(PORT)
    st[:left] ||= 1 + rand(5)
    st[:left] -= 1
    path = if UNIQUE then ["/users/#{SecureRandom.hex(6)}", "/json?q=#{SecureRandom.hex(8)}", "/#{SecureRandom.hex(4)}"].sample
           else rand(2).zero? ? "/" : "/json"
           end
    st[:c].request("GET", path, close: st[:left] <= 0)
    st[:left] = nil if st[:left] <= 0
  end
}

W["page"] = {
  bin: "examples/page/bin/page", rate: 300, threads: 8,
  setup: -> { { "PAGE_DB" => seed_file("bench/page/campfire.sqlite3") } },
  step: lambda do |st|
    st[:c] ||= Conn.new(PORT)
    id = 1 + rand(16)
    st[:c].request("GET", rand(2).zero? ? "/rooms/#{id}" : "/rooms/#{id}/messages.json")
  end
}

W["crud"] = {
  bin: "bench/crud-rusp/bin/crud-rusp", rate: 300, threads: 8,
  setup: lambda do
    db = File.join(DATA, "crud.sqlite3")
    FileUtils.cp(seed_file("bench/crud/seed.sqlite3"), db)
    { "CRUD_DB" => db }
  end,
  step: lambda do |st|
    st[:c] ||= Conn.new(PORT)
    st[:mine] ||= []
    r = rand(100)
    json = { "Content-Type" => "application/json" }
    if r < 60 then st[:c].request("GET", "/articles?page=#{1 + rand(10)}")
    elsif r < 85 then st[:c].request("GET", "/articles/#{1 + rand(10_000)}")
    elsif r < 95
      s, _h, b = st[:c].request("POST", "/articles", body: JSON.generate(title: "Soak #{SecureRandom.hex(6)}", body: "x" * 200, author_id: 1 + rand(100), published: true), headers: json)
      id = (JSON.parse(b)["id"] rescue nil)
      st[:mine] << id if s == 201 && id
    elsif r < 99 then st[:c].request("PATCH", "/articles/#{1 + rand(10_000)}", body: JSON.generate(title: "T #{rand(1_000_000)}"), headers: json)
    elsif (id = st[:mine].shift) then st[:c].request("DELETE", "/articles/#{id}")
    end
  end
}

W["chat"] = {
  bin: "examples/chat/bin/chat", rate: 40, threads: 6,
  setup: -> { { "DATABASE_PATH" => File.join(DATA, "chat.sqlite3") } },
  step: lambda do |st|
    st[:c] ||= Conn.new(PORT)
    unless st[:token]
      name = "s#{SecureRandom.hex(5)}"
      _s, _h, b = st[:c].request("POST", "/api/users", body: JSON.generate(email: "#{name}@example.com", name: name, password: "password123"),
                                                        headers: { "Content-Type" => "application/json" })
      st[:token] = (JSON.parse(b)["token"] rescue nil)
      return unless st[:token]
    end
    auth = { "Authorization" => "Bearer #{st[:token]}", "Content-Type" => "application/json" }
    room = UNIQUE ? "u#{SecureRandom.hex(6)}" : "r#{rand(50)}"
    if rand(4).zero?
      st[:c].request("POST", "/api/messages", body: JSON.generate(message: { room: room, body: "rest #{rand(1000)}" }), headers: auth)
      st[:c].request("GET", "/api/messages?room=#{room}", headers: auth)
      return
    end
    ws = WS.new(PORT, "/cable?token=#{URI.encode_www_form_component(st[:token])}")
    ws.message
    ident = JSON.generate(channel: "ChatChannel", room: room)
    ws.send_json(command: "subscribe", identifier: ident)
    ws.message
    ws.send_json(command: "message", identifier: ident, data: JSON.generate(action: "speak", body: "hi #{rand(1000)}"))
    ws.message(0.5)
    ws.send_json(command: "unsubscribe", identifier: ident) if rand(2).zero?
    ws.close
  rescue SystemCallError, IOError
    nil
  end
}

W["jobs"] = {
  bin: "examples/ops/bin/ops", rate: 30, threads: 2,
  setup: -> { { "DATABASE_PATH" => File.join(DATA, "ops.sqlite3") } },
  step: lambda do |st|
    st[:c] ||= Conn.new(PORT)
    st[:c].request("POST", "/ops/enqueue?mode=ok", body: "")
    st[:c].request("GET", "/notes")
  end
}

W["files"] = {
  bin: "examples/files/bin/files", rate: 15, threads: 3,
  setup: -> { { "DATABASE_PATH" => File.join(DATA, "files.sqlite3"), "RUSP_STORAGE_PATH" => File.join(DATA, "storage") } },
  step: lambda do |st|
    st[:c] ||= Conn.new(PORT)
    case rand(4)
    when 0
      _s, h, html = st[:c].request("GET", "/users/new")
      tok = csrf_of(html)
      return unless tok
      body, type = multipart({ "authenticity_token" => tok, "user[name]" => "u#{rand(1_000_000)}", "user[email]" => "u#{SecureRandom.hex(4)}@ex.com",
                               "user[password]" => "password123" },
                             { "user[avatar]" => ["a.png", "image/png", PNG], "user[photos][]" => ["p.png", "image/png", PNG * 40] })
      s, h2, = st[:c].request("POST", "/users", body: body, headers: { "Content-Type" => type, "Cookie" => cookie_of(h) })
      id = h2["location"]&.first.to_s[%r{/users/(\d+)}, 1]
      (st[:ids] ||= []) << id if s == 302 && id
      st[:ids].shift if st[:ids] && st[:ids].size > 50
    when 1 then st[:c].request("GET", "/downloads/file")
    when 2 then st[:c].request("GET", %w[/streams/chunks /streams/big /streams/export /downloads/report].sample)
    else
      # one user's page and avatar (not the index: it lists every user, so
      # its cost grows with the users this run creates)
      id = (st[:ids] || []).sample
      if id
        st[:c].request("GET", "/users/#{id}")
        st[:c].request("GET", "/users/#{id}/avatar")
      end
    end
  end
}

W["campfire"] = {
  bin: "examples/campfire/bin/campfire", rate: 40, threads: 6, campfire: true,
  step: ->(st) { CampfireLoad.step(st) }
}

wl = W[WORKLOAD] or abort "unknown workload #{WORKLOAD} (#{W.keys.join(", ")})"
BIN_PATH = opts[:bin] || File.join(ROOT, wl[:bin])
RATE = opts[:rate] || wl[:rate]
abort "#{BIN_PATH} missing (build it first)" unless File.executable?(BIN_PATH)

# ---- the server ---------------------------------------------------------------------

env = { "PORT" => PORT.to_s, "RUSP_WORKERS" => opts[:workers].to_s, "RUSP_RECYCLE_MB" => "0", "RUSP_ENV" => "production",
        "SECRET_KEY_BASE" => SECRET, "SPINEL_GC_STATS" => "1", "RUSP_LOG" => "0" }
env.merge!(wl[:env] || {})
env.merge!(wl[:setup].call) if wl[:setup]
argv = [BIN_PATH]
if wl[:campfire]
  require_relative "campfire/soak_campfire"
  env.merge!(CampfireLoad.prepare(DATA, PORT))
  argv = CampfireLoad.argv(BIN_PATH)
end
LOG = File.join(OUT, "server.log")
master = Process.spawn(env, *argv, out: LOG, err: LOG, chdir: DATA, pgroup: true)
at_exit do
  Process.kill("TERM", -master) rescue nil
  sleep 2
  Process.kill("KILL", -master) rescue nil
end
Timeout.timeout(120) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    raise "server exited (see #{LOG})" if Process.wait(master, Process::WNOHANG)
    sleep 0.2
    retry
  end
end
sleep 2
# (a port already taken by another server answers too: the server must be ours)
abort "the server exited at startup (see #{LOG}); is port #{PORT} in use?" if Process.wait(master, Process::WNOHANG)
CampfireLoad.ready(PORT) if wl[:campfire]

# ---- load -----------------------------------------------------------------------------

stop = false
FIRST_ERRORS = Hash.new(0)
ops = 0
errors = 0
lock = Mutex.new
per_thread = RATE / wl[:threads]
threads = wl[:threads].times.map do
  Thread.new do
    st = {}
    period = 1.0 / per_thread
    nxt = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    until stop
      begin
        wl[:step].call(st)
        lock.synchronize { ops += 1 }
      rescue StandardError => e
        lock.synchronize do
          errors += 1
          # the first few distinct failures, for diagnosis
          key = "#{e.class}: #{e.message}"[0, 200]
          if (FIRST_ERRORS[key] += 1) == 1 && FIRST_ERRORS.size <= 20
            File.write(File.join(OUT, "errors.txt"), "#{key}\n  #{e.backtrace&.first(3)&.join("\n  ")}\n", mode: "a")
          end
        end
        st.clear
      end
      nxt += period
      d = nxt - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      d.positive? ? sleep(d) : (nxt = Process.clock_gettime(Process::CLOCK_MONOTONIC))
    end
  end
end

# ---- samples --------------------------------------------------------------------------

def gc_lives(log, from)
  return [[], from] unless File.exist?(log)
  File.open(log, "rb") do |f|
    f.seek(from)
    data = f.read.to_s
    lives = data.scan(/\[gc\] .*?live ([\d.]+) MB obj/).flatten.map(&:to_f)
    [lives, from + data.bytesize]
  end
end

samples = File.open(File.join(OUT, "samples.jsonl"), "w")
t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
log_pos = 0
series = Hash.new { |h, k| h[k] = [] } # [pid, metric] -> [[t, v]]
gcs = []
roles = {}
last_ops = 0
end_at = t0 + opts[:minutes] * 60
loop do
  now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  t = now - t0
  pids = Mem.tree(master)
  rss = pids.to_h { |p| [p, Mem.rss_mb([p])] }
  fp = Mem.footprints(pids)
  lives, log_pos = gc_lives(LOG, log_pos)
  pids.each do |p|
    roles[p] ||= (p == master ? "supervisor" : "child")
    series[[p, "rss"]] << [t, rss[p]]
    series[[p, "fp"]] << [t, fp[p].to_f]
  end
  gcs << [t, lives.max, lives.min] unless lives.empty?
  cur = lock.synchronize { ops }
  samples.puts(JSON.generate(t: t.round(1), ops: cur, rate: ((cur - last_ops) / opts[:interval]).round(1), errors: errors, failed: $soak_bad,
                             rss: rss.transform_keys(&:to_s), fp: fp.transform_keys(&:to_s), gc_live_max: lives.max, gc_live_min: lives.min))
  samples.flush
  last_ops = cur
  break if now >= end_at
  sleep [opts[:interval] - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - now), 0.1].max
end
stop = true
threads.each { |th| th.join(5) }

# ---- summary --------------------------------------------------------------------------

# Least-squares slope of [[t, v]] in units per hour.
def slope_per_hour(pts)
  return nil if pts.size < 3
  n = pts.size.to_f
  mt = pts.sum { |p| p[0] } / n
  mv = pts.sum { |p| p[1] } / n
  den = pts.sum { |p| (p[0] - mt)**2 }
  return nil if den.zero?
  pts.sum { |p| (p[0] - mt) * (p[1] - mv) } / den * 3600
end

warm = opts[:warmup] * 60
lines = []
lines << "soak #{WORKLOAD}: #{opts[:minutes]} min (#{opts[:warmup]} min warm-up), #{RATE} ops/s target, " \
         "#{(ops / (opts[:minutes] * 60)).round(1)} ops/s done, #{errors} errors, #{$soak_bad} failed responses (5xx/dropped), " \
         "#{opts[:workers]} workers, #{BIN_PATH}"
lines << format("%-8s %-10s %10s %10s %10s %12s", "pid", "metric", "after warm", "last", "MB/hour", "")
series.keys.map(&:first).uniq.sort.each do |p|
  %w[rss fp].each do |m|
    pts = series[[p, m]].select { |pt| pt[0] >= warm }
    next if pts.size < 3
    s = slope_per_hour(pts)
    lines << format("%-8d %-10s %10.1f %10.1f %10.2f %12s", p, m == "fp" ? "footprint" : "rss", pts.first[1], pts.last[1], s.to_f,
                    p == master ? "(supervisor)" : "")
  end
end
gpts = gcs.select { |g| g[0] >= warm }
if gpts.size >= 3
  lines << format("gc live MB (highest line per sample): %.1f -> %.1f, %.2f MB/hour; lowest: %.1f -> %.1f, %.2f MB/hour",
                  gpts.first[1], gpts.last[1], slope_per_hour(gpts.map { |g| [g[0], g[1]] }).to_f,
                  gpts.first[2], gpts.last[2], slope_per_hour(gpts.map { |g| [g[0], g[2]] }).to_f)
end
File.write(File.join(OUT, "summary.txt"), lines.join("\n") + "\n")
puts lines
