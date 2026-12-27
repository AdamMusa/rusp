# Offline support end to end (docs/offline.md): `rusp new`, a scaffold whose
# model has lock_version, `rusp generate pwa`, a release build, then the
# binary (two workers) over raw HTTP: the PWA files, writes repeated under one
# Idempotency-Key (one after the other, at once on several connections, in a
# batch), a key reused for another request, stale updates answered 409 with
# the record as it is, and the browser round trip (test/browser/offline.mjs)
# when a Chromium and Node 22+ are there.
#
#   ruby test/offline_feature_test.rb          (RUSP_TEST_PORT: the app's port)
#   RUSP_OFFLINE_APP=dir ruby test/offline_feature_test.rb
#     (an app this file made and built before: no new build)
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "socket"
require "json"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-offline")
PREBUILT = ENV["RUSP_OFFLINE_APP"].to_s
APP = PREBUILT.empty? ? File.join(WORK, "blog") : File.expand_path(PREBUILT)
PORT = (ENV["RUSP_TEST_PORT"] || "12340").to_i
DB = File.join(WORK, "blog.sqlite3")

def rusp!(*args, dir: APP)
  out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, RUSP, *args, chdir: dir)
  raise "rusp #{args.join(" ")} failed:\n#{out.lines.reject { |l| l.include?("define_method") }.last(40).join}" unless st.success?
  out
end

def edit(rel)
  path = File.join(APP, rel)
  src = File.read(path)
  out = yield(src)
  raise "#{rel}: the edit changed nothing" if out == src
  File.write(path, out)
end

if PREBUILT.empty?
  rusp!("new", "blog", dir: WORK)
  rusp!("generate", "scaffold", "Post", "title:string", "body:text", "lock_version:integer")
  rusp!("generate", "pwa")
  # the form: lock_version hidden, an offline redirect and an optimistic row
  edit("app/views/posts/_form.html.erb") do |s|
    s.sub(/  <div class="field">\n    <%= f.label :lock_version %>\n    <%= f.number_field :lock_version %>\n  <\/div>\n/,
          "  <%= f.hidden_field :lock_version %>\n")
     .sub("<%= form_with model: form do |f| %>",
          "<%= form_with model: form, data: { offline_redirect: posts_path, offline_target: \"posts\", offline_template: \"post_pending\" } do |f| %>")
  end
  edit("app/views/posts/index.html.erb") do |s|
    s.sub("<tbody>", "<tbody id=\"posts\">") +
      "<template id=\"post_pending\"><tr><td>{{title}}</td><td>{{body}}</td><td></td><td>waiting to sync</td></tr></template>\n"
  end
  rusp!("build")
