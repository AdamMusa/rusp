# TLS terminated by the server (lib/rusp/server/tls_server.rb): a
# single-file app built with RUSP_TLS=1 and started with RUSP_TLS_CERT /
# RUSP_TLS_KEY, against CRuby's OpenSSL as the client:
#
# - TLS 1.3 and 1.2 handshakes, ALPN http/1.1, request.ssl? true;
# - keep-alive, pipelined requests, a 300 KB response (partial writes) and
#   a 200 KB request body (reads of many records);
# - two workers (the master loads the certificate before forking);
# - no TLS connection is shared with another worker (it has no session
#   for it): with sharing forced on and a worker stopped, its connections
#   wait for it and every request is answered once, by its owner;
# - JSON request logs formatted in C (the app is built with
#   RUSP_LOG_FORMAT=json too, rusp/support/log_json);
# - refusals at boot (exit status 78): a missing certificate file, a key
#   that is not the certificate's, no OpenSSL library to load (the message
#   names the package to install);
# - WebSockets over it (wss://): a cable subscription, a broadcast, an
#   echo, a reply large enough to fill the socket (frames are written on
#   the C side, lib/rusp/cable/sockets.rb, through OpenSSL);
# - a build without RUSP_TLS carries none of it (the core files stay as
#   they are).
#
#   ruby test/tls_server_feature_test.rb
require "minitest/autorun"
require "openssl"
require "socket"
require "timeout"
require "fileutils"
require "open3"
require "json"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
BASE = (ENV["RUSP_TEST_PORT"] || (7700 + rand(100))).to_i
WORK = File.join(ROOT, "tmp", "tls-server-test")
APP_DIR = File.join(ROOT, "tmp", "tls-server-app")
BIN = File.join(ROOT, "build", "tls_server_app")
PLAIN_BIN = File.join(ROOT, "build", "tls_server_plain")
FileUtils.mkdir_p(WORK)
FileUtils.mkdir_p(APP_DIR)

APP = <<~RUBY
  require_relative "../../lib/rusp"

  class ApplicationController < Rusp::Controller
  end

  class PagesController < ApplicationController
    skip_forgery_protection

    def hello
      render plain: "hello ssl=\#{request.ssl?} \#{request.protocol}"
    end

    def big
      render plain: "x" * 300_000
    end

    def echo
      render plain: request.body.bytesize.to_s
    end

    def pid
      render plain: Rusp::Native.rusp_getpid.to_s
    end
  end

  class TalkChannel < Rusp::Channel
    def subscribed
      stream_from "talk"
    end

    def echo(data)
      transmit(data)
    end

    def shout(data)
      Rusp.broadcast("talk", data)
    end

    def rusp_perform_action(action, data)
      case action
      when "echo" then echo(Rusp::CableData.wrap(data))
      when "shout" then shout(Rusp::CableData.wrap(data))
      else super(action, data)
      end
    end
  end

  Rusp.channels do |name|
    case name
    when "TalkChannel" then TalkChannel.new
    end
  end

  Rusp.routes do
    root "pages#hello"
    get "/big", to: "pages#big"
    post "/echo", to: "pages#echo"
    get "/pid", to: "pages#pid"
    cable "/cable"
  end

  Rusp.run
RUBY

def build(env, out)
  File.write(File.join(APP_DIR, "app.rb"), APP)
  return if File.exist?(out) && File.mtime(out) > File.mtime(File.join(ROOT, "lib/rusp/server/tls_server.rb")) &&
            File.mtime(out) > File.mtime(File.join(ROOT, "lib/rusp/server/native.rb")) &&
            File.mtime(out) > File.mtime(File.join(ROOT, "lib/rusp/cable/sockets.rb")) && File.mtime(out) > File.mtime(__FILE__)
  out_s, st = Open3.capture2e(env, RUSP, "build", File.join(APP_DIR, "app.rb"), "-o", out, chdir: ROOT)
  raise "rusp build failed:\n#{out_s}" unless st.success?
