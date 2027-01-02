# Black-box tests of platform features against examples/platform:
# maintenance mode (bin/<app> down/up and rusp down/up), health probes,
# feature flags (resolvers, overrides, percentages, the features command),
# routing (redirect routes, constraints, concerns, shallow nesting), the
# OpenAPI document (GET /openapi.json and bin/<app> openapi), API resources,
# app-wide middleware (Rusp.use), and no job runner process for an app
# with no jobs whose telemetry is on.
#
#   ruby test/platform_feature_test.rb [examples/platform/bin/platform]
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
require "open3"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/platform")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/platform"))
RUSP = File.join(ROOT, "bin/rusp")

def platform_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.rb")) +
         Dir.glob(File.join(ROOT, "cli/*.rb"))
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if RuspTestEngine.compile? && platform_stale?
  unless File.exist?(RUSP)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(RUSP, "build", chdir: APP_DIR, out: File::NULL)
end

PORT = (ENV["RUSP_TEST_PORT"] || (8660 + rand(30))).to_i
DIR = Dir.mktmpdir("rusp-platform")
LOG = File.join(DIR, "server.log")
ENV_VARS = { "DATABASE_PATH" => File.join(DIR, "platform.sqlite3"), "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "p" * 64,
            "RUSP_TRUST_PROXY" => "1" }

def app_command(*args)
  out, status = Open3.capture2e(ENV_VARS, *RuspTestEngine.argv(APP_DIR, BIN), *args, chdir: DIR)
  raise "#{args.join(" ")} failed: #{out}" unless status.success?
  out
end

MASTER = Process.spawn(ENV_VARS.merge("PORT" => PORT.to_s, "RUSP_WORKERS" => "2"), *RuspTestEngine.command(APP_DIR, BIN), out: LOG, err: LOG, chdir: DIR)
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

def get(path, headers = {})
  Net::HTTP.start("127.0.0.1", PORT) do |h|
    r = Net::HTTP::Get.new(path)
    headers.each { |k, v| r[k] = v }
    h.request(r)
  end
end

