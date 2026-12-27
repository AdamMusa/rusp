# Supervision, concurrency and isolation: Rusp against Phoenix (the BEAM),
# Go, Rust (tokio) and hand-written C. Writes bench/sup_results.md (or
# $RESULTS) and, with JSONL=path, one row per measurement.
#
#   bench/lock.sh run ruby bench/sup_run.rb              # both parts
#   PART=micro bench/lock.sh run ruby bench/sup_run.rb   # only the in-process programs
#   PART=http  bench/lock.sh run ruby bench/sup_run.rb   # only the HTTP servers
#
# Part 1, in-process micro-benchmarks. Every stack runs the same command
# line and prints one JSON line (bench/conc-rusp/conc.rb, the rivals'
# conc-* programs):
#   spawn N            N units each waiting for a message: spawn time,
#                      memory per unit, time to wake them all
#   pingpong M         two units, M round trips: the switch + message cost
#   ring N M           N units passing a token M hops
#   fanout N R         a Task.Supervisor-style fan-out of N short tasks,
#                      R rounds: round time, per-task p99, peak memory
#   restart S N R      a supervisor of N children, strategy S
#                      (one_for_one, one_for_all, rest_for_one): crash the
#                      middle child, time until every restarted child is
#                      ready again
#   storm MAXR MS U    a child that crashes at start: restarts before the
#                      intensity (MAXR in MS) gives up, then U restarts
#                      with no limit (restarts per second)
# Each run goes through /usr/bin/time -l, so beside the program's own
# timings the table has the instructions it retired and its peak memory
# footprint: counters that the machine's load does not change.
#
# Part 2, HTTP. Each server serves / (ok), /crash (the handler fails the
# idiomatic way), /sleep?ms= (waits without blocking), /cpu?ms= (spins),
# /block?ms= (the language's blocking sleep) and /pid. bench/supload
# measures:
#   crash 1% / 10%     throughput and p99 of the good requests while 1% or
#                      10% of requests crash, against 0%
#   isolation          p99 of the good requests while 1% hit a 50 ms CPU
#                      hog or a 50 ms blocking call
#   recover            a worker killed with SIGKILL mid-load (Rusp, C), a
#                      Bandit acceptor killed (Phoenix), the whole process
#                      (Go, Rust: nothing restarts it): requests failed,
#                      time to serve again, longest gap
#   hold               HOLD (default 20,000; 100,000 on a quiet machine)
#                      requests held open on /sleep?ms=60000: memory of the
#                      server per held request, and a probe's p99 meanwhile
#
# The 1-minute load average is recorded with every number. Wall-clock
# figures (ns, us, rps, p99) mean little on a loaded machine; the
# instruction counts and footprints do. Rounds are interleaved: stack A,
# B, C..., then again, in rotated order.
#
# The competitor programs live outside the repository (bench/rivals.rb;
# RUSP_BENCH_RIVALS=/path/to/the/checkout holding them). Rusp's are built
# here: $SPINEL bench/conc-rusp/conc.rb -o build/conc-rusp, and
# bin/rusp build bench/fault-rusp/app.rb -o build/fault-rusp.
require "json"
require "socket"
require "timeout"
require "open3"
require_relative "bench_lock"
require_relative "mem"
require_relative "jsonl"
require_relative "rivals"

