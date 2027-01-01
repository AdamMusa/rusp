# An app whose actions use Thread, Mutex and Queue (test/fixtures/threads/app.rb):
# Spinel links its threaded runtime into the binary, and each request
# spawns threads inside a worker's event loop. Built with `rusp build`, run:
#   * under the lean master (the fixed tree): one thread, four threads
#     sharing a Mutex and a Queue, a thread that sleeps;
#   * 32 connections at once, 20 requests each, every one spawning threads,
#     on one worker: every answer right, the worker still there;
#   * with the master in Ruby (RUSP_LEAN_MASTER=0) and several workers.
#
#   SPINEL=/path/to/spinel ruby test/threads_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "timeout"
require "socket"

ROOT = File.expand_path("..", __dir__)
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
WORK = Dir.mktmpdir("rusp-threads")
Minitest.after_run { FileUtils.rm_rf(WORK) }
BASE = (ENV["RUSP_TEST_PORT"] || (8760 + rand(30))).to_i

class ThreadsFeatureTest < Minitest::Test
  APP = File.join(ROOT, "test/fixtures/threads/app.rb")

  def self.binary
    @binary ||= begin
      out = File.join(WORK, "threads")
      env = { "SPINEL" => SPINEL_BIN, "RUSP_BUILD_JOBS" => ENV["RUSP_BUILD_JOBS"] || "2" }
      log, st = Open3.capture2e(env, RbConfig.ruby, File.join(ROOT, "exe/rusp"), "build", APP, "-o", out, chdir: WORK)
      [st.success? && File.executable?(out) ? out : nil, log]
    end
  end

  def bin
    skip "no Spinel (SPINEL=/path/to/spinel)" unless SPINEL_BIN
    b, log = self.class.binary
    assert b, "the app did not build:\n#{log}"
    b
  end

  def start(port, env = {})
    b = bin
    log = File.join(WORK, "server-#{port}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "SECRET_KEY_BASE" => "e" * 64 }.merge(env), [b, b], out: log, err: log, chdir: WORK)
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

  def stop(pid)
    Process.kill("TERM", pid)
    Timeout.timeout(15) { Process.wait(pid) }
  rescue StandardError
    Process.kill("KILL", pid) rescue nil
  end

  def get(port, path)
    Timeout.timeout(30) do
      s = TCPSocket.new("127.0.0.1", port)
      s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      r = s.read.to_s
      s.close
      [r[9, 3], r.split("\r\n\r\n", 2)[1].to_s]
    end
  end

  # n requests on one keep-alive connection; the bodies, in order.
  def keep_alive(port, path, n)
    s = TCPSocket.new("127.0.0.1", port)
    bodies = []
    Timeout.timeout(60) do
      n.times do
        s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
        head = +""
        head << s.readpartial(1) until head.end_with?("\r\n\r\n")
        len = head[/content-length: *(\d+)/i, 1].to_i
        body = +""
        body << s.readpartial(len - body.bytesize) while body.bytesize < len
        bodies << body
      end
    end
    bodies
  ensure
    s&.close
  end

  def test_threads_in_actions_under_the_lean_master
    port = BASE
    # (RUSP_SOLO=0: this app has no database and no WebSockets, so it would
    # serve solo, in the process it was started in, without a worker 0)
    pid, log = start(port, "RUSP_WORKERS" => "1", "RUSP_SOLO" => "0")
    begin
      assert_equal ["200", "threads=42"], get(port, "/")
      assert_equal ["200", "sum=10 queued=6"], get(port, "/many")
      assert_equal ["200", "slept=7"], get(port, "/sleepy")
      assert_match(/worker 0 booted/, File.read(log))
    ensure
      stop(pid)
    end
  end

  def test_concurrent_requests_each_spawning_threads
    port = BASE + 1
    pid, log = start(port, "RUSP_WORKERS" => "1")
    begin
      clients = Array.new(32) { Thread.new { keep_alive(port, "/many", 20) } }
      bodies = clients.flat_map(&:value)
      assert_equal 640, bodies.size
      assert_equal ["sum=10 queued=6"], bodies.uniq
      assert_equal ["200", "threads=42"], get(port, "/"), "the worker still serves"
      refute_match(/exited|ERROR/, File.read(log))
    ensure
      stop(pid)
    end
  end

  def test_threads_with_the_master_in_ruby
    port = BASE + 2
    pid, log = start(port, "RUSP_LEAN_MASTER" => "0", "RUSP_WORKERS" => "2")
    begin
      clients = Array.new(8) { Thread.new { keep_alive(port, "/many", 10) } }
      assert_equal ["sum=10 queued=6"], clients.flat_map(&:value).uniq
      assert_equal ["200", "threads=42"], get(port, "/")
      refute_match(/exited|ERROR/, File.read(log))
    ensure
      stop(pid)
    end
  end
end
