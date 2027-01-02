# Live views: Rusp::Live (bench/live-rusp) against Phoenix LiveView
# (bench/live-phoenix, a rival kept out of the repository like the others:
# bench/rivals.rb). The same three views in each:
#
#   counter  a button that adds one
#   rows     1,000 table rows; each event changes one row (a loop over
#            the rows the view keeps)
#   rows-stream  the same as a stream: the event inserts the changed row again
#   form     a form validated on each change (an error appears, then goes)
#
#   dashboard  a counter beside the 1,000 rows; each event adds one to the
#            counter (change tracking leaves the rows' loop unevaluated)
#   noop     an event of the counter that changes nothing (the round trip
#            without a render: socket, parse, dispatch, reply)
#
# And a broadcast: BCAST views subscribed to one topic (/ticker); per view
# and broadcast, the bytes down and up and the server's instructions.
#
# Per view: bytes on the wire per update (the reply's WebSocket payload, and
# the event's), the server's instructions and the round trip per event
# (EVENTS sequential events over one socket; instructions of every server
# process, kernel included: bench/bin/pidstat), the join (mount) time and
# its bytes, and a reconnect (a new socket and the join); then LOADS (1, 100
# and 1,000) counters all sending events at once, joining at once and
# reconnecting at once (bench/bin/liveload, a C client: `bench/build.sh
# liveload`); then the memory per connected view with CONNS counters joined.
# Rounds are interleaved (ROUNDS, servers in turn), medians reported.
#
#   ruby bench/live_run.rb                     # both, 3 rounds
#   ROUNDS=1 EVENTS=500 CONNS=2000 ruby bench/live_run.rb -only Rusp
#
# Rusp: bench/live-rusp/bin/live-rusp (`rusp build` there) on PORT_BASE
# (8940); Phoenix: its release (`MIX_ENV=prod mix release` in
# bench/live-phoenix) on PORT_BASE+1.
require "socket"
require "json"
require "net/http"
require "uri"
require "base64"
require "securerandom"
require "timeout"
require "tmpdir"
require_relative "rivals"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
RIVALS = BenchRivals.root(ROOT)
EVENTS = (ENV["EVENTS"] || "2000").to_i
ROUNDS = (ENV["ROUNDS"] || "3").to_i
CONNS = (ENV["CONNS"] || "10000").to_i
MOUNTS = (ENV["MOUNTS"] || "15").to_i
BCAST = (ENV["BCAST"] || "100").to_i
LOADS = (ENV["LOADS"] || "1,100,1000").split(",").map(&:to_i)
LOAD_SECS = (ENV["LOAD_SECS"] || "5").to_f
LIVELOAD = File.join(ROOT, "bench/bin/liveload")
VIEWS = (ENV["VIEWS"] || "counter,rows,rows-stream,form,dashboard").split(",")
PB = (ENV["PORT_BASE"] || "8940").to_i
ONLY = (i = ARGV.index("-only")) ? ARGV[i + 1].to_s.split(",") : nil
PIDSTAT = File.join(ROOT, "bench/bin/pidstat")
begin
  Process.setrlimit(:NOFILE, [65_536, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end

def rival_dir(name)
  [File.join(ROOT, "bench", name), File.join(RIVALS, "bench", name)].find { |d| File.directory?(d) }
end

STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }

SERVERS = [
  { name: "Rusp", port: PB, cmd: [File.join(ROOT, "bench/live-rusp/bin/live-rusp")],
    env: { "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "z" * 64, "DATABASE_PATH" => "/tmp/live-rusp-bench.sqlite3" } },
  { name: "Phoenix", port: PB + 1, cmd: [File.join(rival_dir("live-phoenix").to_s, "_build/prod/rel/lp/bin/lp"), "start"],
    env: {}, boot: 3 },
].select { |s| ONLY.nil? || ONLY.include?(s[:name]) }

# ---- a minimal RFC 6455 client ----------------------------------------------
class WS
  attr_reader :sock

  def initialize(port, path, headers = {}, proto = nil)
    @sock = TCPSocket.new("127.0.0.1", port)
    @sock.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    h = +"GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
         "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nOrigin: http://127.0.0.1:#{port}\r\n"
    h << "Sec-WebSocket-Protocol: #{proto}\r\n" if proto
    headers.each { |k, v| h << "#{k}: #{v}\r\n" }
    @sock.write(h + "\r\n")
    status = @sock.gets("\r\n").to_s
    raise "websocket upgrade failed: #{status}" unless status.include?(" 101")
    nil while (l = @sock.gets("\r\n")) && l != "\r\n"
    @buf = +"".b
  end

  # Answers the payload size sent.
  def send_text(text)
    payload = text.b
    mask = SecureRandom.random_bytes(4).bytes
    n = payload.bytesize
    f = [0x81].pack("C")
    f << (n < 126 ? [0x80 | n].pack("C") : (n < 65_536 ? [0x80 | 126, n].pack("Cn") : [0x80 | 127, n].pack("CQ>")))
    f << mask.pack("C*")
    f << payload.bytes.each_with_index.map { |b, i| b ^ mask[i % 4] }.pack("C*")
    @sock.write(f)
    n
  end

  def read_text(timeout = 10)
    Timeout.timeout(timeout) do
      loop do
        need(2)
        b1 = @buf.getbyte(1)
        len = b1 & 0x7f
        hdr = 2
        if len == 126
          need(4)
          len = @buf.byteslice(2, 2).unpack1("n")
          hdr = 4
        elsif len == 127
          need(10)
          len = @buf.byteslice(2, 8).unpack1("Q>")
          hdr = 10
        end
        need(hdr + len)
        op = @buf.getbyte(0) & 0x0f
        payload = @buf.byteslice(hdr, len)
        @buf = @buf.byteslice(hdr + len, @buf.bytesize - hdr - len) || +"".b
        return payload.force_encoding("UTF-8") if op == 1
      end
    end
  end

  def need(n)
    @buf << @sock.readpartial(1 << 20).b while @buf.bytesize < n
  end

  def close
    @sock.close
  rescue IOError
    nil
  end
end

def http_get(port, path, cookie = nil)
  Net::HTTP.start("127.0.0.1", port) do |h|
    req = Net::HTTP::Get.new(path)
    req["Cookie"] = cookie if cookie
    h.request(req)
  end
end

# ---- the two clients: join a view, send events, read replies -----------------
class RuspClient
  def self.page(port, path)
    r = http_get(port, path)
    token = r.body[/rusp-token="([^"]+)"/, 1] or raise "no live view at #{path}"
    { token: token, url: "http://127.0.0.1:#{port}#{path}" }
  end

  def initialize(port, page)
    @ws = WS.new(port, "/cable", {}, "actioncable-v1-json")
    @ws.read_text # welcome
    @id = JSON.generate({ channel: "Live", n: 1 })
    @page = page
  end

  # reconnect: as rusp.js rejoins after a drop, with the statics its first
  # join got (h)
  def join(reconnect: false)
    @ws.send_text(JSON.generate({ command: "subscribe", identifier: @id }))
    j = { action: "j", t: @page[:token], u: @page[:url], s: 1 } # (s: replies as [n, data], as rusp.js asks)
    j[:h] = @page[:held] if reconnect && @page[:held]
    sent = msg(j)
    loop do
      f = @ws.read_text
      next if f.include?('"type"')
      @page[:held] ||= (JSON.parse(f)[1]["t"] || {}).keys.join(",") unless reconnect
      return [sent, f.bytesize]
    end
  end

  # (rusp.js's short form for a live view's messages: [n, data])
  def msg(data)
    @ws.send_text(JSON.generate([1, data]))
  end

  def event(name, value = nil, form: nil)
    d = { action: "e", e: name }
    v = value || form
    d[:v] = v if v && !v.empty?
    sent = msg(d)
    loop do
      f = @ws.read_text
      next if f.start_with?('{"type"')
      return [sent, f.bytesize, f]
    end
  end

  def close = @ws.close

  # bench/bin/liveload's spec of many views of `page` sending `event`.
  def self.spec(port, page, event)
    ["port #{port}", "path /cable", "header Sec-WebSocket-Protocol: actioncable-v1-json",
     "join " + JSON.generate({ command: "subscribe", identifier: JSON.generate({ channel: "Live", n: 1 }) }),
     "join " + JSON.generate([1, { action: "j", t: page[:token], u: page[:url], s: 1 }]),
     "rejoin " + JSON.generate({ command: "subscribe", identifier: JSON.generate({ channel: "Live", n: 1 }) }),
     "rejoin " + JSON.generate([1, { action: "j", t: page[:token], u: page[:url], s: 1, h: page[:held] }.compact]),
     "event " + JSON.generate([1, { action: "e", e: event }]), "end"]
  end

  # The ticker view: [bytes down, bytes up] until this view holds its next
  # count (pushed; a server that sends the broadcast itself gets it handed
  # back, as rusp.js of an earlier version did).
  def ticked
    down = 0
    up = 0
    loop do
      f = @ws.read_text
      down += f.bytesize
      next if f.start_with?('{"type"')
      j = JSON.parse(f)
      m = j.is_a?(Array) ? j[1] : j["message"]
      if m.is_a?(Hash) && m["rusp_info"]
        up += msg({ action: "i", info: m["rusp_info"] })
        next
      end
      m = m[0] if m.is_a?(Array)
      return [down, up] if m.is_a?(Hash) && m["0"]
    end
  end
end

class PhoenixClient
  def self.page(port, path)
    r = http_get(port, path)
    body = r.body
    cookie = r["set-cookie"].to_s.split(";").first
    {
      id: body[/id="(phx-[^"]+)"/, 1] || raise("no live view at #{path}"),
      session: body[/data-phx-session="([^"]+)"/, 1],
      static: body[/data-phx-static="([^"]*)"/, 1].to_s,
      csrf: body[/name="csrf-token" content="([^"]+)"/, 1],
      cookie: cookie, url: "http://127.0.0.1:#{port}#{path}",
    }
  end

  def initialize(port, page)
    @page = page
    @ws = WS.new(port, "/live/websocket?_csrf_token=#{URI.encode_www_form_component(page[:csrf])}&vsn=2.0.0", { "Cookie" => page[:cookie] })
    @ref = 0
    @topic = "lv:#{page[:id]}"
  end

  def push(event, payload)
    @ref += 1
    @ws.send_text(JSON.generate(["1", @ref.to_s, @topic, event, payload]))
  end

  def reply
    ref = @ref.to_s
    loop do
      f = @ws.read_text
      m = JSON.parse(f)
      return f if m[1] == ref && m[3] == "phx_reply"
    end
  end

  # reconnect: as phoenix.js rejoins after a drop (its mount count up)
  def join(reconnect: false)
    sent = push("phx_join", { url: @page[:url], params: { "_csrf_token" => @page[:csrf], "_mounts" => reconnect ? 1 : 0 },
                              session: @page[:session], static: @page[:static] })
    f = reply
    raise "join failed: #{f[0, 300]}" unless f.include?('"status":"ok"')
    [sent, f.bytesize]
  end

  def event(name, value = nil, form: nil)
    sent = if form
             push("event", { type: "form", event: name, value: URI.encode_www_form(form), meta: { "_target" => form.keys.first } })
           else
             push("event", { type: "click", event: name, value: value || {} })
           end
    f = reply
    [sent, f.bytesize, f]
  end

  def close = @ws.close

  # The ticker view: [bytes down, bytes up] until this view's count is
  # pushed (a "diff" message).
  def ticked
    down = 0
    loop do
      f = @ws.read_text
      down += f.bytesize
      m = JSON.parse(f)
      return [down, 0] if m[3] == "diff" && m[4].is_a?(Hash) && m[4]["0"]
    end
  end

  def self.spec(port, page, event)
    topic = "lv:#{page[:id]}"
    ["port #{port}", "path /live/websocket?_csrf_token=#{URI.encode_www_form_component(page[:csrf])}&vsn=2.0.0",
     "header Cookie: #{page[:cookie]}",
     "join " + JSON.generate(["1", "1", topic, "phx_join", { url: page[:url], params: { "_csrf_token" => page[:csrf], "_mounts" => 0 },
                                                            session: page[:session], static: page[:static] }]),
     "rejoin " + JSON.generate(["1", "1", topic, "phx_join", { url: page[:url], params: { "_csrf_token" => page[:csrf], "_mounts" => 1 },
                                                              session: page[:session], static: page[:static] }]),
     "event " + JSON.generate(["1", "2", topic, "event", { type: "click", event: event, value: {} }]), "end"]
  end
