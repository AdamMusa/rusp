# Writes parked on another connection's SQLite lock (Rusp::DB.parkable?,
# EventLoop#park_try in lib/rusp/server/park.rb), black-box against bench/crud-rusp with one
# worker:
#   * while another process holds the database's write lock, a write
#     request waits for it -- and the same worker goes on answering reads
#     on its other connections meanwhile (it used to sleep in SQLite's busy
#     handler, and every connection of the worker waited with it);
#   * once the lock is released the parked write completes (201), and a
#     request pipelined behind it on its connection is answered after it,
#     in order;
#   * a write that waits longer than the busy timeout (5 s) fails as
#     before (500), and the worker keeps serving;
#   * a lock held for a moment is waited for in the busy handler
#     (RUSP_PARK_WRITE_WAIT_MS), the request not run twice.
# And the read snapshot an event loop's pass shares (Rusp::DB.pass_scoped?):
# with two workers, a write answered on one is seen by reads pipelined on
# every connection afterwards, while other connections keep both workers'
# passes busy with reads of their own.
#   RUSP_TEST_PORT=8600 ruby test/park_feature_test.rb [bench/crud-rusp/bin/crud-rusp]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"
require "fileutils"
require "json"
require "sqlite3"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "bench/crud-rusp")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/crud-rusp"))
SEED = File.join(ROOT, "bench/crud/seed.sqlite3")

