# Extreme-concurrency benchmark: WebSocket fan-out, idle sockets, many
# channels and HTTP keep-alive with 10k to 500k connections, against
# Rusp and the same rivals as bench/ws_run.rb. One invocation is one
# step (one scenario at one N); results are appended to
# bench/scale_results.jsonl and bench/scale_results.md is rebuilt from it.
#
#   bench/lock.sh run ruby bench/scale_run.rb fanout 10000
#   bench/lock.sh run ruby bench/scale_run.rb idle 100000 -only Rusp,C
#   bench/lock.sh run ruby bench/scale_run.rb channels 50000 -channels 500
#   bench/lock.sh run ruby bench/scale_run.rb http 50000 -only Rusp
#   ruby bench/scale_run.rb plan 500000        # dry run: limits and the memory it would take
#   ruby bench/scale_run.rb report             # rebuild the .md from the .jsonl
#
# Options (flags or environment):
#   -only A,B        servers whose name contains A or B
#   (each server on its own single port, as written: the rivals are run
#    unmodified; Rusp on PORT=44100. Beyond one source address's
#    ephemeral range, clients spread over the lo0 aliases instead.)
#   -src 127.0.0.2-9 client source addresses (lo0 aliases); "" = kernel's choice
#   -lports 20000-43999  client local ports bound explicitly with SO_REUSEPORT,
#                    so each (source, port) pair is reused for every server port
#   -procs K         client processes (default N / 25,000, at least 2)
#   -rates 1,10,100  fan-out: broadcasts per second, one measured window each
#   -dur S           seconds per measured window (default 10; idle: HOLD=60)
#   -channels K      channels scenario: number of rooms (default N / 100)
#   -hold S          idle scenario: seconds to hold (default 60)
#   -scale_jsonl P   append the step's rows to P instead of bench/scale_results.jsonl
#                    (and rebuild no .md); JSONL=path also gets them (bench/jsonl.rb)
#
# The client is bench/bin/scaleload (C, kqueue; bench/scaleload/scaleload.c).
# A memory watchdog stops a step when the machine runs short (memory
# pressure critical, or swap growing past SWAP_LIMIT_MB, default 3072)
# and records the server as failed at that N.
require "socket"
require "json"
require "timeout"
require_relative "mem"
require_relative "jsonl"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
require_relative "rivals"
RIVALS = BenchRivals.root(ROOT) # competitor servers live in the main checkout (bench/rivals.rb)
BIN = File.join(ROOT, "bench/bin")
def opt(name, default)
  i = ARGV.index("-#{name}")
  return ARGV[i + 1] if i
  ENV[name.upcase] || default
end

OWN_JSONL = opt("scale_jsonl", nil)
JSONL = OWN_JSONL || File.join(ROOT, "bench/scale_results.jsonl")
MD = File.join(ROOT, "bench/scale_results.md")

SCENARIO = ARGV[0].to_s
N = ARGV[1].to_i
RUSP_PORT = opt("rusp_port", "44100").to_i
$sport = RUSP_PORT # the port of the server being measured
SRC = opt("src", "127.0.0.2-9")
LPORTS = opt("lports", "20000-43999")
DUR = opt("dur", "10").to_f
HOLD = opt("hold", "60").to_f
RATES = opt("rates", "1").split(",").map(&:to_i)
ONLY = (o = opt("only", nil)) ? o.split(",") : nil
SWAP_LIMIT_MB = opt("swap_limit_mb", "3072").to_f
LOCAL_BUN = File.join(RIVALS, "bench/bun-runtime/node_modules/.bin/bun")
BUN = File.executable?(LOCAL_BUN) ? LOCAL_BUN : "bun"

