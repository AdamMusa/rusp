# Black-box tests of the integrations an app talks to over HTTP
# (lib/rusp/integrations/mail_*, webhooks, sentry), in one app:
#
# - mail delivery through Amazon SES v2, Postmark, Resend, SendGrid and
#   Mailgun (`Rusp.mail_delivery`), against a fake API server here that
#   recomputes SES's AWS Signature Version 4, checks every provider's
#   credentials and decodes what each one received (recipients, Bcc,
#   subject, both parts, the attachment);
# - inbound email webhooks (`Rusp.mailbox_ingress`): Mailgun (HMAC
#   signature, freshness window, replayed tokens), Postmark (HTTP Basic,
#   RawEmail) and SendGrid Inbound Parse (HTTP Basic, multipart, ECDSA
#   P-256 signature made here with OpenSSL), routed to a mailbox;
# - incoming webhook verification (Rusp::Webhook.verify_stripe,
#   verify_github, verify_hmac) with signatures made by OpenSSL;
# - error reports to a fake Sentry (`Rusp.error_reporter :sentry`):
#   the X-Sentry-Auth header and the envelope, sent by the job runner, with
#   no secrets from the request;
# - the binary-size cost: a build without any of these is compared.
#
#   ruby test/integrations_feature_test.rb
# Ports: RUSP_INTEGRATIONS_PORT (default 9640) .. +3.
require "minitest/autorun"
require "net/http"
require "json"
require "socket"
require "timeout"
require "securerandom"
require "openssl"
require "base64"
require "uri"
require "fileutils"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = File.join(ROOT, "build/integrations_feature")
APP = File.join(WORK, "intapp")
BASE = (ENV["RUSP_INTEGRATIONS_PORT"] || 9640).to_i
API_PORT = BASE
SENTRY_PORT = BASE + 1
PORT = BASE + 2

unless File.exist?(RUSP)
  ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
  abort "could not build bin/rusp" unless ok
end

def sh!(*cmd, chdir:, log: File::NULL)
  abort "failed: #{cmd.join(" ")} (see #{log})" unless system(*cmd, chdir: chdir, out: log, err: log)
end