end

CLIENTS = { "Rusp" => RuspClient, "Phoenix" => PhoenixClient }

# ---- measurement ----------------------------------------------------------
def tree(pid)
  [pid] + `pgrep -P #{pid}`.split.map(&:to_i).flat_map { |k| tree(k) }
end

def instructions(pids)
  return 0 unless File.executable?(PIDSTAT)
  IO.popen([PIDSTAT, *pids.map(&:to_s)], &:read).split[1].to_i
end

def rss_kb(pids)
  `ps -o rss= -p #{pids.join(",")}`.split.map(&:to_i).sum
end

# What the processes hold privately, compressed pages included: macOS's
# phys_footprint (footprint(1)), Linux's Pss. RSS leaves out what the
# system compressed (on a loaded macOS an idle BEAM's pages, most of its
# memory) and counts the pages forked workers share once per process.
FOOTPRINT = RUBY_PLATFORM.include?("darwin") ? !`command -v footprint`.strip.empty? : File.exist?("/proc/self/smaps_rollup")
def footprint_kb(pids)
  pids.sum do |q|
    if RUBY_PLATFORM.include?("darwin")
      m = `footprint #{q} 2>/dev/null`.match(/Footprint: ([\d.]+) (KB|MB|GB)/)
      m ? (m[1].to_f * { "KB" => 1, "MB" => 1024, "GB" => 1_048_576 }[m[2]]).round : 0
    else
      File.read("/proc/#{q}/smaps_rollup")[/^Pss:\s+(\d+)/, 1].to_i
    end
  rescue StandardError
    0
  end
