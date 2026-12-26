# CRUD benchmark (see bench/crud/SPEC.md): every server implements the
# same JSON API over the same SQLite file (reads and writes). Validates
# each server with a scripted request sequence against a reference model,
# then times it with bench/crudload (a 60/25/10/4/1 index/show/create/
# update/delete mix). Every server starts from a fresh copy of the seed.
# Writes bench/crud_results.md.
#
#   bench/lock.sh run ruby bench/crud_run.rb            # full run
#   DUR=2 bench/lock.sh run ruby bench/crud_run.rb      # shorter
#   ruby bench/crud_run.rb -validate-only               # correctness only (no lock needed)
#   ruby bench/crud_run.rb -only C,Go                   # subset (substring match on the name)
#   PORT_BASE=10620 ...                                  # the servers on 10620.. instead of 8700..
#   JSONL=/tmp/rows.jsonl ...                            # also one JSON row per server (bench/jsonl.rb)
#
# Requires CRuby with the sqlite3 gem, the seed (ruby bench/crud/seed.rb, or
# bench/build.sh crud-db) and the servers built (bench/build.sh; the Rusp
# app: see docs/benchmarks.md). A server whose binary is missing is skipped;
# one whose responses differ is reported INVALID and not timed.
require "socket"
require "timeout"
require "sqlite3"
require "json"
require "fileutils"
require_relative "mem"
require_relative "jsonl"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
require_relative "rivals"
RIVALS = BenchRivals.root(ROOT) # competitor servers live in the main checkout (bench/rivals.rb)
BIN = File.join(ROOT, "bench/bin")
SEED = ENV["CRUD_SEED"] || File.join(ROOT, "bench/crud/seed.sqlite3")
DUR = (ENV["DUR"] || "5").to_i
# RSS and footprint are read again AFTER s after the load (AFTER=0 skips).
AFTER = (ENV["AFTER"] || "15").to_f
CONNS = (ENV["CONNS"] || "64").to_i
VALIDATE_ONLY = ARGV.include?("-validate-only")
ONLY = (i = ARGV.index("-only")) ? ARGV[i + 1].to_s.split(",") : nil
require_relative "bench_lock" unless VALIDATE_ONLY

STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }

LOCAL_BUN = File.join(RIVALS, "bench/bun-runtime/node_modules/.bin/bun")
BUN = File.executable?(LOCAL_BUN) ? LOCAL_BUN : "bun"
NCPU = `sysctl -n hw.ncpu 2>/dev/null`.strip.then { |s| s.empty? ? `nproc`.strip : s }.to_i

RUSP_BIN = ENV["RUSP_CRUD_BIN"] || File.join(ROOT, "build/crud")
PHOENIX_REL = File.join(RIVALS, "bench/crud-phoenix/_build/prod/rel/crud/bin/crud")
# The BEAM's RSS peaks while it boots and falls ~10 s later: idle RSS is taken after PHOENIX_SETTLE s (default 15).
PHOENIX_SETTLE = (ENV["PHOENIX_SETTLE"] || "15").to_f
SERVERS = [
  { name: "Rusp (Spinel)", port: 8700, cmd: [RUSP_BIN] },
  { name: "C (kqueue/epoll + sqlite3, hand-written)", port: 8701, cmd: [File.join(BIN, "crud-c")] },
  { name: "Go (net/http + go-sqlite3)", port: 8702, cmd: [File.join(BIN, "crud-go")] },
  { name: "Rust (axum + rusqlite)", port: 8703, cmd: [File.join(BIN, "crud-rust")] },
  { name: "Bun (Bun.serve + bun:sqlite, 1 process)", port: 8704, cmd: [BUN, File.join(RIVALS, "bench/crud-bun/server.js")] },
  { name: "Phoenix (Bandit + Ecto/ecto_sqlite3)", port: 8705, cmd: [PHOENIX_REL, "start"], settle: PHOENIX_SETTLE },
].each_with_index do |s, i|
  s[:port] = ENV["PORT_BASE"].to_i + i unless ENV["PORT_BASE"].to_s.empty?
  s[:db] = File.join(ROOT, "bench/crud/work-#{s[:port]}.sqlite3")
  s[:env] = { "PORT" => s[:port].to_s, "CRUD_DB" => s[:db], "BUN_BIN" => BUN, "RELEASE_DISTRIBUTION" => "none" }
end

# ---------------------------------------------------------------------------
# Reference model: the executable form of bench/crud/SPEC.md.