def crud_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.rb")) +
         [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

unless File.exist?(SEED)
  abort "bench/crud/seed.sqlite3 missing (ruby bench/crud/seed.rb)" unless system("ruby", File.join(ROOT, "bench/crud/seed.rb"))
end
if crud_stale?
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", chdir: APP_DIR, out: File::NULL)
end

PORT = (ENV["RUSP_TEST_PORT"] || (8600 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-park")
DB_PATH = File.join(DIR, "crud.sqlite3")
FileUtils.cp(SEED, DB_PATH)

class ParkTest < Minitest::Test
  def setup
    @pid = Process.spawn({ "PORT" => PORT.to_s, "CRUD_DB" => DB_PATH, "RUSP_WORKERS" => "1", "SECRET_KEY_BASE" => "p" * 64 }, [BIN, BIN],
                         out: File.join(DIR, "server.log"), err: File.join(DIR, "server.log"), pgroup: true)
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", PORT).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
  end

  def teardown
    Process.kill("-TERM", @pid) rescue nil
    Process.wait(@pid) rescue nil
  end

  def request(method, path, body = nil)
    "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\n" +
      (body ? "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" : "") + "\r\n" + (body || "")
  end

  # Reads one response (status, body) from s.
  def response(s)
    head = +""
    head << s.readpartial(1) until head.end_with?("\r\n\r\n")
    len = head[/content-length: (\d+)/i, 1].to_i
    body = +""
    body << s.readpartial(len - body.bytesize) while body.bytesize < len
    [head[/\AHTTP\/1\.1 (\d+)/, 1].to_i, body]
  end

  def create_body(title)
    JSON.generate({ "article" => { "title" => title, "body" => "b", "author_id" => 1 } })
  end

  # A write lock held by another process for `secs`.
  def hold_lock(secs)
    db = SQLite3::Database.new(DB_PATH)
    db.busy_timeout = 5000
    db.execute("BEGIN IMMEDIATE")
    Thread.new do
      sleep secs
      db.execute("COMMIT")
      db.close
    end
  end

  def test_reads_go_on_while_a_write_waits_for_the_lock
    w = TCPSocket.new("127.0.0.1", PORT)
    r = TCPSocket.new("127.0.0.1", PORT)
    # both connections are open (and on the one worker) before the lock
    w.write(request("GET", "/articles/1"))
    assert_equal 200, response(w)[0]
    r.write(request("GET", "/articles/2"))
    assert_equal 200, response(r)[0]
    release = hold_lock(1.0)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    # the write, and a read pipelined behind it on the same connection
    w.write(request("POST", "/articles", create_body("parked")) + request("GET", "/articles/3"))
    sleep 0.1
    r.write(request("GET", "/articles/4"))
    st, _ = response(r)
    read_s = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_equal 200, st
    assert_operator read_s, :<, 0.6, "a read on another connection waited for the parked write (#{read_s.round(3)} s)"
    st, body = response(w)
    write_s = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_equal 201, st, body
    assert_equal "parked", JSON.parse(body)["title"]
    assert_operator write_s, :>=, 0.9, "the write did not wait for the lock"
    st, body = response(w) # the pipelined read, after the write
    assert_equal 200, st
    assert_equal 3, JSON.parse(body)["id"]
    release.join
  ensure
    w&.close
    r&.close
  end

  def test_reads_on_another_worker_see_a_write_answered_before_them
    port = PORT + 1
    log = File.join(DIR, "server2.log")
    pid = Process.spawn({ "PORT" => port.to_s, "CRUD_DB" => DB_PATH, "RUSP_WORKERS" => "2", "SECRET_KEY_BASE" => "p" * 64 }, [BIN, BIN],
                        out: log, err: log, pgroup: true)
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    conns = Array.new(6) { TCPSocket.new("127.0.0.1", port) }
    # Other clients keep reading (pipelined) all along, so a worker is
    # often in the middle of a pass, its snapshot open, when the reads
    # below arrive.
    stop = false
    noise = Array.new(4) do |k|
      Thread.new do
        n = TCPSocket.new("127.0.0.1", port)
        until stop
          n.write(request("GET", "/articles/#{10 + k}") * 8)
          8.times { response(n) }
        end
        n.close
      end
    end
    40.times do |round|
      w = conns[round % conns.size]
      title = "snapshot #{round}"
      w.write(request("PATCH", "/articles/7", JSON.generate({ "article" => { "title" => title } })))
      st, body = response(w)
      assert_equal 200, st, body
      readers = conns.reject { |c| c.equal?(w) }
      readers.each { |r| r.write(request("GET", "/articles/8") + request("GET", "/articles/7")) }
      readers.each do |r|
        assert_equal 200, response(r)[0]
        st, body = response(r)
        assert_equal 200, st
        assert_equal title, JSON.parse(body)["title"], "a read sent after the write was answered ran on an older snapshot"
      end
    end
  ensure
    stop = true
    noise&.each(&:join)
    conns&.each(&:close)
    if pid
      Process.kill("-TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  # A write that meets a lock held for a moment (another worker's write)
  # waits for it in SQLite's busy handler, up to RUSP_PARK_WRITE_WAIT_MS
  # (100 ms), instead of unwinding its request and running it again later:
  # the create's author lookup runs once. With the wait at 0 (the old
  # first attempt) the request is set aside and runs again.
  def test_a_write_waits_briefly_for_a_lock_before_its_request_is_set_aside
    [["", 1], ["0", 2]].each do |wait, runs|
      port = PORT + 2
      log = File.join(DIR, "server-wait#{wait}.log")
      env = { "PORT" => port.to_s, "CRUD_DB" => DB_PATH, "RUSP_WORKERS" => "1", "SECRET_KEY_BASE" => "p" * 64, "RUSP_LOG_SQL" => "1" }
      env["RUSP_PARK_WRITE_WAIT_MS"] = wait unless wait.empty?
      pid = Process.spawn(env, [BIN, BIN], out: log, err: log, pgroup: true)
      begin
        Timeout.timeout(20) do
          begin
            TCPSocket.new("127.0.0.1", port).close
          rescue Errno::ECONNREFUSED
            sleep 0.05
            retry
          end
        end
        w = TCPSocket.new("127.0.0.1", port)
        release = hold_lock(0.05)
        w.write(request("POST", "/articles", create_body("waited #{wait}")))
        st, body = response(w)
        assert_equal 201, st, body
        release.join
        w.close
        sleep 0.2 # (the log line of the last statement)
        lookups = File.read(log).scan('FROM "authors" WHERE').size
        if runs == 1
          assert_equal 1, lookups, "the write did not wait for the lock: its request ran #{lookups} times"
        else
          assert_operator lookups, :>=, 2, "with RUSP_PARK_WRITE_WAIT_MS=0 the write's request was not set aside"
        end
      ensure
        Process.kill("-TERM", pid) rescue nil
        Process.wait(pid) rescue nil
      end
    end
  end

  def test_a_write_past_the_busy_timeout_fails_and_the_worker_goes_on
    release = hold_lock(6.0)
    w = TCPSocket.new("127.0.0.1", PORT)
    w.write(request("POST", "/articles", create_body("too late")))
    sleep 0.2
    r = TCPSocket.new("127.0.0.1", PORT)
    r.write(request("GET", "/articles/5"))
    assert_equal 200, response(r)[0]
    st, _ = response(w)
    assert_equal 500, st
    release.join
    w2 = TCPSocket.new("127.0.0.1", PORT)
    w2.write(request("POST", "/articles", create_body("after")))
    assert_equal 201, response(w2)[0]
  ensure
    w&.close
    r&.close
    w2&.close
  end
end
