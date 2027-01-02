# Rusp's tools as modules (docs/modules.md), end to end on a fresh
# `rusp new` app compiled by Spinel:
#
# - the admin: its login (and the first-admin hint when there is no
#   admin), admin:create, CRUD through /admin, groups and permissions (a
#   role that may only view posts sees them read-only), refusals;
# - the dashboard's pages and JSON data, the job monitor (a failed job's
#   error and backtrace, retrying it), and their refusals;
# - the development mail inbox (a mail sent in development appears at
#   /mail, with its parts and attachment; the development build runs as
#   `rusp server` runs it, on Fluxpinel when installed), and that a
#   release binary has none of it; development's open pages (the inbox,
#   detailed errors) answer only clients on this machine;
# - app-code policies (authorize, policy_scope, allowed_to?, 403) and
#   replacing the policy layer;
# - the health check: a new app's /up line answers, and without it /up is
#   404;
# - moving a tool, opening one (with the production warning), a routes
#   constraint and an authenticate_with rule, replacing a tool's view and
#   controller, replacing the admin with another module, and removing a
#   mount: the binary is byte for byte the one built from a tree that never
#   had the line.
#
#   RUSP_TEST_PORT=12720 ruby test/modules_feature_test.rb
require "minitest/autorun"
require "net/http"
require "uri"
require "json"
require "tmpdir"
require "fileutils"
require "open3"
require "socket"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "12720").to_i
# RUSP_MODULES_WORK=DIR (with RUSP_KEEP=1 on the first run) runs the
# chosen tests on an app a previous run built and kept there.
REUSE = !ENV["RUSP_MODULES_WORK"].to_s.empty? && File.exist?(File.join(ENV["RUSP_MODULES_WORK"].to_s, "shop-a"))
WORK = REUSE ? ENV["RUSP_MODULES_WORK"].to_s : Dir.mktmpdir("rusp-modules")
APP = File.join(WORK, "shop")
DATA = File.join(WORK, "data")
Minitest.after_run { FileUtils.rm_rf(WORK) unless ENV["RUSP_KEEP"] == "1" }
SKIP_REASON = File.executable?(RUSP) ? nil : "bin/rusp is not built (cli/build.sh)"

def rusp(*args, dir: APP, env: {})
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
end

