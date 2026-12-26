# One command for every metric: Rusp against every competitor (C, Rust, Go,
# Bun, Node, Phoenix), the rivals as written and Rusp with its defaults
# only, through the existing harnesses (bench/run.rb, page_run.rb,
# crud_run.rb, ws_rounds.rb, scale_run.rb, campfire/compare.rb). Prints and
# writes bench/SCOREBOARD.md: per metric the winner, its margin over the
# runner-up, Rusp's rank, and the metrics Rusp loses ranked by how much.
#
#   ruby bench/scoreboard.rb --plan          # the sessions, what each runs, how long
#   ruby bench/scoreboard.rb                 # build what is missing, run every session, write the report
#   ruby bench/scoreboard.rb --resume        # go on with the sessions a previous run did not finish
#   ruby bench/scoreboard.rb --sessions http,ws --rounds 5
#   ruby bench/scoreboard.rb --dry-run       # two fast metrics (HTTP at 64 clients, WebSocket echo), short cells
#   ruby bench/scoreboard.rb --report        # bench/SCOREBOARD.md again from bench/scoreboard.jsonl
#   ruby bench/scoreboard.rb --rivals /path/to/checkout   # where the competitors are (or RUSP_BENCH_RIVALS)
#
# How it measures:
# * Rounds are interleaved: round 1 of every session, then round 2, ...;
#   inside a session the servers run one at a time, the order rotated from
#   round to round. Values are medians over the rounds.
# * Every session runs under the machine-wide benchmark lock (bench/lock.sh
#   of the checkout that holds the competitors) as one lock acquisition, and
#   no session is planned past LOCK_MAX_MIN (45) minutes; a session that
#   runs long skips its remaining steps rather than keep the lock.
# * Before a session the 1-minute load average must be under --max-load
#   (10): the scoreboard waits up to --wait-quiet seconds for it and stops
#   (resumable) if the machine stays busy, unless --force. Every row records
#   the load average; a metric whose rows saw a load over --max-load is
#   marked "noisy" and gets no winner.
# * Rusp runs with no setting but its port; rivals run exactly as the
#   harnesses start them. Servers whose port comes from PORT listen in
#   10600-10699; the rest listen where their code says (the harnesses wait
#   for a free port and refuse a busy one).
# * Rows go to bench/scoreboard.jsonl (--store): the harnesses' own rows
#   (JSONL=, bench/jsonl.rb) plus one row per step and per finished session.
require "json"
require "optparse"
require "fileutils"
require "time"
require "socket"
require_relative "rivals"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
BUILD_LOCK_DIR = "/tmp/rusp-build.lock" # Campfire-sized builds queue on the machine's build lock
LOCK_MAX_MIN = 45
TMP = File.join(ROOT, "tmp/scoreboard")
NCPU = `sysctl -n hw.ncpu 2>/dev/null`.to_i

opts = { rounds: 3, sessions: nil, max_load: 10.0, wait_quiet: 3600, force: false, dry: false, report: false,
         plan: false, resume: false, rebuild: false, build: true, store: File.join(ROOT, "bench/scoreboard.jsonl"),
         out: File.join(ROOT, "bench/SCOREBOARD.md"), session: nil, round: nil, campfire_cpus: "4" }
OptionParser.new do |o|
  o.banner = "usage: ruby bench/scoreboard.rb [options]"
  o.on("--rounds N", Integer, "interleaved rounds (default 3)") { |v| opts[:rounds] = v }
  o.on("--sessions LIST", "some sessions (see --plan)") { |v| opts[:sessions] = v.split(",") }
  o.on("--max-load L", Float, "1-minute load average a session needs, and above which a row is noisy (default 10)") { |v| opts[:max_load] = v }
  o.on("--wait-quiet SECS", Integer, "how long to wait for the load to fall before a session (default 3600)") { |v| opts[:wait_quiet] = v }
  o.on("--force", "run sessions whatever the load (their rows are marked noisy)") { opts[:force] = true }
  o.on("--dry-run", "HTTP hello/JSON at 64 clients and WebSocket echo, 2 s cells, --force") { opts[:dry] = true }
  o.on("--resume", "keep bench/scoreboard.jsonl and skip the sessions it has finished") { opts[:resume] = true }
  o.on("--report", "only write the report from the store") { opts[:report] = true }
  o.on("--plan", "print the sessions and stop") { opts[:plan] = true }
  o.on("--rebuild", "rebuild the Rusp binaries even when present") { opts[:rebuild] = true }
  o.on("--no-build", "build nothing; sessions whose binaries are missing skip those servers") { opts[:build] = false }
  o.on("--store PATH", "rows (default bench/scoreboard.jsonl)") { |v| opts[:store] = File.expand_path(v) }
  o.on("--out PATH", "report (default bench/SCOREBOARD.md)") { |v| opts[:out] = File.expand_path(v) }
  o.on("--rivals PATH", "the checkout whose bench/ holds the competitors (default RUSP_BENCH_RIVALS, else bench/rivals.rb's lookup)") { |v| opts[:rivals] = File.expand_path(v) }
  o.on("--campfire-cpus N", "BENCH_CPUS for every Campfire app (default 4, the verification harness's cpuset)") { |v| opts[:campfire_cpus] = v }
  o.on("--session NAME", "(internal: run one session; the parent does this under the lock)") { |v| opts[:session] = v }
  o.on("--round N", Integer, "(internal)") { |v| opts[:round] = v }