end
BIN = File.join(APP, "bin/blog")
ENVS = { "DATABASE_PATH" => DB, "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64 }
mig, st = Open3.capture2e(ENVS, BIN, "db:migrate", chdir: APP)
raise "db:migrate failed:\n#{mig}" unless st.success?
LOG = File.join(WORK, "server.log")
SERVER = Process.spawn(ENVS.merge("PORT" => PORT.to_s, "RUSP_WORKERS" => "2", "HOST" => "127.0.0.1"), BIN, chdir: APP, out: LOG, err: LOG)
Timeout.timeout(15) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", SERVER) rescue nil
  Process.wait(SERVER) rescue nil
  FileUtils.rm_rf(WORK)
end

# Raw HTTP/1.1, one request per connection (so they spread over the workers).
module Wire
  Resp = Struct.new(:status, :headers, :body)

  def self.call(verb, path, headers: {}, body: "")
    s = TCPSocket.new("127.0.0.1", PORT)
    head = +"#{verb} #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{PORT}\r\nConnection: close\r\n"
    headers.each { |k, v| head << "#{k}: #{v}\r\n" }
    head << "Content-Length: #{body.bytesize}\r\n" unless body.empty? && verb == "GET"
    s.write(head + "\r\n" + body)
    raw = s.read.to_s
    s.close
    top, rest = raw.split("\r\n\r\n", 2)
    lines = top.to_s.split("\r\n")
    h = {}
    lines[1..].to_a.each do |l|
      k, v = l.split(": ", 2)
      key = k.to_s.downcase
      h[key] = h.key?(key) ? "#{h[key]}\n#{v}" : v.to_s
    end
    Resp.new(lines[0].to_s.split(" ")[1].to_i, h, rest.to_s)
  end
end

# A browser's session: its cookie and CSRF token, from the new-post form.
class Session
  attr_reader :cookie, :token

  def initialize
    r = Wire.call("GET", "/posts/new")
    @cookie = r.headers["set-cookie"].to_s.split("\n").map { |c| c.split(";").first }.join("; ")
    @token = r.body[/name="authenticity_token" value="([^"]+)"/, 1].to_s
  end

  def form(fields)
    URI.encode_www_form({ "authenticity_token" => @token }.merge(fields))
  end

  def write(verb, path, fields, extra = {})
    Wire.call(verb, path, body: form(fields),
                          headers: { "Cookie" => @cookie, "Content-Type" => "application/x-www-form-urlencoded", "Accept" => "text/html" }.merge(extra))
  end
end
require "uri"

def count_on_index(text)
  Wire.call("GET", "/posts").body.scan(text).size
end

def post_id(location)
  location.to_s[%r{/posts/(\d+)}, 1].to_i
end

