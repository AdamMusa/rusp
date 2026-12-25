# Runs every server in the comparison through the same load generator and
# writes bench/results.md (or $RESULTS). Run under CRuby from the repository
# root, through the machine-wide benchmark lock:
#
#   bench/lock.sh run ruby bench/run.rb            # full run
#   DUR=3 bench/lock.sh run ruby bench/run.rb      # shorter
#   HIGH="" bench/lock.sh run ruby bench/run.rb    # without the 1,000/10,000-connection cells
#
# Each server serves the same three endpoints:
#   /           text/plain "Hello, World!"
#   /json       {"message":"Hello, World!"}   (serialized per request)
#   /users/:id  {"id":"42","name":"User 42"}  (dynamic route + JSON)
# and sends the same headers (Server, Date, Content-Type, Content-Length).
#
# Besides requests/second it records the CPU time the server burned (all of
# its processes), so the cost per request can be compared even where the
# load generator, sharing the machine, is the ceiling.
require "socket"
require "timeout"
require_relative "bench_lock"
require_relative "mem"
Encoding.default_external = Encoding::UTF_8

STARTED = []
# Servers run in their own process groups: kill the whole group, so no
# worker outlives an interrupted run.
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }

ROOT = File.expand_path("..", __dir__)
require_relative "rivals"
RIVALS = BenchRivals.root(ROOT) # competitor servers live in the main checkout (bench/rivals.rb)
BIN = File.join(ROOT, "bench/bin")
DUR = (ENV["DUR"] || "5").to_i
CONNS = (ENV["CONNS"] || "64").to_i
AFTER = (ENV["AFTER"] || "15").to_f
# The Rusp binary (bin/rusp build examples/hello/app.rb -o build/hello);
# RUSP_HELLO_BIN=path measures another build.
RUSP_HELLO = ENV["RUSP_HELLO_BIN"] || File.join(ROOT, "build/hello")
# The pinned Bun (bench/build.sh installs it), else the one on PATH.
LOCAL_BUN = File.join(RIVALS, "bench/bun-runtime/node_modules/.bin/bun")
BUN = File.executable?(LOCAL_BUN) ? File.realpath(LOCAL_BUN) : `command -v bun`.strip
PHOENIX_HELLO = File.join(RIVALS, "bench/phoenix-hello/_build/prod/rel/hello/bin/hello")
# The BEAM's RSS peaks while it boots and falls ~10 s later: idle RSS is taken after PHOENIX_SETTLE s (default 15).
PHOENIX_SETTLE = (ENV["PHOENIX_SETTLE"] || "15").to_f

# ONLY="Rusp,C" runs only the servers whose names contain one of these.
ONLY = (ENV["ONLY"] || "").split(",").map(&:strip).reject(&:empty?)
SERVERS = [
  { name: "Rusp (Spinel)", port: 7300, cmd: [RUSP_HELLO], env: { "PORT" => "7300" }, file: RUSP_HELLO },
  { name: "C (kqueue, hand-written)", port: 3001, cmd: [File.join(BIN, "c-kqueue")], file: File.join(BIN, "c-kqueue") },
  { name: "Go fasthttp", port: 3003, cmd: [File.join(BIN, "go-fasthttp")], file: File.join(BIN, "go-fasthttp") },
  { name: "Rust actix-web", port: 3004, cmd: [File.join(BIN, "rust-actix")], file: File.join(BIN, "rust-actix") },
  { name: "Go net/http", port: 3002, cmd: [File.join(BIN, "go-nethttp")], file: File.join(BIN, "go-nethttp") },
  # One process, one JavaScript thread (see bench/bun-hello/server.js).
  { name: "Bun (1 process)", port: 3005, cmd: [BUN, File.join(RIVALS, "bench/bun-hello/server.js")],
    env: { "PORT" => "3005" }, file: BUN },
  # Phoenix 1.8 on Bandit, a MIX_ENV=prod release (bench/build.sh phoenix).
  # Its "binary" is the release directory (ERTS, compiled BEAM files, start script).
  { name: "Phoenix (Bandit)", port: 3006, cmd: [PHOENIX_HELLO, "start"], env: { "PORT" => "3006" }, file: PHOENIX_HELLO,
    dir: File.expand_path("../..", PHOENIX_HELLO), settle: PHOENIX_SETTLE },
]
SERVERS.select! { |s| ONLY.any? { |o| s[:name].include?(o) } } unless ONLY.empty?
# Servers that are not built are skipped (bench/build.sh builds the baselines).
SERVERS.reject! do |s|
  missing = !File.executable?(s[:cmd][0])
  $stderr.puts "#{s[:name]}: not built (#{s[:cmd][0]}), skipped" if missing
  missing
