# The welcome page (lib/rusp/support/welcome.rb). A new app's routes have
# no root, so a development build answers GET / with Rusp's welcome page:
# the versions, environment, port and database, the scaffold command, the
# guides and the built-in tools the routes mount, all in one response with
# nothing else to fetch. The same build in production answers 404; the
# release binary does not contain the page at all (and answers 404); a
# root route replaces it.
#
#   RUSP_TEST_PORT=9500 ruby test/welcome_feature_test.rb
require "minitest/autorun"
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "9500").to_i + 8
WORK = Dir.mktmpdir("rusp-wpage") # (a name the page's marker is not part of: binaries hold source paths)
APP = File.join(WORK, "myapp")
VERSION = File.read(File.join(ROOT, "lib/rusp.rb"))[/VERSION = "([^"]+)"/, 1]
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, dir: APP, env: {})
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
end

SKIP_REASON = File.executable?(RUSP) ? nil : "bin/rusp is not built (cli/build.sh)"

if SKIP_REASON.nil?
  out, st = rusp("new", "myapp", dir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
end

class WelcomeTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  DEV_BIN = File.join(APP, "build/myapp-dev")
  RELEASE_BIN = File.join(APP, "bin/myapp")

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def serve(bin, env)
    log = File.join(WORK, "server.log")
    pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "0", "SECRET_KEY_BASE" => "w" * 64 }.merge(env),
                        bin, chdir: APP, out: log, err: [:child, :out])
    up = false
    80.times do
      up = (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
      break if up
      sleep 0.25
    end
    assert up, "the server did not start:\n#{File.read(log)}"
    yield
  ensure
    if pid
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  def get(path)
    Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}#{path}"))
  end

  def test_a_a_new_app_has_no_start_page_of_its_own
    routes = File.read(File.join(APP, "config/routes.rb"))
    refute_match(/^\s*root\b/, routes)
    assert_match "# root \"posts#index\"", routes
    %w[app/controllers/pages_controller.rb app/views/pages/home.html.erb test/controllers/pages_controller_test.rb
       app/javascript/controllers/hello_controller.js].each { |f| refute File.exist?(File.join(APP, f)), f }
    css = File.read(File.join(APP, "app/assets/stylesheets/application.css"))
    assert_match "prefers-color-scheme: dark", css
    %w[.notice .alert .errors .field .actions .button .record .table .empty].each { |c| assert_includes css, c }
  end

  def test_b_development_shows_the_welcome_page
    out, st = rusp("build", "--dev")
    assert st.success?, out
    main = File.read(File.join(APP, "build/main.rb"))
    assert_match "rusp/support/welcome", main
    spinel = File.read(File.join(APP, "rusp.lock"))[/^spinel (\h+)$/, 1].to_s
    assert_match "Rusp::Welcome.mount!(\"Myapp\", \"#{spinel}\", \"SQLite\")", main
    serve(DEV_BIN, { "RUSP_ENV" => "development" }) do
      res = get("/")
      assert_equal "200", res.code
      assert_match "text/html", res["content-type"]
      assert_equal "no-store", res["cache-control"]
      page = res.body
      assert_match "id=\"rusp-welcome\"", page
      # the name, set in type and animated in CSS (calm when motion is reduced)
      assert_match "<h1 id=\"title\" class=\"word\" aria-label=\"Rusp\">", page
      assert_match "@keyframes rise", page
      assert_match "@media (prefers-reduced-motion:reduce)", page
      # the welcome and the one first instruction
      assert_match "Myapp is running.", page
      assert_match "set a root route in <code>config/routes.rb</code>", page
      # the versions, the environment, the port and the database
      assert_match "<dt>Rusp</dt><dd>#{VERSION}</dd>", page
      assert_match "<dt>Spinel</dt><dd>#{spinel[0, 7]}</dd>", page
      assert_match(%r{<dt>Ruby</dt><dd>\d+\.\d+\.\d+</dd>}, page)
      assert_match "<dt>Environment</dt><dd>development</dd>", page
      assert_match "<dt>Port</dt><dd>#{PORT}</dd>", page
      assert_match "<dt>Database</dt><dd>SQLite</dd>", page
      # the next steps: the scaffold command (with its copy button), the guides, the tools
      assert_match "data-copy=\"bin/rusp generate scaffold Post title:string body:text\"", page
      assert_match "href=\"https://guides.rubyonrails.org/\"", page
      assert_match "docs/rails-guides.md", page
      # the tools a new app's routes mount (rusp new: /admin, /dashboard, /jobs, /mail in development)
      assert_match %r{<a class="card-row" href="/admin">.*Admin}, page, "the admin panel the routes mount"
      assert_match %r{<a class="card-row" href="/dashboard">.*Dashboard}, page, "the dashboard the routes mount"
      assert_match %r{<a class="card-row" href="/jobs">.*Jobs}, page, "the job monitor the routes mount"
      assert_match %r{<a class="card-row" href="/mail">.*Mail}, page, "the mail inbox development mounts"
      # one response: inline CSS, SVG and script; no fonts, stylesheets or scripts to fetch
      assert_match "<style nonce=", page
      assert_match "prefers-color-scheme:dark", page
      refute_match(/<link[^>]+rel="stylesheet"/, page)
      refute_match(/<script[^>]+src=/, page)
      refute_match(/<img\b/, page)
      assert page.scan(/<svg[^>]*>/).all? { |t| t.include?("aria-hidden=\"true\"") && t.match?(/width="(22|14)"/) }, "no logo: small decorative line icons only"
      refute_match(/@import|@font-face|url\(http/, page)
      # semantic and accessible: landmarks, headings, a live region for the copy buttons, focus styles
      ["<header", "<main", "<footer", "<h1", "<h2", "aria-live=\"polite\"", ":focus-visible", "lang=\"en\""].each { |s| assert_includes page, s }
      assert_equal "404", get("/nowhere").code, "only / is the welcome page"
      assert_equal "200", get("/up").code
    end
    # the same build in production: / is a plain 404
    serve(DEV_BIN, { "RUSP_ENV" => "production" }) do
      res = get("/")
      assert_equal "404", res.code
      refute_match "rusp-welcome", res.body
    end
    # RUSP_WELCOME=0 turns it off in development
    serve(DEV_BIN, { "RUSP_ENV" => "development", "RUSP_WELCOME" => "0" }) do
      assert_equal "404", get("/").code
    end
  end

  def test_c_the_release_binary_does_not_contain_it
    marker = "id=\"rusp-welcome\""
    assert File.binread(DEV_BIN).include?(marker), "the development build carries the page"
    out, st = rusp("build")
    assert st.success?, out
    main = File.read(File.join(APP, "build/main.rb"))
    refute_match "support/welcome", main
    refute_match "Welcome.mount!", main
    bin = File.binread(RELEASE_BIN)
    refute bin.include?(marker), "the release binary carries no welcome page"
    refute bin.include?("WelcomeController"), "nor its controller"
    serve(RELEASE_BIN, { "RUSP_ENV" => "production" }) do
      res = get("/")
      assert_equal "404", res.code
      assert_match "The page you were looking for doesn't exist", res.body, "public/404.html"
    end
    # even when told it is development, a release binary has nothing to show at /
    serve(RELEASE_BIN, { "RUSP_ENV" => "development" }) do
      assert_equal "404", get("/").code
    end
  end

  def test_d_a_root_route_replaces_it
    File.write(File.join(APP, "app/controllers/pages_controller.rb"),
               "class PagesController < ApplicationController\n  def home\n    render plain: \"the home of Myapp\"\n  end\nend\n")
    File.write(File.join(APP, "config/routes.rb"), File.read(File.join(APP, "config/routes.rb")).sub("  # root \"posts#index\"\n", "  root \"pages#home\"\n"))
    out, st = rusp("build", "--dev")
    assert st.success?, out
    serve(DEV_BIN, { "RUSP_ENV" => "development" }) do
      res = get("/")
      assert_equal "200", res.code
      assert_equal "the home of Myapp", res.body
    end
  end
end