MARK = "\x00NOW\x00".b # a timestamp the server sets (matched by format and clock)
Article = Struct.new(:id, :title, :body, :author_id, :published, :created_at, :updated_at)

def js(s) = '"' + s.gsub(/["\\\u0000-\u001f]/) { |c| { '"' => '\\"', "\\" => "\\\\", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\b" => "\\b", "\f" => "\\f" }[c] || format("\\u%04x", c.ord) } + '"'

abort "bench: #{SEED} missing; run ruby bench/crud/seed.rb (or bench/build.sh crud-db)" unless File.exist?(SEED)

class Model
  attr_reader :arts, :authors

  def initialize(path)
    db = SQLite3::Database.new(path, readonly: true)
    @authors = db.execute("SELECT id, name FROM authors").to_h
    @arts = {}
    db.execute("SELECT id, title, body, author_id, published, created_at, updated_at FROM articles").each do |r|
      @arts[r[0]] = Article.new(r[0], r[1], r[2], r[3], r[4] == 1, r[5], r[6])
    end
    @next_id = db.execute("SELECT seq FROM sqlite_sequence WHERE name = 'articles'").first&.first.to_i + 1
    db.close
  end

  def ts(v) = v == :pending ? MARK : js(v).b

  def json(a)
    (+"{\"id\":#{a.id},\"title\":#{js(a.title)},\"body\":#{a.body.nil? ? "null" : js(a.body)},\"author_id\":#{a.author_id}," \
      "\"published\":#{a.published},\"created_at\":").b << ts(a.created_at) << ",\"updated_at\":".b << ts(a.updated_at) <<
      ",\"author\":{\"id\":#{a.author_id},\"name\":#{js(@authors[a.author_id])}}}".b
  end

  def index(page)
    list = @arts.keys.sort.reverse.drop((page - 1) * 20).first(20)
    "[".b + list.map { |id| json(@arts[id]) }.join(",".b) + "]".b
  end

  def errors(a)
    e = []
    e << "\"author\":[\"must exist\"]" unless a.author_id.is_a?(Integer) && @authors.key?(a.author_id)
    if a.title.nil? || a.title.match?(/\A[ \t\n\r\f\v]*\z/)
      e << "\"title\":[\"can't be blank\"]"
    elsif a.title.each_char.count > 200
      e << "\"title\":[\"is too long (maximum is 200 characters)\"]"
    end
    e.empty? ? nil : "{\"errors\":{#{e.join(",")}}}".b
  end

  # Each returns [status, expected body or nil (not checked), on_match(captured timestamps)].
  def show(id)
    a = @arts[id]
    a ? [200, json(a), nil] : [404, nil, nil]
  end

  def create(attrs)
    a = Article.new(nil, attrs["title"], attrs["body"], attrs["author_id"], attrs.key?("published") ? attrs["published"] : false, :pending, :pending)
    if (e = errors(a))
      return [422, e, nil]
    end
    a.id = @next_id
    @next_id += 1
    @arts[a.id] = a
    [201, json(a), ->(caps) {
      raise "created_at #{caps[0]} != updated_at #{caps[1]}" if caps[0] != caps[1]
      a.created_at, a.updated_at = caps
    }]
  end

  def update(id, attrs)
    old = @arts[id]
    return [404, nil, nil] unless old
    a = old.dup
    attrs.each { |k, v| a[k.to_sym] = v if %w[title body author_id published].include?(k) }
    if (e = errors(a))
      return [422, e, nil]
    end
    a.updated_at = :pending
    @arts[id] = a
    [200, json(a), ->(caps) { a.updated_at = caps[0] }]
  end

  def destroy(id)
    @arts.delete(id) ? [204, "".b, nil] : [404, nil, nil]
  end
end

T200 = ("é" * 100) + ("🔥" * 99) + "x" # 200 characters, 597 bytes, 299 UTF-16 units
T201 = T200 + "!"

