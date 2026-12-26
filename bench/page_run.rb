# Room page benchmark (see bench/page/SPEC.md): every server renders the
# same Campfire-style page from the same SQLite file. Validates each
# server's output byte for byte against a reference rendering, then times
# the valid ones with bench/loadgen. Writes bench/page_results.md.
#
#   bench/lock.sh run ruby bench/page_run.rb            # full run
#   DUR=2 bench/lock.sh run ruby bench/page_run.rb      # shorter
#   ruby bench/page_run.rb -validate-only               # correctness only (no lock needed)
#   ruby bench/page_run.rb -only C,Go                   # subset (substring match on the name)
#   ruby bench/page_run.rb -write-expected              # golden files in bench/page/expected/
#   PORT_BASE=10610 ...                                  # the servers on 10610.. instead of 8600..
#   JSONL=/tmp/rows.jsonl ...                            # also one JSON row per cell (bench/jsonl.rb)
#
# The same page against a PostgreSQL or MySQL server (the database loaded
# by bench/page/load_server.rb; Rusp built with the adapters into
# build/page-remote, see docs/benchmarks.md):
#   PAGE_DATABASE_URL=postgres://u:p@127.0.0.1:5432/campfire PAGE_DB_PID=<postmaster pid> \
#     bench/lock.sh run ruby bench/page_run.rb -db postgresql     # -> bench/page_results_postgresql.md
#   PAGE_DATABASE_URL=mysql://u:p@127.0.0.1:3306/campfire PAGE_DB_PID=<mysqld pid> \
#     bench/lock.sh run ruby bench/page_run.rb -db mysql          # -> bench/page_results_mysql.md
# PAGE_DB_PID (optional) adds the database server's CPU per request.
#
# Requires CRuby with the sqlite3 gem (for the reference rendering) and the
# servers built: bench/build.sh. A server whose binary is missing is
# skipped; one whose output differs is reported INVALID and not ranked.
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
DB = ENV["PAGE_DB"] || File.join(ROOT, "bench/page/campfire.sqlite3")
DUR = (ENV["DUR"] || "5").to_i
# RSS and footprint are read again AFTER s after the load (AFTER=0 skips).
AFTER = (ENV["AFTER"] || "15").to_f
CONNS = (ENV["CONNS"] || "64").to_i
VALIDATE_ONLY = ARGV.include?("-validate-only")
ONLY = (i = ARGV.index("-only")) ? ARGV[i + 1].to_s.split(",") : nil
WRITE_EXPECTED = ARGV.include?("-write-expected")
DBKIND = (i = ARGV.index("-db")) ? ARGV[i + 1].to_s : ""
abort "-db postgresql|mysql" unless DBKIND.empty? || %w[postgresql mysql].include?(DBKIND)
DB_URL = ENV["PAGE_DATABASE_URL"].to_s
abort "-db needs PAGE_DATABASE_URL" if !DBKIND.empty? && DB_URL.empty?
DB_PID = ENV["PAGE_DB_PID"].to_i
require_relative "bench_lock" unless VALIDATE_ONLY || WRITE_EXPECTED

STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }

# Prefer the pinned Bun in bench/bun-runtime (bench/build.sh installs it);
# fall back to whatever `bun` is on PATH.
LOCAL_BUN = File.join(RIVALS, "bench/bun-runtime/node_modules/.bin/bun")
BUN = File.executable?(LOCAL_BUN) ? LOCAL_BUN : "bun"
NCPU = `sysctl -n hw.ncpu 2>/dev/null`.strip.then { |s| s.empty? ? `nproc`.strip : s }.to_i