end.parse!

# The competitors live outside the repository (bench/rivals.rb); every
# harness this starts finds them through RUSP_BENCH_RIVALS.
RIVALS = opts[:rivals] || BenchRivals.root(ROOT)
unless File.directory?(File.join(RIVALS, "bench/page-rust")) || opts[:report] || opts[:plan]
  abort "scoreboard: no competitors in #{RIVALS}/bench; pass --rivals /path/to/the/checkout that holds them (or set RUSP_BENCH_RIVALS)"
end
ENV["RUSP_BENCH_RIVALS"] = RIVALS
LOCK_SH = [File.join(RIVALS, "bench/lock.sh"), File.join(ROOT, "bench/lock.sh")].find { |f| File.executable?(f) }

def load1 = `sysctl -n vm.loadavg 2>/dev/null`.delete("{}").split.first.to_f
def say(msg) = $stderr.puts("scoreboard: #{msg}")

def store_row(path, row)
  File.open(path, "a") { |f| f.puts(JSON.generate({ "harness" => "scoreboard", "time" => Time.now.utc.iso8601, "load1" => load1 }.merge(row))) }
end

# ---------------------------------------------------------------------------
# Sessions: what each runs, per server, in one round.

DUR = ->(dry) { dry ? "2" : "5" }

def rusp_bins
  { hello: File.join(ROOT, "build/hello"), wsbench: File.join(ROOT, "build/wsbench"), page: File.join(ROOT, "build/page"),
    crud: File.join(ROOT, "build/crud"), campfire: File.join(ROOT, "examples/campfire/bin/campfire") }
end

# name => { est: minutes per round, servers: [...], cmd: ->(server, round) { [env, argv] }, per_round: bool }
def sessions(dry)
  d = DUR.call(dry)
  b = rusp_bins
  http_servers = ["Rusp", "C (kqueue", "Go fasthttp", "Rust actix", "Go net/http", "Bun", "Phoenix"]
  db_servers = ["Rusp", "C (kqueue", "Go (net/http", "Rust (axum", "Bun (Bun.serve", "Phoenix"]
  ws_servers = %w[Rusp C Go Rust Bun Node Phoenix]
  scale_servers = %w[Rusp-default C Rust Go Bun Node Phoenix]
  all = {}
  if dry
    all["http"] = { est: 6, servers: http_servers, need: [:hello],
                    cmd: ->(s, _r) { [{ "ONLY" => s, "PORT_BASE" => "10600", "DUR" => d, "PATHS" => "/,/json", "PIPES" => "1",
                                         "HIGH" => "", "IDLE_CPU" => "3", "AFTER" => "3", "RUSP_HELLO_BIN" => b[:hello] },
                                       ["ruby", "bench/run.rb"]] } }
    all["ws"] = { est: 3, servers: ws_servers, need: [:wsbench],
                  cmd: ->(s, _r) { [{ "PORT_BASE" => "10630", "ROUNDS" => "1", "DUR" => d, "CELLS" => "echo", "RUSPS" => "Rusp=#{b[:wsbench]}" },
                                     ["ruby", "bench/ws_rounds.rb", "-only", s]] } }
    return all
  end
  all["http"] = { est: 11, servers: http_servers, need: [:hello],
                  cmd: ->(s, _r) { [{ "ONLY" => s, "PORT_BASE" => "10600", "DUR" => d, "PATHS" => "/,/json", "PIPES" => "1",
                                       "HIGH" => "1024,10000", "HIGH_PATHS" => "/,/json", "IDLE_CPU" => "10", "AFTER" => "15",
                                       "RUSP_HELLO_BIN" => b[:hello] }, ["ruby", "bench/run.rb"]] } }
  all["page"] = { est: 7, servers: db_servers, need: [:page],
                  cmd: ->(s, _r) { [{ "PORT_BASE" => "10610", "DUR" => d, "AFTER" => "15", "RUSP_PAGE_BIN" => b[:page] },
                                     ["ruby", "bench/page_run.rb", "-only", s]] } }
  all["crud"] = { est: 5, servers: db_servers, need: [:crud],
                  cmd: ->(s, _r) { [{ "PORT_BASE" => "10620", "DUR" => d, "AFTER" => "15", "RUSP_CRUD_BIN" => b[:crud] },
                                     ["ruby", "bench/crud_run.rb", "-only", s]] } }
  all["ws"] = { est: 7, servers: ws_servers, need: [:wsbench],
                cmd: ->(s, _r) { [{ "PORT_BASE" => "10630", "ROUNDS" => "1", "DUR" => d, "BIG" => "10000",
                                     "CELLS" => "echo,echo1k,echobig,fan1000", "RUSPS" => "Rusp=#{b[:wsbench]}" },
                                   ["ruby", "bench/ws_rounds.rb", "-only", s]] } }
  # Client source addresses: the lo0 aliases this machine has (127.0.0.2 up).
  have = `ifconfig lo0 2>/dev/null`.scan(/inet 127\.0\.0\.(\d+) /).flatten.map(&:to_i)
  last = (2..254).take_while { |i| have.include?(i) }.last
  src = last ? "127.0.0.2-#{last}" : ""
  scale = lambda do |scenario, n, extra|
    lambda do |s, _r|
      [{}, ["ruby", "bench/scale_run.rb", scenario, n.to_s, "-only", s, "-rusp_port", "10640", "-src", src,
            "-scale_jsonl", File.join(TMP, "scale.jsonl"), *extra]]
    end
  end
  all["scale-idle-10k"] = { est: 8, servers: scale_servers, need: [:wsbench], cmd: scale.("idle", 10_000, ["-hold", "10"]) }
  all["scale-idle-50k"] = { est: 12, servers: scale_servers, need: [:wsbench], cmd: scale.("idle", 50_000, ["-hold", "10"]) }
  all["scale-idle-100k"] = { est: 18, servers: scale_servers, need: [:wsbench], cmd: scale.("idle", 100_000, ["-hold", "10"]) }
  all["scale-fanout-50k"] = { est: 14, servers: scale_servers, need: [:wsbench], cmd: scale.("fanout", 50_000, ["-rates", "10", "-dur", "10"]) }
  # compare.rb interleaves its own rounds (at least 2), so it runs once, in round 1.
  all["campfire"] = { est: 30, servers: [:all], need: [:campfire], once: true, cmd: nil }
  all
