# Startup and idle memory with counters the machine's load does not move:
# per server, ROUNDS interleaved cold starts (servers in turn, the order
# rotated each round), and for each
#
#   to the first answer   the server tree's CPU time, instructions and
#                         cycles (bench/bin/pidstat, kernel included), read
#                         the moment the first 200 arrives; wall time too
#   idle                  RSS and phys_footprint of the tree SETTLE s later
#                         (Rusp's solo watchdog starts at the first quiet
#                         moment), and the number of processes
#
# Medians (and min) per server; JSONL=path gets one row per start.
#
#   bench/lock.sh run ruby bench/startup_run.rb
#   ROUNDS=9 ONLY=Rusp,Rust,C bench/lock.sh run ruby bench/startup_run.rb
#   RUSP_HELLO_BIN=build/hello-x ruby bench/startup_run.rb   # another build
#   CRUD=1 ONLY=Rusp,Rust,C bench/lock.sh run ruby bench/startup_run.rb
#     # plus the CRUD servers (bench/crud), each started on a fresh copy of
#     # the seed and asked for /articles/1 (RUSP_CRUD_BIN: another build)
require "socket"
require "fileutils"
require "json"
require_relative "bench_lock"
require_relative "mem"
require_relative "rivals"

ROOT = File.expand_path("..", __dir__)
RIVALS = BenchRivals.root(ROOT)
BIN = File.join(ROOT, "bench/bin")
RIVAL_BIN = File.join(RIVALS, "bench/bin")
ROUNDS = (ENV["ROUNDS"] || "7").to_i
SETTLE = (ENV["SETTLE"] || "3").to_f
ONLY = (ENV["ONLY"] || "").split(",").map(&:strip).reject(&:empty?)
PIDSTAT = [File.join(BIN, "pidstat"), File.join(RIVAL_BIN, "pidstat")].find { |f| File.executable?(f) } or abort "no bench/bin/pidstat (cc -O2 -o bench/bin/pidstat bench/pidstat/pidstat.c)"
bin = ->(n) { [File.join(BIN, n), File.join(RIVAL_BIN, n)].find { |f| File.executable?(f) } }
LOCAL_BUN = File.join(RIVALS, "bench/bun-runtime/node_modules/.bin/bun")
BUN = File.executable?(LOCAL_BUN) ? File.realpath(LOCAL_BUN) : `command -v bun`.strip
PHX = File.join(RIVALS, "bench/phoenix-hello/_build/prod/rel/hello/bin/hello")
HELLO = ENV["RUSP_HELLO_BIN"] || File.join(ROOT, "build/hello")

SERVERS = [
  { name: "Rusp", port: 10_700, cmd: [HELLO], env: { "PORT" => "10700" } },
  { name: "C", port: 3001, cmd: [bin.("c-kqueue")] },
  { name: "Rust", port: 3004, cmd: [bin.("rust-actix")] },
  { name: "Go fasthttp", port: 3003, cmd: [bin.("go-fasthttp")] },
  { name: "Go net/http", port: 3002, cmd: [bin.("go-nethttp")] },
  { name: "Bun", port: 10_705, cmd: [BUN, File.join(RIVALS, "bench/bun-hello/server.js")], env: { "PORT" => "10705" } },
  { name: "Phoenix", port: 10_706, cmd: [PHX, "start"], env: { "PORT" => "10706" }, settle: 15 },
]
if ENV["CRUD"] == "1"
  seed = [File.join(ROOT, "bench/crud/seed.sqlite3"), File.join(RIVALS, "bench/crud/seed.sqlite3")].find { |f| File.exist?(f) } or
    abort "no bench/crud/seed.sqlite3 (ruby bench/crud/seed.rb)"
  crud = ENV["RUSP_CRUD_BIN"] || File.join(ROOT, "build/crud")
  SERVERS.concat([
    { name: "Rusp CRUD", port: 10_710, cmd: [crud] },
    { name: "C CRUD", port: 10_711, cmd: [bin.("crud-c")] },
    { name: "Rust CRUD", port: 10_712, cmd: [bin.("crud-rust")] },
  ].each { |s| s.merge!(seed: seed, path: "/articles/1", env: { "PORT" => s[:port].to_s }) })
