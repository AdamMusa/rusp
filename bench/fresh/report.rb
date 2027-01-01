# Turns bench/fresh/results.jsonl into bench/fresh/RESULTS.md: for each
# server the median of its last ROUNDS rounds (default 3) of every row, the
# winner of each row in bold, Rusp's rank, and the load average around each
# round.
#
#   ruby bench/fresh/report.rb                 # -> bench/fresh/RESULTS.md
#   COMMIT=abc1234 ruby bench/fresh/report.rb  # only Rusp rounds of that commit
require "json"

FRESH = __dir__
IN = ENV["RESULTS_JSONL"] || File.join(FRESH, "results.jsonl")
OUT = ENV["RESULTS_MD"] || File.join(FRESH, "RESULTS.md")
KEEP = (ENV["ROUNDS"] || "3").to_i
recs = File.readlines(IN).map { |l| JSON.parse(l) }
commit = ENV["COMMIT"] || recs.reverse.find { |r| r["server"] == "Rusp" }&.dig("commit")
recs.reject! { |r| r["server"] == "Rusp" && r["commit"] != commit }
# Compile times (bench/fresh/compile.rb): the last KEEP of each server, kept apart.
compiles = recs.select { |r| r["metric"] == "compile" }.group_by { |r| r["server"] }.transform_values { |a| a.last(KEEP) }
recs.reject! { |r| r["metric"] == "compile" }

ORDER = %w[Rusp C Rust Go Bun Node Phoenix].freeze
servers = (recs.map { |r| r["server"] } + compiles.keys).uniq.sort_by { |s| ORDER.index(s) || 99 }
# The last KEEP rounds of each server.
rounds = servers.to_h { |s| [s, recs.select { |r| r["server"] == s }.map { |r| r["round"] }.uniq.last(KEEP)] }
recs.select! { |r| rounds[r["server"]].include?(r["round"]) }

def median(a)
  a = a.compact.sort
  return nil if a.empty?
  a.size.odd? ? a[a.size / 2] : (a[a.size / 2 - 1] + a[a.size / 2]) / 2.0
end

def val(recs, server, metric, field)
  sel = recs.select { |r| r["server"] == server && r["metric"] == metric }
  # A cell that answered nothing has no latency (fload prints 0).
  sel = sel.reject { |r| r["ok"].to_f <= 0 } if %w[p50 p99 p999 max].include?(field)
  median(sel.map { |r| r[field] })
end

CELL_NAMES = {
  "json64" => "JSON read `GET /items/:id.json`, 64 clients",
  "json1024" => "JSON read `GET /items/:id.json`, 1,024 clients",
  "html64" => "HTML read `GET /items/:id`, 64 clients",
  "write_json64" => "JSON write `POST /items.json`, 64 clients",
  "write_form64" => "Form write `POST /items` (303), 64 clients",
  "echo1k" => "WebSocket echo, 1,000 clients",
  "echo10k" => "WebSocket echo, 10,000 clients",
  "fanout1k" => "Broadcast fan-out, 1,000 subscribers",
  "fanout10k" => "Broadcast fan-out, 10,000 subscribers",
}.freeze
UNIT = { "echo1k" => "msg/s", "echo10k" => "msg/s", "fanout1k" => "deliveries/s", "fanout10k" => "deliveries/s" }.freeze

rows = [] # [label, {server => value}, better (:high/:low), format]
CELL_NAMES.each do |cell, label|
  next unless recs.any? { |r| r["metric"] == cell }
  rows << ["#{label}: #{UNIT[cell] || "req/s"}", servers.to_h { |s| [s, val(recs, s, cell, "rate")] }, :high, :int]
  rows << ["#{label}: p50 ms", servers.to_h { |s| [s, val(recs, s, cell, "p50")] }, :low, :ms]
  rows << ["#{label}: p99 ms", servers.to_h { |s| [s, val(recs, s, cell, "p99")] }, :low, :ms]
  rows << ["#{label}: p99.9 ms", servers.to_h { |s| [s, val(recs, s, cell, "p999")] }, :low, :ms]
end
rows << ["Idle memory (footprint, whole process tree) MB", servers.to_h { |s| [s, val(recs, s, "start", "idle_fp_mb")] }, :low, :mb]
CELL_NAMES.each do |cell, label|
  next unless recs.any? { |r| r["metric"] == cell }
  rows << ["Peak memory under #{label.sub(/ `[^`]+`/, "")} MB", servers.to_h { |s| [s, val(recs, s, cell, "peak_fp_mb")] }, :low, :mb]
end
rows << ["Cold start to first answer ms", servers.to_h { |s| [s, val(recs, s, "start", "start_ms")] }, :low, :ms1]
cmed = ->(s, k) { median((compiles[s] || []).map { |r| r[k] }) }
rows << ["Cold build of the app s (2 jobs)", servers.to_h { |s| [s, cmed.(s, "cold_s")] }, :low, :s]
rows << ["Rebuild after a one-line change s (2 jobs)", servers.to_h { |s| [s, cmed.(s, "incr_s")] }, :low, :s]
rows << ["Binary / deploy size MB", servers.to_h { |s| [s, val(recs, s, "start", "size_mb")] }, :low, :mb]

