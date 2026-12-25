# JavaScript frontends, end to end, on examples/spa (React + Vite, Inertia
# pages, a JSON API, a single-page app under /app):
#
# - `facet build` runs Vite once and embeds the output; the binary is then
#   copied to an empty directory (no node_modules, no dist/) and served;
# - the Inertia protocol as the official adapters speak it: the HTML shell,
#   X-Inertia JSON, the asset version's 409, partial reloads, lazy and
#   optional props, shared props, validation errors and error bags, the
#   XSRF-TOKEN cookie / X-XSRF-TOKEN header, 303 after DELETE, external
#   redirects;
# - SPA routes (`spa "/app"`), hashed assets (immutable, gzip), the API;
# - config/environments/production.rb in the binary (`bin/spa config`);
# - the dev loop: `facet server` starts Vite's dev server, the helpers
#   point at it, and an interrupt stops both (needs Fluxpinel).
#
# Skips (with the command to run) when no JavaScript runtime is installed
# or examples/spa/frontend/node_modules is missing: Facet never fetches
# packages itself.
#
#   FACET_TEST_PORT=9500 ruby test/frontend_feature_test.rb
require "minitest/autorun"
require "net/http"
require "json"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
FACET = File.join(ROOT, "bin/facet")
SPA = File.join(ROOT, "examples/spa")
FRONTEND = File.join(SPA, "frontend")
PORT = (ENV["FACET_TEST_PORT"] || "9500").to_i
SECRET = "f" * 64

def js_runtime?
  %w[node bun].any? { |c| system("sh", "-c", "command -v #{c} >/dev/null 2>&1") }
end

SKIP_REASON =
  if !File.executable?(FACET)
    "bin/facet is not built (cli/build.sh)"
  elsif !js_runtime?
    "no JavaScript runtime (node or bun) on this machine"
  elsif !Dir.exist?(File.join(FRONTEND, "node_modules"))
    "examples/spa/frontend/node_modules is missing; install once with: (cd examples/spa/frontend && npm ci)"
  end

WORK = Dir.mktmpdir("facet-frontend")
Minitest.after_run { FileUtils.rm_rf(WORK) }