def write(rel, text)
  path = File.join(APP, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
end

FileUtils.rm_rf(APP)
FileUtils.mkdir_p(WORK)
sh!(RUSP, "new", "intapp", chdir: WORK)
sh!(RUSP, "generate", "model", "Note", "title:string", "body:text", chdir: APP)
# The same app before any integration: the baseline for the size check.
sh!(RUSP, "build", chdir: APP, log: File.join(WORK, "build-base.log"))
BASE_SIZE = File.size(File.join(APP, "bin/intapp"))

write("config/application.rb", File.read(File.join(APP, "config/application.rb")) + <<~'RUBY')
  Rusp.mail_delivery :ses, region: "us-east-1"
  Rusp.mail_delivery :postmark, api_token: "pm-server-token"
  Rusp.mail_delivery :resend
  Rusp.mail_delivery :sendgrid
  Rusp.mail_delivery :mailgun, domain: "mg.example.com"
  Rusp.mailbox_routing :all, to: :inbox
  Rusp.mailbox_ingress :mailgun
  Rusp.mailbox_ingress :postmark
  Rusp.mailbox_ingress :sendgrid
  Rusp.error_reporter :sentry, every: 1
RUBY
write("app/mailers/notice_mailer.rb", <<~'RUBY')
  class NoticeMailer < Rusp::Mailer
    default from: "Shop <shop@example.com>"

    def notice(to)
      attachments["report.csv"] = "a,b\n1,2\n"
      mail to: to, cc: "cc@example.com", bcc: "hidden@example.com", reply_to: "help@example.com",
           subject: "Order shipped", body: "Plain text body", html: "<p>HTML body</p>"
    end
  end
RUBY
write("app/mailboxes/inbox_mailbox.rb", <<~'RUBY')
  class InboxMailbox < Rusp::Mailbox
    def process
      Note.create!(title: mail.subject.to_s, body: mail.text_body.to_s)
    end
  end
RUBY
write("app/controllers/mails_controller.rb", <<~'RUBY')
  class MailsController < ApplicationController
    skip_forgery_protection

    def create
      ENV["RUSP_MAIL_DELIVERY"] = params[:via].to_s
      begin
        NoticeMailer.new.notice(params[:to].to_s).deliver_now
        render plain: "sent"
      rescue Rusp::Error => e
        render plain: e.message, status: 502
      end
    end
  end
RUBY
write("app/controllers/notes_controller.rb", <<~'RUBY')
  class NotesController < ApplicationController
    def count
      render plain: Note.where(title: params[:title].to_s).count.to_s
    end
  end
RUBY
write("app/controllers/hooks_controller.rb", <<~'RUBY')
  class HooksController < ApplicationController
    skip_forgery_protection

    def stripe
      answer(Rusp::Webhook.verify_stripe(request, "whsec_test"))
    end

    def github
      answer(Rusp::Webhook.verify_github(request, "gh-secret"))
    end

    def generic
      answer(Rusp::Webhook.verify_hmac(request, "gen-secret", header: "X-Signature", prefix: "sha256=",
                                        timestamp_header: "X-Timestamp", template: "{timestamp}.{body}"))
    end

    def shopify
      answer(Rusp::Webhook.verify_hmac(request, "shop-secret", header: "X-Shopify-Hmac-Sha256", encoding: "base64"))
    end

    private

    def answer(ok)
      render plain: ok ? "ok" : "bad signature", status: ok ? 200 : 400
    end
  end
RUBY
write("app/controllers/boom_controller.rb", <<~'RUBY')
  class BoomController < ApplicationController
    def show
      raise ArgumentError, "kaboom in the boom action"
    end

    def reset
      raise ArgumentError, "kaboom in the reset action"
    end
  end
RUBY
# (added to the routes rusp new wrote, its tools' mounts among them: the
# app differs from the baseline by the integrations only)
write("config/routes.rb", File.read(File.join(APP, "config/routes.rb")).sub("Rusp.routes do\n", <<~'RUBY'))
  Rusp.routes do
    post "/mails", to: "mails#create"
    get "/notes/count", to: "notes#count"
    post "/hooks/stripe", to: "hooks#stripe"
    post "/hooks/github", to: "hooks#github"
    post "/hooks/generic", to: "hooks#generic"
    post "/hooks/shopify", to: "hooks#shopify"
    get "/boom", to: "boom#show"
    get "/reset/:token/edit", to: "boom#reset"
RUBY
sh!(RUSP, "build", chdir: APP, log: File.join(WORK, "build.log"))
BIN = File.join(APP, "bin/intapp")
FULL_SIZE = File.size(BIN)

AWS_ID = "AKIDRUSPTEST"
AWS_SECRET = "rusp/aws/secret+key"
SG_KEY = OpenSSL::PKey::EC.generate("prime256v1")
SG_PUB = Base64.strict_encode64(SG_KEY.public_to_der)
MG_SIGNING = "mailgun-signing-key"
MAILBOX_PW = "ingress-pw-#{SecureRandom.hex(4)}"

# ---- a fake for every mail API: records [provider, ok?, detail] -----------------

module FakeAPI
  SEEN = Queue.new

  def self.hmac(k, d) = OpenSSL::HMAC.digest("SHA256", k, d)

  # Recomputes the SigV4 signature from what arrived.
  def self.sigv4_ok?(verb, path, headers, body)
    m = headers["authorization"].to_s.match(%r{\AAWS4-HMAC-SHA256 Credential=#{AWS_ID}/(\d{8})/us-east-1/ses/aws4_request, SignedHeaders=([^,]+), Signature=(\h{64})\z})
    return false unless m
    signed = m[2].split(";")
    return false unless (%w[host x-amz-date x-amz-content-sha256 content-type] - signed).empty?
    return false unless headers["x-amz-content-sha256"] == Digest::SHA256.hexdigest(body)
    creq = "#{verb}\n#{path}\n\n" + signed.map { |n| "#{n}:#{headers[n].to_s.strip}\n" }.join + "\n#{m[2]}\n#{Digest::SHA256.hexdigest(body)}"
    sts = "AWS4-HMAC-SHA256\n#{headers["x-amz-date"]}\n#{m[1]}/us-east-1/ses/aws4_request\n#{Digest::SHA256.hexdigest(creq)}"
    k = hmac(hmac(hmac(hmac("AWS4" + AWS_SECRET, m[1]), "us-east-1"), "ses"), "aws4_request")
    OpenSSL.fixed_length_secure_compare(OpenSSL::HMAC.hexdigest("SHA256", k, sts), m[3])
  end

  def self.handle(verb, path, headers, body)
    case path
    when "/v2/email/outbound-emails"
      ok = sigv4_ok?(verb, path, headers, body)
      j = JSON.parse(body)
      SEEN << ["ses", ok, j]
      ok ? [200, '{"MessageId":"ses-1"}'] : [403, '{"message":"SignatureDoesNotMatch"}']
    when "/email"
      ok = headers["x-postmark-server-token"] == "pm-server-token" && !body.include?("reject@")
      SEEN << ["postmark", ok, JSON.parse(body)]
      ok ? [200, '{"ErrorCode":0,"MessageID":"pm-1"}'] : [401, '{"ErrorCode":10,"Message":"bad token"}']
    when "/emails"
      ok = headers["authorization"] == "Bearer re_test_key"
      SEEN << ["resend", ok, JSON.parse(body)]
      ok ? [200, '{"id":"re-1"}'] : [401, '{"message":"API key is invalid"}']
    when "/v3/mail/send"
      ok = headers["authorization"] == "Bearer SG.test"
      SEEN << ["sendgrid", ok, JSON.parse(body)]
      ok ? [202, ""] : [401, '{"errors":[{"message":"denied"}]}']
    when "/v3/mg.example.com/messages.mime"
      ok = headers["authorization"] == "Basic " + Base64.strict_encode64("api:key-mailgun")
      boundary = headers["content-type"].to_s[/boundary=(.+)\z/, 1].to_s
      parts = {}
      body.split("--#{boundary}").each do |p|
        name = p[/name="([^"]+)"/, 1]
        next unless name
        parts[name] = p.split("\r\n\r\n", 2)[1].to_s.chomp("\r\n")
      end
      SEEN << ["mailgun", ok, parts]
      ok ? [200, '{"id":"<mg-1>","message":"Queued"}'] : [401, "Forbidden"]
    else
      [404, "{}"]
    end
  end
end

def serve(port)
  server = TCPServer.new("127.0.0.1", port)
  Thread.new do
    loop do
      c = server.accept
      Thread.new(c) do |s|
        begin
          verb, target = s.gets("\r\n").to_s.split(" ")
          headers = {}
          dup_host = false
          while (h = s.gets("\r\n")) && h != "\r\n"
            k, v = h.split(":", 2)
            dup_host = true if k.downcase == "host" && headers.key?("host")
            headers[k.downcase] = v.to_s.strip
          end
          body = headers["content-length"] ? s.read(headers["content-length"].to_i).to_s : ""
          status, out = dup_host ? [400, "duplicate Host"] : yield(verb, target, headers, body)
          s.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{out.bytesize}\r\nConnection: close\r\n\r\n#{out}")
        rescue StandardError => e
          warn "fake server #{port}: #{e.class}: #{e.message}"
        ensure
          s.close rescue nil
        end
      end
    end
  end
end

serve(API_PORT) { |verb, target, headers, body| FakeAPI.handle(verb, target, headers, body) }

SENTRY = Queue.new
serve(SENTRY_PORT) do |verb, target, headers, body|
  SENTRY << [verb, target, headers, body]
  [200, '{"id":"x"}']
end

DIR = Dir.mktmpdir("rusp-integrations")
LOG = File.join(DIR, "server.log")
API = "http://127.0.0.1:#{API_PORT}"
MASTER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "2", "RUSP_ENV" => "production",
                         "DATABASE_PATH" => File.join(DIR, "int.sqlite3"), "SECRET_KEY_BASE" => "x" * 64,
                         "SES_ENDPOINT" => API, "AWS_ACCESS_KEY_ID" => AWS_ID, "AWS_SECRET_ACCESS_KEY" => AWS_SECRET,
                         "POSTMARK_API_BASE" => API, "RESEND_API_KEY" => "re_test_key", "RESEND_API_BASE" => API,
                         "SENDGRID_API_KEY" => "SG.test", "SENDGRID_API_BASE" => API,
                         "MAILGUN_API_KEY" => "key-mailgun", "MAILGUN_API_BASE" => API,
                         "MAILGUN_INGRESS_SIGNING_KEY" => MG_SIGNING, "RUSP_MAILBOX_PASSWORD" => MAILBOX_PW,
                         "SENDGRID_INBOUND_PUBLIC_KEY" => SG_PUB,
                         "SENTRY_DSN" => "http://sentrypub@127.0.0.1:#{SENTRY_PORT}/42", "SENTRY_RELEASE" => "v9",
                         "RUSP_HOST" => "https://shop.example.com" },
                       [BIN, BIN], out: LOG, err: LOG, chdir: DIR)
Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
  FileUtils.rm_rf(DIR)
