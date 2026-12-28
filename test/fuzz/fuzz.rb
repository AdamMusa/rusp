# Fuzzer for a running Rusp server: random and mutated HTTP/1.x requests
# and WebSocket frames, sent in random fragments. The server must never
# crash (no worker restart, no connection-level exception in the log),
# never hang (every connection answers or closes within a deadline), and
# every response must be well-formed HTTP/1.1 (status line, headers,
# exact Content-Length framing) or a well-formed WebSocket frame.
#
#   ruby test/fuzz/fuzz.rb examples/chat/bin/chat
#
# Environment: FUZZ_SEED (default: random, printed), FUZZ_HTTP (cases,
# default 1500), FUZZ_WS (WebSocket sessions, default 150),
# RUSP_TEST_PORT. A failing case is written to tmp/fuzz/ for replay
# (`ruby test/fuzz/fuzz.rb BIN --replay tmp/fuzz/case-N.bin`).
require "socket"
require "json"
require "net/http"
require "securerandom"
require "base64"
require "digest"
require "timeout"
require "tmpdir"
require "uri"

ROOT = File.expand_path("../..", __dir__)
BIN = File.expand_path(ARGV.shift || File.join(ROOT, "examples/chat/bin/chat"))
REPLAY = ARGV[0] == "--replay" ? ARGV[1] : nil
PORT = (ENV["RUSP_TEST_PORT"] || 8540).to_i
SEED = (ENV["FUZZ_SEED"] || rand(1 << 30)).to_i
HTTP_CASES = (ENV["FUZZ_HTTP"] || 1500).to_i
WS_CASES = (ENV["FUZZ_WS"] || 150).to_i
HEADER_TIMEOUT_MS = 800
THREADS = [(ENV["FUZZ_THREADS"] || 8).to_i, 1].max
# One case at a time (FUZZ_THREADS=1) attributes each server-side
# exception to the input that caused it (and always half-closes, to be fast).
SEQUENTIAL = THREADS == 1
HANG_LIMIT = 6.0 # seconds a connection may stay silent before it counts as a hang
OUT_DIR = File.join(ROOT, "tmp/fuzz")
srand(SEED)
$stdout.sync = true

DIR = Dir.mktmpdir("rusp-fuzz")
LOG = File.join(DIR, "server.log")
MASTER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "2", "DATABASE_PATH" => File.join(DIR, "fuzz.sqlite3"),
                         "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "z" * 64,
                         "RUSP_HEADER_TIMEOUT_MS" => HEADER_TIMEOUT_MS.to_s, "RUSP_KEEPALIVE_TIMEOUT_MS" => "1500",
                         "RUSP_MAX_BODY_BYTES" => "65536", "RUSP_MAX_HEADER_BYTES" => "8192" },
                       [BIN, BIN], out: LOG, err: LOG, chdir: DIR)
at_exit do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
end
Timeout.timeout(15) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end

$failures = []
$cases = 0

def fail_case(kind, data, why)
  Dir.mkdir(File.join(ROOT, "tmp")) unless Dir.exist?(File.join(ROOT, "tmp"))
  Dir.mkdir(OUT_DIR) unless Dir.exist?(OUT_DIR)
  path = File.join(OUT_DIR, "case-#{$failures.size + 1}.bin")
  File.binwrite(path, data)
  $failures << "#{kind}: #{why} (#{path})"
  puts "\nFAIL #{kind}: #{why} -> #{path}"
end

# ---- HTTP -------------------------------------------------------------------

