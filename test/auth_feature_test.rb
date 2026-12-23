# Black-box tests of `facet generate authentication`: a fresh app made by
# `facet new` + the generator (plus one page behind require_confirmed_email),
# built and driven over HTTP: sign up, email confirmation, remember me,
# password reset, two-factor sign-in (TOTP codes computed here with
# OpenSSL, recovery codes, replay refused), and the generated app's own
# tests (`facet test`).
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

ROOT = File.expand_path("..", __dir__)
FACET = File.join(ROOT, "bin/facet")
WORK = File.join(ROOT, "build/auth_feature")
APP = File.join(WORK, "authapp")

unless File.exist?(FACET)
  ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
  abort "could not build bin/facet" unless ok
end
FileUtils.rm_rf(APP)
FileUtils.mkdir_p(WORK)
abort "facet new failed" unless system(FACET, "new", "authapp", chdir: WORK, out: File::NULL)
abort "generate authentication failed" unless system(FACET, "generate", "authentication", chdir: APP, out: File::NULL)
File.write(File.join(APP, "app/controllers/dashboard_controller.rb"), <<~RUBY)
  class DashboardController < ApplicationController
    before_action :require_confirmed_email
    def show
    end
  end
RUBY
FileUtils.mkdir_p(File.join(APP, "app/views/dashboard"))
File.write(File.join(APP, "app/views/dashboard/show.html.erb"), "<h1>Dashboard of <%= current_user.email %></h1>\n")
File.write(File.join(APP, "app/views/pages/home.html.erb"),
           "<h1>Welcome to Authapp</h1>\n<% if authenticated? %><p>Signed in as <%= current_user.email %></p><% else %><p>Guest</p><% end %>\n")
routes = File.read(File.join(APP, "config/routes.rb")).sub("Facet.routes do\n", "Facet.routes do\n  get \"/dashboard\", to: \"dashboard#show\"\n")
File.write(File.join(APP, "config/routes.rb"), routes)
abort "facet build failed" unless system(FACET, "build", chdir: APP, out: File.join(WORK, "build.log"), err: File.join(WORK, "build.log"))
BIN = File.join(APP, "bin/authapp")

PORT = (ENV["FACET_TEST_PORT"] || (8560 + rand(30))).to_i
DIR = Dir.mktmpdir("facet-auth")
LOG = File.join(DIR, "server.log")
MASTER = Process.spawn({ "PORT" => PORT.to_s, "FACET_WORKERS" => "2", "DATABASE_PATH" => File.join(DIR, "auth.sqlite3"),
                         "FACET_MAIL_DELIVERY" => "file", "FACET_ENV" => "production", "SECRET_KEY_BASE" => "a" * 64 },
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

  def initialize
    @cookies = {}
    @raw_cookies = {}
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

  def test_two_factor_setup_challenge_recovery_and_replay
    b, email = new_user
    page = b.get("/two_factor").body
    assert_match "<svg", page, "a QR code"
    secret = page[%r{<code id="otp-secret">([A-Z2-7]+)</code>}, 1]
    refute_nil secret
    assert_match "otpauth://totp/Facet:#{email.sub("@", "%40")}?secret=#{secret}", page.gsub("&amp;", "&")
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

  def test_generated_app_tests_pass
    out = IO.popen([FACET, "test"], chdir: APP, err: [:child, :out], &:read)
    assert $?.success?, out
    assert_match(/0 failures, 0 errors/, out)
  end
end