# The rivals exactly as written (bench/ws_run.rb's servers, their own
# ports; C and Phoenix read PORT). rooms: false = one fixed stream, so the
# many-channel scenario is "not supported as written".
SERVERS = [
  # A fixed pool of 8 workers (on-demand workers would fork them under load).
  { name: "Rusp", port: RUSP_PORT, rooms: true, cmd: [File.join(ROOT, opt("rusp_bin", "build/wsbench"))],
    env: { "PORT" => RUSP_PORT.to_s, "RUSP_WORKERS" => "8" } },
  # The rivals send no heartbeat; Rusp sends the subprotocol's (a ping to
  # every socket every 3 s). The same build with it off:
  { name: "Rusp-noping", port: RUSP_PORT, rooms: true, cmd: [File.join(ROOT, opt("rusp_bin", "build/wsbench"))],
    env: { "PORT" => RUSP_PORT.to_s, "RUSP_WORKERS" => "8", "RUSP_CABLE_PING_MS" => "0" } },
  # As shipped: no setting but the port.
  { name: "Rusp-default", port: RUSP_PORT, rooms: true, cmd: [File.join(ROOT, opt("rusp_bin", "build/wsbench"))],
    env: { "PORT" => RUSP_PORT.to_s } },
  { name: "C", port: 7315, cmd: [File.join(BIN, "c-ws")], env: { "PORT" => "7315" } },
  { name: "Rust", port: 7312, cmd: [File.join(BIN, "ws-rust")] },
  { name: "Go", port: 7311, cmd: [File.join(BIN, "ws-go")] },
  { name: "Bun", port: 7313, cmd: [BUN, File.join(RIVALS, "bench/ws-bun/server.js")] },
  { name: "Node", port: 7314, cmd: ["node", "--max-old-space-size=16384", File.join(RIVALS, "bench/ws-node/server.js")] },
  # +Q: the BEAM's port limit (default 65,536) caps sockets otherwise.
  { name: "Phoenix", port: 7316, cmd: [File.join(RIVALS, "bench/ws-phoenix/_build/prod/rel/cable/bin/cable"), "start"],
    env: { "PORT" => "7316", "ELIXIR_ERL_OPTIONS" => "+Q 4194304" } },
].freeze

# The HTTP scenario: the hello-world servers of bench/run.rb, "/" (13-byte text).
PHOENIX_HELLO = File.join(RIVALS, "bench/phoenix-hello/_build/prod/rel/hello/bin/hello")
HTTP_SERVERS = [
  { name: "Rusp", port: RUSP_PORT, cmd: [File.join(ROOT, opt("rusp_hello_bin", "build/hello"))],
    env: { "PORT" => RUSP_PORT.to_s, "RUSP_WORKERS" => "8", "RUSP_KEEPALIVE_TIMEOUT_MS" => "600000" } },
  # The same with elastic workers off (every worker accepts; no idle
  # connections passed between workers).
  { name: "Rusp-static", port: RUSP_PORT, cmd: [File.join(ROOT, opt("rusp_hello_bin", "build/hello"))],
    env: { "PORT" => RUSP_PORT.to_s, "RUSP_WORKERS" => "8", "RUSP_ELASTIC" => "0", "RUSP_KEEPALIVE_TIMEOUT_MS" => "600000" } },
  # As shipped: no setting but the port.
  { name: "Rusp-default", port: RUSP_PORT, cmd: [File.join(ROOT, opt("rusp_hello_bin", "build/hello"))],
    env: { "PORT" => RUSP_PORT.to_s } },
  { name: "C", port: 3001, cmd: [File.join(BIN, "c-kqueue")] },
  { name: "Rust", port: 3004, cmd: [File.join(BIN, "rust-actix")] },
  { name: "Go", port: 3003, cmd: [File.join(BIN, "go-fasthttp")] },
  { name: "Go net/http", port: 3002, cmd: [File.join(BIN, "go-nethttp")] },
  { name: "Bun", port: 3005, cmd: [BUN, File.join(RIVALS, "bench/bun-hello/server.js")], env: { "PORT" => "3005" } },
  { name: "Phoenix", port: 3006, cmd: [PHOENIX_HELLO, "start"], env: { "PORT" => "3006", "ELIXIR_ERL_OPTIONS" => "+Q 4194304" } },
].freeze

STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }
begin
  Process.setrlimit(:NOFILE, [1_100_000, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end

def sysctl(k) = `sysctl -n #{k} 2>/dev/null`.strip

# Free-ish memory in MB: free + inactive + speculative + purgeable pages.
def avail_mb
  vm = `vm_stat`
  page = vm[/page size of (\d+)/, 1].to_i
  %w[free inactive speculative purgeable].sum { |k| vm[/Pages #{k}:\s+(\d+)/, 1].to_i } * page / 1048576.0
end

def swap_used_mb = sysctl("vm.swapusage")[/used = ([\d.]+)M/, 1].to_f
def mbuf_denied = `netstat -m 2>/dev/null`[/(\d+) requests for memory denied/, 1].to_i
# Packets sent on lo0 but never received: loopback drops (its input queue,
# net.link.generic.system.rcvq_maxlen, overflowing); TCP retransmits them
# after its timer.
def lo0_lost
  f = `netstat -I lo0 -n 2>/dev/null`.lines.find { |l| l.include?("<Link") }.to_s.split
  i = f.index { |x| x.start_with?("<Link") }
  i && f.size > i + 3 ? f[i + 3].to_i - f[i + 1].to_i : 0
end
def pressure = sysctl("kern.memorystatus_vm_pressure_level").to_i # 1 normal, 2 warn, 4 critical

def cpu_seconds(pids)
  return 0.0 if pids.empty?
  `ps -o time= -p #{pids.join(",")} 2>/dev/null`.split.sum do |t|
    t.split(":").map(&:to_f).reverse.each_with_index.sum { |v, i| v * (60**i) }
  end
end

def port_open?(port)
  TCPSocket.new("127.0.0.1", port).close
  true
rescue SystemCallError
  false
end

def fmt(n) = n.to_i.to_s.reverse.scan(/\d{1,3}/).join(",").reverse

# Histogram [[upper_us, count], ...] merged; percentile in µs.
def pct(hist, q)
  total = hist.sum { |_, c| c }
  return nil if total.zero?
  want = (total * q).ceil
  acc = 0
  hist.sort_by(&:first).each do |v, c|
    acc += c
    return v if acc >= want
  end
  hist.map(&:first).max
end

def ms(us) = us.nil? ? "-" : (us >= 1_000_000 ? format("%.2f s", us / 1e6) : format("%.1f ms", us / 1000.0))

class Client
  attr_reader :pid, :io, :lines

  def initialize(args)
    @io = IO.popen([File.join(BIN, "scaleload"), *args], "r+", err: [:child, :out])
    @pid = @io.pid
    @lines = []
  end

  def say(cmd)
    @io.puts(cmd)
    @io.flush
  rescue Errno::EPIPE, IOError
    nil
  end

  # Next line (or nil after `timeout` seconds).
  def line(timeout)
    return nil unless IO.select([@io], nil, nil, timeout)
    l = @io.gets
    @lines << l if l
    l
  end

  def stats
    say("stats")
    while (l = line(60))
      return JSON.parse(l) if l.start_with?("{")
    end
    nil
  end

  def quit
    say("quit")
    Timeout.timeout(10) { Process.wait(@pid) } rescue (Process.kill("KILL", @pid) rescue nil)
    @io.close rescue nil
  end
end

# Samples server memory and the machine while a step runs.
class Watch
  attr_reader :peak_rss, :peak_fp, :reason, :client_peak_rss

  def initialize(server_pid, clients)
    @server_pid = server_pid
    @clients = clients
    @peak_rss = 0.0
    @peak_fp = 0.0
    @client_peak_rss = 0.0
    @swap0 = swap_used_mb
    @reason = nil
    @fp_every = 0
  end

  def sample
    pids = Mem.tree(@server_pid)
    rss = Mem.rss_mb(pids)
    @peak_rss = rss if rss > @peak_rss
    if (@fp_every += 1) % 3 == 1 # footprint(1) is slower: every third sample
      fp = Mem.footprint_mb(pids)
      @peak_fp = fp if fp > @peak_fp
    end
    c = Mem.rss_mb(@clients.map(&:pid))
    @client_peak_rss = c if c > @client_peak_rss
    if pressure >= 4
      @reason = "memory pressure critical (avail #{avail_mb.round} MB)"
    elsif swap_used_mb - @swap0 > SWAP_LIMIT_MB
      @reason = "swap grew #{(swap_used_mb - @swap0).round} MB"
    end
    @reason
  end

  # Sleeps `secs`, sampling every second; false if the watchdog fired.
  def sleep_watch(secs)
    t_end = Time.now + secs
    while Time.now < t_end
      return false if sample
      sleep [1.0, t_end - Time.now].min.clamp(0.0, 1.0)
    end
    true
  end
end

def start_server(s)
  env = s[:env] || {}
  argv = s[:cmd].size == 1 ? [[s[:cmd][0], s[:cmd][0]]] : s[:cmd]
  log = File.open(File.join(ROOT, "tmp", "scale-#{s[:name].tr("/ ", "__")}.log"), "w")
  pid = Process.spawn(env, *argv, out: log, err: log, pgroup: true)
  STARTED << pid
  Timeout.timeout(60) do
    sleep 0.1 until port_open?(s[:port])
  end
  sleep 1
  pid
end

def stop_server(pid)
  Process.kill("-TERM", pid) rescue nil
  begin
    Timeout.timeout(10) { Process.wait(pid) }
  rescue Timeout::Error
    Process.kill("-KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  end
  Process.kill("-KILL", pid) rescue nil # stragglers in the group
  STARTED.delete(pid)
end

def wait_ports_closed
  60.times do
    break unless port_open?($sport)
    sleep 0.5
  end
end

def procs_for(n) = (opt("procs", nil) || [[(n + 12_499) / 12_500, 2].max, 40].min).to_i

# Opens n connections over `procs` client processes; waits until every
# process reports ready (or the watchdog fires). Returns [clients, info].
def connect_all(mode, n, watch_holder, extra = [])
  procs = procs_for(n)
  per = (n + procs - 1) / procs
  clients = []
  off = 0
  procs.times do
    k = [per, n - off].min
    break if k <= 0
    args = ["-mode", mode, "-n", k.to_s, "-offset", off.to_s, "-ports", $sport.to_s, "-conc", "256", *extra]
    args += ["-src", SRC] unless SRC.empty?
    args += ["-lports", LPORTS] unless LPORTS.empty?
    clients << Client.new(args)
    off += k
  end
  t0 = Time.now
  ready = {}
  watch = watch_holder.call(clients)
  last_sample = Time.now
  deadline = t0 + [120, n / 500.0].max
  progress = {}
  t99 = nil
  until ready.size == clients.size || Time.now > deadline
    clients.each do |c|
      next if ready[c]
      while (l = c.line(0))
        ready[c] = l if l.start_with?("ready")
        progress[c] = l[/connected=(\d+)/, 1].to_i if l.start_with?("progress", "ready")
      end
    end
    # (Time to 99%: a few stragglers in a TCP retransmission backoff do
    # not stand for the rate.)
    t99 ||= Time.now - t0 if progress.values.sum >= n * 0.99
    if Time.now - last_sample >= 1
      last_sample = Time.now
      break if watch.sample
    end
    sleep 0.05
  end
  secs = Time.now - t0
  conn = ready.values.sum { |l| l[/connected=(\d+)/, 1].to_i }
  failed = ready.values.sum { |l| l[/failed=(\d+)/, 1].to_i }
  # A client not done by the deadline: what it reported so far counts as
  # connected, the rest of its share as not connected.
  clients.each do |c|
    next if ready[c]
    got = progress[c].to_i
    conn += got
    failed += [per - got, 0].max
  end
  t99 ||= secs
  [clients, watch, { connected: conn, failed: failed, connect_s: secs.round(2), connect_rate: (conn / secs).round,
                     connect99_s: t99.round(2), connect_rate99: (n * 0.99 / t99).round }]
end

def merge_stats(stats)
  hist = Hash.new(0)
  ids = Hash.new { |h, k| h[k] = [0, 0] }
  tot = Hash.new(0)
  stats.compact.each do |s|
    %w[deliveries responses http_errors pings lost connected].each { |k| tot[k] += s[k].to_i }
    tot["max_us"] = [tot["max_us"], s["max_us"].to_i].max
    s["hist"].each { |v, c| hist[v] += c }
    s["ids"].each do |id, cnt, last_us|
      e = ids[id]
      e[0] += cnt
      e[1] = last_us if last_us > e[1]
    end
  end
  [tot, hist.to_a, ids]
end

def plan(n)
  ports = 1
  srcs = SRC.empty? ? 1 : SRC.split(",").sum { |x| x.include?("-") ? (x.split("-")[1].to_i - x.split(".")[3].to_i + 1) : 1 }
  lp = LPORTS.empty? ? 0 : (LPORTS.split("-")[1].to_i - LPORTS.split("-")[0].to_i + 1)
  eph = sysctl("net.inet.ip.portrange.last").to_i - sysctl("net.inet.ip.portrange.first").to_i + 1
  tuples = lp > 0 ? ports * srcs * lp : srcs * eph
  need_files = 2 * n + 20_000
  per_proc = n # a single-process server holds every socket
  puts "Plan for #{fmt(n)} connections:"
  checks = [
    ["4-tuples (#{ports} server ports x #{srcs} sources x #{lp > 0 ? "#{fmt(lp)} bound ports" : "#{fmt(eph)} ephemeral"})", tuples, n],
    ["kern.maxfiles (both ends + #{fmt(sysctl("kern.num_files"))} open now)", sysctl("kern.maxfiles").to_i - sysctl("kern.num_files").to_i, 2 * n],
    ["kern.maxfilesperproc (one-process servers: C, Rust, Go, Bun, Node, BEAM)", sysctl("kern.maxfilesperproc").to_i, per_proc + 100],
    ["kern.ipc.somaxconn (accept backlog per port)", sysctl("kern.ipc.somaxconn").to_i, 1024],
  ]
  checks.each { |name, have, want| printf("  %-90s have %12s need %12s  %s\n", name, fmt(have), fmt(want), have >= want ? "ok" : "SHORT") }
  kernel = n * 2 * 1.8 / 1024 # ~1.8 KB of socket, inpcb and tcpcb per descriptor, idle buffers empty
  client = n * 0.16 / 1024
  puts format("  memory estimate: kernel %.1f GB (both ends), client %.2f GB, server per KB/socket: %.1f GB per 1 KB",
              kernel / 1024, client / 1024, n / 1048576.0)
  puts format("  machine now: %.1f GB available, swap used %.0f MB, memory pressure level %d", avail_mb / 1024, swap_used_mb, pressure)
  puts "  needed: " + [
    ("sudo sysctl kern.maxfiles=#{2 * n + 200_000}" if sysctl("kern.maxfiles").to_i < 2 * n + 50_000),
    ("sudo sysctl kern.maxfilesperproc=#{n + 100_000}" if sysctl("kern.maxfilesperproc").to_i < n + 100),
    ("sudo sysctl kern.ipc.somaxconn=8192" if sysctl("kern.ipc.somaxconn").to_i < 1024),
    ("more -ports / -src (lo0 aliases: sudo ifconfig lo0 alias 127.0.0.N up) / -lports" if tuples < n),
  ].compact.then { |l| l.empty? ? "nothing" : l.join("; ") }
end

def record(row)
  File.open(JSONL, "a") { |f| f.puts(JSON.generate(row)) }
  BenchJSONL.emit("scale", row)
end

def report
  rows = File.exist?(JSONL) ? File.readlines(JSONL).map { |l| JSON.parse(l) } : []
  # The latest result per (scenario, n, server, rate) wins.
  latest = {}
  # (Rows marked withdrawn -- taken before the rivals were reverted to
  # their code as written -- stay in the .jsonl, not in the tables.)
  rows.each { |r| latest[[r["scenario"], r["n"], r["server"], r["rate"], r["channels"]]] = r unless r["withdrawn"] }
  order = SERVERS.map { |s| s[:name] }
  File.open(MD, "w") do |f|
    f.puts "# Scale benchmark results"
    f.puts
    f.puts "`bench/scale_run.rb` (client `bench/scaleload`, C/kqueue, on the same machine: Apple M2, 8 cores, 24 GB). " \
           "Each row: one step under `bench/lock.sh`. Load average and the build are in bench/scale_results.jsonl. " \
           "\"failed\" = the server could not hold the connections or deliver within the step (reason given)."
    groups = latest.values.group_by { |r| r["scenario"] }
    %w[fanout channels idle http].each do |sc|
      next unless groups[sc]
      f.puts
      f.puts "## #{sc}"
      f.puts
      case sc
      when "fanout", "channels"
        f.puts "| N | rooms | msg/s | Server | connected | connect/s (99%) | deliveries/s | delivered | p50 | p99 | max | to all (median) | to all (max) | server CPU % | RSS peak | footprint peak | mbufs denied | note |"
        f.puts "|--:|--:|--:|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|"
      when "idle"
        f.puts "| N | Server | connected | connect/s (99%) | still connected after hold | RSS / socket | footprint / socket | RSS peak | footprint peak | idle CPU % | pings/s received | client RSS | mbufs denied | note |"
        f.puts "|--:|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|"
      when "http"
        f.puts "| N | Server | connected | connect/s (99%) | req/s | p50 | p99 | max | errors | server CPU % | RSS peak | footprint peak | mbufs denied | note |"
        f.puts "|--:|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|---|"
      end
      groups[sc].sort_by { |r| [r["n"], r["rate"].to_i, order.index(r["server"]) || 99] }.each do |r|
        mb = ->(v) { v.to_f > 0 ? format("%.0f MB", v) : "-" }
        case sc
        when "fanout", "channels"
          f.puts "| #{fmt(r["n"])} | #{fmt(r["channels"] || 1)} | #{fmt(r["rate"])} | #{r["server"]} | #{fmt(r["connected"])} | #{fmt(r["connect_rate99"] || r["connect_rate"])} | " \
                 "#{fmt(r["deliveries_s"])} | #{r["delivered_pct"]}% | #{ms(r["p50_us"])} | #{ms(r["p99_us"])} | #{ms(r["max_us"])} | " \
                 "#{ms(r["all_median_us"])} | #{ms(r["all_max_us"])} | #{r["cpu_pct"]} | #{mb.(r["peak_rss"])} | #{mb.(r["peak_fp"])} | #{fmt(r["mbuf_denied"])} | #{r["note"]} |"
        when "idle"
          f.puts "| #{fmt(r["n"])} | #{r["server"]} | #{fmt(r["connected"])} | #{fmt(r["connect_rate99"] || r["connect_rate"])} | #{fmt(r["held"])} | " \
                 "#{r["rss_kb"] ? format("%.2f KB", r["rss_kb"]) : "-"} | #{r["fp_kb"] ? format("%.2f KB", r["fp_kb"]) : "-"} | " \
                 "#{mb.(r["peak_rss"])} | #{mb.(r["peak_fp"])} | #{r["cpu_pct"]} | #{fmt(r["pings_s"])} | #{mb.(r["client_rss"])} | #{fmt(r["mbuf_denied"])} | #{r["note"]} |"
        when "http"
          f.puts "| #{fmt(r["n"])} | #{r["server"]} | #{fmt(r["connected"])} | #{fmt(r["connect_rate99"] || r["connect_rate"])} | #{fmt(r["req_s"])} | " \
                 "#{ms(r["p50_us"])} | #{ms(r["p99_us"])} | #{ms(r["max_us"])} | #{fmt(r["errors"])} | #{r["cpu_pct"]} | #{mb.(r["peak_rss"])} | #{mb.(r["peak_fp"])} | #{fmt(r["mbuf_denied"])} | #{r["note"]} |"
        end
      end
    end
  end
  puts File.read(MD)
end

case SCENARIO
when "plan"
  plan(N)
  exit
when "report"
  report
  exit
when "fanout", "idle", "channels", "http"
  require_relative "bench_lock"
else
  abort "usage: ruby bench/scale_run.rb fanout|idle|channels|http|plan|report N [options]"
end
abort "N must be > 0" if N <= 0
Dir.mkdir(File.join(ROOT, "tmp")) unless Dir.exist?(File.join(ROOT, "tmp"))

servers = (SCENARIO == "http" ? HTTP_SERVERS : SERVERS).select { |s| ONLY.nil? || ONLY.any? { |o| s[:name].downcase == o.downcase.tr("_", " ") } }
# -repeat K: each server K times in one lock hold (one lock run per
# scenario and size; the PCB drain between servers also runs between runs).
servers = servers.flat_map { |s| [s] * [opt("repeat", "1").to_i, 1].max }
servers.each do |s|
  exe = s[:cmd][0]
  ok = exe.include?("/") ? File.executable?(exe) : system("command -v #{exe} >/dev/null 2>&1")
  next if ok
  $stderr.puts "#{s[:name]}: not built (#{exe}), skipped"
  servers.delete(s)
end
plan(N)
channels = SCENARIO == "channels" ? opt("channels", [N / 100, 2].max.to_s).to_i : 1
http_path = opt("http_path", "/")

PCB0 = sysctl("net.inet.tcp.pcbcount").to_i
# Before the lock is released: every socket of the step gone (other
# agents' test suites fail with ENOBUFS on socket(2) while 200k PCBs linger).
at_exit do
  STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil }
  120.times do
    break if sysctl("net.inet.tcp.pcbcount").to_i <= PCB0 + 2000
    sleep 1
  end
end

servers.each do |s|
  wait_ports_closed
  if SCENARIO == "channels" && !s[:rooms]
    # As written it keeps one stream for every subscriber: a room's
    # broadcast would reach all of them. Not patched (rivals run as written).
    record({ "scenario" => SCENARIO, "n" => N, "server" => s[:name], "channels" => channels, "rate" => RATES.first,
             "time" => Time.now.utc.strftime("%Y-%m-%d %H:%M"), "note" => "not supported as written (one fixed stream)" })
    next
  end
  $sport = s[:port]
  wait_ports_closed
  abort "port #{$sport} is busy; stop whatever is on it first" if port_open?($sport)
  load0 = sysctl("vm.loadavg")
  den0 = mbuf_denied
  lost0 = lo0_lost
  pid = start_server(s)
  idle_rss = Mem.rss_mb(Mem.tree(pid))
  idle_fp = Mem.footprint_mb(Mem.tree(pid))
  base = { "scenario" => SCENARIO, "n" => N, "server" => s[:name], "channels" => channels, "ports" => $sport.to_s,
           "time" => Time.now.utc.strftime("%Y-%m-%d %H:%M"), "load" => load0, "idle_rss" => idle_rss.round(1), "idle_fp" => idle_fp.round(1),
           "git" => IO.popen(["git", "-C", ROOT, "rev-parse", "--short", "HEAD"], err: File::NULL, &:read).strip }
  mode = SCENARIO == "http" ? "http" : "sub"
  extra = ["-channels", channels.to_s]
  extra += ["-path", http_path] if mode == "http"
  clients, watch, info = connect_all(mode, N, ->(cl) { Watch.new(pid, cl) }, extra)
  base.merge!(info.transform_keys(&:to_s))
  $stderr.puts format("%-8s %s %s: connected %s of %s in %.1f s (%s/s), failed %s",
                      s[:name], SCENARIO, fmt(N), fmt(info[:connected]), fmt(N), info[:connect_s], fmt(info[:connect_rate]), fmt(info[:failed]))
  note = nil
  note = "connect: #{watch.reason}" if watch.reason
  note ||= "only #{fmt(info[:connected])} connected" if info[:connected] < N * 0.999
  alive = -> { Process.waitpid(pid, Process::WNOHANG).nil? rescue false }
  note ||= "server exited" unless alive.call
  rows = []
  if note
    rows << base.merge("note" => note, "peak_rss" => watch.peak_rss.round, "peak_fp" => watch.peak_fp.round, "client_rss" => watch.client_peak_rss.round)
  else
    case SCENARIO
    when "fanout", "channels"
      pub = Client.new(["-mode", "pub", "-channels", channels.to_s, "-ports", $sport.to_s, "-conc", "64"])
      pl = nil
      pl = pub.line(30) until pl.nil? || pl.start_with?("ready")
      watch.sample
      RATES.each do |rate|
        clients.each { |c| c.say("go") }
        c0 = cpu_seconds(Mem.tree(pid))
        pden0 = mbuf_denied
        plost0 = lo0_lost
        t0 = Time.now
        pub.say("pub #{rate} #{DUR}")
        ok = watch.sleep_watch(DUR)
        # Drain: until every subscriber has every message, or nothing has
        # arrived for 5 s, or 60 s.
        prev = -1
        still = 0
        want = channels > 1 ? (rate * DUR).round * N / channels : (rate * DUR).round * N
        if ok
          60.times do
            break unless watch.sleep_watch(1)
            st = clients.map(&:stats)
            d = st.compact.sum { |x| x["deliveries"].to_i }
            break if d >= want
            still = d == prev ? still + 1 : 0
            break if still >= 5
            prev = d
          end
        end
        wall = Time.now - t0
        cpu = cpu_seconds(Mem.tree(pid)) - c0
        pden = mbuf_denied - pden0
        plost = lo0_lost - plost0
        sent = nil
        while (l = pub.line(0.2))
          sent = l[/sent=(\d+)/, 1].to_i if l.start_with?("pubdone")
        end
        st = clients.map(&:stats)
        clients.each { |c| c.say("stop") }
        tot, hist, ids = merge_stats(st)
        sent ||= (rate * DUR).round
        expected = if channels > 1
                     per_room = Array.new(channels, N / channels)
                     (N % channels).times { |r| per_room[r] += 1 }
                     (1..sent).sum { |id| per_room[(id - 1) % channels] }
                   else
                     sent * N
                   end
        alls = ids.select { |id, (cnt, _)| cnt >= (channels > 1 ? N / channels : N) }.map { |_, (_, last)| last }.sort
        row = base.merge("rate" => rate, "sent" => sent, "deliveries" => tot["deliveries"], "expected" => expected,
                         "deliveries_s" => (tot["deliveries"] / DUR).round,
                         "delivered_pct" => expected > 0 ? (100.0 * tot["deliveries"] / expected).round(2) : 0,
                         "p50_us" => pct(hist, 0.5), "p99_us" => pct(hist, 0.99), "max_us" => tot["max_us"],
                         "all_median_us" => alls.empty? ? nil : alls[alls.size / 2], "all_max_us" => alls.max,
                         "complete_msgs" => alls.size, "lost" => tot["lost"],
                         "cpu_pct" => (100.0 * cpu / wall).round(1), "peak_rss" => watch.peak_rss.round, "peak_fp" => watch.peak_fp.round,
                         "client_rss" => watch.client_peak_rss.round,
                         "pub_mbuf_denied" => pden, "pub_lo0_dropped" => plost)
        row["note"] = watch.reason if watch.reason
        row["note"] ||= "#{fmt(tot["lost"])} sockets dropped" if tot["lost"].to_i > 0
        rows << row
        $stderr.puts format("%-8s %s %s @%d/s: %s deliveries/s (%.2f%%), p50 %s p99 %s max %s, to all %s / %s, CPU %.0f%%",
                            s[:name], SCENARIO, fmt(N), rate, fmt(row["deliveries_s"]), row["delivered_pct"], ms(row["p50_us"]),
                            ms(row["p99_us"]), ms(row["max_us"]), ms(row["all_median_us"]), ms(row["all_max_us"]), row["cpu_pct"])
        $stderr.puts format("%-8s   while publishing: %s mbuf requests denied, %s loopback packets dropped", s[:name], fmt(pden), fmt(plost))
        break if watch.reason
      end
      pub.quit
    when "idle"
      sleep 2
      pids = Mem.tree(pid)
      rss0 = Mem.rss_mb(pids)
      fp0 = Mem.footprint_mb(pids)
      clients.each { |c| c.say("go") }
      st0 = clients.map(&:stats)
      c0 = cpu_seconds(pids)
      t0 = Time.now
      ok = watch.sleep_watch(HOLD)
      wall = Time.now - t0
      cpu = cpu_seconds(Mem.tree(pid)) - c0
      st = clients.map(&:stats)
      tot, = merge_stats(st)
      # Memory again at the end of the hold: settled (collections, pages handed back).
      rss1 = Mem.rss_mb(Mem.tree(pid))
      fp1 = Mem.footprint_mb(Mem.tree(pid))
      pings0 = st0.compact.sum { |x| x["pings"].to_i }
      row = base.merge("held" => tot["connected"], "lost" => tot["lost"], "hold_s" => wall.round(1),
                       "rss_held" => rss0.round(1), "fp_held" => fp0.round(1),
                       "rss_kb0" => ((rss0 - idle_rss) * 1024 / info[:connected]).round(3),
                       "fp_kb0" => ((fp0 - idle_fp) * 1024 / info[:connected]).round(3),
                       "rss_end" => rss1.round(1), "fp_end" => fp1.round(1),
                       "rss_kb" => ((rss1 - idle_rss) * 1024 / info[:connected]).round(3),
                       "fp_kb" => ((fp1 - idle_fp) * 1024 / info[:connected]).round(3),
                       "cpu_pct" => (100.0 * cpu / wall).round(2), "pings_s" => ((tot["pings"] - pings0) / wall).round,
                       "peak_rss" => watch.peak_rss.round, "peak_fp" => watch.peak_fp.round, "client_rss" => watch.client_peak_rss.round)
      row["note"] = watch.reason unless ok
      row["note"] ||= "#{fmt(tot["lost"])} dropped during the hold" if tot["lost"].to_i > 0
      rows << row
      $stderr.puts format("%-8s idle %s: held %s, RSS %.2f KB/socket, footprint %.2f KB/socket, CPU %.2f%%, pings %s/s",
                          s[:name], fmt(N), fmt(row["held"]), row["rss_kb"], row["fp_kb"], row["cpu_pct"], fmt(row["pings_s"]))
    when "http"
      clients.each { |c| c.say("go") }
      c0 = cpu_seconds(Mem.tree(pid))
      t0 = Time.now
      ok = watch.sleep_watch(DUR)
      wall = Time.now - t0
      st = clients.map(&:stats)
      cpu = cpu_seconds(Mem.tree(pid)) - c0
      tot, hist, = merge_stats(st)
      row = base.merge("req_s" => (tot["responses"] / wall).round, "p50_us" => pct(hist, 0.5), "p99_us" => pct(hist, 0.99),
                       "max_us" => tot["max_us"], "errors" => tot["http_errors"], "lost" => tot["lost"],
                       "cpu_pct" => (100.0 * cpu / wall).round(1), "peak_rss" => watch.peak_rss.round, "peak_fp" => watch.peak_fp.round,
                       "client_rss" => watch.client_peak_rss.round)
      row["note"] = watch.reason unless ok
      row["note"] ||= "#{fmt(tot["lost"])} connections dropped" if tot["lost"].to_i > 0
      rows << row
      $stderr.puts format("%-8s http %s: %s req/s p50 %s p99 %s max %s errors %d CPU %.0f%%", s[:name], fmt(N), fmt(row["req_s"]),
                          ms(row["p50_us"]), ms(row["p99_us"]), ms(row["max_us"]), row["errors"], row["cpu_pct"])
    end
  end
  # Kernel network buffers (mbufs) refused during the step: past ~100k busy
  # loopback sockets the kernel drops packets (TCP then retransmits).
  den = mbuf_denied - den0
  lost = lo0_lost - lost0
  $stderr.puts "#{s[:name]}: #{fmt(lost)} loopback packets dropped during the step"
  rows.each { |r| record(r.merge("load_end" => sysctl("vm.loadavg"), "mbuf_denied" => den, "lo0_dropped" => lost)) }
  # Clients first (RST, no TIME_WAIT), then the server.
  clients.map { |c| Thread.new { c.quit } }.each(&:join)
  clients.each { |c| Process.kill("KILL", c.pid) rescue nil }
  stop_server(pid)
  # Every socket of this server closed before the next one starts.
  120.times do
    break if sysctl("net.inet.tcp.pcbcount").to_i <= PCB0 + 2000
    sleep 1
  end
  $stderr.puts "#{s[:name]}: #{fmt(den)} mbuf requests denied during the step"
end
report unless OWN_JSONL
