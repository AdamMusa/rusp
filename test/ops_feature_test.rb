# Production features of a built app (examples/notes): the /up health
# check, JSON request logs with request ids, log levels, .env loading,
# `--check`, and zero-downtime reload on SIGHUP.
#
#   ruby test/ops_feature_test.rb [examples/notes/bin/notes]
require "minitest/autorun"
require "net/http"
require "json"
require "socket"
require "timeout"
require "tmpdir"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
BIN = File.expand_path(ARGV.shift || File.join(ROOT, "examples/notes/bin/notes"))
BASE = (ENV["RUSP_TEST_PORT"] || 8530).to_i

class OpsTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rusp-ops")
    @pids = []
  end

  def teardown
    @pids.each do |pid|
      Process.kill("TERM", pid) rescue nil
      Timeout.timeout(15) { Process.wait(pid) } rescue nil
    end
    FileUtils.rm_rf(@dir)
  end

  def start(env, port, bin: BIN)
    log = File.join(@dir, "server-#{port}.log")
    base = { "PORT" => port.to_s, "DATABASE_PATH" => File.join(@dir, "db.sqlite3"), "RUSP_ENV" => "production",
             "SECRET_KEY_BASE" => "s" * 64, "RUSP_WORKERS" => "1" }
    pid = Process.spawn(base.merge(env), [bin, bin], out: log, err: log, chdir: @dir)
    @pids << pid
    wait_port(port)
    [pid, log]
  end

  # A deployed build: bin/<app>, and bin/<app>-tasks beside it (the
  # migrations and db: commands, which the server runs at boot).
  def deploy(bin)
    FileUtils.cp(BIN, bin)
    FileUtils.cp(BIN + "-tasks", bin + "-tasks") if File.exist?(BIN + "-tasks")
  end

  def wait_port(port)
    Timeout.timeout(15) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
  end

  def get(port, path, headers = {})
    Net::HTTP.start("127.0.0.1", port) do |h|
      r = Net::HTTP::Get.new(path)
      headers.each { |k, v| r[k] = v }
      h.request(r)
    end
  end

  def test_health_check
    port = BASE
    start({}, port)
    r = get(port, "/up")
    assert_equal "200", r.code
    assert_equal "OK", r.body
    assert_match "text/plain", r["content-type"]
  end

  def test_json_request_logs_with_request_ids
    port = BASE + 1
    _pid, log = start({ "RUSP_LOG" => "1", "RUSP_LOG_FORMAT" => "json" }, port)
    r = get(port, "/notes?x=1", "User-Agent" => "ops-test")
    rid = r["x-request-id"]
    refute_nil rid
    assert_equal "abc-123", get(port, "/up", "X-Request-Id" => "abc-123")["x-request-id"]
    lines = []
    Timeout.timeout(5) do
      sleep 0.05 until (lines = File.readlines(log).select { |l| l.include?("\"request_id\"") }).size >= 2
    end
    first = JSON.parse(lines[0])
    assert_equal rid, first["request_id"]
    assert_equal "GET", first["method"]
    assert_equal "/notes", first["path"]
    assert_equal "x=1", first["query"]
    assert_equal 200, first["status"]
    assert_equal "ops-test", first["user_agent"]
    assert_kind_of Integer, first["duration_ms"]
    assert_equal "abc-123", JSON.parse(lines[1])["request_id"]
    boot = File.readlines(log).find { |l| l.include?("listening on") }
    assert_equal "info", JSON.parse(boot)["level"], "every line is JSON"
    # Escaping, and pipelined requests: every line, in order.
    s = TCPSocket.new("127.0.0.1", port)
    ua = "q\"uote \\ back\ttab caf\u00e9".b
    s.write((1..20).map { |i| "GET /up?n=#{i} HTTP/1.1\r\nHost: x\r\nUser-Agent: ".b + ua + "\r\nX-Request-Id: p-#{i}\r\n\r\n".b }.join)
    got = "".b
    Timeout.timeout(5) { got << s.readpartial(65_536) until got.scan("HTTP/1.1 200").size == 20 }
    s.close
    piped = []
    Timeout.timeout(5) { sleep 0.05 until (piped = File.readlines(log, encoding: "UTF-8").select { |l| l.include?("\"p-") }).size == 20 }
    rows = piped.map { |l| JSON.parse(l) }
    assert_equal (1..20).map { |i| "p-#{i}" }, rows.map { |r| r["request_id"] }
    assert_equal "q\"uote \\ back\ttab caf\u00e9", rows[0]["user_agent"]
    assert_equal "n=1", rows[0]["query"]
  end

  def test_request_ids_off_without_logging
    port = BASE + 2
    start({}, port)
    assert_nil get(port, "/up")["x-request-id"], "no per-request cost unless logging"
  end

  def test_log_level_warn_hides_info
    port = BASE + 3
    _pid, log = start({ "RUSP_LOG_LEVEL" => "warn", "RUSP_LOG" => "1" }, port)
    get(port, "/up")
    sleep 0.2
    refute_match "listening on", File.read(log)
    refute_match "GET /up", File.read(log)
  end

  def test_dotenv_in_development_only
    port = BASE + 4
    File.write(File.join(@dir, ".env"), "# local settings\nPORT=#{port}\nRUSP_WORKERS=1\nexport GREETING=\"hi there\"\n")
    log = File.join(@dir, "dotenv.log")
    env = { "DATABASE_PATH" => File.join(@dir, "db.sqlite3"), "RUSP_ENV" => "development", "PORT" => nil, "RUSP_WORKERS" => nil }
    pid = Process.spawn(env, [BIN, BIN], out: log, err: log, chdir: @dir)
    @pids << pid
    wait_port(port)
    assert_equal "200", get(port, "/up").code
    # production ignores .env: it would listen on the default port instead
    prod = Process.spawn(env.merge("RUSP_ENV" => "production", "PORT" => (port + 1).to_s, "SECRET_KEY_BASE" => "s" * 64), [BIN, BIN],
                         out: File::NULL, err: File::NULL, chdir: @dir)
    @pids << prod
    wait_port(port + 1)
  end

  def test_check_boots_without_listening
    out = IO.popen({ "SECRET_KEY_BASE" => "s" * 64 }, [BIN, "--check"], err: [:child, :out], &:read)
    assert $?.success?, out
  end

  def test_sighup_reload_drops_no_request
    port = BASE + 5
    bin = File.join(@dir, "app")
    deploy(bin)
    master, log = start({ "RUSP_WORKERS" => "2" }, port, bin: bin)
    before = []
    Timeout.timeout(10) do # (each boots on its own: on a loaded machine not within a fixed 0.3 s)
      sleep 0.1 until (before = `pgrep -P #{master}`.split.map(&:to_i).sort).size >= 3
    end
    assert_equal 3, before.size, "2 workers + the job runner"
    stop = false
    errors = []
    ok = 0
    clients = Array.new(4) do
      Thread.new do
        until stop
          begin
            r = Net::HTTP.start("127.0.0.1", port, open_timeout: 2, read_timeout: 5) { |h| h.get("/up") }
            r.code == "200" ? ok += 1 : errors << r.code
          rescue StandardError => e
            errors << e.class.name
          end
        end
      end
    end
    sleep 0.5
    FileUtils.cp(BIN, bin + ".new")
    File.rename(bin + ".new", bin) # deploy: the new build replaces the file
    Process.kill("HUP", master)
    Timeout.timeout(20) { sleep 0.1 until File.read(log).include?("reloaded; asked") }
    after = []
    Timeout.timeout(20) do
      loop do
        after = `pgrep -P #{master}`.split.map(&:to_i).sort
        break if after.size == 3 && (after & before).empty?
        sleep 0.1
      end
    end
    sleep 0.5
    stop = true
    clients.each(&:join)
    assert_empty errors, "requests failed during the reload"
    assert ok > 50, "requests kept flowing (#{ok})"
    assert_equal 0, Process.waitpid(master, Process::WNOHANG).to_i, "the master (same PID) is still running"
    assert_equal "200", get(port, "/up").code
    assert_match "SIGHUP: reloading", File.read(log)
  end

  # RUSP_DRAIN_DELAY_MS: after SIGTERM the server keeps serving for the
  # delay, the health check answers 503 (out of rotation) and responses
  # close their connections; then it drains and exits.
  def test_sigterm_drain_delay
    port = BASE + 7
    master, log = start({ "RUSP_WORKERS" => "2", "RUSP_DRAIN_DELAY_MS" => "1500" }, port)
    assert_equal "200", get(port, "/up").code
    t0 = Time.now
    Process.kill("TERM", master)
    Timeout.timeout(5) { sleep 0.05 until File.read(log).include?("RUSP_DRAIN_DELAY_MS") }
    sleep 0.2
    up = get(port, "/up")
    assert_equal "503", up.code
    assert_equal "DRAINING", up.body
    page = get(port, "/notes")
    assert_equal "200", page.code # still serving
    assert_equal "close", page["connection"]
    Timeout.timeout(15) { Process.wait(master) }
    @pids.delete(master)
    assert_operator Time.now - t0, :>=, 1.4
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", port).close }
  end

  # A setting that does not parse stops the boot with its name, instead of
  # reading as 0 (RUSP_WORKERS=four used to mean "no supervisor").
  def test_unparseable_settings_refuse_to_start
    log = File.join(@dir, "bad.log")
    env = { "PORT" => (BASE + 8).to_s, "DATABASE_PATH" => File.join(@dir, "db.sqlite3"), "RUSP_ENV" => "production",
            "SECRET_KEY_BASE" => "s" * 64, "RUSP_WORKERS" => "four", "RUSP_SHUTDOWN_GRACE_MS" => "10s" }
    pid = Process.spawn(env, [BIN, BIN], out: log, err: log, chdir: @dir)
    _, st = Timeout.timeout(15) { Process.wait2(pid) }
    assert_equal 78, st.exitstatus # EX_CONFIG (systemd: RestartPreventExitStatus=78)
    out = File.read(log)
    assert_match(/cannot start: RUSP_WORKERS="four" is not a whole number/, out)
    assert_match(/cannot start: RUSP_SHUTDOWN_GRACE_MS="10s" is not a whole number/, out)
    pid = Process.spawn(env.merge("RUSP_WORKERS" => "1", "RUSP_SHUTDOWN_GRACE_MS" => "", "PORT" => "70000"), [BIN, BIN], out: log, err: log, chdir: @dir)
    _, st = Timeout.timeout(15) { Process.wait2(pid) }
    refute st.success?
    assert_match(/PORT=70000 is not a TCP port/, File.read(log))
  end

  # Production without SECRET_KEY_BASE (nor credentials' secret_key_base)
  # refuses to start; development makes a local one, and
  # SECRET_KEY_BASE_DUMMY=1 asks for a random one per boot.
  def test_production_refuses_to_start_without_a_secret
    log = File.join(@dir, "nosecret.log")
    env = { "PORT" => (BASE + 9).to_s, "DATABASE_PATH" => File.join(@dir, "db.sqlite3"), "RUSP_ENV" => "production",
            "SECRET_KEY_BASE" => nil, "RUSP_SECRET" => nil, "SECRET_KEY_BASE_DUMMY" => nil, "RUSP_WORKERS" => "1" }
    pid = Process.spawn(env, [BIN, BIN], out: log, err: log, chdir: @dir)
    _, st = Timeout.timeout(15) { Process.wait2(pid) }
    assert_equal 78, st.exitstatus, File.read(log)
    assert_match(/cannot start: SECRET_KEY_BASE is not set for the production environment/, File.read(log))
    pid = Process.spawn(env.merge("RUSP_ENV" => nil), [BIN, BIN], out: log, err: log, chdir: @dir) # a release binary's default: production
    _, st = Timeout.timeout(15) { Process.wait2(pid) }
    assert_equal 78, st.exitstatus
    # db: commands still run (they sign nothing that outlives them)
    out = IO.popen(env.merge("PORT" => nil), [BIN, "db:migrate"], chdir: @dir, err: [:child, :out], &:read)
    assert $?.success?, out
    _pid, = start({ "SECRET_KEY_BASE" => nil, "SECRET_KEY_BASE_DUMMY" => "1" }, BASE + 9)
    assert_equal "200", get(BASE + 9, "/up").code
  end

  def test_sighup_with_a_broken_binary_keeps_serving
    port = BASE + 6
    bin = File.join(@dir, "app")
    deploy(bin)
    master, log = start({ "RUSP_WORKERS" => "1" }, port, bin: bin)
    File.write(bin + ".new", "#!/bin/sh\nexit 1\n")
    File.chmod(0o755, bin + ".new")
    File.rename(bin + ".new", bin)
    Process.kill("HUP", master)
    Timeout.timeout(10) { sleep 0.1 until File.read(log).include?("--check failed") }
    assert_equal "200", get(port, "/up").code
  end
end