def write(rel, text)
  path = File.join(APP, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
end

def edit(rel)
  path = File.join(APP, rel)
  File.write(path, yield(File.read(path)))
end

def build!(*args)
  out, st = rusp("build", *args)
  raise "rusp build #{args.join(" ")} failed:\n#{out}" unless st.success?
  out
end

# A server of `bin` on PORT + offset with env; yields, then stops it.
def serve(bin, offset, env = {})
  cmd = bin.is_a?(Array) ? bin : [bin]
  port = PORT + offset
  log = File.join(WORK, "server-#{offset}.log")
  base = { "PORT" => port.to_s, "RUSP_WORKERS" => "1", "SECRET_KEY_BASE" => "s" * 64, "RUSP_BCRYPT_COST" => "4",
           "DATABASE_PATH" => File.join(DATA, "shop.sqlite3"), "RUSP_ENV" => "production" }
  pid = Process.spawn(base.merge(env), [cmd[0], cmd[0]], *cmd[1..], out: log, err: log, chdir: APP)
  begin
    Timeout.timeout(60) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.1
        retry
      end
    end
    yield port, log
  ensure
    Process.kill("TERM", pid) rescue nil
    Process.wait(pid) rescue nil
  end
end

# A cookie-keeping client.
class Browser
  attr_reader :last

  def initialize(port)
    @port = port
    @cookies = {}
  end

  def get(path, headers = {})
    req(Net::HTTP::Get.new(path), headers)
  end

  def post(path, form, headers = {})
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    req(r, headers)
  end

  def req(r, headers)
    headers.each { |k, v| r[k] = v }
    r["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
    res = Net::HTTP.start("127.0.0.1", @port) { |h| h.request(r) }
    Array(res.get_fields("set-cookie")).each do |c|
      k, v = c.split(";", 2)[0].split("=", 2)
      c =~ /max-age=0|expires=Thu, 01 Jan 1970/i ? @cookies.delete(k) : @cookies[k] = v
    end
    @last = res
  end

  def token(path)
    get(path)
    @last.body[/name="csrf-token" content="([^"]+)"/, 1] || @last.body[/name="authenticity_token" value="([^"]+)"/, 1]
  end

  def admin_login(email, password)
    t = token("/admin/login")
    post("/admin/login", "email" => email, "password" => password, "authenticity_token" => t)
  end

  def cookie
    @cookies.map { |k, v| "#{k}=#{v}" }.join("; ")
  end

  # The live view of a tool's page (Rusp::ToolLive) over its cable, joined:
  # [socket, the join's reply].
  def live(path, cable)
    tok = get(path).body[/rusp-token="([^"]+)"/, 1]
    raise "no live root on #{path}" if tok.nil?
    ws = LiveSocket.new(@port, cable, cookie)
    ws.send_text(JSON.generate("command" => "subscribe", "identifier" => JSON.generate("channel" => "Live", "n" => 1)))
    ws.send_text(JSON.generate([1, { "action" => "j", "t" => tok, "u" => "http://127.0.0.1:#{@port}#{path}" }]))
    [ws, ws.read_text]
  end
end

# A minimal WebSocket client (actioncable-v1-json) for the live tools.
class LiveSocket
  def initialize(port, path, cookie)
    @sock = TCPSocket.new("127.0.0.1", port)
    key = [Random.bytes(16)].pack("m0")
    @sock.write("GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: #{key}\r\n" \
                "Sec-WebSocket-Version: 13\r\nOrigin: http://127.0.0.1:#{port}\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\nCookie: #{cookie}\r\n\r\n")
    raise "no upgrade" unless @sock.gets("\r\n").to_s.include?(" 101")
    nil while (l = @sock.gets("\r\n")) && l != "\r\n"
    @buf = +"".b
  end

  def send_text(text)
    p = text.b
    m = Random.bytes(4).bytes
    n = p.bytesize
    head = [0x81].pack("C") + (n < 126 ? [0x80 | n].pack("C") : [0x80 | 126, n].pack("Cn"))
    @sock.write(head + m.pack("C*") + p.bytes.each_with_index.map { |b, i| b ^ m[i % 4] }.pack("C*"))
  end

  # The next live message (cable pings and confirmations skipped).
  def read_text(timeout = 10)
    Timeout.timeout(timeout) do
      loop do
        need(2)
        len = @buf.getbyte(1) & 0x7f
        h = 2
        if len == 126
          need(4)
          len = @buf.byteslice(2, 2).unpack1("n")
          h = 4
        elsif len == 127
          need(10)
          len = @buf.byteslice(2, 8).unpack1("Q>")
          h = 10
        end
        need(h + len)
        op = @buf.getbyte(0) & 15
        text = @buf.byteslice(h, len).force_encoding("UTF-8")
        @buf = @buf.byteslice(h + len, @buf.bytesize - h - len) || +"".b
        next unless op == 1
        next if text.match?(/"type":"(ping|welcome|confirm_subscription)"/)
        return text
      end
    end
  end

  # Messages until one matches (or the time is up).
  def until_text(re, timeout = 15)
    got = +""
    Timeout.timeout(timeout) do
      loop do
        t = read_text(timeout)
        got << t
        return got if t.match?(re)
      end
    end
  rescue Timeout::Error
    got
  end

  def need(n)
    @buf << @sock.readpartial(1 << 20).b while @buf.bytesize < n
  end

  def close
    @sock.close
  rescue IOError
    nil
  end
end

if SKIP_REASON.nil? && REUSE
  NEW_OUTPUT = ""
  NEW_ROUTES = ""
  MIGRATE_OUTPUT = ""
  BIN = File.join(APP, "bin/shop")
  BIN_A = File.join(WORK, "shop-a")
elsif SKIP_REASON.nil?
  out, st = rusp("new", "shop", dir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
  NEW_OUTPUT = out
  NEW_ROUTES = File.read(File.join(APP, "config/routes.rb"))
  rusp("generate", "scaffold", "Post", "title:string", "body:text")
  rusp("generate", "admin", "Post")
  rusp("generate", "mailer", "Notifier", "hello")
  rusp("generate", "job", "Flaky")
  write("app/jobs/flaky_job.rb", <<~RUBY)
    # Fails until tmp/flaky_ok exists: a job to retry from /jobs.
    class FlakyJob < ApplicationJob
      retry_on attempts: 1

      def perform(args)
        raise "boom \#{args["n"]}" unless File.exist?("tmp/flaky_ok")
        File.write("tmp/flaky_done", "done")
      end
    end
  RUBY
  write("app/mailers/notifier_mailer.rb", <<~RUBY)
    class NotifierMailer < ApplicationMailer
      def hello(to)
        @greeting = "Hi"
        attachments["notes.txt"] = "Remember the milk."
        mail to: to, subject: "Notifier hello"
      end
    end
  RUBY
  write("app/controllers/pages_controller.rb", <<~RUBY)
    class PagesController < ApplicationController
      def home
      end

      def send_mail
        NotifierMailer.hello(params[:to].to_s).deliver_now
        render plain: "sent"
      end

      def enqueue
        FlakyJob.perform_later("n" => 1)
        render plain: "queued"
      end

      def boom
        raise ArgumentError, "a detail only this machine may see"
      end
    end
  RUBY
  # the dashboard and the job monitor for signed-in admins, in every
  # environment (without it production closes them), in the routes
  edit("config/routes.rb") do |s|
    s.sub("  mount Rusp::Dashboard => \"/dashboard\"\n  mount Rusp::Jobs => \"/jobs\"\n",
          "  authenticate :user, ->(u) { u.admin? } do\n    mount Rusp::Dashboard => \"/dashboard\"\n    mount Rusp::Jobs => \"/jobs\"\n  end\n")
  end
  write("app/views/pages/home.html.erb", "<h1>Home</h1>\n") # (rusp new writes no start page: development shows the welcome page)
  # app-code authorization: a policy, authorize, policy_scope, allowed_to?
  write("app/policies/post_policy.rb", <<~RUBY)
    class PostPolicy < Rusp::Policy
      def index?
        true
      end

      def show?
        true
      end

      def create?
        !user.nil? && permission?("posts.add")
      end

      def update?
        !user.nil? && permission?("posts.change")
      end

      def destroy?
        !user.nil? && permission?("posts.delete")
      end

      def resolve(scope)
        !user.nil? && user.admin? ? scope : scope.where(title: "public")
      end
    end
  RUBY
  edit("app/controllers/posts_controller.rb") do |s|
    s.sub(/class PostsController < ApplicationController\n/, "class PostsController < ApplicationController\n  verify_authorized only: [:update, :visible]\n")
     .sub(/\n  def index\n/, "\n  def visible\n    authorize Post.new, :index?\n    render plain: policy_scope(Post).map(&:title).join(\",\") + \" can_edit=\" + allowed_to?(:update?, Post.new).to_s\n  end\n\n  def index\n")
     .sub(/(def update\n)/, "\\1    authorize Post.find(params[:id])\n")
  end
  edit("config/routes.rb") do |s|
    s.sub("  # root \"posts#index\"\n", "  root \"pages#home\"\n  get \"/send_mail\", to: \"pages#send_mail\"\n  get \"/enqueue\", to: \"pages#enqueue\"\n" \
                                    "  get \"/posts_visible\", to: \"posts#visible\"\n  get \"/boom\", to: \"pages#boom\"\n")
  end
  t0 = Time.now
  BUILD_A = build!
  BIN = File.join(APP, "bin/shop")
  BIN_A = File.join(WORK, "shop-a")
  FileUtils.cp(BIN, BIN_A)
  BUILD_A_SECONDS = (Time.now - t0).round
  FileUtils.mkdir_p(DATA)
  MIGRATE_OUTPUT, st = Open3.capture2e({ "DATABASE_PATH" => File.join(DATA, "shop.sqlite3"), "SECRET_KEY_BASE" => "s" * 64 }, BIN_A, "db:migrate", chdir: APP)
  raise "db:migrate failed:\n#{MIGRATE_OUTPUT}" unless st.success?
end

class ModulesAppTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def test_a_new_app_mounts_every_tool_and_has_authentication
    %w[mount\ Rusp::Admin\ =>\ "/admin" mount\ Rusp::Dashboard\ =>\ "/dashboard" mount\ Rusp::Jobs\ =>\ "/jobs"].each do |l|
      assert_includes NEW_ROUTES, l
    end
    assert_includes NEW_ROUTES, "mount Rusp::Mailbox => \"/mail\" if Rusp.env.development?"
    assert_match(/^  mount Rusp::Auth => "\/"/, NEW_ROUTES, "authentication is one mount line")
    refute_match(/^\s*(get|post|delete|patch)\s+"\/(sign_in|sign_up|sign_out|passwords|confirmations|two_factor|magic_links)/, NEW_ROUTES, "and no route of its own")
    assert_includes NEW_ROUTES, "get \"up\" => \"rusp/health#show\", as: :rusp_health_check", "Rails' line"
    assert_includes NEW_ROUTES, "#   authenticate :user, ->(u) { u.admin? } do", "how to open the tools in production"
    assert_includes File.read(File.join(APP, "Dockerfile")), "http://127.0.0.1:3000/up", "the Dockerfile's HEALTHCHECK asks the same path"
    %w[app/models/user.rb app/models/session.rb config/initializers/auth.rb config/initializers/admin.rb app/admin/user_admin.rb
       app/controllers/admin/application_controller.rb].each { |f| assert File.exist?(File.join(APP, f)), f }
    # the controllers and views stay the gem's until the app writes its own
    %w[app/controllers/sessions_controller.rb app/controllers/concerns/authentication.rb app/views/auth].each { |f| refute File.exist?(File.join(APP, f)), f }
    # the admin's access is a controller of the app; config/initializers/admin.rb keeps the panel's settings
    ctrl = File.read(File.join(APP, "app/controllers/admin/application_controller.rb"))
    assert_includes ctrl, "class Admin::ApplicationController < Rusp::Admin::Controller"
    assert_includes ctrl, "before_action :authenticate_admin"
    %w[def\ sign_in_admin def\ sign_out_admin def\ authorize_admin start_new_session_for(user) terminate_session].each { |x| assert_includes ctrl, x }
    assert_match(/start_new_session_for\(user\)\n    user\n  end/, ctrl, "the sign-in answers the user on its last line, nil by explicit returns")
    admin_rb = File.read(File.join(APP, "config/initializers/admin.rb"))
    # nothing in config/ beyond the usual files and config/initializers/<tool>.rb
    extra = Dir.glob(File.join(APP, "config/**/*")).select { |f| File.file?(f) }.map { |f| f.delete_prefix(APP + "/") } -
            %w[config/application.rb config/routes.rb config/importmap.rb config/credentials.yml.enc config/master.key config/database.yml]
    assert_empty extra.reject { |f| f.start_with?("config/environments/") || f.match?(%r{\Aconfig/initializers/(admin|auth|telemetry)\.rb\z}) }, "rusp new's config/"
    assert_includes admin_rb, "Rusp::Admin.brand"
    refute_match(/Rusp::Admin\.(sign_in_with|sign_out_with|authorize)/, admin_rb)
    # config/application.rb: the module and its class, settings commented
    app_rb = File.read(File.join(APP, "config/application.rb"))
    assert_match(/class Application < Rusp::Application/, app_rb)
    assert_empty app_rb.lines.reject { |l| l.strip.empty? || l.strip.start_with?("#") || l.match?(/\A\s*(module|class|end)\b/) }
    assert_match(/t\.boolean :admin, null: false, default: false/, File.read(Dir.glob(File.join(APP, "db/migrate/*_create_users.rb")).first))
    assert_equal ["class User < ApplicationRecord", "has_secure_password", "auth", "end"],
                 File.read(File.join(APP, "app/models/user.rb")).lines.map { |l| l.sub(/#.*/, "").strip }.reject(&:empty?), "the model's lines"
    assert_includes NEW_OUTPUT, "bin/rusp admin:create"
    refute File.exist?(File.join(APP, "app/admin/session_admin.rb")), "sessions are not for browsing"
    # the tools' migrations are announced by their class names
    assert_match(/^== \d+ CreateRuspAdminAudit: migrated \(/, MIGRATE_OUTPUT)
  end

  def test_b_release_binary_has_admin_dashboard_jobs_but_no_inbox
    bin = File.binread(BIN_A)
    assert_includes bin, "RuspDashboardController"
    assert_includes bin, "RuspJobsController"
    assert_includes bin, "RuspAdminController"
    refute_includes bin, "RuspMailboxController", "the inbox is never in a release build"
    refute_includes bin, "mail_inbox"
    assert_match(/nil # mount Rusp::Mailbox \(not in this build\)/, File.read(File.join(APP, "tmp/rusp/routes.rb")))
  end

  # Authentication is one mount line (gem rusp_auth): every route keeps its
  # name, `routes` marks them as the mount's, and the pages answer.
  def test_c0_authentication_is_the_mounts_routes
    out, = Open3.capture2e({ "RUSP_ENV" => "development" }, BIN_A, "routes")
    %w[sign_in sign_out sign_up new_password edit_password new_confirmation confirmation two_factor
       two_factor_recovery_codes two_factor_challenge new_magic_link magic_link].each do |n|
      assert_match(/^\s*#{n}\s+[A-Z]+\s+\S+\s+\S+\s+\(mount Rusp::Auth\)$/, out, n)
    end
    serve(BIN_A, 1) do |port, _log|
      b = Browser.new(port)
      %w[/sign_in /sign_up /passwords/new /magic_links/new].each { |p| assert_equal "200", b.get(p).code, p }
      r = b.get("/two_factor")
      assert_equal "/sign_in", URI(r["location"].to_s).path, "signed out: to the sign-in page"
    end
  end

  def test_c_no_admin_yet_login_page_with_hint_and_no_access
    serve(BIN_A, 0) do |port, _log|
      b = Browser.new(port)
      r = b.get("/up")
      assert_equal ["200", "OK"], [r.code, r.body], "the health check line"
      r = b.get("/admin")
      assert_equal "303", r.code
      assert_equal "/admin/login", URI(r["location"]).path
      r = b.get("/admin/login")
      assert_equal "200", r.code
      assert_includes r.body, "No admin account yet"
      assert_includes r.body, "bin/rusp admin:create you@example.com"
      r = b.admin_login("nobody@example.com", "whatever-123")
      assert_equal "422", r.code
      %w[/admin/users /admin/groups /admin/posts/new].each do |p|
        r = Browser.new(port).get(p)
        assert_equal "303", r.code, p
      end
      r = Browser.new(port).post("/admin/posts", "post[title]" => "x")
      assert_includes %w[303 422], r.code
    end
  end

  # Compiled by Spinel, a wrong password must never sign in (an else-less
  # `if` ending a block once answered a stale value there, and a wrong
  # password got a 303): the login's sign_in_admin is the app's controller
  # method, and a sign-in that started no session is refused too.
  def test_d0_a_wrong_password_is_refused_compiled
    env = { "DATABASE_PATH" => File.join(DATA, "shop.sqlite3"), "SECRET_KEY_BASE" => "s" * 64, "RUSP_BCRYPT_COST" => "4",
            "RUSP_ADMIN_CREATE_PASSWORD" => "right-pass-d0" }
    out, st = Open3.capture2e(env, BIN_A, "admin:create", "d0@example.com", chdir: APP)
    assert st.success?, out
    serve(BIN_A, 1) do |port, _log|
      [["d0@example.com", "wrong-pass-d0"], ["d0@example.com", "right-pass-d"], ["nobody@example.com", "right-pass-d0"],
       ["D0@example.com", "wrong-pass-d0"], ["d0@example.com", " "]].each do |email, pw|
        b = Browser.new(port)
        r = b.admin_login(email, pw)
        assert_equal "422", r.code, "#{email} / #{pw.inspect}: refused"
        r = b.get("/admin")
        assert_equal "303", r.code, "#{email} / #{pw.inspect}: still signed out"
        assert_equal "/admin/login", URI(r["location"]).path
      end
      b = Browser.new(port)
      assert_equal "303", b.admin_login("d0@example.com", "right-pass-d0").code
      assert_equal "200", b.get("/admin").code, "the right password signs in"
    end
  end

  def test_d_admin_create_then_login_and_crud
    env = { "DATABASE_PATH" => File.join(DATA, "shop.sqlite3"), "SECRET_KEY_BASE" => "s" * 64, "RUSP_BCRYPT_COST" => "4",
            "RUSP_ADMIN_CREATE_PASSWORD" => "correct-horse-9" }
    out, st = Open3.capture2e(env, BIN_A, "admin:create", "Boss@Example.com", chdir: APP)
    assert st.success?, out
    assert_includes out, "Created admin boss@example.com."
    out, st = Open3.capture2e(env.merge("RUSP_ADMIN_CREATE_PASSWORD" => ""), BIN_A, "admin:create", "new@example.com", chdir: APP)
    refute st.success?
    assert_includes out, "needs a password"
    # --password, as `rusp admin:create` takes it
    out, st = Open3.capture2e(env.merge("RUSP_ADMIN_CREATE_PASSWORD" => ""), BIN_A, "admin:create", "--password", "flag-horse-9", "flag@example.com", chdir: APP)
    assert st.success?, out
    assert_includes out, "Created admin flag@example.com."
    serve(BIN_A, 1) do |port, _log|
      b = Browser.new(port)
      r = b.admin_login("boss@example.com", "wrong-password")
      assert_equal "422", r.code
      assert_includes r.body, "Please enter the correct email and password"
      r = b.admin_login("boss@example.com", "correct-horse-9")
      assert_equal "303", r.code
      r = b.get("/admin")
      assert_equal "200", r.code
      refute_includes r.body, "No admin account yet"
      assert_includes r.body, "href=\"/admin/posts\""
      assert_includes r.body, "href=\"/admin/groups\""
      t = b.token("/admin/posts/new")
      r = b.post("/admin/posts", "post[title]" => "Hello <b>world</b>", "post[body]" => "First", "authenticity_token" => t)
      assert_equal "303", r.code
      id = r["location"][%r{/admin/posts/(\d+)}, 1]
      r = b.get("/admin/posts/#{id}")
      assert_includes r.body, "Hello &lt;b&gt;world&lt;/b&gt;"
      r = b.get("/admin/posts?q=Hello")
      assert_includes r.body, "/admin/posts/#{id}"
      t = b.token("/admin/posts/#{id}/edit")
      r = b.post("/admin/posts/#{id}", "_method" => "patch", "post[title]" => "public", "authenticity_token" => t)
      assert_equal "303", r.code
      t = b.token("/admin/posts/new")
      b.post("/admin/posts", "post[title]" => "draft", "authenticity_token" => t)
      r = b.post("/admin/posts", "post[title]" => "no token")
      assert_equal "422", r.code, "CSRF"
      r = b.get("/admin/users")
      assert_includes r.body, "boss@example.com"
      t = b.token("/admin/posts/#{id}")
      r = b.post("/admin/logout", "authenticity_token" => t)
      assert_equal "303", r.code
      assert_equal "303", b.get("/admin").code, "logged out"
    end
  end

  def test_e_roles_permissions_and_refusals
    serve(BIN_A, 2) do |port, _log|
      u = Browser.new(port)
      t = u.token("/sign_up")
      r = u.post("/sign_up", "user[email]" => "viewer@example.com", "user[password]" => "viewer-pass-123",
                             "user[password_confirmation]" => "viewer-pass-123", "authenticity_token" => t)
      assert_equal "302", r.code
      v = Browser.new(port)
      v.admin_login("viewer@example.com", "viewer-pass-123")
      %w[/admin /admin/posts].each do |p|
        assert_equal "403", v.get(p).code, "a signed-in non-admin: #{p}"
      end
      %w[/dashboard /dashboard/data/home /jobs /jobs/data].each do |p|
        assert_equal "404", v.get(p).code, "the authenticate rule refuses a non-admin, as Rails' routes do: #{p}"
      end
      a = Browser.new(port)
      a.admin_login("boss@example.com", "correct-horse-9")
      r = a.get("/admin/groups/new")
      assert_includes r.body, "name=\"perm[posts.view]\""
      assert_includes r.body, "name=\"perm[users.delete]\""
      vid = r.body[/name="member\[(\d+)\]" value="1"> viewer@example.com/, 1]
      refute_nil vid
      t = r.body[/name="authenticity_token" value="([^"]+)"/, 1]
      r = a.post("/admin/groups", "name" => "Viewers", "perm[posts.view]" => "1", "perm[bogus.view]" => "1", "member[#{vid}]" => "1",
                                  "authenticity_token" => t)
      assert_equal "303", r.code
      assert_includes a.get("/admin/groups").body, "Viewers"
      r = v.get("/admin")
      assert_equal "200", r.code, "a member of a group with a permission is staff"
      assert_includes r.body, "href=\"/admin/posts\""
      refute_includes r.body, "href=\"/admin/users\""
      refute_includes r.body, "href=\"/admin/groups\""
      r = v.get("/admin/posts")
      assert_equal "200", r.code
      refute_includes r.body, "/admin/posts/new"
      refute_includes r.body, "/edit\""
      pid = r.body[%r{/admin/posts/(\d+)"}, 1]
      assert_equal "200", v.get("/admin/posts/#{pid}").code
      assert_equal "403", v.get("/admin/posts/#{pid}/edit").code
      assert_equal "403", v.get("/admin/posts/new").code
      assert_equal "403", v.get("/admin/users").code
      assert_equal "403", v.get("/admin/groups").code
      t = v.token("/admin/posts")
      assert_equal "403", v.post("/admin/posts/#{pid}", "_method" => "delete", "authenticity_token" => t).code
      assert_equal "403", v.post("/admin/posts/#{pid}", "_method" => "patch", "post[title]" => "x", "authenticity_token" => t).code
      assert_equal "403", v.post("/admin/groups", "name" => "Mine", "authenticity_token" => t).code
      assert_equal "404", v.get("/dashboard").code, "permissions in the admin do not open the dashboard"
      # app-code policies: the scope, allowed_to?, and authorize's 403
      r = v.get("/posts_visible")
      assert_equal "200", r.code
      assert_equal "public can_edit=false", r.body
      r = a.get("/posts_visible")
      assert_match(/public,draft|draft,public/, r.body)
      assert_includes r.body, "can_edit=true"
      t = v.token("/posts/#{pid}/edit")
      r = v.post("/posts/#{pid}", "_method" => "patch", "post[title]" => "hacked", "authenticity_token" => t)
      assert_equal "403", r.code, "authorize refuses (Rusp::NotAuthorized)"
      t = a.token("/posts/#{pid}/edit")
      r = a.post("/posts/#{pid}", "_method" => "patch", "post[title]" => "public", "authenticity_token" => t)
      assert_includes %w[302 303], r.code
    end
  end

  def test_f_dashboard_pages_and_data
    serve(BIN_A, 3) do |port, _log|
      anon = Browser.new(port)
      %w[/dashboard /dashboard/os /dashboard/data/home].each do |p|
        r = anon.get(p)
        assert_equal "303", r.code, p
        assert_equal "/sign_in", URI(r["location"]).path, "signed out: the app's sign-in"
      end
      b = Browser.new(port)
      b.admin_login("boss@example.com", "correct-horse-9")
      r = b.get("/dashboard")
      assert_equal "200", r.code
      assert_includes r.body, "/dashboard/cable"
      %w[metrics requests database websockets cache logs errors jobs supervision os].each do |page|
        assert_equal "200", b.get("/dashboard/#{page}").code, page
      end
      assert_includes b.get("/dashboard/os?fragment=1").body, "Open sockets"
      r = b.get("/dashboard/data/home")
      assert_equal "200", r.code
      d = JSON.parse(r.body)
      assert_equal "production", d["environment"]
      refute_empty d["processes"]
      assert d["processes"].any? { |p| p["alive"] && p["rss"].to_i > 0 }
      assert d["os"]["memory_kb"].to_i > 0
      assert d["os"]["disk_kb"].to_i > 0
      assert_kind_of Array, d["per_second"]
      assert_equal "404", b.get("/rusp/dashboard").code, "the mount replaces /rusp/dashboard"
    end
  end

  def test_g_jobs_failed_job_error_backtrace_and_retry
    FileUtils.rm_f(File.join(APP, "tmp/flaky_ok"))
    FileUtils.rm_f(File.join(APP, "tmp/flaky_done"))
    serve(BIN_A, 4) do |port, _log|
      b = Browser.new(port)
      b.admin_login("boss@example.com", "correct-horse-9")
      # (failed jobs an earlier test left: test_g2's FlakyJob runs first, in name order)
      before = JSON.parse(b.get("/jobs/data").body)["counts"]["failed"].to_i
      assert_equal "queued", Browser.new(port).get("/enqueue").body
      jid = nil
      Timeout.timeout(30) do
        loop do
          r = b.get("/jobs?state=failed")
          jid = r.body[%r{href="/jobs/jobs/(\d+)"}, 1]
          break if jid
          sleep 0.3
        end
      end
      r = b.get("/jobs/jobs/#{jid}")
      assert_includes r.body, "boom 1"
      assert_includes r.body, "Backtrace"
      Timeout.timeout(30) { sleep 0.3 until JSON.parse(b.get("/jobs/data").body)["counts"]["failed"].to_i == before + 1 }
      t = r.body[/name="authenticity_token" value="([^"]+)"/, 1]
      assert_includes %w[401 403 422], Browser.new(port).post("/jobs/jobs/#{jid}/retry", "authenticity_token" => t).code, "signed out"
      assert_equal "422", b.post("/jobs/jobs/#{jid}/retry", {}).code, "CSRF"
      File.write(File.join(APP, "tmp/flaky_ok"), "1")
      r = b.post("/jobs/jobs/#{jid}/retry", "authenticity_token" => t)
      assert_equal "302", r.code
      Timeout.timeout(30) { sleep 0.2 until File.exist?(File.join(APP, "tmp/flaky_done")) }
      Timeout.timeout(10) { sleep 0.2 until JSON.parse(b.get("/jobs/data").body)["counts"]["done"].to_i >= 1 }
      assert_includes b.get("/jobs?state=done").body, "FlakyJob"
      t = b.token("/jobs")
      assert_equal "302", b.post("/jobs/queues/default/pause", "authenticity_token" => t).code
      assert_includes b.get("/jobs").body, "paused"
      assert_equal "302", b.post("/jobs/queues/default/resume", "authenticity_token" => t).code
      assert_equal "200", b.get("/jobs/recurring").code
    end
  end

  def test_g2_the_tools_are_live_views
    FileUtils.rm_f(File.join(APP, "tmp/flaky_ok"))
    serve(BIN_A, 4) do |port, _log|
      anon = Browser.new(port)
      assert_nil anon.get("/admin/login").body[/rusp-token="([^"]+)"/, 1], "the login page is not a live view"
      b = Browser.new(port)
      b.admin_login("boss@example.com", "correct-horse-9")
      r = b.get("/admin/posts")
      assert_includes r.body, "rusp-live=\"Rusp::ToolLive\""
      assert_includes r.body, "/admin/cable"
      # a signed-out socket with the admin's page token: the in-process page is refused, the browser is sent to load it
      tok = r.body[/rusp-token="([^"]+)"/, 1]
      ws = LiveSocket.new(port, "/admin/cable", "")
      ws.send_text(JSON.generate("command" => "subscribe", "identifier" => JSON.generate("channel" => "Live", "n" => 1)))
      ws.send_text(JSON.generate([1, { "action" => "j", "t" => tok, "u" => "http://127.0.0.1:#{port}/admin/posts" }]))
      reply = ws.read_text
      assert_includes reply, "\"redirect\"", "no session: the page loads (and gets the login)"
      refute_includes reply, "New post"
      ws.close
      # signed in: the page renders live, links are patches, forms run in place
      ws, joined = b.live("/admin/posts", "/admin/cable")
      assert_includes joined, "rusp-patch"
      assert_includes joined, 'rusp-submit=\\"tl_get\\"', "GET forms navigate live (the diff is JSON)"
      t = b.token("/admin/posts/new")
      assert_equal "303", b.post("/admin/posts", "post[title]" => "Seen live", "post[body]" => "x", "authenticity_token" => t).code
      assert_includes ws.until_text(/Seen live/), "Seen live", "a record created elsewhere reaches the open page"
      ws.send_text(JSON.generate([1, { "action" => "e", "e" => "tl_get", "v" => { "q" => "nothing-matches-this", "_target" => "q", "_rl_to" => "/admin/posts" } }]))
      reply = ws.until_text(/nothing-matches-this|No posts match/)
      assert_match(/No posts match/, reply, "live search")
      assert_includes reply, "\"pr\"", "the address bar follows (replaced while typing)"
      ws.send_text(JSON.generate([1, { "action" => "e", "e" => "tl_validate",
                                       "v" => { "post[title]" => "", "_rl_to" => "/admin/posts", "authenticity_token" => t } }]))
      assert_match(/can(&#39;|')t be blank/, ws.until_text(/blank/), "validation as typed")
      ws.close
      # jobs: a job that fails shows up in the open monitor
      ws, joined = b.live("/jobs", "/jobs/cable")
      assert_includes joined, "Queues and jobs"
      assert_equal "queued", anon.get("/enqueue").body
      assert_includes ws.until_text(/boom/), "FlakyJob", "the runner's broadcast reaches the monitor"
      ws.close
      # the dashboard: pushed by the server, the browser sends nothing
      page = b.get("/dashboard/requests").body
      refute_includes page, "rusp-every", "no client tick"
      tok = page[/rusp-token="([^"]+)"/, 1]
      ws = LiveSocket.new(port, "/dashboard/cable", b.cookie)
      ws.send_text(JSON.generate("command" => "subscribe", "identifier" => JSON.generate("channel" => "Live", "n" => 1)))
      ws.send_text(JSON.generate([1, { "action" => "j", "t" => tok, "u" => "http://127.0.0.1:#{port}/dashboard/requests" }]))
      ws.read_text
      anon.get("/posts")
      assert_includes ws.read_text(5), "\"message\":[{", "a push (a one-element array), unasked"
      ws.close
    end
  end

  # Navigating inside each tool is a live patch: the next page comes over
  # the tool's socket (no page load), the URL changes in the browser.
  def test_g3_navigation_inside_each_tool_is_live
    serve(BIN_A, 4) do |port, _log|
      b = Browser.new(port)
      b.admin_login("boss@example.com", "correct-horse-9")
      # (the page heading, as the diff JSON writes it: <h1> or \u003ch1\u003e)
      [["/admin/posts", "/admin/cable", "/admin/users", /(?:<|\\u003c)h1(?:>|\\u003e)[^"]*Users/],
       ["/jobs", "/jobs/cable", "/jobs/recurring", /Recurring jobs/],
       ["/dashboard/requests", "/dashboard/cable", "/dashboard/database", /(?:<|\\u003c)h1(?:>|\\u003e)Database/]].each do |from, cable, to, want|
        ws, = b.live(from, cable)
        ws.send_text(JSON.generate([1, { "action" => "p", "u" => "http://127.0.0.1:#{port}#{to}" }]))
        got = ws.until_text(Regexp.union(want, /"redirect"/))
        refute_includes got, "\"redirect\"", "#{from} -> #{to}: no page load"
        assert_match want, got, "#{from} -> #{to}"
        ws.close
      end
      # the dashboard's job actions run in place too (the form's CSRF token must be the page's)
      page = b.get("/dashboard/jobs").body
      csrf = page[/name="csrf-token" content="([^"]+)"/, 1]
      ws, = b.live("/dashboard/jobs", "/dashboard/cable")
      ws.send_text(JSON.generate([1, { "action" => "e", "e" => "dash_post", "v" => { "_rl_to" => "/dashboard/queues/default/pause", "authenticity_token" => csrf } }]))
      got = ws.until_text(/Paused queue default|"redirect"/)
      refute_includes got, "\"redirect\"", "a job action: no page load"
      ws.send_text(JSON.generate([1, { "action" => "e", "e" => "dash_post", "v" => { "_rl_to" => "/dashboard/queues/default/resume", "authenticity_token" => csrf } }]))
      assert_includes ws.until_text(/Resumed queue default/), "Resumed queue default"
      ws.close
    end
  end

  def test_h_settings_move_and_open_with_a_production_warning
    serve(BIN_A, 5, "RUSP_ADMIN_PATH" => "/backoffice", "RUSP_JOBS_PUBLIC" => "1", "RUSP_DASHBOARD" => "0") do |port, log|
      anon = Browser.new(port)
      assert_equal "404", anon.get("/admin/login").code
      assert_equal "200", anon.get("/backoffice/login").code
      assert_equal "200", anon.get("/jobs").code, "config.jobs.public"
      assert_equal "200", anon.get("/jobs/data").code
      assert_equal "404", anon.get("/dashboard").code, "config.dashboard.enabled = false"
      assert_match(/the job monitor at \/jobs is open to everyone/, File.read(log))
    end
    serve(BIN_A, 6, "RUSP_DASHBOARD_PUBLIC" => "1") do |port, log|
      assert_equal "200", Browser.new(port).get("/dashboard/data/home").code
      assert_match(/the dashboard at \/dashboard is open to everyone/, File.read(log))
      assert_equal "303", Browser.new(port).get("/jobs").code
    end
  end

  def test_i_rusp_check_and_report_name_the_tools
    out, = rusp("check", env: { "RUSP_JOBS_PUBLIC" => "1" })
    assert_match(%r{mounted.*admin /admin, dashboard /dashboard, jobs /jobs, mailbox /mail}, out)
    assert_match(/jobs access.*open to everyone in production/, out)
    refute_match(/deprecated/, out, "a new app has nothing in the older places")
  end

  # ---- the development build: the mail inbox

  # The development build as `rusp server` runs it: on Fluxpinel when it is
  # installed beside Spinel (the sources, no compile), else compiled.
  def dev_server_command
    spinel = ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel")
    interp = [File.join(File.dirname(spinel), "fluxpinel/build/fluxpinel"), File.join(File.dirname(spinel), "bin/fluxpinel")].find { |f| File.exist?(f) }
    if interp && File.exist?(File.join(ROOT, "build/sqlite/librusp_sqlite3.dylib"))
      build!("--sources")
      [[interp, File.join(APP, "tmp/rusp/main.rb")], { "DYLD_LIBRARY_PATH" => File.join(ROOT, "build/sqlite"), "LD_LIBRARY_PATH" => File.join(ROOT, "build/sqlite") }]
    else
      build!("--dev")
      assert_includes File.binread(File.join(APP, "tmp/rusp/shop-dev")), "RuspMailboxController"
      [[File.join(APP, "tmp/rusp/shop-dev")], {}]
    end
  end

  def test_j_mail_sent_in_development_appears_at_mail
    cmd, extra = dev_server_command
    assert_includes File.read(File.join(APP, "tmp/rusp/main.rb")), "rusp_mail/inbox"
    assert_match(/Rusp::Mailbox\.rusp_mount\(self, "\/mail"\) if Rusp\.env\.development\?/, File.read(File.join(APP, "tmp/rusp/routes.rb")))
    inbox = File.join(WORK, "inbox")
    serve(cmd, 7, extra.merge("RUSP_ENV" => "development", "RUSP_MAIL_INBOX_DIR" => inbox)) do |port, _log|
      b = Browser.new(port)
      r = b.get("/mail")
      assert_equal "200", r.code, "no login: development only"
      assert_includes r.body, "Your inbox is empty"
      assert_includes r.body, "NotifierMailer.hello(to).deliver_later", "the snippet is one of the app's mailers"
      ws, joined = b.live("/mail", "/mail/cable")
      assert_includes joined, "Your inbox is empty", "the inbox's live view renders on join"
      assert_equal "sent", b.get("/send_mail?to=ann@example.com").body
      assert_includes ws.until_text(/Notifier hello/), "Notifier hello", "a delivered mail appears in the open inbox"
      ws.close
      r = b.get("/mail")
      assert_includes r.body, "Notifier hello"
      id = r.body[%r{href="/mail/(\d+-[0-9a-f]+)"}, 1]
      refute_nil id
      # the message's Source tab: a live patch over the inbox's socket, no page load
      ws, = b.live("/mail", "/mail/cable")
      ws.send_text(JSON.generate([1, { "action" => "p", "u" => "http://127.0.0.1:#{port}/mail/#{id}?tab=raw" }]))
      got = ws.until_text(/raw\?download=1|"redirect"/)
      refute_includes got, "\"redirect\"", "/mail -> /mail/#{id}?tab=raw: no page load"
      ws.close
      assert_equal 1, JSON.parse(b.get("/mail/poll").body)["count"].to_i
      r = b.get("/mail/#{id}/html")
      assert_includes r.body, "NotifierMailer#hello"
      assert_match(/sandbox/, r["content-security-policy"])
      assert_includes b.get("/mail/#{id}/text").body, "Hi"
      assert_includes b.get("/mail/#{id}/raw").body, "Subject: Notifier hello"
      r = b.get("/mail/#{id}/attachments/0")
      assert_equal "Remember the milk.", r.body
      assert_match(/attachment; filename="notes.txt"/, r["content-disposition"])
      assert_includes %w[400 404], b.get("/mail/..%2F..%2Fetc%2Fpasswd").code
      t = b.token("/mail")
      assert_equal "422", b.post("/mail/clear", {}).code, "CSRF"
      assert_equal "302", b.post("/mail/clear", "authenticity_token" => t).code
      assert_equal 0, JSON.parse(b.get("/mail/poll").body)["count"].to_i
      # the empty inbox's "Send a test email": through the app's mail setup, into the inbox
      t = b.token("/mail")
      assert_equal "422", b.post("/mail/test", {}).code, "CSRF"
      assert_equal "303", b.post("/mail/test", "authenticity_token" => t).code
      assert_equal 1, JSON.parse(b.get("/mail/poll").body)["count"].to_i
      assert_includes b.get("/mail").body, "Test email from"
    end
    # development's open pages answer only this machine (Rusp::Peer)
    lan = Socket.ip_address_list.find { |a| a.ipv4? && !a.ipv4_loopback? && !a.ipv4_multicast? }&.ip_address
    serve(cmd, 6, extra.merge("RUSP_ENV" => "development", "RUSP_MAIL_INBOX_DIR" => inbox, "HOST" => "0.0.0.0")) do |port, _log|
      local = Browser.new(port)
      assert_includes local.get("/boom").body, "a detail only this machine may see", "a local client sees the details"
      assert_equal "200", local.get("/mail").code
      proxied = { "X-Forwarded-For" => "203.0.113.9" }
      r = local.get("/boom", proxied)
      assert_equal "500", r.code
      refute_includes r.body, "a detail only this machine may see", "through a proxy: the plain 500"
      assert_equal "404", local.get("/mail", proxied).code
      if lan
        r = Net::HTTP.start(lan, port) { |h| h.get("/boom") }
        assert_equal "500", r.code
        refute_includes r.body, "a detail only this machine may see", "a client on the network: the plain 500"
        assert_equal "404", Net::HTTP.start(lan, port) { |h| h.get("/mail") }.code
      end
    end
    serve(cmd, 6, extra.merge("RUSP_ENV" => "development", "RUSP_MAIL_INBOX_DIR" => inbox, "RUSP_DEV_NETWORKS" => "*")) do |port, _log|
      assert_equal "200", Browser.new(port).get("/mail", "X-Forwarded-For" => "203.0.113.9").code, "RUSP_DEV_NETWORKS lets others in"
    end
    serve(cmd, 8, extra.merge("RUSP_ENV" => "production", "RUSP_MAIL_INBOX_DIR" => inbox)) do |port, _log|
      assert_equal "404", Browser.new(port).get("/mail").code, "compiled in, still only in development"
    end
  end

  # ---- overriding, replacing and removing tools (changes the app: last)

  def test_k_override_replace_remove
    # the job monitor moved behind a constraint and the app's own rule, with
    # its own index view; the admin replaced by another module; the policy
    # layer replaced; the dashboard's line removed
    edit("config/routes.rb") do |s|
      s.sub(/^  authenticate :user.*?\n  end\n/m, "  constraints(->(r) { r.header(\"x-ops\") == \"1\" }) do\n    mount Rusp::Jobs => \"/ops/jobs\"\n  end\n")
       .sub("  mount Rusp::Admin => \"/admin\"\n", "  mount BackOffice => \"/admin\"\n")
       .sub("  get \"up\" => \"rusp/health#show\", as: :rusp_health_check\n", "")
    end
    write("config/initializers/tools.rb", "Rusp::Jobs.authenticate_with { |c| c.request.header(\"x-ops-key\") == \"letmein\" }\n")
    write("app/views/rusp_jobs/index.html.erb", "<h1>Our own jobs page</h1>\n<p id=\"queues\"><%= @jobs_queues.size %> queue(s)</p>\n")
    write("config/initializers/back_office.rb", <<~RUBY)
      # Another admin, mounted where Rusp::Admin was.
      module BackOffice
        def self.rusp_mount(router, path)
          router.get path, to: "back_office#index"
        end
      end
    RUBY
    write("app/controllers/back_office_controller.rb", "class BackOfficeController < ApplicationController\n  def index\n    render plain: \"back office\"\n  end\nend\n")
    edit("app/controllers/application_controller.rb") do |s|
      s.sub(/\nend\s*\z/, "\n\n  # another authorization layer: everything allowed, and said so\n" \
                         "  def authorize(record, query = nil)\n    @rusp_authorized = true\n    response.headers[\"X-Authorized-By\"] = \"other\"\n    record\n  end\nend\n")
    end
    build!
    serve(File.join(APP, "bin/shop"), 9) do |port, _log|
      b = Browser.new(port)
      assert_equal "back office", b.get("/admin").body
      assert_equal "404", b.get("/admin/login").code
      assert_equal "404", b.get("/dashboard").code
      assert_equal "404", b.get("/up").code, "the health check line removed"
      assert_equal "404", b.get("/jobs").code
      assert_equal "404", b.get("/ops/jobs").code, "the constraint"
      assert_equal "403", b.get("/ops/jobs", "x-ops" => "1").code, "the app's rule"
      r = b.get("/ops/jobs", "x-ops" => "1", "x-ops-key" => "letmein")
      assert_equal "200", r.code
      assert_includes r.body, "Our own jobs page"
      r = b.get("/posts_visible")
      assert_equal "other", r["x-authorized-by"]
    end
    bin = File.binread(File.join(APP, "bin/shop"))
    refute_includes bin, "RuspDashboardController"
    refute_includes bin, "RuspAdminController"
    refute_includes bin, "rusp_admin_audit"
    refute File.exist?(File.join(APP, "tmp/rusp/admin.rb"))
  end

  def test_l_a_removed_mount_leaves_the_binary_of_a_tree_that_never_had_it
    skip "RUSP_MODULES_SKIP_IDENTICAL=1" if ENV["RUSP_MODULES_SKIP_IDENTICAL"] == "1"
    built = File.binread(File.join(APP, "bin/shop"))
    # the same sources at the same path, never built with the tools
    fresh = APP + "-fresh"
    FileUtils.cp_r(APP, fresh)
    FileUtils.rm_rf(File.join(fresh, "build"))
    FileUtils.rm_f(File.join(fresh, "bin/shop"))
    FileUtils.mv(APP, APP + "-built")
    FileUtils.mv(fresh, APP)
    begin
      build!
      assert File.binread(File.join(APP, "bin/shop")) == built, "byte for byte the same binary"
    ensure
      FileUtils.rm_rf(APP)
      FileUtils.mv(APP + "-built", APP)
    end
  end
end

# rusp new's options for the tools (no build).
class ModulesNewOptionsTest < Minitest::Test
  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def new_app(name, *opts)
    out, st = rusp("new", name, *opts, dir: WORK)
    assert st.success?, out
    File.join(WORK, name)
  end

  def test_skip_options_leave_each_part_out
    app = new_app("nodash", "--skip-dashboard", "--skip-mailbox")
    routes = File.read(File.join(app, "config/routes.rb"))
    refute_includes routes, "Rusp::Dashboard"
    refute_includes routes, "Rusp::Mailbox"
    assert_includes routes, "mount Rusp::Admin => \"/admin\""
    assert_includes routes, "mount Rusp::Jobs => \"/jobs\""
    # deleting a line gives the same routes as never having it
    full = NEW_ROUTES.lines.reject { |l| l.include?("Rusp::Dashboard") || l.include?("Rusp::Mailbox") }.join
    assert_equal full.gsub(/^.*sign.*\n|^.*password.*\n|^.*confirm.*\n|^.*two_factor.*\n|^.*magic_link.*\n/, ""),
                 routes.gsub(/^.*sign.*\n|^.*password.*\n|^.*confirm.*\n|^.*two_factor.*\n|^.*magic_link.*\n/, "")

    app = new_app("noauth", "--skip-auth")
    refute File.exist?(File.join(app, "app/models/user.rb"))
    assert_match(/http_basic/, File.read(File.join(app, "config/initializers/admin.rb")), "without users the admin is behind HTTP Basic")
    refute_includes File.read(File.join(app, "config/routes.rb")), "Rusp::Auth"
    refute_includes File.read(File.join(app, "Gemfile")), "rusp_auth"

    app = new_app("bare", "--skip-tools")
    routes = File.read(File.join(app, "config/routes.rb"))
    refute_match(/mount Rusp::(Admin|Dashboard|Jobs|Mailbox)/, routes)
    assert_match(/^  mount Rusp::Auth => "\/"/, routes, "authentication stays: its mount line")
    refute File.exist?(File.join(app, "config/initializers/admin.rb"))
    refute File.exist?(File.join(app, "config/admin.rb"))
    assert File.exist?(File.join(app, "app/models/user.rb")), "authentication stays"

    app = new_app("noar", "--skip-active-record")
    refute_match(/mount Rusp::(Admin|Jobs|Mailbox)/, File.read(File.join(app, "config/routes.rb")))
  end

  # The tools are first-party gems: rusp new names them in the Gemfile, at
  # Rusp's version (rusp_mail in the development group); a --skip option
  # leaves out the gem with the mount line.
  def test_the_tools_are_gems_in_the_new_apps_gemfile
    version = File.read(File.join(ROOT, "lib/rusp.rb"))[/^\s*VERSION = "([^"]+)"/, 1]
    gemfile = File.read(File.join(APP, "Gemfile"))
    %w[rusp_auth rusp_admin rusp_dashboard rusp_jobs].each { |g| assert_match(/^gem "#{g}", "#{Regexp.escape(version)}"/, gemfile, g) }
    assert_match(/^group :development do\n(  gem .*\n)*  gem "rusp_mail", "#{Regexp.escape(version)}"/, gemfile)
    %w[rusp_auth rusp_admin rusp_dashboard rusp_jobs rusp_mail].each do |g|
      assert File.exist?(File.join(ROOT, "gems", g, "integration.rusp")), g
      assert_includes File.read(File.join(ROOT, "script/release_gem.rb"))[/^RELEASED_GEMS = .*$/], g, "released with rusp"
      assert_includes File.read(File.join(ROOT, "rusp.gemspec")), "gems/#{g}/", "carried by the rusp gem"
    end
    app = new_app("gemless", "--skip-dashboard", "--skip-mailbox", "--skip-auth")
    gemfile = File.read(File.join(app, "Gemfile"))
    %w[rusp_dashboard rusp_mail rusp_auth].each { |g| refute_includes gemfile, "\"#{g}\"", g }
    %w[rusp_admin rusp_jobs].each { |g| assert_includes gemfile, "gem \"#{g}\"", g }
    refute_match(/"rusp_(auth|admin|dashboard|jobs|mail)"/, File.read(File.join(new_app("gemless_api", "--api"), "Gemfile")), "--api mounts no tool")
  end

  # Customizing authentication is one file each, with generators: where a user lands after sign-in is one method in
  # ApplicationController; restyling the sign-in page is one generated
  # view; a generated controller subclasses the gem's. Only the files
  # written replace the gem's; `only:` and the initializer leave features
  # out; deleting the mount line leaves nothing of it in the build.
  def test_customize_auth_one_file_at_a_time
    app = new_app("custom")
    fresh = Dir.glob(File.join(app, "**/*")).select { |f| File.file?(f) }.to_h { |f| [f, File.read(f)] }
    File.write(File.join(app, "app/controllers/application_controller.rb"),
               File.read(File.join(app, "app/controllers/application_controller.rb")).sub(/end\s*\z/, "\n  def after_sign_in_path_for(user)\n    \"/dashboard\"\n  end\nend\n"))
    out, st = rusp("generate", "auth:views", "sessions", dir: app)
    assert st.success?, out
    view = File.join(app, "app/views/auth/sessions/new.html.erb")
    File.write(view, File.read(view).sub("<h1>Sign in</h1>", "<h1>Welcome back</h1>"))
    touched = Dir.glob(File.join(app, "**/*")).select { |f| File.file?(f) && fresh[f] != File.read(f) }.map { |f| f.delete_prefix(app + "/") }
    assert_equal ["app/controllers/application_controller.rb", "app/views/auth/sessions/new.html.erb"], touched.sort
    out, st = rusp("build", "--sources", dir: app)
    assert st.success?, out
    refute File.exist?(File.join(app, "tmp/rusp/rusp_auth/app/views/auth/sessions/new.html.erb")), "the app's view replaces the gem's"
    assert File.exist?(File.join(app, "tmp/rusp/rusp_auth/app/views/auth/registrations/new.html.erb")), "the others stay the gem's"
    assert_includes File.read(File.join(app, "tmp/rusp/views.rb")), "Welcome back"
    out, st = rusp("generate", "auth:controllers", "sessions", dir: app)
    assert st.success?, out
    assert_match(/class SessionsController < Rusp::Auth::SessionsController\n/, File.read(File.join(app, "app/controllers/sessions_controller.rb")))
    File.write(File.join(app, "config/routes.rb"), File.read(File.join(app, "config/routes.rb")).sub(/  mount Rusp::Auth => "\/"[^\n]*/, "  mount Rusp::Auth => \"/\", only: [:sign_in, :passwords]"))
    out, st = rusp("build", "--sources", dir: app)
    assert st.success?, out
    refute File.exist?(File.join(app, "tmp/rusp/rusp_auth/app/controllers/sessions_controller.rb")), "the app's controller replaces the generated one"
    assert_includes File.read(File.join(app, "tmp/rusp/routes.rb")), "Rusp::Auth.rusp_mount(self, \"/\", only: [:sign_in, :passwords])"
    File.write(File.join(app, "config/routes.rb"), File.read(File.join(app, "config/routes.rb")).sub(/^  mount Rusp::Auth[^\n]*\n/, ""))
    FileUtils.rm_f(File.join(app, "app/controllers/sessions_controller.rb"))
    out, st = rusp("build", "--sources", dir: app)
    assert st.success?, out
    refute File.exist?(File.join(app, "tmp/rusp/rusp_auth")), "no engine files without the mount"
    refute_match(%r{tmp/rusp/rusp_auth|Rusp::Auth\.rusp_mount}, File.read(File.join(app, "tmp/rusp/main.rb")) + File.read(File.join(app, "tmp/rusp/routes.rb")))
  end

  # A mount line whose gem the Gemfile lacks stops the build with the line
  # to add; rusp check reports it and rusp gems:check --fix adds the gem.
  # A gem whose tool no line mounts is not compiled in.
  def test_a_mount_line_needs_its_gem
    app = new_app("nogem", "--skip-jobs")
    File.write(File.join(app, "config/routes.rb"), File.read(File.join(app, "config/routes.rb")).sub("  mount Rusp::Admin", "  mount Rusp::Jobs => \"/jobs\"\n  mount Rusp::Admin"))
    out, st = rusp("build", "--sources", dir: app)
    refute st.success?, out
    assert_match(%r{config/routes\.rb:\d+ mounts Rusp::Jobs, but the Gemfile has no gem "rusp_jobs": add it \(rusp gems:check --fix adds it\)}, out)
    out, = rusp("check", dir: app)
    assert_match(/mounts Rusp::Jobs, but the Gemfile has no gem "rusp_jobs"/, out)
    out, = rusp("gems:check", "--fast", "--fix", dir: app)
    assert_match(/added gem "rusp_jobs"/, out)
    assert_match(/^gem "rusp_jobs"$/, File.read(File.join(app, "Gemfile")))
    out, st = rusp("build", "--sources", dir: app)
    assert st.success?, out
    assert_includes File.read(File.join(app, "tmp/rusp/main.rb")), "rusp_jobs/monitor"
    # the gem kept, the line deleted: nothing of the tool in the build
    File.write(File.join(app, "config/routes.rb"), File.read(File.join(app, "config/routes.rb")).sub("  mount Rusp::Jobs => \"/jobs\"\n", ""))
    out, st = rusp("build", "--sources", dir: app)
    assert st.success?, out
    refute_includes File.read(File.join(app, "tmp/rusp/main.rb")), "rusp_jobs/monitor"
  end

  MODULE_FILES = %w[gems/rusp_admin/ gems/rusp_auth/ gems/rusp_jobs/ gems/rusp_mail/ gems/rusp_dashboard/ lib/rusp/controller/authorization.rb
                    lib/rusp/routing/mounts.rb lib/rusp/server/peer.rb lib/rusp/support/tool_settings.rb
                    lib/rusp/telemetry/os_data.rb].freeze

  # The files a program loads (Spinel's load graph), relative to ROOT.
  def program_files(main)
    spinel = ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel")
    out, = Open3.capture2e(spinel, main, "--dump-load-graph")
    out.scan(/^file \d+ (.+)$/).flatten.map { |f| File.expand_path(f).delete_prefix(ROOT + "/") }
  end

  # The revision a bare app's framework files are compared with
  # (RUSP_MODULES_BASE, default the newest release tag:
  # the modules are released, so what a bare app loads must not have
  # changed since but on purpose), when it is another revision than this one.
  def base_rev
    rev = ENV["RUSP_MODULES_BASE"].to_s
    rev = Open3.capture2("git", "-C", ROOT, "tag", "--list", "v*", "--sort=-v:refname")[0].lines.first.to_s.strip if rev.empty?
    return nil if rev.empty?
    base, st = Open3.capture2("git", "-C", ROOT, "rev-parse", "--verify", "-q", rev)
    head, = Open3.capture2("git", "-C", ROOT, "rev-parse", "HEAD")
    st.success? && base.strip != head.strip ? rev : nil
  end

  # Framework files a bare app loads that changed since a base release on
  # purpose (not module code reaching it), with why; per base, so a newer
  # release tag compares every file again.
  CORE_CHANGES = {
    "v0.1.0.alpha4" => {
      "lib/rusp/server/server.rb" => "the event loop runs due coroutine timers each pass, so a spawned block's sleep wakes with no request in flight; solo mode; parts gated by RUSP_COROUTINES/LIVE/TURBO/REDIRECTS/REQUEST_LOG",
      "lib/rusp.rb" => "0.1.0.alpha5's version; solo mode and the gated parts; lib/rusp/stdlib on the feature path",
      "lib/rusp/crypto/digest.rb" => "Digest with CRuby's API (the console's crash with real gems)",
      "lib/rusp/server/native.rb" => "solo mode and its watchdog",
      "lib/rusp/server/lean_master.rb" => "solo mode and its watchdog",
      "lib/rusp/server/supervision.rb" => "solo mode; drains close idle keep-alive connections",
      "lib/rusp/server/memory.rb" => "solo mode's text release",
      "lib/rusp/server/response.rb" => "solo mode",
      "lib/rusp/server/park.rb" => "parked requests gated by RUSP_COROUTINES",
      "lib/rusp/controller/controller.rb" => "parts gated at build time",
      "lib/rusp/support/request_log.rb" => "the request log gated by RUSP_REQUEST_LOG",
      "lib/rusp/cable/cable.rb" => "solo mode",
      "lib/rusp/telemetry/native.rb" => "solo mode",
      "lib/rusp/jobs/jobs.rb" => "solo mode: the job runner's start; the job monitor's change hooks",
      "lib/rusp/provided/rack.rb" => "solo mode",
      "lib/rusp/record/migration.rb" => "create_table without IF NOT EXISTS (Rails' error on a table that exists); solo mode",
      "lib/rusp/record/db_tasks.rb" => "db: task errors name the migration's file and line",
      "lib/rusp/server/dev_loop.rb" => "live reload pushed over a WebSocket (development builds)",
      "lib/rusp/server/dev_reload.rb" => "live reload pushed over a WebSocket (development builds)",
      "lib/rusp/support/dev_errors.rb" => "solo mode",
      "lib/rusp/testing/test_case.rb" => "solo mode in tests"
    }
  }
  # Since 0.1.0.alpha5 (and its hotfix): development's memory and db: task time.
  ALPHA6_CORE = {
    "lib/rusp.rb" => "one web worker in development (dev_workers?)",
    "lib/rusp/server/server.rb" => "the master samples its own memory for the dashboard; a default pool of one worker stops it when quiet",
    "lib/rusp/server/memory.rb" => "a default pool of one worker stops it when quiet ($rusp_solo_retire)",
    "lib/rusp/telemetry/telemetry.rb" => "Telemetry.master_tick: the master's memory",
    "lib/rusp/telemetry/native.rb" => "private memory per process",
    "lib/rusp/telemetry/db.rb" => "the telemetry's heartbeat of the job runner starts no runner (a quiet hook)",
    "lib/rusp/record/migration.rb" => "a database app: one web worker in development",
    "lib/rusp/jobs/jobs.rb" => "the job runner at the first enqueue when only the telemetry's heartbeat hooks it",
    "lib/rusp/server/lean_master.rb" => "one malloc magazine for the master and its workers (MallocMaxMagazines, lm_one_magazine)"
  }.freeze
  CORE_CHANGES["v0.1.0.alpha5"] = ALPHA6_CORE
  CORE_CHANGES["v0.1.0.alpha5.1"] = ALPHA6_CORE
  CORE_CHANGES.freeze

  # A source as Spinel compiles it: an ffi_source heredoc kept indented
  # (<<-C) or not (<<~C) is the same C to the C compiler.
  def same_code(src)
    src.gsub(/ffi_source <<~(['"]?)C/) { "ffi_source <<-#{$1}C" }
  end

  # An app with every module unmounted loads none of their code, and the
  # framework files it loads are those of the base revision: the same
  # sources, so the same binary (Spinel's output is a function of them).
  def assert_loads_no_module_code(main)
    files = program_files(main)
    refute_empty files, "spinel --dump-load-graph #{main}"
    lib = files.select { |f| f.start_with?("lib/") }
    MODULE_FILES.each { |m| assert_empty lib.select { |f| f.start_with?(m) }, "#{main} loads #{m}" }
    rev = base_rev
    return if rev.nil?
    lib.each do |f|
      next if CORE_CHANGES.fetch(rev, {}).key?(f)
      old, st = Open3.capture2("git", "-C", ROOT, "show", "#{rev}:#{f}")
      next unless st.success? # a file the base did not have would have shown up above
      assert same_code(old) == same_code(File.read(File.join(ROOT, f))), "#{f} differs from #{rev}: an app without the modules would build another binary"
    end
  end

  def test_hello_and_a_bare_app_load_no_module_code
    assert_loads_no_module_code(File.join(ROOT, "examples/hello/app.rb"))
    app = new_app("bare2", "--skip-tools", "--skip-auth")
    out, st = rusp("build", "--sources", dir: app)
    assert st.success?, out
    main = File.join(app, "tmp/rusp/main.rb")
    refute_match(%r{rusp_mount|tmp/rusp/modules|tool_settings}, File.read(main).sub(/\A.*?\n/, ""))
    # (a release build: --sources is the development build, which adds lib/rusp/server/peer.rb)
    release = File.read(main).sub("$rusp_default_env = \"development\"", "$rusp_default_env = \"production\"")
                         .lines.reject { |l| l.include?("rusp/server/peer") }.join
    File.write(File.join(app, "tmp/rusp/release_main.rb"), release)
    assert_loads_no_module_code(File.join(app, "tmp/rusp/release_main.rb"))
  end

  # An app with the tools' settings in their older places: rusp check reports
  # each (deprecated, still working) with where it moves, and --fix moves
  # them: the health check into the routes, authenticate :admin into an
  # authenticate block, the admin's hooks into its controller.
  def test_check_reports_and_fix_moves_the_older_places
    app = new_app("olden")
    routes = File.read(File.join(app, "config/routes.rb"))
    # (the routes of an app from before: the health line in its old form, no probes)
    File.write(File.join(app, "config/routes.rb"), routes.sub(/  # Health status on \/up.*?\n(  #.*\n)*/, "").gsub(/^  # health_probe.*\n/, "")
                                                     .sub("get \"up\" => \"rusp/health#show\", as: :rusp_health_check", "get \"/up\", to: \"rusp/health#show\", as: \"health_check\""))
    File.write(File.join(app, "config/application.rb"), File.read(File.join(app, "config/application.rb")) +
               "Rusp.health_check \"/up\", database: true\nRusp.health_probe(:cache) { Rusp.cache.write(\"health\", 1); true }\n")
    FileUtils.mkdir_p(File.join(app, "config/initializers"))
    File.write(File.join(app, "config/initializers/tools.rb"), "Rusp::Dashboard.authenticate :admin\nRusp::Jobs.authenticate :admin\n")
    FileUtils.rm_f(File.join(app, "app/controllers/admin/application_controller.rb"))
    # (the admin's settings at their older place, config/admin.rb: still read, with a warning)
    FileUtils.rm_f(File.join(app, "config/initializers/admin.rb"))
    File.write(File.join(app, "config/admin.rb"), <<~RUBY)
      Rusp::Admin.brand "Olden admin"

      # The login form: answer the user, or nil.
      Rusp::Admin.sign_in_with do |controller, email, password|
        user = User.find_by(email: email.to_s.strip.downcase)
        if user && user.authenticate(password.to_s) && !user.two_factor_enabled?
          controller.start_new_session_for(user)
          user
        end
      end
      Rusp::Admin.sign_out_with { |controller| controller.terminate_session }
      Rusp::Admin.authorize { |request, user| Rusp::Authorization.staff?(user) }
    RUBY
    out, = rusp("check", dir: app)
    %w[Rusp.health_check Rusp.health_probe Rusp::Dashboard.authenticate Rusp::Jobs.authenticate Rusp::Admin.sign_in_with
       Rusp::Admin.sign_out_with Rusp::Admin.authorize].each { |x| assert_match(/#{Regexp.escape(x)}.*deprecated; still works/, out, x) }
    assert_includes out, "config/admin.rb is deprecated: move it to config/initializers/admin.rb", "the older place, named once"
    assert_match(/sign_in_with block ends in an `if` with no `else`/, out, "the security problem")
    out, = rusp("check", "--fix", dir: app)
    routes = File.read(File.join(app, "config/routes.rb"))
    assert_includes routes, "get \"up\" => \"rusp/health#show\", as: :rusp_health_check\n  health_probe :database\n  health_probe(:cache) { Rusp.cache.write(\"health\", 1); true }\n"
    assert_includes routes, "  authenticate :user, ->(u) { u.admin? } do\n    mount Rusp::Dashboard => \"/dashboard\"\n    mount Rusp::Jobs => \"/jobs\"\n  end\n"
    refute_match(/^Rusp\./, File.read(File.join(app, "config/application.rb")))
    refute File.exist?(File.join(app, "config/initializers/tools.rb")), "an initializer left with nothing goes"
    ctrl = File.read(File.join(app, "app/controllers/admin/application_controller.rb"))
    assert_includes ctrl, "def sign_in_admin(email, password)"
    assert_includes ctrl, "Rusp::Authorization.staff?(user)"
    assert_equal "Rusp::Admin.brand \"Olden admin\"\n", File.read(File.join(app, "config/initializers/admin.rb")).lines.reject { |l| l.strip.empty? || l.start_with?("#") }.join
    refute File.exist?(File.join(app, "config/admin.rb")), "moved to config/initializers/admin.rb"
    out, = rusp("check", dir: app)
    refute_match(/deprecated|security/, out, "nothing left in the older places")
  end

  def test_admin_create_needs_the_admin_mounted
    app = new_app("noadmin", "--skip-admin")
    out, st = rusp("admin:create", "x@example.com", dir: app)
    refute st.success?
    assert_includes out, "do not mount Rusp::Admin"
  end
end
