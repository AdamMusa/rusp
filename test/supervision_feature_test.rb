# The supervision tree (lib/rusp/server/supervision.rb, Supervisor in
# lib/rusp/server/server.rb), black-box against test/fixtures/supervision,
# whose app children are chosen by SV_SET (its config/initializers):
#   * workers killed with SIGKILL and SIGSEGV are restarted, one at a time;
#   * restart policies: permanent, transient (abnormal exits only), temporary;
#   * strategies: rest_for_one restarts the later siblings, one_for_all all;
#   * restart intensity: past it the group is failed, /up answers 503 with
#     the reason, a telemetry handler hears it, and the group is retried
#     after its cool-down;
#   * heartbeats: a child that stops calling alive! is restarted;
#   * shutdown: groups stop in reverse order, children in reverse order,
#     and a child that ignores SIGTERM is killed at its timeout;
#   * `bin/<app> supervisor` and the dashboard's supervision page;
#   * the WAL checkpointer in its own process (RUSP_CHECKPOINTER=process).
#   RUSP_TEST_PORT=8600 ruby test/supervision_feature_test.rb [test/fixtures/supervision/bin/supervision]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"
require "fileutils"
require "net/http"
require "open3"
require "etc"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "test/fixtures/supervision")
GIVEN = ARGV.first && !ARGV.first.start_with?("-") ? ARGV.shift : nil
BIN = File.expand_path(GIVEN || File.join(APP_DIR, "bin/supervision"))