SEEDS = [
  "GET / HTTP/1.1\r\nHost: x\r\n\r\n",
  "GET /api/messages?room=a&limit=5 HTTP/1.1\r\nHost: x\r\nAccept: application/json\r\n\r\n",
  "GET /index.html HTTP/1.1\r\nHost: x\r\nIf-None-Match: \"abc\"\r\n\r\n",
  "GET /some/spa/route HTTP/1.1\r\nHost: x\r\n\r\n",
  "POST /api/users HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: 64\r\n\r\n{\"email\":\"f@example.com\",\"name\":\"f\",\"password\":\"password123\"}  ",
  "POST /api/login HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 30\r\n\r\nemail=a%40b.c&password=xxxxxx",
  "POST /api/messages HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Type: application/json\r\n\r\n5\r\n{\"a\":\r\n2\r\n1}\r\n0\r\n\r\n",
  "OPTIONS /api/messages HTTP/1.1\r\nHost: x\r\nOrigin: http://localhost:5173\r\nAccess-Control-Request-Method: POST\r\n\r\n",
  "DELETE /api/logout HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer 1|abc\r\n\r\n",
  "GET /api/me HTTP/1.0\r\n\r\n",
  "GET /up HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
  "GET / HTTP/1.1\r\nHost: x\r\n\r\nGET /api/messages HTTP/1.1\r\nHost: x\r\n\r\nGET /up HTTP/1.1\r\nHost: x\r\n\r\n",
  "PATCH /api/messages/1 HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n",
  "GET /cable HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
].map(&:b)

TOKENS = ["\r\n", "\r", "\n", "\0", " ", ":", "\t", "%", "%00", "%zz", "?", "#", "/../", "*", "chunked", "Content-Length: ",
          "Transfer-Encoding: chunked\r\n", "Content-Length: 999999999999999999999\r\n", "Connection: close\r\n",
          "\xff\xfe".b, "\xc3\x28".b, "0\r\n\r\n", "ffffffff\r\n", "-1", "HTTP/1.1", "HTTP/1.0", "HTTP/2.0", "\r\n\r\n",
          "Content-Length : 5\r\n", " chunked", "Expect: 100-continue\r\n", "Upgrade: websocket\r\n"].map(&:b)

def rand_bytes(n)
  Random.bytes(n)
end

def mutate(s)
  s = s.dup
  rand(1..4).times do
    pos = s.empty? ? 0 : rand(s.bytesize + 1)
    case rand(10)
    when 0 # flip bits
      next if s.empty?
      i = rand(s.bytesize)
      s.setbyte(i, s.getbyte(i) ^ (1 << rand(8)))
    when 1 then s = s.byteslice(0, pos) + rand_bytes(rand(1..16)) + s.byteslice(pos, s.bytesize - pos)
    when 2 then s = s.byteslice(0, pos) + s.byteslice([pos + rand(1..32), s.bytesize].min, s.bytesize).to_s
    when 3 then s = s.byteslice(0, pos) + TOKENS.sample + s.byteslice(pos, s.bytesize - pos)
    when 4 then s = s.byteslice(0, pos).to_s # truncate
    when 5 then s += SEEDS.sample # pipeline another
    when 6 then s = s.byteslice(0, pos) + ("A" * rand([1, 10, 100, 1000, 9000, 70_000].sample)).b + s.byteslice(pos, s.bytesize - pos)
    when 7 then s = s.sub("HTTP/1.1".b, ["HTTP/1.0", "HTTP/1.1 ", "HTTP/9.9", "HTP/1.1", ""].sample.b)
    when 8 then s = s.sub(/Content-Length: \d+/n, "Content-Length: #{[0, 1, 5, 100, 65_537, -3, 2**40].sample}")
    else s = rand_bytes(rand(1..200)) if rand(4) == 0
    end
  end
  s.b
end

# Splits `data` into well-formed responses. Answers an error string, or nil.
def check_responses(data, saw_close)
  off = 0
  count = 0
  while off < data.bytesize
    e = data.index("\r\n\r\n".b, off)
    return "unterminated response head: #{data.byteslice(off, 80).inspect}" if e.nil?
    head = data.byteslice(off, e - off)
    lines = head.split("\r\n".b)
    st = lines.shift.to_s
    m = st.match(/\AHTTP\/1\.1 (\d{3}) [ -~]*\z/n)
    return "bad status line #{st.inspect}" if m.nil?
    code = m[1].to_i
    h = {}
    lines.each do |l|
      return "bad header line #{l.inspect}" unless l.match?(/\A[A-Za-z0-9-]+: [^\r\n]*\z/n)
      k, v = l.split(": ", 2)
      return "duplicate #{k}" if h.key?(k.downcase) && k.downcase != "set-cookie"
      h[k.downcase] = v
    end
    off = e + 4
    count += 1
    if code == 101
      return nil # the rest is WebSocket
    elsif code == 204 || code == 304
      return "#{code} with Content-Length" if h.key?("content-length")
    else
      cl = h["content-length"]
      return "#{code} without Content-Length" if cl.nil?
      return "bad Content-Length #{cl.inspect}" unless cl.match?(/\A\d+\z/)
      n = cl.to_i
      # A HEAD answer has the length but no body: accept if the next
      # bytes start another response.
      if data.byteslice(off, 9) == "HTTP/1.1 ".b && n > 0 && data.bytesize - off != n
        next
      end
      return "body shorter than Content-Length (#{data.bytesize - off} < #{n})" if data.bytesize - off < n
      off += n
    end
    return "bytes after Connection: close" if h["connection"] == "close" && off < data.bytesize
  end
  count == 0 && !saw_close ? "no response" : nil