def fmt(v, f)
  return "-" if v.nil?
  case f
  when :int then v.round.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
  when :ms then v >= 100 ? format("%.0f", v) : v >= 10 ? format("%.1f", v) : format("%.2f", v)
  when :ms1 then format("%.1f", v)
  when :s then v >= 10 ? format("%.1f", v) : format("%.2f", v)
  when :mb then v >= 100 ? format("%.0f", v) : format("%.2f", v)
  end
end

losses = []
lines = []
ratios = []
lines << "| Row | " + servers.join(" | ") + " | Winner | Rusp | Rusp/C |"
lines << "|---|" + servers.map { "--:" }.join("|") + "|---|---|--:|"
rows.each do |label, vals, better, f|
  have = vals.compact
  next if have.empty?
  ranked = have.sort_by { |_, v| better == :high ? -v : v }
  best = ranked.first
  rank = ranked.index { |s, _| s == "Rusp" }
  rusp = vals["Rusp"]
  mark = if rusp.nil? then "-"
         elsif rank.zero? then "wins"
         else
           gap = better == :high ? (best[1] / rusp - 1) * 100 : (rusp / best[1] - 1) * 100
           losses << [label, best[0], gap]
           format("#%d of %d (%s +%.0f%%)", rank + 1, ranked.size, best[0], gap)
         end
  cells = servers.map { |s| v = vals[s]; s == best[0] ? "**#{fmt(v, f)}**" : fmt(v, f) }
  # Rusp's cost against C's: above 1.0 Rusp is worse (C's rate over Rusp's; Rusp's time/memory over C's).
  c = vals["C"]
  ratio = rusp && c && rusp > 0 && c > 0 ? (better == :high ? c / rusp : rusp / c) : nil
  ratios << [label, ratio, f == :mb] if ratio
  lines << "| #{label} | #{cells.join(" | ")} | #{best[0]} | #{mark} | #{ratio ? format("%.2fx", ratio) : "-"} |"
end

load = servers.to_h do |s|
  ls = recs.select { |r| r["server"] == s && r["metric"] == "load" }
  [s, ls.map { |r| "#{r["load_before"][0]}->#{r["load_after"][0]}" }.join(", ")]
end
errs = recs.select { |r| r["errors"] }.group_by { |r| r["server"] }.transform_values { |a| a.sum { |r| r["errors"].to_i + r["connect_failed"].to_i } }

File.open(OUT, "w") do |f|
  f.puts "# bench/fresh results"
  f.puts
  f.puts "A brand-new Rusp app (`rusp new`, one scaffolded SQLite resource, one Action Cable channel: bench/fresh/app) " \
         "against the same app in C, Rust, Go, Bun, Node and Elixir/Phoenix (bench/fresh/SPEC.md), every server alone, " \
         "the same load generator (bench/fresh/loadgen/fload.c, 4 threads, closed loop, #{ENV["DUR"] || 5} s per cell after a 1 s warm-up) on the same machine, " \
         "under the shared build lock (no build or test suite running). Median of each server's last #{KEEP} rounds; rounds interleave the servers in rotating order."
  f.puts
  f.puts "Machine: #{`sysctl -n machdep.cpu.brand_string`.strip}, #{`sysctl -n hw.ncpu`.strip} cores, macOS #{`sw_vers -productVersion`.strip}. " \
         "Rusp commit measured: `#{commit}`. Generated #{Time.now.utc.strftime("%Y-%m-%d %H:%M UTC")}."
  f.puts
  f.puts "Memory is macOS phys_footprint summed over the server's whole process tree (bench/mem.rb); peak = highest 0.25 s sample during the cell. " \
         "Cold start: spawn to the first answered `GET /items/1.json`, second exec of the binary (the first pays the code-signature check). " \
         "Deploy size: the binary, or what a deploy needs (runtime binary + app + runtime dependencies; a Phoenix release directory)."
  f.puts
  f.puts lines
  f.puts
  f.puts "**Winner** in bold. Rusp column: `wins`, or its rank and the leader's margin over it."
  f.puts
  f.puts "Load average (1 min) before -> after each server's run, per round:"
  f.puts
  servers.each { |s| f.puts "- #{s}: #{load[s]}" }
  f.puts
  f.puts "Errors + failed connects over the rounds kept: " + servers.map { |s| "#{s} #{errs[s].to_i}" }.join(", ") + "."
  f.puts
  f.puts "Rows Rusp loses: #{losses.size} of #{rows.count { |r| !r[1].compact.empty? }}."
  f.puts
  f.puts "## The servers"
  f.puts
  f.puts File.read(File.join(FRESH, "SERVERS.md")).sub(/\A# .*\n+/, "") if File.exist?(File.join(FRESH, "SERVERS.md"))
  f.puts
  f.puts "## Rows by Rusp/C, worst first"
  f.puts
  f.puts "Bar: every other runtime beaten on every row, and Rusp within about 1.2x of C (memory rows within about 1.5x)."
  f.puts
  ratios.sort_by { |_, r, _| -r }.each do |label, r, mem|
    over = r > (mem ? 1.5 : 1.2)
    f.puts format("- %.2fx %s%s", r, label, over ? " (over the bar)" : "")
  end
end
puts File.read(OUT)