# The BEAM's RSS peaks while it boots and falls ~10 s later: idle RSS is taken after PHOENIX_SETTLE s (default 15).
PHOENIX_SETTLE = (ENV["PHOENIX_SETTLE"] || "15").to_f
RUSP_BIN = ENV["RUSP_PAGE_BIN"] || File.join(ROOT, "build/page")
SERVERS = [
  { name: "Rusp (Spinel)", port: 8600, cmd: [RUSP_BIN] },
  { name: "C (kqueue + sqlite3, hand-written)", port: 8601, cmd: [File.join(BIN, "page-c")] },
  { name: "Go (net/http + go-sqlite3)", port: 8602, cmd: [File.join(BIN, "page-go")] },
  { name: "Rust (axum + rusqlite)", port: 8603, cmd: [File.join(BIN, "page-rust")] },
  { name: "Bun (Bun.serve + bun:sqlite, 1 process)", port: 8604, cmd: [BUN, File.join(RIVALS, "bench/page-bun/server.js")] },
  # One Bun process per core sharing the port via SO_REUSEPORT. Only Linux
  # balances SO_REUSEPORT listeners; on macOS one process would get every
  # connection, so this row only runs on Linux.
  { name: "Bun (#{NCPU} processes, reusePort)", port: 8605, cmd: [BUN, File.join(RIVALS, "bench/page-bun/cluster.js")],
    linux_only: true },
  # Phoenix 1.8 on Bandit, Ecto + ecto_sqlite3, HEEx (bench/build.sh phoenix).
  { name: "Phoenix (Bandit + Ecto/ecto_sqlite3)", port: 8606,
    cmd: [File.join(RIVALS, "bench/page-phoenix/_build/prod/rel/page/bin/page"), "start"], settle: PHOENIX_SETTLE },
].each { |s| s[:env] = { "PORT" => s[:port].to_s, "PAGE_DB" => DB, "BUN_BIN" => BUN } }
if (pb = ENV["PORT_BASE"].to_s) != "" && DBKIND.empty?
  SERVERS.each_with_index do |s, i|
    s[:port] = pb.to_i + i
    s[:env]["PORT"] = s[:port].to_s
  end
end
unless DBKIND.empty?
  pg = DBKIND == "postgresql"
  # PAGE_PORT_BASE moves the four ports (default 8620..8624).
  pb = (ENV["PAGE_PORT_BASE"] || "8620").to_i
  SERVERS.replace([
    { name: "Rusp (Spinel, own #{pg ? "PostgreSQL" : "MySQL"} client)", port: pb,
      cmd: [ENV["RUSP_PAGE_REMOTE_BIN"] || File.join(ROOT, "build/page-remote")] },
    { name: "Go (net/http + #{pg ? "pgx" : "go-sql-driver/mysql"})", port: pb + 2, cmd: [File.join(BIN, "page-go-sql")] },
    { name: "Rust (axum + sqlx)", port: pb + 3, cmd: [File.join(BIN, "page-rust-sqlx")] },
    { name: "Bun (Bun.serve + Bun.sql, 1 process)", port: pb + 4, cmd: [BUN, File.join(RIVALS, "bench/page-bun/server-sql.js")] },
  ])
  # Every server gets the same number of database connections: Rusp
  # runs RUSP_DB_WORKERS_PER_CORE (default 3) single-connection workers
  # per core, so the others' pools (PAGE_POOL, which they read) are that
  # size too. PAGE_POOL overrides it for all of them.
  pool = (ENV["PAGE_POOL"] || (NCPU * (ENV["RUSP_DB_WORKERS_PER_CORE"] || "3").to_i).to_s)
  SERVERS.each do |s|
    s[:env] = { "PORT" => s[:port].to_s, "PAGE_DATABASE_URL" => DB_URL, "DATABASE_URL" => DB_URL, "RUSP_ENV" => "production",
                "PAGE_POOL" => pool, "BUN_BIN" => BUN }
  end
  SERVERS[0][:env]["RUSP_DB_WORKERS_PER_CORE"] = [pool.to_i / NCPU, 1].max.to_s
end
PATHS = ["/rooms/1", "/rooms/1/messages.json"]
PIPES = [1, 16]

# ---------------------------------------------------------------------------
# Reference rendering: the executable form of bench/page/SPEC.md.