ROOT = File.expand_path("..", __dir__)
RIVALS = BenchRivals.root(ROOT)
BIN = File.join(RIVALS, "bench/bin")
PART = ENV["PART"].to_s
ROUNDS = (ENV["ROUNDS"] || "3").to_i
ONLY = (ENV["ONLY"] || "").split(",").map(&:strip).reject(&:empty?)
RESULTS = ENV["RESULTS"] || File.join(ROOT, "bench/sup_results.md")
STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }
begin
  Process.setrlimit(:NOFILE, [1 << 20, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end

def load1 = BenchJSONL.load1

def pick(list) = ONLY.empty? ? list : list.select { |s| ONLY.any? { |o| s[:name].include?(o) } }

def present(list)
  list.select do |s|
    ok = File.executable?(s[:cmd][0])
    $stderr.puts "#{s[:name]}: not built (#{s[:cmd][0]}), skipped" unless ok
    ok
  end
end

# ---- part 1 ------------------------------------------------------------------

MICRO = present(pick([
  { name: "Rusp", cmd: [ENV["RUSP_CONC_BIN"] || File.join(ROOT, "build/conc-rusp")] },
  { name: "C", cmd: [File.join(BIN, "conc-c")] },
  { name: "Go", cmd: [File.join(BIN, "conc-go")] },
  { name: "Rust", cmd: [File.join(BIN, "conc-rust")] },
  { name: "Elixir", cmd: [File.join(BIN, "conc-elixir")] },
]))

MICRO_CASES = (ENV["CASES"] || "").split(";").map(&:split).reject(&:empty?)
MICRO_CASES.concat([
  %w[spawn 100000], %w[spawn 1000000], %w[pingpong 1000000], %w[ring 1000 1000000], %w[fanout 10000 20],
  %w[restart one_for_one 10 50], %w[restart one_for_all 10 50], %w[restart rest_for_one 10 50],
  %w[restart one_for_all 100 50], %w[restart one_for_all 1000 20],
  %w[storm 5 1000 100000],
]) if MICRO_CASES.empty?

# One run under /usr/bin/time -l: the program's JSON, plus instructions
# retired and the peak memory footprint (bytes).
def timed(cmd, args)
  out, err, st = Open3.capture3("/usr/bin/time", "-l", *cmd, *args)
  line = out.lines.map(&:strip).reverse.find { |l| l.start_with?("{") }
  row = line ? JSON.parse(line) : { "error" => err.lines.last(3).join.strip }
  row["exit"] = st.exitstatus
  row["instructions"] = err[/(\d+)\s+instructions retired/, 1].to_i
  row["peak_footprint_kb"] = err[/(\d+)\s+peak memory footprint/, 1].to_i / 1024
  row["max_rss_kb"] = err[/(\d+)\s+maximum resident set size/, 1].to_i / 1024
  row
end

def median(xs)
  xs = xs.compact.sort
  xs.empty? ? nil : xs[xs.size / 2]
end

micro_rows = []
if PART.empty? || PART == "micro"
  MICRO_CASES.each do |args|
    runs = Hash.new { |h, k| h[k] = [] }
    loads = Hash.new { |h, k| h[k] = [] }
    ROUNDS.times do |r|
      MICRO.rotate(r).each do |s|
        l = load1
        row = timed(s[:cmd], args)
        runs[s[:name]] << row
        loads[s[:name]] << l
        $stderr.puts "#{s[:name].ljust(7)} #{args.join(" ").ljust(28)} load #{l.round} #{row.reject { |k, _| k == "mode" }.to_json}"
      end
    end
    MICRO.each do |s|
      rs = runs[s[:name]]
      keys = rs.flat_map(&:keys).uniq.select { |k| rs.any? { |x| x[k].is_a?(Numeric) } }
      agg = keys.to_h { |k| [k, median(rs.map { |x| x[k] })] }
      agg["load1"] = loads[s[:name]].sum / loads[s[:name]].size
      agg["note"] = rs.map { |x| x["note"] || x["error"] }.compact.first
      micro_rows << { stack: s[:name], case: args.join(" "), m: agg }
      BenchJSONL.emit("sup_micro", { stack: s[:name], case: args.join(" ") }.merge(agg))
    end
  end
end

# ---- part 2 ------------------------------------------------------------------

PHX = File.join(RIVALS, "bench/fault-phoenix/_build/prod/rel/fault/bin/fault")
PB = (ENV["PORT_BASE"] || "13000").to_i
HTTP = present(pick([
  { name: "Rusp", port: PB, cmd: [ENV["RUSP_FAULT_BIN"] || File.join(ROOT, "build/fault-rusp")],
    env: { "RUSP_PARK" => "1", "RUSP_LOG_LEVEL" => "error" }, kill: :worker },
  { name: "C", port: PB + 1, cmd: [File.join(BIN, "fault-c")], kill: :worker },
  { name: "Go", port: PB + 2, cmd: [File.join(BIN, "fault-go")], kill: :process },
  { name: "Rust", port: PB + 3, cmd: [File.join(BIN, "fault-rust")], kill: :process },
  { name: "Phoenix", port: PB + 4, cmd: [PHX, "start"], kill: :acceptor, settle: 5 },
]))
SUPLOAD = File.join(BIN, "supload")
DUR = ENV["DUR"] || "10s"
CONNS = ENV["CONNS"] || "64"
HOLD = (ENV["HOLD"] || "20000").to_i
# HTTP_CELLS="hold,recover" runs only those (default: mixed,recover,hold)
HTTP_CELLS = (ENV["HTTP_CELLS"] || "mixed,recover,hold").split(",").map(&:strip)

def supload(*args)
  out = IO.popen([SUPLOAD, *args], err: [:child, :out], &:read)
  line = out.lines.reverse.find { |l| l.start_with?("{") }
  line ? JSON.parse(line) : { "error" => out.lines.last(3).join }
end

# The body of one GET (read by its Content-Length: a server may keep the
# connection open whatever the request says).
def get(port, path)
  s = TCPSocket.new("127.0.0.1", port)
  s.write("GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
  Timeout.timeout(10) do
    head = +""
    head << s.readpartial(4096) until head.include?("\r\n\r\n")
    h, body = head.split("\r\n\r\n", 2)
    len = h[/content-length:\s*(\d+)/i, 1].to_i
    body << s.readpartial(4096) while body.bytesize < len
    body[0, len]
  end
ensure
  s&.close
end

def start(s)
  env = (s[:env] || {}).merge("PORT" => s[:port].to_s)
  pid, = Mem.start_server(env, [[s[:cmd][0], s[:cmd][0]], *s[:cmd][1..]], s[:port], { out: File::NULL, err: File::NULL, pgroup: true })
  STARTED << pid
  sleep(s[:settle] || 1)
  pid
end

def stop(pid)
  Process.kill("-TERM", pid) rescue nil
  begin
    Timeout.timeout(15) { Process.wait(pid) }
  rescue StandardError
    Process.kill("-KILL", pid) rescue nil
  end
  STARTED.delete(pid)
end

http_rows = []
if PART.empty? || PART == "http"
  abort "bench/supload is not built (#{SUPLOAD})" unless File.executable?(SUPLOAD)
  addr = ->(s) { "127.0.0.1:#{s[:port]}" }
  cells = [
    ["crash 0%", ->(s) { supload("mixed", "-addr", addr[s], "-c", CONNS, "-d", DUR, "-bad", "/crash", "-pct", "0") }],
    ["crash 1%", ->(s) { supload("mixed", "-addr", addr[s], "-c", CONNS, "-d", DUR, "-bad", "/crash", "-pct", "1") }],
    ["crash 10%", ->(s) { supload("mixed", "-addr", addr[s], "-c", CONNS, "-d", DUR, "-bad", "/crash", "-pct", "10") }],
    ["cpu hog 1%", ->(s) { supload("mixed", "-addr", addr[s], "-c", CONNS, "-d", DUR, "-bad", "/cpu?ms=50", "-pct", "1") }],
    ["blocking 1%", ->(s) { supload("mixed", "-addr", addr[s], "-c", CONNS, "-d", DUR, "-bad", "/block?ms=50", "-pct", "1") }],
  ]
  (HTTP_CELLS.include?("mixed") ? ROUNDS : 0).times do |r|
    HTTP.rotate(r).each do |s|
      pid = start(s)
      cells.each do |name, f|
        l = load1
        row = f.call(s)
        row["load1"] = l
        row["footprint_mb"] = Mem.footprint_mb(Mem.tree(pid)).round(1)
        http_rows << { stack: s[:name], case: name, m: row }
        BenchJSONL.emit("sup_http", { stack: s[:name], case: name }.merge(row))
        $stderr.puts "#{s[:name].ljust(8)} #{name.ljust(12)} load #{l.round} #{row.to_json}"
      end
      stop(pid)
    end
  end
  # recover and hold: one round each (they disturb the server)
  HTTP.each do |s|
    if HTTP_CELLS.include?("recover")
    pid = start(s)
    args = ["recover", "-addr", addr[s], "-c", "16", "-rate", "2000", "-d", "6s", "-kill-at", "2s"]
    case s[:kill]
    when :worker
      wpid = get(s[:port], "/pid").strip
      args += ["-kill-pid", wpid]
    when :acceptor
      args += ["-kill-url", "/killacceptor"]
    else
      args += ["-kill-pid", pid.to_s]
    end
    l = load1
    row = supload(*args)
    row["load1"] = l
    row["killed"] = s[:kill].to_s
    http_rows << { stack: s[:name], case: "recover (SIGKILL)", m: row }
    BenchJSONL.emit("sup_http", { stack: s[:name], case: "recover" }.merge(row))
    $stderr.puts "#{s[:name].ljust(8)} recover      load #{l.round} #{row.to_json}"
    stop(pid)
    end
    next unless HTTP_CELLS.include?("hold")

    pid = start(s)
    idle = Mem.footprint_mb(Mem.tree(pid))
    srcs = (1..9).map { |i| "127.0.0.#{i}" }.join(",")
    held_fp = nil
    l = load1
    rd, wr = IO.pipe
    hp = Process.spawn(SUPLOAD, "hold", "-addr", addr[s], "-n", HOLD.to_s, "-path", "/sleep?ms=60000", "-src", srcs,
                       "-probe", "/", "-probe-c", "4", "-probe-d", "5s", out: wr, err: wr)
    wr.close
    out = +""
    rd.each_line do |line|
      out << line
      held_fp ||= Mem.footprint_mb(Mem.tree(pid)) if line.start_with?("HELD")
    end
    Process.wait(hp)
    line = out.lines.reverse.find { |x| x.start_with?("{") }
    row = line ? JSON.parse(line) : { "error" => out.lines.last(3).join }
    row["load1"] = l
    row["idle_footprint_mb"] = idle.round(1)
    row["held_footprint_mb"] = held_fp&.round(1)
    held = row["held"].to_i
    row["kb_per_held"] = held > 0 && held_fp ? ((held_fp - idle) * 1024 / held).round(2) : nil
    http_rows << { stack: s[:name], case: "hold #{HOLD}", m: row }
    BenchJSONL.emit("sup_http", { stack: s[:name], case: "hold" }.merge(row))
    $stderr.puts "#{s[:name].ljust(8)} hold         load #{l.round} #{row.to_json}"
    stop(pid)
  end
end

# ---- the report -------------------------------------------------------------

def cell(v)
  case v
  when nil then "-"
  when Float then v >= 100 ? v.round.to_s : v.round(2).to_s
  else v.to_s
  end
end

md = +"# Supervision, concurrency and isolation\n\n"
md << "Generated by `bench/sup_run.rb` (#{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}, #{ROUNDS} interleaved rounds, medians). " \
      "`load` is the 1-minute load average while each was measured (8 cores): wall-clock columns mean little above ~8; " \
      "instructions and footprints do not depend on it.\n\n"
unless micro_rows.empty?
  md << "## In process\n\n"
  micro_rows.group_by { |r| r[:case] }.each do |kase, rows|
    keys = rows.flat_map { |r| r[:m].keys }.uniq - %w[n m rounds exit load1 note maxr within_ms unlimited_restarts restarted_per_round]
    md << "### #{kase}\n\n| stack | load | " << keys.join(" | ") << " |\n|---|---|" << keys.map { "---:" }.join("|") << "|\n"
    rows.each { |r| md << "| #{r[:stack]} | #{cell(r[:m]["load1"])} | " << keys.map { |k| cell(r[:m][k]) }.join(" | ") << " |\n" }
    md << "\n"
  end
end
unless http_rows.empty?
  md << "## HTTP\n\n"
  http_rows.group_by { |r| r[:case] }.each do |kase, rows|
    keys = rows.flat_map { |r| r[:m].keys }.uniq.reject { |k| rows.all? { |r| r[:m][k].is_a?(Hash) } } - %w[mode]
    md << "### #{kase}\n\n| stack | " << keys.join(" | ") << " |\n|---|" << keys.map { "---:" }.join("|") << "|\n"
    rows.group_by { |r| r[:stack] }.each do |st, rs|
      md << "| #{st} | " << keys.map { |k| cell(rs.size == 1 ? rs[0][:m][k] : median(rs.map { |x| x[:m][k] }.select { |v| v.is_a?(Numeric) })) }.join(" | ") << " |\n"
    end
    md << "\n"
  end
end
File.write(RESULTS, md)
$stderr.puts "wrote #{RESULTS}"