end
SERVERS.select! { |s| s[:cmd][0] && File.executable?(s[:cmd][0]) }
SERVERS.select! { |s| ONLY.any? { |o| s[:name].start_with?(o) } } unless ONLY.empty?

def tree(pid)
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  [pid] + kids.flat_map { |k| tree(k) }
end

def counters(pids)
  v = IO.popen([PIDSTAT, *pids.map(&:to_s)], &:read).split.map(&:to_i)
  { cpu_ms: v[0] / 1e6, ins: v[1], cyc: v[2] }
end

def get200(port, path = "/")
  c = TCPSocket.new("127.0.0.1", port)
  c.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
  r = c.readpartial(4096)
  c.close
  r.start_with?("HTTP/1.1 200")
rescue SystemCallError, EOFError, IOError
  false
end

STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }

DB_DIR = File.join(ROOT, "tmp/startup-db")

def start(s)
  env = s[:env] || {}
  if s[:seed]
    # (a fresh copy of the seed each start: what a first start finds)
    FileUtils.mkdir_p(DB_DIR)
    db = File.join(DB_DIR, "#{s[:port]}.sqlite3")
    ["", "-wal", "-shm", "-journal"].each { |x| File.delete(db + x) if File.exist?(db + x) }
    FileUtils.cp(s[:seed], db)
    env = env.merge("CRUD_DB" => db)
  end
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  pid = Process.spawn(env, *s[:cmd], out: File::NULL, err: File::NULL, pgroup: true)
  STARTED << pid
  loop do
    break if get200(s[:port], s[:path] || "/")
    if Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0 > 30
      stop(pid)
      raise "#{s[:name]} gave no 200 within 30 s"
    end
    sleep 0.0002
  end
  c = counters(tree(pid))
  [pid, c.merge(wall_ms: (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000)]
end

def stop(pid)
  Process.kill("-KILL", pid) rescue nil
  Process.wait(pid) rescue nil
  sleep 0.3
end

med = ->(a) { a.empty? ? nil : a.sort[a.size / 2] }
rows = Hash.new { |h, k| h[k] = [] }
# Warm: macOS checks an executable's signature on its first exec.
SERVERS.select! do |s|
  pid, = start(s)
  stop(pid)
  true
rescue RuntimeError => e
  $stderr.puts "#{e.message}: skipped"
  false
end
ROUNDS.times do |r|
  SERVERS.rotate(r % SERVERS.size).each do |s|
    pid, c = start(s)
    sleep(s[:settle] || SETTLE)
    t = tree(pid)
    c[:rss] = `ps -o rss= -p #{t.join(",")}`.split.sum(&:to_i) / 1024.0
    c[:fp] = Mem.footprint_mb(t)
    c[:procs] = t.size
    c[:load1] = `sysctl -n vm.loadavg`.delete("{}").split.first.to_f
    stop(pid)
    rows[s[:name]] << c
    File.open(ENV["JSONL"], "a") { |f| f.puts(JSON.generate({ harness: "startup", server: s[:name], round: r + 1 }.merge(c))) } if ENV["JSONL"]
    $stderr.puts format("r%d %-12s cpu %.2f ms  ins %.2fM  cyc %.2fM  wall %.1f ms  rss %.2f  fp %.2f MB  procs %d  load %.0f",
                        r + 1, s[:name], c[:cpu_ms], c[:ins] / 1e6, c[:cyc] / 1e6, c[:wall_ms], c[:rss], c[:fp], c[:procs], c[:load1])
  end
end
puts "| Server | CPU to first answer, ms | instructions | cycles | wall, ms | idle RSS, MB (min) | idle footprint, MB (min) | processes |"
puts "|---|--:|--:|--:|--:|--:|--:|--:|"
rows.each do |n, a|
  g = ->(k) { a.map { |x| x[k] } }
  puts format("| %s | %.2f | %.2fM | %.2fM | %.1f | %.2f (%.2f) | %.2f (%.2f) | %d |", n, med.(g.(:cpu_ms)), med.(g.(:ins)) / 1e6, med.(g.(:cyc)) / 1e6,
              med.(g.(:wall_ms)), med.(g.(:rss)), g.(:rss).min, med.(g.(:fp)), g.(:fp).min, med.(g.(:procs)))
end
loads = rows.values.flatten.map { |x| x[:load1] }
puts "\n#{ROUNDS} rounds, medians; load average #{loads.min}-#{loads.max}."
