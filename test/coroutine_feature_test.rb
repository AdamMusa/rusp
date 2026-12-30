# The C coroutine engine (lib/rusp/server/coroutine.rb), compiled by Spinel
# on its own (test/fixtures/coroutine/probe.rb) and run:
#   * resume and park answers, nesting off the loop's stack;
#   * a SystemStackError from a deep recursion, and an exception that is
#     not a StandardError, end only their coroutine (resume answers -1),
#     and later coroutines run;
#   * tasks and channels pass values in order; an exception raised after
#     a park reaches the task's caller; a rescue inside a coroutine
#     catches one raised after a park and may park again in its clause;
#   * cancellation raises Rusp::Cancelled at the park point and ensure
#     blocks run; a timed-out Channel#pop raises it too;
#   * break, next and a method's return from inside blocks, across parks;
#   * the GC keeps what parked coroutines hold (200 of them, several
#     collections), and runs while a coroutine allocates;
#   * 100,000 short coroutines leave nothing live and only the warm pool
#     of stacks mapped;
#   * in the server: a stop, and a solo process's hand-over to the master,
#     answer the requests parked when they begin;
#   * all of it with compact parking (the default: one shared run stack, a
#     parked coroutine keeps a copy of what it used, read by the GC through
#     an address translation) and with private stacks.
# Building the probe is also the check that the trampoline's direct call
# of Rusp.co_entry matches the C Spinel generates for it: a renamed or
# re-typed method is a compile error here.
#
#   SPINEL=/path/to/spinel ruby test/coroutine_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "timeout"
require "socket"

ROOT = File.expand_path("..", __dir__)
WINDOWS = Gem.win_platform?
# (Windows: Spinel's make writes spinel with no .exe, which Ruby does not
# call executable; bin/rusp is a script run by this Ruby there)
def runnable?(f) = File.executable?(f) || (WINDOWS && File.file?(f))
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && runnable?(f) }
WORK = Dir.mktmpdir("rusp-co")
Minitest.after_run { FileUtils.rm_rf(WORK) }

