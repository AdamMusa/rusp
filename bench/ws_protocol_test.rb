# RFC 6455 / actioncable-v1-json conformance checks for a WebSocket benchmark
# server, over raw sockets (CRuby, no gems).
#
#   ruby bench/c-ws/protocol_test.rb [port]      # default 7315 (bench/bin/c-ws)
#
# Works against any server in bench/ws_run.rb; the strict-protocol cases
# (unmasked frames, invalid UTF-8, unknown channel) are what the C server
# promises, so other servers may legitimately differ there.
require "socket"
require "json"
require "digest/sha1"
require "base64"
require "timeout"

PORT = (ARGV[0] || 7315).to_i
IDENT = '{"channel":"BenchChannel"}'
$fails = 0

def check(name, cond, detail = nil)
  puts "#{cond ? "ok  " : "FAIL"} #{name}#{cond || detail.nil? ? "" : " -- #{detail}"}"
  $fails += 1 unless cond
end

class Client
  attr_reader :sock, :headers

  def initialize(key: Base64.strict_encode64(Random.bytes(16)), path: "/cable")
    @sock = TCPSocket.new("127.0.0.1", PORT)
    @key = key
    @sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n")
    head = +""
    Timeout.timeout(5) { head << @sock.readpartial(1) until head.end_with?("\r\n\r\n") }
    @status = head[/\AHTTP\/1\.1 (\d+)/, 1].to_i
    @headers = head.split("\r\n")[1..].to_h { |l| k, v = l.split(":", 2); [k.downcase, v.to_s.strip] }
  end

  def status = @status
  def accept_ok? = @headers["sec-websocket-accept"] == Base64.strict_encode64(Digest::SHA1.digest(@key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))

  def frame(...) = @sock.write(frame_bytes(...))

  def frame_bytes(op, payload, fin: true, mask: true)
    payload = payload.b
    h = [(fin ? 0x80 : 0) | op].pack("C")
    m = mask ? 0x80 : 0
    n = payload.bytesize
    h << (n < 126 ? [m | n].pack("C") : n < 65536 ? [m | 126, n].pack("Cn") : [m | 127, n].pack("CQ>"))
    if mask
      key = Random.bytes(4)
      h << key
      payload = payload.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i % 4) }.pack("C*")
    end
    h + payload
  end

  def text(s) = frame(1, s)
  def json(h) = text(JSON.generate(h))

  # The next frame, skipping the server's heartbeat (a text frame
  # {"type":"ping",...}, which Action Cable servers send every few seconds
  # and a real client only notes), as [opcode, payload, fin].
  def read_frame(timeout = 3)
    Timeout.timeout(timeout) do
      loop do
        f = read_raw_frame
        return f unless f[0] == 1 && heartbeat?(f[1])
      end
    end
  end

  def read_raw_frame
    b0, b1 = @sock.read(2).bytes
    n = b1 & 0x7f
    if n == 126
      n = @sock.read(2).unpack1("n")
    elsif n == 127 # (elsif: a 16-bit length of exactly 127 is not a 64-bit marker)
      n = @sock.read(8).unpack1("Q>")
    end
    [b0 & 0x0f, n.zero? ? "".b : @sock.read(n), b0 & 0x80 != 0]
  end

  def heartbeat?(payload)
    payload.start_with?('{"type":"ping"') && JSON.parse(payload)["type"] == "ping"
  rescue JSON::ParserError
    false
  end

  def read_json = JSON.parse(read_frame[1])

  def subscribe
    read_json # welcome
    json(command: "subscribe", identifier: IDENT)
    read_json
  end

  def message(data) = json(command: "message", identifier: IDENT, data: JSON.generate(data))

  def silent?(t = 0.3)
    read_frame(t)
    false
  rescue Timeout::Error
    true
  end

  def close = @sock.close
end

# Handshake: RFC 6455 section 1.3 example key.
c = Client.new(key: "dGhlIHNhbXBsZSBub25jZQ==")
check "101 Switching Protocols", c.status == 101
check "Sec-WebSocket-Accept (RFC example)", c.headers["sec-websocket-accept"] == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", c.headers.inspect
check "subprotocol actioncable-v1-json", c.headers["sec-websocket-protocol"] == "actioncable-v1-json"
check "welcome", c.read_json == { "type" => "welcome" }
c.json(command: "subscribe", identifier: IDENT)
check "confirm_subscription", c.read_json == { "identifier" => IDENT, "type" => "confirm_subscription" }

