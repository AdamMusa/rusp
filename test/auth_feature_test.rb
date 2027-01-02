# Black-box tests of `rusp generate authentication`: a fresh app made by
# `rusp new` + the generator (plus one page behind require_confirmed_email),
# built and driven over HTTP: sign up, email confirmation, remember me,
# password reset, two-factor sign-in (TOTP codes computed here with
# OpenSSL, recovery codes, replay refused), "Sign in with GitHub"
# (`rusp generate oauth github`, against a fake provider in this process
# that checks the PKCE verifier), and the generated app's own tests
# (`rusp test`).
#
#   ruby test/auth_feature_test.rb
require "minitest/autorun"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "securerandom"
require "openssl"
require "uri"
require "fileutils"
require "base64"
require "digest"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = File.join(ROOT, "build/auth_feature")
APP = File.join(WORK, "authapp")

unless File.exist?(RUSP)
  ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
  abort "could not build bin/rusp" unless ok
end
FileUtils.rm_rf(APP)
FileUtils.mkdir_p(WORK)
abort "rusp new failed" unless system(RUSP, "new", "authapp", chdir: WORK, out: File::NULL)
abort "generate authentication failed" unless system(RUSP, "generate", "authentication", chdir: APP, out: File::NULL)
abort "generate oauth failed" unless system(RUSP, "generate", "oauth", "github", chdir: APP, out: File::NULL)
# The GitHub preset, pointed at the fake provider below (in config/initializers/auth.rb,
# where `rusp generate oauth` put its line: registered after it, this one is used).
assert_oauth_in_initializer = File.read(File.join(APP, "config/initializers/auth.rb")).include?("Rusp::OAuth.provider :github,")
abort "rusp generate oauth did not write config/initializers/auth.rb" unless assert_oauth_in_initializer
File.write(File.join(APP, "config/initializers/auth.rb"), File.read(File.join(APP, "config/initializers/auth.rb")) + <<~'RUBY')
  fake = ENV["FAKE_OAUTH"].to_s
  Rusp::OAuth.provider :github, client_id: "cid", client_secret: "csecret",
                                 authorize_url: fake + "/login/oauth/authorize", token_url: fake + "/login/oauth/access_token",
                                 userinfo_url: fake + "/user", emails_url: fake + "/user/emails"
RUBY
File.write(File.join(APP, "app/controllers/dashboard_controller.rb"), <<~RUBY)
  class DashboardController < ApplicationController
    before_action :require_confirmed_email
    def show
    end
  end
RUBY
FileUtils.mkdir_p(File.join(APP, "app/views/dashboard"))
File.write(File.join(APP, "app/views/dashboard/show.html.erb"), "<h1>Dashboard of <%= current_user.email %></h1>\n")
File.write(File.join(APP, "app/controllers/pages_controller.rb"), "class PagesController < ApplicationController\n  def home\n  end\nend\n")
FileUtils.mkdir_p(File.join(APP, "app/views/pages"))
File.write(File.join(APP, "app/views/pages/home.html.erb"),
           "<h1>Welcome to Authapp</h1>\n<% if authenticated? %><p>Signed in as <%= current_user.email %></p><% else %><p>Guest</p><% end %>\n")
routes = File.read(File.join(APP, "config/routes.rb")).sub("Rusp.routes do\n", "Rusp.routes do\n  root \"pages#home\"\n  get \"/dashboard\", to: \"dashboard#show\"\n")
File.write(File.join(APP, "config/routes.rb"), routes)
abort "rusp build failed" unless system(RUSP, "build", chdir: APP, out: File.join(WORK, "build.log"), err: File.join(WORK, "build.log"))
BIN = File.join(APP, "bin/authapp")

PORT = (ENV["RUSP_TEST_PORT"] || (8560 + rand(30))).to_i
FAKE_PORT = PORT + 1
DIR = Dir.mktmpdir("rusp-auth")
LOG = File.join(DIR, "server.log")