end
Timeout.timeout(30) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue SystemCallError
    sleep 0.1
    retry
  end
end

def http(verb, path, body: nil, headers: {}, auth: nil)
  Net::HTTP.start("127.0.0.1", PORT, read_timeout: 30) do |h|
    req = (verb == "GET" ? Net::HTTP::Get : Net::HTTP::Post).new(path)
    headers.each { |k, v| req[k] = v }
    req.basic_auth(*auth) if auth
    req.body = body if body
    h.request(req)
  end
end

def wait_for(what, timeout = 15)
  Timeout.timeout(timeout, Minitest::Assertion, "timed out waiting for #{what}") do
    loop do
      v = yield
      return v if v
      sleep 0.1
    end
  end
end

def notes(title) = http("GET", "/notes/count?title=#{URI.encode_www_form_component(title)}").body.to_i

def raw_mail(subject)
  "From: Ada <ada@example.org>\r\nTo: inbox@example.com\r\nSubject: #{subject}\r\nMessage-ID: <#{SecureRandom.hex(6)}@x>\r\n" \
    "Content-Type: text/plain\r\n\r\nHello from #{subject}\r\n"
end

class IntegrationsFeatureTest < Minitest::Test
  def deliver(via, to: "Bob Smith <bob@example.com>")
    FakeAPI::SEEN.clear
    res = http("POST", "/mails", body: URI.encode_www_form("via" => via, "to" => to),
                                 headers: { "Content-Type" => "application/x-www-form-urlencoded" })
    [res, FakeAPI::SEEN.empty? ? nil : FakeAPI::SEEN.pop]
  end

  def test_ses_v2_raw_message_with_sigv4
    res, seen = deliver("ses")
    assert_equal "200", res.code, res.body
    assert_equal "ses", seen[0]
    assert seen[1], "SigV4 signature verifies"
    j = seen[2]
    assert_equal "Shop <shop@example.com>", j["FromEmailAddress"]
    assert_equal ["bob@example.com"], j["Destination"]["ToAddresses"]
    assert_equal ["cc@example.com"], j["Destination"]["CcAddresses"]
    assert_equal ["hidden@example.com"], j["Destination"]["BccAddresses"]
    raw = Base64.strict_decode64(j["Content"]["Raw"]["Data"])
    assert_match(/^Subject: Order shipped\r$/, raw)
    refute_match(/hidden@example\.com/, raw, "Bcc is not a header of the raw message")
    assert_includes raw, "<p>HTML body</p>"
    assert_includes raw, Base64.strict_encode64("a,b\n1,2\n")
  end

  def test_postmark
    res, seen = deliver("postmark")
    assert_equal "200", res.code, res.body
    j = seen[2]
    assert seen[1]
    assert_equal "Bob Smith <bob@example.com>", j["To"]
    assert_equal "hidden@example.com", j["Bcc"]
    assert_equal "help@example.com", j["ReplyTo"]
    assert_equal "Order shipped", j["Subject"]
    assert_equal "<p>HTML body</p>", j["HtmlBody"]
    assert_equal "Plain text body", j["TextBody"]
    assert_equal "outbound", j["MessageStream"]
    assert_equal [{ "Name" => "report.csv", "Content" => Base64.strict_encode64("a,b\n1,2\n"), "ContentType" => "text/csv" }], j["Attachments"]
  end

  def test_resend
    res, seen = deliver("resend")
    assert_equal "200", res.code, res.body
    j = seen[2]
    assert seen[1]
    assert_equal ["Bob Smith <bob@example.com>"], j["to"]
    assert_equal ["hidden@example.com"], j["bcc"]
    assert_equal "<p>HTML body</p>", j["html"]
    assert_equal "report.csv", j["attachments"][0]["filename"]
  end

  def test_sendgrid
    res, seen = deliver("sendgrid")
    assert_equal "200", res.code, res.body
    j = seen[2]
    assert seen[1]
    pz = j["personalizations"][0]
    assert_equal [{ "email" => "bob@example.com", "name" => "Bob Smith" }], pz["to"]
    assert_equal [{ "email" => "hidden@example.com" }], pz["bcc"]
    assert_equal({ "email" => "shop@example.com", "name" => "Shop" }, j["from"])
    assert_equal %w[text/plain text/html], j["content"].map { |c| c["type"] }
    assert_equal "attachment", j["attachments"][0]["disposition"]
  end

  def test_mailgun_mime
    res, seen = deliver("mailgun")
    assert_equal "200", res.code, res.body
    parts = seen[2]
    assert seen[1]
    assert_equal "bob@example.com,cc@example.com,hidden@example.com", parts["to"]
    assert_match(/^Subject: Order shipped\r$/, parts["message"])
  end

  def test_provider_errors_name_the_status_not_the_key
    res, seen = deliver("postmark", to: "reject@example.com")
    assert_equal "postmark", seen[0]
    assert_equal "502", res.code
    assert_match(/\APostmark: HTTP 401: /, res.body)
    refute_includes res.body, "pm-server-token"
    res, = deliver("nosuch")
    assert_equal "200", res.code, "an unknown delivery falls back to logging"
  end

  # ---- inbound -----------------------------------------------------------------

  def mailgun_post(subject, ts: Time.now.to_i, token: SecureRandom.hex(25), key: MG_SIGNING)
    sig = OpenSSL::HMAC.hexdigest("SHA256", key, "#{ts}#{token}")
    http("POST", "/rusp/mailbox/mailgun/inbound_emails/mime",
         body: URI.encode_www_form("body-mime" => raw_mail(subject), "timestamp" => ts.to_s, "token" => token, "signature" => sig),
         headers: { "Content-Type" => "application/x-www-form-urlencoded" })
  end

  def test_mailgun_inbound
    token = SecureRandom.hex(25)
    assert_equal "204", mailgun_post("mg-good", token: token).code
    wait_for("the mailbox processed the Mailgun message") { notes("mg-good") == 1 }
    assert_equal "204", mailgun_post("mg-good", token: token).code, "a replayed token is accepted..."
    sleep 1
    assert_equal 1, notes("mg-good"), "...but not stored again"
    assert_equal "401", mailgun_post("mg-bad", key: "wrong").code
    assert_equal "401", mailgun_post("mg-old", ts: Time.now.to_i - 600).code
    assert_equal "401", http("POST", "/rusp/mailbox/mailgun/inbound_emails/mime", body: "body-mime=x",
                             headers: { "Content-Type" => "application/x-www-form-urlencoded" }).code
  end

  def test_postmark_inbound
    body = JSON.generate("From" => "ada@example.org", "Subject" => "pm-in", "RawEmail" => raw_mail("pm-in"))
    h = { "Content-Type" => "application/json" }
    assert_equal "401", http("POST", "/rusp/mailbox/postmark/inbound_emails", body: body, headers: h).code
    assert_equal "401", http("POST", "/rusp/mailbox/postmark/inbound_emails", body: body, headers: h, auth: ["actionmailbox", "nope"]).code
    assert_equal "422", http("POST", "/rusp/mailbox/postmark/inbound_emails", body: '{"Subject":"x"}', headers: h,
                             auth: ["actionmailbox", MAILBOX_PW]).code
    assert_equal "204", http("POST", "/rusp/mailbox/postmark/inbound_emails", body: body, headers: h, auth: ["actionmailbox", MAILBOX_PW]).code
    wait_for("the mailbox processed the Postmark message") { notes("pm-in") == 1 }
  end

  def sendgrid_post(subject, sign: true, ts: Time.now.to_i, tamper: false)
    b = "----sg#{SecureRandom.hex(4)}"
    body = "--#{b}\r\nContent-Disposition: form-data; name=\"to\"\r\n\r\ninbox@example.com\r\n" \
           "--#{b}\r\nContent-Disposition: form-data; name=\"email\"\r\n\r\n#{raw_mail(subject)}\r\n--#{b}--\r\n"
    h = { "Content-Type" => "multipart/form-data; boundary=#{b}" }
    if sign
      sig = SG_KEY.sign(OpenSSL::Digest.new("SHA256"), ts.to_s + body)
      h["X-Twilio-Email-Event-Webhook-Signature"] = Base64.strict_encode64(sig)
      h["X-Twilio-Email-Event-Webhook-Timestamp"] = ts.to_s
    end
    body = body.sub("inbox@", "other@") if tamper
    http("POST", "/rusp/mailbox/sendgrid/inbound_emails", body: body, headers: h, auth: ["actionmailbox", MAILBOX_PW])
  end

  def test_sendgrid_inbound
    assert_equal "204", sendgrid_post("sg-in").code
    wait_for("the mailbox processed the SendGrid message") { notes("sg-in") == 1 }
    assert_equal "401", sendgrid_post("sg-unsigned", sign: false).code
    assert_equal "401", sendgrid_post("sg-tampered", tamper: true).code
    assert_equal "401", sendgrid_post("sg-old", ts: Time.now.to_i - 3600).code
  end

  # ---- incoming webhook verification --------------------------------------------

  def test_stripe_webhook
    body = '{"id":"evt_1","type":"invoice.paid"}'
    t = Time.now.to_i
    sig = OpenSSL::HMAC.hexdigest("SHA256", "whsec_test", "#{t}.#{body}")
    h = { "Content-Type" => "application/json" }
    assert_equal "200", http("POST", "/hooks/stripe", body: body, headers: h.merge("Stripe-Signature" => "t=#{t},v1=#{sig}")).code
    assert_equal "200", http("POST", "/hooks/stripe", body: body, headers: h.merge("Stripe-Signature" => "t=#{t},v1=#{"ab" * 32},v1=#{sig}")).code
    assert_equal "400", http("POST", "/hooks/stripe", body: body + " ", headers: h.merge("Stripe-Signature" => "t=#{t},v1=#{sig}")).code
    old = t - 400
    osig = OpenSSL::HMAC.hexdigest("SHA256", "whsec_test", "#{old}.#{body}")
    assert_equal "400", http("POST", "/hooks/stripe", body: body, headers: h.merge("Stripe-Signature" => "t=#{old},v1=#{osig}")).code
    assert_equal "400", http("POST", "/hooks/stripe", body: body, headers: h).code
  end

  def test_github_and_generic_webhooks
    body = '{"action":"opened"}'
    sig = "sha256=" + OpenSSL::HMAC.hexdigest("SHA256", "gh-secret", body)
    assert_equal "200", http("POST", "/hooks/github", body: body, headers: { "X-Hub-Signature-256" => sig }).code
    assert_equal "400", http("POST", "/hooks/github", body: body, headers: { "X-Hub-Signature-256" => sig.sub(/.\z/, "0") }).code
    t = Time.now.to_i.to_s
    gsig = "sha256=" + OpenSSL::HMAC.hexdigest("SHA256", "gen-secret", "#{t}.#{body}")
    assert_equal "200", http("POST", "/hooks/generic", body: body, headers: { "X-Signature" => gsig, "X-Timestamp" => t }).code
    assert_equal "400", http("POST", "/hooks/generic", body: body, headers: { "X-Signature" => gsig, "X-Timestamp" => (t.to_i + 1).to_s }).code
    ssig = Base64.strict_encode64(OpenSSL::HMAC.digest("SHA256", "shop-secret", body))
    assert_equal "200", http("POST", "/hooks/shopify", body: body, headers: { "X-Shopify-Hmac-Sha256" => ssig }).code
    assert_equal "400", http("POST", "/hooks/shopify", body: body, headers: { "X-Shopify-Hmac-Sha256" => "x" + ssig[1..] }).code
  end

  # ---- Sentry ------------------------------------------------------------------

  def test_sentry_error_report
    assert_equal "500", http("GET", "/boom?password=hunter2&page=3").code
    verb, target, headers, body = wait_for("an envelope at the fake Sentry", 20) do
      found = nil
      found = SENTRY.pop until SENTRY.empty? || (found && found[3].include?("kaboom"))
      found && found[3].include?("kaboom") ? found : nil
    end
    assert_equal "POST", verb
    assert_equal "/api/42/envelope/", target
    assert_match(/\ASentry sentry_version=7, sentry_client=rusp\/[\w.]+, sentry_key=sentrypub\z/, headers["x-sentry-auth"])
    assert_equal "application/x-sentry-envelope", headers["content-type"]
    head, item, payload = body.split("\n", 3)
    item = JSON.parse(item)
    assert_equal "event", item["type"]
    event = JSON.parse(payload.chomp)
    assert_equal payload.chomp.bytesize, item["length"]
    assert_equal JSON.parse(head)["event_id"], event["event_id"]
    assert_match(/\A\h{32}\z/, event["event_id"])
    ex = event["exception"]["values"][0]
    assert_equal "ArgumentError", ex["type"]
    assert_equal "kaboom in the boom action", ex["value"]
    assert_equal "GET", event["request"]["method"]
    assert_equal "https://shop.example.com/boom", event["request"]["url"]
    assert_equal "production", event["environment"]
    assert_equal "v9", event["release"]
    refute_includes body, "hunter2", "secret query values never leave"
    assert_operator event["extra"]["occurrences"], :>=, 1
  end

  # A credential in the path (a reset token, a signed id) never reaches
  # the error service: the path's token-like segments are filtered.
  def test_sentry_error_report_filters_tokens_in_the_path
    token = "Xk9" + SecureRandom.urlsafe_base64(24).tr("-_", "Ab")
    assert_equal "500", http("GET", "/reset/#{token}/edit?token=#{token}&x=1").code
    _, _, _, body = wait_for("the reset envelope at the fake Sentry", 20) do
      found = nil
      found = SENTRY.pop until SENTRY.empty? || (found && found[3].include?("kaboom in the reset"))
      found && found[3].include?("kaboom in the reset") ? found : nil
    end
    refute_includes body, token, "a token in the path left for the error service"
    event = JSON.parse(body.split("\n", 3)[2].chomp)
    assert_equal "https://shop.example.com/reset/[FILTERED]/edit", event["request"]["url"]
  end

  def test_binary_size
    added = FULL_SIZE - BASE_SIZE
    puts "\n  integrations binary: #{BASE_SIZE} bytes without, #{FULL_SIZE} with every integration (+#{added})"
    assert_operator added, :>, 0
  end
end