end

module Certs
  KEY = OpenSSL::PKey::EC.generate("prime256v1")
  OTHER_KEY = OpenSSL::PKey::EC.generate("prime256v1")

  def self.cert
    c = OpenSSL::X509::Certificate.new
    c.version = 2
    c.serial = 1
    c.subject = c.issuer = OpenSSL::X509::Name.parse("/CN=localhost")
    c.public_key = KEY
    c.not_before = Time.now - 60
    c.not_after = Time.now + 86_400
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = ef.issuer_certificate = c
    c.add_extension(ef.create_extension("subjectAltName", "DNS:localhost,IP:127.0.0.1", false))
    c.sign(KEY, OpenSSL::Digest.new("SHA256"))
    c
  end

  CERT = File.join(WORK, "cert.pem")
  KEYF = File.join(WORK, "key.pem")
  OTHER = File.join(WORK, "other.pem")
  File.write(CERT, cert.to_pem)
  File.write(KEYF, KEY.to_pem)
  File.write(OTHER, OTHER_KEY.to_pem)
end

class TLSServerTest < Minitest::Test
  @@built = false

  def setup
    unless @@built
      build({ "RUSP_TLS" => "1", "RUSP_LOG_FORMAT" => "json" }, BIN)
      @@built = true
    end
    @pids = []
  end

  def teardown
    @pids.each do |pid|
      Process.kill("TERM", pid) rescue nil
      Timeout.timeout(15) { Process.wait(pid) } rescue nil
    end
  end

  def start(port, env = {}, bin: BIN)
    log = File.join(WORK, "server-#{port}.log")
    base = { "PORT" => port.to_s, "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64, "RUSP_WORKERS" => "1",
             "RUSP_TLS_CERT" => Certs::CERT, "RUSP_TLS_KEY" => Certs::KEYF }
    pid = Process.spawn(base.merge(env), [bin, bin], out: log, err: log)
    @pids << pid
    Timeout.timeout(20) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        raise "the server exited:\n#{File.read(log)}" if Process.waitpid(pid, Process::WNOHANG)
        sleep 0.05
        retry
      end
    end
    [pid, log]
  end

  def tls(port, version: nil)
    ctx = OpenSSL::SSL::SSLContext.new
    ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
    ctx.cert_store = OpenSSL::X509::Store.new.tap { |st| st.add_file(Certs::CERT) }
    ctx.alpn_protocols = ["h2", "http/1.1"]
    if version
      ctx.min_version = version
      ctx.max_version = version
    end
    s = OpenSSL::SSL::SSLSocket.new(TCPSocket.new("127.0.0.1", port), ctx)
    s.hostname = "localhost"
    s.sync_close = true
    s.connect
    s.post_connection_check("localhost")
    s
  end

  # One response: [status, headers, body].
  def read_response(s)
    status = s.gets("\r\n").to_s.split(" ")[1].to_i
    h = {}
    while (line = s.gets("\r\n")) && line != "\r\n"
      k, v = line.chomp.split(": ", 2)
      h[k.downcase] = v
    end
    body = s.read(h["content-length"].to_i).to_s
    [status, h, body]
  end

  def get(s, path)
    s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\n\r\n")
    read_response(s)
  end

  def test_tls_13_keep_alive_pipelining_and_large_bodies
    port = BASE
    start(port)
    s = tls(port)
    assert_equal "TLSv1.3", s.ssl_version
    assert_equal "http/1.1", s.alpn_protocol
    st, _, body = get(s, "/")
    assert_equal 200, st
    assert_equal "hello ssl=true https://", body
    # pipelined, on the same connection
    s.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n" * 5)
    5.times { assert_equal "hello ssl=true https://", read_response(s)[2] }
    # a response of many records, read slowly (the server meets a full socket)
    s.write("GET /big HTTP/1.1\r\nHost: localhost\r\n\r\n")
    sleep 0.3
    st, _, body = read_response(s)
    assert_equal 200, st
    assert_equal 300_000, body.bytesize
    # a request body of many records
    payload = "y" * 200_000
    s.write("POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain\r\nContent-Length: #{payload.bytesize}\r\n\r\n#{payload}")
    assert_equal "200000", read_response(s)[2]
    s.close
  end

  # JSON request logs formatted in C (the build asked for them:
  # RUSP_LOG_FORMAT=json): every line of a pipelined burst, in order, valid
  # JSON with the fields of the Ruby lines, malformed UTF-8 as U+FFFD.
  # A cable socket over TLS (wss://): the upgrade, then masked text frames.
  def wss(port)
    s = tls(port)
    s.write("GET /cable HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
            "Sec-WebSocket-Key: #{[Random.bytes(16)].pack("m0")}\r\nSec-WebSocket-Version: 13\r\n\r\n")
    head = +""
    Timeout.timeout(10) { head << s.readpartial(1) until head.end_with?("\r\n\r\n") }
    assert_match(/\AHTTP\/1\.1 101/, head)
    [s, +""]
  end

  def ws_send(s, h)
    p = JSON.generate(h).b
    mask = Random.bytes(4)
    n = p.bytesize
    head = [0x81].pack("C") + (n < 126 ? [0x80 | n].pack("C") : (n < 65_536 ? [0x80 | 126, n].pack("Cn") : [0x80 | 127, 0, n].pack("CNN")))
    s.write(head + mask + p.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*"))
  end

  # The next text frame that is not a ping, parsed (nil after 10 s).
  def ws_read(sock)
    s, buf = sock
    deadline = Time.now + 10
    loop do
      if buf.bytesize >= 2
        n = buf.getbyte(1) & 0x7f
        h = 2
        if n == 126
          n = buf.bytesize >= 4 ? buf.byteslice(2, 2).unpack1("n") : 1 << 40
          h = 4
        elsif n == 127
          n = buf.bytesize >= 10 ? buf.byteslice(2, 8).unpack1("Q>") : 1 << 40
          h = 10
        end
        if buf.bytesize >= h + n
          op = buf.getbyte(0) & 0x0f
          payload = buf.byteslice(h, n)
          buf.replace(buf.byteslice(h + n, buf.bytesize - h - n).to_s)
          next unless op == 1
          j = JSON.parse(payload)
          next if j["type"] == "ping" || j["type"] == "welcome"
          return j
        end
      end
      left = deadline - Time.now
      return nil if left <= 0
      begin
        buf << s.read_nonblock(65_536)
      rescue IO::WaitReadable
        IO.select([s], nil, nil, left)
      end
    end
  end

  def test_websockets_over_tls
    port = BASE + 6
    start(port)
    ident = JSON.generate(channel: "TalkChannel")
    a = wss(port)
    b = wss(port)
    [a, b].each do |w|
      ws_send(w[0], command: "subscribe", identifier: ident)
      assert_equal "confirm_subscription", ws_read(w)["type"]
    end
    # a broadcast reaches both sockets
    ws_send(a[0], command: "message", identifier: ident, data: JSON.generate(action: "shout", text: "to all"))
    [a, b].each { |w| assert_equal "to all", ws_read(w)["message"]["text"] }
    # an echo, to the sender only
    ws_send(b[0], command: "message", identifier: ident, data: JSON.generate(action: "echo", text: "back"))
    assert_equal "back", ws_read(b)["message"]["text"]
    # replies larger than the socket takes at once, read slowly: written
    # in many records, the rest after the socket drains
    long = "z" * 60_000
    5.times { ws_send(a[0], command: "message", identifier: ident, data: JSON.generate(action: "echo", text: long)) }
    sleep 0.3
    5.times { assert_equal long, ws_read(a)["message"]["text"] }
    # still in step: one more round trip
    ws_send(a[0], command: "message", identifier: ident, data: JSON.generate(action: "echo", text: "after"))
    assert_equal "after", ws_read(a)["message"]["text"]
    [a, b].each { |w| w[0].close }
    # the sockets' descriptors are closed with their sessions: a new
    # connection (which may get one of their numbers) works
    s = tls(port)
    assert_equal "hello ssl=true https://", get(s, "/")[2]
    s.close
  end

  def test_json_request_log_in_c
    port = BASE + 4
    _, log = start(port, { "RUSP_LOG" => "1", "RUSP_LOG_FORMAT" => "json" })
    s = tls(port)
    ua = "q\"uote \\ back\ttab caf\u00e9 bad\xff".b
    s.write((1..30).map { |i| "GET /?n=#{i} HTTP/1.1\r\nHost: localhost\r\nUser-Agent: ".b + ua + "\r\nX-Request-Id: c-#{i}\r\n\r\n".b }.join)
    30.times { assert_equal 200, read_response(s)[0] }
    s.close
    rows = []
    Timeout.timeout(5) { sleep 0.05 until (rows = File.readlines(log, encoding: "UTF-8").select { |l| l.include?("\"c-") }).size == 30 }
    rows = rows.map { |l| JSON.parse(l) }
    assert_equal (1..30).map { |i| "c-#{i}" }, rows.map { |r| r["request_id"] }
    r = rows[0]
    assert_equal %w[time level pid request_id method path status duration_ms query user_agent], r.keys
    assert_equal "q\"uote \\ back\ttab caf\u00e9 bad\ufffd", r["user_agent"]
    assert_equal ["GET", "/", 200, "n=1"], [r["method"], r["path"], r["status"], r["query"]]
    assert_match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/, r["time"])
    assert_kind_of Integer, r["duration_ms"]
  end

  def test_tls_12_and_two_workers
    port = BASE + 1
    start(port, { "RUSP_WORKERS" => "2" })
    10.times do
      s = tls(port, version: OpenSSL::SSL::TLS1_2_VERSION)
      assert_equal "TLSv1.2", s.ssl_version
      assert_equal "hello ssl=true https://", get(s, "/")[2]
      s.close
    end
    20.times { s = tls(port); assert_equal 200, get(s, "/")[0]; s.close }
  end

  # Shared connections (server.rb) would let another worker read a
  # stopped worker's connection: without its TLS session it read records
  # as plain bytes and closed the connection, and the client's requests
  # failed. Sharing is forced on here (by default it starts on a crowded
  # machine); the stopped worker's connections wait for it instead.
  def test_tls_connections_are_never_shared
    port = BASE + 7
    pid, log = start(port, { "RUSP_WORKERS" => "3", "RUSP_ELASTIC_ACTIVE" => "3", "RUSP_SHARED_CONNECTIONS" => "1" })
    sleep 0.5 # every worker has joined the board
    conns = Array.new(18) { tls(port) }
    owner = {}
    t = Time.now + 2.5 # open long enough to be shared, and found by the sweep
    while Time.now < t
      conns.each_with_index do |s, i|
        st, _, body = get(s, "/pid")
        assert_equal 200, st
        owner[i] = body.to_i
      end
      sleep 0.05
    end
    victim = owner.values.tally.max_by { |_, n| n }[0]
    assert_includes `pgrep -P #{pid}`.split.map(&:to_i), victim
    Process.kill("STOP", victim)
    begin
      conns.each { |s| s.write("GET /pid HTTP/1.1\r\nHost: localhost\r\n\r\n") }
      sleep 1.0 # (time for the others to take the stopped worker's connections, had they been shared)
    ensure
      Process.kill("CONT", victim)
    end
    conns.each_with_index do |s, i|
      st, _, body = Timeout.timeout(10) { read_response(s) }
      assert_equal 200, st, "connection #{i}"
      assert_equal owner[i], body.to_i, "connection #{i} is answered by the worker that accepted it"
    end
    conns.each_with_index { |s, i| assert_equal owner[i], get(s, "/pid")[2].to_i }
    conns.each(&:close)
    refute_match(/error|crash/i, File.read(log))
  end

  def test_plain_http_on_a_tls_port_is_refused
    port = BASE + 2
    start(port)
    c = TCPSocket.new("127.0.0.1", port)
    c.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
    got = (Timeout.timeout(5) { c.read(5) } rescue nil)
    refute_equal "HTTP/", got.to_s[0, 5]
    c.close
    s = tls(port) # still serving
    assert_equal 200, get(s, "/")[0]
  end

  def test_boot_refusals
    refuse = lambda do |env, bin, want|
      log = File.join(WORK, "refused.log")
      base = { "PORT" => (BASE + 3).to_s, "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64, "RUSP_WORKERS" => "1",
               "RUSP_TLS_CERT" => Certs::CERT, "RUSP_TLS_KEY" => Certs::KEYF }
      pid = Process.spawn(base.merge(env), [bin, bin], out: log, err: log)
      _, st = Timeout.timeout(20) { Process.wait2(pid) }
      assert_equal 78, st.exitstatus, File.read(log) # EX_CONFIG: the systemd unit does not restart it
      assert_match want, File.read(log)
    end
    refuse.call({ "RUSP_TLS_CERT" => File.join(WORK, "nope.pem") }, BIN, /cannot start: .*nope\.pem is not a readable file/)
    refuse.call({ "RUSP_TLS_KEY" => Certs::OTHER }, BIN, /cannot start: TLS: .*RUSP_TLS_KEY/)
    # No libssl: a clear message naming the package, no dlopen text, no crash loop
    refuse.call({ "RUSP_TLS_LIB" => "/nonexistent/libssl.so.3" }, BIN,
                %r{cannot start: TLS: RUSP_TLS_CERT is set, and TLS needs OpenSSL's libssl and libcrypto \(3\.x or 1\.1\.1\), which could not be loaded \(tried /nonexistent/libssl\.so\.3\)\. Install (OpenSSL 3 with Homebrew|libssl3|openssl-libs)})
    refute_match(/dlopen|image not found|No such file/, File.read(File.join(WORK, "refused.log")))
  end

  # A build without RUSP_TLS carries none of it: the core files are not
  # touched by TLS (tls_server.rb redefines their socket calls only when it
  # is compiled in), so such a binary is the one a Rusp without TLS makes.
  def test_a_build_without_tls_carries_none_of_it
    build({}, PLAIN_BIN)
    main = File.read(PLAIN_BIN + ".main.rb")
    refute_includes main, "rusp/server/tls_server"
    bytes = File.binread(PLAIN_BIN)
    refute_includes bytes, "libssl.so.3"
    refute_includes bytes, "RUSP_TLS_LIB"
    assert_includes File.read(BIN + ".main.rb"), "rusp/server/tls_server"
    assert_includes File.binread(BIN), "libssl.so.3"
    # ...and refuses a certificate rather than serve plain HTTP with it
    %w[RUSP_TLS_CERT RUSP_TLS_KEY].each do |var|
      log = File.join(WORK, "plain.log")
      env = { "PORT" => (BASE + 5).to_s, "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64, "RUSP_WORKERS" => "1",
              var => Certs::CERT }
      pid = Process.spawn(env, [PLAIN_BIN, PLAIN_BIN], out: log, err: log)
      _, st = Timeout.timeout(20) { Process.wait2(pid) }
      assert_equal 78, st.exitstatus, File.read(log)
      assert_match(/cannot start: this binary was built without TLS; rebuild with RUSP_TLS=1 \(or config\.tls_certificate\), or unset RUSP_TLS_CERT/,
                   File.read(log))
    end
  end
end