# The validation script: [description, method, path, request body (String), expected (computed by the model)].
def script(m)
  by_author = ->(aid) { m.arts.values.find { |a| a.author_id == aid }.id }
  post = ->(attrs) { ["POST", "/articles", JSON.generate({ "article" => attrs }), -> { m.create(attrs) }] }
  patch = ->(id, attrs) { ["PATCH", "/articles/#{id}", JSON.generate({ "article" => attrs }), -> { m.update(id, attrs) }] }
  get = ->(id) { ["GET", "/articles/#{id}", nil, -> { m.show(id) }] }
  page = ->(n) { ["GET", n ? "/articles?page=#{n}" : "/articles", nil, -> { [200, m.index(n || 1), nil] }] }
  raw = '{"article":{"title":"caf\u00e9 \ud83d\udd25 \u0041\/","author_id":17,"extra":"ignored","id":5}}'
  [
    ["index, page 1", *page.(nil)],
    ["index, page 2", *page.(2)],
    ["index, last page", *page.(500)],
    ["index, past the end", *page.(501)],
    ["show", *get.(1)],
    ["show, escapes", *get.(7)],
    ["show, NULL body", *get.(50)],
    ["show, author 17", *get.(by_author.(17))],
    ["show, author 3", *get.(by_author.(3))],
    ["show, missing id", *get.(99_999)],
    ["show, non-numeric id", "GET", "/articles/abc", nil, -> { [404, nil, nil] }],
    ["create", *post.({ "title" => "Hello \"CRUD\" <World> & friends", "body" => "Line one\nLine two\t\\ done / slash", "author_id" => 3, "published" => true })],
    ["show the created article", *get.(10_001)],
    ["index after create", *page.(nil)],
    ["create, \\u escapes, defaults, unknown keys", "POST", "/articles", raw, -> { m.create(JSON.parse(raw)["article"].slice("title", "author_id")) }],
    ["create, empty title", *post.({ "title" => "", "author_id" => 1 })],
    ["create, whitespace title", *post.({ "title" => "  \t ", "author_id" => 1 })],
    ["create, no title, missing author", *post.({ "body" => "no title", "author_id" => 9999 })],
    ["create, no author", *post.({ "title" => "No author" })],
    ["create, 201-character title", *post.({ "title" => T201, "author_id" => 1 })],
    ["create, 200-character title, empty body", *post.({ "title" => T200, "author_id" => 50, "published" => false, "body" => "" })],
    ["update", *patch.(10_001, { "title" => "Updated & <escaped>", "published" => false })],
    ["show the updated article", *get.(10_001)],
    ["update, blank title", *patch.(5, { "title" => "" })],
    ["update, missing author", *patch.(5, { "author_id" => 777 })],
    ["update, null author", *patch.(5, { "author_id" => nil })],
    ["update, new body and author", *patch.(5, { "body" => "New body: <p>\"x\" & y</p>", "author_id" => 42 })],
    ["update, missing id", *patch.(99_999, { "title" => "x" })],
    ["delete", "DELETE", "/articles/10001", nil, -> { m.destroy(10_001) }],
    ["show the deleted article", *get.(10_001)],
    ["delete again", "DELETE", "/articles/10001", nil, -> { m.destroy(10_001) }],
    ["create after delete (id not reused)", *post.({ "title" => "After delete", "author_id" => 2, "body" => "x" })],
    ["index at the end", *page.(nil)],
    ["index page 2 at the end", *page.(2)],
  ]
end

# ---------------------------------------------------------------------------
# Validation over a raw socket.

def http_request(method, path, body)
  s = +"#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nUser-Agent: crud_run\r\nAccept: application/json\r\n"
  s << "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" if body
  s << "\r\n"
  s = s.b
  s << body.b if body
  s
end

def read_response(sock)
  head = +""
  head << sock.readpartial(1) until head.end_with?("\r\n\r\n")
  status = head[/\AHTTP\/1\.1 (\d{3})/, 1].to_i
  headers = head.split("\r\n")[1..].to_h { |l| k, v = l.split(":", 2); [k.downcase, v.to_s.strip] }
  raise "chunked response (status #{status})" if headers["transfer-encoding"]
  len = headers["content-length"]
  len = "0" if len.nil? && (status == 204 || status == 304)
  raise "no Content-Length (status #{status})" unless len
  body = (+"").b
  body << sock.readpartial(len.to_i - body.bytesize) while body.bytesize < len.to_i
  [status, headers, body]
end

def diff_at(got, want)
  i = (0...[got.bytesize, want.bytesize].min).find { |k| got.getbyte(k) != want.getbyte(k) } || [got.bytesize, want.bytesize].min
  ctx = ->(s) { s.byteslice([i - 50, 0].max, 120).inspect }
  "differs at byte #{i} (got #{got.bytesize} bytes, want #{want.bytesize})\n      got:  #{ctx.(got)}\n      want: #{ctx.(want)}"
end

TS = /\A"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d"\z/n