class CoroutineTest < Minitest::Test
  PROBE = File.join(ROOT, "test/fixtures/coroutine/probe.rb")

  def self.binary(incremental)
    @bins ||= {}
    @bins[incremental] ||= begin
      out = File.join(WORK, incremental ? "probe-inc" : "probe")
      out += ".exe" if Gem.win_platform? # (the compiler writes out.exe there)
      args = [SPINEL_BIN, PROBE, "-o", out]
      args << "--incremental" if incremental
      args << "--cc=gcc -I#{File.join(ROOT, "lib/rusp/win32")}" if Gem.win_platform? # (Rusp's Windows headers first, as `rusp build` puts them)
      log, st = Open3.capture2e(*args)
      [st.success? && File.executable?(out) ? out : nil, log]
    end
  end

  def run_probe(bin, env = {})
    out = +""
    st = nil
    Timeout.timeout(600) do
      out, st = Open3.capture2e(env, bin)
    end
    [out, st]
  end

  def assert_probe(incremental, env = {})
    skip "no Spinel (SPINEL=/path/to/spinel)" unless SPINEL_BIN
    bin, log = self.class.binary(incremental)
    assert bin, "the probe did not compile (a changed Rusp.co_entry signature fails here):\n#{log}"
    out, st = run_probe(bin, env)
    $stderr.puts out.lines.grep(/^stats /).join
    fails = out.lines.grep(/^FAIL/)
    assert fails.empty?, fails.join
    assert st.success?, out
    assert_includes out, "all ok"
    %w[on resume\ parks stack\ overflow\ contained raise\ across\ park cancel\ runs\ ensure
       break\ next\ return\ across\ parks gc\ keeps\ parked\ roots churn\ leaks\ nothing].each do |name|
      assert_match(/^ok #{Regexp.escape(name)}$/, out)
    end
  end

  def test_engine
    assert_probe(false)
  end

  # The smallest stacks (asking for 16 KB gets the floor: Spinel's 64 KB
  # allocator margin plus 64 KB): the deep recursion overflows sooner,
  # everything else still fits.
  def test_engine_small_stacks
    assert_probe(false, "RUSP_CO_COMPACT" => "0", "RUSP_CO_STACK_KB" => "16", "RUSP_CO_POOL" => "8")
  end

  # Private stacks (RUSP_CO_COMPACT=0): each coroutine on a stack of its
  # own instead of the shared run stack with a copy kept while parked.
  def test_engine_private_stacks
    assert_probe(false, "RUSP_CO_COMPACT" => "0")
  end

  # Development builds compile in parts (--incremental): the trampoline
  # must still find Rusp.co_entry.
  def test_engine_incremental_build
    assert_probe(true)
  end
end

# The same engine inside the server: bench/fault-rusp built by bin/rusp,
# one worker. Its code names park points (Rusp.sleep_ms, sleep in its
# actions), so rusp build turns parking on by default: no RUSP_PARK here.
class CoroutineServerTest < Minitest::Test
  RUSP = File.join(ROOT, "bin/rusp")
  APP = File.join(ROOT, "bench/fault-rusp/app.rb")
  PORT = (ENV["RUSP_TEST_PORT"] || (13_060 + rand(30))).to_i

  def self.server_bin
    @server_bin ||= begin
      out = File.join(WORK, WINDOWS ? "fault-rusp.exe" : "fault-rusp")
      rusp = WINDOWS ? [RbConfig.ruby, RUSP] : [RUSP]
      log, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, *rusp, "build", APP, "-o", out)
      [st.success? ? out : nil, log]
    end
  end

  def get(path)
    s = TCPSocket.new("127.0.0.1", PORT)
    s.write("GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    head, body = s.read.split("\r\n\r\n", 2)
    [head[/HTTP\/1\.1 (\d+)/, 1].to_i, body.to_s]
  ensure
    s&.close
  end

  def with_server(env)
    skip "no bin/rusp (cli/build.sh)" unless runnable?(RUSP)
    bin, log = self.class.server_bin
    assert bin, "bench/fault-rusp did not build:\n#{log}"
    # (Windows: RUSP_WORKERS=0 serves in the started process, no supervisor)
    group = WINDOWS ? { new_pgroup: true } : { pgroup: true }
    # (the previous test's server gone from the port first: its last
    # processes may still be draining, and a connect would reach them)
    Timeout.timeout(20) do
      loop do
        TCPSocket.new("127.0.0.1", PORT).close
        sleep 0.05
      rescue SystemCallError
        break
      end
    end
    # (a production boot needs a secret: SECRET_KEY_BASE_DUMMY makes one per boot)
    pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => WINDOWS ? "0" : "1", "SECRET_KEY_BASE_DUMMY" => "1" }.merge(env), bin,
                        out: File::NULL, err: File::NULL, **group)
    Timeout.timeout(30) do
      begin
        TCPSocket.new("127.0.0.1", PORT).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    yield pid
  ensure
    if pid
      Process.kill(WINDOWS ? "KILL" : "-TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  # A recursion that runs into the coroutine's guard answers 500; the
  # same worker then serves the next requests, parked or not.
  def assert_overflow_contained(env)
    with_server(env) do
      code, w1 = get("/pid")
      assert_equal 200, code
      code, = get("/deep")
      assert_equal 500, code
      code, w2 = get("/pid")
      assert_equal 200, code
      assert_equal w1, w2, "the worker was replaced: the overflow escaped its request"
      code, = get("/sleep?ms=20")
      assert_equal 200, code
    end
  end

  def test_build_turns_parking_on
    skip "no bin/rusp (cli/build.sh)" unless runnable?(RUSP)
    bin, log = self.class.server_bin
    assert bin, log
    assert_match(/parking\s+on \(app uses /, log)
  end

  def test_overflow_is_a_500_compact
    assert_overflow_contained({})
  end

  def test_overflow_is_a_500_private_stacks
    assert_overflow_contained("RUSP_CO_COMPACT" => "0")
  end

  # Parked requests overlap: 40 requests that each wait 300 ms on one
  # worker take about 300 ms, not 12 s -- Rusp.sleep_ms, and the plain
  # `sleep` of an action.
  def test_waits_overlap
    assert_overlap("/sleep?ms=300")
  end

  def test_controller_sleep_overlaps
    assert_overlap("/block?ms=300")
  end

  # RUSP_PARK=0 overrides the build's default: the plain sleep blocks.
  def test_park_off_blocks
    with_server("RUSP_PARK" => "0") do
      t0 = Time.now
      threads = Array.new(6) { Thread.new { get("/block?ms=300")[0] } }
      assert_equal [200] * 6, threads.map(&:value)
      assert Time.now - t0 >= 1.5, "#{(Time.now - t0).round(2)} s: the sleeps overlapped with parking off"
    end
  end

  # Requests parked when a drain begins are in flight, not idle: a stop
  # answers them (within RUSP_SHUTDOWN_GRACE_MS), and so does the old
  # generation of a solo process's hand-over to the master under load
  # (more than 16 connections), which used to close them unanswered.
  def assert_parked_answered(env, n)
    with_server(env) do |pid|
      socks = Array.new(n) { TCPSocket.new("127.0.0.1", PORT) }
      socks.each { |s| s.write("GET /sleep?ms=1500 HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n") }
      sleep 0.5
      yield pid if block_given?
      codes = socks.map do |s|
        s.read.to_s[/\AHTTP\/1\.1 (\d+)/, 1].to_i
      rescue SystemCallError
        0
      ensure
        s.close
      end
      assert_equal [200] * n, codes, "parked requests closed unanswered: #{codes.tally.inspect}"
    end
  end

  def test_a_stop_answers_parked_requests
    assert_parked_answered({}, 8) { |pid| Process.kill("TERM", pid) }
  end

  def test_a_solo_hand_over_answers_parked_requests
    skip "no solo on Windows" if WINDOWS
    assert_parked_answered({ "RUSP_WORKERS" => "4" }, 40)
  end

  def assert_overlap(path)
    with_server({}) do
      t0 = Time.now
      threads = Array.new(40) { Thread.new { get(path)[0] } }
      codes = threads.map(&:value)
      assert_equal [200] * 40, codes
      assert Time.now - t0 < 6, "#{(Time.now - t0).round(2)} s for 40 overlapping 300 ms waits"
    end
  end
end

# Coroutine timers run with no request in flight: a Rusp.spawn block that
# sleeps 50 ms in a loop keeps waking while nothing else happens (the
# loop's pass runs due coroutine timers, and its wait ends at the next one;
# not only while requests are parked).
class CoroutineSpawnTimerTest < Minitest::Test
  RUSP = File.join(ROOT, "bin/rusp")
  APP = File.join(ROOT, "test/fixtures/coroutine/spawn_tick.rb")
  PORT = (ENV["RUSP_TEST_PORT"] || (13_100 + rand(30))).to_i + 40

  def self.bin
    @bin ||= begin
      out = File.join(WORK, WINDOWS ? "spawn-tick.exe" : "spawn-tick")
      rusp = WINDOWS ? [RbConfig.ruby, RUSP] : [RUSP]
      log, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, *rusp, "build", APP, "-o", out)
      [st.success? ? out : nil, log]
    end
  end

  def get(path)
    s = TCPSocket.new("127.0.0.1", PORT)
    s.write("GET #{path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
    s.read.split("\r\n\r\n", 2)[1].to_s
  ensure
    s&.close
  end

  def check(env)
    skip "no bin/rusp (cli/build.sh)" unless runnable?(RUSP)
    bin, log = self.class.bin
    assert bin, "the fixture did not build:\n#{log}"
    group = WINDOWS ? { new_pgroup: true } : { pgroup: true }
    pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => WINDOWS ? "0" : "1", "SECRET_KEY_BASE_DUMMY" => "1" }.merge(env), bin,
                        out: File::NULL, err: File::NULL, **group)
    Timeout.timeout(30) do
      begin
        TCPSocket.new("127.0.0.1", PORT).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    assert_equal "started", get("/start")
    sleep 3 # no request in flight
    n = get("/count").to_i
    assert n >= 20, "the spawned block woke #{n} times in 3 s of 50 ms sleeps with no request in flight"
    assert n <= 70, "#{n} wakes: it did not sleep"
  ensure
    if pid
      Process.kill(WINDOWS ? "KILL" : "-TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  def test_spawned_sleep_wakes_without_requests
    check({})
  end

  def test_spawned_sleep_wakes_with_parking_off
    check("RUSP_PARK" => "0")
  end
end
