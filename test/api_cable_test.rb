# Black-box tests for API mode and WebSockets, against the generated
# examples/chat app: token auth, CORS, rate limits, SPA fallback, JSON
# errors, and actioncable-v1-json WebSockets with broadcasts that cross
# worker processes.
#
#   ruby test/api_cable_test.rb examples/chat/bin/chat
require "minitest/autorun"
require "net/http"
require "time"
require "json"
require "socket"
require "securerandom"
require "base64"
require "digest"
require "tmpdir"
require "timeout"

BIN = File.expand_path(ARGV.shift || "examples/chat/bin/chat")
PORT = (ENV["RUSP_TEST_PORT"] || (7700 + rand(200))).to_i
DIR = Dir.mktmpdir("rusp-chat")
LOG = File.join(DIR, "server.log")
# RUSP_WORKER_SOCKETS=2: a worker with two WebSockets is full and the next
# one accepts (elastic workers would otherwise put every socket of this
# light load on one worker), so sockets do spread over the four workers.
MASTER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "4", "RUSP_WORKER_SOCKETS" => "2",
                         "DATABASE_PATH" => File.join(DIR, "chat.sqlite3"),
                         "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "y" * 64 },
                       [BIN, BIN], out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(10) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
end

def req(verb, path, body: nil, headers: {})
  r = Net::HTTP.const_get(verb.capitalize).new(path)
  headers.each { |k, v| r[k] = v }
  if body
    r["Content-Type"] = "application/json"
    r.body = JSON.generate(body)
  end
  Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
end

def signup(name = "u#{SecureRandom.hex(3)}")
  r = req("Post", "/api/users", body: { email: "#{name}@example.com", name: name, password: "password123" })
  raise "signup failed: #{r.code} #{r.body}" unless r.code == "201"
  JSON.parse(r.body)["token"]
end