# A fake OAuth provider (GitHub's endpoints): codes are registered by the
# test with the PKCE challenge it saw in the authorization URL; the token
# endpoint checks client credentials, redirect_uri and the verifier.
module FakeOAuth
  CODES = {}   # code -> [challenge, redirect_uri, user]
  TOKENS = {}  # token -> user
  USERS = {
    "octo" => { "user" => { "id" => 4242, "login" => "octo", "name" => nil, "email" => nil, "avatar_url" => "http://x/a.png" },
                "emails" => [{ "email" => "other@example.com", "primary" => false, "verified" => true },
                             { "email" => "Octo@Example.com", "primary" => true, "verified" => true }] },
    "mona" => { "user" => { "id" => 77, "login" => "mona", "name" => "Mona", "email" => "mona@example.com" },
                "emails" => [{ "email" => "mona@example.com", "primary" => true, "verified" => false }] },
    "pre" => { "user" => { "id" => 909, "login" => "pre", "name" => "Pre", "email" => "pre@example.com" },
               "emails" => [{ "email" => "pre@example.com", "primary" => true, "verified" => true }] }
  }
  @server = TCPServer.new("127.0.0.1", FAKE_PORT)
  Thread.new do
    loop do
      c = @server.accept
      begin
        line = c.gets.to_s
        verb, target = line.split(" ")
        headers = {}
        while (h = c.gets) && h != "\r\n"
          k, v = h.split(":", 2)
          headers[k.downcase] = v.to_s.strip
        end
        body = headers["content-length"] ? c.read(headers["content-length"].to_i) : ""
        status, out = FakeOAuth.handle(verb, target, headers, body)
        c.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{out.bytesize}\r\nConnection: close\r\n\r\n#{out}")
      rescue StandardError => e
        warn "fake oauth: #{e.class}: #{e.message}"
      ensure
        c.close
      end
    end
  end

  def self.handle(verb, target, headers, body)
    path = target.split("?").first
    if verb == "POST" && path == "/login/oauth/access_token"
      f = URI.decode_www_form(body).to_h
      return [401, '{"error":"bad_client"}'] unless f["client_id"] == "cid" && f["client_secret"] == "csecret"
      reg = CODES.delete(f["code"])
      return [200, '{"error":"bad_verification_code"}'] if reg.nil?
      challenge = Base64.urlsafe_encode64(Digest::SHA256.digest(f["code_verifier"].to_s)).delete("=")
      return [200, '{"error":"invalid_pkce"}'] unless challenge == reg[0]
      return [200, '{"error":"redirect_uri_mismatch"}'] unless f["redirect_uri"] == reg[1]
      tok = SecureRandom.hex(8)
      TOKENS[tok] = reg[2]
      return [200, JSON.generate("access_token" => tok, "token_type" => "bearer")]
    end
    user = TOKENS[headers["authorization"].to_s.delete_prefix("Bearer ")]
    return [401, '{"message":"Bad credentials"}'] if user.nil? || headers["user-agent"].to_s.empty?
    return [200, JSON.generate(USERS[user]["user"])] if path == "/user"
    return [200, JSON.generate(USERS[user]["emails"])] if path == "/user/emails"
    [404, "{}"]
  end
end

MASTER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "2", "DATABASE_PATH" => File.join(DIR, "auth.sqlite3"),
                         "RUSP_MAIL_DELIVERY" => "file", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "a" * 64,
                         "FAKE_OAUTH" => "http://127.0.0.1:#{FAKE_PORT}", "RUSP_TRUST_PROXY" => "1" },
                       [BIN, BIN], out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(15) do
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

def mails
  Dir.glob(File.join(DIR, "tmp/mails/*.eml")).sort.map { |f| File.read(f) }
end

def wait_for(what, timeout = 10)
  v = nil
  Timeout.timeout(timeout, Minitest::Assertion, "timed out waiting for #{what}") do
    sleep 0.1 until (v = yield)
  end
  v
end

def mail_link(email, subject, re)
  m = wait_for("#{subject} mail to #{email}") { mails.reverse.find { |x| x.include?("To: #{email}") && x.include?(subject) } }
  m.gsub("=\r\n", "").gsub("=\n", "")[re, 1]
end

# RFC 6238 with OpenSSL: the authenticator app's side.
def totp(secret, t = Time.now.to_i)
  alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
  bits = secret.upcase.delete("=").chars.map { |c| alphabet.index(c).to_s(2).rjust(5, "0") }.join
  key = [bits[0, bits.length / 8 * 8]].pack("B*")
  mac = OpenSSL::HMAC.digest("SHA1", key, [t / 30].pack("Q>"))
  off = mac.bytes[19] & 15
  code = (mac[off, 4].unpack1("N") & 0x7fffffff) % 1_000_000
  code.to_s.rjust(6, "0")
end