end
PATHS = ["/", "/json", "/users/42"]
PIPES = [1, 16]
# High concurrency: `/json`, one request in flight, on this many keep-alive
# connections (HIGH="" skips these cells).
HIGH = (ENV["HIGH"] || "1000,10000").split(",").map(&:to_i).reject(&:zero?)
# Thousands of sockets on each side: lift the descriptor limit (children inherit it).
begin
  Process.setrlimit(:NOFILE, [65_536, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end

def tree(pid)
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  [pid] + kids.flat_map { |k| tree(k) }
end

def clock_secs(t)
  t.split(":").map(&:to_f).reverse.each_with_index.sum { |v, i| v * (60**i) }
end

# [user + system, user] CPU seconds of the processes.
def cpu_seconds(pids)
  out = `ps -o time=,utime= -p #{pids.join(",")} 2>/dev/null`
  tot = 0.0
  usr = 0.0
  out.each_line do |l|
    a, b = l.split
    next if b.nil?
    tot += clock_secs(a)
    usr += clock_secs(b)
  end
  [tot, usr]
end

def rss_mb(pids)
  `ps -o rss= -p #{pids.join(",")} 2>/dev/null`.split.sum(&:to_i) / 1024.0
end

def wait_port(port)
  Timeout.timeout(10) do
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
end

# Lets the client ports of earlier cells (TIME_WAIT, FIN_WAIT_2, ...) be
# released before a cell that opens thousands of connections (macOS has
# ~16k ephemeral ports).
def wait_time_wait(limit)
  90.times do
    # Every TCP control block, TIME_WAIT included (netstat run from a
    # script may not list TCP sockets at all).
    break if `sysctl -n net.inet.tcp.pcbcount 2>/dev/null`.to_i <= limit
    sleep 1
  end
end

def port_free?(port)
  TCPSocket.new("127.0.0.1", port).close
  false
rescue Errno::ECONNREFUSED
  true
end

rows = []
SERVERS.each do |s|
  abort "port #{s[:port]} is busy; stop whatever is on it first" unless port_free?(s[:port])
  # (warm, polled every 0.2 ms: see Mem.start_server)
  opts = { out: File::NULL, err: File::NULL, pgroup: true }
  pid, startup_ms = Mem.start_server(s[:env] || {}, [[s[:cmd][0], s[:cmd][0]], *s[:cmd][1..]], s[:port], opts)
  STARTED << pid
  # (s[:settle]: a VM whose RSS is still falling after boot is measured once it has settled.)
  sleep(s[:settle] || 0.5)
  idle_rss = rss_mb(tree(pid))
  idle_fp = Mem.footprint_mb(tree(pid))
  PIPES.each do |p|
    PATHS.each do |path|
      c0 = Mem.cpu_total(pid)
      out = IO.popen([File.join(BIN, "loadgen"), "-addr", "127.0.0.1:#{s[:port]}", "-path", path,
                      "-c", CONNS.to_s, "-p", p.to_s, "-d", "#{DUR}s", "-w", "1s"], &:read).force_encoding("UTF-8")
      c1 = Mem.cpu_total(pid)
      m = out.match(/requests=(\d+) errors=(\d+) rps=(\d+) p50=(\S+) p99=(\S+)/)
      raise "loadgen failed for #{s[:name]} #{path}: #{out}" unless m
      reqs = m[1].to_i
      # CPU includes the 1s warm-up; scale requests to match.
      total_reqs = reqs * (DUR + 1.0) / DUR
      us_per_req = (c1[0] - c0[0]) * 1e6 / total_reqs
      user_us = (c1[1] - c0[1]) * 1e6 / total_reqs
      rows << { server: s[:name], pipe: p, path: path, rps: m[3].to_i, errors: m[2].to_i,
                p50: m[4], p99: m[5], us_req: us_per_req, user_us: user_us }
      $stderr.puts format("%-26s p=%-2d %-10s %9d rps  p99=%-12s %.2f µs CPU/req (user %.2f)  errors=%s",
                          s[:name], p, path, m[3].to_i, m[5], us_per_req, user_us, m[2])
    end
  end
  busy_rss = rss_mb(tree(pid))
  busy_fp = Mem.footprint_mb(tree(pid))
  # AFTER s after the load (default 15; AFTER=0 skips): what an idle server
  # hands back once a burst is over.
  if AFTER > 0
    sleep AFTER
    s[:after_rss] = rss_mb(tree(pid))
    s[:after_fp] = Mem.footprint_mb(tree(pid))
  end
  HIGH.each do |conns|
    wait_time_wait(4000)
    c0 = Mem.cpu_total(pid)
    out = IO.popen([File.join(BIN, "loadgen"), "-addr", "127.0.0.1:#{s[:port]}", "-path", "/json",
                    "-c", conns.to_s, "-p", "1", "-d", "#{DUR}s", "-w", "1s"], &:read).force_encoding("UTF-8")
    c1 = Mem.cpu_total(pid)
    m = out.match(/requests=(\d+) errors=(\d+) rps=(\d+) p50=(\S+) p99=(\S+)/)
    row = { server: s[:name], conns: conns, rps: -1, errors: 0, p50: "failed", p99: "failed", us_req: -1.0, user_us: -1.0 }
    if m && m[1].to_i > 0
      total_reqs = m[1].to_i * (DUR + 1.0) / DUR
      row.merge!(rps: m[3].to_i, errors: m[2].to_i, p50: m[4], p99: m[5],
                 us_req: (c1[0] - c0[0]) * 1e6 / total_reqs, user_us: (c1[1] - c0[1]) * 1e6 / total_reqs)
    end
    rows << row
    $stderr.puts format("%-26s c=%-5d /json %9d rps  p99=%-12s %.2f µs CPU/req (user %.2f)  errors=%s",
                        s[:name], conns, row[:rps], row[:p99], row[:us_req], row[:user_us], row[:errors])
  end
  Process.kill("TERM", pid)
  begin
    Timeout.timeout(5) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("-KILL", pid)
    Process.wait(pid)
  end
  sleep 0.5
  s[:startup_ms] = startup_ms
  s[:idle_rss] = idle_rss
  s[:busy_rss] = busy_rss
  s[:idle_fp] = idle_fp
  s[:busy_fp] = busy_fp
  s[:size_mb] = s[:dir] ? IO.popen(["du", "-sk", s[:dir]], &:read).to_i / 1024.0 : File.size(s[:file]) / 1024.0 / 1024.0
end

cpu = `sysctl -n machdep.cpu.brand_string 2>/dev/null`.strip
cores = `sysctl -n hw.ncpu 2>/dev/null`.strip
OUT = ENV["RESULTS"] || File.join(ROOT, "bench/results.md")
File.open(OUT, "w") do |f|
  f.puts "# Benchmark results"
  f.puts
  f.puts "#{cpu}, #{cores} cores, #{`sw_vers -productVersion`.strip}. Load generator `bench/loadgen` on the same machine, " \
         "#{CONNS} keep-alive connections, #{DUR}s per cell after a 1s warm-up. Generated #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}. " \
         "CPU is all of the server's processes (user + system), per request; (user) is the part spent outside the kernel."
  f.puts
  PIPES.each do |p|
    f.puts "## #{p == 1 ? "No pipelining (one request in flight per connection)" : "Pipelined, #{p} requests in flight per connection"}"
    f.puts
    f.puts "| Server | " + PATHS.map { |x| "`#{x}` req/s" }.join(" | ") + " | " + PATHS.map { |x| "`#{x}` µs CPU/req (user)" }.join(" | ") + " | p99 `/json` |"
    f.puts "|---|" + (["--:"] * (PATHS.size * 2 + 1)).join("|") + "|"
    SERVERS.each do |s|
      cells = PATHS.map { |x| rows.find { |r| r[:server] == s[:name] && r[:pipe] == p && r[:path] == x && r[:conns].nil? } }
      f.puts "| #{s[:name]} | " + cells.map { |c| c[:rps].to_s.reverse.scan(/\d{1,3}/).join(",").reverse }.join(" | ") +
             " | " + cells.map { |c| format("%.2f (%.2f)", c[:us_req], c[:user_us]) }.join(" | ") + " | #{cells[1][:p99]} |"
    end
    f.puts
  end
  unless HIGH.empty?
    f.puts "## High concurrency (`/json`, one request in flight per connection)"
    f.puts
    f.puts "| Server | " + HIGH.map { |c| "#{c.to_s.reverse.scan(/\d{1,3}/).join(",").reverse} conns req/s | µs CPU/req (user) | p99" }.join(" | ") + " |"
    f.puts "|---|" + (["--:"] * (HIGH.size * 3)).join("|") + "|"
    SERVERS.each do |s|
      cells = HIGH.map { |c| rows.find { |r| r[:server] == s[:name] && r[:conns] == c } }
      f.puts "| #{s[:name]} | " + cells.map { |c|
        next "failed | - | -" if c.nil? || c[:rps] < 0
        "#{c[:rps].to_s.reverse.scan(/\d{1,3}/).join(",").reverse} | #{format("%.2f (%.2f)", c[:us_req], c[:user_us])} | #{c[:p99]}"
      }.join(" | ") + " |"
    end
    f.puts
  end
  f.puts "## Footprint"
  f.puts
  f.puts "RSS sums every process of the server (shared pages once per process); footprint is macOS phys_footprint, " \
         "the private dirty + compressed memory each process is charged for (bench/mem.rb)."
  f.puts
  f.puts "Startup: from spawn to the first answered request, the second start of the binary (the first one, untimed, " \
         "pays macOS's code-signature check), polled every 0.2 ms. RSS / footprint #{AFTER.round} s after load: once the 64-connection cells are over."
  f.puts
  f.puts "| Server | Binary | Startup to first response | RSS idle | RSS under load (64 conns) | RSS #{AFTER.round} s after load | Footprint idle | Footprint under load (64 conns) | Footprint #{AFTER.round} s after load |"
  f.puts "|---|--:|--:|--:|--:|--:|--:|--:|--:|"
  SERVERS.each do |s|
    f.puts format("| %s | %.1f MB | %.1f ms | %.1f MB | %.1f MB | %s | %.1f MB | %.1f MB | %s |", s[:name], s[:size_mb], s[:startup_ms], s[:idle_rss], s[:busy_rss],
                  s[:after_rss] ? format("%.1f MB", s[:after_rss]) : "-", s[:idle_fp], s[:busy_fp], s[:after_fp] ? format("%.1f MB", s[:after_fp]) : "-")
  end
  errs = rows.sum { |r| r[:errors] }
  f.puts
  f.puts "Errors across all runs: #{errs}."
end
puts File.read(OUT)
