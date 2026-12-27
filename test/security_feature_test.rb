# Black-box security regression tests (see docs/security.md): each test
# attacks the app in test/security/app.rb the way a finding of the audit
# did, and checks the framework now stops it.
#
#   ruby test/security_feature_test.rb [build/security]
# Builds the app first if its binary is missing or older than the sources.
require "minitest/autorun"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "base64"
require "openssl"
require "digest"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "test/security/app.rb")
BIN = File.expand_path(ARGV.first.to_s.start_with?("-") || ARGV.empty? ? File.join(ROOT, "build/security") : ARGV.shift)
srcs = Dir.glob(File.join(ROOT, "lib/**/*.rb")) + [APP]
if !File.exist?(BIN) || srcs.any? { |f| File.mtime(f) > File.mtime(BIN) }
  warn "building #{APP} ..."
  system(File.join(ROOT, "bin/rusp"), "build", APP, "-o", BIN, chdir: ROOT) || abort("build failed")
end

BASE = (ENV["RUSP_TEST_PORT"] || (8300 + rand(60))).to_i
SECRET = "k" * 64

# HKDF + AES-256-GCM as Rusp does it (test/http_feature_test.rb checks
# the two agree): lets a test forge the cookies an attacker would.
module Forge
  def self.key(secret)
    OpenSSL::KDF.hkdf(secret, salt: "rusp key derivation", info: "authenticated encrypted cookie", length: 32, hash: "SHA256")
  end

  def self.session(secret, data)
    c = OpenSSL::Cipher.new("aes-256-gcm").encrypt
    c.key = key(secret)
    iv = c.random_iv
    c.auth_data = "cookie:_rusp_session"
    ct = c.update(JSON.generate({ "v" => JSON.generate(data) })) + c.final
    [ct, iv, c.auth_tag].map { |x| Base64.urlsafe_encode64(x, padding: false) }.join(".")
  end
end

# One server per distinct environment, started on first use.
module Servers
  @running = {}
  @next = BASE
  @dirs = []

  def self.port_for(env)
    key = env.to_a.sort.inspect
    return @running[key] if @running[key]
    port = @next
    @next += 1
    dir = Dir.mktmpdir("rusp-sec")
    @dirs << dir
    log = File.join(dir, "server.log")
    full = { "PORT" => port.to_s, "RUSP_WORKERS" => "1", "RUSP_ENV" => nil, "SECRET_KEY_BASE" => nil }.merge(env)
    pid = Process.spawn(full, [BIN, BIN], out: log, err: log, chdir: dir)
    @pids ||= []
    @pids << pid
    Timeout.timeout(15) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    @running[key] = port
    @logs ||= {}
    @logs[port] = log
    port
  end

  def self.log_of(port)
    File.read(@logs[port])
  end

  def self.stop
    (@pids || []).each do |pid|
      Process.kill("TERM", pid) rescue nil
      Process.wait(pid) rescue nil
    end
    @dirs.each { |d| FileUtils.rm_rf(d) }
  end
end
Minitest.after_run { Servers.stop }

module Http
  def default_env
    { "RUSP_ENV" => "production", "SECRET_KEY_BASE" => SECRET }
  end

  def port(env = default_env)
    Servers.port_for(env)
  end

  def get(path, headers = {}, env = default_env)
    Net::HTTP.start("127.0.0.1", port(env)) do |h|
      r = Net::HTTP::Get.new(path)
      headers.each { |k, v| r[k] = v }
      h.request(r)
    end
  end

  # Sends raw bytes; answers everything the server wrote before closing
  # (or before `wait` seconds of silence).
  def raw(bytes, env = default_env, wait = 1.0)
    s = TCPSocket.new("127.0.0.1", port(env))
    s.write(bytes)
    out = +""
    loop do
      break unless IO.select([s], nil, nil, wait)
      chunk = begin
        s.readpartial(65_536)
      rescue EOFError, Errno::ECONNRESET
        break
      end
      out << chunk
    end
    s.close
    out
  end

  def cookie_value(resp, name)
    Array(resp.get_fields("set-cookie")).each do |c|
      return c.split(";").first.split("=", 2)[1] if c.start_with?("#{name}=")
    end
    nil
  end