class Browser
  attr_reader :last, :cookies, :raw_cookies

  attr_accessor :extra

  def initialize
    @cookies = {}
    @raw_cookies = {}
    @extra = {}
  end

  def get(path)
    req(Net::HTTP::Get.new(path))
  end

  def post(path, form)
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    req(r)
  end

  def req(r)
    r["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
    @extra.each { |k, v| r[k] = v }
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
    (res.get_fields("set-cookie") || []).each do |c|
      k, v = c.split(";").first.split("=", 2)
      @raw_cookies[k] = c
      c.include?("Max-Age=0") || v.to_s.empty? ? @cookies.delete(k) : @cookies[k] = v
    end
    @last = res
  end

  def token(path)
    get(path).body[/name="authenticity_token" value="([^"]+)"/, 1] || @last.body[/name="csrf-token" content="([^"]+)"/, 1]
  end

  def form(path, action, fields)
    post(action, fields.merge("authenticity_token" => token(path)))
  end

  def sign_up(email, password = "password123")
    form("/sign_up", "/sign_up", "user[email]" => email, "user[password]" => password, "user[password_confirmation]" => password)
  end

  def sign_in(email, password = "password123", remember: false)
    f = { "email" => email, "password" => password }
    f["remember_me"] = "1" if remember
    form("/sign_in", "/sign_in", f)
  end

  def sign_out
    form("/", "/sign_out", "_method" => "delete")
  end

  def home
    get("/").body
  end
end

def new_user
  b = Browser.new
  email = "u#{SecureRandom.hex(4)}@example.com"
  r = b.sign_up(email)
  raise "sign up failed: #{r.code} #{r.body[0, 300]}" unless r.code == "302"
  [b, email]
end

class AuthFeatureTest < Minitest::Test
  def test_sign_up_confirmation_and_require_confirmed_email
    b, email = new_user
    assert_match "Signed in as #{email}", b.home
    r = b.get("/dashboard")
    assert_equal "302", r.code
    assert_equal "/confirmations/new", URI(r["location"]).path, "unconfirmed users are sent to the confirmation page"
    assert_match "We sent a confirmation link to", b.get("/confirmations/new").body
    link = mail_link(email, "Confirm your email address", %r{http://[^/\s]+(/confirmations/[^\s]+)})
    refute_nil link
    tampered = link.sub(/.\z/) { |c| c == "0" ? "1" : "0" }
    x = Browser.new
    assert_equal "302", x.get(tampered).code
    assert_match "invalid or has expired", x.get("/").body, "a tampered link is refused"
    r = Browser.new.get(link) # the link works from any browser (a mail client's)
    assert_equal "302", r.code
    r = b.get("/dashboard")
    assert_equal "200", r.code
    assert_match "Dashboard of #{email}", r.body
    assert_equal "302", Browser.new.get("/dashboard").code, "guests sign in first"
  end

  def test_resend_confirmation_is_signed_in_only
    b, email = new_user
    r = b.form("/confirmations/new", "/confirmations", {})
    assert_equal "302", r.code
    assert_equal 2, wait_for("second confirmation mail") { n = mails.count { |m| m.include?("To: #{email}") }; n >= 2 ? n : nil }
    assert_equal "302", Browser.new.get("/confirmations/new").code
  end

  def test_remember_me_sets_a_persistent_cookie
    b, email = new_user
    b.sign_out
    b.sign_in(email)
    refute_match(/Max-Age=/, b.raw_cookies["session_token"], "without remember me: a browser-session cookie")
    b.sign_out
    b.sign_in(email, remember: true)
    assert_match(/Max-Age=2592000/, b.raw_cookies["session_token"], "remember me: 30 days")
    assert_match "Signed in as", b.home
  end

  def test_password_reset_confirms_the_address
    b, email = new_user
    b.form("/passwords/new", "/passwords", "email" => email)
    path = mail_link(email, "Reset your password", %r{http://[^/\s]+(/passwords/[^/\s]+/edit)})
    token = path.split("/")[2]
    r = b.form(path, "/passwords/#{token}", "_method" => "patch", "password" => "new-password-1",
                                            "password_confirmation" => "new-password-1")
    assert_equal "303", r.code
    c = Browser.new
    assert_equal "302", c.sign_in(email, "new-password-1").code
    assert_equal "200", c.get("/dashboard").code, "the reset link proved the address"
  end

  # A user signed up from an address of its own (sign-up and the magic-link
  # form are rate limited per IP; the other tests sign up from 127.0.0.1).
  def magic_user(net)
    b = Browser.new
    b.extra = { "X-Forwarded-For" => "10.#{net}.#{rand(250)}.#{rand(250)}" }
    email = "m#{SecureRandom.hex(4)}@example.com"
    r = b.sign_up(email)
    raise "sign up failed: #{r.code} #{r.body[0, 300]}" unless r.code == "302"
    [b, email]
  end

  def test_magic_link_signs_in_once
    b, email = magic_user(83)
    b.sign_out
    c = Browser.new
    c.extra = { "X-Forwarded-For" => "10.84.#{rand(250)}.#{rand(250)}" }
    r = c.form("/magic_links/new", "/magic_links", "email" => email)
    assert_equal "302", r.code
    path = mail_link(email, "Your sign-in link", %r{http://[^/\s]+(/magic_links/[^/\s]+)})
    page = c.get(path)
    assert_equal "200", page.code, "opening the link only shows a button (mail scanners fetch links)"
    refute_match "Signed in as", c.home
    r = c.form(path, path, {})
    assert_equal "302", r.code
    assert_match "Signed in as #{email}", c.home
    assert_equal "200", c.get("/dashboard").code, "the link proved the address"
    d = Browser.new
    d.extra = c.extra
    assert_equal "302", d.get(path).code, "a used link is refused"
    assert_match %r{/magic_links/new\z}, d.last["location"]
    # an unknown address gets the same answer and no mail
    e = Browser.new
    e.extra = { "X-Forwarded-For" => "10.85.#{rand(250)}.#{rand(250)}" }
    assert_equal "302", e.form("/magic_links/new", "/magic_links", "email" => "nobody-#{rand(9999)}@example.com").code
  end

  def test_a_magic_link_signs_in_once_under_concurrency
    _b, email = magic_user(86)
    c = Browser.new
    c.extra = { "X-Forwarded-For" => "10.81.#{rand(250)}.1" }
    c.form("/magic_links/new", "/magic_links", "email" => email)
    path = mail_link(email, "Your sign-in link", %r{http://[^/\s]+(/magic_links/[^/\s]+)})
    browsers = (1..4).map do |i|
      x = Browser.new
      x.extra = { "X-Forwarded-For" => "10.82.#{rand(250)}.#{i}" }
      x
    end
    got = race(browsers, path) { |x, t| x.post(path, "authenticity_token" => t) }
    signed_in = browsers.count { |x| x.home.include?("Signed in as") }
    assert_equal 1, signed_in, "one sign-in per link: #{got.inspect}"
  end

  def test_two_factor_setup_challenge_recovery_and_replay
    b, email = new_user
    page = b.get("/two_factor").body
    assert_match "<svg", page, "a QR code"
    secret = page[%r{<code id="otp-secret">([A-Z2-7]+)</code>}, 1]
    refute_nil secret
    assert_match "otpauth://totp/Rusp:#{email.sub("@", "%40")}?secret=#{secret}", page.gsub("&amp;", "&")
    r = b.form("/two_factor", "/two_factor", "code" => "000000")
    assert_equal "302", r.code, "a wrong first code does not turn it on"
    code = totp(secret)
    r = b.form("/two_factor", "/two_factor", "code" => code)
    assert_equal "200", r.code
    codes = r.body.scan(%r{<li><code>([a-z2-9]{5}-[a-z2-9]{5})</code></li>}).flatten
    assert_equal 10, codes.size
    assert_match "Two-factor sign-in is on.", r.body, "flash.now shows on the rendered page"
    assert_match "10 recovery codes", b.get("/two_factor").body

    b.sign_out
    r = b.sign_in(email, remember: true)
    assert_equal "/two_factor/challenge", URI(r["location"]).path, "the password alone does not sign in"
    assert_match "Guest", b.home
    r = b.form("/two_factor/challenge", "/two_factor/challenge", "code" => code)
    assert_equal "422", r.code, "the code used to turn it on cannot be replayed"
    r = b.form("/two_factor/challenge", "/two_factor/challenge", "code" => totp(secret, Time.now.to_i + 30))
    assert_equal "302", r.code
    assert_match "Signed in as #{email}", b.home
    assert_match(/Max-Age=2592000/, b.raw_cookies["session_token"], "remember me carried through the challenge")

    b.sign_out
    b.sign_in(email)
    r = b.form("/two_factor/challenge", "/two_factor/challenge", "code" => codes[0].upcase)
    assert_equal "302", r.code, "a recovery code signs in"
    assert_match "9 recovery codes", b.get("/two_factor").body
    b.sign_out
    b.sign_in(email)
    assert_equal "422", b.form("/two_factor/challenge", "/two_factor/challenge", "code" => codes[0]).code, "once"
    assert_equal "302", Browser.new.get("/two_factor/challenge").code, "no challenge without the password"

    b.form("/two_factor/challenge", "/two_factor/challenge", "code" => codes[1])
    r = b.form("/two_factor", "/two_factor", "_method" => "delete", "password" => "wrong")
    assert_equal "303", r.code
    assert_match "Two-factor sign-in is <strong>on</strong>", b.get("/two_factor").body
    b.form("/two_factor", "/two_factor", "_method" => "delete", "password" => "password123")
    refute_match "is <strong>on</strong>", b.get("/two_factor").body
    b.sign_out
    assert_equal "/", URI(b.sign_in(email)["location"]).path, "off: the password signs in again"
  end

  # GET /auth/github -> the provider's URL; the "provider" approves and
  # sends the browser back with a code for that state.
  def github_sign_in(b, user, tamper_state: false)
    r = b.get("/auth/github")
    assert_equal "302", r.code
    loc = URI(r["location"])
    assert_equal "/login/oauth/authorize", loc.path
    q = URI.decode_www_form(loc.query).to_h
    assert_equal "cid", q["client_id"]
    assert_equal "code", q["response_type"]
    assert_equal "S256", q["code_challenge_method"]
    assert_equal "read:user user:email", q["scope"]
    assert_equal "http://127.0.0.1:#{PORT}/auth/github/callback", q["redirect_uri"]
    code = SecureRandom.hex(6)
    FakeOAuth::CODES[code] = [q["code_challenge"], q["redirect_uri"], user]
    state = tamper_state ? q["state"].reverse : q["state"]
    b.get("/auth/github/callback?code=#{code}&state=#{URI.encode_www_form_component(state)}")
  end

  def test_oauth_sign_up_link_and_sign_in_again
    assert_match "Sign in with GitHub", Browser.new.get("/sign_in").body
    b = Browser.new
    r = github_sign_in(b, "octo")
    assert_equal "302", r.code
    assert_equal "/", URI(r["location"]).path
    assert_match "Signed in as octo@example.com", b.home, "the primary, verified address (from /user/emails)"
    assert_equal "200", b.get("/dashboard").code, "a verified address counts as confirmed"
    b.sign_out
    r = github_sign_in(b, "octo")
    assert_match "Signed in as octo@example.com", b.home, "the identity is found again"

    c = Browser.new
    r = github_sign_in(c, "octo", tamper_state: true)
    assert_equal "/sign_in", URI(r["location"]).path, "a forged state is refused"
    assert_match "Guest", c.home
    r = c.get("/auth/github/callback?code=x&state=y")
    assert_equal "/sign_in", URI(r["location"]).path, "no flow started here"
    r = c.get("/auth/github/callback?error=access_denied&error_description=The+user+said+no")
    assert_equal "/sign_in", URI(r["location"]).path
    assert_match "The user said no", c.get("/sign_in").body
    assert_equal "/sign_in", URI(c.get("/auth/nope")["location"]).path
  end

  def test_oauth_links_only_verified_addresses
    # mona@example.com exists with a password; GitHub says it is not verified
    owner = Browser.new
    owner.sign_up("mona@example.com")
    b = Browser.new
    r = github_sign_in(b, "mona")
    assert_equal "/sign_in", URI(r["location"]).path, "no takeover through an unverified address"
    assert_match "Guest", b.home
    # signed in, the account can be linked explicitly
    r = github_sign_in(owner, "mona")
    assert_match "GitHub account linked", owner.get("/").body
    owner.sign_out
    github_sign_in(owner, "mona")
    assert_match "Signed in as mona@example.com", owner.home
  end

  # Pre-hijacking: someone signs up with another person's address (never
  # confirmed); when the owner later signs in with a provider that has
  # verified it, the account must not stay reachable with that password.
  def test_oauth_claiming_an_unconfirmed_account_resets_it
    squatter = Browser.new
    assert_equal "302", squatter.sign_up("pre@example.com").code
    assert_match "Signed in as pre@example.com", squatter.home
    owner = Browser.new
    github_sign_in(owner, "pre")
    assert_match "Signed in as pre@example.com", owner.home
    assert_match "Guest", squatter.home, "the squatter's session is gone"
    assert_equal "422", Browser.new.sign_in("pre@example.com").code, "and the password with it"
  end

  # The per-IP rate limit alone let many addresses share the work of
  # guessing a code; ten tries per account per 15 minutes, from anywhere.
  def test_two_factor_attempts_are_limited_per_account
    b, email = new_user
    secret = b.get("/two_factor").body[%r{<code id="otp-secret">([A-Z2-7]+)</code>}, 1]
    b.form("/two_factor", "/two_factor", "code" => totp(secret))
    b.sign_out
    b.sign_in(email)
    statuses = (1..11).map do |i|
      b.extra = { "X-Forwarded-For" => "10.9.#{i}.#{rand(250)}" } # a different address each time
      b.form("/two_factor/challenge", "/two_factor/challenge", "code" => "000000").code
    end
    b.extra = {}
    assert_equal ["422"] * 10, statuses.first(10)
    assert_equal "302", statuses.last
    assert_equal "/sign_in", URI(b.last["location"]).path, "locked out: back to the password"
  end

  # Fires one request per browser at once (tokens fetched beforehand, so
  # the POSTs race); answers the status codes.
  def race(browsers, path)
    toks = browsers.map { |x| x.token(path) }
    gate = Queue.new
    threads = browsers.each_with_index.map do |x, i|
      Thread.new do
        gate.pop
        yield(x, toks[i]).code
      end
    end
    browsers.size.times { gate << true }
    threads.map(&:value)
  end

  def two_factor_user
    ip = "10.77.#{rand(250)}.#{rand(250)}"
    b = Browser.new
    b.extra = { "X-Forwarded-For" => ip }
    email = "race#{SecureRandom.hex(4)}@example.com"
    b.sign_up(email)
    secret = b.get("/two_factor").body[%r{<code id="otp-secret">([A-Z2-7]+)</code>}, 1]
    r = b.form("/two_factor", "/two_factor", "code" => totp(secret, Time.now.to_i - 30))
    codes = r.body.scan(%r{<li><code>([a-z2-9]{5}-[a-z2-9]{5})</code></li>}).flatten
    pending = (1..6).map do |i|
      x = Browser.new
      x.extra = { "X-Forwarded-For" => "10.78.#{rand(250)}.#{i}" }
      raise "no challenge" unless URI(x.sign_in(email)["location"]).path == "/two_factor/challenge"
      x
    end
    [secret, codes, pending]
  end

  # A read-then-write consume let two requests with the same code both
  # sign in; the step is now taken by one conditional UPDATE.
  def test_a_totp_code_signs_in_once_under_concurrency
    secret, _codes, pending = two_factor_user
    code = totp(secret)
    got = race(pending, "/two_factor/challenge") do |x, t|
      x.post("/two_factor/challenge", "code" => code, "authenticity_token" => t)
    end
    assert_equal 1, got.count("302"), "exactly one sign-in with one code: #{got.inspect}"
    assert_equal 5, got.count("422")
  end

  def test_a_recovery_code_signs_in_once_under_concurrency
    _secret, codes, pending = two_factor_user
    got = race(pending, "/two_factor/challenge") do |x, t|
      x.post("/two_factor/challenge", "code" => codes[3], "authenticity_token" => t)
    end
    assert_equal 1, got.count("302"), "a recovery code is single use: #{got.inspect}"
  end

  # The reset token is bound to the digest it was mailed with; changing
  # the digest is now conditional on it, so the link works once.
  def test_a_password_reset_link_works_once_under_concurrency
    b, email = new_user
    b.extra = { "X-Forwarded-For" => "10.79.#{rand(250)}.1" }
    b.form("/passwords/new", "/passwords", "email" => email)
    path = mail_link(email, "Reset your password", %r{http://[^/\s]+(/passwords/[^/\s]+/edit)})
    token = path.split("/")[2]
    browsers = (1..4).map do |i|
      x = Browser.new
      x.extra = { "X-Forwarded-For" => "10.80.#{rand(250)}.#{i}" }
      x
    end
    n = 0
    got = race(browsers, path) do |x, t|
      pw = "racer-password-#{n += 1}"
      x.post("/passwords/#{token}", "_method" => "patch", "password" => pw, "password_confirmation" => pw, "authenticity_token" => t)
    end
    assert_equal 1, got.count("303"), "one reset per link: #{got.inspect}"
    assert_equal 3, got.count("302"), "the others are told the link is used"
  end

  def test_generated_app_tests_pass
    out = IO.popen([RUSP, "test"], chdir: APP, err: [:child, :out], &:read)
    assert $?.success?, out
    assert_match(/0 failures, 0 errors/, out)
  end
end
