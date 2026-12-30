# WebSocket placement (EventLoop#ws_hand_off, lib/rusp/server/server.rb),
# black-box against examples/wsbench:
#   * upgrades are spread evenly over the first RUSP_WS_WORKERS workers;
#   * a socket never moves once placed, and every one works (echo, and a
#     broadcast that crosses workers reaches all of them);
#   * an upgrade too large for one hand-off datagram stays on the worker
#     that read it, and works;
#   * with on-demand workers, the WebSocket workers are forked and kept
#     while sockets are open, however idle;
#   * a burst of upgrades that comes while those workers are not running
#     (on-demand, or the default pool after a quiet spell) is spread over
#     them all the same: the slots start for the sockets handed to them.
#     (The master is stopped during the burst, so no fork can win the race.)
#   RUSP_TEST_PORT=8600 ruby test/ws_placement_feature_test.rb [build/wsbench]
require "minitest/autorun"
require "socket"
require "base64"
require "json"
require "timeout"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "examples/wsbench/app.rb")
BIN = File.expand_path(ARGV.shift || File.join(ROOT, "build/wsbench-test"))
srcs = Dir.glob(File.join(ROOT, "lib/**/*.rb")) + [APP]
if !File.exist?(BIN) || srcs.any? { |f| File.mtime(f) > File.mtime(BIN) }
  spinel = ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel")
  abort "spinel build failed" unless system(spinel, APP, "-o", BIN, out: File::NULL, err: File::NULL)
end