# Matches got against want, where each MARK in want stands for a quoted
# timestamp (21 bytes). Returns [captures, nil] or [nil, explanation].
def match_body(got, want)
  parts = want.split(MARK, -1)
  pos = 0
  caps = []
  filled = (+"").b
  ok = true
  parts.each_with_index do |p, k|
    if k > 0
      t = got.byteslice(pos, 21).to_s
      if t.match?(TS)
        caps << t[1, 19]
        filled << t
        pos += 21
      else
        filled << '"YYYY-MM-DD HH:MM:SS"'
        ok = false
      end
    end
    filled << p
    ok = false unless got.byteslice(pos, p.bytesize) == p
    pos += p.bytesize
  end
  ok &&= pos == got.bytesize
  ok ? [caps, nil] : [nil, diff_at(got, filled)]
end

def validate(port)
  m = Model.new(SEED)
  warnings = []
  steps = script(m)
  Timeout.timeout(30) do
    s = TCPSocket.new("127.0.0.1", port)
    steps.each_with_index do |(desc, method, path, body, expect), n|
      t0 = Time.now.utc
      s.write(http_request(method, path, body))
      status, headers, got = read_response(s)
      t1 = Time.now.utc
      want_status, want, on_match = expect.call
      where = "step #{n + 1} (#{desc}): #{method} #{path}#{body ? " #{body[0, 100]}" : ""}"
      return [["#{where}: status #{status}, want #{want_status}#{status >= 400 || want_status >= 400 ? " (body #{got[0, 200].inspect})" : ""}"], warnings] if status != want_status
      if want
        caps, why = match_body(got, want)
        return [["#{where}: body #{why}"], warnings] unless caps
        caps.each do |c|
          t = Time.utc(*c.scan(/\d+/).map(&:to_i))
          unless t >= Time.at(t0.to_i - 2).utc && t <= Time.at(t1.to_i + 3).utc
            return [["#{where}: timestamp #{c} is not the current UTC time (request sent at #{t0.strftime("%F %T")})"], warnings]
          end
        end
        begin
          on_match&.call(caps)
        rescue => e
          return [["#{where}: #{e.message}"], warnings]
        end
      end
      if status != 204 && status != 404
        unless headers["content-type"].to_s.start_with?("application/json")
          return [["#{where}: Content-Type #{headers["content-type"].inspect}, want application/json"], warnings]
        end
        %w[server date].each { |k| warnings << "no #{k} header (#{method} #{path})" unless headers[k] }
      end
      if headers["connection"].to_s.downcase.include?("close")
        return [["#{where}: server closed the keep-alive connection (Connection: close)"], warnings]
      end
    end
    # Pipelined reads on the same connection.
    pipe = [5, "?page=3", 10_001, 10_004].map { |x| x.is_a?(Integer) ? ["/articles/#{x}", m.show(x)] : ["/articles#{x}", [200, m.index(3), nil]] }
    s.write(pipe.map { |path, _| http_request("GET", path, nil) }.join)
    pipe.each_with_index do |(path, (want_status, want, _)), k|
      status, _, got = read_response(s)
      return [["pipelined ##{k + 1} GET #{path}: status #{status}, want #{want_status}"], warnings] if status != want_status
      if want && got != want
        return [["pipelined ##{k + 1} GET #{path}: #{diff_at(got, want)}"], warnings]
      end
    end
    s.close
  end
  [[], warnings.uniq]
rescue => e
  [["#{e.class}: #{e.message} #{e.backtrace.first(3).join(" ")}"], []]
end

# ---------------------------------------------------------------------------

def tree(pid)
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  [pid] + kids.flat_map { |k| tree(k) }
end

def cpu_seconds(pids)
  `ps -o time= -p #{pids.join(",")} 2>/dev/null`.split.sum do |t|
    t.split(":").map(&:to_f).reverse.each_with_index.sum { |v, i| v * (60**i) }
  end
end

def rss_mb(pids) = `ps -o rss= -p #{pids.join(",")} 2>/dev/null`.split.sum(&:to_i) / 1024.0

def port_free?(port)
  TCPSocket.new("127.0.0.1", port).close
  false
rescue Errno::ECONNREFUSED
  true
end

def reset_db(s)
  [s[:db], "#{s[:db]}-wal", "#{s[:db]}-shm", "#{s[:db]}-journal"].each { |f| File.delete(f) if File.exist?(f) }
  FileUtils.cp(SEED, s[:db])
end

def start(s)
  abort "port #{s[:port]} is busy; stop whatever is on it first" unless port_free?(s[:port])
  argv = s[:cmd].size == 1 ? [[s[:cmd][0], s[:cmd][0]]] : s[:cmd] # argv form: no shell
  # Startup: spawn to the first HTTP response, warm, polled every 0.2 ms (Mem.start_server).
  pid, ms = Mem.start_server(s[:env], argv, s[:port], { out: File::NULL, err: ENV["VERBOSE"] ? $stderr : File::NULL, pgroup: true }, timeout: 30)
  STARTED << pid
  [pid, ms]
end

def stop(pid)
  Process.kill("-TERM", pid) rescue nil
  begin
    Timeout.timeout(10) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("-KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  rescue Errno::ECHILD
  end
  # Whatever else is left in the group (an Erlang VM's helpers, a Rusp worker).
  Process.kill("-KILL", pid) rescue nil
  STARTED.delete(pid)
end

def article_count(path)
  db = SQLite3::Database.new(path, readonly: true)
  n = db.execute("SELECT count(*) FROM articles").first.first
  db.close
  n
end

servers = SERVERS.select { |s| ONLY.nil? || ONLY.any? { |o| s[:name].include?(o) } }
LOAD_BEFORE = `sysctl -n vm.loadavg 2>/dev/null`.strip
results = {}
servers.each do |s|
  exe = s[:cmd][0]
  unless exe == BUN ? (File.executable?(BUN) || system("command -v bun >/dev/null")) : File.executable?(exe)
    results[s[:name]] = { status: "not built (#{exe})" }
    $stderr.puts "#{s[:name]}: not built, skipped"
    next
  end
  reset_db(s)
  pid, startup_ms = start(s)
  problems, warnings = validate(s[:port])
  stop(pid)
  warnings.each { |w| $stderr.puts "  warning: #{s[:name]}: #{w}" }
  if problems.any?
    $stderr.puts "#{s[:name]}: INVALID"
    problems.each { |p| $stderr.puts "  #{p}" }
    results[s[:name]] = { status: "INVALID", problems: problems }
    BenchJSONL.emit("crud", server: s[:name], invalid: problems.first.to_s.lines.first.to_s.strip[0, 160]) unless VALIDATE_ONLY
    next
  end
  $stderr.puts "#{s[:name]}: valid (#{script(Model.new(SEED)).size} scripted requests + 4 pipelined)"
  r = results[s[:name]] = { status: "valid", startup_ms: startup_ms }
  next if VALIDATE_ONLY

  sleep 0.5
  reset_db(s)
  pid, r[:startup_ms] = start(s)
  # (s[:settle]: a VM whose RSS is still falling after boot is measured once it has settled.)
  sleep(s[:settle] || 1)
  r[:idle_rss] = rss_mb(tree(pid))
  r[:idle_fp] = Mem.footprint_mb(tree(pid))
  c0 = Mem.cpu_total(pid)[0]
  stop_peak = Mem.peak(pid)
  out = IO.popen([File.join(BIN, "crudload"), "-addr", "127.0.0.1:#{s[:port]}", "-c", CONNS.to_s, "-d", "#{DUR}s", "-w", "1s"],
                 err: [:child, :out], &:read).force_encoding("UTF-8")
  c1 = Mem.cpu_total(pid)[0]
  r[:busy_rss] = rss_mb(tree(pid))
  r[:busy_fp] = Mem.footprint_mb(tree(pid))
  r[:peak_rss], r[:peak_fp] = stop_peak.call
  if AFTER > 0
    sleep AFTER
    r[:after_rss] = rss_mb(tree(pid))
    r[:after_fp] = Mem.footprint_mb(tree(pid))
  end
  stop(pid)
  m = out.match(/requests=(\d+) errors=(\d+) rps=(\d+) p50=(\S+) p99=(\S+) max=(\S+) wp50=(\S+) wp99=(\S+) created=(\d+) deleted=(\d+)/)
  raise "crudload failed for #{s[:name]}: #{out}" unless m
  r.merge!(requests: m[1].to_i, errors: m[2].to_i, rps: m[3].to_i, p50: m[4], p99: m[5], wp50: m[7], wp99: m[8],
           created: m[9].to_i, deleted: m[10].to_i)
  r[:first_error] = out[/first error: (.*)/, 1]
  # CPU includes the 1 s warm-up; scale requests to match.
  r[:us] = (c1 - c0) * 1e6 / (r[:requests] * (DUR + 1.0) / DUR)
  want = 10_000 + r[:created] - r[:deleted]
  r[:count] = article_count(s[:db])
  r[:count_ok] = r[:count] == want
  BenchJSONL.emit("crud", server: s[:name], conns: CONNS, rps: r[:rps], errors: r[:errors], p50: r[:p50], p99: r[:p99],
                          wp99: r[:wp99], us_req: r[:us].round(3), count_ok: r[:count_ok], startup_ms: r[:startup_ms],
                          idle_rss: r[:idle_rss].round(2), idle_fp: r[:idle_fp].round(2), peak_rss: r[:peak_rss].round(2),
                          peak_fp: r[:peak_fp].round(2), after_rss: r[:after_rss]&.round(2), after_fp: r[:after_fp]&.round(2))
  $stderr.puts format("%-42s %8d req/s  p50=%-10s p99=%-10s writes p99=%-10s %7.1f µs CPU/req  errors=%d  articles %d (want %d)%s",
                      s[:name], r[:rps], r[:p50], r[:p99], r[:wp99], r[:us], r[:errors], r[:count], want,
                      r[:first_error] ? "\n  first error: #{r[:first_error]}" : "")
  sleep 0.5
end

invalid = results.select { |_, r| r[:status] == "INVALID" }
if VALIDATE_ONLY
  results.each { |n, r| puts format("%-42s %s", n, r[:status]) }
  exit(invalid.empty? ? 0 : 1)
end

fmt = ->(n) { n.to_s.reverse.scan(/\d{1,3}/).join(",").reverse }
cpu = `sysctl -n machdep.cpu.brand_string 2>/dev/null`.strip
timed = servers.select { |s| results.dig(s[:name], :status) == "valid" }
OUT = ENV["RESULTS"] || File.join(ROOT, "bench/crud_results.md")
File.open(OUT, "w") do |f|
  f.puts "# CRUD benchmark results"
  f.puts
  f.puts "#{cpu}, #{NCPU} cores. JSON API over SQLite (bench/crud/SPEC.md): 60% `GET /articles?page=N` (20 articles + authors), " \
         "25% `GET /articles/:id`, 10% `POST /articles`, 4% `PATCH /articles/:id`, 1% `DELETE /articles/:id`, all writing to one " \
         "WAL-mode SQLite file (a fresh copy of the seed per server). Load generator `bench/crudload` on the same machine, " \
         "#{CONNS} keep-alive connections, one request in flight each, #{DUR}s after a 1s warm-up. Every server passed the " \
         "scripted validation first. Generated #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}; load average #{LOAD_BEFORE} at the start, " \
         "#{`sysctl -n vm.loadavg 2>/dev/null`.strip} at the end."
  f.puts
  f.puts "Startup: spawn to the first HTTP response, the second start of the binary (the first, untimed, pays macOS's " \
         "code-signature check), polled every 0.2 ms. \"#{AFTER.round} s later\": #{AFTER.round} s after the load."
  f.puts
  f.puts "| Server | req/s | p50 | p99 | writes p50 | writes p99 | µs CPU/req | RSS idle | RSS after load | RSS #{AFTER.round} s later | Footprint idle | Footprint after load | Footprint #{AFTER.round} s later | Startup | Errors |"
  f.puts "|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|"
  later = ->(v) { v ? format("%.1f MB", v) : "-" }
  timed.each do |s|
    r = results[s[:name]]
    f.puts format("| %s | %s | %s | %s | %s | %s | %.1f | %.1f MB | %.1f MB | %s | %.1f MB | %.1f MB | %s | %.1f ms | %d%s |", s[:name], fmt.(r[:rps]), r[:p50], r[:p99],
                  r[:wp50], r[:wp99], r[:us], r[:idle_rss], r[:busy_rss], later.(r[:after_rss]), r[:idle_fp], r[:busy_fp], later.(r[:after_fp]),
                  r[:startup_ms], r[:errors], r[:count_ok] ? "" : " (article count off)")
  end
  other = results.reject { |_, r| r[:status] == "valid" }
  if other.any?
    f.puts
    f.puts "## Not ranked"
    f.puts
    other.each { |n, r| f.puts "* #{n}: #{r[:status]}#{r[:problems] ? " — " + r[:problems].first(3).join("; ") : ""}" }
  end
  bad = timed.reject { |s| results[s[:name]][:count_ok] }
  f.puts
  f.puts "Article count after the run matched creates − deletes for every server." if bad.empty?
  bad.each { |s| r = results[s[:name]]; f.puts "* #{s[:name]}: #{r[:count]} articles after the run, want #{10_000 + r[:created] - r[:deleted]}." }
end
puts File.read(OUT)
exit(invalid.empty? ? 0 : 1)