end

# Sends `data` in random fragments, half-closes, reads to EOF.
def http_case(data)
  s = TCPSocket.new("127.0.0.1", PORT)
  s.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
  off = 0
  while off < data.bytesize
    n = rand(4) == 0 ? rand(1..8) : data.bytesize
    begin
      s.write(data.byteslice(off, n))
    rescue Errno::EPIPE, Errno::ECONNRESET
      break
    end
    off += n
    sleep(0.001 * rand(3)) if rand(8) == 0
  end
  half = SEQUENTIAL || rand(3) != 0
  begin
    s.close_write if half
  rescue IOError, SystemCallError
    nil
  end
  got = +"".b
  t0 = Time.now
  closed = false
  limit = half ? HANG_LIMIT : (HEADER_TIMEOUT_MS / 1000.0) + 1.5 + HANG_LIMIT
  loop do
    left = limit - (Time.now - t0)
    if left <= 0
      break
    end
    if s.wait_readable(left)
      begin
        chunk = s.readpartial(65_536)
        got << chunk
      rescue EOFError, Errno::ECONNRESET
        closed = true
        break
      end
    end
  end
  s.close rescue nil
  return "hang: no EOF after #{limit.round(1)}s (got #{got.bytesize} bytes)" unless closed
  check_responses(got, closed)
end

def alive?
  r = Net::HTTP.start("127.0.0.1", PORT, open_timeout: 3, read_timeout: 5) { |h| h.get("/up") }
  r.code == "200"
rescue StandardError
  false
end

