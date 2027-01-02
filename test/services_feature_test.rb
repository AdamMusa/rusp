# Black-box tests of the application services, against examples/services
# (generated with `rusp new services` + `rusp generate authentication`):
# authentication, policies and gates, events and listeners (sync and
# queued), notifications (database, mail, broadcast), instrumentation,
# queues/priorities/unique jobs/retries/discards/callbacks, the jobs
# dashboard, the scheduler (at most once per tick across a runner crash,
# time zones, overlap prevention), presence across worker processes, the
# SQLite cache shared by every worker, job batches, outgoing webhooks and
# the webhook / Slack / custom notification channels (against a receiver
# in this process that checks the signatures).
#
#   ruby test/services_feature_test.rb [examples/services/bin/services]
#
# Builds the example first when its binary is missing or older than its
# sources or the framework.
require "minitest/autorun"
require_relative "support/engine"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "securerandom"
require "base64"
require "digest"
require "uri"
require "zlib"
require "openssl"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/services")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/services"))

def services_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.rb")) +
         [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if RuspTestEngine.compile? && services_stale?
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", chdir: APP_DIR, out: File::NULL)
end

PORT = (ENV["RUSP_TEST_PORT"] || (8460 + rand(30))).to_i
HOOK_PORT = PORT + 1
DIR = Dir.mktmpdir("rusp-services")

# The other end of outgoing webhooks: records every request; /flaky
# answers 500 the first time.
module HookReceiver
  REQUESTS = []
  FLAKY = { "n" => 0 }
  SERVER = TCPServer.new("127.0.0.1", HOOK_PORT)
  Thread.new do
    loop do
      c = SERVER.accept
      begin
        verb, target = c.gets.to_s.split(" ")
        headers = {}
        while (h = c.gets) && h != "\r\n"
          k, v = h.split(":", 2)
          headers[k.downcase] = v.to_s.strip
        end
        body = headers["content-length"] ? c.read(headers["content-length"].to_i) : ""
        code = 200
        if target == "/flaky"
          FLAKY["n"] += 1
          code = 500 if FLAKY["n"] == 1
        end
        REQUESTS << { "verb" => verb, "path" => target, "headers" => headers, "body" => body, "code" => code }
        c.write("HTTP/1.1 #{code} X\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
      rescue StandardError => e
        warn "hook receiver: #{e.message}"
      ensure
        c.close
      end
    end
  end
end
LOG = File.join(DIR, "server.log")
# RUSP_WORKER_SOCKETS=3: a worker with three WebSockets is full and the
# next one accepts, so the presence test's sockets reach other workers
# (elastic workers would otherwise keep this light load on one).
# RUSP_ELASTIC=0, RUSP_SHARED_CONNECTIONS=0: the page cache is each worker's
# own, and its test reads it twice on one keep-alive connection; a
# connection moved to another worker, as a loaded machine has them, would
# read the other copy (a miss: a second render).
MASTER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "4", "RUSP_WORKER_SOCKETS" => "3",
                         "RUSP_ELASTIC" => "0", "RUSP_SHARED_CONNECTIONS" => "0",
                         "DATABASE_PATH" => File.join(DIR, "services.sqlite3"),
                         "RUSP_MAIL_DELIVERY" => "file", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64,
                         "RUSP_DEMO" => "1", "RUSP_JOBS_DASHBOARD" => "1", "RUSP_JOBS_PASSWORD" => "jobs-secret", "RUSP_LOG_SQL" => "1",
                         "RUSP_QUEUES" => "critical,default,mailers,notifications,events,maintenance,webhooks,mailboxes",
                         "RUSP_MAILBOX_PASSWORD" => "relay-secret",
                         "HOOK_URL" => "http://127.0.0.1:#{HOOK_PORT}", "RUSP_WEBHOOK_ALLOW_PRIVATE" => "1" },
                       *RuspTestEngine.command(APP_DIR, BIN), out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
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

def http(verb, path, body: nil, headers: {}, auth: true)
  r = Net::HTTP.const_get(verb.capitalize).new(path)
  r.basic_auth("ops", "jobs-secret") if auth && path.start_with?("/rusp/jobs")
  headers.each { |k, v| r[k] = v }
  if body
    r["Content-Type"] = "application/json"
    r.body = JSON.generate(body)
  end
  Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
end

def json(verb, path, body: nil, headers: {})
  JSON.parse(http(verb, path, body: body || {}, headers: headers).body)
end

def stats(post_id = 0)
  JSON.parse(http("Get", "/api/demo/stats?post_id=#{post_id}").body)
end

def dashboard
  JSON.parse(http("Get", "/rusp/jobs").body)
end

def wait_for(what, timeout = 10)
  v = nil
  Timeout.timeout(timeout, Minitest::Assertion, "timed out waiting for #{what}") do
    until (v = yield)
      sleep 0.1
    end
  end
  v
end

def mails
  Dir.glob(File.join(DIR, "tmp/mails/*.eml")).map { |f| File.read(f) }
end

# A tiny browser: cookies, CSRF tokens, no automatic redirects.
class Browser
  attr_reader :last, :cookies

  def initialize
    @cookies = {}
  end

  def get(path, headers = {})
    r = Net::HTTP::Get.new(path)
    headers.each { |k, v| r[k] = v }
    req(r)
  end

  def post(path, form, headers = {})
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    headers.each { |k, v| r[k] = v }
    req(r)
  end

  def req(r)
    r["Cookie"] = cookie_header unless @cookies.empty?
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
    (res.get_fields("set-cookie") || []).each do |c|
      k, v = c.split(";").first.split("=", 2)
      c.include?("Max-Age=0") || v.to_s.empty? ? @cookies.delete(k) : @cookies[k] = v
    end
    @last = res
  end

  def cookie_header
    @cookies.map { |k, v| "#{k}=#{v}" }.join("; ")
  end

  def token(path)
    get(path).body[/name="authenticity_token" value="([^"]+)"/, 1] ||
      @last.body[/name="csrf-token" content="([^"]+)"/, 1]
  end

  def sign_up(email, password = "password123")
    t = token("/sign_up")
    post("/sign_up", "authenticity_token" => t, "user[email]" => email, "user[password]" => password,
                     "user[password_confirmation]" => password)
  end

  def sign_in(email, password = "password123")
    t = token("/sign_in")
    post("/sign_in", "authenticity_token" => t, "email" => email, "password" => password)
  end

  def create_post(title, body = "text")
    t = token("/posts/new")
    post("/posts", "authenticity_token" => t, "post[title]" => title, "post[body]" => body)
    URI(@last["location"].to_s).path.split("/").last.to_i
  end