if SKIP_REASON.nil?
  FileUtils.rm_f(File.join(SPA, "build/frontend/stamp")) # run Vite even if an earlier build did
  out, st = Open3.capture2e({ "FACET_SKIP_SPINEL_CHECK" => "1" }, FACET, "build", chdir: SPA)
  raise "facet build of examples/spa failed:\n#{out}" unless st.success?
  BUILD_OUTPUT = out
  # The production machine: the binary alone, in a directory with nothing else.
  FileUtils.cp(File.join(SPA, "bin/spa"), File.join(WORK, "spa"))
  SERVER = Process.spawn({ "PORT" => PORT.to_s, "FACET_WORKERS" => "1", "SECRET_KEY_BASE" => SECRET, "FACET_ENV" => nil },
                         File.join(WORK, "spa"), chdir: WORK, out: File.join(WORK, "server.log"), err: [:child, :out])
  Minitest.after_run do
    Process.kill("TERM", SERVER)
    Process.wait(SERVER)
  rescue StandardError
    nil
  end
  60.times do
    break if (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
    sleep 0.25
  end
end

class FrontendTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def request(method, path, headers: {}, body: nil, cookies: nil)
    http = Net::HTTP.new("127.0.0.1", PORT)
    req = Net::HTTPGenericRequest.new(method, !body.nil?, method != "HEAD", path)
    headers.each { |k, v| req[k] = v }
    req["Cookie"] = cookies.map { |k, v| "#{k}=#{v}" }.join("; ") if cookies && !cookies.empty?
    if body
      req["Content-Type"] = "application/json"
      req.body = JSON.generate(body)
    end
    res = http.request(req)
    if cookies
      (res.get_fields("set-cookie") || []).each do |c|
        k, v = c.split(";").first.split("=", 2)
        cookies[k] = v
      end
    end
    res
  end

  def version
    @version ||= JSON.parse(request("GET", "/", headers: { "X-Inertia" => "true" }).body)["version"]
  end

  def inertia(path, extra = {})
    { "X-Inertia" => "true", "X-Inertia-Version" => version, "X-Requested-With" => "XMLHttpRequest" }.merge(extra)
  end

  def test_a_build_runs_vite_and_embeds_the_output
    assert_match "vite build", BUILD_OUTPUT
    assert_match %r{files embedded under /vite/}, BUILD_OUTPUT
    # the server's directory: the binary, its log and the SQLite database it made
    assert_equal ["db", "server.log", "spa"], Dir.children(WORK).sort
  end

  def test_b_first_visit_is_the_html_shell
    res = request("GET", "/")
    assert_equal "200", res.code
    assert_match "text/html", res["content-type"]
    assert_equal "X-Inertia", res["vary"]
    body = res.body
    js = body[%r{<script src="(/vite/assets/inertia-[\w-]+\.js)" type="module"}, 1]
    refute_nil js, body
    assert_match %r{<link rel="modulepreload" href="/vite/assets/app-[\w-]+\.js"}, body
    assert_match %r{<link rel="stylesheet" href="/vite/assets/app-[\w-]+\.css">}, body
    page = JSON.parse(body[%r{<script data-page="app" type="application/json">(.*?)</script>}m, 1])
    assert_equal "Home", page["component"]
    assert_equal "Hello from Facet", page["props"]["message"]
    assert_equal "Facet + React", page["props"]["appName"], "static shared prop"
    assert_equal({ "user" => nil }, page["props"]["auth"], "per-request shared prop")
    assert_equal({}, page["props"]["errors"])
    assert_match(/\A\h{16}\z/, page["version"])
    assert_match %r{<div id="app" data-page="\{&quot;component&quot;:&quot;Home&quot;}, body, "1.x/2.x adapters read the attribute"
    refute_match "@vite/client", body, "no dev server in production"
    assert_match "XSRF-TOKEN=", res["set-cookie"].to_s
  end

  def test_c_client_visits_get_json
    res = request("GET", "/", headers: inertia("/"))
    assert_equal "200", res.code
    assert_equal "true", res["x-inertia"]
    assert_match "application/json", res["content-type"]
    page = JSON.parse(res.body)
    assert_equal %w[clearHistory component encryptHistory flash props url version], page.keys.sort
    assert_equal "/", page["url"]
  end

  def test_d_stale_asset_version_is_409
    res = request("GET", "/dashboard?x=1", headers: inertia("/", "X-Inertia-Version" => "old"))
    assert_equal "409", res.code
    assert_equal "/dashboard?x=1", res["x-inertia-location"]
    # only GETs: a stale POST goes through (and is answered normally)
    res = request("POST", "/login", headers: inertia("/", "X-Inertia-Version" => "old"), body: {})
    refute_equal "409", res.code
  end

  def test_e_login_errors_csrf_and_redirects
    jar = {}
    request("GET", "/login", headers: inertia("/login"), cookies: jar)
    token = jar["XSRF-TOKEN"]
    refute_nil token
    res = request("POST", "/login", headers: inertia("/login"), body: { name: "ada", password: "x" }, cookies: jar)
    assert_equal "422", res.code, "no X-XSRF-TOKEN: refused"
    res = request("POST", "/login", headers: inertia("/login", "X-XSRF-TOKEN" => token), body: { name: "ada", password: "x" }, cookies: jar)
    assert_equal "302", res.code
    page = JSON.parse(request("GET", "/login", headers: inertia("/login"), cookies: jar).body)
    assert_equal({ "password" => "is wrong (try secret)" }, page["props"]["errors"])
    page = JSON.parse(request("GET", "/login", headers: inertia("/login"), cookies: jar).body)
    assert_equal({}, page["props"]["errors"], "errors last one page")
    request("POST", "/login", headers: inertia("/login", "X-XSRF-TOKEN" => token), body: { name: "", password: "x" }, cookies: jar)
    page = JSON.parse(request("GET", "/login", headers: inertia("/login", "X-Inertia-Error-Bag" => "login"), cookies: jar).body)
    assert_equal({ "login" => { "name" => "can't be blank" } }, page["props"]["errors"])
    res = request("POST", "/login", headers: inertia("/login", "X-XSRF-TOKEN" => token), body: { name: "ada", password: "secret" }, cookies: jar)
    assert_equal "/dashboard", res["location"]
    # record errors (Todo validates presence of title)
    request("POST", "/todos", headers: inertia("/dashboard", "X-XSRF-TOKEN" => token), body: { title: "" }, cookies: jar)
    request("POST", "/todos", headers: inertia("/dashboard", "X-XSRF-TOKEN" => token), body: { title: "First" }, cookies: jar)
    page = JSON.parse(request("GET", "/dashboard", headers: inertia("/dashboard"), cookies: jar).body)
    assert_equal "Dashboard", page["component"]
    assert_equal({ "title" => "can't be blank" }, page["props"]["errors"])
    assert_equal({ "name" => "ada" }, page["props"]["auth"]["user"])
    assert_equal "Welcome, ada", page["flash"]["notice"]
    assert_equal ["First"], page["props"]["todos"].map { |t| t["title"] }
    assert_equal 1, page["props"]["stats"]["count"]
    refute page["props"].key?("report"), "optional props wait to be asked for"
    # partial reloads
    page = JSON.parse(request("GET", "/dashboard", headers: inertia("/dashboard", "X-Inertia-Partial-Component" => "Dashboard",
                                                                       "X-Inertia-Partial-Data" => "stats,report"), cookies: jar).body)
    assert_equal %w[errors report stats], page["props"].keys.sort
    assert_equal "expensive report", page["props"]["report"]
    page = JSON.parse(request("GET", "/dashboard", headers: inertia("/dashboard", "X-Inertia-Partial-Component" => "Dashboard",
                                                                       "X-Inertia-Partial-Except" => "todos,auth"), cookies: jar).body)
    assert_equal %w[appName errors stats], page["props"].keys.sort
    page = JSON.parse(request("GET", "/dashboard", headers: inertia("/dashboard", "X-Inertia-Partial-Component" => "Other",
                                                                       "X-Inertia-Partial-Data" => "stats"), cookies: jar).body)
    assert page["props"].key?("todos"), "a partial reload of another component is a full one"
    # DELETE -> 303
    id = page["props"]["todos"].first["id"]
    res = request("DELETE", "/todos/#{id}", headers: inertia("/dashboard", "X-XSRF-TOKEN" => token), cookies: jar)
    assert_equal "303", res.code
    assert_equal "/dashboard", res["location"]
  end

  def test_f_external_redirects
    res = request("GET", "/docs", headers: inertia("/docs"))
    assert_equal "409", res.code
    assert_equal "https://inertiajs.com", res["x-inertia-location"]
    res = request("GET", "/docs")
    assert_equal "302", res.code
  end

  def test_g_spa_routes
    %w[/app /app/ /app/todos /app/settings/42].each do |path|
      res = request("GET", path, headers: { "Accept" => "text/html,application/xhtml+xml" })
      assert_equal "200", res.code, path
      assert_match '<div id="root"></div>', res.body
      assert_equal "no-cache", res["cache-control"]
    end
    assert_equal "404", request("GET", "/app/missing.js").code, "a file name stays a 404"
    assert_equal "404", request("GET", "/app/todos", headers: { "Accept" => "application/json" }).code
    assert_equal "404", request("GET", "/elsewhere", headers: { "Accept" => "text/html" }).code, "only under /app"
    assert_equal "200", request("GET", "/api/todos", headers: { "Accept" => "application/json" }).code, "routes win"
  end

  def test_h_hashed_assets_are_immutable_and_gzipped
    js = request("GET", "/").body[%r{src="(/vite/assets/inertia-[\w-]+\.js)"}, 1]
    plain = request("GET", js, headers: { "Accept-Encoding" => "identity" })
    assert_equal "200", plain.code
    assert_equal "public, max-age=31536000, immutable", plain["cache-control"]
    assert_nil plain["content-encoding"]
    assert_equal "Accept-Encoding", plain["vary"]
    assert_equal "facet-spa", plain["x-served-by"], "config.public_file_server.headers (production.rb)"
    gz = request("GET", js, headers: { "Accept-Encoding" => "gzip, deflate" })
    assert_equal "gzip", gz["content-encoding"]
    assert_operator gz.body.bytesize, :<, plain.body.bytesize / 2
    require "zlib"
    assert_equal plain.body, Zlib.gunzip(gz.body)
    refute_equal plain["etag"], gz["etag"]
    assert_equal "304", request("GET", js, headers: { "Accept-Encoding" => "gzip", "If-None-Match" => gz["etag"] }).code
  end

  def test_i_environment_config_in_the_binary
    out, = Open3.capture2e({ "FACET_ENV" => nil, "SECRET_KEY_BASE" => SECRET }, File.join(WORK, "spa"), "config", chdir: WORK)
    assert_match "environment: production", out
    assert_match %r{log_level \(FACET_LOG_LEVEL\) = info  -- config/environments/production\.rb}, out
    assert_match %r{action_mailer\.default_url_options\.host \(FACET_MAIL_HOST\) = spa\.example\.com}, out
    out, = Open3.capture2e({ "FACET_ENV" => nil, "FACET_LOG_LEVEL" => "debug", "SECRET_KEY_BASE" => SECRET }, File.join(WORK, "spa"), "config", chdir: WORK)
    assert_match "log_level (FACET_LOG_LEVEL) = debug  -- environment variable", out
    out, = Open3.capture2e({ "FACET_ENV" => "development" }, File.join(WORK, "spa"), "config", chdir: WORK)
    assert_match "environment: development", out
    assert_match "show_exceptions (FACET_SHOW_EXCEPTIONS) = 1  -- config/environments/development.rb", out
  end

  # `facet server`: Vite's dev server beside the app, the helpers pointing
  # at it, and an interrupt stopping both (its own process group).
  def test_j_dev_loop
    interp = ENV["FACET_INTERPRETER"].to_s
    spinel_dir = File.dirname(ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel"))
    interp = [File.join(spinel_dir, "bin/fluxpinel"), File.join(spinel_dir, "fluxpinel/build/fluxpinel")].find { |f| File.exist?(f) }.to_s if interp.empty?
    skip "facet server's interpreted mode needs Fluxpinel (cd $SPINEL_DIR && make fluxpinel)" if interp.empty?
    app_port = PORT + 1
    vite_port = PORT + 2
    log = File.join(WORK, "dev.log")
    pid = Process.spawn({ "PORT" => app_port.to_s, "FACET_VITE_PORT" => vite_port.to_s, "FACET_WORKERS" => "1",
                          "FACET_SKIP_SPINEL_CHECK" => "1", "FACET_ENV" => nil },
                        FACET, "server", chdir: SPA, out: log, err: [:child, :out], pgroup: true)
    begin
      html = nil
      240.times do
        res = (Net::HTTP.get_response(URI("http://127.0.0.1:#{app_port}/")) rescue nil)
        if res && res.code == "200"
          html = res.body
          break
        end
        sleep 0.5
      end
      refute_nil html, File.read(log, encoding: "UTF-8")
      assert_match %(<script src="http://localhost:#{vite_port}/vite/@vite/client" type="module"></script>), html
      assert_match %(src="http://localhost:#{vite_port}/vite/src/inertia.jsx"), html
      assert_match "@react-refresh", html
      assert_match "&quot;version&quot;:&quot;dev&quot;", html
      # (Vite listens on "localhost", which Node may bind to ::1 only)
      client = Net::HTTP.get_response(URI("http://localhost:#{vite_port}/vite/@vite/client"))
      assert_equal "200", client.code
      spa = Net::HTTP.get_response(URI("http://127.0.0.1:#{app_port}/app/todos"), { "Accept" => "text/html" }) rescue nil
      spa ||= Net::HTTP.start("127.0.0.1", app_port) { |h| h.get("/app/todos", { "Accept" => "text/html" }) }
      assert_match %(src="http://localhost:#{vite_port}/vite/src/spa/main.jsx"), spa.body
      vite_pid = File.read(log, encoding: "UTF-8")[/Vite dev server at \S+ \(pid (\d+)\)/, 1].to_i
      assert_operator vite_pid, :>, 0
      Process.kill("INT", pid) # what Ctrl-C sends (to the terminal's group; here, to facet itself)
      Process.wait(pid)
      sleep 0.5
      assert_raises(Errno::ESRCH) { Process.kill(0, -vite_pid) } # Vite and its children: gone
      refute((Net::HTTP.get_response(URI("http://127.0.0.1:#{app_port}/up")) rescue nil), "the app stopped")
      assert_match "stopping  the app and the frontend's dev server", File.read(log, encoding: "UTF-8")
    ensure
      begin
        Process.kill("TERM", -pid)
        Process.wait(pid)
      rescue StandardError
        nil
      end
    end
  end
end