def fixture_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.{rb,js,css}")) +
         [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if GIVEN.nil? && fixture_stale?
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", chdir: APP_DIR, out: File::NULL)
end

BASE = (ENV["RUSP_TEST_PORT"] || (8600 + rand(40))).to_i
TOP = Dir.mktmpdir("rusp-supervision")
Minitest.after_run { FileUtils.rm_rf(TOP) }

# A keep-alive HTTP/1.1 connection (it stays with the worker that accepted it).
class KeepAlive
  def initialize(port)
    @s = TCPSocket.new("127.0.0.1", port)
  end

  def get(path)
    @s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    head = +""
    head << @s.readpartial(1) until head.end_with?("\r\n\r\n")
    len = head[/content-length: *(\d+)/i, 1].to_i
    body = +""
    body << @s.readpartial(len - body.bytesize) while body.bytesize < len
    [head[9, 3], body]
  end

  def send_only(path)
    @s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
  end

  def close
    @s.close
  rescue StandardError
    nil
  end
end

class SupervisionTest < Minitest::Test
  def setup
    @servers = []
  end

  def teardown
    @servers.each do |pid|
      Process.kill("TERM", pid) rescue nil
      begin
        Timeout.timeout(20) { Process.wait(pid) }
      rescue StandardError
        Process.kill("KILL", pid) rescue nil
      end
    end
  end

  # Spawns the fixture in a directory of its own; answers [pid, dir].
  def spawn_server(name, port, env = {})
    dir = File.join(TOP, name)
    FileUtils.mkdir_p(dir)
    log = File.join(dir, "server.log")
    pid = Process.spawn({ "PORT" => port.to_s, "DATABASE_PATH" => File.join(dir, "sv.sqlite3"), "RUSP_ENV" => "production",
                          "SECRET_KEY_BASE" => "v" * 64, "RUSP_WORKERS" => "2", "SV_DIR" => dir }.merge(env),
                        [BIN, BIN], out: log, err: log, chdir: dir)
    @servers << pid
    [pid, dir]
  end

  # ...and waits for it to listen; answers [pid, dir, port].
  def start(name, port, env = {})
    pid, dir = spawn_server(name, port, env)
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    wait_for(dir, "the tree published") { File.exist?(File.join(dir, "tmp/supervisor.txt")) && running(dir, "worker.0") }
    [pid, dir, port]
  end

  def log(dir)
    File.read(File.join(dir, "server.log"))
  end

  def wait_for(dir, what, secs = 15)
    Timeout.timeout(secs) { sleep 0.05 until yield }
  rescue Timeout::Error
    flunk "timed out waiting for #{what}; log:\n#{dir ? log(dir) : ""}"
  end

  # The published children: id -> {state:, pid:, restarts:, kind:, last:}.
  def tree(dir)
    out = {}
    File.read(File.join(dir, "tmp/supervisor.txt")).each_line do |l|
      f = l.chomp.split("\t", -1)
      next unless f[0] == "C"
      out[f[2]] = { group: f[1], kind: f[3], policy: f[4], state: f[6], pid: f[7].to_i, restarts: f[9].to_i, last: f[10] }
    end
    out
  end

  def group(dir, name)
    File.read(File.join(dir, "tmp/supervisor.txt")).each_line do |l|
      f = l.chomp.split("\t", -1)
      return { strategy: f[2], status: f[6], reason: f[9] } if f[0] == "G" && f[1] == name
    end
    nil
  end

  def get(port, path, user = nil, pass = nil)
    Net::HTTP.start("127.0.0.1", port) do |h|
      r = Net::HTTP::Get.new(path)
      r.basic_auth(user, pass) if user
      h.request(r)
    end
  end

  def running(dir, id)
    c = tree(dir)[id]
    c && c[:state] == "running" && c[:pid] > 0 ? c[:pid] : nil
  end

  def test_workers_killed_with_sigkill_and_sigsegv_are_restarted
    _pid, dir, port = start("workers", BASE)
    w0 = running(dir, "worker.0")
    w1 = running(dir, "worker.1")
    refute_nil w0
    refute_nil w1
    Process.kill("KILL", w0)
    wait_for(dir, "worker 0 back") { (p = running(dir, "worker.0")) && p != w0 }
    assert_match(/worker 0 \(pid #{w0}\) exited \(signal 9\); restarting in \d+ms/, log(dir))
    assert_equal w1, running(dir, "worker.1"), "one_for_one: worker 1 untouched"
    # a segmentation fault inside a request: that worker only
    begin
      KeepAlive.new(port).get("/crash") # (a raw connection: no client retry crashing a second worker)
    rescue StandardError
      nil
    end
    wait_for(dir, "a worker died of SIGSEGV") { log(dir).match?(/worker \d \(pid \d+\) exited \(signal 11\); restarting/) }
    crashed = log(dir)[/worker (\d) \(pid \d+\) exited \(signal 11\); restarting/, 1]
    wait_for(dir, "worker #{crashed} back") { running(dir, "worker.#{crashed}") && tree(dir)["worker.#{crashed}"][:last] == "signal 11" }
    t = tree(dir)
    assert_operator t["worker.0"][:restarts] + t["worker.1"][:restarts], :>=, 2
    5.times { assert_equal "200", get(port, "/pid").code }
    assert_equal "200", get(port, "/up").code
    assert_equal "running", group(dir, "web")[:status]
  end

  def test_a_crashed_event_loop_is_replaced_not_restarted_in_place
    _pid, dir, port = start("letcrash", BASE + 13)
    before = [running(dir, "worker.0"), running(dir, "worker.1")]
    begin
      get(port, "/crash_loop")
    rescue StandardError
      nil # (the connection is closed with the worker)
    end
    wait_for(dir, "the crashed worker replaced") { log(dir).match?(/worker \d \(pid \d+\) exited \(crashed: an error escaped its event loop/) }
    l = log(dir)
    assert_match(/event loop 0 crashed; the worker exits and the supervisor starts a fresh one: Rusp::Crash: test: an invariant broke/, l)
    refute_match(/restarting it \(RUSP_LOOP_RESTART/, l)
    n = l[/worker (\d) \(pid \d+\) exited \(crashed/, 1].to_i
    wait_for(dir, "a fresh worker #{n}") { (p = running(dir, "worker.#{n}")) && !before.include?(p) }
    assert_equal "200", get(port, "/pid").code
  end

  def test_a_stalled_worker_is_killed_and_replaced
    _pid, dir, port = start("stall", BASE + 14, "RUSP_WORKER_STALL_MS" => "500")
    before = [running(dir, "worker.0"), running(dir, "worker.1")]
    t = Thread.new do
      KeepAlive.new(port).get("/stall?ms=300000") # (no client retry: one stuck request, spinning)
    rescue StandardError
      :reset
    end
    wait_for(dir, "the stall noticed", 90) { log(dir).match?(/worker (\d) \(pid \d+\) stalled: \d+ ms of CPU without a loop pass \(RUSP_WORKER_STALL_MS=500\); killed/) }
    n = log(dir)[/worker (\d) \(pid \d+\) stalled/, 1]
    wait_for(dir, "a fresh worker #{n}") { (p = running(dir, "worker.#{n}")) && !before.include?(p) }
    assert_equal :reset, t.value, "the stuck request's connection is cut"
    assert_match(/worker #{n} \(pid \d+\) exited \(stalled: 500 ms of CPU without a loop pass, killed \(signal 9\)\); restarting/, log(dir))
    assert_equal 1, tree(dir)["worker.#{n}"][:restarts]
    5.times { assert_equal "200", get(port, "/pid").code }
  end

  def test_failing_requests_do_not_spend_the_error_budget
    _pid, dir, port = start("budget500", BASE + 15, "RUSP_WORKER_ERROR_BUDGET" => "5", "RUSP_ELASTIC" => "0")
    before = [running(dir, "worker.0"), running(dir, "worker.1")]
    codes = []
    t0 = Time.now
    # 200 handled 500s in a few seconds, on keep-alive connections and new
    # ones: each is the client's answer, none retires a worker.
    4.times do
      Net::HTTP.start("127.0.0.1", port) { |h| 25.times { codes << h.request(Net::HTTP::Get.new("/boom")).code } }
    end
    100.times { codes << get(port, "/boom").code }
    assert_equal ["500"] * 200, codes, "each failing request is its own 500"
    assert_operator Time.now - t0, :<, 30
    sleep 2.5 # (the budget is checked once a second)
    refute_match(/retiring: .*RUSP_WORKER_ERROR_BUDGET/, log(dir), "no worker retired for requests' 500s")
    assert_equal before, [running(dir, "worker.0"), running(dir, "worker.1")], "the same workers serve"
    assert_equal "200", get(port, "/pid").code
  end

  def test_a_worker_past_its_error_budget_is_retired_and_replaced
    _pid, dir, port = start("budget", BASE + 20, "RUSP_WORKER_ERROR_BUDGET" => "5", "RUSP_ELASTIC" => "0")
    before = [running(dir, "worker.0"), running(dir, "worker.1")]
    # A body that fails after its head went out escapes the request's
    # rescue: the connection closes and the worker counts it. (Two workers:
    # the escapes may land on either; one of them passes 5 within one
    # window.)
    30.times do
      begin
        get(port, "/escape")
      rescue StandardError
        nil
      end
    end
    wait_for(dir, "a retirement") { log(dir).match?(/worker (\d) retiring: \d+ escaped errors within 10s \(RUSP_WORKER_ERROR_BUDGET=5\): assumed poisoned/) }
    n = log(dir)[/worker (\d) retiring/, 1]
    wait_for(dir, "its replacement") { (p = running(dir, "worker.#{n}")) && !before.include?(p) }
    assert_match(/worker #{n} \(pid \d+\) retired \(error budget\); replacing it/, log(dir))
    assert_equal 0, tree(dir)["worker.#{n}"][:restarts], "a retirement is not a crash"
    assert_equal "running", group(dir, "web")[:status]
    assert_equal "200", get(port, "/pid").code
  end

  # A worker short of descriptors: its limit lowered to what it has open
  # plus 100, so it can take only a few of the connections the other
  # worker passes it when the two even out (el_move). The room it
  # publishes caps what it is sent, and nothing is lost on the way: every
  # connection answers every request, and the kernel never drops a passed
  # descriptor.
  def test_a_worker_short_of_descriptors_is_passed_only_what_it_can_take
    _pid, dir, port = start("nofile", BASE + 21, "RUSP_WORKERS" => "2", "RUSP_ELASTIC_ACTIVE" => "2")
    short = nil
    Net::HTTP.start("127.0.0.1", port) { |h| short = h.request(Net::HTTP::Get.new("/nofile?room=100")).body.to_i }
    assert_operator short, :>, 0
    sleep 0.3 # (its room is published at its next tick)
    socks = Array.new(240) { TCPSocket.new("127.0.0.1", port) }
    by = Hash.new(0)
    6.times do |round|
      by.clear
      socks.each_with_index do |s, i|
        s.write("GET /pid HTTP/1.1\r\nHost: x\r\n\r\n")
        head = +""
        Timeout.timeout(10) { head << s.readpartial(1) until head.end_with?("\r\n\r\n") }
        len = head[/content-length: *(\d+)/i, 1].to_i
        body = +""
        Timeout.timeout(10) { body << s.readpartial(len - body.bytesize) while body.bytesize < len }
        assert_equal "200", head[9, 3], "connection #{i}, round #{round}"
        by[body.to_i] += 1
      rescue EOFError, Errno::ECONNRESET, Timeout::Error => e
        flunk "connection #{i} lost in round #{round} (#{e.class}); log:\n#{log(dir)}"
      end
      sleep 0.3 # (idle between rounds: the workers even out)
    end
    assert_operator by[short], :<=, 100, "the short worker holds no more than its room: #{by}"
    refute_match(/lost descriptors passed to it/, log(dir))
    socks.each(&:close)
  end

  # A worker that does not take the connections passed to it in time: the
  # sender takes them back after 200 ms and serves them itself, and the
  # receiver drops that datagram unread when it reads it. Forced here with
  # the descriptor limit: the receiver is full (no room, the other takes
  # every new connection), then is given room and, before it can read
  # what that room brings, is held inside one long request. Every request
  # is answered, exactly once; no client waits on a datagram nobody reads.
  def test_connections_a_worker_never_takes_are_taken_back
    _pid, dir, port = start("takeback", BASE + 22, "RUSP_WORKERS" => "2", "RUSP_ELASTIC_ACTIVE" => "2", "RUSP_ELASTIC_LOG" => "1",
                               # (a request answered by the worker that owns its connection)
                               "RUSP_SHARED_CONNECTIONS" => "0")
    once = lambda do |c, why, path = "/pid"|
      st, body = Timeout.timeout(5) { c.get(path) }
      assert_equal "200", st, why
      sock = c.instance_variable_get(:@s)
      assert_nil IO.select([sock], nil, nil, 0.02), "#{why}: one answer"
      body.to_i
    end
    took = false
    5.times do |attempt|
      break if took
      seen = {}
      probes = []
      20.times do
        c = KeepAlive.new(port)
        seen[once.call(c, "probe")] ||= c
        probes << c
        break if seen.size == 2
      end
      skip "only one worker answered" if seen.size < 2
      full = seen.values.last
      once.call(full, "no room", "/nofile?room=0") # (its next tick: off the listener, no room on the board)
      sleep 0.3
      fresh = Array.new(40) { KeepAlive.new(port) } # all to the other worker
      fresh.each_with_index { |c, i| once.call(c, "attempt #{attempt}, connection #{i}") }
      # Room again, on the board at once; and straight away its loop inside
      # one request, so what that room brings waits unread.
      once.call(full, "room again", "/nofile?room=200&publish=60")
      t0 = Time.now
      full.send_only("/stall?ms=2500")
      while Time.now - t0 < 1.2
        fresh.each_with_index { |c, i| once.call(c, "attempt #{attempt}, connection #{i}, while it is held") }
      end
      sock = full.instance_variable_get(:@s)
      Timeout.timeout(5) { sock.readpartial(4096) } # (the long request answered too)
      sleep 0.3
      fresh.each_with_index { |c, i| once.call(c, "attempt #{attempt}, connection #{i}, once it is free") }
      (fresh + probes).each(&:close)
      took = log(dir).match?(/took back \d+ connection/)
    end
    assert took, "a connection passed to the held worker was taken back; log:\n#{log(dir)}"
    assert_match(/dropped \d+ datagram\(s\) unread/, log(dir), "the held worker dropped what was taken back")
  end

  def test_a_worker_past_its_memory_cap_is_replaced
    _pid, dir, port = start("memcap", BASE + 16, "RUSP_WORKER_MAX_MB" => "60")
    before = [running(dir, "worker.0"), running(dir, "worker.1")]
    assert_equal "200", get(port, "/hog?mb=120").code, "the request that grew it is answered"
    wait_for(dir, "the cap noticed") { log(dir).match?(/worker (\d) retiring: \d+ MB, past RUSP_WORKER_MAX_MB=60; a fresh worker replaces it/) }
    n = log(dir)[/worker (\d) retiring: \d+ MB/, 1]
    wait_for(dir, "its replacement") { (p = running(dir, "worker.#{n}")) && !before.include?(p) }
    assert_match(/worker #{n} \(pid \d+\) retired \(memory cap\); replacing it/, log(dir))
    assert_equal "200", get(port, "/pid").code
  end

  def test_a_segfault_mid_load_spares_the_other_worker_and_is_replaced_fast
    _pid, dir, port = start("midload", BASE + 17, "RUSP_ELASTIC" => "0")
    by_pid = Hash.new { |h, k| h[k] = [] }
    40.times do
      c = KeepAlive.new(port)
      by_pid[c.get("/pid")[1].to_i] << c
      break if by_pid.size == 2 && by_pid.values.all? { |l| l.size >= 2 }
    end
    assert_equal 2, by_pid.size, "connections on both workers"
    victim, other = by_pid.keys
    failures = 0
    served = 0
    load = Thread.new do
      300.times do
        by_pid[other].each do |c|
          st, body = c.get("/pid")
          if st == "200" && body.to_i == other then served += 1 else failures += 1 end
        rescue StandardError
          failures += 1
        end
      end
    end
    sleep 1.2 # (a worker that dies within a second of starting is restarted after a backoff)
    by_pid[victim].first.send_only("/crash") # a real segmentation fault in that worker's request
    load.join
    assert_equal 0, failures, "no request on the other worker failed"
    assert_operator served, :>, 0
    wait_for(dir, "the replacement accepting") { log(dir).match?(/worker \d replaced in \d+ ms \(exit to accepting\)/) }
    ms = log(dir)[/worker \d replaced in (\d+) ms/, 1].to_i
    puts "\n  crash to accepting: #{ms} ms"
    assert_operator ms, :<, 1000, "replaced fast (target 50 ms on a quiet machine)"
    assert_match(/exited \(signal 11\); restarting in 0ms/, log(dir))
    # the requests left on the crashed worker's connections were cut off
    assert_raises(EOFError, Errno::ECONNRESET, Errno::EPIPE) { by_pid[victim].last.get("/pid") }
    seen = []
    20.times { seen << KeepAlive.new(port).get("/pid")[1].to_i }
    refute_includes seen, victim
    b = get(port, "/rusp/dashboard/supervision", "admin", "sv-dashboard-pw").body
    assert_includes b, "<h2>Replacements</h2>"
    assert_match(%r{<td>worker \d</td><td class="bad">crash</td><td>pid #{victim}: signal 11</td><td class="n">\d+ ms</td>}, b)
    out, = Open3.capture2e(BIN, "supervisor", chdir: dir)
    assert_match(/Replacements, newest first/, out)
    by_pid.values.flatten.each(&:close)
  end

  def test_a_starved_worker_is_not_killed
    _pid, dir, port = start("starved", BASE + 18, "RUSP_WORKER_STALL_MS" => "1000", "RUSP_ELASTIC" => "0")
    c = KeepAlive.new(port)
    victim = c.get("/pid")[1].to_i
    slot = tree(dir).find { |_, v| v[:pid] == victim }[0]
    Process.kill("STOP", victim) # no CPU at all for a while: starved, not stuck
    sleep 4
    Process.kill("CONT", victim)
    assert_equal ["200", victim.to_s], c.get("/pid"), "the same worker serves again"
    refute_match(/stalled: no loop pass/, log(dir))
    assert_equal victim, running(dir, slot)
    c.close
  end

  # A loaded machine: a CPU-heavy but legitimate request (a password hash,
  # about half a second of CPU) takes far longer than the stall threshold
  # on the clock, and is not killed.
  def test_a_long_cpu_request_on_a_loaded_machine_is_not_killed
    _pid, dir, port = start("cpuheavy", BASE + 19, "RUSP_WORKER_STALL_MS" => "1000")
    burners = []
    begin
      (Etc.nprocessors * 3).times { burners << Process.spawn("yes", out: File::NULL) }
      t0 = Time.now
      r = KeepAlive.new(port).get("/hash?cost=13")
      took = Time.now - t0
      puts "\n  a cost-13 hash under #{burners.size} CPU burners: #{took.round(1)} s"
      assert_equal "200", r[0]
      assert r[1].start_with?("$2a$13$")
      refute_match(/stalled/, log(dir))
    ensure
      burners.each { |b| Process.kill("KILL", b) rescue nil }
      burners.each { |b| Process.wait(b) rescue nil }
    end
  end

  def test_restart_policies
    _pid, dir, = start("policy", BASE + 1, "SV_SET" => "policy")
    keeper = running(dir, "keeper")
    once = running(dir, "once")
    oneshot = running(dir, "oneshot")
    [keeper, once, oneshot].each { |p| refute_nil p }
    assert_equal "permanent", tree(dir)["keeper"][:policy]
    assert_equal "services", tree(dir)["keeper"][:group]
    # permanent: restarted after any exit
    Process.kill("KILL", keeper)
    wait_for(dir, "keeper back") { (p = running(dir, "keeper")) && p != keeper }
    # temporary: never restarted
    Process.kill("KILL", oneshot)
    wait_for(dir, "oneshot exited") { tree(dir)["oneshot"][:state] == "exited" }
    assert_match(/oneshot \(pid #{oneshot}\) exited \(signal 9\); not restarted \(temporary\)/, log(dir))
    # transient: restarted after an abnormal exit...
    FileUtils.touch(File.join(dir, "segv"))
    wait_for(dir, "once back") { (p = running(dir, "once")) && p != once }
    assert_match(/once \(pid #{once}\) exited \(signal 11\); restarting/, log(dir))
    # ...not after a normal one
    once2 = running(dir, "once")
    FileUtils.touch(File.join(dir, "transient.done"))
    wait_for(dir, "once done") { tree(dir)["once"][:state] == "exited" }
    assert_match(/once \(pid #{once2}\) exited \(status 0\); not restarted \(transient\)/, log(dir))
    sleep 0.5
    assert_equal "exited", tree(dir)["oneshot"][:state]
    assert_equal "exited", tree(dir)["once"][:state]
    refute_nil running(dir, "keeper")
  end

  def test_rest_for_one_and_one_for_all
    _pid, dir, = start("strategy", BASE + 2, "SV_SET" => "strategy")
    assert_equal "rest_for_one", group(dir, "chain")[:strategy]
    before = %w[conn bridge consumer mesh_a mesh_b].to_h { |c| [c, running(dir, c)] }
    before.each { |c, p| refute_nil p, c }
    Process.kill("KILL", before["bridge"])
    wait_for(dir, "chain restarted") do
      %w[bridge consumer].all? { |c| (p = running(dir, c)) && p != before[c] }
    end
    assert_equal before["conn"], running(dir, "conn"), "rest_for_one: the earlier sibling keeps running"
    assert_equal before["mesh_a"], running(dir, "mesh_a"), "other groups untouched"
    # the sibling was stopped (SIGTERM, a clean exit), not crashed
    assert_match(/status 0/, tree(dir)["consumer"][:last])
    Process.kill("KILL", before["mesh_b"])
    wait_for(dir, "mesh restarted") do
      %w[mesh_a mesh_b].all? { |c| (p = running(dir, c)) && p != before[c] }
    end
    assert_equal before["conn"], running(dir, "conn")
    t = tree(dir)
    assert_equal 1, t["mesh_a"][:restarts]
    assert_equal 0, t["conn"][:restarts]
  end

  def test_restart_intensity_fails_the_group_then_retries_it
    _pid, dir, port = start("crashy", BASE + 3, "SV_SET" => "crashy", "RUSP_WORKERS" => "1")
    # (the crash flag is set after boot: the child dies at once on every restart)
    pid = running(dir, "crasher")
    refute_nil pid
    FileUtils.touch(File.join(dir, "crash"))
    Process.kill("KILL", pid)
    wait_for(dir, "the group failed", 20) { group(dir, "flaky")[:status] == "failed" }
    l = log(dir)
    assert_match(/supervision: group flaky FAILED: 4 restarts within 30s \(limit 3\)/, l)
    assert_match(/telemetry: group flaky failed after 4 restarts/, l)
    assert_equal "held", tree(dir)["crasher"][:state]
    r = get(port, "/up")
    assert_equal "503", r.code
    assert_match(/group flaky failed: 4 restarts within 30s/, r.body)
    assert_equal "200", get(port, "/pid").code, "the web group keeps serving"
    out, st = Open3.capture2e({ "PORT" => port.to_s }, BIN, "supervisor", chdir: dir)
    assert_equal 2, st.exitstatus, out
    assert_match(/flaky \(one_for_one; 3 in 30s, cool-down 2s\): FAILED/, out)
    # The cool-down retries it (still crashing: failed again) ...
    wait_for(dir, "a retry") { log(dir).include?("group flaky: cool-down over") }
    assert_match(/telemetry: group flaky retried/, log(dir))
    # ... and once the cause is gone, the next retry sticks.
    File.delete(File.join(dir, "crash"))
    wait_for(dir, "recovered", 20) { group(dir, "flaky")[:status] == "running" && running(dir, "crasher") }
    sleep 0.3
    assert_equal "running", group(dir, "flaky")[:status]
    assert_equal "200", get(port, "/up").code
  end

  def test_a_child_without_heartbeat_is_restarted
    _pid, dir, = start("heartbeat", BASE + 4, "SV_SET" => "heartbeat")
    pid = running(dir, "beater")
    refute_nil pid
    sleep 1.5
    assert_equal pid, running(dir, "beater"), "beating: left alone"
    FileUtils.touch(File.join(dir, "hang"))
    wait_for(dir, "restarted") { (p = running(dir, "beater")) && p != pid }
    assert_match(/beater \(pid #{pid}\): no heartbeat for 1s \(timeout 1s\); restarting it/, log(dir))
    assert_match(/no heartbeat for 1s/, tree(dir)["beater"][:last])
    File.delete(File.join(dir, "hang"))
    pid2 = running(dir, "beater")
    sleep 1.5
    assert_equal pid2, running(dir, "beater")
  end

  def test_shutdown_stops_in_reverse_order_and_kills_at_the_timeout
    pid, dir, = start("shutdown", BASE + 5, "SV_SET" => "shutdown")
    stubborn = running(dir, "stubborn")
    refute_nil stubborn
    t0 = Time.now
    Process.kill("TERM", pid)
    Timeout.timeout(20) { Process.wait(pid) }
    @servers.delete(pid)
    took = Time.now - t0
    l = log(dir)
    assert_match(/stubborn \(pid #{stubborn}\) did not stop within 1000ms; killed/, l)
    web = l.index("shutdown: stopping group web")
    ordered = l.index("shutdown: stopping group ordered")
    system_g = l.index("shutdown: stopping group system")
    refute_nil web
    refute_nil ordered
    refute_nil system_g
    assert_operator web, :<, ordered, "workers drain before the services stop"
    assert_operator ordered, :<, system_g
    killed = l.index("did not stop within 1000ms")
    second = l.index("second_up: stopped")
    first = l.index("first_up: stopped")
    refute_nil second
    refute_nil first
    assert_operator killed, :<, second, "the last child of the group stops first"
    assert_operator second, :<, first
    assert_operator took, :<, 10
    assert_match(/all workers stopped/, l)
    assert_match(/shut down cleanly/, l)
    refute File.exist?(File.join(dir, "tmp/supervisor.txt")), "the state file goes with the server"
  end

  def test_supervisor_command_and_dashboard_page
    _pid, dir, port = start("command", BASE + 6, "SV_SET" => "policy")
    out, st = Open3.capture2e(BIN, "supervisor", chdir: dir)
    assert_equal 0, st.exitstatus, out
    assert_match(/Supervision tree: master pid \d+, port #{port}/, out)
    assert_match(/system \(one_for_one; 5 in 10s, cool-down 10s\): running/, out)
    assert_match(/^  checkpointer +task +running/, out)
    assert_match(/services \(one_for_one; 5 in 10s, cool-down 10s\): running/, out)
    assert_match(/^  keeper +service +running +\d+ /, out)
    assert_match(/^  once +service +running .* transient/, out)
    assert_match(/web \(one_for_one; 5 in 10s, cool-down 10s\): running/, out)
    assert_match(/^  worker\.1 +worker +running/, out)
    # groups in tree order
    assert_operator out.index("system ("), :<, out.index("services (")
    assert_operator out.index("services ("), :<, out.index("web (")
    r = get(port, "/rusp/dashboard/supervision", "admin", "sv-dashboard-pw")
    assert_equal "200", r.code
    assert_includes r.body, "<h1>Supervision</h1>"
    assert_includes r.body, "keeper"
    assert_includes r.body, "worker.0"
    assert_includes r.body, "<h2>Boot steps</h2>"
    assert_match(%r{<td>database</td><td class="ok">done</td><td>done in \d+ ms</td>}, r.body)
    assert_includes r.body, "<h2>Unique tasks running</h2>"
    assert_equal "401", get(port, "/rusp/dashboard/supervision").code
    # no server: the command says so
    out2, st2 = Open3.capture2e({ "RUSP_SUPERVISOR_FILE" => File.join(dir, "nope.txt") }, BIN, "supervisor", chdir: dir)
    assert_equal 1, st2.exitstatus
    assert_match(/no supervision state/, out2)
  end

  def test_nested_groups
    _pid, dir, = start("nested", BASE + 8, "SV_SET" => "nested")
    rec = File.read(File.join(dir, "tmp/supervisor.txt")).lines.map { |l| l.chomp.split("\t", -1) }
    inner = rec.find { |f| f[0] == "G" && f[1] == "inner" }
    assert_equal "outer", inner[10]
    assert_equal "1", inner[11]
    # declaration order inside outer: outer_a, the inner group, outer_z
    order = rec.select { |f| f[0] == "C" && %w[outer inner].include?(f[1]) }.map { |f| f[2] }
    assert_equal %w[outer_a inner_a inner_b outer_z], order
    out, = Open3.capture2e(BIN, "supervisor", chdir: dir)
    assert_match(/^outer \(one_for_all;/, out)
    assert_match(/^  inner \(one_for_one; 1 in 30s, cool-down 2s\)/, out)
    assert_match(/^    inner_a +service +running/, out)
    before = %w[outer_a inner_a inner_b outer_z].to_h { |c| [c, running(dir, c)] }
    # inside inner (one_for_one): inner_a alone
    Process.kill("KILL", before["inner_a"])
    wait_for(dir, "inner_a back") { (p = running(dir, "inner_a")) && p != before["inner_a"] }
    assert_equal before["outer_a"], running(dir, "outer_a")
    assert_equal before["inner_b"], running(dir, "inner_b")
    # a member of outer (one_for_all): the whole of outer, the nested group with it
    now = %w[outer_a inner_a inner_b outer_z].to_h { |c| [c, running(dir, c)] }
    Process.kill("KILL", now["outer_z"])
    wait_for(dir, "outer restarted") { now.all? { |c, p| (q = running(dir, c)) && q != p } }
    # inner past its intensity (one restart in 30 s, used by inner_a above):
    # failed, one restart of outer, whose one_for_all strategy restarts
    # outer_a and outer_z when inner is retried
    again = %w[outer_a inner_a inner_b outer_z].to_h { |c| [c, running(dir, c)] }
    Process.kill("KILL", again["inner_b"])
    wait_for(dir, "inner failed") { group(dir, "inner")[:status] == "failed" }
    assert_equal "running", group(dir, "outer")[:status]
    assert_match(/group inner FAILED/, log(dir))
    wait_for(dir, "inner retried, outer's other members with it") do
      group(dir, "inner")[:status] == "running" && %w[outer_a outer_z inner_b].all? { |c| (q = running(dir, c)) && q != again[c] }
    end
  end

  def test_boot_steps_run_in_place_and_the_listener_opens_last
    port = BASE + 9
    _pid, dir = spawn_server("steps", port, "SV_SET" => "steps", "SV_STEP_SLEEP" => "1.5")
    wait_for(dir, "the step running") do
      File.exist?(File.join(dir, "tmp/supervisor.txt")) && tree(dir)["prepare"] && tree(dir)["prepare"][:state] == "running"
    end
    assert_raises(Errno::ECONNREFUSED, "no listener while a boot step runs") { TCPSocket.new("127.0.0.1", port).close }
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    wait_for(dir, "the workers") { log(dir).include?("worker 0 booted") }
    l = log(dir)
    order = ["prepare: prepared", "boot step prepare: done in", "after_prepare: saw prepared", "after_prepare: ready now",
             "after_prepare ready after", "worker 0 booted"].map { |m| l.index(m) }
    refute_includes order, nil, l
    assert_equal order.sort, order, "in tree order: the step, the child (ready), the workers"
    t = tree(dir)
    assert_equal "done", t["database"][:state]
    assert_equal "step", t["prepare"][:kind]
    assert_equal "done", t["prepare"][:state]
    assert_match(/done in \d+ ms/, t["prepare"][:last])
    assert_equal "200", get(port, "/items").code
  end

  def test_a_failing_boot_step_stops_the_startup
    port = BASE + 10
    pid, dir = spawn_server("stepfail", port, "SV_SET" => "steps", "SV_STEP_FAIL" => "1")
    Timeout.timeout(20) { Process.wait(pid) }
    @servers.delete(pid)
    assert_equal 1, $?.exitstatus
    l = log(dir)
    assert_match(/boot step prepare failed \(status 1\); not starting/, l)
    assert_match(/prepare: told to fail/, l)
    refute_match(/worker 0 booted/, l)
    refute_match(/after_prepare booted/, l)
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new("127.0.0.1", port).close }
  end

  def test_dynamic_children
    _pid, dir, port = start("dynamic", BASE + 11, "SV_SET" => "dynamic")
    assert_equal "", get(port, "/rooms/list").body
    r = get(port, "/rooms/start?id=lobby&arg=hello")
    assert_equal "200", r.code, r.body
    pid, how = r.body.split
    assert_equal "created", how
    wait_for(dir, "the room up") { log(dir).include?("lobby: room lobby up (hello)") }
    assert_equal "#{pid} existing", get(port, "/rooms/start?id=lobby").body, "one child per id"
    assert_equal "200", get(port, "/rooms/start?id=den").code
    r = get(port, "/rooms/start?id=attic")
    assert_equal "409", r.code
    assert_match(/group rooms: max_children \(2\) reached/, r.body)
    assert_equal "lobby,den", get(port, "/rooms/list").body
    assert_equal "dynamic", tree(dir)["lobby"][:kind]
    b = get(port, "/rusp/dashboard/supervision", "admin", "sv-dashboard-pw").body
    assert_match(%r{>lobby</td><td>dynamic</td><td class="ok">running</td>}, b)
    # transient (the group's default): restarted after a crash ...
    Process.kill("KILL", pid.to_i)
    wait_for(dir, "lobby back") { (p = running(dir, "lobby")) && p != pid.to_i }
    assert_match(%r{rooms/lobby \(pid #{pid}\) exited \(signal 9\); restarting}, log(dir))
    assert_equal "yes", get(port, "/rooms/has?id=lobby").body
    # ... and gone after a normal exit, its id free again
    FileUtils.touch(File.join(dir, "done-den"))
    wait_for(dir, "den gone") { get(port, "/rooms/list").body == "lobby" }
    assert_equal "no", get(port, "/rooms/has?id=den").body
    assert_equal "stopped", get(port, "/rooms/stop?id=lobby").body
    wait_for(dir, "lobby stopped") { get(port, "/rooms/list").body.empty? }
    assert_match(%r{rooms/lobby removed}, log(dir))
    assert_equal "none", get(port, "/rooms/stop?id=lobby").body
    assert_equal "200", get(port, "/rooms/start?id=attic").code, "room for another"
  end

  def test_unique_tasks
    _pid, dir, port = start("unique", BASE + 12, "SV_SET" => "unique")
    # while "once" runs, the dashboard lists it
    seen = false
    Timeout.timeout(10) do
      until seen || log(dir).include?("once: ok")
        b = get(port, "/rusp/dashboard/supervision", "admin", "sv-dashboard-pw").body
        seen = b.include?("<td>once</td>")
        sleep 0.1
      end
    end
    assert seen, "the dashboard showed the key in flight"
    wait_for(dir, "all done", 30) { log(dir).scan(/die again: /).size == 2 }
    l = log(dir)
    assert_equal 1, File.readlines(File.join(dir, "once-runs")).size, "one run for three callers"
    assert_equal 3, l.scan(/: once: ok/).size
    assert_equal 3, l.scan(/: boom: error/).size, "the waiters get the run's error"
    assert_equal 1, l.scan(/unique task boom: RuntimeError: boom/).size
    assert_match(/exited \(signal 9\); not restarted \(temporary\)/, l)
    assert_equal 2, l.scan(/: die: error/).size, "the runner died: its waiters get :error"
    assert_equal 2, l.scan(/: die again: ok/).size, "and the key was released"
    assert_operator File.readlines(File.join(dir, "die-again")).size, :>=, 1
  end

  def test_checkpointer_in_its_own_process
    _pid, dir, port = start("checkpointer", BASE + 7, "RUSP_CHECKPOINTER" => "process")
    c = tree(dir)["checkpointer"]
    assert_equal "process", c[:kind]
    pid = running(dir, "checkpointer")
    refute_nil pid
    Process.kill("KILL", pid)
    wait_for(dir, "checkpointer back") { (p = running(dir, "checkpointer")) && p != pid }
    assert_equal "200", get(port, "/items").code
  end
end
