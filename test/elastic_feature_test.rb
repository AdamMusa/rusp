# Elastic workers (lib/facet/server/elastic.rb), black-box against
# examples/ops:
#   * with two workers pinned active, keep-alive connections are evened out
#     between them (descriptors passed over SCM_RIGHTS) and every request on
#     every connection is still answered;
#   * a worker stuck in a long request stops accepting: new connections are
#     served by another worker meanwhile;
#   * killing the only accepting worker (kill -9) does not stop new
#     connections from being served.
#   FACET_TEST_PORT=8600 ruby test/elastic_feature_test.rb [examples/ops/bin/ops]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/ops")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/ops"))

def ops_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.{rb,js,css}")) +
         [File.join(ROOT, "bin/facet")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if ops_stale?
  facet = File.join(ROOT, "bin/facet")
  unless File.exist?(facet)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/facet" unless ok
  end
  abort "facet build failed" unless system(facet, "build", chdir: APP_DIR, out: File::NULL)
end

BASE = (ENV["FACET_TEST_PORT"] || (8600 + rand(40))).to_i
DIR = Dir.mktmpdir("facet-elastic")

# A keep-alive HTTP/1.1 connection.
class KeepAlive
  def initialize(port)
    @s = TCPSocket.new("127.0.0.1", port)
  end

  # GET path; answers [status, body].
  def get(path)
    @s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    head = +""
    head << @s.readpartial(1) until head.end_with?("\r\n\r\n")
    len = head[/content-length: *(\d+)/i, 1].to_i
    body = +""
    body << @s.readpartial(len - body.bytesize) while body.bytesize < len
    [head[9, 3], body]
  end

  def close
    @s.close
  end
end

class ElasticTest < Minitest::Test
  def start(port, env)
    log = File.join(DIR, "server-#{port}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "DATABASE_PATH" => File.join(DIR, "ops-#{port}.sqlite3"),
                          "FACET_ENV" => "production", "SECRET_KEY_BASE" => "e" * 64, "FACET_OTLP_ENDPOINT" => "",
                          "FACET_ELASTIC_LOG" => "1" }.merge(env), [BIN, BIN], out: log, err: log, chdir: DIR)
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    sleep 0.5 # every worker has joined the board
    [pid, log]
  end

  def stop(pid)
    Process.kill("TERM", pid)
    Timeout.timeout(15) { Process.wait(pid) }
  rescue StandardError
    Process.kill("KILL", pid) rescue nil
  end

  def pid_over_new_connection(port)
    c = KeepAlive.new(port)
    st, body = c.get("/ops/pid")
    c.close
    assert_equal "200", st
    body.to_i
  end

  def test_keep_alive_connections_move_between_active_workers
    port = BASE
    pid, log = start(port, "FACET_WORKERS" => "3", "FACET_ELASTIC_ACTIVE" => "2")
    begin
      conns = Array.new(24) { KeepAlive.new(port) }
      seen = Hash.new(0)
      # Several rounds: connections accepted unevenly are evened out
      # between the two active workers while idle between requests.
      12.times do
        conns.each do |c|
          st, body = c.get("/ops/pid")
          assert_equal "200", st
          seen[body.to_i] += 1
        end
        sleep 0.15
      end
      assert_equal 2, seen.size, "two active workers answer: #{seen}"
      # The last round: both active workers hold some of the 24 connections.
      last = Hash.new(0)
      conns.each { |c| last[c.get("/ops/pid")[1].to_i] += 1 }
      assert_equal 2, last.size, "connections are spread over both active workers: #{last}"
      assert_operator last.values.min, :>=, 6, "evened out: #{last}"
      conns.each(&:close)
    ensure
      stop(pid)
    end
  end

  def test_a_stuck_worker_stops_accepting
    port = BASE + 1
    pid, log = start(port, "FACET_WORKERS" => "2")
    begin
      first = pid_over_new_connection(port)
      t = Thread.new do
        c = KeepAlive.new(port)
        r = c.get("/ops/slow?ms=2500")
        c.close
        r
      end
      sleep 0.2
      t0 = Time.now
      other = pid_over_new_connection(port)
      waited = Time.now - t0
      refute_equal first, other, "another worker answered while the first was busy"
      assert_operator waited, :<, 2.0, "served before the slow request ended (#{waited.round(2)} s)"
      assert_equal "200", t.value[0]
    ensure
      stop(pid)
    end
  end

  def test_killing_the_accepting_worker
    port = BASE + 2
    pid, log = start(port, "FACET_WORKERS" => "2")
    begin
      victim = pid_over_new_connection(port)
      Process.kill("KILL", victim)
      t0 = Time.now
      answered = Timeout.timeout(5) do
        begin
          pid_over_new_connection(port)
        rescue SystemCallError, EOFError
          sleep 0.02
          retry
        end
      end
      refute_equal victim, answered
      assert_operator Time.now - t0, :<, 2.0
    ensure
      stop(pid)
    end
  end
end