end

def start(s)
  argv = s[:cmd].size == 1 ? [[s[:cmd][0], s[:cmd][0]]] : s[:cmd]
  env = s[:env].merge("PORT" => s[:port].to_s)
  log = File.join(Dir.tmpdir, "live-bench-#{s[:name].downcase}.log")
  pid = Process.spawn(env, *argv, out: log, err: log, pgroup: true)
  STARTED << pid
  Timeout.timeout(60) do
    begin
      TCPSocket.new("127.0.0.1", s[:port]).close
    rescue Errno::ECONNREFUSED
      sleep 0.1
      retry
    end
  end
  sleep(s[:boot] || 1)
  pid
end

def stop(pid)
  Process.kill("-TERM", pid) rescue nil
  Timeout.timeout(10) { Process.wait(pid) } rescue (Process.kill("-KILL", pid) rescue nil)
  STARTED.delete(pid)
end

def pct(list, p)
  s = list.sort
  s[[(s.size * p).ceil - 1, 0].max]
end

def median(list)
  s = list.sort
  s[s.size / 2]
end

# One view: join, then EVENTS events -> the cell's numbers.
def cell(s, pid, view)
  klass = CLIENTS[s[:name]]
  path = { "counter" => "/counter", "rows" => "/rows", "rows-stream" => "/rows-stream", "form" => "/form", "dashboard" => "/dashboard", "noop" => "/counter" }[view]
  page = klass.page(s[:port], path)
  # the join (mount over the socket): the median of MOUNTS fresh sockets,
  # after one to warm up
  mounts = (0..MOUNTS).map do
    m = klass.new(s[:port], page)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    m.join
    t = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000
    m.close
    t
  end
  mount_ms = median(mounts.drop(1))
  # a reconnect: a new socket (connect, upgrade) and the join, as a browser
  # does after a drop
  reconnect_bytes = 0
  reconnects = (0..MOUNTS).map do
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    m = klass.new(s[:port], page)
    _, reconnect_bytes = m.join(reconnect: true)
    t = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000
    m.close
    t
  end
  reconnect_ms = median(reconnects.drop(1))
  c = klass.new(s[:port], page)
  _, mount_bytes = c.join
  # one update to measure its size: the counter adds one; a row changes;
  # the form's name goes from valid to too short (the error appears)
  ev = lambda do |i|
    case view
    when "counter", "dashboard" then c.event("inc")
    when "noop" then c.event("noop")
    when "rows", "rows-stream" then c.event("bump", { "id" => (1 + (i * 7) % 1000).to_s })
    else c.event("validate", nil, form: { "product[name]" => i.even? ? "ab" : "abcd", "product[price]" => "" })
    end
  end
  ev.call(0) # warm
  up_sent, up_bytes, = ev.call(1)
  pids = tree(pid)
  i0 = instructions(pids)
  lat = []
  EVENTS.times do |i|
    a = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ev.call(i + 2)
    lat << (Process.clock_gettime(Process::CLOCK_MONOTONIC) - a) * 1e6
  end
  i1 = instructions(tree(pid))
  c.close
  { up_bytes: up_bytes, up_sent: up_sent, mount_bytes: mount_bytes, mount_ms: mount_ms, reconnect_ms: reconnect_ms, reconnect_bytes: reconnect_bytes,
    ins: (i1 - i0) / EVENTS, p50: median(lat), p99: pct(lat, 0.99) }
