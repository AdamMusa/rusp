# Interleaved WebSocket rounds: the throughput cells of bench/ws_run.rb
# (no memory), every server once per round, the server order rotated
# from round to round, medians reported. Throughput on a shared machine
# moves with whatever else runs; interleaving spreads that over every
# server alike, and the instructions retired per message (all of a
# server's processes, kernel included: bench/bin/pidstat) hardly move.
#
#   bench/lock.sh run ruby bench/ws_rounds.rb                    # 3 rounds, every server
#   ROUNDS=5 CELLS=echo,fan100 bench/lock.sh run ruby bench/ws_rounds.rb -only Rusp,Bun
#   RUSPS="base=build/wsbench-base,new=build/wsbench,w4=build/wsbench RUSP_WORKER_SOCKETS=16" \
#     bench/lock.sh run ruby bench/ws_rounds.rb -only Rusp
#
# Rusp listens on PORT_BASE (default 8900), each variant past the first on
# PORT_BASE+10+i; every rival on its own fixed port (one server at a time),
# except that an explicit PORT_BASE also moves the two that read PORT (C to
# PORT_BASE+5, Phoenix to PORT_BASE+6). JSONL=path also writes one JSON row
# per cell and round (bench/jsonl.rb).
require "socket"
require "timeout"
require_relative "bench_lock"
require_relative "rivals"
require_relative "jsonl"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
RIVALS = BenchRivals.root(ROOT) # competitor servers live in the main checkout (bench/rivals.rb)
BIN = File.join(ROOT, "bench/bin")
DUR = (ENV["DUR"] || "5").to_i
ROUNDS = (ENV["ROUNDS"] || "3").to_i
BIG = (ENV["BIG"] || "10000").to_i
PB = (ENV["PORT_BASE"] || "8900").to_i
begin
  Process.setrlimit(:NOFILE, [65_536, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end
STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }

ONLY = (i = ARGV.index("-only")) ? ARGV[i + 1].to_s.split(",") : nil
LOCAL_BUN = File.join(RIVALS, "bench/bun-runtime/node_modules/.bin/bun")
BUN = File.executable?(LOCAL_BUN) ? LOCAL_BUN : "bun"

# RUSPS: comma-separated "name=binary[ VAR=value...]" (environment per variant).
facets = (ENV["RUSPS"] || "Rusp=build/wsbench").split(",").each_with_index.map do |spec, i|
  kv, *vars = spec.split
  name, path = kv.split("=", 2)
  name = "Rusp #{name}" unless name.start_with?("Rusp")
  port = i.zero? ? PB : PB + 10 + i
  env = vars.to_h { |v| v.split("=", 2) }.merge("PORT" => port.to_s)
  { name: name, port: port, cmd: [File.expand_path(path, ROOT)], env: env }
end
# The rivals run as written, on their own ports (Go 7311, Rust 7312, Bun
# 7313, Node 7314; C and Phoenix read PORT and default to 7315 and 7316).
SERVERS = facets + [
  { name: "C", port: 7315, cmd: [File.join(BIN, "c-ws")] },
  { name: "Go", port: 7311, cmd: [File.join(BIN, "ws-go")] },
  { name: "Rust", port: 7312, cmd: [File.join(BIN, "ws-rust")] },
  { name: "Bun", port: 7313, cmd: [BUN, File.join(RIVALS, "bench/ws-bun/server.js")] },
  { name: "Node", port: 7314, cmd: ["node", File.join(RIVALS, "bench/ws-node/server.js")] },
  { name: "Phoenix", port: 7316, cmd: [File.join(RIVALS, "bench/ws-phoenix/_build/prod/rel/cable/bin/cable"), "start"], boot: 4 },
].each { |s| s[:env] ||= {} }
unless ENV["PORT_BASE"].to_s.empty?
  { "C" => PB + 5, "Phoenix" => PB + 6 }.each do |name, port|
    s = SERVERS.find { |x| x[:name] == name }
    s[:port] = port
    s[:env]["PORT"] = port.to_s
  end
end

ALL_CELLS = {
  "echo" => ["-mode", "echo", "-c", "64"],
  "echo1k" => ["-mode", "echo", "-c", "1000"],
  "fan100" => ["-mode", "fanout", "-subs", "100"],
  "fan1000" => ["-mode", "fanout", "-subs", "1000"],
  "fan1000w" => ["-mode", "fanout", "-subs", "1000", "-w", "64"],
  "echobig" => ["-mode", "echo", "-c", BIG.to_s],
  "fanbig" => ["-mode", "fanout", "-subs", BIG.to_s],
}
CELLS = ENV["CELLS"] ? ENV["CELLS"].split(",") : ALL_CELLS.keys.reject { |k| BIG <= 0 && k.end_with?("big") }

def tree(pid)
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  [pid] + kids.flat_map { |k| tree(k) }
end

# pid => [cpu_ns, instructions, cycles] for the live ones.
def stat(pids)
  IO.popen([File.join(BIN, "pidstat"), "-p", *pids.map(&:to_s)], &:read).lines.to_h do |l|
    pid, *v = l.split.map(&:to_i)
    [pid, v]
  end
end

# What the processes did between two stats: a worker that started in
# between counts from zero; one that exited (an idle on-demand worker
# retiring) is left out rather than subtracted.
def delta(a, b)
  b.each_with_object([0, 0, 0]) do |(pid, v), d|
    base = a[pid] || [0, 0, 0]
    3.times { |k| d[k] += v[k] - base[k] }
  end
end

def wait_sockets(limit)
  90.times do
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

def dur_ms(s)
  return nil if s.nil? || s == "failed"
  m = s.match(/\A([\d.]+)(ns|µs|us|ms|s)\z/) or return nil
  m[1].to_f * { "ns" => 1e-6, "µs" => 1e-3, "us" => 1e-3, "ms" => 1.0, "s" => 1000.0 }[m[2]]
end

def start(s)
  abort "port #{s[:port]} is busy; stop whatever is on it first" unless port_free?(s[:port])
  argv = s[:cmd].size == 1 ? [[s[:cmd][0], s[:cmd][0]]] : s[:cmd]
  pid = Process.spawn(s[:env], *argv, out: File::NULL, err: File::NULL, pgroup: true)
  STARTED << pid
  Timeout.timeout(20) do
    begin
      TCPSocket.new("127.0.0.1", s[:port]).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
  sleep(s[:boot] || 1)
  pid
end

def stop(pid)
  Process.kill("-TERM", pid) rescue nil
  begin
    Timeout.timeout(5) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("-KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  end
  STARTED.delete(pid)
end

SERVERS.select! { |s| ONLY.nil? || ONLY.any? { |o| s[:name].include?(o) } }
SERVERS.reject! do |s|
  exe = s[:cmd][0]
  missing = exe.include?("/") ? !File.executable?(exe) : !system("command -v #{exe} >/dev/null 2>&1")
  $stderr.puts "#{s[:name]}: not built (#{exe}), skipped" if missing
  missing
end
abort "bench/bin/pidstat missing: bench/build.sh pidstat" unless File.executable?(File.join(BIN, "pidstat"))
$stderr.puts "nice #{Process.getpriority(Process::PRIO_PROCESS, 0)}; load #{`sysctl -n vm.loadavg`.strip}"

res = Hash.new { |h, k| h[k] = Hash.new { |h2, k2| h2[k2] = [] } }
ROUNDS.times do |round|
  order = SERVERS.rotate(round % SERVERS.size)
  order.each do |s|
    pid = start(s)
    CELLS.each do |cell|
      wait_sockets(3000)
      pids = tree(pid)
      a = stat(pids)
      out = IO.popen([File.join(BIN, "wsload"), "-addr", "127.0.0.1:#{s[:port]}", *ALL_CELLS[cell], "-d", "#{DUR}s"],
                     err: [:child, :out], &:read).force_encoding("UTF-8")
      b = delta(a, stat(pids | tree(pid)))
      m = out.match(/msgs=(\d+) rate=(\d+) p50=(\S+) p99=(\S+)/)
      r = if m
            msgs = m[1].to_i * (DUR + 1.0) / DUR # the warm-up second ran at about the same rate
            { rate: m[2].to_i, p50: dur_ms(m[3]), p99: dur_ms(m[4]),
              us: b[0] / 1e3 / msgs, ins: b[1] / msgs, cyc: b[2] / msgs }
          else
            $stderr.puts "#{s[:name]} #{cell}: FAILED (#{out.lines.last.to_s.strip})"
            { rate: 0, p50: nil, p99: nil, us: nil, ins: nil, cyc: nil }
          end
      res[s[:name]][cell] << r
      BenchJSONL.emit("ws", server: s[:name], cell: cell, rate: r[:rate], p50_ms: r[:p50], p99_ms: r[:p99],
                            us_msg: r[:us]&.round(3), ins_msg: r[:ins]&.round)
      $stderr.puts format("r%d %-14s %-8s %9d/s p50=%8.3fms p99=%8.3fms %6.2fµs %8.0f ins %8.0f cyc", round + 1, s[:name], cell,
                          r[:rate], r[:p50] || -1, r[:p99] || -1, r[:us] || -1, r[:ins] || -1, r[:cyc] || -1)
    end
    stop(pid)
    sleep 0.5
  end
end

def med(a)
  a = a.compact.sort
  return nil if a.empty?
  a[a.size / 2]
end

fmt = ->(n) { n.nil? ? "--" : n.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse }
ms = ->(v) { v.nil? ? "--" : (v < 10 ? format("%.2f", v) : format("%.1f", v)) }
lines = []
lines << "Interleaved rounds: #{ROUNDS} x #{DUR}s per cell, medians; #{`sysctl -n machdep.cpu.brand_string`.strip}; " \
         "load #{`sysctl -n vm.loadavg`.strip} at the end; #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}."
CELLS.each do |cell|
  lines << ""
  lines << "**#{cell}** (#{ALL_CELLS[cell].join(" ")})"
  lines << ""
  lines << "| Server | msg/s | p50 ms | p99 ms | CPU µs/msg | instructions/msg | cycles/msg |"
  lines << "|---|--:|--:|--:|--:|--:|--:|"
  SERVERS.each do |s|
    rs = res[s[:name]][cell]
    lines << "| #{s[:name]} | #{fmt.(med(rs.map { |r| r[:rate] }))} | #{ms.(med(rs.map { |r| r[:p50] }))} | #{ms.(med(rs.map { |r| r[:p99] }))} | " \
             "#{(u = med(rs.map { |r| r[:us] })) ? format("%.2f", u) : "--"} | #{fmt.(med(rs.map { |r| r[:ins] }))} | #{fmt.(med(rs.map { |r| r[:cyc] }))} |"
  end
end
text = lines.join("\n") + "\n"
File.write(ENV["OUT"], text) if ENV["OUT"]
puts text