end

class SecretTest < Minitest::Test
  include Http

  # Without SECRET_KEY_BASE and RUSP_ENV, Rusp used to sign and encrypt
  # with the public "rusp-development-secret-change-me": anyone could
  # forge a session. Now that deployment gets a random secret per boot.
  def test_no_public_fallback_secret_when_env_is_unset
    env = { "RUSP_ENV" => nil, "SECRET_KEY_BASE" => nil }
    forged = Forge.session("rusp-development-secret-change-me", { "user_id" => "1" })
    r = get("/whoami", { "Cookie" => "_rusp_session=#{forged}" }, env)
    assert_equal "user=", r.body
    # ... and the secret it uses is one secret for all its workers
    login = get("/login?id=7", {}, env)
    c = cookie_value(login, "_rusp_session")
    refute_nil c
    assert_equal "user=7", get("/whoami", { "Cookie" => "_rusp_session=#{c}" }, env).body
  end

  def test_staging_like_env_without_secret_is_not_forgeable
    env = { "RUSP_ENV" => "staging", "SECRET_KEY_BASE" => nil }
    forged = Forge.session("rusp-development-secret-change-me", { "user_id" => "1" })
    assert_equal "user=", get("/whoami", { "Cookie" => "_rusp_session=#{forged}" }, env).body
  end

  def test_configured_secret_still_works
    forged = Forge.session(SECRET, { "user_id" => "42" })
    assert_equal "user=42", get("/whoami", { "Cookie" => "_rusp_session=#{forged}" }).body
  end
end

