# Memory measurement shared by the harnesses, and a command-line probe.
#
# RSS (ps) counts every resident page a process maps, including pages it
# shares with others: the binary's text, the dyld shared cache, and the
# copy-on-write pages a forked worker still shares with its parent. Summed
# over a process tree it counts each shared page once per process.
# phys_footprint (macOS; what Activity Monitor and jetsam use) counts the
# dirty and compressed memory a process is charged for: no clean file-backed
# text, no shared cache. On Linux the nearest number is the sum of
# Private_Dirty + Swap (+ one share of the shared pages: Pss) from
# /proc/<pid>/smaps_rollup; footprint_mb returns Pss there.
#
#   ruby bench/mem.rb PID            # per-process RSS and footprint of PID's tree
#   ruby bench/mem.rb PID -v         # plus footprint's categories, summed over the tree
module Mem
  module_function

  def tree(pid)
    kids = `pgrep -P #{pid}`.split.map(&:to_i)
    [pid] + kids.flat_map { |k| tree(k) }
  end

  def rss_mb(pids)
    return 0.0 if pids.empty?
    `ps -o rss= -p #{pids.join(",")} 2>/dev/null`.split.sum(&:to_i) / 1024.0
  end

  # pid => phys_footprint in MB (one `footprint` call for the whole set).
  def footprints(pids)
    return {} if pids.empty?
    if RUBY_PLATFORM.include?("darwin")
      args = pids.flat_map { |p| ["-p", p.to_s] }
      out = IO.popen(["footprint", *args, "--noCategories", "-f", "bytes"], err: File::NULL, &:read).to_s
      res = {}
      out.scan(/\[(\d+)\]: .*?phys_footprint: (\d+) B/m) { |pid, b| res[pid.to_i] = b.to_i / 1048576.0 }
      res
    else
      pids.to_h do |p|
        t = File.read("/proc/#{p}/smaps_rollup") rescue ""
        [p, t[/^Pss:\s+(\d+)/, 1].to_i / 1024.0]
      end
    end
  end

  def footprint_mb(pids) = footprints(pids).values.sum

  # Footprint categories (dirty bytes) summed over pids: { "Malloc Small" => MB, ... }
  def categories(pids)
    args = pids.flat_map { |p| ["-p", p.to_s] }
    out = IO.popen(["footprint", *args, "-f", "bytes"], err: File::NULL, &:read).to_s
    sums = Hash.new(0.0)
    out.each_line do |l|
      next unless (m = l.match(/^\s*(\d+) B\s+(\d+) B\s+(\d+) B\s+(\d+)\s+(.+?)\s*$/))
      next if m[5] == "TOTAL" || m[5].start_with?("---")
      sums[m[5]] += m[1].to_i / 1048576.0
    end
    sums
  end
end

if $0 == __FILE__
  root = ARGV[0].to_i
  abort "usage: ruby bench/mem.rb PID [-v]" if root <= 0
  pids = Mem.tree(root)
  fp = Mem.footprints(pids)
  pids.each do |p|
    printf("%7d  RSS %7.1f MB  footprint %7.1f MB\n", p, Mem.rss_mb([p]), fp[p].to_f)
  end
  printf("total    RSS %7.1f MB  footprint %7.1f MB  (%d processes)\n", Mem.rss_mb(pids), fp.values.sum, pids.size)
  if ARGV.include?("-v")
    Mem.categories(pids).sort_by { |_, v| -v }.each { |k, v| printf("  %8.2f MB  %s\n", v, k) if v >= 0.05 }
  end
end