def log_problems(from)
  text = File.binread(LOG).byteslice(from, File.size(LOG)).to_s.force_encoding("UTF-8").scrub
  text.lines.select { |l| l =~ /exited \(|crashed|connection \d+: |event loop/ }
end

# ---- WebSockets ----------------------------------------------------------------

def signup
  body = JSON.generate(email: "fz#{SecureRandom.hex(4)}@example.com", name: "fz", password: "password123")
  r = Net::HTTP.start("127.0.0.1", PORT) { |h| h.post("/api/users", body, "Content-Type" => "application/json") }
  raise "signup failed: #{r.code} #{r.body}" unless r.code == "201"
  JSON.parse(r.body)["token"]
end

def ws_frame(payload, opcode: 1, fin: true, mask: true, len_override: nil)
  payload = payload.b
  f = [(fin ? 0x80 : 0) | opcode].pack("C")
  n = len_override || payload.bytesize
  mb = mask ? 0x80 : 0
  f << if n < 126 then [mb | n].pack("C")
       elsif n < 65_536 then [mb | 126, n].pack("Cn")
       else [mb | 127, n].pack("CQ>")
       end
  if mask
    k = Random.bytes(4).bytes
    f << k.pack("C*")
    f << payload.bytes.each_with_index.map { |b, i| b ^ k[i % 4] }.pack("C*")
  else
    f << payload
  end
  f
end

IDENT = JSON.generate(channel: "ChatChannel", room: "fuzz")

def ws_payload
  case rand(8)
  when 0 then JSON.generate(command: "subscribe", identifier: [IDENT, JSON.generate(channel: "Nope"), "{", "", JSON.generate(channel: "ChatChannel")].sample)
  when 1 then JSON.generate(command: "message", identifier: IDENT, data: JSON.generate(action: ["speak", "typing", "nope", "", "subscribed"].sample, body: "x" * rand(50)))
  when 2 then JSON.generate(command: "unsubscribe", identifier: IDENT)
  when 3 then Random.bytes(rand(0..300))
  when 4 then "{\"command\":" + "[" * rand(1..500)
  when 5 then JSON.generate(command: "message", identifier: IDENT, data: "{not json")
  when 6 then "\xff\xfe\xfd".b + "{}"
  else JSON.generate(command: ["subscribe", "message", "bogus", nil, 5].sample, identifier: [IDENT, nil, 7, {}].sample)
  end
end

def ws_mutated_frame
  p = ws_payload
  case rand(12)
  when 0 then ws_frame(p, opcode: [0, 3, 7, 11, 15].sample)                 # reserved / bare continuation
  when 1 then ws_frame(p, mask: false)                                      # must be masked
  when 2 then ws_frame(p, fin: false) + ws_frame("tail", opcode: 0)         # fragmented
  when 3 then ws_frame(p, len_override: [126, 65_535, 2**20 + 1, 2**62].sample).byteslice(0, rand(2..14))
  when 4 then ws_frame("", opcode: 9)                                       # ping
  when 5 then ws_frame("x" * rand(126..300), opcode: 9)                     # oversized control
  when 6 then mutate_bytes(ws_frame(p))
  when 7 then ws_frame(p, fin: false) + ws_frame(p, fin: false)             # new message mid-fragment
  when 8 then ws_frame("x" * (1024 * 1024 + 10))                            # over the 1 MiB cap
  when 9 then Random.bytes(rand(1..40))
  else ws_frame(p)
  end
end

def mutate_bytes(f)
  f = f.dup
  rand(1..3).times do
    i = rand(f.bytesize)
    f.setbyte(i, rand(256))
  end
  f
end

# Reads server frames until EOF/close or the deadline; checks framing.
def ws_read_all(s, buf, deadline)
  loop do
    while buf.bytesize >= 2
      b0 = buf.getbyte(0)
      b1 = buf.getbyte(1)
      return "masked server frame" if (b1 & 0x80) != 0
      return "server set RSV bits" if (b0 & 0x70) != 0
      op = b0 & 0x0f
      return "server sent opcode #{op}" unless [1, 2, 8, 9, 10].include?(op)
      len = b1 & 0x7f
      hdr = 2
      if len == 126
        break if buf.bytesize < 4
        len = buf.byteslice(2, 2).unpack1("n")
        hdr = 4
      elsif len == 127
        break if buf.bytesize < 10
        len = buf.byteslice(2, 8).unpack1("Q>")
        hdr = 10
      end
      break if buf.bytesize < hdr + len
      payload = buf.byteslice(hdr, len)
      buf.replace(buf.byteslice(hdr + len, buf.bytesize - hdr - len))
      return :closed if op == 8
      if op == 1
        begin
          JSON.parse(payload.force_encoding("UTF-8"))
        rescue JSON::ParserError
          return "server sent non-JSON text #{payload.byteslice(0, 60).inspect}"
        end
      end
      return :pong if op == 10 && payload == "probe".b
    end
    left = deadline - Time.now
    return :timeout if left <= 0
    return :timeout unless s.wait_readable(left)
    begin
      buf << s.readpartial(65_536)
    rescue EOFError, Errno::ECONNRESET
      return :closed
    end
  end
end

def ws_case(token)
  s = TCPSocket.new("127.0.0.1", PORT)
  key = Base64.strict_encode64(Random.bytes(16))
  s.write("GET /cable?token=#{URI.encode_www_form_component(token)} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\n" \
          "Connection: Upgrade\r\nSec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\n" \
          "Sec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n")
  buf = +"".b
  Timeout.timeout(5) { buf << s.readpartial(4096) until buf.include?("\r\n\r\n".b) }
  head, rest = buf.split("\r\n\r\n".b, 2)
  return ["handshake failed: #{head.inspect}", ""] unless head.start_with?("HTTP/1.1 101".b)
  buf = rest.to_s.b
  sent = +"".b
  rand(1..6).times do
    f = ws_mutated_frame
    sent << f
    off = 0
    while off < f.bytesize
      n = rand(3) == 0 ? rand(1..64) : f.bytesize
      begin
        s.write(f.byteslice(off, n))
      rescue Errno::EPIPE, Errno::ECONNRESET, IOError
        return [nil, sent]
      end
      off += n
    end
  end
  # Liveness probe: a ping must get its pong, or the server must have
  # closed the connection (a protocol error), within the deadline.
  probe = ws_frame("probe", opcode: 9)
  sent << probe
  begin
    s.write(probe)
  rescue Errno::EPIPE, Errno::ECONNRESET, IOError
    return [nil, sent]
  end
  r = ws_read_all(s, buf, Time.now + HANG_LIMIT)
  if r == :timeout
    # A frame that declared more bytes than were sent legitimately leaves
    # the server waiting (and the probe inside its payload). Then the
    # server must at least notice our FIN and close.
    begin
      s.close_write
    rescue IOError, SystemCallError
      nil
    end
    r = ws_read_all(s, buf, Time.now + 3)
    r = :closed if r == :pong
  end
  s.close rescue nil
  return ["hang: no pong, and no close after our FIN", sent] if r == :timeout
  return [r, sent] if r.is_a?(String)
  [nil, sent]
rescue Timeout::Error
  ["handshake timed out", sent.to_s]
ensure
  s&.close rescue nil
end

# ---- main ------------------------------------------------------------------------

if REPLAY
  why = http_case(File.binread(REPLAY))
  puts why ? "FAIL: #{why}" : "ok"
  exit(why ? 1 : 0)
end

puts "fuzzing #{BIN} (seed #{SEED}): #{HTTP_CASES} HTTP cases, #{WS_CASES} WebSocket sessions"
log_from = File.size(LOG)
t0 = Time.now
threads = THREADS
queue = Queue.new
HTTP_CASES.times do |i|
  base = SEEDS[i % SEEDS.size]
  queue << (i < SEEDS.size ? base : mutate(rand(5) == 0 ? SEEDS.sample + SEEDS.sample : base))
end
lock = Mutex.new
workers = Array.new(threads) do
  Thread.new do
    while (data = (queue.pop(true) rescue nil))
      mark = File.size(LOG)
      why = begin
        http_case(data)
      rescue Errno::ECONNREFUSED => e
        "server refused connections: #{e.message}"
      end
      if SEQUENTIAL && why.nil?
        sleep 0.03
        logged = log_problems(mark)
        why = "server logged: #{logged.first.to_s.strip}" unless logged.empty?
      end
      lock.synchronize do
        $cases += 1
        fail_case("http", data, why) if why
        print "." if ($cases % 50).zero?
      end
    end
  end
end
workers.each(&:join)
puts "\nHTTP: #{$cases} cases in #{(Time.now - t0).round(1)}s"
fail_case("liveness", "".b, "server not answering GET /up after the HTTP fuzz") unless alive?

t1 = Time.now
token = signup
ws_done = 0
WS_CASES.times do
  mark = File.size(LOG)
  why, sent = ws_case(token)
  ws_done += 1
  fail_case("ws", sent.to_s.b, why) if why
  # Sessions run one at a time, so a new exception line is this one's.
  sleep 0.1
  logged = log_problems(mark)
  fail_case("ws", sent.to_s.b, "server logged: #{logged.first.to_s.strip}") unless logged.empty?
  print "." if (ws_done % 25).zero?
end
puts "\nWebSocket: #{ws_done} sessions in #{(Time.now - t1).round(1)}s"
fail_case("liveness", "".b, "server not answering GET /up after the WebSocket fuzz") unless alive?

problems = log_problems(log_from)
problems.first(20).each { |l| puts "server log: #{l}" }
$failures << "#{problems.size} crash/exception line(s) in the server log" unless problems.empty?

if $failures.empty?
  puts "fuzz: OK (seed #{SEED})"
  exit 0
else
  puts "fuzz: #{$failures.size} failure(s) (seed #{SEED}; rerun with FUZZ_SEED=#{SEED})"
  $failures.first(30).each { |f| puts "  - #{f}" }
  exit 1
end
