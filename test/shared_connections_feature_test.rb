# Shared keep-alive connections (EventLoop "Shared connections" in
# lib/rusp/server/server.rb), black-box against examples/ops, with faults
# injected into the workers:
#   * a worker stopped (SIGSTOP) between requests: the next requests on its
#     connections are answered by the other workers, at once; once it runs
#     again every connection answers each request exactly once;
#   * a worker stopped in the middle of a streamed body: the stream waits
#     for it and ends whole, while its other connections are served
#     elsewhere;
#   * a worker stopped with a write parked on the SQLite lock: its other
#     connections are served elsewhere, and the write is done exactly once
#     when it runs again;
#   * a worker killed (SIGKILL) in the middle of a request: that
#     connection and the worker's other connections close (as when the
#     dead worker held them alone), the others go on; the worker that
#     replaces it is handed shared connections by the survivors (the
#     elastic evening-out), and every one of them answers each request
#     exactly once;
#   * a WebSocket upgrade on a shared connection frees its slot (the
#     board's slots in use go back to zero) and the socket works as a
#     WebSocket of the worker that upgraded it;
#   * a long request (a blocking call in the handler, as a CPU-bound one
#     holds its loop) has its worker share its connections with cores to
#     spare (the default setting): while it is inside the next long one,
#     its other connections are answered by the other workers;
#   * no descriptor is left behind: once the clients close, every worker
#     holds no TCP socket but the listener.
#   RUSP_TEST_PORT=8600 ruby test/shared_connections_feature_test.rb [examples/ops/bin/ops]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"
require "sqlite3"
require "base64"
require "json"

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

