# Lightweight processes: Rusp (Rusp.spawn coroutines and Rusp::Actor)
# against C, Rust (tokio), Go, Elixir (the BEAM), Bun and Node, with the
# same programs (bench/conc-rusp/conc.rb and the rivals' conc-* programs,
# one JSON line out). Writes bench/procs_results.md (or $RESULTS).
#
#   ruby bench/procs_run.rb                     # every stack, every case
#   ONLY=Rusp,Rust ROUNDS=3 ruby bench/procs_run.rb
#   LOCKS="/path/a.lock /path/b.lock" ruby bench/procs_run.rb
#   MERGE=earlier.json ruby bench/procs_run.rb  # tables with an earlier run's cells too
#   CASE_ONLY=monitor,link ONLY=Rusp::Actor ruby bench/procs_run.rb
#
# Cases: memory per parked unit at 10k, 100k and 1M (each waits for one
# message), spawn + exit, ping-pong (1M round trips), ring (1,000 units,
# 1M hops), monitor and link (100k units watched by one, each then
# crashes). Every run goes through /usr/bin/time -l: beside the program's
# own figures, the instructions it retired, which the machine's load does
# not change. Per-operation instructions are net of the same program run
# with one unit (start-up and warm-up taken out). Each cell is the median
# of ROUNDS runs (default 3). Each run takes the locks in $LOCKS first
# (lockf -k, one after the other), so it never measures another build.
#
# The rivals are not part of the repository (bench/rivals.rb finds the
# checkout holding bench/bin/conc-c, conc-go, conc-rust, conc-elixir and
# bench/conc-js/conc.mjs). Rusp's: $SPINEL bench/conc-rusp/conc.rb -o
# build/conc-rusp ($RUSP_CONC_BIN); $RUSP_CONC_BASE adds a "Rusp.spawn
# (before)" column from another build of it.
require "json"
require "open3"
require_relative "rivals"

ROOT = File.expand_path("..", __dir__)
RIVALS = BenchRivals.root(ROOT)
BIN = File.join(RIVALS, "bench/bin")
ROUNDS = (ENV["ROUNDS"] || "3").to_i
ONLY = (ENV["ONLY"] || "").split(",").map(&:strip).reject(&:empty?)
CASE_ONLY = (ENV["CASE_ONLY"] || "").split(",").map(&:strip).reject(&:empty?) # e.g. "monitor,link"
RESULTS = ENV["RESULTS"] || File.join(ROOT, "bench/procs_results.md")
LOCKS = (ENV["LOCKS"] || "").split
JS = File.join(RIVALS, "bench/conc-js/conc.mjs")
RUSP = ENV["RUSP_CONC_BIN"] || File.join(ROOT, "build/conc-rusp")
BASE = ENV["RUSP_CONC_BASE"].to_s

# name, command, how each case's mode is spelled (nil: not run)
STD = { "spawn" => "spawn", "spawnexit" => "spawnexit", "pingpong" => "pingpong", "ring" => "ring", "monitor" => "monitor", "link" => "link" }.freeze
ACTOR = { "spawn" => "aspawn", "spawnexit" => "aspawnexit", "pingpong" => "apingpong", "ring" => "aring", "monitor" => "amonitor", "link" => "alink" }.freeze
STACKS = [
  { name: "Rusp::Actor", cmd: [RUSP], modes: ACTOR },
  { name: "Rusp.spawn", cmd: [RUSP], modes: STD.merge("monitor" => nil, "link" => nil) },
  (BASE.empty? ? nil : { name: "Rusp.spawn (before)", cmd: [BASE], modes: STD.merge("monitor" => nil, "link" => nil) }),
  { name: "C", cmd: [File.join(BIN, "conc-c")], modes: STD },
  { name: "Rust", cmd: [File.join(BIN, "conc-rust")], modes: STD },
  { name: "Go", cmd: [File.join(BIN, "conc-go")], modes: STD },
  { name: "Elixir", cmd: [File.join(BIN, "conc-elixir")], modes: STD },
  { name: "Bun", cmd: ["bun", JS], modes: STD.merge("monitor" => nil, "link" => nil) },
  { name: "Node", cmd: ["node", JS], modes: STD.merge("monitor" => nil, "link" => nil) },
].compact.select { |s| ONLY.empty? || ONLY.any? { |o| s[:name].include?(o) } }

# case key, mode, args, the one-unit args its per-op figure is net of
CASES = [
  ["spawn 10k", "spawn", %w[10000], %w[1]],
  ["spawn 100k", "spawn", %w[100000], %w[1]],
  ["spawn 1M", "spawn", %w[1000000], %w[1]],
  ["spawn+exit 100k", "spawnexit", %w[100000], %w[1]],
  ["ping-pong 1M", "pingpong", %w[1000000], %w[1]],
  ["ring 1000 x 1M", "ring", %w[1000 1000000], %w[1000 1]],
  ["monitor 100k", "monitor", %w[100000], %w[1]],
  ["link 100k", "link", %w[100000], %w[1]],
].freeze

def locked(cmd)
  LOCKS.reverse.reduce(cmd) { |c, l| ["lockf", "-k", l] + c }
end

