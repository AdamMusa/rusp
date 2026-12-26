# Broadcast bursts against a running WebSocket bench server (Action Cable
# protocol, BenchChannel): several broadcasts in one write -- one pass of
# the server's loop -- with an echo among them, frames of every length
# class (7-bit, 16-bit, exactly 127 bytes). Every subscriber must get
# every broadcast, in order. CRuby, no gems.
#
#   ruby bench/ws_burst_check.rb PORT [subscribers]
require "socket"
require "json"
require "base64"
require "timeout"

PORT = (ARGV[0] || 8900).to_i
SUBS = (ARGV[1] || 32).to_i
IDENT = '{"channel":"BenchChannel"}'

class Sock
  attr_reader :io

  def initialize
    @io = TCPSocket.new("127.0.0.1", PORT)
    @io.write("GET /cable HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
              "Sec-WebSocket-Key: #{Base64.strict_encode64(Random.bytes(16))}\r\nSec-WebSocket-Version: 13\r\n" \
              "Sec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n")
    head = +""
    Timeout.timeout(5) { head << @io.readpartial(1) until head.end_with?("\r\n\r\n") }
    raise "no 101: #{head}" unless head.start_with?("HTTP/1.1 101")
    read_json # welcome
    @io.write(frame(JSON.generate(command: "subscribe", identifier: IDENT)))
    read_json until (@last || {})["type"] == "confirm_subscription"
  end

  def frame(text)
    p = text.b
    n = p.bytesize
    h = [0x81].pack("C") + (n < 126 ? [0x80 | n].pack("C") : n < 65_536 ? [0xFE, n].pack("Cn") : [0xFF, n].pack("CQ>"))
    key = Random.bytes(4)
    h + key + p.bytes.each_with_index.map { |b, i| b ^ key.getbyte(i % 4) }.pack("C*")
  end

  def message(action, id, body)
    frame(JSON.generate(command: "message", identifier: IDENT, data: JSON.generate(action: action, id: id, body: body)))
  end

  # The next text frame that is not a ping, parsed.
  def read_json
    loop do
      b0, b1 = Timeout.timeout(5) { @io.read(2) }.bytes
      n = b1 & 0x7f
      if n == 126
        n = @io.read(2).unpack1("n")
      elsif n == 127
        n = @io.read(8).unpack1("Q>")
      end
      payload = n.zero? ? "" : @io.read(n)
      next unless (b0 & 0x0f) == 1
      @last = JSON.parse(payload)
      return @last unless @last["type"] == "ping"
    end
  end
end

fails = 0
check = lambda do |name, ok, detail = nil|
  puts "#{ok ? "ok  " : "FAIL"} #{name}#{ok ? "" : " -- #{detail}"}"
  fails += 1 unless ok
end

subs = Array.new(SUBS) { Sock.new }
pub = subs.first
3.times do |round|
  base = 1000 * (round + 1)
  # Bodies from 1 to 120 bytes: the frames cross the 125/126 length
  # boundary (and hit a 16-bit length of exactly 127).
  burst = (1..40).map { |i| pub.message(i == 20 ? "echo" : "broadcast", base + i, "b" * (i * 3)) }
  pub.io.write(burst.join)
  want = (1..40).map { |i| base + i } - [base + 20]
  got = subs.map { |s| Array.new(s.equal?(pub) ? 40 : 39) { (s.read_json["message"]["id"] rescue nil) } }
  bad = got.drop(1).find { |ids| ids != want }
  check.("round #{round + 1}: 39 broadcasts in one write reach #{SUBS - 1} subscribers in order", bad.nil?, bad.inspect)
  check.("round #{round + 1}: the publisher gets them and its echo", got.first.compact.sort == (want + [base + 20]).sort, got.first.inspect)
end
subs.each { |s| s.io.close }
puts fails.zero? ? "all passed" : "#{fails} failed"
exit(fails.zero? ? 0 : 1)