BASE = (ENV["RUSP_TEST_PORT"] || (8640 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-shared")

# A keep-alive HTTP/1.1 connection.
class KeepAlive
  attr_reader :s

  def initialize(port)
    @s = TCPSocket.new("127.0.0.1", port)
  end

  def send_get(path)
    @s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
  end

  def read_head
    head = +""
    head << @s.readpartial(1) until head.end_with?("\r\n\r\n")
    head
  end

  # The answer to the request sent last: [status, body].
  def read_answer
    head = read_head
    len = head[/content-length: *(\d+)/i, 1].to_i
    body = +""
    body << @s.readpartial(len - body.bytesize) while body.bytesize < len
    [head[9, 3], body]
  end

  def get(path)
    send_get(path)
    read_answer
  end

  # A chunked body, whole: [status, body].
  def read_chunked
    head = read_head
    body = +""
    loop do
      line = +""
      line << @s.readpartial(1) until line.end_with?("\r\n")
      n = line.to_i(16)
      chunk = +""
      chunk << @s.readpartial(n + 2 - chunk.bytesize) while chunk.bytesize < n + 2
      break if n == 0
      body << chunk[0, n]
    end
    [head[9, 3], body]
  end

  # Nothing more arrived (no second answer to one request).
  def quiet?
    IO.select([@s], nil, nil, 0.05).nil?
  end

  # The server closed it within `secs`.
  def closed_within?(secs)
    t = Time.now + secs
    while Time.now < t
      return true if IO.select([@s], nil, nil, 0.05) && (@s.read_nonblock(4096, exception: false).nil?)
    end
    false
  rescue SystemCallError, IOError
    true
  end

  def close
    @s.close
  rescue IOError
  end
end

class SharedConnectionsTest < Minitest::Test
  def start(port, env)
    log = File.join(DIR, "server-#{port}.log")
    @db = File.join(DIR, "ops-#{port}.sqlite3")
    pid = Process.spawn({ "PORT" => port.to_s, "DATABASE_PATH" => @db,
                          "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "e" * 64, "RUSP_OTLP_ENDPOINT" => "",
                          "RUSP_ELASTIC_LOG" => "1",
                          # (shared whatever the machine's load: by default only while short of cores)
                          "RUSP_SHARED_CONNECTIONS" => "1" }.merge(env), [BIN, BIN], out: log, err: log, chdir: DIR)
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

  def workers(master)
    `pgrep -P #{master}`.split.map(&:to_i)
  end

  # TCP sockets a process holds (lsof).
  def tcp_fds(pid)
    `lsof -nP -a -p #{pid} -iTCP 2>/dev/null`.lines.drop(1).size
  end

  # Requests on every connection for `secs` (long enough for them to be
  # shared: open for half a second, and found by the once-a-second sweep);
  # answers the worker that answered each last.
  def warm(conns, secs)
    owner = {}
    t = Time.now + secs
    while Time.now < t
      conns.each_with_index do |c, i|
        st, body = c.get("/ops/pid")
        assert_equal "200", st
        owner[i] = body.to_i
      end
      sleep 0.05
    end
    owner
  end

  # Every connection answers one request exactly once.
  def all_answer_once(conns, why)
    conns.each_with_index do |c, i|
      st, body = Timeout.timeout(5) { c.get("/ops/pid") }
      assert_equal "200", st, "#{why}: connection #{i}"
      assert_operator body.to_i, :>, 0
      assert c.quiet?, "#{why}: one answer per request on connection #{i}"
    end
  end

  def assert_no_leaks(master)
    t = Time.now + 5
    counts = nil
    while Time.now < t
      counts = workers(master).to_h { |w| [w, tcp_fds(w)] }
      break if counts.values.all? { |n| n <= 1 }
      sleep 0.2
    end
    assert counts.values.all? { |n| n <= 1 }, "only the listener left in each worker: #{counts}"
  end

  def victim_of(owner)
    owner.values.tally.max_by { |_, n| n }[0]
  end

  def test_a_stopped_worker_s_connections_are_served_by_the_others
    port = BASE
    pid, log = start(port, "RUSP_WORKERS" => "3", "RUSP_ELASTIC_ACTIVE" => "3")
    begin
      conns = Array.new(24) { KeepAlive.new(port) }
      owner = warm(conns, 2.5)
      victim = victim_of(owner)
      mine = owner.select { |_, w| w == victim }.keys
      Process.kill("STOP", victim)
      begin
        mine.each do |i|
          t0 = Time.now
          st, body = Timeout.timeout(3) { conns[i].get("/ops/pid") }
          assert_equal "200", st
          refute_equal victim, body.to_i, "served by another worker while its owner is stopped"
          assert_operator Time.now - t0, :<, 1.0
        end
        all_answer_once(conns, "owner stopped")
      ensure
        Process.kill("CONT", victim)
      end
      sleep 0.2
      all_answer_once(conns, "owner running again")
      owner2 = warm(conns, 0.3)
      assert owner2.values.include?(victim), "the stopped worker serves again: #{owner2.values.tally}"
      conns.each(&:close)
      assert_no_leaks(pid)
      refute_match(/error|crash/i, File.read(log))
    ensure
      stop(pid)
    end
  end

  def test_a_worker_stopped_mid_stream
    port = BASE + 1
    pid, log = start(port, "RUSP_WORKERS" => "2", "RUSP_ELASTIC_ACTIVE" => "2")
    begin
      conns = Array.new(12) { KeepAlive.new(port) }
      owner = warm(conns, 2.5)
      victim = victim_of(owner)
      mine = owner.select { |_, w| w == victim }.keys
      a = conns[mine.first]
      a.send_get("/ops/ticks?n=8&ms=100")
      head = a.read_head
      assert_equal "200", head[9, 3]
      sleep 0.15 # (a line or two written)
      Process.kill("STOP", victim)
      begin
        mine.drop(1).each do |i|
          st, body = Timeout.timeout(3) { conns[i].get("/ops/pid") }
          assert_equal "200", st
          refute_equal victim, body.to_i
        end
        sleep 0.5
      ensure
        Process.kill("CONT", victim)
      end
      # The rest of the stream, whole, all from the worker that started it.
      body = +""
      Timeout.timeout(10) do
        loop do
          line = +""
          line << a.s.readpartial(1) until line.end_with?("\r\n")
          n = line.to_i(16)
          chunk = +""
          chunk << a.s.readpartial(n + 2 - chunk.bytesize) while chunk.bytesize < n + 2
          break if n == 0
          body << chunk[0, n]
        end
      end
      lines = body.lines.map(&:split)
      assert_equal (0..7).map(&:to_s), lines.map(&:last), "every line once, in order"
      assert_equal [victim.to_s], lines.map(&:first).uniq
      assert a.quiet?
      all_answer_once(conns, "after the stream")
      conns.each(&:close)
      assert_no_leaks(pid)
    ensure
      stop(pid)
    end
  end

  def test_a_worker_stopped_with_a_parked_write
    port = BASE + 2
    pid, log = start(port, "RUSP_WORKERS" => "2", "RUSP_ELASTIC_ACTIVE" => "2")
    begin
      conns = Array.new(12) { KeepAlive.new(port) }
      owner = warm(conns, 2.5)
      victim = victim_of(owner)
      mine = owner.select { |_, w| w == victim }.keys
      a = conns[mine.first]
      lock = SQLite3::Database.new(@db)
      lock.busy_timeout = 5000
      # (rusp_jobs ids are AUTOINCREMENT: sqlite_sequence counts every insert)
      seq = -> { lock.execute("SELECT seq FROM sqlite_sequence WHERE name = 'rusp_jobs'").dig(0, 0).to_i }
      before = seq.call
      lock.execute("BEGIN IMMEDIATE")
      a.s.write("POST /ops/enqueue HTTP/1.1\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n")
      sleep 0.3 # parked on the lock in its worker
      Process.kill("STOP", victim)
      begin
        lock.execute("COMMIT")
        mine.drop(1).each do |i|
          st, body = Timeout.timeout(3) { conns[i].get("/ops/pid") }
          assert_equal "200", st
          refute_equal victim, body.to_i
        end
        assert a.quiet?, "the parked write waits for its worker"
      ensure
        Process.kill("CONT", victim)
      end
      st, body = Timeout.timeout(10) { a.read_answer }
      assert_equal "200", st
      assert_operator body.to_i, :>, 0
      assert a.quiet?, "answered once"
      assert_equal before + 1, seq.call, "written once"
      assert_equal before + 1, body.to_i
      lock.close
      all_answer_once(conns, "after the parked write")
      conns.each(&:close)
      assert_no_leaks(pid)
    ensure
      stop(pid)
    end
  end

  def test_a_worker_killed_mid_request
    port = BASE + 3
    pid, log = start(port, "RUSP_WORKERS" => "3", "RUSP_ELASTIC_ACTIVE" => "3")
    begin
      conns = Array.new(72) { KeepAlive.new(port) }
      owner = warm(conns, 2.5)
      victim = victim_of(owner)
      mine = owner.select { |_, w| w == victim }.keys
      others = conns.each_index.reject { |i| mine.include?(i) }
      a = conns[mine[0]]
      b = conns[mine[1]]
      a.send_get("/ops/slow?ms=4000")
      sleep 0.5
      # Its owner is inside one long request: served elsewhere meanwhile.
      st, body = Timeout.timeout(3) { b.get("/ops/pid") }
      assert_equal "200", st
      refute_equal victim, body.to_i
      Process.kill("KILL", victim)
      assert a.closed_within?(3), "the request the worker died in: its connection closes"
      mine.drop(1).each { |i| assert conns[i].closed_within?(3), "the dead worker's connection #{i} closes" }
      live = others.map { |i| conns[i] }
      all_answer_once(live, "after the kill")
      # Its successor starts empty: the survivors hand it some of their
      # (shared) connections.
      t = Time.now + 6
      seen = []
      while Time.now < t
        seen = live.map { |c| c.get("/ops/pid")[1].to_i }.uniq
        break if seen.size == 3
        sleep 0.2
      end
      assert_equal 3, seen.size, "connections handed to the new worker: #{seen}"
      all_answer_once(live, "after the hand-off")
      conns.each(&:close)
      assert_no_leaks(pid)
    ensure
      stop(pid)
    end
  end
  # The slots in use on the board, as the elastic leader last logged them.
  def slots_in_use(log)
    File.read(log).scan(/shared slots in use (\d+)/).last&.first&.to_i
  end

  # One WebSocket text message (server frames are unmasked; control frames
  # skipped).
  def ws_text(sock)
    Timeout.timeout(5) do
      loop do
        b0, b1 = sock.read(2).bytes
        len = b1 & 0x7f
        len = sock.read(2).unpack1("n") if len == 126
        len = sock.read(8).unpack1("Q>") if len == 127
        payload = len > 0 ? sock.read(len) : ""
        return payload if (b0 & 0x0f) == 1
      end
    end
  end

  def ws_send(sock, text)
    mask = Random.bytes(4)
    data = text.b
    head = [0x81].pack("C") + (data.bytesize < 126 ? [0x80 | data.bytesize].pack("C") : [0x80 | 126, data.bytesize].pack("Cn"))
    sock.write(head + mask + data.bytes.each_with_index.map { |x, i| (x ^ mask.getbyte(i % 4)).chr }.join)
  end

  # Upgrades on shared connections: the general handshake (the C one
  # declines a shared connection) takes each out of sharing, so the
  # board's slots in use return to zero, and every socket then subscribes
  # and is confirmed -- served by the worker that upgraded it, whichever
  # worker owned the connection before.
  def test_upgrades_free_their_shared_slots
    port = BASE + 4
    pid, log = start(port, "RUSP_WORKERS" => "3", "RUSP_ELASTIC_ACTIVE" => "3")
    begin
      conns = Array.new(30) { KeepAlive.new(port) }
      warm(conns, 2.5)
      t = Time.now + 5
      sleep 0.2 until (slots_in_use(log) || 0) >= 20 || Time.now > t
      assert_operator slots_in_use(log) || 0, :>=, 20, "the connections were shared"
      conns.each_with_index do |c, i|
        key = Base64.strict_encode64(Random.bytes(16))
        c.s.write("GET /cable HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                  "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n")
        head = Timeout.timeout(5) { c.read_head }
        assert_equal "101", head[9, 3], "connection #{i} upgraded"
      end
      conns.each_with_index do |c, i|
        assert_equal "welcome", JSON.parse(ws_text(c.s))["type"], "connection #{i}: welcome"
      end
      ident = JSON.generate(channel: "RoomChannel", id: "s")
      conns.each_with_index do |c, i|
        ws_send(c.s, JSON.generate(command: "subscribe", identifier: ident))
        m = nil
        m = JSON.parse(ws_text(c.s)) until m && m["type"] != "ping"
        assert_equal "confirm_subscription", m["type"], "connection #{i}: subscribed"
      end
      t = Time.now + 6
      sleep 0.2 until slots_in_use(log) == 0 || Time.now > t
      assert_equal 0, slots_in_use(log), "every slot freed: #{File.read(log).scan(/shared slots in use \d+/).last(3)}"
      conns.each(&:close)
      assert_no_leaks(pid)
    ensure
      stop(pid)
    end
  end
  # RUSP_SHARED_CONNECTIONS=eager (a worker inside one pass for 1 ms counts
  # as held up even while it makes progress): many more requests change
  # worker, and still every one is answered exactly once and nothing is
  # left behind.
  def test_eager_sharing_answers_each_request_once
    port = BASE + 5
    pid, _log = start(port, "RUSP_WORKERS" => "3", "RUSP_ELASTIC_ACTIVE" => "3", "RUSP_SHARED_CONNECTIONS" => "eager")
    begin
      conns = Array.new(30) { KeepAlive.new(port) }
      warm(conns, 2.5)
      3.times { |k| all_answer_once(conns, "eager round #{k}") }
      conns.each(&:close)
      assert_no_leaks(pid)
    ensure
      stop(pid)
    end
  end

  # The default setting (connections shared while a worker is short of a
  # core, or for a while after one of its passes took 10 ms or more): after
  # one long request on a connection of the worker that owns the most, its
  # other connections are shared, and while it is inside a second long
  # request they are answered by the other workers, well before it ends.
  def test_a_long_request_has_its_worker_s_connections_served_elsewhere
    port = BASE + 6
    pid, log = start(port, "RUSP_WORKERS" => "3", "RUSP_ELASTIC_ACTIVE" => "3", "RUSP_SHARED_CONNECTIONS" => nil)
    begin
      conns = Array.new(24) { KeepAlive.new(port) }
      owner = warm(conns, 1.0)
      victim = victim_of(owner)
      mine = owner.select { |_, w| w == victim }.keys
      refute_empty mine
      long = mine.shift
      refute_empty mine
      st, = Timeout.timeout(5) { conns[long].get("/ops/slow?ms=50") }
      assert_equal "200", st
      warm(conns, 1.5) # (the sweep, once a second, shares its idle connections)
      conns[long].send_get("/ops/slow?ms=1500")
      sleep 0.1
      t0 = Time.now
      served = mine.map do |i|
        st, body = Timeout.timeout(3) { conns[i].get("/ops/pid") }
        assert_equal "200", st
        body.to_i
      end
      waited = Time.now - t0
      refute_includes served, victim, "answered by the others while the owner is inside a long request"
      assert_operator waited, :<, 1.0, "answered before the long request ends"
      st, body = Timeout.timeout(5) { conns[long].read_answer }
      assert_equal ["200", "slow"], [st, body]
      all_answer_once(conns, "after the long request")
      conns.each(&:close)
      assert_no_leaks(pid)
      refute_match(/error|crash/i, File.read(log))
    ensure
      stop(pid)
    end
  end
end