end

# ---------------------------------------------------------------------------
# Builds: Rusp's binaries from this tree, with no build flags, and the tools.

def run!(env, *argv, chdir: ROOT)
  say "$ #{argv.join(" ")}"
  system(env, *argv, chdir: chdir) or abort "scoreboard: failed: #{argv.join(" ")}"
end

def build(needs, rebuild)
  bin = File.join(ROOT, "bench/bin")
  FileUtils.mkdir_p(bin)
  rival_bin = File.join(RIVALS, "bench/bin")
  # The competitors' binaries as built in the checkout that holds them
  # (bench/build.sh builds any that is missing there).
  %w[loadgen wsload crudload c-kqueue c-ws page-c crud-c go-nethttp go-fasthttp ws-go page-go crud-go rust-actix
     ws-rust page-rust crud-rust].each do |t|
    next if File.executable?(File.join(bin, t))
    if File.executable?(File.join(rival_bin, t))
      FileUtils.cp(File.join(rival_bin, t), File.join(bin, t), preserve: true)
    else
      run!({}, "sh", "bench/build.sh", t)
    end
  end
  run!({}, "cc", "-O2", "-o", "bench/bin/pidstat", "bench/pidstat/pidstat.c") unless File.executable?(File.join(bin, "pidstat"))
  run!({}, "cc", "-O2", "-o", "bench/bin/scaleload", "bench/scaleload/scaleload.c") unless File.executable?(File.join(bin, "scaleload"))
  run!({}, "sh", "bench/build.sh", "page-db") unless File.exist?(File.join(ROOT, "bench/page/campfire.sqlite3"))
  run!({}, "sh", "bench/build.sh", "crud-db") unless File.exist?(File.join(ROOT, "bench/crud/seed.sqlite3"))
  run!({}, "sh", "cli/build.sh") unless File.executable?(File.join(ROOT, "bin/rusp"))
  rusp = File.join(ROOT, "bin/rusp")
  b = rusp_bins
  fresh = ->(k) { rebuild || !File.executable?(b[k]) }
  if needs.include?(:hello) && fresh.(:hello)
    run!({}, rusp, "build", "examples/hello/app.rb", "-o", b[:hello])
  end
  if needs.include?(:wsbench) && fresh.(:wsbench)
    spinel = File.read(File.join(ROOT, "cli/config.rb"))[/^SPINEL = "(.*)"$/, 1]
    FileUtils.rm_f(b[:wsbench])
    run!({}, spinel, "examples/wsbench/app.rb", "-o", b[:wsbench])
  end
  if needs.include?(:page) && fresh.(:page)
    run!({}, rusp, "build", chdir: File.join(ROOT, "examples/page"))
    FileUtils.rm_f(b[:page])
    FileUtils.cp(File.join(ROOT, "examples/page/bin/page"), b[:page], preserve: true)
  end
  if needs.include?(:crud) && fresh.(:crud)
    run!({}, "sh", "bench/build.sh", "crud-rusp")
  end
  if needs.include?(:campfire) && fresh.(:campfire)
    rails = File.join(RIVALS, "bench/campfire-ports/rails-90b3300")
    dir = File.join(ROOT, "examples/campfire")
    run!({ "CAMPFIRE_RAILS" => rails }, "ruby", "script/build_assets.rb", chdir: dir)
    run!({ "RUSP_BENCH_LOCK_DIR" => BUILD_LOCK_DIR }, LOCK_SH, "run", rusp, "build", chdir: dir)
  end
