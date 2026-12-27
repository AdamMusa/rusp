# The listening socket, black-box against examples/ops:
#   * right after boot, parallel first requests (connected the moment the
#     port opens) are all answered within a second;
#   * a second server on a port a Rusp server holds fails to start, says
#     why, and the first one keeps answering every request;
#   * a port another program holds on an overlapping address (the
#     wildcard beside loopback, either way round) is refused too: with
#     SO_REUSEADDR both would bind, and one of them would get connections
#     it never answers;
#   * `rusp doctor` reports a port another Rusp server holds as in use
#     (port_free?, which `rusp server` uses to pick the next free port).
#   RUSP_TEST_PORT=8350 ruby test/listener_feature_test.rb [examples/ops/bin/ops]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/ops")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/ops"))
RUSP = File.join(ROOT, "bin/rusp")

def ops_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.{rb,js,css}")) + [RUSP]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if ops_stale?
  unless File.exist?(RUSP)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(RUSP, "build", chdir: APP_DIR, out: File::NULL)
end

BASE = (ENV["RUSP_TEST_PORT"] || (8350 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-listener")

class ListenerTest < Minitest::Test
  def spawn_server(port, env = {}, tag = "a")
    log = File.join(DIR, "server-#{port}-#{tag}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "DATABASE_PATH" => File.join(DIR, "ops-#{port}-#{tag}.sqlite3"),
                          "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "l" * 64, "RUSP_OTLP_ENDPOINT" => "" }.merge(env),
                        [BIN, BIN], out: log, err: log, chdir: DIR, pgroup: true)
    [pid, log]
  end

  def wait_open(port)
    Timeout.timeout(30) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.02
        retry
      end
    end
  end

  def stop(pid)
    return unless pid
    Process.kill("TERM", pid)
    Timeout.timeout(15) { Process.wait(pid) }
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  rescue Timeout::Error
    Process.kill("-KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  end

  # One request on its own connection: [status, seconds].
  def get(port, path = "/ops/pid", timeout = 5)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    s = TCPSocket.new("127.0.0.1", port)
    s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    r = IO.select([s], nil, nil, timeout) ? (s.read rescue "") : ""
    s.close
    [r[/\AHTTP\/1.1 (\d+)/, 1] || "none", Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0]
  end

  def test_first_requests_after_boot_are_answered_at_once
    [1, 8].each_with_index do |workers, k|
      port = BASE + k
      pid, log = spawn_server(port, { "RUSP_WORKERS" => workers.to_s })
      begin
        # Connected the moment the port opens: they wait in the listen
        # queue while the workers start.
        socks = []
        Timeout.timeout(30) do
          until socks.size == 16
            begin
              socks << TCPSocket.new("127.0.0.1", port)
            rescue Errno::ECONNREFUSED
              sleep 0.002
            end
          end
        end
        t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        res = socks.map do |s|
          Thread.new do
            s.write("GET /ops/pid HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
            r = IO.select([s], nil, nil, 5) ? (s.read rescue "") : ""
            [r[/\AHTTP\/1.1 (\d+)/, 1] || "none", Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0]
          end
        end.map(&:value)
        socks.each { |s| s.close rescue nil }
        slow = res.reject { |code, secs| code == "200" && secs < 1.0 }
        assert_empty slow, "#{workers} worker(s): first requests not answered within 1 s: #{slow.inspect}\n#{File.read(log)}"
      ensure
        stop(pid)
      end
    end
  end

  def test_a_second_server_on_the_port_fails_and_the_first_keeps_answering
    port = BASE + 2
    a, = spawn_server(port, { "RUSP_WORKERS" => "2" }, "a")
    b = nil
    begin
      wait_open(port)
      b, blog = spawn_server(port, { "RUSP_WORKERS" => "2" }, "b")
      st = nil
      Timeout.timeout(30) { _, st = Process.wait2(b) }
      b = nil
      refute st.success?, "the second server started on a port the first one holds"
      assert_match(/cannot listen on 127\.0\.0\.1:#{port} \((another server is already listening there|address in use)/, File.read(blog))
      codes = 40.times.map { get(port)[0] }
      assert_equal ["200"] * 40, codes, "the first server stopped answering"
    ensure
      stop(b)
      stop(a)
    end
  end

  # Another program's listener on an overlapping address: [foreign host,
  # Rusp's HOST].
  def test_a_port_held_on_an_overlapping_address_is_refused
    [["0.0.0.0", "127.0.0.1"], ["127.0.0.1", "0.0.0.0"]].each_with_index do |(theirs, ours), k|
      port = BASE + 3 + k
      foreign = Socket.new(:INET, :STREAM)
      foreign.setsockopt(:SOCKET, :REUSEADDR, true) # (as most servers do)
      foreign.bind(Addrinfo.tcp(theirs, port))
      foreign.listen(16)
      pid, log = spawn_server(port, { "HOST" => ours, "RUSP_WORKERS" => "1" }, "o#{k}")
      begin
        st = nil
        Timeout.timeout(30) { _, st = Process.wait2(pid) }
        pid = nil
        refute st.success?, "started on #{ours}:#{port} beside another program's #{theirs}:#{port}"
        assert_match(/cannot listen on #{Regexp.escape(ours)}:#{port} \(another server is already listening there\)/, File.read(log))
      ensure
        stop(pid)
        foreign.close
      end
    end
  end

  def test_doctor_reports_a_port_another_rusp_server_holds
    port = BASE + 5
    a, = spawn_server(port, { "RUSP_WORKERS" => "1" })
    begin
      wait_open(port)
      ["127.0.0.1", "0.0.0.0"].each do |host|
        out = IO.popen({ "PORT" => port.to_s, "HOST" => host }, [RUSP, "doctor"], chdir: APP_DIR, err: [:child, :out], &:read)
        assert_match(/(?:warn|!)\s+port #{port}: in use/, out, "HOST=#{host}") # (the mark is "!" in a UTF-8 locale)
      end
      assert_equal "200", get(port)[0]
    ensure
      stop(a)
    end
  end
end