end

# N counters at once (bench/bin/liveload, a C client): all join at once;
# each sends an event, waits for its reply and sends the next for LOAD_SECS;
# then all drop their sockets and reconnect at once. The server's
# instructions per event are those of the events phase.
def load(s, pid, n)
  klass = CLIENTS[s[:name]]
  page = klass.page(s[:port], "/counter")
  one = klass.new(s[:port], page) # (a first join: the statics a reconnect keeps)
  one.join
  one.close
  r = {}
  IO.popen([LIVELOAD, "-n", n.to_s, "-t", [n, 4].min.to_s, "-d", LOAD_SECS.to_s], "r+") do |io|
    io.puts klass.spec(s[:port], page, "inc")
    io.flush
    parse = ->(line) { line.to_s.split[1..].to_h { |kv| k, v = kv.split("="); [k.to_sym, v.to_f] } }
    j = parse.(io.gets)
    i0 = instructions(tree(pid))
    io.puts "go"
    io.flush
    e = parse.(io.gets)
    i1 = instructions(tree(pid))
    io.puts "go"
    io.flush
    rc = parse.(io.gets)
    r = { join_wall: j[:wall_ms], join_p50: j[:p50_us], join_p99: j[:p99_us], p50: e[:p50_us], p99: e[:p99_us],
          per_sec: e[:per_sec], ins: e[:n] > 0 ? ((i1 - i0) / e[:n]).round : 0,
          rc_wall: rc[:wall_ms], rc_p50: rc[:p50_us], rc_p99: rc[:p99_us] }
  end
  sleep 1 # (the server lets the dropped views go)
  r