# Echo: data parsed and re-serialized (compact), numbers keep their digits.
data = '{ "action" : "echo", "id": 1766400000123456789, "body":"caf\u00e9 \"q\" \ud83d\ude00", "n":[1, 2.5e3, true, null, {}] }'
c.json(command: "message", identifier: IDENT, data: data)
op, payload, = c.read_frame
got = JSON.parse(payload) rescue nil
check "echo reply is text", op == 1
check "echo envelope", got && got["identifier"] == IDENT && got["message"]["action"] == "echo", payload
check "echo keeps 64-bit integer exactly", payload.include?("1766400000123456789"), payload
# Compact (no spaces), and 2.5e3 read as a number: a server that keeps the
# token (C), Ruby's 2500.0 and JavaScript's 2500 are all the same JSON value.
check "echo data re-serialized compactly", payload.match?(/"n":\[1,(2\.5e3|2500\.0|2500),true,null,\{\}\]/), payload
check "echo string escapes decoded consistently", got && got["message"]["body"] == "café \"q\" 😀", got && got["message"]["body"].inspect

# Ping -> pong with the same payload.
c.frame(9, "hello")
op, payload, = c.read_frame
check "pong echoes ping payload", op == 10 && payload == "hello", [op, payload].inspect

# Fragmented message with a ping in the middle.
msg = JSON.generate(command: "message", identifier: IDENT, data: JSON.generate(action: "echo", id: 7, body: "x" * 300))
c.frame(1, msg[0, 100], fin: false)
c.frame(9, "mid")
c.frame(0, msg[100, 100], fin: false)
c.frame(0, msg[200..], fin: true)
op1, p1, = c.read_frame
op2, p2, = c.read_frame
check "control frame inside a fragmented message", op1 == 10 && p1 == "mid", [op1, p1].inspect
check "fragmented message reassembled", op2 == 1 && JSON.parse(p2)["message"]["id"] == 7, p2

# 64 KB+ message (64-bit length).
c.message(action: "echo", id: 8, body: "y" * 70_000)
op, payload, = c.read_frame
check "large message (64-bit length)", op == 1 && JSON.parse(payload)["message"]["body"].size == 70_000

# Many messages in one write: corked replies, all answered in order.
c.sock.write((1..50).map { |i| c.frame_bytes(1, JSON.generate(command: "message", identifier: IDENT, data: JSON.generate(action: "echo", id: i))) }.join)
ids = 50.times.map { JSON.parse(c.read_frame[1])["message"]["id"] }
check "50 pipelined messages answered in order", ids == (1..50).to_a, ids.inspect

# Unknown action, unsubscribed identifier, garbage JSON: ignored.
c.message(action: "nope", id: 9)
c.json(command: "message", identifier: '{"channel":"Other"}', data: JSON.generate(action: "echo", id: 10))
c.text("{not json")
check "ignored: unknown action / foreign identifier / bad JSON", c.silent?

# Close handshake: server echoes the code and hangs up.
c.frame(8, [1000].pack("n"))
op, payload, = c.read_frame
check "close echoed with code 1000", op == 8 && payload.unpack1("n") == 1000, [op, payload].inspect
check "connection closed after close", (Timeout.timeout(2) { c.sock.read(1) }).nil?
c.close

# Broadcast reaches subscribers on every loop (open more sockets than cores).
subs = Array.new(32) { Client.new.tap(&:subscribe) }
pub = subs.first
pub.message(action: "broadcast", id: 42, body: "all")
got = subs.map { |s| (JSON.parse(s.read_frame[1])["message"]["id"] rescue nil) }
check "broadcast delivered to all 32 subscribers", got.all?(42), got.inspect
subs.each(&:close)

# Message before subscribing: ignored.
c = Client.new
c.read_json
c.message(action: "echo", id: 1)
check "message before subscribe ignored", c.silent?
c.close

# Strict-protocol cases.
c = Client.new
c.read_json
c.json(command: "subscribe", identifier: '{"channel":"NoSuchChannel"}')
check "unknown channel rejected", c.read_json["type"] == "reject_subscription"
c.close

c = Client.new
c.read_json
c.frame(1, "{}", mask: false)
op, payload, = c.read_frame
check "unmasked client frame -> close 1002", op == 8 && payload.unpack1("n") == 1002, [op, payload].inspect
c.close

c = Client.new
c.read_json
c.frame(1, "\xff\xfe".b)
op, payload, = c.read_frame
check "invalid UTF-8 -> close 1007", op == 8 && payload.unpack1("n") == 1007, [op, payload].inspect
c.close

c = Client.new(path: "/nope")
check "other path -> 404", c.status == 404
c.close

puts $fails.zero? ? "all passed" : "#{$fails} failed"
exit($fails.zero? ? 0 : 1)
