# On-demand workers (Config#min_workers, lib/rusp/server/server.rb),
# black-box against examples/ops:
#   * an idle server runs RUSP_MIN_WORKERS workers, not one per core;
#   * a worker stuck in a long request makes the supervisor fork another,
#     which serves new connections meanwhile;
#   * a forked worker stops once idle (RUSP_WORKER_IDLE_S) and the server
#     keeps answering;
#   * an explicit RUSP_WORKERS keeps that many running; the default is
#     on-demand (one worker at boot), RUSP_MIN_WORKERS=-1 forks every worker;
#   * the default pool's worker 0 stops after RUSP_WORKER0_IDLE_S of quiet
#     (the master alone) and the next request is served;
#   * a burst forks every worker at once; the extras stop once quiet and the
#     worker left serves the next request.
#   RUSP_TEST_PORT=8600 ruby test/on_demand_feature_test.rb [examples/ops/bin/ops]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"
require "etc"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/ops")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/ops"))

def ops_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.{rb,js,css}")) +
         [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if ops_stale?
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", chdir: APP_DIR, out: File::NULL)
end

BASE = (ENV["RUSP_TEST_PORT"] || (8600 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-on-demand")

class OnDemandTest < Minitest::Test
  def start(port, env)
    log = File.join(DIR, "server-#{port}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "DATABASE_PATH" => File.join(DIR, "ops-#{port}.sqlite3"),
                          "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "e" * 64, "RUSP_OTLP_ENDPOINT" => "",
                          "RUSP_ELASTIC_LOG" => "1" }.merge(env), [BIN, BIN], out: log, err: log, chdir: DIR)
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    sleep 0.5
    [pid, log]
  end

  def stop(pid)
    Process.kill("TERM", pid)
    Timeout.timeout(15) { Process.wait(pid) }
  rescue StandardError
    Process.kill("KILL", pid) rescue nil
  end

  # The master's worker processes (the job runner, if any, is not one).
  def workers(master, log)
    runners = File.read(log).scan(/job runner booted \(pid (\d+)\)/).flatten.map(&:to_i)
    `pgrep -P #{master}`.split.map(&:to_i) - runners
  end

  def get(port, path)
    s = TCPSocket.new("127.0.0.1", port)
    s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    r = s.read
    s.close
    [r[9, 3], r.split("\r\n\r\n", 2)[1].to_s]
  end

  def test_idle_runs_min_workers_and_a_stuck_one_gets_help
    port = BASE
    pid, log = start(port, "RUSP_WORKERS" => "4", "RUSP_MIN_WORKERS" => "1", "RUSP_WORKER_IDLE_S" => "1")
    begin
      assert_equal 1, workers(pid, log).size, "one worker while idle"
      st, first = get(port, "/ops/pid")
      assert_equal "200", st
      t = Thread.new { get(port, "/ops/slow?ms=2500") }
      sleep 0.2
      t0 = Time.now
      st, other = get(port, "/ops/pid")
      assert_equal "200", st
      refute_equal first, other, "a forked worker answered while the first was busy"
      assert_operator Time.now - t0, :<, 2.0, "served before the slow request ended"
      assert_equal "200", t.value[0]
      assert_match(/on-demand: stuck; 1 worker\(s\) forked/, File.read(log))
      # The forked worker stops once idle; the server keeps answering.
      Timeout.timeout(10) { sleep 0.1 until workers(pid, log).size == 1 }
      assert_match(/on-demand: worker 1 idle for \d+s; stopping/, File.read(log))
      10.times { assert_equal "200", get(port, "/ops/pid")[0] }
      refute_match(/exited \(/, File.read(log), "nothing crashed")
    ensure
      stop(pid)
    end
  end

  # The default is on-demand: one worker from boot, more under load;
  # RUSP_MIN_WORKERS=-1 forks one per core at boot.
  def test_default_boots_one_worker_and_min_minus_one_forks_every_worker
    port = BASE + 2
    pid, log = start(port, "RUSP_WORKER_IDLE_S" => "1")
    begin
      sleep 2
      assert_equal 1, workers(pid, log).size
    ensure
      stop(pid)
    end
    port = BASE + 4
    pid, log = start(port, "RUSP_MIN_WORKERS" => "-1")
    begin
      Timeout.timeout(10) { sleep 0.1 until workers(pid, log).size == Etc.nprocessors }
    ensure
      stop(pid)
    end
  end

  # After RUSP_WORKER0_IDLE_S of quiet the default pool is the master
  # alone; the next request is served by a worker 0 forked for it.
  def test_default_pool_retires_to_the_master_alone_and_comes_back
    port = BASE + 3
    pid, log = start(port, "RUSP_WORKER0_IDLE_S" => "2")
    begin
      assert_equal "200", get(port, "/ops/pid")[0]
      Timeout.timeout(20) { sleep 0.2 until workers(pid, log).empty? }
      assert_match(/on-demand: worker 0 idle for \d+s; stopping/, File.read(log))
      st, _ = get(port, "/ops/pid")
      assert_equal "200", st, "the first request after the quiet spell is served"
      assert_equal 1, workers(pid, log).size
      5.times { assert_equal "200", get(port, "/ops/pid")[0] }
      refute_match(/exited \(/, File.read(log), "nothing crashed")
    ensure
      stop(pid)
    end
  end

  # A burst of connections forks every other worker at once; once they go
  # quiet the extras (parked off the listener first) stop, and the next
  # request is served at once by the worker left, which then blocks idle.
  def test_burst_forks_every_worker_then_the_extras_stop_and_the_next_request_is_served
    port = BASE + 5
    pid, log = start(port, "RUSP_WORKER_IDLE_S" => "1", "RUSP_WORKER0_IDLE_S" => "0")
    begin
      assert_equal 1, workers(pid, log).size
      socks = Array.new(24) { TCPSocket.new("127.0.0.1", port) }
      socks.each { |c| c.write("GET /ops/pid HTTP/1.1\r\nHost: localhost\r\n\r\n") }
      Timeout.timeout(15) { sleep 0.1 until workers(pid, log).size == Etc.nprocessors }
      assert_match(/on-demand: \d+ connections; \d+ worker\(s\) forked/, File.read(log))
      socks.each(&:close)
      Timeout.timeout(30) { sleep 0.2 until workers(pid, log).size == 1 }
      # ...and stay stopped: nothing forks them again while all is quiet.
      forks = File.read(log).scan(/worker\(s\) forked/).size
      sleep 4
      assert_equal 1, workers(pid, log).size, "the extras stay stopped while quiet"
      assert_equal forks, File.read(log).scan(/worker\(s\) forked/).size, "no fork while quiet"
      st = Timeout.timeout(5) { get(port, "/ops/pid")[0] }
      assert_equal "200", st, "the worker left takes connections"
      5.times { assert_equal "200", Timeout.timeout(5) { get(port, "/ops/pid")[0] } }
      refute_match(/exited \(/, File.read(log), "nothing crashed")
    ensure
      stop(pid)
    end
  end

  def test_explicit_workers_keep_a_fixed_pool
    port = BASE + 1
    pid, log = start(port, "RUSP_WORKERS" => "3", "RUSP_WORKER_IDLE_S" => "1")
    begin
      sleep 2
      assert_equal 3, workers(pid, log).size
    ensure
      stop(pid)
    end
  end
end
