# WebSocket benchmark: the same Action Cable-protocol workload against
# Rusp, hand-written C, Go (gorilla/websocket), Rust (tokio-tungstenite),
# Bun (built-in, uWebSockets), Node (ws) and Phoenix (Bandit + PubSub). Writes bench/ws_results.md.
#
#   bench/lock.sh run ruby bench/ws_run.rb
#   DUR=2 HOLD=1000 bench/lock.sh run ruby bench/ws_run.rb -only C,Bun   # quick subset
#   BIG=0 bench/lock.sh run ruby bench/ws_run.rb    # without the 10,000-client cells
#
# A server whose binary is missing is skipped (build them with bench/build.sh).
require "socket"
require "timeout"
require_relative "bench_lock"
require_relative "mem"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
require_relative "rivals"
RIVALS = BenchRivals.root(ROOT) # competitor servers live in the main checkout (bench/rivals.rb)
BIN = File.join(ROOT, "bench/bin")
DUR = (ENV["DUR"] || "5").to_i
HOLD = (ENV["HOLD"] || "5000").to_i
STARTED = []
# High concurrency cells: echo with BIG clients, fan-out to BIG subscribers (BIG=0 skips them).
BIG = (ENV["BIG"] || "10000").to_i
begin
  Process.setrlimit(:NOFILE, [65_536, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end
# Servers run in their own process groups: kill the whole group, so no
# worker outlives an interrupted run (and answers the next run's port).
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }

ONLY = (i = ARGV.index("-only")) ? ARGV[i + 1].to_s.split(",") : nil
# Prefer the pinned Bun in bench/bun-runtime (bench/build.sh installs it).
LOCAL_BUN = File.join(RIVALS, "bench/bun-runtime/node_modules/.bin/bun")
BUN = File.executable?(LOCAL_BUN) ? LOCAL_BUN : "bun"

# The BEAM's RSS peaks while it boots and falls ~10 s later: idle RSS is taken after PHOENIX_SETTLE s (default 15).
PHOENIX_SETTLE = (ENV["PHOENIX_SETTLE"] || "15").to_f
SERVERS = [
  { name: "Rusp (Spinel)", port: (ENV["RUSP_PORT"] || "7310").to_i, cmd: [File.expand_path(ENV["RUSP_BIN"] || "build/wsbench", ROOT)],
    env: { "PORT" => ENV["RUSP_PORT"] || "7310" } },
  { name: "C (hand-written)", port: 7315, cmd: [File.join(BIN, "c-ws")] },
  { name: "Go (gorilla/websocket)", port: 7311, cmd: [File.join(BIN, "ws-go")] },
  { name: "Rust (tokio-tungstenite)", port: 7312, cmd: [File.join(BIN, "ws-rust")] },
  { name: "Bun (uWebSockets)", port: 7313, cmd: [BUN, File.join(RIVALS, "bench/ws-bun/server.js")] },
  { name: "Node (ws)", port: 7314, cmd: ["node", File.join(RIVALS, "bench/ws-node/server.js")] },
  # Phoenix 1.8 on Bandit: a WebSock handler speaking Action Cable, fan-out via Phoenix.PubSub (bench/build.sh phoenix).
  { name: "Phoenix (Bandit + PubSub)", port: 7316, cmd: [File.join(RIVALS, "bench/ws-phoenix/_build/prod/rel/cable/bin/cable"), "start"],
    settle: PHOENIX_SETTLE },
]

def tree(pid)
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  [pid] + kids.flat_map { |k| tree(k) }
end

def cpu_seconds(pids)
  `ps -o time= -p #{pids.join(",")} 2>/dev/null`.split.sum do |t|
    t.split(":").map(&:to_f).reverse.each_with_index.sum { |v, i| v * (60**i) }
  end
end

def rss_mb(pids)
  `ps -o rss= -p #{pids.join(",")} 2>/dev/null`.split.sum(&:to_i) / 1024.0
end

# RSS once it has stopped moving (a server that forks workers, or warms up
# after its port opens, is measured idle, not half-booted).
def settled_rss(pid)
  prev = rss_mb(tree(pid))
  10.times do
    sleep 0.5
    cur = rss_mb(tree(pid))
    return cur if (cur - prev).abs < 0.2
    prev = cur
  end
  prev
end

# Thousands of sockets per cell: wait until the client ports of earlier
# cells (TIME_WAIT, FIN_WAIT_2, ...) have been released (macOS has ~16k).
def wait_sockets(limit)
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

def wsload(port, *args)
  IO.popen([File.join(BIN, "wsload"), "-addr", "127.0.0.1:#{port}", *args], err: [:child, :out], &:read).force_encoding("UTF-8")
end

def parse(out)
  m = out.match(/msgs=(\d+) rate=(\d+) p50=(\S+) p99=(\S+)/)
  raise "wsload failed: #{out}" unless m
  { msgs: m[1].to_i, rate: m[2].to_i, p50: m[3], p99: m[4] }
end

SERVERS.select! { |s| ONLY.nil? || ONLY.any? { |o| s[:name].include?(o) } }
SERVERS.reject! do |s|
  exe = s[:cmd][0]
  missing = exe.include?("/") ? !File.executable?(exe) : !system("command -v #{exe} >/dev/null 2>&1")
  $stderr.puts "#{s[:name]}: not built (#{exe}), skipped" if missing
  missing
end

LOAD_BEFORE = `sysctl -n vm.loadavg 2>/dev/null`.strip
rows = {}
SERVERS.each do |s|
  abort "port #{s[:port]} is busy; stop whatever is on it first" unless port_free?(s[:port])
  argv = s[:cmd].size == 1 ? [[s[:cmd][0], s[:cmd][0]]] : s[:cmd] # argv form: no shell
  pid = Process.spawn(s[:env] || {}, *argv, out: File::NULL, err: File::NULL, pgroup: true)
  STARTED << pid
  Timeout.timeout(10) do
    begin
      TCPSocket.new("127.0.0.1", s[:port]).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
  sleep 1
  r = { idle: rss_mb(tree(pid)) }
  [["echo", ["-mode", "echo", "-c", "64"]],
   ["fan100", ["-mode", "fanout", "-subs", "100"]],
   ["fan1000", ["-mode", "fanout", "-subs", "1000"]],
   ["fan1000w", ["-mode", "fanout", "-subs", "1000", "-w", "64"]],
   *(BIG > 0 ? [["echobig", ["-mode", "echo", "-c", BIG.to_s]], ["fanbig", ["-mode", "fanout", "-subs", BIG.to_s]]] : [])].each do |key, args|
    # Client ports in TIME_WAIT from the last cell must expire before thousands more connect.
    wait_sockets(3000) if BIG > 0
    c0 = Mem.cpu_total(pid)[0]
    begin
      res = parse(wsload(s[:port], *args, "-d", "#{DUR}s"))
      c1 = Mem.cpu_total(pid)[0]
      res[:us] = (c1 - c0) * 1e6 / (res[:msgs] * (DUR + 1.0) / DUR)
    rescue RuntimeError => e
      # A server that cannot keep up (a message not delivered within the
      # load generator's deadline) fails that cell; the run goes on.
      $stderr.puts "#{s[:name]} #{key}: FAILED (#{e.message.lines.last.to_s.strip})"
      res = { msgs: 0, rate: -1, p50: "failed", p99: "failed", us: -1.0 }
    end
    r[key] = res
    $stderr.puts format("%-26s %-8s %10d msg/s  p50=%-12s p99=%-12s %.2f µs CPU/msg", s[:name], key, res[:rate], res[:p50], res[:p99], res[:us])
  end
  # Memory is measured on a fresh process, so no heap left from the
  # throughput runs is counted against the idle sockets.
  Process.kill("-TERM", pid) rescue nil
  begin
    Timeout.timeout(5) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("-KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  end
  STARTED.delete(pid)
  sleep 1
  pid = Process.spawn(s[:env] || {}, *argv, out: File::NULL, err: File::NULL, pgroup: true)
  STARTED << pid
  Timeout.timeout(10) do
    begin
      TCPSocket.new("127.0.0.1", s[:port]).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
  # (s[:settle]: a VM whose RSS is still falling after boot is measured once it has settled.)
  sleep(s[:settle] || 1)
  r[:idle] = settled_rss(pid)
  r[:idle_fp] = Mem.footprint_mb(tree(pid))
  # Let client ports in TIME_WAIT expire first (macOS has ~16k ephemeral ports).
  wait_sockets(2000)
  hold = IO.popen([File.join(BIN, "wsload"), "-addr", "127.0.0.1:#{s[:port]}", "-mode", "hold", "-n", HOLD.to_s, "-d", "12s"], err: [:child, :out])
  held = false
  said = +""
  begin
    Timeout.timeout(120) do
      while (line = hold.gets)
        said << line
        break if (held = line.include?("holding"))
      end
    end
  rescue Timeout::Error
    nil
  end
  if held
    sleep 1
    r[:held] = settled_rss(pid)
    r[:held_fp] = Mem.footprint_mb(tree(pid))
    r[:per_conn_kb] = (r[:held] - r[:idle]) * 1024.0 / HOLD
    $stderr.puts format("%-26s %d conns: %.1f MB (%.1f KB/conn)", s[:name], HOLD, r[:held], r[:per_conn_kb])
  else
    # The load generator could not open every socket (its output says why).
    r[:held] = -1.0
    r[:held_fp] = -1.0
    r[:per_conn_kb] = -1.0
    $stderr.puts "#{s[:name]} hold #{HOLD}: FAILED (#{said.lines.last.to_s.strip})"
  end
  Process.kill("KILL", hold.pid) rescue nil
  hold.close
  rows[s[:name]] = r
  Process.kill("-TERM", pid) rescue nil
  begin
    Timeout.timeout(5) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("-KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  end
  STARTED.delete(pid)
  sleep 1
end

fmt = ->(n) { n.to_s.reverse.scan(/\d{1,3}/).join(",").reverse }
cpu = `sysctl -n machdep.cpu.brand_string`.strip
OUT = ENV["RESULTS"] || File.join(ROOT, "bench/ws_results.md")
File.open(OUT, "w") do |f|
  f.puts "# WebSocket benchmark results"
  f.puts
  f.puts "#{cpu}, #{`sysctl -n hw.ncpu`.strip} cores. Load generator `bench/wsload` (Go, gorilla/websocket) on the same machine, " \
         "#{DUR}s per cell after a 1s warm-up. Action Cable JSON protocol; every server parses the client's data and " \
         "re-serializes it. Generated #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}; load average " \
         "#{LOAD_BEFORE} at the start, #{`sysctl -n vm.loadavg 2>/dev/null`.strip} at the end (other work on the machine skews " \
         "throughput far more than CPU per message)."
  f.puts
  big = BIG > 0 ? " Echo msg/s (#{fmt.(BIG)} clients) | Echo p99 (#{fmt.(BIG)}) | Echo CPU µs/msg (#{fmt.(BIG)}) | Fan-out/s, #{fmt.(BIG)} subs | Fan-out p99 (#{fmt.(BIG)}) | Fan-out CPU µs/delivery (#{fmt.(BIG)}) |" : ""
  f.puts "| Server | Echo msg/s (64 clients) | Echo p99 | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out p99, 100 subs | Fan-out/s, 1,000 subs | Fan-out p99, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | Fan-out p99, 64 in flight | CPU µs/delivery |#{big} RSS idle | RSS with #{fmt.(HOLD)} sockets | KB per socket | Footprint idle | Footprint with #{fmt.(HOLD)} sockets |"
  f.puts "|---|" + (["--:"] * (BIG > 0 ? 21 : 15)).join("|") + "|"
  SERVERS.each do |s|
    r = rows[s[:name]]
    rate = ->(c) { c[:rate] < 0 ? "failed" : fmt.(c[:rate]) }
    us = ->(c, f2) { c[:us] < 0 ? "failed" : format(f2, c[:us]) }
    bigc = BIG > 0 ? " #{rate.(r["echobig"])} | #{r["echobig"][:p99]} | #{us.(r["echobig"], "%.1f")} | #{rate.(r["fanbig"])} | #{r["fanbig"][:p99]} | #{us.(r["fanbig"], "%.2f")} |" : ""
    mb = ->(v) { v.to_f < 0 ? "failed" : format("%.1f MB", v.to_f) }
    f.puts "| #{s[:name]} | #{rate.(r["echo"])} | #{r["echo"][:p99]} | #{us.(r["echo"], "%.1f")} | #{rate.(r["fan100"])} | #{r["fan100"][:p99]} | #{rate.(r["fan1000"])} | " \
           "#{r["fan1000"][:p99]} | #{rate.(r["fan1000w"])} | #{r["fan1000w"][:p99]} | #{us.(r["fan1000w"], "%.2f")} |#{bigc} #{mb.(r[:idle])} | #{mb.(r[:held])} | " \
           "#{r[:per_conn_kb] < 0 ? "failed" : format("%.1f", r[:per_conn_kb])} | #{mb.(r[:idle_fp])} | #{mb.(r[:held_fp])} |"
  end
end
puts File.read(OUT)