end

def new_user(prefix = "u")
  b = Browser.new
  email = "#{prefix}#{SecureRandom.hex(3)}@example.com"
  r = b.sign_up(email)
  raise "sign up failed: #{r.code} #{r.body[0, 300]}" unless r.code == "302"
  [b, email]
end

# A minimal RFC 6455 client speaking the actioncable-v1-json subprotocol (as in
# test/api_cable_test.rb), sending the browser's cookies.
class WSClient
  def initialize(path, cookie = nil)
    @sock = TCPSocket.new("127.0.0.1", PORT)
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    @sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n" +
                (cookie ? "Cookie: #{cookie}\r\n" : "") + "\r\n")
    @status = @sock.gets("\r\n")
    while (l = @sock.gets("\r\n")) && l != "\r\n"
    end
    @buf = +"".b
    @pending = []
  end

  def send_frame(text)
    payload = text.b
    mask = SecureRandom.random_bytes(4).bytes
    f = [0x81].pack("C")
    n = payload.bytesize
    f << (n < 126 ? [0x80 | n].pack("C") : [0x80 | 126, n].pack("Cn"))
    f << mask.pack("C*")
    f << payload.bytes.each_with_index.map { |b, i| b ^ mask[i % 4] }.pack("C*")
    @sock.write(f)
  end

  def json(obj)
    send_frame(JSON.generate(obj))
  end

  def read_frame(timeout)
    Timeout.timeout(timeout) do
      need = lambda { |n| @buf << @sock.readpartial(65_536).b while @buf.bytesize < n }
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

  # The next cable message (not a ping), or nil.
  def message(timeout = 5)
    return @pending.shift unless @pending.empty?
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

  # The next message matching the block; others are kept for later.
  def wait_message(timeout = 5)
    deadline = Time.now + timeout
    skipped = []
    while Time.now < deadline
      m = message(deadline - Time.now)
      break if m.nil?
      if yield(m)
        @pending = skipped + @pending
        return m
      end
      skipped << m
    end
    @pending = skipped + @pending
    nil
  end

  # Subscribes; answers the confirm/reject message. Messages that arrive
  # before it (presence_state, diffs) stay queued.
  def subscribe(identifier)
    json(command: "subscribe", identifier: identifier)
    wait_message { |m| %w[confirm_subscription reject_subscription].include?(m["type"]) }
  end

  def close
    @sock.close
  rescue IOError
    nil
  end
end

class ServicesTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent! # sign-in rate limit is shared; the rate-limit test runs last

  # ---- authentication ----------------------------------------------------------------

  def test_auth_sign_up_sign_out_sign_in
    b = Browser.new
    email = "ada#{SecureRandom.hex(3)}@example.com"
    r = b.sign_up(email.upcase)
    assert_equal "302", r.code
    assert b.cookies.key?("session_token"), "signed session cookie set"
    page = b.get("/posts").body
    assert_match "Signed in as #{email}", page, "email normalized"
    t = b.token("/posts")
    assert_equal "303", b.post("/sign_out", "authenticity_token" => t, "_method" => "delete").code
    assert_match "Sign in</a> or", b.get("/posts").body
    r = b.sign_in(email, "wrong-password")
    assert_equal "422", r.code
    assert_match "Try another email address or password.", r.body
    assert_equal "302", b.sign_in(email).code
    assert_match "Signed in as", b.get("/posts").body
  end

  def test_auth_sign_up_validations
    _, taken = new_user
    b = Browser.new
    r = b.sign_up("x#{SecureRandom.hex(2)}@example.com", "short")
    assert_equal "422", r.code
    assert_match "Password is too short", r.body
    t = b.token("/sign_up")
    r = b.post("/sign_up", "authenticity_token" => t, "user[email]" => "y#{SecureRandom.hex(2)}@example.com",
                           "user[password]" => "password123", "user[password_confirmation]" => "password124")
    assert_equal "422", r.code
    assert_match "doesn&#39;t match", r.body
    assert_equal "422", b.sign_up(taken).code
    assert_match "has already been taken", b.last.body
    assert_equal "422", Browser.new.post("/sign_up", "user[email]" => "z@example.com", "user[password]" => "password123").code,
                 "CSRF-protected"
  end

  def test_auth_require_authentication_and_return_to
    b, email = new_user
    t = b.token("/posts")
    b.post("/sign_out", "authenticity_token" => t, "_method" => "delete")
    r = b.get("/posts/new")
    assert_equal "302", r.code
    assert_equal "/sign_in", URI(r["location"]).path
    r = b.sign_in(email)
    assert_equal "/posts/new", URI(r["location"]).path, "back where they were going"
    assert_equal "200", b.get("/posts/new").code
  end

  def test_auth_forged_session_cookie
    b, = new_user
    forged = Browser.new
    forged.cookies["session_token"] = b.cookies["session_token"].sub(/--\h+\z/, "--" + "0" * 64)
    assert_match "Sign in</a> or", forged.get("/posts").body
    assert_equal "302", forged.get("/posts/new").code
  end

  def test_auth_password_reset
    b, email = new_user
    t = b.token("/passwords/new")
    r = b.post("/passwords", "authenticity_token" => t, "email" => email)
    assert_equal "302", r.code
    mail = wait_for("reset mail") { mails.find { |m| m.include?("To: #{email}") && m.include?("Reset your password") } }
    path = mail[%r{http://[^/]+(/passwords/[^/\s]+/edit)}, 1]
    refute_nil path
    token = path.split("/")[2]
    assert_equal "200", b.get(path).code
    tampered = token.sub(/.\z/) { |c| c == "0" ? "1" : "0" }
    assert_equal "302", b.get("/passwords/#{tampered}/edit").code, "tampered token refused"
    expired = "#{token.split(".")[0]}.#{Time.now.to_i - 10}.#{token.split(".")[2]}"
    assert_equal "302", b.get("/passwords/#{expired}/edit").code, "expired (and so re-signed) token refused"
    ft = b.token(path)
    r = b.post("/passwords/#{token}", "authenticity_token" => ft, "_method" => "patch",
                                      "password" => "brand-new-pass", "password_confirmation" => "brand-new-pass")
    assert_equal "303", r.code
    assert_match "Sign in</a> or", b.get("/posts").body, "password reset signs out every session"
    assert_equal "302", b.get(path).code, "a used token stops working"
    assert_equal "302", Browser.new.sign_in(email, "brand-new-pass").code
  end

  # ---- authorization -------------------------------------------------------------------

  def test_policy_authorize_and_policy_in_views
    alice, = new_user("alice")
    bob, bob_email = new_user("bob")
    id = alice.create_post("Alice's post")
    assert id > 0
    assert_match "Edit</a>", alice.get("/posts/#{id}").body, "policy(@post).update? in the view"
    refute_match "Edit</a>", bob.get("/posts/#{id}").body
    assert_equal "200", alice.get("/posts/#{id}/edit").code
    r = bob.get("/posts/#{id}/edit")
    assert_equal "403", r.code
    assert_match "not allowed to edit? this Post", r.body
    r = bob.get("/posts/#{id}/edit", "Accept" => "application/json")
    assert_equal "403", r.code
    assert_equal({ "error" => "not allowed to edit? this Post", "status" => 403 }, JSON.parse(r.body))
    t = bob.token("/posts")
    assert_equal "403", bob.post("/posts/#{id}", "authenticity_token" => t, "_method" => "patch", "post[title]" => "pwned").code
    assert_match "Alice&#39;s post", alice.get("/posts/#{id}").body
    # Gates: admin? flips both the gate and the policy.
    assert_equal "403", bob.get("/admin").code
    refute_match "You are an admin", bob.get("/posts").body
    json("Post", "/api/demo/make_admin?email=#{URI.encode_www_form_component(bob_email)}")
    assert_equal "200", bob.get("/admin").code
    assert_match "You are an admin", bob.get("/posts").body
    assert_equal "200", bob.get("/posts/#{id}/edit").code
  end

  def test_policy_verify_authorized
    alice, = new_user("v")
    id = alice.create_post("Raw")
    assert_equal "500", alice.get("/posts/#{id}/raw").code, "an action that never authorizes fails loudly"
    assert_match "did not call authorize", File.read(LOG)
  end

  # ---- events, listeners, notifications --------------------------------------------------

  def test_events_listeners_and_notifications
    alice, alice_email = new_user("author")
    bob, = new_user("reader")
    id = alice.create_post("Notify me")
    ws = WSClient.new("/cable", alice.cookie_header)
    assert_equal "welcome", ws.message["type"]
    assert_equal "confirm_subscription", ws.subscribe(JSON.generate(channel: "NotificationsChannel"))["type"]
    t = bob.token("/posts/#{id}")
    assert_equal "303", bob.post("/posts/#{id}/comments", "authenticity_token" => t, "body" => "Nice post!").code
    # Sync listener: counted inside emit.
    assert_equal 1, stats(id)["comments"]
    # Queued listener -> notification on three channels.
    m = ws.wait_message(10) { |x| x.dig("message", "type") == "notification" }
    refute_nil m, "broadcast channel reached the author's socket"
    assert_equal "CommentPosted", m["message"]["notification_type"]
    assert_equal "Nice post!", m["message"]["data"]["body"]
    ws.close
    list = wait_for("database notification") do
      l = JSON.parse(alice.get("/notifications").body)
      l["notifications"].any? { |n| n["type"] == "CommentPosted" } && l
    end
    n = list["notifications"].find { |x| x["type"] == "CommentPosted" }
    assert_equal "Notify me", n["data"]["post_title"]
    assert_nil n["read_at"]
    assert list["unread"] >= 1
    wait_for("comment mail") { mails.any? { |x| x.include?("To: #{alice_email}") && x.include?("Subject: New comment on Notify me") } }
    csrf = alice.get("/posts").body[/name="csrf-token" content="([^"]+)"/, 1]
    r = alice.post("/notifications/read", {}, "X-CSRF-Token" => csrf)
    assert_equal 0, JSON.parse(r.body)["unread"]
    assert JSON.parse(alice.get("/notifications").body)["notifications"].all? { |x| x["read_at"] }
    # Bob commented on his own... no: nothing for the commenter.
    refute JSON.parse(bob.get("/notifications").body)["notifications"].any? { |x| x["type"] == "CommentPosted" }
  end

  def test_queued_welcome_notification
    b, email = new_user("welcome")
    wait_for("welcome notification") do
      JSON.parse(b.get("/notifications").body)["notifications"].any? { |n| n["data"]["message"] == "Welcome aboard!" }
    end
    wait_for("welcome mail") { mails.any? { |m| m.include?("To: #{email}") && m.include?("Subject: Welcome!") } }
  end

  def test_instrumentation
    3.times { http("Get", "/posts") }
    s = stats
    assert s["requests"] >= 3, "http.request events counted: #{s["requests"]}"
    assert s["sql_queries_here"] > 0, "sql.query events seen"
    assert_equal({ "value" => 6 }, json("Get", "/api/demo/instrumented"))
    ev = wait_for("instrumented event") { stats["last_demo_event"] }
    assert_equal "demo.work", ev["name"]
    assert_equal 3, ev["size"]
    assert ev["ms"].is_a?(Numeric)
    assert_match(/SQL \([\d.]+ms\) SELECT/, File.read(LOG), "log subscriber")
  end

  # ---- jobs ----------------------------------------------------------------------------

  def test_jobs_retry_on_with_callbacks
    json("Post", "/api/demo/jobs?kind=flaky")
    wait_for("flaky job to succeed on attempt 3") { stats["runs"].any? { |r| r["name"] == "flaky:done:3" } }
    assert_equal 3, stats["flaky_attempts"], "before_perform ran on every attempt"
  end

  def test_jobs_unique_for
    key = SecureRandom.hex(4)
    first = json("Post", "/api/demo/jobs?kind=unique&key=#{key}")["id"]
    assert first > 0
    assert_equal 0, json("Post", "/api/demo/jobs?kind=unique&key=#{key}")["id"], "duplicate dropped"
    assert json("Post", "/api/demo/jobs?kind=unique&key=#{key}x")["id"] > 0, "other arguments are another job"
  end

  def test_jobs_priorities_and_named_queues
    json("Post", "/api/demo/jobs?kind=ordered")
    order = wait_for("ordered jobs") do
      o = stats["runs"].map { |r| r["name"] }.select { |n| n.start_with?("ordered:") }
      o.size >= 3 && o
    end
    assert_equal %w[ordered:critical ordered:high ordered:low], order
  end

  def test_jobs_discard_on
    json("Post", "/api/demo/jobs?kind=discarded")
    wait_for("discard") { File.read(LOG).match?(/job DiscardedJob#\d+ discarded: ArgumentError: never mind/) }
    refute dashboard["failed"].any? { |j| j["class"] == "DiscardedJob" }
  end

  def test_jobs_dashboard_failed_retry_and_discard
    a = json("Post", "/api/demo/jobs?kind=doomed")["id"]
    b = json("Post", "/api/demo/jobs?kind=doomed")["id"]
    wait_for("both failed") { (dashboard["failed"].map { |j| j["id"] } & [a, b]).size == 2 }
    d = dashboard
    assert d["counts"]["failed"] >= 2
    assert d["queues"]["default"]["failed"] >= 2
    j = d["failed"].find { |x| x["id"] == a }
    assert_equal "DoomedJob", j["class"]
    assert_match "broken on purpose", j["error"]
    assert_equal "415", http("Post", "/rusp/jobs/#{a}/retry").code, "JSON requests only"
    # outside development the monitor needs RUSP_JOBS_PASSWORD (it used to be open)
    assert_equal "401", http("Get", "/rusp/jobs", auth: false).code
    assert_equal "401", http("Post", "/rusp/jobs/#{b}/discard", body: {}, auth: false).code
    assert_equal({ "ok" => true }, json("Post", "/rusp/jobs/#{b}/discard"))
    refute dashboard["failed"].any? { |x| x["id"] == b }
    json("Post", "/api/demo/jobs?kind=fix_doomed")
    assert_equal({ "ok" => true }, json("Post", "/rusp/jobs/#{a}/retry"))
    wait_for("retried job") { stats["runs"].any? { |r| r["name"] == "doomed:retried" } }
    refute dashboard["failed"].any? { |x| x["id"] == a }
    assert_equal "404", http("Post", "/rusp/jobs/999999/retry", body: {}).code
  end

  # ---- scheduler -------------------------------------------------------------------------

  def heartbeats
    stats["runs"].select { |r| r["name"] == "heartbeat" }.map { |r| r["tick"] }
  end

  def test_scheduler_ticks_at_most_once_across_a_runner_crash
    wait_for("3 heartbeats") { heartbeats.size >= 3 }
    runner = File.read(LOG).scan(/job runner booted \(pid (\d+)\)/).last[0].to_i
    before = heartbeats
    Process.kill("KILL", runner)
    wait_for("runner restart") { File.read(LOG).scan(/job runner booted/).size >= 2 }
    wait_for("heartbeats after restart", 15) { heartbeats.size >= before.size + 2 }
    ticks = heartbeats
    assert_equal ticks.uniq, ticks, "no tick ran twice"
    assert ticks.all? { |t| t % 2 == 0 }, "ticks are aligned to the interval"
    assert_equal ticks.sort, ticks
  end

  def test_scheduler_time_zones_and_cron
    sched = dashboard["schedule"]
    by = sched.to_h { |e| [e["name"], e] }
    nightly = by["nightly"]
    assert_equal "Asia/Tokyo", nightly["timezone"]
    assert_equal 18 * 3600, nightly["next_run_at"] % 86_400, "03:00 in Tokyo is 18:00 UTC"
    cron = sched.find { |e| e["schedule"] == "cron 0 4 * * 1" }
    t = Time.at(cron["next_run_at"]).utc
    assert t.monday? && t.hour == 4 && t.min == 0
    weekly = sched.find { |e| e["timezone"] == "America/New_York" }
    old = ENV["TZ"]
    ENV["TZ"] = "America/New_York"
    lt = Time.at(weekly["next_run_at"]).localtime
    ENV["TZ"] = old
    assert lt.monday? && lt.hour == 9 && lt.min == 30, "weekly Monday 09:30 New York (DST-aware): #{lt}"
    quarter = sched.find { |e| e["schedule"] == "every 3600s +900s" }
    assert_equal 900, quarter["next_run_at"] % 3600
    assert sched.all? { |e| e["next_run_at"] > Time.now.to_i - 5 }
  end

  def test_scheduler_without_overlapping
    wait_for("overlap entry to fire 3 times") { dashboard["schedule"].find { |e| e["name"] == "overlap" }["runs"] >= 3 }
    parked = dashboard["queues"]["parked"]
    assert_equal 1, parked["ready"], "one queued at a time, however many ticks"
  end

  # ---- cache ---------------------------------------------------------------------------------

  def test_sqlite_cache_is_shared_by_all_workers
    name = SecureRandom.hex(3)
    # 6 concurrent keep-alive clients, 8 increments each.
    results = Queue.new
    6.times.map do
      Thread.new do
        Net::HTTP.start("127.0.0.1", PORT) do |h|
          8.times do
            r = h.request(Net::HTTP::Post.new("/api/demo/counter?name=#{name}"))
            results << JSON.parse(r.body)
          end
        end
      end
    end.each(&:join)
    all = []
    all << results.pop until results.empty?
    assert_equal (1..48).to_a, all.map { |r| r["n"] }.sort, "atomic increments, one counter, no lost updates"
    assert_equal 48, json("Post", "/api/demo/counter?name=#{name}")["n"] - 1
    assert_equal "sqlite", stats["cache_store"]
    r = json("Get", "/api/demo/cache?text=hi&ttl=1")
    assert_equal({ "text" => "hi" }, r["greeting"])
    assert_equal "computed once", r["computed"]
    5.times { assert_equal({ "text" => "hi" }, json("Get", "/api/demo/cache")["greeting"]) }
    sleep 1.2
    assert_nil json("Get", "/api/demo/cache")["greeting"], "expired"
  end

  def cache_op(query)
    json("Get", "/api/demo/cache_ops?" + URI.encode_www_form(query))
  end

  def test_sqlite_cache_writes_leave_the_app_database_alone
    k = "own-file-" + SecureRandom.hex(3)
    w = cache_op(op: "write", k: k, v: "x")
    refute w["db_version_moved"], "a cache write changed the app database (and so every cache_page entry)"
    assert_equal "x", cache_op(op: "read", k: k)["value"]
    refute cache_op(op: "delete", k: k)["db_version_moved"]
    assert File.exist?(File.join(DIR, "services_cache.sqlite3")), "the cache has its own file next to the database"
  end

  def test_sqlite_cache_versions_and_multi
    k = "ver-" + SecureRandom.hex(3)
    cache_op(op: "write", k: k, v: "one", version: "1")
    assert_equal "one", cache_op(op: "read", k: k, version: "1")["value"]
    assert_nil cache_op(op: "read", k: k, version: "2")["value"], "another version is a miss"
    assert_match(/\Atwo@/, cache_op(op: "fetch", k: k, v: "two", version: "2")["value"], "the entry is recycled under the new version")
    assert_nil cache_op(op: "read", k: k, version: "1")["value"]
    a = "ma-" + SecureRandom.hex(3)
    b = "mb-" + SecureRandom.hex(3)
    cache_op(op: "write", k: a, v: "kept")
    assert_equal({ a => "kept", b => "made:#{b}" }, cache_op(op: "multi", a: a, b: b)["value"])
    assert_equal({ a => "kept", b => "made:#{b}" }, cache_op(op: "multi", a: a, b: b)["value"], "the miss was kept")
  end

  # An expired entry with race_condition_ttl: one worker recomputes it
  # (slowly), another meanwhile answers the old value at once.
  def test_sqlite_cache_race_condition_ttl
    tries = 0
    begin
      tries += 1
      k = "race-" + SecureRandom.hex(3)
      assert_match(/\Aold@/, cache_op(op: "fetch", k: k, v: "old", ttl: "1")["value"])
      sleep 1.3
      slow = Thread.new { t = Time.now; [cache_op(op: "fetch", k: k, v: "new", ttl: "30", race: "10", slow: "2"), Time.now - t] }
      sleep 0.5
      t0 = Time.now
      other = cache_op(op: "fetch", k: k, v: "other", ttl: "30", race: "10")
      waited = Time.now - t0
      first, = slow.value
      raise "same worker" if other["pid"] == first["pid"] && tries < 6
      assert_match(/\Anew@/, first["value"], "the first to see the expiry computes")
      assert_match(/\Aold@/, other["value"], "the others answer the old value meanwhile")
      assert_operator waited, :<, 1.5, "without waiting for the computation"
      assert_match(/\Anew@/, cache_op(op: "read", k: k)["value"])
    rescue RuntimeError => e
      retry if e.message == "same worker"
      raise
    end
  end

  # ---- presence ------------------------------------------------------------------------------

  def presence_list(stream)
    JSON.parse(http("Get", "/api/demo/presence?stream=#{URI.encode_www_form_component(stream)}").body)
  end

  def join(browser, room)
    ws = WSClient.new("/cable", browser.cookie_header)
    assert_equal "welcome", ws.message["type"]
    assert_equal "confirm_subscription", ws.subscribe(JSON.generate(channel: "RoomChannel", room: room))["type"]
    ws
  end

  def test_presence_across_workers
    room = "r#{SecureRandom.hex(3)}"
    stream = "room:#{room}"
    a, = new_user("pa")
    b, = new_user("pb")
    wa = join(a, room)
    state = wa.wait_message { |m| m.dig("message", "type") == "presence_state" }["message"]["state"]
    assert_equal 1, state.size
    a_key = state.keys.first
    a_pid = state[a_key]["metas"][0]["pid"]
    wb = join(b, room)
    diff = wa.wait_message { |m| m.dig("message", "type") == "presence_diff" && !m["message"]["joins"].empty? && !m["message"]["joins"].key?(a_key) }
    refute_nil diff, "A sees B join"
    b_key = diff["message"]["joins"].keys.first
    # Every worker answers the same list.
    8.times { assert_equal [a_key, b_key].sort, presence_list(stream).keys.sort }
    # update = leave + join with the new meta
    wb.json(command: "message", identifier: JSON.generate(channel: "RoomChannel", room: room), data: JSON.generate(action: "away"))
    upd = wa.wait_message { |m| m.dig("message", "type") == "presence_diff" && m["message"]["joins"].dig(b_key, "metas", 0, "status") == "away" }
    refute_nil upd, "A sees B's meta change"
    # Closing the socket untracks.
    wb.close
    left = wa.wait_message { |m| m.dig("message", "type") == "presence_diff" && m["message"]["leaves"].key?(b_key) && m["message"]["joins"].empty? }
    refute_nil left, "A sees B leave"
    assert_equal [a_key], presence_list(stream).keys
    # A worker dies: its entries expire everywhere and leaves are broadcast.
    # C opens sockets in bursts until one lands on a worker other than A's.
    c, = new_user("pc")
    socks = []
    victim = nil
    5.times do
      burst = 8.times.map do
        Thread.new do
          w = WSClient.new("/cable", c.cookie_header)
          w.message
          w.subscribe(JSON.generate(channel: "RoomChannel", room: room))
          st = w.wait_message { |m| m.dig("message", "type") == "presence_state" }
          [w, st ? st["message"]["state"] : {}]
        end
      end.map(&:value)
      socks.concat(burst.map(&:first))
      burst.each do |_w, st|
        st.each do |k, v|
          next if k == a_key
          v["metas"].each { |meta| victim ||= [k, meta["pid"]] if meta["pid"] != a_pid }
        end
      end
      break if victim
    end
    refute_nil victim, "found a socket on another worker"
    Process.kill("KILL", victim[1])
    gone = wa.wait_message(10) do |m|
      m.dig("message", "type") == "presence_diff" && m["message"].dig("leaves", victim[0], "metas").to_a.any? { |x| x["pid"] == victim[1] }
    end
    refute_nil gone, "the sweeper broadcast the dead worker's leaves"
    assert gone["message"]["leaves"][victim[0]]["metas"].all? { |x| x["pid"] == victim[1] }
    remaining = presence_list(stream)
    refute remaining.fetch(victim[0], { "metas" => [] })["metas"].any? { |x| x["pid"] == victim[1] }
    assert remaining.key?(a_key)
    assert_match(/presence: process #{victim[1]} is gone/, File.read(LOG))
    ([wa] + socks).each(&:close)
  end

  # ---- last: rate limit -------------------------------------------------------------------------

  # ---- job batches ---------------------------------------------------------------------

  def batch_status(id)
    json("Get", "/api/demo/batch/#{id}")
  end

  def test_batch_success_runs_on_success_and_on_complete
    id = json("Post", "/api/demo/batch?n=3")["id"]
    st = wait_for("batch #{id} to finish") { b = batch_status(id); b["runs"].size >= 2 ? b : nil }
    assert_equal 3, st["items"]
    assert_equal({ "total_jobs" => 3, "pending_jobs" => 0, "failed_jobs" => 0, "progress" => 100, "finished" => true },
                 st["batch"].slice("total_jobs", "pending_jobs", "failed_jobs", "progress", "finished"))
    assert_equal ["batch:success:#{id}:L", "batch:complete:#{id}"].sort, st["runs"].sort, "callbacks get the batch's args"
  end

  def test_batch_failure_runs_on_failure_and_on_complete_but_not_on_success
    id = json("Post", "/api/demo/batch?n=3&fail=2")["id"]
    st = wait_for("batch #{id} to finish") { b = batch_status(id); b["batch"]["finished"] && b["runs"].size >= 2 ? b : nil }
    sleep 0.5
    st = batch_status(id)
    assert_equal 2, st["items"]
    assert_equal 1, st["batch"]["failed_jobs"]
    assert_equal ["batch:complete:#{id}", "batch:failure:#{id}"], st["runs"].sort
  end

  def test_batch_cancel
    id = json("Post", "/api/demo/batch?n=4&slow=1")["id"]
    st = json("Post", "/api/demo/batch/#{id}/cancel")["batch"]
    assert_equal true, st["cancelled"]
    st = wait_for("on_complete after cancel") { b = batch_status(id); b["runs"].include?("batch:complete:#{id}") ? b : nil }
    assert st["items"] < 4, "waiting jobs were dropped"
    refute st["runs"].any? { |r| r.start_with?("batch:success") }
  end

  # ---- job chains --------------------------------------------------------------------------

  def test_chain_runs_its_jobs_in_order
    id = json("Post", "/api/demo/chain")["id"]
    st = wait_for("chain #{id} to finish") { c = json("Get", "/api/demo/chain/#{id}"); c["chain"]["status"] == "finished" ? c : nil }
    assert_equal %W[chain:#{id}:1:L chain:#{id}:2:L chain:#{id}:3:L], st["runs"], "one after another, with the chain's args"
    assert_equal 3, st["chain"]["position"]
  end

  def test_chain_stops_at_a_failure_and_runs_on_failure
    id = json("Post", "/api/demo/chain?fail=2")["id"]
    st = wait_for("chain #{id} to fail") { c = json("Get", "/api/demo/chain/#{id}"); c["runs"].size >= 2 ? c : nil }
    sleep 0.5
    st = json("Get", "/api/demo/chain/#{id}")
    assert_equal "failed", st["chain"]["status"]
    assert_equal %W[chain:#{id}:1:L chain:#{id}:failed:ChainStepJob], st["runs"], "step 3 never ran"
  end

  # ---- rich text (has_rich_text, rich_text_area) --------------------------------------------

  def test_rich_text_editor_sanitized_storage_and_rendering
    b = Browser.new
    form = b.get("/articles/new").body
    assert_match %r{<div class="rusp-rich-text" data-rusp-rich-text="article_content">}, form
    assert_includes form, %(<div class="rusp-rich-text-editor rusp-content" contenteditable="true")
    assert_includes form, %(data-placeholder="Write something"><p>Start <strong>here</strong></p></div>)
    assert_match %r{<textarea id="article_content" name="article\[content\]" rows="8">&lt;p&gt;Start}, form
    assert_match %r{<script src="/rusp-rich-text-\h{16}\.js"}, form
    assert_match %r{<link rel="stylesheet" href="/rusp-rich-text-\h{16}\.css"}, form
    assert_match(/contenteditable/, b.get(form[%r{/rusp-rich-text-\h{16}\.js}]).body)
    t = form[/name="authenticity_token" value="([^"]+)"/, 1]
    html = %(<h2>News</h2><p onclick="steal()">A <strong>bold</strong> <a href="javascript:alert(1)">trap</a> ) +
           %(and <a href="https://example.com">a link</a></p><script>alert(1)</script><blockquote>quoted</blockquote>)
    b.post("/articles", "authenticity_token" => t, "article[title]" => "Rich", "article[content]" => html)
    assert_equal "302", b.last.code, b.last.body[0, 300]
    path = URI(b.last["location"]).path
    stored = JSON.parse(b.get(path + ".json").body)["content"]
    refute_match(/onclick|script|javascript:/, stored, "sanitized when assigned")
    assert_includes stored, "<strong>bold</strong>"
    assert_includes stored, %(<a href="https://example.com">a link</a>)
    page = b.get(path).body
    assert_includes page, %(<div class="rusp-content"><h2>News</h2>)
    assert_includes page, "<blockquote>quoted</blockquote>"
    refute_includes page, "alert(1)</script>"
  end

  # ---- inbound email (Rusp::Mailbox) --------------------------------------------------------

  def relay(raw, password: "relay-secret")
    r = Net::HTTP::Post.new("/rusp/mailbox/relay")
    r.basic_auth("actionmailbox", password)
    r["Content-Type"] = "message/rfc822"
    r.body = raw
    Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
  end

  def test_inbound_email_is_parsed_and_routed_to_its_mailbox
    tag = SecureRandom.hex(3)
    raw = <<~MAIL.gsub("\n", "\r\n")
      From: =?UTF-8?B?QW5uIEzDqWE=?= <Ann@Example.com>
      To: Support Desk <support@example.com>
      Subject: =?ISO-8859-1?Q?Caf=E9_order?= #{tag}
      Message-ID: <#{tag}@example.com>
      MIME-Version: 1.0
      Content-Type: multipart/mixed; boundary="outer"

      preamble
      --outer
      Content-Type: multipart/alternative; boundary="inner"

      --inner
      Content-Type: text/plain; charset=utf-8
      Content-Transfer-Encoding: quoted-printable

      Hello caf=C3=A9 =
      team
      --inner
      Content-Type: text/html; charset=utf-8

      <p>Hello</p>
      --inner--
      --outer
      Content-Type: application/pdf; name="r.pdf"
      Content-Disposition: attachment; filename="receipt.pdf"
      Content-Transfer-Encoding: base64

      JVBERi0xLjQK
      --outer--
    MAIL
    assert_equal "401", relay(raw, password: "wrong").code
    assert_equal "204", relay(raw).code
    # (the action reads the emails, then the runs: a run recorded in between
    # shows with its email still pending -- wait for both)
    st = wait_for("the mailbox to run") do
      j = json("Get", "/api/demo/inbound")
      r = j["runs"].find { |x| x.include?(tag) }
      e = r && j["emails"].find { |x| r.start_with?("mail:#{x["id"]}:") }
      e && !%w[pending processing].include?(e["status"]) ? j : nil
    end
    run = st["runs"].find { |r| r.include?(tag) }
    assert_match(/\Amail:\d+:Café order #{tag}\|ann@example\.com\|Hello café team\|receipt\.pdf\(application\/pdf,9\)\z/, run)
    email = st["emails"].find { |e| run.start_with?("mail:#{e["id"]}:") }
    assert_equal "delivered", email["status"]
    assert_equal "SupportMailbox", email["mailbox"]
  end

  def test_inbound_email_catch_all_bounce_and_failure
    tag = SecureRandom.hex(3)
    mk = ->(to, subject, body) { "From: x@example.org\r\nTo: #{to}\r\nSubject: #{subject}\r\n\r\n#{body}\r\n" }
    assert_equal "204", relay(mk.call("sales@example.com", "hi #{tag}", "body")).code
    assert_equal "204", relay(mk.call("support@example.com", "empty #{tag}", "   ")).code
    assert_equal "204", relay(mk.call("ops@example.com", "explode #{tag}", "x")).code
    st = wait_for("three inbound emails to settle") do
      j = json("Get", "/api/demo/inbound")
      j["emails"].first(3).all? { |e| %w[delivered bounced failed].include?(e["status"]) } ? j : nil
    end
    by = st["emails"].first(3).reverse
    assert_equal %w[CatchAllMailbox SupportMailbox CatchAllMailbox], by.map { |e| e["mailbox"] }
    assert_equal %w[delivered bounced failed], by.map { |e| e["status"] }
    assert_match "empty message", by[1]["error"]
    assert_match "catch-all refuses explode", by[2]["error"]
    assert st["runs"].any? { |r| r.end_with?(":catch-all:sales@example.com") }
  end

  # PageCache keys are the app's: one that forgets the viewer must still
  # not hand a viewer's CSRF token or flash to the next.
  def test_page_cache_never_keeps_a_personal_page
    k = SecureRandom.hex(3)
    # one connection: one worker, one cache (Net::HTTP keeps no cookies,
    # so each request is another visitor)
    Net::HTTP.start("127.0.0.1", PORT) do |h|
      a = h.get("/api/demo/cached_page?k=#{k}&token=1&n=1").body
      tok = a[/token=(\S+)/, 1]
      refute_nil tok
      b = h.get("/api/demo/cached_page?k=#{k}&token=1&n=1").body
      refute_includes b, tok, "a cached page carried another session's CSRF token"
      assert_equal a[/ n=\d+/], b[/ n=\d+/], "the second visitor got the cached page (no render)"
      tok_b = b[/token=(\S+)/, 1]
      assert_equal tok.bytesize, tok_b.bytesize
      assert_includes b, "again=#{tok_b}.", "every hole holds this visitor's token"
      assert_equal "flash=only-for-you", h.get("/api/demo/cached_page?k=f#{k}&flash=only-for-you").body
      assert_equal "flash=", h.get("/api/demo/cached_page?k=f#{k}").body, "a cached page showed another request's flash"
    end
  end

  # The gzip form of a page with token holes: valid gzip (CRC and length
  # checked by the inflater), this visitor's token in it, and the rest of
  # the page identical to the plain form.
  def test_page_cache_gzip_form_fills_the_token
    k = SecureRandom.hex(3)
    gz = { "Accept-Encoding" => "gzip" }
    Net::HTTP.start("127.0.0.1", PORT) do |h|
      first = h.get("/api/demo/cached_page?k=g#{k}&token=1&big=1&n=1", gz)
      assert_equal "gzip", first["content-encoding"]
      a = Zlib.gunzip(first.body)
      hit = h.get("/api/demo/cached_page?k=g#{k}&token=1&big=1&n=1", gz)
      assert_equal "gzip", hit["content-encoding"]
      b = Zlib.gunzip(hit.body)
      ta = a[/token=(\S+)/, 1]
      tb = b[/token=(\S+)/, 1]
      refute_equal ta, tb, "another visitor's token in the gzip form"
      assert_equal a.gsub(ta, "T"), b.gsub(tb, "T"), "the same page around the token"
      refute_includes hit.body, ta
      plain = h.get("/api/demo/cached_page?k=g#{k}&token=1&big=1&n=1").body
      assert_equal b.gsub(tb, "T"), plain.gsub(plain[/token=(\S+)/, 1], "T")
    end
  end

  # Cookies: one set ahead of cache_page (a before_action's, set again on
  # every hit) does not stop caching; one set while rendering does.
  def test_page_cache_and_cookies
    k = SecureRandom.hex(3)
    Net::HTTP.start("127.0.0.1", PORT) do |h|
      r1 = h.get("/api/demo/cached_page?k=c#{k}&cookie=before&n=1")
      r2 = h.get("/api/demo/cached_page?k=c#{k}&cookie=before&n=1")
      assert_equal r1.body, r2.body, "cached despite the before_action's cookie"
      assert_match(/seen=1/, r2["set-cookie"].to_s, "the hit still sets the request's own cookie")
      r3 = h.get("/api/demo/cached_page?k=r#{k}&cookie=render&n=1")
      r4 = h.get("/api/demo/cached_page?k=r#{k}&cookie=render&n=1")
      refute_equal r3.body, r4.body, "a page whose rendering set a cookie is not kept"
    end
  end

  # Anyone can email the domain, so the MIME parser runs on hostile input
  # (the relay password only authenticates the relay). Each message used to
  # pin or crash the worker that parsed it: nesting recursed without a
  # limit (a stack overflow), repeated headers and encoded words were
  # joined by copying everything so far (quadratic). Now each is bounded,
  # answered at once, and the worker survives.
  def test_inbound_email_hostile_mime_is_bounded
    tag = SecureRandom.hex(3)
    log_at = File.size(LOG)
    head = "From: x@example.org\r\nTo: sales@example.com\r\nMessage-ID: <%s@example.com>\r\nSubject: %s\r\n"
    nested = format(head, "n#{tag}", "nested #{tag}") +
             (0...40_000).map { |i| "Content-Type: multipart/mixed; boundary=\"b#{i}\"\r\n\r\n--b#{i}\r\n" }.join + "\r\nleaf\r\n"
    headers = format(head, "h#{tag}", "headers #{tag}") + ("X-A: a\r\n" * 400_000) + "\r\nbody\r\n"
    words = format(head, "w#{tag}", "words #{tag} " + ("=?utf-8?q?a?=" * 150_000)) + "\r\nbody\r\n"
    parts = format(head, "p#{tag}", "parts #{tag}") + "Content-Type: multipart/mixed; boundary=\"z\"\r\n\r\n" +
            ("--z\r\n\r\nx\r\n" * 300_000) + "--z--\r\n"
    [nested, headers, words, parts].each do |raw|
      t = Time.now
      code = Timeout.timeout(20) { relay(raw).code }
      assert_equal "204", code
      assert_operator Time.now - t, :<, 5, "relaying a #{raw.bytesize}-byte hostile message took #{Time.now - t}s"
    end
    st = wait_for("the hostile emails to settle", 30) do
      j = json("Get", "/api/demo/inbound")
      mine = j["emails"].first(4)
      mine.size == 4 && mine.all? { |e| %w[delivered bounced failed].include?(e["status"]) } ? j : nil
    end
    assert_equal 4, st["emails"].first(4).count { |e| e["mailbox"] == "CatchAllMailbox" }
    refute_match(/exited \((signal|status)/, File.read(LOG)[log_at..], "a worker died parsing hostile MIME")
    assert_equal "200", http("Get", "/api/demo/stats?post_id=0").code
  end

  # ---- webhooks and notification channels ------------------------------------------

  def rusp_signature_ok?(header, body, secret)
    t = header[/t=(\d+)/, 1]
    v = header[/v1=(\h+)/, 1]
    !t.nil? && v == OpenSSL::HMAC.hexdigest("SHA256", secret, "#{t}.#{body}")
  end

  def test_notification_webhook_slack_and_custom_channels
    _b, email = new_user("hooked")
    r = json("Post", "/api/demo/hook?email=#{email}&text=ping")
    assert_equal true, r["ok"]
    assert_equal "ping -> #{email}", r["sms"], "the custom channel ran (now, notify_now)"
    hook = wait_for("the webhook") { HookReceiver::REQUESTS.find { |q| q["path"] == "/hooks" && q["body"].include?(email) } }
    assert_equal "POST", hook["verb"]
    assert_equal "application/json", hook["headers"]["content-type"]
    assert_equal "acme", hook["headers"]["x-tenant"]
    assert_equal({ "event" => "hook.test", "text" => "ping", "user" => email }, JSON.parse(hook["body"]))
    assert rusp_signature_ok?(hook["headers"]["rusp-signature"], hook["body"], "hook-secret"), "signed with the secret"
    refute_nil hook["headers"]["rusp-webhook-id"]
    slack = wait_for("the slack message") { HookReceiver::REQUESTS.find { |q| q["path"] == "/slack" && q["body"].include?("ping") } }
    msg = JSON.parse(slack["body"])
    assert_equal "New: ping", msg["text"]
    assert_equal "section", msg["blocks"][0]["type"]
  end

  def test_webhook_deliveries_are_retried_until_accepted
    json("Post", "/api/demo/webhook?path=/flaky")
    ok = wait_for("the retried delivery", 20) { HookReceiver::REQUESTS.select { |q| q["path"] == "/flaky" }.then { |l| l.size >= 2 ? l : nil } }
    assert_equal [500, 200], ok.first(2).map { |q| q["code"] }
    assert_equal ok[0]["headers"]["rusp-webhook-id"], ok[1]["headers"]["rusp-webhook-id"], "the same delivery id on retries"
    assert rusp_signature_ok?(ok[1]["headers"]["rusp-signature"], ok[1]["body"], "hook-secret")
  end

  # Receiver URLs are often user input: without RUSP_WEBHOOK_ALLOW_PRIVATE a
  # delivery refuses loopback/private/metadata addresses (SSRF).
  def test_webhook_deliveries_refuse_private_addresses_by_default
    r = json("Post", "/api/demo/webhook_private")
    assert_match(/refusing to connect to a private or loopback address/, r["result"])
    refute HookReceiver::REQUESTS.any? { |q| q["path"] == "/private" }, "nothing reached the receiver"
  end

  def test_zz_sign_in_is_rate_limited
    codes = 14.times.map { Browser.new.sign_in("nobody@example.com", "x").code }
    assert_includes codes, "429"
  end
end
