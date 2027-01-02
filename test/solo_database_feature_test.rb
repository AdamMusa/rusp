# Solo for a database app (lib/rusp/server/lean_master.rb, lean_solo),
# black-box against bench/crud-rusp as `rusp build` compiles it (SQLite,
# no job classes, no WebSockets), with the default pool:
#   * one process serves: no master, no database-step process; the
#     database setup (the check for pending migrations) ran in it before
#     the socket opened;
#   * a write is checkpointed into the database file by the process
#     itself on a quiet tick (there is no checkpointer process);
#   * under load it hands over to the master on the same socket, with
#     writes going on across the hand-over (the old generation's
#     connection to the database is its own), and every write is kept;
#   * SIGKILLed, its watchdog runs it again on the same database;
#   * SIGTERM stops it cleanly.
#   RUSP_TEST_PORT=8640 ruby test/solo_database_feature_test.rb [bench/crud-rusp/bin/crud-rusp]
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
         Dir.glob(File.join(ROOT, "cli/*.rb")) + [File.join(ROOT, "bin/rusp")]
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

BASE = (ENV["RUSP_TEST_PORT"] || (8640 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-solo-db")

class SoloDatabaseTest < Minitest::Test
  def start(port, env = {})
    @db = File.join(DIR, "crud-#{port}.sqlite3")
    FileUtils.cp(SEED, @db)
    @seeded = count(@db)
    log = File.join(DIR, "server-#{port}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "CRUD_DB" => @db, "SECRET_KEY_BASE" => "d" * 64 }.merge(env), [BIN, BIN],
                        out: log, err: log, chdir: DIR, pgroup: true)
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
    Timeout.timeout(20) { Process.wait2(pid) }[1]
  rescue StandardError
    Process.kill("KILL", pid) rescue nil
    nil
  end

  def kids(pid) = `pgrep -P #{pid}`.split.map(&:to_i)

  def request(method, path, body = nil)
    "#{method} #{path} HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\n" +
      (body ? "Content-Type: application/json\r\nContent-Length: #{body.bytesize}\r\n" : "") + "\r\n" + (body || "")
  end

  # One response on s: [status, head, body].
  def response(s)
    head = +""
    Timeout.timeout(10) { head << s.readpartial(1) until head.end_with?("\r\n\r\n") }
    len = head[/content-length: (\d+)/i, 1].to_i
    body = +""
    Timeout.timeout(10) { body << s.readpartial(len - body.bytesize) while body.bytesize < len }
    [head[%r{\AHTTP/1\.1 (\d+)}, 1].to_i, head, body]
  end

  def call(port, method, path, body = nil)
    s = TCPSocket.new("127.0.0.1", port)
    s.write(request(method, path, body).sub("\r\n\r\n", "\r\nConnection: close\r\n\r\n"))
    r = response(s)
    s.close
    r
  end

  def create_body(title)
    JSON.generate({ "article" => { "title" => title, "body" => "b", "author_id" => 1 } })
  end

  # Articles in db (titled title when given).
  def count(db, title = nil)
    d = SQLite3::Database.new(db, readonly: true)
    n = title ? d.execute("SELECT count(*) FROM articles WHERE title = ?", [title]).first.first : d.execute("SELECT count(*) FROM articles").first.first
    d.close
    n
  end

  def test_one_process_sets_the_database_up_serves_checkpoints_and_stops
    port = BASE
    pid, log = start(port, "RUSP_SOLO_WATCHDOG" => "0", "RUSP_WORKER0_IDLE_S" => "0") # (no quiet hand-over to the master alone)
    begin
      assert_equal [], kids(pid), "one process: no master, no database step, no checkpointer"
      st, _, body = call(port, "POST", "/articles", create_body("first"))
      assert_equal 201, st, body
      id = JSON.parse(body)["id"]
      assert_equal 200, call(port, "GET", "/articles/#{id}")[0]
      # The database file alone (no WAL beside it) has the row once the
      # process has checkpointed on a quiet tick.
      copy = File.join(DIR, "copy-#{port}.sqlite3")
      found = false
      Timeout.timeout(10) do
        until found
          sleep 0.3
          FileUtils.cp(@db, copy)
          found = count(copy, "first") == 1
          File.delete(copy)
        end
      end
      assert found, "checkpointed by the solo process"
      assert_equal [], kids(pid)
      st = stop(pid)
      assert st&.success?, "it exits 0"
      assert_match(/shut down cleanly/, File.read(log))
    ensure
      Process.kill("KILL", pid) rescue nil
    end
  end

  def test_under_load_it_hands_over_to_the_master_and_keeps_every_write
    port = BASE + 1
    # (the hand-over at RUSP_WORKER_SPREAD connections: 24 clients from this
    # process do not saturate the solo loop, which is what the other two
    # reasons to hand over wait for)
    pid, log = start(port, "RUSP_ELASTIC_LOG" => "1", "RUSP_SOLO_WATCHDOG" => "0", "RUSP_WORKER_SPREAD" => "16")
    begin
      # 24 clients, each sending its next write as soon as it has its
      # answer (a connection the old generation answers with
      # Connection: close is opened again): more than one worker serves.
      created = 0
      errors = []
      lock = Mutex.new
      t_end = Time.now + 20
      threads = Array.new(24) do |i|
        Thread.new do
          c = TCPSocket.new("127.0.0.1", port)
          k = 0
          until (File.read(log).include?("the master takes over") && k >= 10) || Time.now > t_end
            c.write(request("POST", "/articles", create_body("w#{i}-#{k}")))
            st, head, body = response(c)
            lock.synchronize { st == 201 ? created += 1 : errors << "#{st} #{body}" }
            k += 1
            next unless head =~ /^connection: close\r$/i
            c.close
            c = TCPSocket.new("127.0.0.1", port)
          end
          c.close
        rescue StandardError => e
          lock.synchronize { errors << "client #{i}: #{e.class}: #{e.message}" }
        end
      end
      threads.each(&:join)
      assert_equal [], errors, "every write across the hand-over answered 201"
      assert_match(/the master takes over/, File.read(log))
      Timeout.timeout(20) { sleep 0.1 until kids(pid).any? }
      assert_equal 201, call(port, "POST", "/articles", create_body("after"))[0]
      created += 1
      st = stop(pid)
      assert st&.success?, "the master exits 0"
      assert_equal @seeded + created, count(@db), "every write kept"
      refute_match(/crashed|database setup failed/, File.read(log))
    ensure
      Process.kill("KILL", pid) rescue nil
    end
  end

  def test_killed_with_sigkill_its_watchdog_serves_the_same_database
    port = BASE + 2
    pid, log = start(port, "RUSP_WORKER0_IDLE_S" => "0", "RUSP_SOLO_WATCHDOG" => "1")
    begin
      assert_equal 201, call(port, "POST", "/articles", create_body("before"))[0]
      Timeout.timeout(10) { sleep 0.02 until kids(pid).size == 1 }
      w = kids(pid).first
      Process.kill("KILL", pid)
      Process.wait(pid)
      st = Timeout.timeout(10) do
        loop do
          r = begin
            call(port, "POST", "/articles", create_body("after"))[0]
          rescue SystemCallError, Timeout::Error, NoMethodError
            nil
          end
          break r if r
          sleep 0.01
        end
      end
      assert_equal 201, st
      assert_match(/was killed; its watchdog runs the program again on the same socket/, File.read(log))
      assert_equal @seeded + 2, count(@db)
      pid = w
    ensure
      stop(pid)
    end
  end
end