def run1(stack, mode, args)
  cmd = locked(["/usr/bin/time", "-l", *stack[:cmd], mode, *args])
  out, err, st = Open3.capture3(*cmd)
  line = out.lines.map(&:strip).reverse.find { |l| l.start_with?("{") }
  row = line ? JSON.parse(line) : { "error" => err.lines.last(3).join.strip }
  row["exit"] = st.exitstatus
  row["instructions"] = err[/(\d+)\s+instructions retired/, 1].to_i
  row["peak_footprint_kb"] = err[/(\d+)\s+peak memory footprint/, 1].to_i / 1024
  row
end

def median(xs)
  xs = xs.compact.sort
  return nil if xs.empty?
  xs[xs.size / 2]
end

results = {} # [stack, case] => { field => median }
# MERGE=a.json,b.json: cells of earlier runs (their stacks come first in the tables)
merged = []
ENV["MERGE"].to_s.split(",").each do |f|
  JSON.parse(File.read(f)).each do |row|
    results[[row["stack"], row["case"]]] = row
    merged << row["stack"] unless merged.include?(row["stack"])
  end
end
STACKS.each do |stack|
  present = stack[:cmd][0].include?("/") ? File.executable?(stack[:cmd][0]) : system("which #{stack[:cmd][0]} > /dev/null")
  unless present
    $stderr.puts "#{stack[:name]}: not built (#{stack[:cmd][0]}), skipped"
    next
  end
  one = {} # mode => instructions of the one-unit run
  CASES.each do |key, m, args, one_args|
    next unless CASE_ONLY.empty? || CASE_ONLY.any? { |c| key.start_with?(c) }
    mode = stack[:modes][m]
    next if mode.nil?
    one[m] ||= median(Array.new(ROUNDS) { run1(stack, mode, one_args)["instructions"] })
    rows = Array.new(ROUNDS) { run1(stack, mode, args) }
    bad = rows.find { |r| r["error"] || r["exit"] != 0 }
    if bad
      $stderr.puts "#{stack[:name]} #{key}: #{bad["error"] || "exit #{bad["exit"]}"}"
      next
    end
    units = args.last.to_i
    cell = {}
    %w[bytes_per_unit spawn_ns_per_unit ns_per_unit ns_per_roundtrip ns_per_hop down_ns_per_unit wake_ns_per_unit instructions peak_footprint_kb].each do |f|
      cell[f] = median(rows.map { |r| r[f] })
    end
    cell["instr_per_op"] = ((cell["instructions"] - one[m]) / units.to_f).round(1)
    cell["runs"] = rows.map { |r| r["instructions"] }
    results[[stack[:name], key]] = cell
    $stderr.puts "#{stack[:name]} #{key}: #{cell.reject { |k, _| k == "runs" }.compact.to_json}"
  end
end

names = (STACKS.map { |s| s[:name] } + merged).uniq
order = ["Rusp::Actor", "Rusp.spawn", "Rusp.spawn (before)", "C", "Rust", "Go", "Elixir", "Bun", "Node"]
names = names.sort_by { |n| order.index(n) || order.size }
def fmt_num(v)
  return "-" if v.nil?
  v = v.to_f
  return format("%.2fG", v / 1e9) if v >= 1e9
  return format("%.1fM", v / 1e6) if v >= 1e6
  return format("%.1fk", v / 1e3) if v >= 1e4
  v == v.round ? v.round.to_s : format("%.1f", v)
end

table = lambda do |title, field, keys|
  s = +"\n### #{title}\n\n| Case | #{names.join(" | ")} |\n|---|#{names.map { "--:" }.join("|")}|\n"
  keys.each do |k|
    s << "| #{k} | #{names.map { |n| fmt_num(results.dig([n, k], field)) }.join(" | ")} |\n"
  end
  s
end

load1 = `sysctl -n vm.loadavg`.split[1]
md = +"# Lightweight processes\n\n"
md << "Medians of #{ROUNDS} runs (`bench/procs_run.rb`), #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}, load average #{load1} at the end. "
md << "Instructions are what `/usr/bin/time -l` counts for the whole run; per operation, net of the same program with one unit. "
md << "Memory per parked unit is the RSS growth divided by the units (each waits for one message; the programs also hold one handle per unit).\n"
md << table.call("Memory per parked unit (bytes)", "bytes_per_unit", ["spawn 10k", "spawn 100k", "spawn 1M", "monitor 100k", "link 100k"])
md << table.call("Instructions per operation", "instr_per_op", CASES.map(&:first))
md << table.call("Instructions, whole run", "instructions", CASES.map(&:first))
md << table.call("Spawn, ns per unit (wall clock: noisy under load)", "spawn_ns_per_unit", ["spawn 10k", "spawn 100k", "spawn 1M", "monitor 100k", "link 100k"])
md << table.call("ns per operation (wall clock: noisy under load)", "ns_per_unit", ["spawn+exit 100k"])
md << table.call("ns per round trip / hop / exit seen (wall clock)", "ns_per_roundtrip", ["ping-pong 1M"])
md << table.call("", "ns_per_hop", ["ring 1000 x 1M"]).sub(/\n### \n\n/, "\n")
md << table.call("", "down_ns_per_unit", ["monitor 100k", "link 100k"]).sub(/\n### \n\n/, "\n")
File.write(RESULTS, md)
File.write(RESULTS.sub(/\.md\z/, ".json"), JSON.pretty_generate(results.map { |(n, k), v| { "stack" => n, "case" => k }.merge(v) }))
puts md