end

# ---------------------------------------------------------------------------
# One session (under the lock): every server once, in this round's order.

def run_session(name, round, opts)
  sess = sessions(opts[:dry])[name] or abort "scoreboard: no session #{name}"
  FileUtils.mkdir_p(File.join(TMP, "logs"))
  t0 = Time.now
  if name == "campfire"
    run_campfire(round, opts)
  else
    order = sess[:servers].rotate((round - 1) % sess[:servers].size)
    order.each do |s|
      if Time.now - t0 > (LOCK_MAX_MIN - 3) * 60
        store_row(opts[:store], "event" => "step", "session" => name, "round" => round, "server" => s, "status" => "skipped: lock session time limit")
        next
      end
      env, argv = sess[:cmd].call(s, round)
      env = env.merge("JSONL" => opts[:store], "SCOREBOARD_ROUND" => round.to_s, "RESULTS" => File.join(TMP, "#{name}.md"))
      log = File.join(TMP, "logs", "#{name}-r#{round}-#{s.tr("^A-Za-z0-9", "_")}.log")
      l0 = load1
      s0 = Time.now
      say "#{name} r#{round} #{s} (load #{l0})"
      ok = system(env, *argv, chdir: ROOT, out: log, err: [:child, :out])
      store_row(opts[:store], "event" => "step", "session" => name, "round" => round, "server" => s, "status" => ok ? "ok" : "failed (#{log})",
                              "load_before" => l0, "load_after" => load1, "secs" => (Time.now - s0).round(1))
      say "  #{ok ? "ok" : "FAILED, see #{log}"} (#{(Time.now - s0).round} s)"
    end
  end
  store_row(opts[:store], "event" => "session_done", "session" => name, "round" => round, "dry" => opts[:dry],
                          "secs" => (Time.now - t0).round)
end

CAMPFIRE_APPS = %w[rusp c rust go express elixir].freeze

def run_campfire(round, opts)
  out = File.join(TMP, "campfire-#{Time.now.utc.strftime("%Y%m%d-%H%M%S")}")
  env = { "CAMPFIRE_PORTS" => File.join(RIVALS, "bench/campfire-ports"), "BENCH_CPUS" => opts[:campfire_cpus],
          # As shipped: elastic workers on (apps/rusp.sh turns them off unless told).
          "RUSP_ELASTIC" => "1", "RUSP_CAMPFIRE_BIN" => rusp_bins[:campfire] }
  argv = ["ruby", "bench/campfire/compare.rb", "--apps", CAMPFIRE_APPS.join(","), "--rounds", [opts[:rounds], 2].max.to_s,
          "--concurrencies", "256", "--routes", "room_show,messages_page,post_message", "--cable-clients", "1000",
          "--port", "10650", "--output", out, "--keep-going"]
  log = File.join(TMP, "logs", "campfire.log")
  say "campfire (#{CAMPFIRE_APPS.join(", ")}, load #{load1})"
  ok = system(env, *argv, chdir: ROOT, out: log, err: [:child, :out])
  store_row(opts[:store], "event" => "step", "session" => "campfire", "round" => round, "server" => "all", "status" => ok ? "ok" : "failed (#{log})")
  Dir.glob(File.join(out, "*-*.json")).each do |f|
    next unless (m = File.basename(f).match(/\A(\w+)-(\d+)\.json\z/))
    row = JSON.parse(File.read(f))
    app = m[1]
    r = m[2].to_i
    Array(row["http"]).each do |h|
      next unless h["valid"] != false
      store_row(opts[:store], "harness" => "campfire", "server" => app, "round" => r, "route" => h["route"], "conc" => h["conc"],
                              "rps" => h["rps"], "p50_ms" => h.dig("latency", "p50_ms"), "p99_ms" => h.dig("latency", "p99_ms"),
                              "peak_rss_kib" => h["peak_rss_kib"], "load1" => Array(h["load_start"]).first || load1)
    end
    if (c = row["cable"]) && c["cable"]
      store_row(opts[:store], "harness" => "campfire", "server" => app, "round" => r, "route" => "fanout", "conc" => 1000,
                              "rps" => c["cable"].dig("throughput", "delivered_msgs_per_sec"),
                              "p99_ms" => c["cable"].dig("latency", "all_clients", "p99_ms"), "peak_rss_kib" => c["peak_rss_kib"],
                              "load1" => Array(c["load_start"]).first || load1)
    end
  end