BASE = (ENV["RUSP_TEST_PORT"] || (8600 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-placement")
IDENT = '{"channel":"BenchChannel"}'

# A cable socket of the bench app, subscribed to BenchChannel.
class Cable
  attr_reader :io

  def self.upgrade(pad = 0)
    extra = pad > 0 ? "X-Pad: #{"p" * pad}\r\n" : ""
    "GET /cable HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
      "Sec-WebSocket-Key: #{Base64.strict_encode64(Random.bytes(16))}\r\nSec-WebSocket-Version: 13\r\n#{extra}\r\n"
  end

  # (io: a connected socket whose upgrade request was sent already)
  def initialize(port, pad: 0, io: nil)
    if io
      @io = io
    else
      @io = TCPSocket.new("127.0.0.1", port)
      @io.write(Cable.upgrade(pad))
    end
    finish
  end

  def finish
    head = +""
    Timeout.timeout(10) { head << @io.readpartial(1) until head.end_with?("\r\n\r\n") }
    raise "no 101: #{head}" unless head.start_with?("HTTP/1.1 101")
    @buf = +""
    send_json(command: "subscribe", identifier: IDENT)
    nil until (read_json || {})["type"] == "confirm_subscription"
  end

  def send_json(h)
    p = JSON.generate(h).b
    mask = Random.bytes(4)
    n = p.bytesize
    head = [0x81].pack("C") + (n < 126 ? [0x80 | n].pack("C") : [0x80 | 126, n].pack("Cn"))
    @io.write(head + mask + p.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*"))
  end

  def message(action, id)
    send_json(command: "message", identifier: IDENT, data: JSON.generate(action: action, id: id))
  end

  # The next text frame that is not a ping, parsed (nil after 10 s).
  def read_json
    deadline = Time.now + 10
    loop do
      if @buf.bytesize >= 2
        n = @buf.getbyte(1) & 0x7f
        h = 2
        if n == 126
          n = @buf.bytesize >= 4 ? @buf.byteslice(2, 2).unpack1("n") : 1 << 30
          h = 4
        end
        if @buf.bytesize >= h + n
          op = @buf.getbyte(0) & 0x0f
          payload = @buf.byteslice(h, n)
          @buf = @buf.byteslice(h + n, @buf.bytesize - h - n).to_s
          next unless op == 1
          j = JSON.parse(payload)
          return j unless j["type"] == "ping"
          next
        end
      end
      left = deadline - Time.now
      return nil if left <= 0 || !IO.select([@io], nil, nil, left)
      @buf << @io.readpartial(65_536)
    end
  end

  def close
    @io.close
  end
end

class WsPlacementTest < Minitest::Test
  def start(port, env)
    log = File.join(DIR, "server-#{port}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "SECRET_KEY_BASE" => "w" * 64 }.merge(env), [BIN, BIN], out: log, err: log, chdir: DIR, pgroup: true)
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    sleep 0.5 # every worker has joined the board
    pid
  end

  def stop(pid)
    Process.kill("-TERM", pid) rescue nil
    Timeout.timeout(10) { Process.wait(pid) } rescue (Process.kill("-KILL", pid) rescue nil)
  end

  # Established TCP connections held by each worker process.
  def per_worker(pid)
    `pgrep -P #{pid}`.split.map(&:to_i).sort.to_h do |w|
      n = `lsof -a -p #{w} -iTCP -sTCP:ESTABLISHED -n -P 2>/dev/null`.lines.size - 1
      [w, n < 0 ? 0 : n]
    end
  end

  def test_upgrades_are_spread_evenly_and_never_move
    pid = start(BASE, { "RUSP_WORKERS" => "6" })
    socks = Array.new(40) { Cable.new(BASE) }
    counts = per_worker(pid)
    held = counts.values.select(&:positive?)
    assert_equal 40, counts.values.sum, counts.inspect
    assert_equal 4, held.size, "sockets on #{held.size} workers, not 4: #{counts.inspect}"
    assert held.all? { |n| n >= 8 }, counts.inspect
    # Every socket works where it was placed: its own echo, and a broadcast
    # that crosses all four workers.
    socks.each_with_index { |s, i| s.message("echo", i) }
    socks.each_with_index { |s, i| assert_equal i, s.read_json&.dig("message", "id") }
    socks.first.message("broadcast", 99)
    socks.each { |s| assert_equal 99, s.read_json&.dig("message", "id") }
    # Nothing moves later (elastic ticks run ten times a second).
    sleep 2
    assert_equal counts, per_worker(pid)
  ensure
    socks&.each(&:close)
    stop(pid) if pid
  end

  # n upgrades sent back to back while the master is stopped, so that no
  # worker can be forked until every one has been placed (a burst that
  # outruns the forks, as a load generator's 64 or 1,000 clients do), then
  # each socket's handshake and subscription finished.
  def burst(pid, port, n)
    reqs = Array.new(n) { Cable.upgrade }
    Process.kill("STOP", pid)
    begin
      ios = reqs.map do |r|
        io = TCPSocket.new("127.0.0.1", port)
        io.write(r)
        io
      end
      sleep 0.3 # (every request read and placed by worker 0)
    ensure
      Process.kill("CONT", pid)
    end
    ios.map { |io| Cable.new(port, io: io) }
  end

  def assert_spread(pid, socks, want)
    # (a slot started for its sockets reads them as it boots)
    counts = per_worker(pid)
    deadline = Time.now + 15
    while counts.values.sum < socks.size && Time.now < deadline
      sleep 0.2
      counts = per_worker(pid)
    end
    held = counts.values.select(&:positive?)
    assert_equal socks.size, counts.values.sum, counts.inspect
    assert_equal want, held.size, "sockets on #{held.size} workers, not #{want}: #{counts.inspect}"
    assert held.all? { |n| n >= socks.size / want / 3 }, counts.inspect
    socks.each_with_index { |s, i| s.message("echo", i) }
    socks.each_with_index { |s, i| assert_equal i, s.read_json&.dig("message", "id") }
    socks.first.message("broadcast", 77)
    socks.each { |s| assert_equal 77, s.read_json&.dig("message", "id") }
  end

  # On-demand workers (the default pool after a quiet spell is the same:
  # worker 0 forked by the first connection, the others later): only
  # worker 0 runs when the upgrades come. Before, every socket of such a
  # burst stayed on it (sockets never move), and the WebSocket workers
  # forked for them got none.
  def test_a_burst_before_the_websocket_workers_run_is_spread_over_them
    pid = start(BASE + 3, { "RUSP_WORKERS" => "6", "RUSP_MIN_WORKERS" => "1" })
    assert_equal 1, `pgrep -P #{pid}`.split.size, "only worker 0 runs before the burst"
    socks = burst(pid, BASE + 3, 48)
    assert_spread(pid, socks, 4)
  ensure
    socks&.each { |s| s&.close }
    stop(pid) if pid
  end

  def test_an_upgrade_too_large_to_hand_off_stays_where_it_was_read
    pid = start(BASE + 1, { "RUSP_WORKERS" => "4" })
    socks = Array.new(8) { Cable.new(BASE + 1, pad: 3000) }
    counts = per_worker(pid)
    assert_equal [8], counts.values.select(&:positive?), counts.inspect
    socks.each_with_index { |s, i| s.message("echo", i) }
    socks.each_with_index { |s, i| assert_equal i, s.read_json&.dig("message", "id") }
  ensure
    socks&.each(&:close)
    stop(pid) if pid
  end

  def test_websocket_workers_are_kept_while_sockets_are_open
    env = { "RUSP_WORKERS" => "6", "RUSP_MIN_WORKERS" => "1", "RUSP_WORKER_IDLE_S" => "1" }
    pid = start(BASE + 2, env)
    first = Cable.new(BASE + 2)
    # The supervisor forks the WebSocket workers once a socket is open...
    Timeout.timeout(10) { sleep 0.1 until `pgrep -P #{pid}`.split.size >= 4 }
    sleep 0.5
    socks = Array.new(12) { Cable.new(BASE + 2) }
    assert_operator per_worker(pid).values.count(&:positive?), :>=, 3
    # ...and keeps them, idle as they are, while sockets are open.
    sleep 4
    assert_operator `pgrep -P #{pid}`.split.size, :>=, 4
    socks.each_with_index { |s, i| s.message("echo", i) }
    socks.each_with_index { |s, i| assert_equal i, s.read_json&.dig("message", "id") }
  ensure
    first&.close
    socks&.each(&:close)
    stop(pid) if pid
  end
end
