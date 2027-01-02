# bench/fresh/cost.rb: what each request costs every server of
# bench/fresh/SPEC.md, in numbers a busy machine does not change:
# instructions, cycles and CPU time per operation (the whole process tree,
# kernel included, from proc_pid_rusage via bench/fresh/bin/pidstat),
# footprint idle and at the peak of each load, instructions to the first
# answer, and deploy size. Latency and throughput stay with run.rb on a
# quiet machine.
#
#   ruby bench/fresh/cost.rb                  # 3 rounds of every server, then COST.md
#   ROUNDS=1 ONLY=Rusp,C CELLS=json64 ruby bench/fresh/cost.rb
#   REPORT_ONLY=1 ruby bench/fresh/cost.rb    # COST.md from cost.jsonl
#
# Each cell warms up for WARM seconds, then runs the load twice, for SHORT
# and LONG seconds, and charges the difference (instructions of the long
# run minus the short one, over its extra operations): connection setup
# cancels out, and every request counted is one paid for. Build the
# helpers first:
#   cc -O2 -pthread -o bench/fresh/bin/fload bench/fresh/loadgen/fload.c
#   cc -O2 -o bench/fresh/bin/pidstat bench/pidstat/pidstat.c
require "json"
require "socket"
require "fileutils"
require_relative "../mem"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("../..", __dir__)
FRESH = __dir__
WORK = File.join(FRESH, "work")
FLOAD = File.join(FRESH, "bin/fload")
PIDSTAT = File.join(FRESH, "bin/pidstat")
TEMPLATE = File.join(WORK, "template.sqlite3")
SHORT = (ENV["SHORT"] || "1").to_f
LONG = (ENV["LONG"] || "4").to_f
WARM = (ENV["WARM"] || "1").to_f
ROUNDS = (ENV["ROUNDS"] || "3").to_i
ONLY = (ENV["ONLY"] || "").split(",").map(&:strip).reject(&:empty?)
OUT = ENV["COST_JSONL"] || File.join(FRESH, "cost.jsonl")
MD = ENV["COST_MD"] || File.join(FRESH, "COST.md")
RUSP_BIN = ENV["RUSP_BIN"] || File.join(FRESH, "app/bin/app")
STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }
begin
  Process.setrlimit(:NOFILE, [65_536, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end

POST_HDR = ["-H", "Sec-Fetch-Site: same-origin"].freeze
CELLS = {
  "json64" => ["http", 64, "-path", "/items/{id}.json"],
  "json1024" => ["http", 1024, "-path", "/items/{id}.json"],
  "html64" => ["http", 64, "-path", "/items/{id}"],
  "write_json64" => ["http", 64, "-method", "POST", "-path", "/items.json", "-ctype", "application/json",
                     "-body", '{"item":{"name":"n{n}","qty":{id}}}', *POST_HDR],
  "write_form64" => ["http", 64, "-method", "POST", "-path", "/items", "-ctype", "application/x-www-form-urlencoded",
                     "-body", "item%5Bname%5D=n{n}&item%5Bqty%5D={id}", *POST_HDR],
  "echo1k" => ["echo", 1000],
  "echo10k" => ["echo", 10_000],
  "fanout1k" => ["fanout", 1000, "-inflight", "8"],
  "fanout10k" => ["fanout", 10_000, "-inflight", "8"],
}.freeze
PICK = (ENV["CELLS"] || CELLS.keys.join(",")).split(",").map(&:strip)

def servers
  list = [{ name: "Rusp", dir: File.dirname(RUSP_BIN), cmd: [RUSP_BIN], env: { "SECRET_KEY_BASE_DUMMY" => "1" },
            size: [RUSP_BIN], port: 7430, settle: 5 }]
  Dir[File.join(FRESH, "rivals/*/server.json")].sort.each_with_index do |f, i|
    j = JSON.parse(File.read(f))
    next if j["runnable"] == false
    dir = File.dirname(f)
    abs = ->(p) { p.start_with?("/") ? p : File.join(dir, p) }
    cmd = j["cmd"].each_with_index.map { |p, k| k.zero? || File.exist?(abs.(p)) ? abs.(p) : p }
    list << { name: j["name"], dir: dir, cmd: cmd, env: j["env"] || {}, size: (j["size"] || []).map(&abs),
              port: 7431 + i, settle: j["name"] == "Phoenix" ? 15 : 5 }
  end
  list.select! { |s| ONLY.any? { |o| s[:name].downcase == o.downcase } } unless ONLY.empty?
  list.select { |s| File.executable?(s[:cmd][0]) || ($stderr.puts("#{s[:name]}: not built, skipped") && false) }
end

def sh_size(paths)
  paths.sum do |p|
    rp = File.realpath(p) rescue p
    next 0 unless File.exist?(rp)
    File.directory?(rp) ? IO.popen(["du", "-sk", rp], &:read).to_i * 1024 : File.size(rp)
  end
end

# [cpu ns, instructions, cycles] summed over the process tree
def counters(pid)
  tree = Mem.tree(pid)
  IO.popen([PIDSTAT, *tree.map(&:to_s)], &:read).split.map(&:to_i).first(3)
end

# Every request fload counts in ok= is one the counters paid for: the runs
# measured warm up for 0 s (a warm-up's requests are paid for but not
# counted, and two runs' warm-ups differ by thousands of requests on a busy
# machine); the warm-up is a run of its own before the first count.
def fload(kind, port, c, secs, args, warm = 0)
  out = IO.popen(["nice", "-n", "10", FLOAD, kind, "-addr", "127.0.0.1:#{port}", "-c", c.to_s, "-t", "4",
                  "-d", secs.to_s, "-w", warm.to_s, *args], err: %i[child out], &:read)
  h = {}
  out.scan(/(\w+)=(\S+)/) { |k, v| h[k] = v.to_f }
  [h, out]
end

def emit(rec) = File.open(OUT, "a") { |f| f.puts(JSON.generate(rec)) }
def load_avg = `sysctl -n vm.loadavg`.strip.delete("{}").split.map(&:to_f)

def measure
  abort "build #{FLOAD} and #{PIDSTAT} first (see the top of #{__FILE__})" unless File.executable?(FLOAD) && File.executable?(PIDSTAT)
  abort "no #{TEMPLATE}: run bench/fresh/run.rb once (it makes the seeded database)" unless File.exist?(TEMPLATE)
  commit = `git -C #{ROOT} rev-parse --short HEAD`.strip
  list = servers
  ROUNDS.times do |r|
    round = "#{Time.now.utc.strftime("%Y%m%dT%H%M%S")}-#{r}"
    list.rotate(r % list.size).each do |s|
      db = File.join(WORK, "cost-#{s[:name].downcase}.sqlite3")
      FileUtils.rm_f(Dir[db + "*"])
      FileUtils.cp(TEMPLATE, db)
      env = s[:env].merge("PORT" => s[:port].to_s, "DATABASE_PATH" => db)
      pid, = Mem.start_server(env, [[s[:cmd][0], s[:cmd][0]], *s[:cmd][1..]], s[:port],
                              { out: File::NULL, err: File::NULL, pgroup: true, chdir: s[:dir] }, path: "/items/1.json")
      STARTED << pid
      start_ins = counters(pid)[1]
      sleep s[:settle]
      tree = Mem.tree(pid)
      base = { round: round, commit: commit, server: s[:name] }
      emit(base.merge(metric: "start", start_minstr: (start_ins / 1e6).round(2), idle_fp_mb: Mem.footprint_mb(tree).round(3),
                      procs: tree.size, size_mb: (sh_size(s[:size]) / 1048576.0).round(3), load: load_avg))
      PICK.each do |cell|
        kind, c, *args = CELLS.fetch(cell)
        fload(kind, s[:port], c, WARM, args) if WARM > 0
        a0 = counters(pid)
        ha, = fload(kind, s[:port], c, SHORT, args)
        a1 = counters(pid)
        stop = Mem.peak(pid, every: 0.25)
        hb, out = fload(kind, s[:port], c, LONG, args)
        _rss, peak_fp = stop.call
        b1 = counters(pid)
        ops = hb["ok"].to_f - ha["ok"].to_f
        d = (0..2).map { |k| (b1[k] - a1[k]) - (a1[k] - a0[k]) }
        rec = base.merge(metric: cell, ops: ops, ok_long: hb["ok"], errors: hb["errors"].to_i + ha["errors"].to_i,
                         connect_failed: hb["connect_failed"].to_i, peak_fp_mb: peak_fp.round(3), raw: out.strip)
        if ops > 0 && hb["ok"].to_f > 0
          rec[:ins_op] = (d[1] / ops).round
          rec[:cyc_op] = (d[2] / ops).round
          rec[:cpu_us_op] = (d[0] / 1e3 / ops).round(3)
        end
        emit(rec)
        $stderr.puts format("%-8s %-13s ins/op %9s  cpu %8s us/op  peak %7.1f MB  err %d", s[:name], cell,
                            rec[:ins_op].inspect, rec[:cpu_us_op].inspect, peak_fp, rec[:errors])
      end
      Mem.stop_server(pid, true)
      STARTED.delete(pid)
      sleep 1
    end
  end
end

def median(a)
  a = a.compact.sort
  return nil if a.empty?
  a.size.odd? ? a[a.size / 2] : (a[a.size / 2 - 1] + a[a.size / 2]) / 2.0
end

def fmt(v, unit)
  return "—" if v.nil?
  case unit
  when :ins then v >= 10_000 ? "#{(v / 1000.0).round(1)}k" : v.round.to_s
  when :us then v < 10 ? format("%.2f", v) : format("%.1f", v)
  else v < 10 ? format("%.2f", v) : format("%.1f", v)
  end
end

ROWS = [] # [label, metric, field, unit, bar]
CELLS.each_key do |c|
  ROWS << ["#{c} instructions/op", c, "ins_op", :ins, 1.2]
  ROWS << ["#{c} CPU µs/op", c, "cpu_us_op", :us, 1.2]
end
CELLS.each_key { |c| ROWS << ["#{c} peak footprint MB", c, "peak_fp_mb", :mb, 1.5] }
ROWS << ["idle footprint MB", "start", "idle_fp_mb", :mb, 1.5]
ROWS << ["instructions to first answer (M)", "start", "start_minstr", :mb, 1.2]
ROWS << ["deploy size MB", "start", "size_mb", :mb, 1.5]

def report
  recs = File.exist?(OUT) ? File.readlines(OUT).map { |l| JSON.parse(l) } : []
  names = recs.map { |r| r["server"] }.uniq
  names = ["Rusp"] + (names - ["Rusp"]).sort_by { |n| n == "C" ? "" : n }
  val = {}
  names.each do |n|
    rounds = recs.select { |r| r["server"] == n }.map { |r| r["round"] }.uniq.last(3)
    ROWS.each do |_, m, f, _|
      val[[n, m, f]] = median(recs.select { |r| r["server"] == n && r["metric"] == m && rounds.include?(r["round"]) && r["errors"].to_i.zero? }
                                  .map { |r| r[f] })
    end
  end
  loads = recs.select { |r| r["metric"] == "start" }.map { |r| r["load"]&.first }.compact
  commits = recs.map { |r| r["commit"] }.uniq
  lines = []
  lines << "# bench/fresh: cost per request (load-independent)"
  lines << ""
  lines << "Instructions, cycles and CPU time per operation for the whole server process tree (kernel included), footprint, " \
           "instructions to the first answer and deploy size. These numbers hold on a busy machine, so wins and losses are decided on them. " \
           "Throughput and latency come only from the quiet run (RESULTS.md). Lower is better everywhere. Each value is the median of the " \
           "last 3 rounds (cells with errors left out). Rusp/C above 1 means Rusp costs more. The bar is 1.2x C (1.5x for memory and size), " \
           "and no non-C rival may be lower than Rusp."
  lines << ""
  lines << "Caveat: per-operation counts still move with how many requests share one wake-up of the server, so a busy machine " \
           "shifts them somewhat (C's json64 ranged 40-64k over the rounds). Rusp's also move with how many workers the elastic " \
           "controller has started (one worker: about 80k instructions per JSON request, eight: 100-120k, same binary)."
  lines << ""
  lines << "Commit(s) measured: #{commits.join(", ")}. 1-minute load average at each server start: #{loads.min}–#{loads.max} (it does not change these counts much)."
  lines << ""
  lines << "| Row | #{names.join(" | ")} | Rusp/C | best non-C | |"
  lines << "|---|#{names.map { "--:" }.join("|")}|--:|---|---|"
  ranked = []
  ROWS.each do |label, m, f, unit, bar|
    vs = names.to_h { |n| [n, val[[n, m, f]]] }
    next if vs.values.compact.empty?
    best = vs.values.compact.min
    rusp = vs["Rusp"]
    cval = vs["C"]
    ratio = rusp && cval && cval > 0 ? rusp.to_f / cval : nil
    others = vs.reject { |n, v| %w[Rusp C].include?(n) || v.nil? }
    bn, bv = others.min_by { |_, v| v }
    beaten = rusp && bv && bv < rusp
    verdict = if rusp.nil? then "no Rusp value"
              elsif beaten then "LOSS to #{bn}"
              elsif ratio && ratio > bar then "over #{bar}x C"
              else "ok"
              end
    cells = names.map { |n| v = vs[n]; s = fmt(v, unit); v && v == best ? "**#{s}**" : s }
    lines << "| #{label} | #{cells.join(" | ")} | #{ratio ? format("%.2fx", ratio) : "—"} | #{bn ? "#{bn} #{fmt(bv, unit)}" : "—"} | #{verdict} |"
    ranked << [beaten ? 0 : 1, -(ratio || 0), label, ratio, verdict, bn, bv && rusp ? rusp.to_f / bv : nil]
  end
  lines << ""
  lines << "## Rows by verdict, then Rusp/C (worst first)"
  lines << ""
  lines << "| Row | Rusp/C | Rusp / best non-C | verdict |"
  lines << "|---|--:|--:|---|"
  ranked.sort.each do |_, _, label, ratio, verdict, _, rb|
    lines << "| #{label} | #{ratio ? format("%.2fx", ratio) : "—"} | #{rb ? format("%.2fx", rb) : "—"} | #{verdict} |"
  end
  lines << ""
  lines << "Servers: SERVERS.md. Rattle is not runnable on this machine (an x86-64 Linux compiler), and Blood waits for approval. " \
           "Allocations per request are not compared across servers: each runtime has its own allocator (mimalloc, Go's heap, " \
           "JavaScriptCore, V8, BEAM), so malloc counts would not mean the same thing."
  File.write(MD, lines.join("\n") + "\n")
  puts lines.join("\n")
end

measure unless ENV["REPORT_ONLY"] == "1"
report