end

# ---------------------------------------------------------------------------
# The report.

# "1.2ms", "850µs", "2.1s" -> milliseconds.
def ms(v)
  return v.to_f if v.is_a?(Numeric)
  m = v.to_s.match(/\A([\d.]+)(ns|µs|us|ms|s)\z/) or return nil
  m[1].to_f * { "ns" => 1e-6, "µs" => 1e-3, "us" => 1e-3, "ms" => 1.0, "s" => 1000.0 }[m[2]]
end

def who(name, harness)
  n = name.to_s
  return "Rusp" if n.start_with?("Rusp") || n == "rusp"
  return "Go fasthttp" if n.include?("fasthttp")
  return "Go net/http" if %w[http footprint].include?(harness) && n.include?("net/http")
  return "Phoenix" if n.start_with?("Phoenix") || n == "elixir"
  return "Node" if n.start_with?("Node") || n == "express"
  return "Bun" if n.start_with?("Bun")
  return "Rust" if n.start_with?("Rust") || n == "rust"
  return "Go" if n.start_with?("Go") || n == "go"
  return "C" if n == "C" || n.start_with?("C ") || n == "c"
  n
end

K = ->(n) { n >= 1000 ? "#{n / 1000}k" : n.to_s }

# One row -> [[group, metric label, sort key, higher_is_better, unit, value or nil, note], ...]
def measures(r)
  h = r["harness"]
  out = []
  add = ->(g, label, key, up, unit, v, note = nil) { out << [g, label, key, up, unit, v, note] }
  case h
  when "http"
    return out unless r["pipe"].to_i == 1
    what = { "/" => "hello", "/json" => "JSON" }[r["path"]] or return out
    c = r["conns"].to_i
    cl = c == 10_000 ? "10k keep-alive" : "#{c} clients"
    ok = r["rps"].to_i > 0
    key = format("1http-%s-%05d", what == "hello" ? "a" : "b", c)
    add.("HTTP", "#{what}, #{cl}: req/s", key + "a", true, "req/s", ok ? r["rps"].to_f : nil, ok ? nil : "failed")
    add.("HTTP", "#{what}, #{cl}: p50", key + "b", false, "ms", ok ? ms(r["p50"]) : nil)
    add.("HTTP", "#{what}, #{cl}: p99", key + "c", false, "ms", ok ? ms(r["p99"]) : nil)
  when "footprint"
    add.("Memory", "Idle footprint (hello)", "5mem-a", false, "MB", r["idle_fp"])
    add.("Memory", "Idle RSS (hello)", "5mem-b", false, "MB", r["idle_rss"])
    add.("Memory", "Peak footprint under load (hello, 64 clients)", "5mem-c", false, "MB", r["peak_fp"])
    add.("Memory", "Peak RSS under load (hello, 64 clients)", "5mem-d", false, "MB", r["peak_rss"])
    add.("Memory", "Footprint after load (hello)", "5mem-e", false, "MB", r["after_fp"])
    add.("Memory", "RSS after load (hello)", "5mem-f", false, "MB", r["after_rss"])
    add.("Footprint", "Binary size (hello)", "6fp-a", false, "MB", r["size_mb"])
    add.("Footprint", "Startup to first response (hello)", "6fp-b", false, "ms", r["startup_ms"])
    add.("Footprint", "Idle CPU (hello, % of a core)", "6fp-c", false, "%", r["idle_cpu_pct"])
  when "page"
    if r["invalid"]
      %w[a b].each { |k| add.("Page and CRUD", "Page #{k == "a" ? "HTML" : "JSON"}, 64 clients: req/s", "2db-#{k}1", true, "req/s", nil, "INVALID: #{r["invalid"]}") }
      return out
    end
    return out unless r["pipe"].to_i == 1
    what = r["path"].to_s.end_with?(".json") ? "Page JSON" : "Page HTML"
    k = r["path"].to_s.end_with?(".json") ? "b" : "a"
    add.("Page and CRUD", "#{what}, 64 clients: req/s", "2db-#{k}1", true, "req/s", r["rps"].to_f)
    add.("Page and CRUD", "#{what}, 64 clients: p99", "2db-#{k}2", false, "ms", ms(r["p99"]))
  when "page_mem"
    add.("Memory", "Peak footprint under load (page)", "5mem-g", false, "MB", r["peak_fp"])
  when "crud"
    bad = r["invalid"] ? "INVALID: #{r["invalid"]}" : r["count_ok"] == false ? "article count wrong" : nil
    add.("Page and CRUD", "CRUD mix, 64 clients: req/s", "2db-c1", true, "req/s", bad ? nil : r["rps"].to_f, bad)
    add.("Page and CRUD", "CRUD mix, 64 clients: p99", "2db-c2", false, "ms", bad ? nil : ms(r["p99"]), bad)
    add.("Memory", "Peak footprint under load (CRUD)", "5mem-h", false, "MB", r["peak_fp"])
  when "ws"
    label, k = { "echo" => ["WebSocket echo, 64 clients", "a"], "echo1k" => ["WebSocket echo, 1,000 clients", "b"],
                 "echobig" => ["WebSocket echo, 10,000 clients", "c"], "fan1000" => ["Fan-out, 1,000 subscribers", "d"] }[r["cell"]]
    return out unless label
    ok = r["rate"].to_i > 0
    add.("WebSocket", "#{label}: #{r["cell"] == "fan1000" ? "deliveries/s" : "msg/s"}", "3ws-#{k}1", true, "/s", ok ? r["rate"].to_f : nil, ok ? nil : "failed")
    add.("WebSocket", "#{label}: p99", "3ws-#{k}2", false, "ms", ok ? r["p99_ms"] : nil)
  when "scale"
    n = r["n"].to_i
    full = r["connected"].to_i >= n * 0.999
    note = full ? r["note"] : "connected #{r["connected"]} of #{n}"
    if r["scenario"] == "idle"
      add.("Connections", "Connect rate to #{K.(n)} sockets", format("4cx-a%06d", n), true, "/s", full ? r["connect_rate"].to_f : nil, note)
      if n == 10_000 && full && r["fp_kb"]
        add.("Memory", "Footprint per idle socket (10k held)", "5mem-i", false, "KB", r["fp_kb"])
        add.("Memory", "RSS per idle socket (10k held)", "5mem-j", false, "KB", r["rss_kb"])
      end
    elsif r["scenario"] == "fanout"
      okd = full && r["delivered_pct"].to_f >= 99
      add.("WebSocket", "Fan-out, #{K.(n)} subscribers (10 msg/s): deliveries/s", format("3ws-e%06d1", n), true, "/s", okd ? r["deliveries_s"].to_f : nil,
           okd ? nil : (full ? "delivered #{r["delivered_pct"]}%" : note))
      add.("WebSocket", "Fan-out, #{K.(n)} subscribers (10 msg/s): p99 latency", format("3ws-e%06d2", n), false, "ms", okd && r["p99_us"] ? r["p99_us"] / 1000.0 : nil)
    end
  when "campfire"
    label = { "room_show" => "room_show", "messages_page" => "messages_page", "post_message" => "posting", "fanout" => "fan-out (1,000 clients)" }[r["route"]]
    return out unless label
    k = { "room_show" => "a", "messages_page" => "b", "post_message" => "c", "fanout" => "d" }[r["route"]]
    unit = r["route"] == "fanout" ? "msgs/s" : "req/s"
    c = r["conc"].to_i
    at = r["route"] == "fanout" ? "" : ", #{c} clients"
    add.("Campfire", "#{label}#{at}: #{unit}", format("7cf-%s%05d1", k, c), true, unit, r["rps"]&.to_f)
    add.("Campfire", "#{label}#{at}: p99", format("7cf-%s%05d2", k, c), false, "ms", r["p99_ms"])
    if r["route"] == "post_message" && r["peak_rss_kib"]
      add.("Memory", "Peak RSS under load (Campfire posting#{at})", format("5mem-k%05d", c), false, "MB", r["peak_rss_kib"] / 1024.0)
    end
  end
  out