end

# BCAST ticker views and one more that broadcasts: per view and broadcast,
# the bytes down and up and the server's instructions.
def broadcast(s, pid)
  klass = CLIENTS[s[:name]]
  page = klass.page(s[:port], "/ticker")
  views = (0...BCAST).map do
    c = klass.new(s[:port], page)
    c.join
    c
  end
  b = klass.new(s[:port], page)
  b.join
  round = lambda do
    b.event("bump") # (its reply; its own count comes as every view's does)
    b.ticked
    views.map(&:ticked)
  end
  3.times { round.call }
  n = [EVENTS / 20, 20].max
  i0 = instructions(tree(pid))
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  got = (0...n).map { round.call }
  t = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  i1 = instructions(tree(pid))
  views.each(&:close)
  b.close
  per = got.flatten(1)
  { down: per.sum { |x| x[0] }.fdiv(per.size).round, up: per.sum { |x| x[1] }.fdiv(per.size).round,
    ins: (i1 - i0) / (n * (BCAST + 1)), ms: t * 1000 / n }
end

# The server's memory once it has settled: a fresh VM gives back what its
# boot used over several seconds (the BEAM: from 150 MB to 13 MB in ten).
def settled_rss(pid)
  last = rss_kb(tree(pid))
  20.times do |i|
    sleep 1
    now = rss_kb(tree(pid))
    return now if i >= 2 && (now - last).abs * 50 <= last
    last = now
  end
  last
end

# CONNS counters joined at once -> server memory per connected view, cold
# (from the settled server before the first connection to CONNS, every
# worker the connections woke included) and as the growth from CONNS/2 to
# CONNS connections (what a server allocates once, per worker or pool, on
# its first connections left out).
def memory(s, pid)
  klass = CLIENTS[s[:name]]
  page = klass.page(s[:port], "/counter")
  base = settled_rss(pid)
  fbase = FOOTPRINT ? footprint_kb(tree(pid)) : 0
  conns = []
  half = CONNS / 2
  half.times do
    c = klass.new(s[:port], page)
    c.join
    conns << c
  end
  sleep 2
  mid = rss_kb(tree(pid))
  fmid = FOOTPRINT ? footprint_kb(tree(pid)) : 0
  (CONNS - half).times do
    c = klass.new(s[:port], page)
    c.join
    conns << c
  end
  sleep 2
  full = rss_kb(tree(pid))
  ffull = FOOTPRINT ? footprint_kb(tree(pid)) : 0
  conns.each(&:close)
  { growth: ((full - mid) * 1024.0 / (CONNS - half)).round, cold: ((full - base) * 1024.0 / CONNS).round,
    fgrowth: ((ffull - fmid) * 1024.0 / (CONNS - half)).round, fcold: ((ffull - fbase) * 1024.0 / CONNS).round }
