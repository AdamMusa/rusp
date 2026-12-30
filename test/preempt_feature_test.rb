# Preemption (lib/rusp/server/coroutine.rb, Rusp.co_preempt in
# lib/rusp/server/park.rb), black-box against bench/fault-rusp with one
# worker: a request that computes for long (/cpu?ms=N spins N ms) is
# parked after RUSP_PREEMPT_MS of running, so the worker answers its other
# connections meanwhile instead of after the hog:
#   * "/" on another connection is answered while a 600 ms hog runs, and
#     the hog still answers, with the requests pipelined behind it after
#     it, in order;
#   * two hogs on one worker share it (both end near their own deadline,
#     not one after the other);
#   * RUSP_PREEMPT_MS=0: the hog keeps the worker to its end (as before).
# Needs a Spinel with --poll-hook (its runtime declares sp_poll_hook): with
# another the test is skipped.
#   RUSP_TEST_PORT=8700 ruby test/preempt_feature_test.rb [build/fault-rusp]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
BIN = File.expand_path(ARGV.first && !ARGV.first.start_with?("-") ? ARGV.shift : File.join(ROOT, "build/fault-rusp"))
APP = File.join(ROOT, "bench/fault-rusp/app.rb")
SPINEL_BIN = ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel")
HOOK = File.read(File.join(File.dirname(SPINEL_BIN), "lib/sp_sched.h")).include?("sp_poll_hook") rescue false

def fault_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(ROOT, "lib/**/*.rb")) + [APP, File.join(ROOT, "cli/rusp.rb")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if HOOK && fault_stale?
  rusp = File.join(ROOT, "bin/rusp")
  abort "could not build bin/rusp" unless File.exist?(rusp) || system({ "SPINEL" => SPINEL_BIN }, File.join(ROOT, "cli/build.sh"))
  abort "rusp build failed" unless system({ "SPINEL" => SPINEL_BIN }, rusp, "build", APP, "-o", BIN, out: File::NULL)
end

PORT = (ENV["RUSP_TEST_PORT"] || (8700 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-preempt")

class PreemptTest < Minitest::Test
  def start(env = {})
    skip "Spinel without --poll-hook (#{SPINEL_BIN})" unless HOOK
    @pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "1", "RUSP_PARK" => "1", "SECRET_KEY_BASE_DUMMY" => "1",
                           "RUSP_LOG_LEVEL" => "error" }.merge(env), [BIN, BIN],
                         out: File.join(DIR, "server.log"), err: File.join(DIR, "server.log"), pgroup: true)
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", PORT).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    # (serving: its workers up, past a solo start's hand-over)
    Timeout.timeout(20) do
      sleep 0.05 until (get("/")[0] == 200 rescue false)
    end
  end

  def teardown
    return unless @pid
    Process.kill("-TERM", @pid) rescue nil
    Process.wait(@pid) rescue nil
    # (until no process of it holds the port: the next test's server is
    # the one that answers there)
    Timeout.timeout(10) do
      loop do
        TCPSocket.new("127.0.0.1", PORT).close
        sleep 0.05
      rescue Errno::ECONNREFUSED
        break
      rescue SystemCallError
        sleep 0.05
      end
    end
  end

  def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # One response (status, body) from s.
  def read_response(s)
    head = +""
    head << s.readpartial(4096) until head.include?("\r\n\r\n")
    h, body = head.split("\r\n\r\n", 2)
    len = h[/content-length:\s*(\d+)/i, 1].to_i
    body << s.readpartial(4096) while body.bytesize < len
    rest = body.byteslice(len..)
    [h[/\AHTTP\/1\.1 (\d+)/, 1].to_i, body.byteslice(0, len), rest]
  end

  def get(path)
    s = TCPSocket.new("127.0.0.1", PORT)
    s.write("GET #{path} HTTP/1.1\r\nHost: x\r\n\r\n")
    Timeout.timeout(10) { read_response(s)[0, 2] }
  ensure
    s&.close
  end

  def stat(name)
    get("/costats")[1][/\b#{name}=(-?\d+)/, 1].to_i
  end

  def test_other_connections_are_answered_while_a_hog_runs
    start
    hog = TCPSocket.new("127.0.0.1", PORT)
    t0 = now
    # the hog, with a request pipelined behind it
    hog.write("GET /cpu?ms=600 HTTP/1.1\r\nHost: x\r\n\r\nGET /pid HTTP/1.1\r\nHost: x\r\n\r\n")
    sleep 0.1
    took = []
    3.times do
      a = now
      assert_equal [200, "ok"], get("/"), File.read(File.join(DIR, "server.log"))
      took << now - a
    end
    assert now - t0 < 0.55, "answered before the hog's end"
    assert took.max < 0.3, "the other connection waited #{took.max.round(3)} s"
    buf = +""
    Timeout.timeout(10) do
      st, body, rest = read_response(hog)
      assert_equal [200, "ok"], [st, body]
      assert now - t0 >= 0.6
      buf << rest.to_s
      buf << hog.readpartial(4096) until buf.include?("\r\n\r\n") && buf.split("\r\n\r\n", 2)[1].to_s.size >= buf[/content-length:\s*(\d+)/i, 1].to_i
      assert_match(/\A\d+\z/, buf.split("\r\n\r\n", 2)[1][0, buf[/content-length:\s*(\d+)/i, 1].to_i])
    end
    hog.close
    assert stat("preempts") > 0
  end

  def test_two_hogs_share_the_worker
    start
    t0 = now
    socks = 2.times.map do
      s = TCPSocket.new("127.0.0.1", PORT)
      s.write("GET /cpu?ms=300 HTTP/1.1\r\nHost: x\r\n\r\n")
      s
    end
    ends = socks.map do |s|
      st, = Timeout.timeout(10) { read_response(s) }
      s.close
      [st, now - t0]
    end
    assert_equal [200, 200], ends.map(&:first)
    # one after the other, the second would end at ~0.6 s
    assert ends.map(&:last).max < 0.5, "ended at #{ends.map { |e| e[1].round(3) }}"
  end

  def test_off_keeps_the_worker_to_the_hogs_end
    start("RUSP_PREEMPT_MS" => "0")
    hog = TCPSocket.new("127.0.0.1", PORT)
    t0 = now
    hog.write("GET /cpu?ms=400 HTTP/1.1\r\nHost: x\r\n\r\n")
    sleep 0.1
    assert_equal [200, "ok"], get("/")
    assert now - t0 >= 0.38, "answered during the hog with preemption off"
    Timeout.timeout(10) { assert_equal 200, read_response(hog)[0] }
    hog.close
    assert_equal 0, stat("preempts")
  end
end