end

def median(a)
  a = a.compact.sort
  return nil if a.empty?
  a.size.odd? ? a[a.size / 2] : (a[a.size / 2 - 1] + a[a.size / 2]) / 2.0
end

def fmtv(v, unit)
  return "--" if v.nil?
  case unit
  when "req/s", "/s", "msgs/s" then v.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
  when "ms" then v < 1 ? format("%.3f ms", v) : v < 10 ? format("%.2f ms", v) : format("%.1f ms", v)
  when "%" then format("%.2f%%", v)
  else format("%.2f %s", v, unit)
  end
end

def report(opts)
  rows = File.exist?(opts[:store]) ? File.readlines(opts[:store]).filter_map { |l| JSON.parse(l) rescue nil } : []
  data = Hash.new { |h, k| h[k] = { vals: Hash.new { |h2, k2| h2[k2] = [] }, notes: Hash.new { |h2, k2| h2[k2] = [] }, loads: [] } }
  meta = {}
  rows.each do |r|
    next if r["harness"] == "scoreboard"
    measures(r).each do |g, label, key, up, unit, v, note|
      m = data[key]
      meta[key] = [g, label, up, unit]
      server = who(r["server"], r["harness"])
      m[:vals][server] << v
      m[:notes][server] << note if note
      m[:loads] << r["load1"].to_f
    end
  end
  steps = rows.select { |r| r["event"] == "step" }
  failed = steps.reject { |r| r["status"] == "ok" }
  dry = rows.any? { |r| r["event"] == "session_done" && r["dry"] }
  loads = rows.map { |r| r["load1"] }.compact.map(&:to_f)
  times = rows.map { |r| r["time"] }.compact.sort
  rounds = rows.map { |r| r["round"] }.compact.max
  git = IO.popen(["git", "-C", ROOT, "rev-parse", "--short", "HEAD"], err: File::NULL, &:read).strip
  lines = []
  lines << "# Scoreboard"
  lines << ""
  lines << "Generated by `ruby bench/scoreboard.rb` (`bench/scoreboard.rb --plan` lists what it runs). " \
           "#{`sysctl -n machdep.cpu.brand_string 2>/dev/null`.strip}, #{NCPU} cores, macOS #{`sw_vers -productVersion 2>/dev/null`.strip}; " \
           "Rusp at #{git}, built by `rusp build` with no flags and run with no setting but its port; every rival as written. " \
           "#{rounds || 0} interleaved round(s), medians; #{times.first} to #{times.last}; " \
           "load average #{loads.min&.round(1)} to #{loads.max&.round(1)}."
  if dry
    lines << ""
    lines << "**Dry run** (`--dry-run`): HTTP at 64 clients and WebSocket echo with 2 s cells, idle CPU over 3 s and " \
             "after-load memory 3 s after the load (10 s and 15 s in the full run), to check the scoreboard itself. " \
             "Not the full scoreboard; every metric with a row above load #{opts[:max_load].round} is marked noisy and has no winner."
  end
  lines << ""
  lines << "Margin: how much the winner beats the runner-up. Rusp's gap: how much the winner beats Rusp. " \
           "A metric is **noisy** (no winner called) when any of its rows was measured at a 1-minute load average over #{opts[:max_load].round}."
  losses = []
  keys = data.keys.sort
  keys.group_by { |k| meta[k][0] }.sort_by { |_, ks| ks.first }.each do |group, ks|
    lines << ""
    lines << "## #{group}"
    lines << ""
    lines << "| Metric | Winner | Margin | Rusp rank | Rusp | Rusp's gap | Load | |"
    lines << "|---|---|--:|--:|--:|--:|--:|---|"
    ks.each do |k|
      _, label, up, unit = meta[k]
      m = data[k]
      med = m[:vals].transform_values { |v| median(v) }
      ranked = med.reject { |_, v| v.nil? }.sort_by { |_, v| up ? -v : v }
      lmax = m[:loads].max || 0
      noisy = lmax > opts[:max_load]
      rusp = med["Rusp"]
      # Rusp's rank: one more than the servers strictly better than it (a tie shares the place).
      rank = rusp.nil? ? nil : ranked.count { |_, v| up ? v > rusp : v < rusp }
      ranked = ranked.sort_by.with_index { |(s, v), i| [up ? -v : v, s == "Rusp" ? 0 : 1, i] }
      ratio = ->(a, b) { a.nil? || b.nil? || b.zero? || a.zero? ? nil : (up ? a / b : b / a) }
      margin = ranked.size > 1 ? ratio.(ranked[0][1], ranked[1][1]) : nil
      tied = ranked.size > 1 && ranked[0][1] == ranked[1][1]
      gap = rank && rank > 0 ? ratio.(ranked[0][1], rusp) : nil
      notes = m[:notes].map { |s, n| "#{s}: #{n.uniq.join(", ")}" }
      notes.unshift("noisy") if noisy
      missing = med.select { |_, v| v.nil? }.keys
      lead = tied ? ranked.select { |_, v| v == ranked[0][1] }.map(&:first).join(" = ") : ranked.dig(0, 0)
      winner = ranked.empty? ? "--" : (noisy ? "(#{lead})" : "**#{lead}**")
      lines << "| #{label} | #{winner} #{fmtv(ranked.dig(0, 1), unit)} | #{tied ? "tie" : margin ? format("%+.1f%%", (margin - 1) * 100) : "--"} | " \
               "#{rank ? "#{rank + 1} of #{ranked.size}" : (missing.include?("Rusp") ? "failed" : "--")} | #{fmtv(rusp, unit)} | " \
               "#{gap ? format("%.1f%%", (gap - 1) * 100) : (rank == 0 ? (tied ? "ties" : "wins") : "--")} | #{lmax.round(1)} | #{notes.join("; ")} |"
      losses << [group, label, ranked[0][0], gap, noisy, rusp.nil?] if rank.nil? || rank > 0
    end
  end
  lines << ""
  lines << "## Where Rusp loses, by size"
  lines << ""
  if losses.empty?
    lines << "Nowhere#{data.empty? ? " (no rows yet)" : ""}."
  else
    lines << "| # | Metric | Winner | Rusp's gap | |"
    lines << "|--:|---|---|--:|---|"
    losses.sort_by { |l| [l[5] ? 1 : 0, -(l[3] || 0)] }.each_with_index do |(g, label, win, gap, noisy, failed_r), i|
      lines << "| #{i + 1} | #{g}: #{label} | #{win} | #{gap ? format("%.1f%%", (gap - 1) * 100) : "--"} | " \
               "#{[failed_r ? "Rusp failed or missing" : nil, noisy ? "noisy" : nil].compact.join(", ")} |"
    end
  end
  lines << ""
  lines << "## Every server, medians"
  keys.group_by { |k| meta[k][0] }.sort_by { |_, ks| ks.first }.each do |group, ks|
    servers = ks.flat_map { |k| data[k][:vals].keys }.uniq
    servers = ["Rusp"] + (servers - ["Rusp"]).sort if servers.include?("Rusp")
    lines << ""
    lines << "**#{group}**"
    lines << ""
    lines << "| Metric | " + servers.join(" | ") + " |"
    lines << "|---|" + (["--:"] * servers.size).join("|") + "|"
    ks.each do |k|
      _, label, _, unit = meta[k]
      lines << "| #{label} | " + servers.map { |s| fmtv(median(data[k][:vals][s] || []), unit) }.join(" | ") + " |"
    end
  end
  unless failed.empty?
    lines << ""
    lines << "## Steps that failed or were skipped"
    lines << ""
    failed.each { |r| lines << "- #{r["session"]} round #{r["round"]} #{r["server"]}: #{r["status"]}" }
  end
  text = lines.join("\n") + "\n"
  File.write(opts[:out], text)
  puts text
