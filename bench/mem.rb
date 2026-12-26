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
require "socket"

module Mem
  module_function

  # Starts a server and answers [pid, milliseconds from spawn to its first
  # HTTP response]. Measured warm and finely:
  # * the server is started and stopped once first, untimed: macOS checks
  #   the code signature of an executable on its first exec (~80 ms here),
  #   which would otherwise land on whichever server was built last;
  # * the port is polled every 0.2 ms with a GET (a 20-50 ms poll
  #   quantizes every server to one or two polls).
  # spawn_opts go to Process.spawn (out:, err:, pgroup:, chdir:).
  def start_server(env, argv, port, spawn_opts = {}, timeout: 30, warm: true, path: "/")
    if warm
      pid, = start_server(env, argv, port, spawn_opts, timeout: timeout, warm: false, path: path)
      stop_server(pid, spawn_opts[:pgroup])
      sleep 0.3
    end
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pid = Process.spawn(env || {}, *argv, **spawn_opts)
    deadline = t0 + timeout
    req = "GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
    loop do
      begin
        c = TCPSocket.new("127.0.0.1", port)
        c.write(req)
        r = c.read(12).to_s
        c.close
        break if r.start_with?("HTTP/1.")
      rescue SystemCallError, IOError
        nil
      end
      raise "#{argv.flatten.first} exited during startup (#{$?.inspect})" if Process.wait(pid, Process::WNOHANG)
      raise "#{argv.flatten.first}: no response on port #{port} after #{timeout}s" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.0002
    end
    [pid, ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000).round(1)]
  end

  def stop_server(pid, group = false)
    Process.kill("TERM", group ? -pid : pid) rescue nil
    50.times do
      return if Process.wait(pid, Process::WNOHANG)
      sleep 0.1
    end
    Process.kill("KILL", group ? -pid : pid) rescue nil
    Process.wait(pid) rescue nil
  end

  def tree(pid)
    kids = `pgrep -P #{pid}`.split.map(&:to_i)
    [pid] + kids.flat_map { |k| tree(k) }
  end

  # CPU seconds [user + system, user] a server's process tree has used,
  # counting processes that exited: a tree sampled only at the start and
  # end of a cell loses the CPU of every worker that exits in between (on-
  # demand workers stop when idle, recycled ones are replaced), which once
  # made a cell's CPU per request negative. The first call for a root
  # starts a thread that samples the tree every 100 ms and keeps each
  # process's last value; an exited process keeps the value of its last
  # sample (at most 100 ms of its CPU is missed).
  CPU_SEEN = {} # root pid => { pid => [total, user] }
  CPU_LOCK = Mutex.new

  def clock_secs(t)
    t.split(":").map(&:to_f).reverse.each_with_index.sum { |v, i| v * (60**i) }
  end

  def cpu_sample(root)
    pids = tree(root)
    out = `ps -o pid=,time=,utime= -p #{pids.join(",")} 2>/dev/null`
    CPU_LOCK.synchronize do
      seen = (CPU_SEEN[root] ||= {})
      out.each_line do |l|
        pid, a, b = l.split
        next if b.nil?
        tot = clock_secs(a)
        usr = clock_secs(b)
        old = seen[pid.to_i]
        seen[pid.to_i] = [tot, usr] if old.nil? || tot >= old[0]
      end
    end
  end

  def cpu_total(root)
    unless CPU_SEEN.key?(root)
      CPU_SEEN[root] = {}
      Thread.new do
        loop do
          sleep 0.1
          break unless (Process.kill(0, root) rescue false)
          cpu_sample(root)
        end
      end
    end
    cpu_sample(root)
    CPU_LOCK.synchronize do
      v = CPU_SEEN[root].values
      [v.sum { |x| x[0] }, v.sum { |x| x[1] }]
    end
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

  # Peak memory of a server's tree while something runs: samples RSS and
  # footprint every `every` seconds on a thread until the returned stopper
  # is called, which answers [peak RSS MB, peak footprint MB].
  #   stop = Mem.peak(pid); ...load...; peak_rss, peak_fp = stop.call
  def peak(root, every: 0.5)
    top = [0.0, 0.0]
    done = false
    th = Thread.new do
      until done
        pids = tree(root)
        r = rss_mb(pids)
        f = footprint_mb(pids)
        top[0] = r if r > top[0]
        top[1] = f if f > top[1]
        sleep every
      end
    end
    lambda do
      done = true
      th.join
      top
    end
  end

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
