# The inertia_rails gem itself (3.22, from RubyGems: `gem install
# inertia_rails`) on Rusp, on a fixture app written against the gem's API
# (test/fixtures/inertia_gem_app): built with `rusp build`, migrated and
# served, then driven over HTTP as the Inertia client adapters drive it.
# Skipped where the gem is not installed.
#
# Checks: the HTML shell and the X-Inertia JSON page; static, per-request
# (an inertia_share block), lambda, optional and always props; partial
# reloads; the asset version from InertiaRails.configure and the 409 for a
# stale one; errors carried to the next page by redirect_to's inertia:
# errors; clear_history and encrypt_history; the 303 after a PUT;
# inertia_location.
#
#   RUSP_TEST_PORT=12420 ruby test/inertia_gem_feature_test.rb
require "minitest/autorun"
require "net/http"
require "json"
require "tmpdir"
require "fileutils"
require "open3"
require "socket"
require "timeout"
require "uri"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "12420").to_i
WORK = Dir.mktmpdir("rusp-inertia-gem")
APP = File.join(WORK, "notes")
Minitest.after_run { FileUtils.rm_rf(WORK) }
ENVS = { "PORT" => PORT.to_s, "RUSP_WORKERS" => "1", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "i" * 64,
         "DATABASE_PATH" => File.join(WORK, "notes.sqlite3") }.freeze

GEM = !Gem::Specification.find_all_by_name("inertia_rails", ">= 3.22").empty?
READY = File.executable?(RUSP) && GEM
if READY
  FileUtils.cp_r(File.join(__dir__, "fixtures/inertia_gem_app"), APP)
  # (the installed gem by its folder: Rusp's package would answer a bare gem line)
  File.write(File.join(APP, "Gemfile"), "gem \"rusp_sqlite\"\ngem \"inertia_rails\", path: #{Gem::Specification.find_by_name("inertia_rails").gem_dir.dump}\n")
  BUILD_OUT, BUILD_ST = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, RUSP, "build", chdir: APP)
  BIN = File.join(APP, "bin/notes")
  if BUILD_ST.success?
    MIGRATE_OUT, = Open3.capture2e(ENVS, BIN, "db:migrate", chdir: APP)
    SERVER = Process.spawn(ENVS, BIN, out: File.join(WORK, "server.log"), err: File.join(WORK, "server.log"), chdir: APP)
    Minitest.after_run do
      Process.kill("TERM", SERVER)
      Process.wait(SERVER)
    end
    Timeout.timeout(20) do
      TCPSocket.new("127.0.0.1", PORT).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
end

class InertiaGemFeatureTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "bin/rusp missing (cli/build.sh)" unless File.executable?(RUSP)
    skip "the inertia_rails gem is not installed (gem install inertia_rails)" unless GEM
    assert BUILD_ST.success?, BUILD_OUT
  end

  def test_a_the_gem_itself_is_compiled
    refute_match "stand-in", BUILD_OUT
    assert Dir.exist?(File.join(APP, "build/gems_lowered")), BUILD_OUT
  end

  def request(verb, path, headers: {}, cookies: nil, form: nil)
    klass = { "GET" => Net::HTTP::Get, "POST" => Net::HTTP::Post, "PUT" => Net::HTTP::Put, "DELETE" => Net::HTTP::Delete }[verb]
    req = klass.new(path)
    headers.each { |k, v| req[k] = v }
    req["Cookie"] = cookies.map { |k, v| "#{k}=#{v}" }.join("; ") if cookies && !cookies.empty?
    req.set_form_data(form) if form
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(req) }
    if cookies
      Array(res.get_fields("set-cookie")).each do |c|
        k, v = c.split(";").first.split("=", 2)
        cookies[k] = v
      end
    end
    res
  end

  def inertia(extra = {})
    { "X-Inertia" => "true", "X-Inertia-Version" => "v1" }.merge(extra)
  end

  # A cookie jar with the session and its XSRF-TOKEN, and the headers of
  # a client visit that sends the token back (as the adapters do).
  def session_jar
    jar = {}
    request("GET", "/", headers: inertia, cookies: jar)
    refute_nil jar["XSRF-TOKEN"], "the XSRF-TOKEN cookie"
    jar
  end

  def writing(jar, extra = {})
    inertia({ "X-XSRF-TOKEN" => URI.decode_www_form_component(jar["XSRF-TOKEN"].to_s) }.merge(extra))
  end

  def client_page(path, jar, extra = {})
    res = request("GET", path, headers: inertia(extra), cookies: jar)
    assert_equal 200, res.code.to_i, res.body
    JSON.parse(res.body)
  end

  def test_b_html_shell_and_json_page
    res = request("GET", "/")
    assert_equal 200, res.code.to_i
    assert_equal "X-Inertia", res["vary"]
    json = res.body[%r{<script data-page="app" type="application/json"[^>]*>(.*?)</script>}m, 1]
    refute_nil json, res.body
    refute_includes res.body, %(<div id="app" data-page=), "use_script_element_for_initial_page: the script element only"
    shell = JSON.parse(json)
    assert_equal "Home", shell["component"]
    res = request("GET", "/", headers: inertia)
    assert_equal "true", res["x-inertia"]
    assert_match %r{\Aapplication/json}, res["content-type"]
    pg = JSON.parse(res.body)
    assert_equal "Home", pg["component"]
    assert_equal "v1", pg["version"]
    assert_equal "/", pg["url"]
    assert_equal({}, pg["props"]["errors"])
    assert_equal "Notes", pg["props"]["appName"]
    assert_equal "", pg["props"]["user"]
    assert_equal "computed", pg["props"]["later"]
    assert_equal "always", pg["props"]["stamp"]
    refute pg["props"].key?("report"), "an optional prop only on a partial reload that names it"
    assert_equal false, pg["encryptHistory"]
    assert_equal false, pg["clearHistory"]
  end

  def test_c_partial_reloads
    pg = client_page("/", {}, "X-Inertia-Partial-Component" => "Home", "X-Inertia-Partial-Data" => "report")
    assert_equal "expensive", pg["props"]["report"]
    assert_equal "always", pg["props"]["stamp"]
    refute pg["props"].key?("count")
  end

  def test_d_version_from_the_configure_block_and_the_409
    assert_equal "v1", request("GET", "/version").body
    res = request("GET", "/?page=2", headers: inertia("X-Inertia-Version" => "old"))
    assert_equal 409, res.code.to_i
    assert_equal "http://127.0.0.1:#{PORT}/?page=2", res["x-inertia-location"] # (the gem: request.original_url)
    assert_equal 200, request("GET", "/", headers: { "X-Inertia-Version" => "old" }).code.to_i, "only client visits"
  end

  def test_e_record_errors_through_redirect_to
    jar = session_jar
    res = request("POST", "/notes", headers: writing(jar), cookies: jar, form: { "title" => "" })
    assert_equal 302, res.code.to_i
    pg = client_page("/", jar)
    assert_equal ["can't be blank", "is too short (minimum is 3 characters)"], pg["props"]["errors"]["title"]
    assert_equal({}, client_page("/", jar)["props"]["errors"], "errors are shown once")
  end

  def test_f_hash_errors_error_bag_and_first_messages
    jar = session_jar
    request("POST", "/notes/base", headers: writing(jar), cookies: jar)
    pg = client_page("/", jar)
    assert_equal({ "base" => "Something went wrong" }, pg["props"]["errors"]) # (the gem has no error bags)
    request("POST", "/notes/first", headers: writing(jar), cookies: jar)
    assert_equal "can't be blank", client_page("/", jar)["props"]["errors"]["title"]
  end

  def test_g_clear_and_encrypt_history
    jar = session_jar
    res = request("DELETE", "/session", headers: writing(jar), cookies: jar)
    assert_equal 303, res.code.to_i
    pg = client_page("/", jar)
    assert_equal true, pg["clearHistory"]
    assert_equal "ada", pg["props"]["user"]
    assert_equal false, client_page("/", jar)["clearHistory"], "once"
    assert_equal true, client_page("/encrypted", jar)["encryptHistory"]
  end

  def test_h_put_redirect_is_303_and_external_location
    jar = session_jar
    assert_equal 303, request("PUT", "/notes/1", headers: writing(jar), cookies: jar).code.to_i
    token = URI.decode_www_form_component(jar["XSRF-TOKEN"].to_s)
    assert_equal 302, request("PUT", "/notes/1", headers: { "X-CSRF-Token" => token }, cookies: jar).code.to_i, "not a client visit"
    assert_equal 422, request("PUT", "/notes/1", headers: inertia, cookies: jar).code.to_i, "no token"
    res = request("GET", "/away", headers: inertia)
    assert_equal 409, res.code.to_i
    assert_equal "https://example.com/elsewhere", res["x-inertia-location"]
    # (the gem answers 409 whether or not the visit is a client's)
  end
end