end

# ---------------------------------------------------------------------------

if opts[:session]
  run_session(opts[:session], opts[:round] || 1, opts)
  exit 0
end
if opts[:report]
  report(opts)
  exit 0
end

opts[:force] = true if opts[:dry]
all = sessions(opts[:dry])
names = opts[:sessions] || all.keys
names.each { |n| abort "scoreboard: unknown session #{n} (#{all.keys.join(", ")})" unless all[n] }
if opts[:plan]
  total = 0
  names.each do |n|
    s = all[n]
    mins = s[:est]
    total += s[:once] ? mins : mins * opts[:rounds]
    puts format("%-18s ~%2d min %s  %s", n, mins, s[:once] ? "once (rounds inside)" : "per round  ", s[:servers].join(", "))
  end
  puts "#{names.size} sessions, ~#{total} min under the lock, each one lock acquisition of at most #{LOCK_MAX_MIN} min; " \
       "a session starts only at a 1-minute load under #{opts[:max_load]}."
  exit 0
end

abort "scoreboard: bench/lock.sh not found" unless LOCK_SH
FileUtils.mkdir_p(TMP)
if !opts[:resume] && File.exist?(opts[:store])
  old = opts[:store].sub(/\.jsonl\z/, "-#{Time.now.utc.strftime("%Y%m%d-%H%M%S")}.jsonl")
  FileUtils.mv(opts[:store], old)
  say "previous rows moved to #{old}"
