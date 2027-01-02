# Memory under load, black-box against examples/hello as `rusp build`
# compiles it (macOS: phys_footprint, what bench/mem.rb and the benchmark
# tables read; elsewhere the test is skipped, the budgets being macOS's):
#   * a fixed pool of two workers, all accepting, under keep-alive load:
#     no process's footprint passes its budget at any sample -- the master,
#     and each worker (its collector's room, its malloc zone, its statics);
#   * the master and the workers run with one malloc magazine
#     (MallocMaxMagazines=1, lean_master.rb), whether the server started
#     as the master or as a solo process that handed over under load;
#   * the whole tree under the same load stays within its budget.
# The budgets are what 0.1.0.alpha6 measured plus a margin
# (docs/performance-memory.md, section 19): a change that makes every
# worker hold more under load fails here before a benchmark shows it.
#   RUSP_TEST_PORT=8750 ruby test/peak_memory_feature_test.rb [build/hello-peak]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"
require_relative "../bench/mem"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "examples/hello/app.rb")
BIN = File.expand_path(ARGV.shift || File.join(ROOT, "build/hello-peak"))
DARWIN = RUBY_PLATFORM.include?("darwin")

def hello_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = [APP] + Dir.glob(File.join(ROOT, "lib/**/*.rb")) + [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if DARWIN && hello_stale?
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", APP, "-o", BIN, out: File::NULL)
end

BASE = (ENV["RUSP_TEST_PORT"] || (8750 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-peak-memory")

# Budgets in MB (phys_footprint): the peaks measured on 0.1.0.alpha6
# (master 1.11-1.13, workers 2.97-3.05, tree 7.06-7.19 under this load,
# 58-82k responses) plus ~20%.
MASTER_MB = 1.4
WORKER_MB = 3.6
TREE2_MB = 8.5

class PeakMemoryTest < Minitest::Test
  def setup
    skip "phys_footprint budgets are macOS's" unless DARWIN
  end

  def start(port, env = {})
    log = File.join(DIR, "server-#{port}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "SECRET_KEY_BASE" => "e" * 64 }.merge(env),
                        [BIN, BIN], out: log, err: log, chdir: DIR, pgroup: true)
    (@groups ||= []) << pid
    Timeout.timeout(30) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    [pid, log]
  end

  def teardown
    (@groups || []).each { |g| Process.kill("KILL", -g) rescue nil }
  end

  def stop(pid)
    Process.kill("TERM", pid)
    Timeout.timeout(15) { Process.wait(pid) }
  rescue StandardError
    Process.kill("KILL", -pid) rescue nil
  end

  def kids(pid)
    `pgrep -P #{pid}`.split.map(&:to_i)
  end

  # Keep-alive GETs of / on `conns` connections from as many threads until
  # `secs` pass; answers the number of responses. Each response is read
  # whole (Content-Length), so every request was served.
  def load(port, conns, secs)
    stop_at = Process.clock_gettime(Process::CLOCK_MONOTONIC) + secs
    req = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n"
    n = 0
    lock = Mutex.new
    threads = Array.new(conns) do
      Thread.new do
        s = TCPSocket.new("127.0.0.1", port)
        got = 0
        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < stop_at
          s.write(req)
          head = +""
          head << s.readpartial(4096) until head.include?("\r\n\r\n")
          h, rest = head.split("\r\n\r\n", 2)
          len = h[/content-length: *(\d+)/i, 1].to_i
          rest << s.readpartial(4096) while rest.bytesize < len
          got += 1
        end
        s.close
        lock.synchronize { n += got }
      end
    end
    threads.each(&:join)
    n
  end

  # Samples the footprint of every process of the tree every 0.25 s while
  # the block runs: answers [{pid => peak MB}, peak of the tree's sum].
  def peaks(root)
    top = Hash.new(0.0)
    tree_top = 0.0
    done = false
    th = Thread.new do
      until done
        fp = Mem.footprints(Mem.tree(root))
        fp.each { |p, mb| top[p] = mb if mb > top[p] }
        sum = fp.values.sum
        tree_top = sum if sum > tree_top
        sleep 0.25
      end
    end
    yield
    done = true
    th.join
    [top, tree_top]
  end

  # The environment a process of ours runs with (ps -E: its own user's).
  def environ(pid)
    `ps -wwE -o command= -p #{pid}`
  end

  def test_a_fixed_pool_under_load_stays_within_its_budgets
    port = BASE
    pid, log = start(port, "RUSP_WORKERS" => "2", "RUSP_ELASTIC" => "0", "RUSP_SOLO" => "0")
    Timeout.timeout(10) { sleep 0.1 until kids(pid).size >= 2 }
    served = 0
    top, tree = peaks(pid) { served = load(port, 16, 4.0) }
    assert_operator served, :>, 2000, "the load was served (#{File.read(log)[-400..]})"
    workers = kids(pid)
    assert_equal 2, workers.size
    master = top[pid]
    $stderr.puts format("peaks: master %.2f, workers %s, tree %.2f MB (%d responses)", master, workers.map { |w| format("%.2f", top[w]) }.join(" "), tree, served) if ENV["VERBOSE"]
    assert_operator master, :>, 0.1, "the master's footprint was read"
    assert_operator master, :<=, MASTER_MB, format("master peaked at %.2f MB", master)
    workers.each do |w|
      assert_operator top[w], :>, 0.5, "worker #{w}'s footprint was read"
      assert_operator top[w], :<=, WORKER_MB, format("worker %d peaked at %.2f MB (budget %.1f)", w, top[w], WORKER_MB)
    end
    assert_operator tree, :<=, TREE2_MB, format("the tree peaked at %.2f MB", tree)
    # One malloc magazine in every process of the tree.
    ([pid] + workers).each { |p| assert_includes environ(p), "MallocMaxMagazines=1", "process #{p}" }
  ensure
    stop(pid) if pid
  end

  # (The hand-over after a quiet spell runs the program again as the
  # master through the same environment as the one under load: lm_solo_env.)
  def test_a_solo_server_hands_over_with_one_magazine
    port = BASE + 1
    pid, log = start(port, "RUSP_SOLO" => "1", "RUSP_ELASTIC_LOG" => "1", "RUSP_WORKER0_IDLE_S" => "1")
    refute_includes environ(pid), "MallocMaxMagazines", "a solo process starts as it was run (no exec before serving)"
    assert_equal 1, load(port, 1, 0.01).clamp(0, 1)
    Timeout.timeout(15) { sleep 0.1 until File.read(log).include?("the master alone") }
    assert_includes environ(pid), "MallocMaxMagazines=1", "the master after the hand-over (#{File.read(log)[-400..]})"
  ensure
    stop(pid) if pid
  end
end