# A minimal RFC 6455 client speaking the actioncable-v1-json subprotocol.
class WSClient
  attr_reader :sock

  def initialize(path, port = PORT)
    @sock = TCPSocket.new("127.0.0.1", port)
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    @sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json, actioncable-unsupported\r\n\r\n")
    @status = @sock.gets("\r\n")
    @headers = {}
    while (l = @sock.gets("\r\n")) && l != "\r\n"
      k, v = l.chomp.split(": ", 2)
      @headers[k.downcase] = v
    end
    @expected_accept = Base64.strict_encode64(Digest::SHA1.digest(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
    @buf = +"".b
  end

  def status;   @status.to_s.split(" ")[1].to_i; end
  def headers;  @headers; end
  def accept_ok?; @headers["sec-websocket-accept"] == @expected_accept; end

  def send_frame(text, opcode: 1, fin: true)
    payload = text.b
    mask = SecureRandom.random_bytes(4).bytes
    f = [(fin ? 0x80 : 0) | opcode].pack("C")
    n = payload.bytesize
    f << if n < 126 then [0x80 | n].pack("C")
         elsif n < 65_536 then [0x80 | 126, n].pack("Cn")
         else [0x80 | 127, n].pack("CQ>")
         end
    f << mask.pack("C*")
    f << payload.bytes.each_with_index.map { |b, i| b ^ mask[i % 4] }.pack("C*")
    @sock.write(f)
  end

  def json(obj)
    send_frame(JSON.generate(obj))
  end

  # Next frame as [opcode, payload]; nil on timeout/EOF.
  def read_frame(timeout = 3)
    Timeout.timeout(timeout) do
      need = lambda do |n|
        while @buf.bytesize < n
          chunk = @sock.readpartial(65_536)
          @buf << chunk.b
        end
      end
      need.call(2)
      b0, b1 = @buf.byteslice(0, 2).bytes
      len = b1 & 0x7f
      hdr = 2
      if len == 126
        need.call(4)
        len = @buf.byteslice(2, 2).unpack1("n")
        hdr = 4
      elsif len == 127
        need.call(10)
        len = @buf.byteslice(2, 8).unpack1("Q>")
        hdr = 10
      end
      need.call(hdr + len)
      payload = @buf.byteslice(hdr, len)
      @buf = @buf.byteslice(hdr + len, @buf.bytesize - hdr - len) || +"".b
      [b0 & 0x0f, payload]
    end
  rescue Timeout::Error, EOFError, Errno::ECONNRESET
    nil
  end

  # Next cable message that is not a ping.
  def message(timeout = 3)
    deadline = Time.now + timeout
    while Time.now < deadline
      f = read_frame(deadline - Time.now)
      return nil if f.nil?
      return { "_close" => true } if f[0] == 8
      next unless f[0] == 1
      m = JSON.parse(f[1])
      next if m["type"] == "ping"
      return m
    end
    nil
  end

  def subscribe(identifier)
    json(command: "subscribe", identifier: identifier)
    message
  end

  def close
    @sock.close
  rescue IOError
    nil
  end
end

class ApiTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent! # the login rate limit is shared, by design
  def test_signup_login_me_logout
    name = "ada#{SecureRandom.hex(2)}"
    t = signup(name)
    assert_match(/\A\d+\|[0-9a-f]{48}\z/, t)
    r = req("Get", "/api/me", headers: { "Authorization" => "Bearer #{t}" })
    assert_equal "200", r.code
    me = JSON.parse(r.body)
    assert_equal name, me["name"]
    refute me.key?("password_digest"), "digests never leak into JSON"
    login = req("Post", "/api/login", body: { email: "#{name}@example.com", password: "password123" })
    assert_equal "201", login.code
    t2 = JSON.parse(login.body)["token"]
    assert_equal "204", req("Delete", "/api/logout", headers: { "Authorization" => "Bearer #{t2}" }).code
    assert_equal "401", req("Get", "/api/me", headers: { "Authorization" => "Bearer #{t2}" }).code
    assert_equal "200", req("Get", "/api/me", headers: { "Authorization" => "Bearer #{t}" }).code
  end

  def test_bad_credentials_and_tokens
    assert_equal "401", req("Post", "/api/login", body: { email: "nobody@example.com", password: "x" }).code
    assert_equal "401", req("Get", "/api/me").code
    assert_equal "401", req("Get", "/api/me", headers: { "Authorization" => "Bearer 1|forged" }).code
    r = req("Get", "/api/me", headers: { "Authorization" => "Bearer nonsense" })
    assert_equal "401", r.code
    assert_equal "Bearer", r["www-authenticate"]
    assert_equal "Unauthenticated.", JSON.parse(r.body)["error"]
  end

  def test_validation_errors_are_json
    r = req("Post", "/api/users", body: { email: "not-an-email", name: "x", password: "password123" })
    assert_equal "422", r.code
    assert_includes JSON.parse(r.body)["errors"].keys, "email"
  end

  def test_messages_rest_api
    t = signup
    room = "rest-#{SecureRandom.hex(3)}"
    r = req("Post", "/api/messages", body: { message: { room: room, body: "hello" } }, headers: { "Authorization" => "Bearer #{t}" })
    assert_equal "201", r.code
    r = req("Post", "/api/messages", body: { message: { room: room, body: "héllo wörld ✓" } }, headers: { "Authorization" => "Bearer #{t}" })
    assert_equal "201", r.code
    list = JSON.parse(req("Get", "/api/messages?room=#{room}", headers: { "Authorization" => "Bearer #{t}" }).body)
    assert_equal ["hello", "héllo wörld ✓"], list.map { |m| m["body"] }
    assert_equal "401", req("Get", "/api/messages?room=#{room}").code
  end

  def test_errors_are_json_in_api_mode
    r = req("Get", "/api/does-not-exist", headers: { "Accept" => "application/json" })
    assert_equal "404", r.code
    assert_equal({ "error" => "Not Found", "status" => 404 }, JSON.parse(r.body))
  end

  def test_spa_fallback_serves_index_html
    r = req("Get", "/rooms/lobby/settings", headers: { "Accept" => "text/html" })
    assert_equal "200", r.code
    assert_match "<title>Rusp chat</title>", r.body
    assert_equal "200", req("Get", "/").code
  end

  def test_cors_preflight_and_headers
    r = req("Options", "/api/messages", headers: { "Origin" => "http://localhost:5173", "Access-Control-Request-Method" => "POST",
                                                     "Access-Control-Request-Headers" => "authorization,content-type" })
    assert_equal "204", r.code
    assert_equal "http://localhost:5173", r["access-control-allow-origin"]
    assert_match "POST", r["access-control-allow-methods"]
    assert_match "Authorization", r["access-control-allow-headers"]
    assert_equal "true", r["access-control-allow-credentials"]
    r = req("Get", "/api/me", headers: { "Origin" => "http://localhost:5173" })
    assert_equal "http://localhost:5173", r["access-control-allow-origin"]
    r = req("Get", "/api/me", headers: { "Origin" => "https://evil.example" })
    assert_nil r["access-control-allow-origin"]
  end

  def test_zz_rate_limit_is_global_across_workers
    # 10 logins per minute per IP: fresh connections land on different
    # worker processes, and the shared-memory counter still stops the 11th.
    # The windows are fixed minutes (Time.now.to_i / 60, as rate_limit
    # counts them): a burst that straddles a boundary is two windows. So
    # start right after one, and count each answer in the window of its
    # Date header (the server's clock, same second as its count): on a
    # loaded machine the 14 requests may still take longer than a minute.
    # A loaded machine can spread the 15 answers over a boundary so that no
    # window sees 11; then the burst is tried again in the next fresh window.
    by_window = nil
    3.times do
      sleep(60.5 - Time.now.to_f % 60) if by_window || Time.now.to_f % 60 > 10
      answers = 15.times.map do
        r = req("Post", "/api/login", body: { email: "rl@example.com", password: "x" })
        [Time.httpdate(r["date"]).to_i / 60, r]
      end
      by_window = answers.group_by(&:first)
      break if by_window.values.any? { |rs| rs.size > 10 }
    end
    by_window.each do |w, rs|
      codes = rs.map { |_, r| r.code }
      assert codes.count("401") <= 10, "at most 10 attempts got through in window #{w}: #{codes.inspect}"
      next if codes.size <= 10
      assert_equal 10, codes.count("401"), "the first 10 of window #{w} pass: #{codes.inspect}"
      assert_equal codes.size - 10, codes.count("429"), "the rest of window #{w} is refused: #{codes.inspect}"
      rs.each { |_, r| assert r["retry-after"].to_i.between?(1, 60) if r.code == "429" }
    end
    assert by_window.values.any? { |rs| rs.size > 10 }, "15 requests within a minute of a boundary: one window saw 11"
  end
end

class CableTest < Minitest::Test
  def ident(room) = JSON.generate(channel: "ChatChannel", room: room)

  def test_handshake_and_welcome
    ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    assert_equal 101, ws.status
    assert ws.accept_ok?, "Sec-WebSocket-Accept per RFC 6455"
    assert_equal "actioncable-v1-json", ws.headers["sec-websocket-protocol"]
    assert_equal({ "type" => "welcome" }, ws.message)
    ws.close
  end

  def test_unauthorized_connection_is_rejected
    ws = WSClient.new("/cable?token=1%7Cforged")
    assert_equal 101, ws.status
    m = ws.message
    assert_equal "disconnect", m["type"]
    assert_equal "unauthorized", m["reason"]
    ws.close
  end

  def test_subscribe_confirm_and_reject
    ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    ws.message
    assert_equal "confirm_subscription", ws.subscribe(ident("lobby"))["type"]
    assert_equal "reject_subscription", ws.subscribe(JSON.generate(channel: "NoSuchChannel"))["type"]
    assert_equal "reject_subscription", ws.subscribe(JSON.generate(channel: "Object"))["type"]
    assert_equal "reject_subscription", ws.subscribe(JSON.generate(channel: "ChatChannel", room: ""))["type"]
    ws.close
  end

  # 8 sockets spread over the 4 workers; a message spoken on one reaches
  # all of them, so it crossed processes through the supervisor's hub.
  def test_broadcast_reaches_every_worker
    room = "x-#{SecureRandom.hex(3)}"
    clients = 8.times.map do
      ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
      ws.message
      assert_equal "confirm_subscription", ws.subscribe(ident(room))["type"]
      ws
    end
    clients[0].json(command: "message", identifier: ident(room), data: JSON.generate(action: "speak", body: "hi all ✓"))
    clients.each do |ws|
      m = ws.message
      refute_nil m, "every subscriber gets the broadcast"
      assert_equal "hi all ✓", m.dig("message", "message", "body")
      assert_equal ident(room), m["identifier"]
    end
    clients.each(&:close)
  end

  # A subscriber that stops reading while broadcasts pile up: the frames
  # wait in its queue (shared with the other sockets, not copied) and all
  # arrive, in order, once it reads again.
  def test_slow_subscriber_gets_every_broadcast_in_order
    room = "slow-#{SecureRandom.hex(3)}"
    reader = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    reader.sock.setsockopt(Socket::SOL_SOCKET, Socket::SO_RCVBUF, 4096)
    reader.message
    assert_equal "confirm_subscription", reader.subscribe(ident(room))["type"]
    writer = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    writer.message
    assert_equal "confirm_subscription", writer.subscribe(ident(room))["type"]
    pad = "x" * 600
    n = 400
    n.times { |i| writer.json(command: "message", identifier: ident(room), data: JSON.generate(action: "speak", body: "m#{i} #{pad}")) }
    sleep 1 # (the reader has read nothing meanwhile: its socket is full)
    got = []
    while got.size < n
      m = reader.message(10)
      break if m.nil?
      body = m.dig("message", "message", "body").to_s
      got << body[/\Am(\d+) /, 1].to_i if body.start_with?("m")
    end
    assert_equal (0...n).to_a, got, "every broadcast, in order"
    reader.close
    writer.close
  end

  def test_rest_post_is_pushed_to_websockets
    t = signup
    room = "push-#{SecureRandom.hex(3)}"
    ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(t)}")
    ws.message
    ws.subscribe(ident(room))
    req("Post", "/api/messages", body: { message: { room: room, body: "from REST" } }, headers: { "Authorization" => "Bearer #{t}" })
    assert_equal "from REST", ws.message.dig("message", "message", "body")
    ws.close
  end

  def test_fragmented_and_large_messages
    ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    ws.message
    room = "frag-#{SecureRandom.hex(3)}"
    ws.subscribe(ident(room))
    msg = JSON.generate(command: "message", identifier: ident(room), data: JSON.generate(action: "speak", body: "y" * 1500))
    ws.send_frame(msg[0, 100], opcode: 1, fin: false)
    ws.send_frame(msg[100, 100], opcode: 0, fin: false)
    ws.send_frame(msg[200..], opcode: 0, fin: true)
    assert_equal 1500, ws.message.dig("message", "message", "body").size
    ws.close
  end

  def test_ping_pong_and_heartbeat
    ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    ws.message
    ws.send_frame("abc", opcode: 9)
    f = ws.read_frame
    assert_equal [10, "abc"], f, "ping answered with pong"
    deadline = Time.now + 5
    got_ping = false
    while Time.now < deadline
      f = ws.read_frame(5)
      break if f.nil?
      if f[0] == 1 && JSON.parse(f[1])["type"] == "ping"
        got_ping = true
        break
      end
    end
    assert got_ping, "Action Cable heartbeat every 3s"
    ws.close
  end

  def test_oversized_message_closes_with_1009
    ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    ws.message
    begin
      ws.send_frame("z" * (1024 * 1024 + 10))
    rescue Errno::EPIPE, Errno::ECONNRESET
      nil # the server hung up as soon as it saw the length: also correct
    end
    f = nil
    5.times do
      f = ws.read_frame
      break if f.nil? || f[0] == 8
    end
    assert(f.nil? || (f[0] == 8 && f[1].unpack1("n") == 1009), "closed with 1009 (or reset): #{f.inspect}")
    ws.close
  end

  def test_unmasked_frame_is_a_protocol_error
    ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
    ws.message
    ws.sock.write([0x81, 2].pack("CC") + "hi")
    f = ws.read_frame
    assert_equal 8, f[0]
    assert_equal 1002, f[1].unpack1("n")
    ws.close
  end

  # Thousands of clients connecting at once to a server as shipped (four
  # workers, sockets placed over them at the upgrade: most are passed to
  # another worker over SCM_RIGHTS): every one gets its 101, its welcome
  # and its confirmation, and none is reset or closed. A passed socket
  # closed by its sender while still in flight was sometimes reset after
  # its welcome (2-3 in 12,000).
  def test_many_clients_connect_and_subscribe_without_a_reset
    port = PORT + 1
    log = File.join(DIR, "placement.log")
    pid = Process.spawn({ "PORT" => port.to_s, "RUSP_WORKERS" => "4",
                          "DATABASE_PATH" => File.join(DIR, "chat.sqlite3"),
                          "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "y" * 64 },
                        [BIN, BIN], out: log, err: log, chdir: DIR)
    begin
      Timeout.timeout(10) do
        begin
          TCPSocket.new("127.0.0.1", port).close
        rescue Errno::ECONNREFUSED
          sleep 0.05
          retry
        end
      end
      path = "/cable?token=#{URI.encode_www_form_component(signup)}"
      room = ident("crowd-#{SecureRandom.hex(3)}")
      n = (ENV["RUSP_CROWD"] || "6000").to_i
      threads = 16
      failures = Queue.new
      done = Queue.new
      workers = threads.times.map do |t|
        Thread.new do
          (n / threads).times do |i|
            ws = nil
            begin
              ws = WSClient.new(path, port)
              w = ws.status == 101 ? ws.message(10) : nil
              c = w && w["type"] == "welcome" ? ws.subscribe(room) : nil
              if c.nil? || c["type"] != "confirm_subscription"
                failures << "client #{t}/#{i}: status #{ws.status}, welcome #{w.inspect}, subscribe #{c.inspect}"
              else
                done << 1
              end
            rescue SystemCallError, IOError => e
              failures << "client #{t}/#{i}: #{e.class}: #{e.message}"
            ensure
              ws&.close
            end
          end
        end
      end
      workers.each(&:join)
      list = []
      list << failures.pop until failures.empty?
      assert_empty list.first(5), "#{list.size} of #{n} clients failed (resets or abnormal closes)"
      assert_equal n / threads * threads, done.size
    ensure
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
  end

  def test_zz_broadcasts_survive_a_killed_worker
    room = "k-#{SecureRandom.hex(3)}"
    pids = `pgrep -P #{MASTER}`.split.map(&:to_i)
    Process.kill("KILL", pids.first)
    sleep 0.5
    clients = 6.times.map do
      ws = WSClient.new("/cable?token=#{URI.encode_www_form_component(signup)}")
      ws.message
      ws.subscribe(ident(room))
      ws
    end
    clients.last.json(command: "message", identifier: ident(room), data: JSON.generate(action: "speak", body: "still here"))
    clients.each { |ws| assert_equal "still here", ws.message.dig("message", "message", "body") }
    clients.each(&:close)
  end
end