end
done = File.exist?(opts[:store]) ? File.readlines(opts[:store]).filter_map { |l| JSON.parse(l) rescue nil }
                                       .select { |r| r["event"] == "session_done" && !!r["dry"] == opts[:dry] }
                                       .map { |r| [r["session"], r["round"]] } : []
build(names.flat_map { |n| all[n][:need] }.uniq, opts[:rebuild]) if opts[:build]

me = File.expand_path(__FILE__)
(1..opts[:rounds]).each do |round|
  names.each do |n|
    next if all[n][:once] && round > 1
    next if done.include?([n, round])
    waited = 0
    until load1 < opts[:max_load] || opts[:force]
      if waited >= opts[:wait_quiet]
        say "load #{load1} is not under #{opts[:max_load]} after #{waited} s; stopping. Finished sessions are kept: " \
            "ruby bench/scoreboard.rb --resume#{opts[:sessions] ? " --sessions #{opts[:sessions].join(",")}" : ""}"
        report(opts)
        exit 3
      end
      say "waiting for a quiet machine (load #{load1}, need < #{opts[:max_load]})" if (waited % 300).zero?
      sleep 30
      waited += 30
    end
    argv = ["ruby", me, "--session", n, "--round", round.to_s, "--store", opts[:store], "--rounds", opts[:rounds].to_s,
            "--campfire-cpus", opts[:campfire_cpus], "--rivals", RIVALS]
    argv << "--dry-run" if opts[:dry]
    system({ "LOCK_WAIT" => (opts[:wait_quiet] + 7200).to_s }, LOCK_SH, "run", *argv, chdir: ROOT) or
      say "session #{n} round #{round} exited with #{$?.exitstatus}"
  end
end
report(opts)