class HeaderInjectionTest < Minitest::Test
  include Http

  def head_of(resp)
    resp.split("\r\n\r\n", 2).first.to_s
  end

  # redirect_to params[:return_to] with CR LF in it: the target passed the
  # same-host check (it starts with "/") and was written as is.
  def test_crlf_in_a_redirect_target_cannot_add_headers
    r = raw("GET /redirect?to=/x%0D%0ASet-Cookie:%20pwn=1 HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
    refute_match(/^Set-Cookie: pwn/i, head_of(r))
    # control characters make the target foreign: UnsafeRedirectError, a
    # 500 like any other-host redirect_to
    assert_match(/\AHTTP\/1.1 500/, r)
    r = raw("GET /redirect?to=/%09/evil.example HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
    assert_match(/\AHTTP\/1.1 500/, r, "/\\t/evil is //evil to a browser")
    r = raw("GET /redirect?to=/posts/1 HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
    assert_match(/\AHTTP\/1.1 302/, r)
  end

  def test_crlf_in_a_header_value_or_name_is_dropped
    r = raw("GET /echo_header?v=a%0D%0AX-Injected:%201&name=X-Bad%0D%0AX-Injected2:%201 HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
    refute_match(/^X-Injected/i, head_of(r))
    assert_match(/\AHTTP\/1.1 200/, r)
    r = raw("GET /echo_header?v=a%0AX-Injected:%201 HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
    refute_match(/^X-Injected/i, head_of(r))
  end

  def test_crlf_in_a_content_type_is_dropped
    r = raw("GET /echo_type?t=text/html%0D%0A%0D%0A<script>x</script> HTTP/1.1\r\nHost: a\r\nConnection: close\r\n\r\n")
    assert_match(/^Content-Type: application\/octet-stream\r$/, head_of(r))
    refute_match(/<script>/, head_of(r))
  end

  # A bare LF in a request header used to survive into Request#headers
  # (lines are split on CRLF) and so into anything echoing it.
  def test_bare_lf_in_a_request_header_is_400
    r = raw("GET /ping HTTP/1.1\r\nHost: a\r\nX-Request-Id: a\nSet-Cookie: x=1\r\n\r\n")
    assert_match(/\AHTTP\/1.1 400/, r)
  end

  # A second Host: Request#host read the last while a proxy routes by the
  # first -- absolute URLs built from it (reset links) named the client's
  # host. Now a 400.
  def test_a_second_host_field_is_400
    r = raw("GET /ping HTTP/1.1\r\nHost: app.example\r\nHost: evil.example\r\n\r\n", default_env, 0.5)
    assert_match(/\AHTTP\/1.1 400/, r)
  end

  def test_obs_fold_and_smuggled_te_are_400
    r = raw("POST /ping HTTP/1.1\r\nHost: a\r\nX: y\r\n Transfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n")
    assert_match(/\AHTTP\/1.1 400/, r)
  end

  # Chunk lines and trailers were read leniently: a bare LF inside a chunk
  # extension or a trailer, or a space before the size, was accepted, so
  # a proxy that ends lines at LF framed the body differently (a request
  # hidden in the trailer was swallowed by Rusp, served by the proxy).
  def test_lenient_chunked_framing_is_400
    head = "POST /echo_size HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n"
    ["5;a\nb\r\nhello\r\n0\r\n\r\n", " 5\r\nhello\r\n0\r\n\r\n",
     "5\r\nhello\r\n0\r\nX: y\n\nGET /ping HTTP/1.1\r\nHost: a\r\n\r\n"].each do |body|
      r = raw(head + body, default_env, 0.5)
      assert_match(/\AHTTP\/1.1 400/, r, body.inspect)
      refute_match(/pong/, r)
    end
    r = raw("POST /echo_size HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n", default_env, 0.5)
    assert_match(/\AHTTP\/1.1 400/, r)
    r = raw(head.sub("\r\n\r\n", "\r\nTransfer-Encoding: chunked\r\n\r\n") + "0\r\n\r\n", default_env, 0.5)
    assert_match(/\AHTTP\/1.1 400/, r)
    r = raw(head + "5;ext=1\r\nhello\r\n0\r\nX-T: 1\r\n\r\n", default_env, 0.5)
    assert_match(/size=5 sum=532/, r)
  end
end

class WebSocketOriginTest < Minitest::Test
  include Http

  def handshake(origin, host = nil, extra = "")
    h = host || "127.0.0.1:#{port}"
    req = +"GET /cable HTTP/1.1\r\nHost: #{h}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
           "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
    req << extra
    req << "Origin: #{origin}\r\n" if origin
    req << "\r\n"
    raw(req, default_env, 1.5)
  end

  # Cross-site WebSocket hijacking: a page on another site opening the
  # app's cable with the victim's cookies used to be accepted.
  def test_cross_site_origin_is_refused
    assert_match(/\AHTTP\/1.1 403/, handshake("https://evil.example"))
    assert_match(/\AHTTP\/1.1 403/, handshake("null"))
  end

  def test_same_origin_and_non_browser_clients_are_accepted
    assert_match(/\AHTTP\/1.1 101/, handshake("http://127.0.0.1:#{port}"))
    assert_match(/\AHTTP\/1.1 101/, handshake(nil))
  end

  # The scheme was ignored: a page on http://host (which a network
  # attacker can write) passed for the origin of the https app on host.
  def test_the_other_scheme_on_the_same_host_is_refused
    host = "127.0.0.1:#{port}"
    assert_match(/\AHTTP\/1.1 403/, handshake("https://#{host}"))
    tls = "X-Forwarded-Proto: https\r\n"
    assert_match(/\AHTTP\/1.1 101/, handshake("https://#{host}", nil, tls))
    assert_match(/\AHTTP\/1.1 403/, handshake("http://#{host}", nil, tls))
    assert_match(/\AHTTP\/1.1 101/, handshake("https://#{host}", nil, "X-Forwarded-Proto: https, http\r\n"))
  end

  def test_listed_origins_are_accepted
    env = default_env.merge("RUSP_CABLE_ORIGINS" => "https://app.example.com")
    r = raw("GET /cable HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\nOrigin: https://app.example.com\r\n\r\n", env, 1.5)
    assert_match(/\AHTTP\/1.1 101/, r)
  end
end

class ParserDosTest < Minitest::Test
  include Http

  def post_raw(path, ctype, body)
    raw("POST #{path} HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Type: #{ctype}\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}", default_env, 5)
  end

  # A JSON integer of 300k digits used to take minutes (quadratic Bignum
  # accumulation) on one worker.
  def test_huge_json_number_is_refused_fast
    t = Time.now
    r = post_raw("/echo_param", "application/json", "{\"a\":1#{"7" * 300_000}}")
    assert_match(/\AHTTP\/1.1 400/, r)
    assert_operator Time.now - t, :<, 2
  end

  # Hash flooding: thousands of parameters in one request.
  def test_too_many_params_is_400
    r = post_raw("/echo_param", "application/x-www-form-urlencoded", (0...5000).map { |i| "k#{i}=v" }.join("&"))
    assert_match(/\AHTTP\/1.1 400/, r)
    r = post_raw("/echo_param", "application/json", "{" + (0...5000).map { |i| "\"k#{i}\":1" }.join(",") + "}")
    assert_match(/\AHTTP\/1.1 400/, r)
    assert_equal "a=1", get("/echo_param?a=1").body
  end

  def test_nul_null_in_a_query_is_not_nil
    refute_equal "a=", get("/echo_param?a=%00null").body
  end

  # The same marker in a path segment (/reset/:token) read as nil too, and
  # a segment that did not decode to UTF-8 raised in the action (a 500).
  def test_path_params_are_never_nil_and_must_be_utf8
    assert_equal "t=7", get("/token/%00null").body # U+FFFD "null": text, not nil
    assert_equal "t=3", get("/token/abc").body
    r = get("/token/%FF%FE")
    assert_equal "400", r.code
  end
end

class CsrfDefaultTest < Minitest::Test
  include Http

  # A controller that declared nothing used to accept cross-site POSTs.
  def test_csrf_protection_is_on_by_default
    r = raw("POST /forms HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: 3\r\n\r\na=1")
    assert_match(/\AHTTP\/1.1 422/, r)
  end

  def test_a_valid_token_passes
    secret_session = Forge.session(SECRET, { "_csrf_token" => "tok123" })
    body = "authenticity_token=tok123"
    r = raw("POST /forms HTTP/1.1\r\nHost: a\r\nConnection: close\r\nCookie: _rusp_session=#{secret_session}\r\n" \
            "Content-Type: application/x-www-form-urlencoded\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}")
    assert_match(/\AHTTP\/1.1 200/, r)
  end
end

class SlowBodyTest < Minitest::Test
  include Http

  def dribble(head, pieces)
    s = TCPSocket.new("127.0.0.1", port)
    s.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    s.write(head)
    pieces.each do |p|
      s.write(p)
      sleep 0.002
    end
    r = s.readpartial(500)
    s.close
    r
  end

  # A partial request grows in place now (it used to be copied whole on
  # every read: 8 MB sent in 100-byte writes cost 23 s of CPU), and a
  # chunked body resumes where it stopped: both must still be exact.
  def test_a_body_sent_in_small_pieces_arrives_intact
    body = (0...3000).map { |i| (i % 251).chr }.join.b * 10
    pieces = body.bytes.each_slice(300).map { |b| b.pack("C*") }
    r = dribble("POST /echo_size HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: #{body.bytesize}\r\n\r\n", pieces)
    assert_match(/size=#{body.bytesize} sum=#{body.sum}/, r)
    chunks = pieces.map { |p| p.bytesize.to_s(16) + "\r\n" + p + "\r\n" } + ["0\r\n\r\n"]
    r = dribble("POST /echo_size HTTP/1.1\r\nHost: a\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n", chunks)
    assert_match(/size=#{body.bytesize} sum=#{body.sum}/, r)
  end
end

class ViewXssTest < Minitest::Test
  include Http

  def test_link_to_neutralizes_script_urls_and_confirm_is_js_safe
    q = URI.encode_www_form("url" => "javascript:alert(document.cookie)", "c" => "');alert(1);('")
    body = get("/links?#{q}").body
    refute_match(/javascript:/i, body)
    assert_match(/href="#"/, body)
    # the message is a JSON string literal (HTML-escaped): no way out of it
    assert_includes body, "return confirm(&quot;&#39;);alert(1);(&#39;&quot;)"
  end
end

class SignedCookieTest < Minitest::Test
  include Http

  # A signed value used to be valid under any cookie name: an app that
  # signs user input in one cookie (a theme) handed out values an attacker
  # could replay as another (a user id).
  def test_a_signed_value_is_bound_to_its_cookie_name
    r = get("/sign?name=theme&v=1")
    v = cookie_value(r, "theme")
    refute_nil v
    assert_equal "v=1", get("/signed?name=theme", { "Cookie" => "theme=#{v}" }).body
    assert_equal "v=", get("/signed?name=user_id", { "Cookie" => "user_id=#{v}" }).body
  end

  # Two cookies of one name (a sibling subdomain can add its own with
  # Domain=.example.com): the first -- the browser's most specific -- wins.
  # The last one used to, so a tossed session cookie won.
  def test_the_first_of_two_cookies_with_one_name_wins
    mine = Forge.session(SECRET, { "user_id" => "5" })
    tossed = Forge.session(SECRET, { "user_id" => "666" })
    assert_equal "user=5", get("/whoami", { "Cookie" => "_rusp_session=#{mine}; _rusp_session=#{tossed}" }).body
  end
end

class SecureHeadersTest < Minitest::Test
  include Http

  def test_default_security_headers
    r = get("/ping")
    assert_equal "nosniff", r["x-content-type-options"]
    assert_equal "SAMEORIGIN", r["x-frame-options"]
    assert_equal "strict-origin-when-cross-origin", r["referrer-policy"]
    assert_equal "base-uri 'self'; object-src 'none'", r["content-security-policy"]
    assert_match(/camera=\(\)/, r["permissions-policy"])
    assert_nil r["strict-transport-security"]
  end

  def test_force_ssl_adds_hsts_and_secure_session_cookies
    env = default_env.merge("RUSP_FORCE_SSL" => "1")
    r = get("/login?id=1", {}, env)
    assert_match(/max-age=63072000/, r["strict-transport-security"])
    assert_match(/; Secure/, Array(r.get_fields("set-cookie")).grep(/_rusp_session/).first)
  end

  def test_csp_dsl_and_nonce
    env = default_env.merge("SEC_CSP_DSL" => "1")
    r = get("/ping", {}, env)
    assert_equal "default-src 'self'; img-src 'self' data: https://cdn.example.com; object-src 'none'; script-src 'self'",
                 r["content-security-policy"]
    assert_equal "camera=(), geolocation=(self)", r["permissions-policy"]
    n = get("/nonce", {}, env)
    nonce = n.body[/nonce=(.+)/, 1]
    assert_equal "default-src 'self'; img-src 'self' data: https://cdn.example.com; object-src 'none'; script-src 'self' 'nonce-#{nonce}'",
                 n["content-security-policy"]
  end
end

class LogFilterTest < Minitest::Test
  include Http

  # An error's log line names the request target, query string included:
  # secrets in it used to reach the log unless telemetry was on.
  def test_secrets_never_reach_the_log
    r = get("/boom?password=hunter2&api_token=tok-123456&X-Amz-Signature=cafe0123sig&q=ok")
    assert_equal "500", r.code
    sleep 0.2
    log = Servers.log_of(port)
    assert_includes log, "/boom?"
    refute_includes log, "hunter2"
    refute_includes log, "tok-123456"
    refute_includes log, "cafe0123sig", "presigned URL signatures (S3, webhooks) are secrets too"
  end

  # Spellings the filter missed: brackets percent-encoded (a GET form
  # sends user%5Bpassword%5D) and camelCase keys. (A NUL byte that cut a
  # filtered line short is the native fuzzer's `filter` target.)
  def test_encoded_and_camel_case_secrets_never_reach_the_log
    r = get("/boom?user%5Bpassword%5D=hunter3&accessToken=tok-camel&clientSecret=sec-camel")
    assert_equal "500", r.code
    sleep 0.2
    log = Servers.log_of(port)
    refute_includes log, "hunter3"
    refute_includes log, "tok-camel"
    refute_includes log, "sec-camel"
  end
end

class SlowClientTest < Minitest::Test
  include Http

  # Slowloris: one header byte every few seconds reset the idle timer
  # forever; a head must now be complete RUSP_HEADER_TOTAL_MS after it began.
  def test_a_head_that_never_completes_is_cut_off
    env = default_env.merge("RUSP_HEADER_TIMEOUT_MS" => "1500", "RUSP_HEADER_TOTAL_MS" => "2000")
    s = TCPSocket.new("127.0.0.1", port(env))
    s.write("GET /ping HTTP/1.1\r\n")
    t0 = Time.now
    closed = false
    20.times do
      sleep 0.4
      begin
        s.write("X-#{rand(1000)}: a\r\n")
      rescue SystemCallError, IOError
        closed = true
        break
      end
      if IO.select([s], nil, nil, 0)
        closed = (s.read_nonblock(100, exception: false).nil? rescue true)
        break if closed
      end
    end
    s.close rescue nil
    assert closed, "the connection was still open after #{(Time.now - t0).round(1)}s"
    assert_operator Time.now - t0, :<, 5
  end

  # The body had only the idle timeout: one byte every few seconds held a
  # connection (and its worker's slot) forever. It must now keep up
  # RUSP_BODY_MIN_RATE once RUSP_HEADER_TOTAL_MS has passed; a body that
  # does arrives whole.
  def test_a_body_that_trickles_is_cut_off
    env = default_env.merge("RUSP_HEADER_TIMEOUT_MS" => "1500", "RUSP_HEADER_TOTAL_MS" => "2000", "RUSP_BODY_MIN_RATE" => "1000")
    s = TCPSocket.new("127.0.0.1", port(env))
    s.write("POST /echo_size HTTP/1.1\r\nHost: a\r\nContent-Length: 100000\r\n\r\n")
    t0 = Time.now
    closed = false
    30.times do
      sleep 0.4
      begin
        s.write("a")
      rescue SystemCallError, IOError
        closed = true
        break
      end
      if IO.select([s], nil, nil, 0)
        closed = (s.read_nonblock(100, exception: false).nil? rescue true)
        break if closed
      end
    end
    s.close rescue nil
    assert closed, "the connection was still open after #{(Time.now - t0).round(1)}s"
    assert_operator Time.now - t0, :<, 6
    body = "b" * 6000 # 3 s at 2000 bytes/s: past RUSP_HEADER_TOTAL_MS, above the rate
    s = TCPSocket.new("127.0.0.1", port(env))
    s.write("POST /echo_size HTTP/1.1\r\nHost: a\r\nConnection: close\r\nContent-Length: #{body.bytesize}\r\n\r\n")
    body.bytes.each_slice(400) do |b|
      s.write(b.pack("C*"))
      sleep 0.2
    end
    assert_match(/size=6000/, s.read.to_s)
    s.close
  end
end

class CableLimitsTest < Minitest::Test
  include Http

  def ws_frame(text)
    mask = Random.bytes(4)
    data = text.b.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*")
    n = data.bytesize
    head = [0x81].pack("C") + (n < 126 ? [0x80 | n].pack("C") : n < 65_536 ? [0x80 | 126, n].pack("Cn") : [0x80 | 127, n].pack("CQ>"))
    head + mask + data
  end

  # A close with a code no endpoint may send, one byte of code, or a
  # reason that is not UTF-8 was echoed back; it is a protocol error
  # (RFC 6455 7.4): 1002, and 1007 for the reason.
  def test_an_invalid_close_frame_is_a_protocol_error
    [["\x03\xe7", 1002], ["\x03\xed", 1002], ["\x07\xd0", 1002], ["\x03", 1002],
     ["\x03\xe8\xff\xfe".b, 1007], ["\x03\xe8bye", 1000], ["\x0f\xa0", 4000]].each do |payload, want|
      s, = cable(default_env)
      mask = Random.bytes(4)
      body = payload.b.bytes.each_with_index.map { |b, i| b ^ mask.getbyte(i % 4) }.pack("C*")
      s.write([0x88, 0x80 | body.bytesize].pack("CC") + mask + body)
      buf = +""
      f = nil
      while (f = next_frame(s, buf, 5))
        break if f[0] == 8
      end
      s.close
      assert f, "no close answered #{payload.unpack1("H*")}"
      assert_equal want, f[1].unpack1("n"), "close #{payload.unpack1("H*")}"
    end
  end

  # Endless distinct subscriptions on one socket grew memory without bound.
  def test_subscriptions_per_connection_are_capped
    env = default_env.merge("RUSP_CABLE_MAX_SUBSCRIPTIONS" => "3")
    s = TCPSocket.new("127.0.0.1", port(env))
    s.write("GET /cable HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
    5.times do |i|
      ident = JSON.generate({ "channel" => "EchoChannel", "n" => i })
      s.write(ws_frame(JSON.generate({ "command" => "subscribe", "identifier" => ident })))
    end
    got = +""
    deadline = Time.now + 10 # (a loaded machine may be slow to answer)
    while Time.now < deadline && got.scan("subscription").size < 5
      next unless IO.select([s], nil, nil, 0.5)
      begin
        got << s.readpartial(65_536)
      rescue EOFError
        break
      end
    end
    s.close
    assert_equal 3, got.scan("confirm_subscription").size
    assert_equal 2, got.scan("reject_subscription").size
  end

  # A cable socket, subscribed to EchoChannel (answers whatever it read
  # before the confirmation).
  def cable(env)
    s = TCPSocket.new("127.0.0.1", port(env))
    s.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)
    s.write("GET /cable HTTP/1.1\r\nHost: a\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n")
    s.write(ws_frame(JSON.generate({ "command" => "subscribe", "identifier" => ECHO })))
    got = +""
    deadline = Time.now + 10
    while Time.now < deadline && !got.include?("confirm_subscription")
      got << s.readpartial(65_536) if IO.select([s], nil, nil, 0.5)
    end
    [s, got]
  end

  ECHO = JSON.generate({ "channel" => "EchoChannel" })

  # The next server frame: [opcode, payload], nil on close or timeout.
  def next_frame(s, buf, timeout)
    deadline = Time.now + timeout
    loop do
      if buf.bytesize >= 2
        n = buf.getbyte(1) & 0x7f
        h = 2
        if n == 126
          n = buf.byteslice(2, 2).unpack1("n") if buf.bytesize >= 4
          h = 4
        elsif n == 127
          n = buf.byteslice(2, 8).unpack1("Q>") if buf.bytesize >= 10
          h = 10
        end
        if buf.bytesize >= h + n && (h == 2 || buf.bytesize >= h)
          f = [buf.getbyte(0) & 0x0f, buf.byteslice(h, n)]
          buf.replace(buf.byteslice(h + n, buf.bytesize - h - n).to_s)
          return f
        end
      end
      left = deadline - Time.now
      return nil if left <= 0 || !IO.select([s], nil, nil, left)
      chunk = (s.readpartial(1 << 20) rescue nil)
      return nil if chunk.nil?
      buf << chunk
    end
  end

  def server_cpu_seconds(env)
    pids = `lsof -nP -iTCP:#{port(env)} -sTCP:LISTEN -t 2>/dev/null`.split.map(&:to_i).uniq
    return 0.0 if pids.empty?
    `ps -o time= -p #{pids.join(",")}`.split.sum { |t| t.split(":").map(&:to_f).reverse.each_with_index.sum { |v, i| v * (60**i) } }
  end

  # A frame trickled in small segments was copied whole into a new buffer
  # and back out on every read: quadratic in its size. Now the segments are
  # appended until the frame is complete.
  def test_a_large_frame_trickled_in_small_pieces_costs_linear_time
    env = default_env
    s, = cable(env)
    text = "z" * 1_000_000
    frame = ws_frame(JSON.generate({ "command" => "message", "identifier" => ECHO,
                                     "data" => JSON.generate({ "action" => "say", "text" => text }) }))
    cpu0 = server_cpu_seconds(env)
    # (A short pause after each segment, so the server reads them one by
    # one instead of finding them merged in its socket buffer.)
    frame.bytes.each_slice(256) do |p|
      s.write(p.pack("C*"))
      sleep 0.0005
    end
    buf = +""
    reply = nil
    while (f = next_frame(s, buf, 20))
      next unless f[0] == 1 && f[1].include?("said")
      reply = JSON.parse(f[1])
      break
    end
    cpu = server_cpu_seconds(env) - cpu0
    s.close
    assert reply, "no reply to the trickled message"
    assert_equal text.size, reply.dig("message", "said").to_s.size
    # ~4,000 reads: about 0.2 s of CPU now, 0.8 s when every read copied
    # the frame so far.
    assert_operator cpu, :<, 0.45, "the server spent #{cpu.round(2)}s of CPU on one 1 MB message"
  end

  # An idle WebSocket that was not waiting to write was never closed. Now a
  # socket silent for half of RUSP_WS_IDLE_TIMEOUT_MS gets a protocol ping
  # and is closed once the whole period passes without a frame from it; a
  # client that answers the ping stays.
  def test_an_idle_websocket_is_pinged_then_closed
    env = default_env.merge("RUSP_WS_IDLE_TIMEOUT_MS" => "2000", "RUSP_CABLE_PING_MS" => "0")
    silent, = cable(env)
    live, = cable(env)
    t0 = Time.now
    sbuf = +""
    lbuf = +""
    pinged = false
    closed = false
    while Time.now - t0 < 8 && !closed
      if (f = next_frame(live, lbuf, 0.05)) && f[0] == 9
        live.write([0x8a, 0x80].pack("CC") + Random.bytes(4)) # a masked, empty pong
      end
      f = next_frame(silent, sbuf, 0.05)
      pinged ||= f && f[0] == 9
      closed = f.nil? && (silent.read_nonblock(1, exception: false).nil? rescue true)
    end
    elapsed = Time.now - t0
    assert pinged, "the silent socket was not pinged"
    assert closed, "the silent socket was still open after #{elapsed.round(1)}s"
    assert_operator elapsed, :>=, 1.5
    live.write(ws_frame(JSON.generate({ "command" => "message", "identifier" => ECHO,
                                        "data" => JSON.generate({ "action" => "say", "text" => "still here" }) })))
    got = nil
    while (f = next_frame(live, lbuf, 5))
      next if f[0] == 9
      got = f[1]
      break
    end
    silent.close
    live.close
    assert_includes got.to_s, "still here", "the socket that answered pings was closed"
  end
end