def h(s) = s.gsub(/[&<>"']/, "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "'" => "&#39;")
def js(s) = '"' + s.gsub(/["\\\u0000-\u001f]/) { |c| { '"' => '\\"', "\\" => "\\\\", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t" }[c] || format("\\u%04x", c.ord) } + '"'

def load_room(room_id)
  db = SQLite3::Database.new(DB, readonly: true)
  room = db.execute("SELECT id, name FROM rooms WHERE id = ?", [room_id]).first
  rows = db.execute(<<~SQL, [room_id])
    SELECT m.id, m.user_id, u.name, m.body, m.created_at
      FROM messages m JOIN users u ON u.id = m.user_id
     WHERE m.room_id = ? ORDER BY m.created_at DESC, m.id DESC LIMIT 40
  SQL
  db.close
  [room, rows]
end

def expected_html(room, rows)
  rid = room[0]
  r = h(room[1])
  out = +"<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n" \
         "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" \
         "<title>#{r} | Campfire</title>\n<link rel=\"stylesheet\" href=\"/assets/campfire.css\">\n" \
         "<script src=\"/assets/campfire.js\" defer></script>\n</head>\n<body>\n<header class=\"room-header\">\n" \
         "<h1>#{r}</h1>\n<nav><a href=\"/rooms\">All rooms</a> <a href=\"/rooms/#{rid}/settings\">Settings</a></nav>\n" \
         "</header>\n<main id=\"messages\" class=\"messages\" data-room-id=\"#{rid}\">\n"
  rows.each do |id, uid, name, body, at|
    out << "<article class=\"message\" id=\"message_#{id}\" data-user-id=\"#{uid}\">\n" \
           "<div class=\"message__meta\"><strong class=\"message__author\">#{h(name)}</strong> " \
           "<a class=\"message__time\" href=\"/rooms/#{rid}/messages/#{id}\"><time datetime=\"#{at}\">#{at[11, 5]}</time></a></div>\n" \
           "<div class=\"message__body\">#{h(body)}</div>\n</article>\n"
  end
  out << "</main>\n<form class=\"composer\" action=\"/rooms/#{rid}/messages\" method=\"post\">\n" \
         "<textarea name=\"message[body]\" placeholder=\"Message #{r}\" rows=\"1\"></textarea>\n" \
         "<button type=\"submit\">Send</button>\n</form>\n</body>\n</html>\n"
  out.b
end

def expected_json(rows)
  ("[" + rows.map { |id, uid, name, body, at|
    "{\"id\":#{id},\"body\":#{js(body)},\"created_at\":#{js(at)},\"user\":{\"id\":#{uid},\"name\":#{js(name)}}}"
  }.join(",") + "]").b
end

ROOM, ROWS = load_room(1)
abort "bench: #{DB} has no room 1; run ruby bench/page/seed.rb" unless ROOM
EXPECTED = { "/rooms/1" => expected_html(ROOM, ROWS), "/rooms/1/messages.json" => expected_json(ROWS) }
CTYPE = { "/rooms/1" => "text/html", "/rooms/1/messages.json" => "application/json" }

# Golden files for checking a server by hand (curl -s ... | cmp - file).
if WRITE_EXPECTED
  dir = File.join(ROOT, "bench/page/expected")
  Dir.mkdir(dir) unless Dir.exist?(dir)
  File.binwrite(File.join(dir, "rooms_1.html"), EXPECTED["/rooms/1"])
  File.binwrite(File.join(dir, "rooms_1_messages.json"), EXPECTED["/rooms/1/messages.json"])
  EXPECTED.each { |path, body| puts "#{path}: #{body.bytesize} bytes" }
  exit
end

# ---------------------------------------------------------------------------
# Validation over a raw socket (so pipelining and exact bytes are checked).

def read_response(sock)
  head = +""
  head << sock.readpartial(1) until head.end_with?("\r\n\r\n")
  status = head[/\AHTTP\/1\.1 (\d{3})/, 1].to_i
  headers = head.split("\r\n")[1..].to_h { |l| k, v = l.split(":", 2); [k.downcase, v.to_s.strip] }
  len = headers["content-length"]
  raise "no Content-Length (status #{status})" unless len
  body = (+"").b
  body << sock.readpartial(len.to_i - body.bytesize) while body.bytesize < len.to_i
  [status, headers, body]
end

def diff_at(got, want)
  i = (0...[got.bytesize, want.bytesize].min).find { |k| got.getbyte(k) != want.getbyte(k) } || [got.bytesize, want.bytesize].min
  ctx = ->(s) { s.byteslice([i - 40, 0].max, 100).inspect }
  "differs at byte #{i} (got #{got.bytesize} bytes, want #{want.bytesize})\n      got:  #{ctx.(got)}\n      want: #{ctx.(want)}"
end

# When the bytes differ, say which part of the contract broke.
def structure_report(path, body)
  body = body.dup.force_encoding(Encoding::UTF_8)
  return ["  (body is not valid UTF-8)"] unless body.valid_encoding?
  want_ids = ROWS.map(&:first)
  out = []
  if path.end_with?(".json")
    rows = JSON.parse(body) rescue (return ["  (not valid JSON)"])
    ids = rows.is_a?(Array) ? rows.map { |r| r["id"] rescue nil } : []
    out << "  message ids/order: #{ids == want_ids ? "ok" : "got #{ids.first(5).inspect}..., want #{want_ids.first(5).inspect}..."}"
    bodies_ok = rows.is_a?(Array) && rows.zip(ROWS).all? { |r, w| r.is_a?(Hash) && r["body"] == w[3] && r.dig("user", "name") == w[2] }
    out << "  decoded bodies and names: #{bodies_ok ? "ok (difference is in formatting/escaping)" : "differ"}"
  else
    ids = body.scan(/id="message_(\d+)"/).flatten.map(&:to_i)
    out << "  message ids/order: #{ids == want_ids ? "ok" : "got #{ids.first(5).inspect}..., want #{want_ids.first(5).inspect}..."}"
    unescaped = ROWS.count { |r| body.include?(r[3]) && r[3].match?(/[&<>"']/) }
    out << "  bodies with special characters left unescaped: #{unescaped}" if unescaped > 0
    wrong = ROWS.count { |r| !body.include?(h(r[3])) }
    out << "  bodies not escaped exactly per SPEC: #{wrong} of #{ROWS.size}" if wrong > 0
  end
  out
end

def validate(port)
  problems = []
  warnings = []
  req = ->(path) { "GET #{path} HTTP/1.1\r\nHost: localhost\r\nUser-Agent: page_run\r\nAccept: */*\r\n\r\n" }
  Timeout.timeout(15) do
    # 1. Each endpoint on its own connection; 2. all of them pipelined on one.
    EXPECTED.each do |path, want|
      s = TCPSocket.new("127.0.0.1", port)
      s.write(req.(path))
      status, headers, body = read_response(s)
      s.close
      problems << "#{path}: status #{status}" if status != 200
      problems << "#{path}: Content-Type #{headers["content-type"].inspect}" unless headers["content-type"].to_s.start_with?(CTYPE[path])
      if body != want
        problems << "#{path}: body #{diff_at(body, want)}"
        problems.concat(structure_report(path, body))
      end
      %w[server date content-type content-length].each { |k| warnings << "#{path}: no #{k} header" unless headers[k] }
      warnings << "#{path}: chunked" if headers["transfer-encoding"]
    end
    order = ["/rooms/1", "/rooms/1/messages.json", "/rooms/1", "/rooms/1/messages.json"]
    s = TCPSocket.new("127.0.0.1", port)
    s.write(order.map(&req).join)
    order.each_with_index do |path, i|
      status, _, body = read_response(s)
      problems << "pipelined ##{i + 1} #{path}: status #{status}" if status != 200
      problems << "pipelined ##{i + 1} #{path}: #{diff_at(body, EXPECTED[path])}" if body != EXPECTED[path]
    end
    s.write(req.("/rooms/2"))
    status, = read_response(s)
    problems << "/rooms/2: status #{status}, want 404" if status != 404
    s.close
  end
  [problems, warnings]
rescue => e
  [["#{e.class}: #{e.message}"], []]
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

# Each server reads its own copy of the page database, so no server sees
# the WAL files another left behind. A server whose connections are all
# read-only cannot create the WAL index (-shm) and fails on one that needs
# recovery when several of its connections open it at once (one that was
# killed mid-run leaves such a file): the copy gets its WAL files from a
# read-write connection that reads, then dies without closing (closing the
# last connection would delete them).
def fresh_db(s)
  return unless DBKIND.empty?
  db = File.join(File.dirname(DB), "work-#{s[:port]}.sqlite3")
  [db, "#{db}-wal", "#{db}-shm", "#{db}-journal"].each { |f| File.delete(f) if File.exist?(f) }
  FileUtils.cp(DB, db)
  pid = fork do
    c = SQLite3::Database.new(db)
    c.execute("SELECT count(*) FROM messages")
    Process.kill(:KILL, Process.pid)
  end
  Process.wait(pid)
  s[:env]["PAGE_DB"] = db
end

def start(s)
  abort "port #{s[:port]} is busy; stop whatever is on it first" unless port_free?(s[:port])
  argv = s[:cmd].size == 1 ? [[s[:cmd][0], s[:cmd][0]]] : s[:cmd] # argv form: no shell
  # Startup: spawn to the first HTTP response, warm, polled every 0.2 ms (Mem.start_server).
  pid, ms = Mem.start_server(s[:env], argv, s[:port], { out: File::NULL, err: ENV["VERBOSE"] ? $stderr : File::NULL, pgroup: true }, timeout: 15)
  STARTED << pid
  [pid, ms]
end

def stop(pid)
  Process.kill("-TERM", pid) rescue nil
  begin
    Timeout.timeout(5) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("-KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  rescue Errno::ECHILD
  end
  STARTED.delete(pid)
end

linux = RUBY_PLATFORM.include?("linux")
servers = SERVERS.select { |s| ONLY.nil? || ONLY.any? { |o| s[:name].include?(o) } }
rows = []
results = {}
servers.each do |s|
  exe = s[:cmd][0]
  if s[:linux_only] && !linux
    results[s[:name]] = { status: "skipped (SO_REUSEPORT does not balance on #{RUBY_PLATFORM[/darwin/] ? "macOS" : "this OS"})" }
    next
  end
  unless exe == BUN ? (File.executable?(BUN) || system("command -v bun >/dev/null")) : File.executable?(exe)
    results[s[:name]] = { status: "not built (#{exe})" }
    $stderr.puts "#{s[:name]}: not built, skipped"
    next
  end
  fresh_db(s)
  pid, startup_ms = start(s)
  problems, warnings = validate(s[:port])
  warnings.each { |w| $stderr.puts "  warning: #{s[:name]}: #{w}" }
  if problems.any?
    $stderr.puts "#{s[:name]}: INVALID"
    problems.each { |p| $stderr.puts "  #{p}" }
    results[s[:name]] = { status: "INVALID", problems: problems }
    BenchJSONL.emit("page", server: s[:name], invalid: problems.first.to_s.lines.first.to_s.strip[0, 160]) unless VALIDATE_ONLY
    stop(pid)
    next
  end
  $stderr.puts "#{s[:name]}: valid (#{EXPECTED.map { |k, v| "#{k} #{v.bytesize} B" }.join(", ")})"
  r = results[s[:name]] = { status: "valid", startup_ms: startup_ms, warnings: warnings }
  if VALIDATE_ONLY
    stop(pid)
    next
  end
  # (s[:settle]: a VM whose RSS is still falling after boot is measured once it has settled.)
  sleep(s[:settle] || 0.5)
  r[:idle_rss] = rss_mb(tree(pid))
  r[:idle_fp] = Mem.footprint_mb(tree(pid))
  stop_peak = Mem.peak(pid)
  PIPES.each do |p|
    PATHS.each do |path|
      c0 = Mem.cpu_total(pid)[0]
      d0 = DB_PID > 0 ? cpu_seconds(tree(DB_PID)) : 0.0
      out = IO.popen([File.join(BIN, "loadgen"), "-addr", "127.0.0.1:#{s[:port]}", "-path", path,
                      "-c", CONNS.to_s, "-p", p.to_s, "-d", "#{DUR}s", "-w", "1s"], &:read).force_encoding("UTF-8")
      c1 = Mem.cpu_total(pid)[0]
      d1 = DB_PID > 0 ? cpu_seconds(tree(DB_PID)) : 0.0
      m = out.match(/requests=(\d+) errors=(\d+) rps=(\d+) p50=(\S+) p99=(\S+)/)
      raise "loadgen failed for #{s[:name]} #{path}: #{out}" unless m
      # CPU includes the 1 s warm-up; scale requests to match.
      us = (c1 - c0) * 1e6 / (m[1].to_i * (DUR + 1.0) / DUR)
      dbus = (d1 - d0) * 1e6 / (m[1].to_i * (DUR + 1.0) / DUR)
      rows << { server: s[:name], pipe: p, path: path, rps: m[3].to_i, errors: m[2].to_i, p50: m[4], p99: m[5], us: us, dbus: dbus }
      BenchJSONL.emit("page", server: s[:name], path: path, pipe: p, conns: CONNS, rps: m[3].to_i, errors: m[2].to_i,
                              p50: m[4], p99: m[5], us_req: us.round(3))
      $stderr.puts format("%-42s p=%-2d %-24s %8d rps  p50=%-12s p99=%-12s %7.1f µs CPU/req  %s errors=%s",
                          s[:name], p, path, m[3].to_i, m[4], m[5], us, DB_PID > 0 ? format("(+%.1f µs DB)", dbus) : "", m[2])
    end
  end
  r[:busy_rss] = rss_mb(tree(pid))
  r[:busy_fp] = Mem.footprint_mb(tree(pid))
  r[:peak_rss], r[:peak_fp] = stop_peak.call
  if AFTER > 0
    sleep AFTER
    r[:after_rss] = rss_mb(tree(pid))
    r[:after_fp] = Mem.footprint_mb(tree(pid))
  end
  BenchJSONL.emit("page_mem", server: s[:name], startup_ms: startup_ms, idle_rss: r[:idle_rss].round(2), idle_fp: r[:idle_fp].round(2),
                              peak_rss: r[:peak_rss].round(2), peak_fp: r[:peak_fp].round(2),
                              after_rss: r[:after_rss]&.round(2), after_fp: r[:after_fp]&.round(2))
  stop(pid)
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
OUT = ENV["RESULTS"] || File.join(ROOT, DBKIND.empty? ? "bench/page_results.md" : "bench/page_results_#{DBKIND}.md")
ENGINE = DBKIND.empty? ? "SQLite" : (DBKIND == "postgresql" ? "PostgreSQL" : "MySQL")
File.open(OUT, "w") do |f|
  f.puts "# Room page benchmark results"
  f.puts
  f.puts "#{cpu}, #{NCPU} cores. `GET /rooms/1` (two #{ENGINE} queries, 40 rows, #{fmt.(EXPECTED["/rooms/1"].bytesize)}-byte HTML page) " \
         "and `GET /rooms/1/messages.json` (same rows, #{fmt.(EXPECTED["/rooms/1/messages.json"].bytesize)}-byte JSON); see bench/page/SPEC.md. " \
         "Load generator `bench/loadgen` on the same machine, #{CONNS} keep-alive connections, #{DUR}s per cell after a 1s warm-up. " \
         "Every server's output was checked byte for byte before timing. Generated #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}." +
         (DBKIND.empty? ? "" : " Every server had #{SERVERS[1][:env]["PAGE_POOL"]} database connections (PAGE_POOL; Rusp: as many single-connection workers).")
  f.puts
  PIPES.each do |p|
    f.puts "## #{p == 1 ? "One request in flight per connection" : "#{p} requests pipelined per connection"}"
    f.puts
    dbcol = DB_PID > 0
    f.puts "| Server | HTML req/s | HTML µs CPU/req |#{dbcol ? " HTML DB µs/req |" : ""} HTML p50 | HTML p99 | JSON req/s | JSON µs CPU/req |#{dbcol ? " JSON DB µs/req |" : ""} JSON p50 | JSON p99 |"
    f.puts "|---|--:|--:|" + (dbcol ? "--:|" : "") + "--:|--:|--:|--:|" + (dbcol ? "--:|" : "") + "--:|--:|"
    timed.each do |s|
      c = PATHS.map { |x| rows.find { |r| r[:server] == s[:name] && r[:pipe] == p && r[:path] == x } }
      f.puts "| #{s[:name]} | " + c.map { |x| "#{fmt.(x[:rps])} | #{format("%.1f", x[:us])} |#{dbcol ? format(" %.1f |", x[:dbus]) : ""} #{x[:p50]} | #{x[:p99]}" }.join(" | ") + " |"
    end
    f.puts
  end
  f.puts "## Footprint"
  f.puts
  f.puts "RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, " \
         "the private dirty + compressed memory each process is charged for (bench/mem.rb)."
  f.puts
  f.puts "Startup: spawn to the first HTTP response, the second start of the binary (the first, untimed, pays macOS's " \
         "code-signature check), polled every 0.2 ms. \"#{AFTER.round} s later\": #{AFTER.round} s after the last cell."
  f.puts
  f.puts "| Server | Startup to first response | RSS idle | RSS after load | RSS #{AFTER.round} s later | Footprint idle | Footprint after load | Footprint #{AFTER.round} s later |"
  f.puts "|---|--:|--:|--:|--:|--:|--:|--:|"
  later = ->(v) { v ? format("%.1f MB", v) : "-" }
  timed.each do |s|
    r = results[s[:name]]
    f.puts format("| %s | %.1f ms | %.1f MB | %.1f MB | %s | %.1f MB | %.1f MB | %s |", s[:name], r[:startup_ms], r[:idle_rss], r[:busy_rss], later.(r[:after_rss]),
                  r[:idle_fp], r[:busy_fp], later.(r[:after_fp]))
  end
  other = results.reject { |_, r| r[:status] == "valid" }
  if other.any?
    f.puts
    f.puts "## Not ranked"
    f.puts
    other.each { |n, r| f.puts "* #{n}: #{r[:status]}#{r[:problems] ? " — " + r[:problems].first(3).join("; ") : ""}" }
  end
  f.puts
  f.puts "Errors across all runs: #{rows.sum { |r| r[:errors] }}."
end
puts File.read(OUT)
exit(invalid.empty? ? 0 : 1)