def flag(name, actor = nil)
  JSON.parse(get("/flags/#{name}#{actor ? "?actor=#{actor}" : ""}").body)
end

# Waits until every worker serves `code` for path (workers read the
# maintenance file once a second).
def wait_status(path, code, headers = {})
  Timeout.timeout(5, Minitest::Assertion, "#{path} never answered #{code}") do
    sleep 0.1 until 10.times.all? { get(path, headers).code == code }
  end
end

class PlatformFeatureTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent! # maintenance mode is global; it runs last

  def test_health_probes
    r = get("/up")
    assert_equal "200", r.code
    assert_equal "OK", r.body
    j = JSON.parse(get("/up", "Accept" => "application/json").body)
    assert_equal "ok", j["status"]
    assert_equal %w[database disk], j["checks"].keys
    assert_equal "ok", j["checks"]["database"]["status"]
    FileUtils.mkdir_p(File.join(DIR, "tmp"))
    File.write(File.join(DIR, "tmp/unhealthy"), "")
    r = get("/up")
    assert_equal "503", r.code
    assert_equal "FAILED", r.body
    j = JSON.parse(get("/up", "Accept" => "application/json").body)
    assert_equal "failed", j["status"]
    assert_equal "failed", j["checks"]["disk"]["status"]
    assert_equal "ok", j["checks"]["database"]["status"]
  ensure
    File.delete(File.join(DIR, "tmp/unhealthy")) if File.exist?(File.join(DIR, "tmp/unhealthy"))
  end

  def test_feature_flag_defaults_and_resolvers
    assert_equal false, flag("new_checkout")["active"], "off by default"
    assert_equal true, flag("search_v2")["active"], "default: true"
    assert_equal true, flag("beta_dashboard", "beta:7")["active"], "the resolver decides"
    assert_equal false, flag("beta_dashboard", "User:7")["active"]
    assert_equal true, flag("beta_dashboard", "beta:7")["helper"], "feature_active_for? in controllers"
    assert_match "light", get("/").body, "feature_active? in views"
  end

  def test_feature_flag_overrides_and_the_features_command
    out = app_command("features:enable", "dark_mode")
    assert_match(/dark_mode\s+on/, out)
    assert_match "dark", get("/").body
    assert_equal true, flag("dark_mode", "User:1")["active"]
    app_command("features:disable", "dark_mode", "User:1")
    assert_equal false, flag("dark_mode", "User:1")["active"], "an actor's override wins over the global one"
    assert_equal true, flag("dark_mode", "User:2")["active"]
    app_command("features:enable", "beta_dashboard", "User:9")
    assert_equal true, flag("beta_dashboard", "User:9")["active"], "an actor override wins over the resolver"
    out = app_command("features:forget", "dark_mode")
    assert_match(/dark_mode\s+default off, 1 actor override/, out)
    assert_equal false, flag("dark_mode", "User:2")["active"]
    app_command("features:disable", "search_v2")
    assert_equal false, flag("search_v2")["active"]
    out = app_command("features")
    assert_match(/search_v2\s+off/, out)
  end

  # The actors for whom a flag is on (one keep-alive connection).
  def actors_with(name, actors)
    Net::HTTP.start("127.0.0.1", PORT) do |h|
      actors.select { |a| JSON.parse(h.get("/flags/#{name}?actor=#{a}").body)["active"] }
    end
  end

  def test_feature_flag_percentages_are_stable_per_actor
    app_command("features:percentage", "new_checkout", "30")
    actors = (1..300).map { |i| "User:#{i}" }
    on = actors_with("new_checkout", actors)
    assert_includes 55..125, on.size, "about 30% of actors"
    assert_equal on, actors_with("new_checkout", actors), "the same actors each time"
    app_command("features:percentage", "new_checkout", "60")
    more = actors_with("new_checkout", actors)
    assert((on - more).empty?, "raising the percentage keeps everyone who had it")
    assert_equal false, flag("new_checkout")["active"], "nobody (no actor) is never in a percentage"
  end

  def test_routing_redirects_constraints_concerns_shallow
    r = get("/old-flags/dark_mode")
    assert_equal "301", r.code
    assert_equal "/flags/dark_mode", r["location"]
    r = get("/legacy")
    assert_equal "302", r.code
    assert_equal "https://example.com/new", r["location"]
    assert_equal "project 42", get("/projects/42").body
    assert_equal "project slug acme-rockets", get("/projects/acme-rockets").body, "constraint failed: the next route"
    assert_equal "board 3 /boards/3/cards /boards/3/tags", get("/boards/3").body, "nested helper names"
    assert_equal "tags of board 3", get("/boards/3/tags").body, "concerns:"
    assert_equal "cards of board 3", get("/boards/3/cards").body
    assert_equal "card 9 at /cards/9", get("/cards/9").body, "shallow member route"
    assert_equal "404", get("/boards/3/cards/9").code
  end

  def test_openapi_document
    doc = JSON.parse(get("/openapi.json").body)
    assert_equal "3.1.0", doc["openapi"]
    assert_equal({ "title" => "Platform API", "version" => "2.1.0", "description" => "Projects of the platform example." }, doc["info"])
    assert_equal ["/api/project_cards", "/api/project_cards/{id}", "/api/projects", "/api/projects/{id}"], doc["paths"].keys.sort,
                 "only the /api routes"
    list = doc["paths"]["/api/projects"]["get"]
    assert_equal "List projects", list["summary"]
    assert_equal({ "type" => "array", "items" => { "$ref" => "#/components/schemas/Project" } },
                 list["responses"]["200"]["content"]["application/json"]["schema"])
    refute list.key?("security"), "index is public (except: [:index, :show])"
    create = doc["paths"]["/api/projects"]["post"]
    body = create["requestBody"]["content"]["application/json"]["schema"]
    assert_equal({ "name" => { "type" => "string" }, "budget" => { "type" => "number" }, "active" => { "type" => "boolean" } },
                 body["properties"]["project"]["properties"], "strong parameters, typed by the columns")
    assert_equal [{ "bearerAuth" => [] }], create["security"]
    assert_equal %w[201 422], create["responses"].keys
    one = doc["paths"]["/api/projects/{id}"]
    assert_equal %w[delete get patch put], one.keys.sort
    assert_equal [{ "name" => "id", "in" => "path", "required" => true, "schema" => { "type" => "integer" } }], one["get"]["parameters"]
    assert_equal "Deleted", one["delete"]["responses"]["204"]["description"]
    props = doc["components"]["schemas"]["Project"]["properties"]
    assert_equal({ "type" => "string", "format" => "date-time" }, props["created_at"])
    refute props.key?("api_token"), "token columns stay out of the schema"
    assert_equal({ "type" => "http", "scheme" => "bearer" }, doc["components"]["securitySchemes"]["bearerAuth"])
    assert_equal doc, JSON.parse(app_command("openapi")), "bin/<app> openapi prints the same document"
    # and the API it describes works
    r = Net::HTTP.start("127.0.0.1", PORT) do |h|
      h.post("/api/projects", JSON.generate("project" => { "name" => "Rocket", "budget" => 9.5 }),
             "Content-Type" => "application/json", "Authorization" => "Bearer platform-token")
    end
    assert_equal "201", r.code
    assert_equal 9.5, JSON.parse(r.body)["budget"]
  end

  def test_api_resources
    post = lambda do |attrs|
      r = Net::HTTP.start("127.0.0.1", PORT) do |h|
        h.post("/api/projects", JSON.generate("project" => attrs), "Content-Type" => "application/json",
               "Authorization" => "Bearer platform-token")
      end
      JSON.parse(r.body)["id"]
    end
    a = post.call("name" => "Alpha", "budget" => 10.0, "active" => true)
    b = post.call("name" => "Beta", "budget" => 20.0, "active" => false)
    one = JSON.parse(get("/api/project_cards/#{a}").body)
    assert_equal({ "id" => a, "name" => "Alpha", "label" => "Alpha (active)", "budget" => 10.0,
                   "links" => { "self" => "/api/projects/#{a}" } }, one)
    two = JSON.parse(get("/api/project_cards/#{b}").body)
    refute two.key?("budget"), "if: leaves the field out"
    assert_equal "Beta (archived)", two["label"]
    assert_equal %w[id name label links created_at], JSON.parse(get("/api/project_cards/#{b}?admin=1").body).keys,
                 "a subclass adds fields after its parent's"
    assert_equal "Alpha", JSON.parse(get("/api/project_cards/#{a}?wrap=1").body)["project"]["name"]
    page = JSON.parse(get("/api/project_cards?page=1").body)
    assert_equal 2, page["data"].size
    assert_equal 1, page["meta"]["current_page"]
    assert page["meta"]["total"] >= 2
    assert page["data"].all? { |d| d.key?("label") && d.key?("links") }
  end

  def test_middleware
    r = get("/")
    assert_equal "yes", r["x-platform"]
    assert_equal "order,stamp", r["x-order"], "after hooks run in reverse order"
    assert_equal "yes", get("/no-such-page")["x-platform"], "404s too"
    assert_equal "yes", get("/app.css")["x-platform"], "static files too"
    r = get("/wp-login.php")
    assert_equal "403", r.code
    assert_equal "blocked by middleware\n", r.body
    assert_equal "stamp", r["x-order"], "a before hook's answer goes back through the after hooks of those that ran"
  end

  # Telemetry ticks in the job runner too, but an app with no jobs (and
  # nothing else for the runner to do) starts no runner for it: one
  # process less (it was started at boot, ~3 MB).
  def test_telemetry_starts_no_job_runner_without_jobs
    log = File.join(DIR, "telemetry.log")
    port = PORT + 40
    pid = Process.spawn(ENV_VARS.merge("PORT" => port.to_s, "RUSP_WORKERS" => "2", "RUSP_TELEMETRY" => "1",
                                       "DATABASE_PATH" => File.join(DIR, "telemetry.sqlite3")),
                        *RuspTestEngine.command(APP_DIR, BIN), out: log, err: log, chdir: DIR)
    begin
      Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
        begin
          TCPSocket.new("127.0.0.1", port).close
        rescue Errno::ECONNREFUSED
          sleep 0.05
          retry
        end
      end
      sleep 1.0
      assert_equal "200", Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/up")).code
      text = File.read(log)
      assert_match(/worker 1 booted/, text)
      refute_match(/job runner booted/, text)
      assert_equal 2, `pgrep -P #{pid}`.split.size, "the two workers and no runner"
    ensure
      Process.kill("TERM", pid)
      Timeout.timeout(15) { Process.wait(pid) }
    end
  end

  def test_zz_maintenance_mode
    out = app_command("down", "--retry", "30", "--secret", "let-me-in", "--allow", "/webhooks", "--message", "Back soon")
    assert_match "maintenance mode", out
    wait_status("/", "503")
    r = get("/")
    assert_equal "30", r["retry-after"]
    assert_match "Platform is being upgraded", r.body, "public/503.html"
    r = get("/flags/x", "Accept" => "application/json")
    assert_equal "503", r.code
    assert_equal({ "error" => "Back soon", "status" => 503 }, JSON.parse(r.body))
    assert_equal "200", get("/up").code, "the health check stays up"
    assert_equal "pong", get("/webhooks/ping").body, "--allow prefixes pass"
    r = get("/let-me-in")
    assert_equal "302", r.code
    refute_match(/Secure/, r["set-cookie"], "plain HTTP without RUSP_FORCE_SSL")
    assert_match(/HttpOnly/, r["set-cookie"])
    cookie = r["set-cookie"].split(";").first
    assert_match(/Secure/, get("/let-me-in", "X-Forwarded-Proto" => "https")["set-cookie"],
                 "over HTTPS (behind a trusted proxy) the bypass cookie is Secure")
    assert_equal "503", get("/let-me-i").code, "a prefix of the secret is no bypass"
    assert_equal "200", get("/", "Cookie" => cookie).code, "the bypass cookie passes"
    assert_equal "503", get("/", "Cookie" => "rusp_maintenance=forged").code
    app_command("up")
    wait_status("/", "200")

    # rusp down / up from the app directory write the same file
    cli_dir = File.join(DIR, "cli")
    FileUtils.mkdir_p(cli_dir)
    system(RUSP, "down", "--retry", "5", chdir: cli_dir, out: File::NULL)
    st = JSON.parse(File.read(File.join(cli_dir, "tmp/maintenance.json")))
    assert_equal 5, st["retry"]
    FileUtils.mkdir_p(File.join(DIR, "tmp"))
    FileUtils.cp(File.join(cli_dir, "tmp/maintenance.json"), File.join(DIR, "tmp/maintenance.json"))
    wait_status("/", "503")
    assert_equal "5", get("/")["retry-after"]
    assert_match "be back shortly", get("/", "Accept" => "application/json").body
    system(RUSP, "up", chdir: cli_dir, out: File::NULL)
    refute File.exist?(File.join(cli_dir, "tmp/maintenance.json"))
    app_command("up")
    wait_status("/", "200")
  end
end