class OfflineFeatureTest < Minitest::Test
  def session
    @session ||= Session.new
  end

  def test_generator_writes_the_files_and_wires_them_in
    %w[app/views/pwa/manifest.json.erb app/views/pwa/service-worker.js app/javascript/offline_config.js
       app/javascript/controllers/outbox_controller.js config/initializers/offline.rb].each do |f|
      assert File.exist?(File.join(APP, f)), f
    end
    routes = File.read(File.join(APP, "config/routes.rb"))
    assert_match "get \"/manifest.json\", to: \"rusp/pwa#manifest\", as: :pwa_manifest", routes
    assert_match "get \"/service-worker\", to: \"rusp/pwa#service_worker\"", routes
    assert_match(/^\s*cable "\/cable"/, routes)
    assert_match "pin \"rusp-offline\"", File.read(File.join(APP, "config/importmap.rb"))
    assert_match "rescue_from Rusp::StaleObjectError, with: :render_offline_conflict",
                 File.read(File.join(APP, "app/controllers/application_controller.rb"))
    layout = File.read(File.join(APP, "app/views/layouts/application.html.erb"))
    assert_match "pwa_manifest_path", layout
    assert_match "turbo_stream_from \"rusp:offline\"", layout
    assert_match "data-controller=\"outbox\"", layout
    out = rusp!("generate", "pwa")
    refute_match(/create|insert|append/, out.lines.reject { |l| l.include?("identical") || l.include?("Next") }.join, "a second run changes nothing")
  end

  def test_manifest_and_service_worker
    m = Wire.call("GET", "/manifest.json")
    assert_equal 200, m.status
    assert_match "application/manifest+json", m.headers["content-type"]
    doc = JSON.parse(m.body)
    assert_equal "Blog", doc["name"]
    assert_match(%r{\A/icon-[0-9a-f]{16}\.svg\z}, doc["icons"][0]["src"])
    sw = Wire.call("GET", "/service-worker")
    assert_equal 200, sw.status
    assert_match "text/javascript", sw.headers["content-type"]
    assert_equal "no-cache", sw.headers["cache-control"]
    assert_match(%r{self\.RUSP_PRECACHE = \[[^\]]*"/assets/application-[0-9a-f]{16}\.css"}, sw.body)
    assert_match "self.RUSP_OFFLINE_CONFIG = {", sw.body
    assert_match "RuspOffline.serviceWorker(self.RUSP_OFFLINE_CONFIG)", sw.body
    runtime = sw.body[%r{importScripts\("(/rusp-offline-[0-9a-f]{16}\.js)"\)}, 1]
    refute_nil runtime, "the runtime is loaded by its fingerprinted name"
    js = Wire.call("GET", runtime)
    assert_equal 200, js.status
    assert_match "root.RuspOffline = {", js.body
    page = Wire.call("GET", "/posts").body
    assert_match "<link rel=\"manifest\" href=\"/manifest.json\">", page
    assert_match "turbo-cable-stream-source", page
    assert_match(%r{"rusp-offline":\s*"/rusp-offline-[0-9a-f]{16}\.js"}, page)
    assert_match(%r{"offline_config":\s*"/assets/offline_config-[0-9a-f]{16}\.js"}, page)
  end

  def test_a_write_repeated_under_one_key_runs_once
    key = "key-#{rand(1 << 60)}"
    title = "Once #{key}"
    a = session.write("POST", "/posts", { "post[title]" => title, "post[body]" => "b" }, "Idempotency-Key" => key)
    b = session.write("POST", "/posts", { "post[title]" => title, "post[body]" => "b" }, "Idempotency-Key" => key)
    assert_equal 302, a.status
    assert_equal 302, b.status
    assert_equal a.headers["location"], b.headers["location"]
    assert_nil a.headers["idempotent-replayed"]
    assert_equal "true", b.headers["idempotent-replayed"]
    assert_equal 1, count_on_index(title)
    # without a key, the same form creates twice (the control)
    t2 = "Twice #{key}"
    2.times { session.write("POST", "/posts", { "post[title]" => t2, "post[body]" => "b" }) }
    assert_equal 2, count_on_index(t2)
  end

  def test_writes_sent_at_once_under_one_key_run_once_across_workers
    key = "burst-#{rand(1 << 60)}"
    title = "Burst #{key}"
    s = session # one session: the twelve requests are the same request
    statuses = Array.new(12) do
      Thread.new { s.write("POST", "/posts", { "post[title]" => title, "post[body]" => "b" }, "Idempotency-Key" => key).status }
    end.map(&:value)
    assert statuses.all? { |s| s == 302 || s == 409 }, statuses.inspect
    assert_equal 1, count_on_index(title)
    assert_equal 302, session.write("POST", "/posts", { "post[title]" => title, "post[body]" => "b" }, "Idempotency-Key" => key).status
  end

  def test_a_key_reused_for_another_request_is_refused
    key = "reuse-#{rand(1 << 60)}"
    session.write("POST", "/posts", { "post[title]" => "First #{key}" }, "Idempotency-Key" => key)
    r = session.write("POST", "/posts", { "post[title]" => "Other #{key}" }, "Idempotency-Key" => key)
    assert_equal 422, r.status
    assert_match "used for a different request", r.body
    assert_equal 0, count_on_index("Other #{key}")
  end

  def test_a_stale_update_is_a_conflict_with_the_current_record
    t = "Locked #{rand(1 << 60)}"
    id = post_id(session.write("POST", "/posts", { "post[title]" => t, "post[body]" => "v0" }).headers["location"])
    assert_operator id, :>, 0
    ok = session.write("PATCH", "/posts/#{id}", { "post[title]" => "#{t} edited", "post[lock_version]" => "0" })
    assert_equal 303, ok.status
    stale = session.write("PATCH", "/posts/#{id}", { "post[title]" => "#{t} mine", "post[lock_version]" => "0" },
                          "X-Rusp-Replay" => "1", "Idempotency-Key" => "stale-#{id}")
    assert_equal 409, stale.status
    doc = JSON.parse(stale.body)
    assert_equal "conflict", doc["error"]
    assert_equal "#{t} edited", doc["record"]["title"]
    assert_equal 1, doc["record"]["lock_version"]
    # the 409 is kept under its key like any answer
    again = session.write("PATCH", "/posts/#{id}", { "post[title]" => "#{t} mine", "post[lock_version]" => "0" },
                          "X-Rusp-Replay" => "1", "Idempotency-Key" => "stale-#{id}")
    assert_equal 409, again.status
    assert_equal "true", again.headers["idempotent-replayed"]
    html = session.write("PATCH", "/posts/#{id}", { "post[title]" => "#{t} mine", "post[lock_version]" => "0" })
    assert_equal 409, html.status
    assert_match "Changed elsewhere", html.body
    assert_equal 0, count_on_index("#{t} mine")
  end

  def test_the_batch_endpoint_replays_duplicates_and_conflicts
    k = rand(1 << 60).to_s
    t = "Batch #{k}"
    id = post_id(session.write("POST", "/posts", { "post[title]" => "#{t} target" }).headers["location"])
    session.write("PATCH", "/posts/#{id}", { "post[title]" => "#{t} moved", "post[lock_version]" => "0" })
    form = { "content-type" => "application/x-www-form-urlencoded", "accept" => "text/html" }
    reqs = [
      { "id" => "a", "method" => "POST", "url" => "/posts", "headers" => form, "idempotency_key" => "b1-#{k}",
        "body" => session.form("post[title]" => "#{t} new", "post[body]" => "x") },
      { "id" => "b", "method" => "POST", "url" => "/posts", "headers" => form, "idempotency_key" => "b1-#{k}",
        "body" => session.form("post[title]" => "#{t} new", "post[body]" => "x") },
      { "id" => "c", "method" => "PATCH", "url" => "/posts/#{id}", "headers" => form, "idempotency_key" => "b2-#{k}",
        "body" => session.form("post[title]" => "#{t} stale", "post[lock_version]" => "0") },
      { "id" => "d", "method" => "GET", "url" => "/posts" },
      { "id" => "e", "method" => "POST", "url" => "http://elsewhere.example/posts" },
      { "id" => "f", "method" => "POST", "url" => "/rusp/sync" }
    ]
    batch = lambda do
      r = Wire.call("POST", "/rusp/sync", body: JSON.generate({ "requests" => reqs }),
                                          headers: { "Cookie" => session.cookie, "Content-Type" => "application/json" })
      assert_equal 200, r.status, r.body
      JSON.parse(r.body)["results"].to_h { |x| [x["id"], x] }
    end
    res = batch.call
    assert_equal "302", res["a"]["status"]
    assert_equal "false", res["a"]["replayed"]
    assert_equal "302", res["b"]["status"]
    assert_equal "true", res["b"]["replayed"]
    assert_equal res["a"]["location"], res["b"]["location"]
    assert_equal "409", res["c"]["status"]
    assert_equal "#{t} moved", JSON.parse(res["c"]["body"])["record"]["title"]
    %w[d e f].each { |x| assert_equal "400", res[x]["status"], x }
    again = batch.call # the whole batch once more: nothing runs twice
    assert_equal "true", again["a"]["replayed"]
    assert_equal "true", again["c"]["replayed"]
    assert_equal 1, count_on_index("#{t} new")
    assert_equal 0, count_on_index("#{t} stale")
    bad = Wire.call("POST", "/rusp/sync", body: "{", headers: { "Content-Type" => "application/json" })
    assert_equal 400, bad.status
  end

  def test_z_the_browser_round_trip
    node = `command -v node`.strip
    skip "no node" if node.empty?
    out, st = Open3.capture2e(node, File.join(ROOT, "test/browser/offline.mjs"), "--url", "http://127.0.0.1:#{PORT}")
    out = out.force_encoding(Encoding::UTF_8).scrub
    skip out.strip if st.exitstatus == 2
    assert st.success?, out
    assert_match "PASS", out
    puts out if ENV["VERBOSE"]
  end
end
