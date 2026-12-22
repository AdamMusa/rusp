# WebSocket benchmark: the same Action Cable-protocol workload against
# Facet, Go (gorilla/websocket), Rust (tokio-tungstenite), Bun (built-in,
# uWebSockets) and Node (ws). Writes bench/ws_results.md.
#
#   ruby bench/ws_run.rb
require "socket"
require "timeout"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
BIN = File.join(ROOT, "bench/bin")
DUR = (ENV["DUR"] || "5").to_i
HOLD = (ENV["HOLD"] || "5000").to_i
STARTED = []
at_exit { STARTED.each { |pid| Process.kill("KILL", pid) rescue nil } }

SERVERS = [
  { name: "Facet (Spinel)", port: 7310, cmd: [File.join(ROOT, "build/wsbench")], env: { "PORT" => "7310" } },
  { name: "Go (gorilla/websocket)", port: 7311, cmd: [File.join(BIN, "ws-go")] },
  { name: "Rust (tokio-tungstenite)", port: 7312, cmd: [File.join(BIN, "ws-rust")] },
  { name: "Bun (uWebSockets)", port: 7313, cmd: ["bun", File.join(ROOT, "bench/ws-bun/server.js")] },
  { name: "Node (ws)", port: 7314, cmd: ["node", File.join(ROOT, "bench/ws-node/server.js")] },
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

def wsload(port, *args)
  IO.popen([File.join(BIN, "wsload"), "-addr", "127.0.0.1:#{port}", *args], err: [:child, :out], &:read).force_encoding("UTF-8")
end

def parse(out)
  m = out.match(/msgs=(\d+) rate=(\d+) p50=(\S+) p99=(\S+)/)
  raise "wsload failed: #{out}" unless m
  { msgs: m[1].to_i, rate: m[2].to_i, p50: m[3], p99: m[4] }
end

rows = {}
SERVERS.each do |s|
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
   ["fan1000w", ["-mode", "fanout", "-subs", "1000", "-w", "64"]]].each do |key, args|
    c0 = cpu_seconds(tree(pid))
    res = parse(wsload(s[:port], *args, "-d", "#{DUR}s"))
    c1 = cpu_seconds(tree(pid))
    res[:us] = (c1 - c0) * 1e6 / (res[:msgs] * (DUR + 1.0) / DUR)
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
  sleep 1
  r[:idle] = rss_mb(tree(pid))
  # Let client ports in TIME_WAIT expire first (macOS has ~16k ephemeral ports).
  sleep 1 while `netstat -an -p tcp 2>/dev/null`.scan(/TIME_WAIT/).size > 2000
  hold = IO.popen([File.join(BIN, "wsload"), "-addr", "127.0.0.1:#{s[:port]}", "-mode", "hold", "-n", HOLD.to_s, "-d", "8s"], err: [:child, :out])
  Timeout.timeout(120) { sleep 0.2 until (hold.gets.to_s.include?("holding")) }
  sleep 1
  r[:held] = rss_mb(tree(pid))
  r[:per_conn_kb] = (r[:held] - r[:idle]) * 1024.0 / HOLD
  $stderr.puts format("%-26s %d conns: %.1f MB (%.1f KB/conn)", s[:name], HOLD, r[:held], r[:per_conn_kb])
  hold.read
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
File.open(File.join(ROOT, "bench/ws_results.md"), "w") do |f|
  f.puts "# WebSocket benchmark results"
  f.puts
  f.puts "#{cpu}, #{`sysctl -n hw.ncpu`.strip} cores. Load generator `bench/wsload` (Go, gorilla/websocket) on the same machine, " \
         "#{DUR}s per cell after a 1s warm-up. Action Cable JSON protocol; every server parses the client's data and " \
         "re-serializes it. Generated #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}."
  f.puts
  f.puts "| Server | Echo msg/s (64 clients) | Echo p99 | Echo CPU µs/msg | Fan-out/s, 100 subs | Fan-out/s, 1,000 subs | Fan-out p99, 1,000 subs | Fan-out/s, 1,000 subs, 64 in flight | CPU µs/delivery | RSS idle | RSS with #{fmt.(HOLD)} sockets | KB per socket |"
  f.puts "|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|"
  SERVERS.each do |s|
    r = rows[s[:name]]
    f.puts "| #{s[:name]} | #{fmt.(r["echo"][:rate])} | #{r["echo"][:p99]} | #{format("%.1f", r["echo"][:us])} | #{fmt.(r["fan100"][:rate])} | #{fmt.(r["fan1000"][:rate])} | " \
           "#{r["fan1000"][:p99]} | #{fmt.(r["fan1000w"][:rate])} | #{format("%.2f", r["fan1000w"][:us])} | #{format("%.1f MB", r[:idle])} | #{format("%.1f MB", r[:held])} | #{format("%.1f", r[:per_conn_kb])} |"
  end
end
puts File.read(File.join(ROOT, "bench/ws_results.md"))