end

results = Hash.new { |h, k| h[k] = Hash.new { |h2, k2| h2[k2] = [] } }
ROUNDS.times do |r|
  order = SERVERS.rotate(r)
  order.each do |s|
    pid = start(s)
    VIEWS.each do |view|
      results[[s[:name], view]][:runs] << cell(s, pid, view)
    end
    results[[s[:name], "broadcast"]][:runs] << broadcast(s, pid) if BCAST > 0
    LOADS.each { |n| results[[s[:name], "load#{n}"]][:runs] << load(s, pid, n) } if File.executable?(LIVELOAD)
    stop(pid)
    if CONNS > 0
      # on a fresh server: memory the views above freed would be reused
      pid = start(s)
      results[[s[:name], "memory"]][:runs] << memory(s, pid)
      stop(pid)
    end
    $stderr.puts "round #{r + 1}: #{s[:name]} done"
  end
end

def med(runs, key)
  median(runs.map { |x| x[key] })
end

out = +"| View | Server | update bytes (reply) | event bytes | mount bytes | join ms | reconnect bytes | reconnect ms | instructions/event | p50 µs | p99 µs |\n"
out << "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n"
VIEWS.each do |view|
  SERVERS.each do |s|
    runs = results[[s[:name], view]][:runs]
    next if runs.empty?
    out << "| #{view} | #{s[:name]} | #{med(runs, :up_bytes)} | #{med(runs, :up_sent)} | #{med(runs, :mount_bytes)} | " \
           "#{format("%.2f", med(runs, :mount_ms))} | #{med(runs, :reconnect_bytes)} | #{format("%.2f", med(runs, :reconnect_ms))} | #{med(runs, :ins)} | #{med(runs, :p50).round} | #{med(runs, :p99).round} |\n"
  end
end
unless LOADS.empty? || !File.executable?(LIVELOAD)
  out << "\n| Counters connected, all sending | Server | event p50 µs | p99 µs | events/s | instructions/event | join all: wall ms | join p50 µs | p99 µs | reconnect all: wall ms | reconnect p50 µs | p99 µs |\n"
  out << "|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n"
  LOADS.each do |n|
    SERVERS.each do |s|
      runs = results[[s[:name], "load#{n}"]][:runs]
      next if runs.empty?
      out << "| #{n} | #{s[:name]} | #{med(runs, :p50).round} | #{med(runs, :p99).round} | #{med(runs, :per_sec).round} | #{med(runs, :ins)} | " \
             "#{format("%.1f", med(runs, :join_wall))} | #{med(runs, :join_p50).round} | #{med(runs, :join_p99).round} | " \
             "#{format("%.1f", med(runs, :rc_wall))} | #{med(runs, :rc_p50).round} | #{med(runs, :rc_p99).round} |\n"
    end
  end
end
if BCAST > 0
  out << "\n| Broadcast to #{BCAST} views | bytes down per view | bytes up per view | instructions per view | ms per broadcast |\n|---|---:|---:|---:|---:|\n"
  SERVERS.each do |s|
    bc = results[[s[:name], "broadcast"]][:runs]
    out << "| #{s[:name]} | #{med(bc, :down)} | #{med(bc, :up)} | #{med(bc, :ins)} | #{format("%.2f", med(bc, :ms))} |\n" unless bc.empty?
  end
end
if CONNS > 0
  out << "\n| Server | memory per view, cold (0 to #{CONNS} counters): footprint | RSS | growth (#{CONNS / 2} to #{CONNS}): footprint | RSS |\n|---|---:|---:|---:|---:|\n"
  SERVERS.each do |s|
    runs = results[[s[:name], "memory"]][:runs]
    out << "| #{s[:name]} | #{med(runs, :fcold)} | #{med(runs, :cold)} | #{med(runs, :fgrowth)} | #{med(runs, :growth)} |\n" unless runs.empty?
  end
end
puts out
