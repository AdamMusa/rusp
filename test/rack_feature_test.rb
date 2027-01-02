# Rack middleware (cli/rack.rb, lib/rusp/server/rack.rb), end to end: an
# app's `config.middleware.use Klass, args` and `insert_before` run as Rack
# defines them (Klass.new(app, *args), call(env) -> [status, headers,
# body]) in front of Rusp's own path, with the env read from the parsed
# request (REQUEST_METHOD, PATH_INFO, HTTP_*) and the innermost app's
# response passed through without a copy; a middleware's own triple
# answers too. An app that registers none has no Rack code: no stack file,
# no Rack branch in its binary.
#
#   RUSP_TEST_PORT=12600 ruby test/rack_feature_test.rb
require "minitest/autorun"
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"
require "digest"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "12600").to_i + 17
WORK = Dir.mktmpdir("rusp-rack")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, dir:, env: {})
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
end

class RackTest < Minitest::Test
  def setup
    skip "bin/rusp is not built (cli/build.sh)" unless File.executable?(RUSP)
  end

  # A new app without a database (nor the authentication and tools that
  # keep their data in one), its one page.
  def new_app(name)
    out, st = rusp("new", name, "--skip-auth", "--skip-tools", dir: WORK)
    raise "rusp new failed:\n#{out}" unless st.success?
    dir = File.join(WORK, name)
    FileUtils.rm_rf(File.join(dir, "app/models"))
    File.write(File.join(dir, "config/routes.rb"), "Rusp.routes do\n  root \"pages#home\"\nend\n")
    File.write(File.join(dir, "app/controllers/pages_controller.rb"), <<~RUBY)
      class PagesController < ApplicationController
        def home
          render plain: "home"
        end
      end
    RUBY
    dir
  end

  def test_rack_middleware_runs_in_front_of_the_app
    dir = new_app("rackapp")
    FileUtils.mkdir_p(File.join(dir, "app/middleware"))
    File.write(File.join(dir, "app/middleware/stamp_middleware.rb"), <<~RUBY)
      require "rack"

      class StampMiddleware
        def initialize(app, header)
          @app = app
          @header = header
        end

        def call(env)
          return [403, { "content-type" => "text/plain" }, ["blocked"]] if env["PATH_INFO"] == "/blocked"
          status, headers, body = @app.call(env)
          headers[@header] = "\#{env["REQUEST_METHOD"]} \#{env["HTTP_X_PROBE"]}"
          [status, headers, body]
        end
      end

      class TeapotMiddleware
        def initialize(app)
          @app = app
        end

        def call(env)
          req = Rack::Request.new(env)
          return Rack::Response.new("short and stout", 418, { "Content-Type" => "text/plain" }).finish if req.path == "/teapot"
          @app.call(env)
        end
      end

      class SessionMiddleware
        def initialize(app)
          @app = app
        end

        def call(env)
          session = ActionDispatch::Request.new(env).session
          loaded = session.loaded?
          session["mw"] = "set by the middleware"
          status, headers, body = @app.call(env)
          headers["x-session"] = "\#{loaded} \#{session["from_ctrl"]}"
          session.delete("gone")
          [status, headers, body]
        end
      end

      class EnvMiddleware
        def initialize(app)
          @app = app
        end

        def call(env)
          status, headers, body = @app.call(env)
          headers["x-env"] = "production only"
          [status, headers, body]
        end
      end

      class OuterMiddleware
        def initialize(app)
          @app = app
        end

        def call(env)
          env["outer.seen"] = "yes"
          status, headers, body = @app.call(env)
          headers["x-order"] = "outer, then \#{headers.key?("x-stamp") ? "stamp" : "none"}"
          [status, headers, body]
        end
      end

      # configured by the block it is registered with
      class ConfiguredMiddleware
        attr_accessor :tag

        def initialize(app)
          @app = app
          @tag = "unset"
          yield self if block_given?
        end

        def call(env)
          status, headers, body = @app.call(env)
          headers["x-configured"] = @tag
          [status, headers, body]
        end
      end
    RUBY
    app_rb = File.join(dir, "config/application.rb")
    src = File.read(app_rb)
    File.write(app_rb, src.sub(/^(\s*)class Application\b.*\n/) { |l| l + "#{l[/\A\s*/]}  config.middleware.use StampMiddleware, \"x-stamp\"\n#{l[/\A\s*/]}  config.middleware.insert_before StampMiddleware, OuterMiddleware\n#{l[/\A\s*/]}  config.middleware.use TeapotMiddleware\n#{l[/\A\s*/]}  config.middleware.use SessionMiddleware\n#{l[/\A\s*/]}  config.middleware.use ConfiguredMiddleware do |m|\n#{l[/\A\s*/]}    m.tag = \"by its block\"\n#{l[/\A\s*/]}  end\n" })
    FileUtils.mkdir_p(File.join(dir, "config/environments"))
    File.write(File.join(dir, "config/environments/production.rb"), "Rusp.configure do |config|\n  config.middleware.use EnvMiddleware\nend\n")
    File.write(File.join(dir, "config/environments/staging.rb"), "Rusp.configure do |config|\n  config.middleware.use EnvMiddleware\nend\n")
    File.write(File.join(dir, "app/controllers/pages_controller.rb"), <<~RUBY)
      class PagesController < ApplicationController
        def home
          session[:from_ctrl] = "set by the controller"
          session[:gone] = "deleted by the middleware"
          render plain: "home"
        end

        def peek
          render plain: "\#{session[:mw]} / \#{session[:from_ctrl]} / \#{session[:gone].inspect}"
        end
      end
    RUBY
    File.write(File.join(dir, "config/routes.rb"), "Rusp.routes do\n  root \"pages#home\"\n  get \"/peek\", to: \"pages#peek\"\nend\n")
    # (a gem on the provided controller API: the request object a middleware builds)
    File.write(File.join(dir, "Gemfile"), File.read(File.join(dir, "Gemfile")) + "\ngem \"actionpack\"\n")
    # Rack's Request, Response and Utils are provided by Rusp
    File.write(File.join(dir, "Gemfile"), File.read(File.join(dir, "Gemfile")) + "\ngem \"rack\"\n")
    out, st = rusp("build", dir: dir)
    assert st.success?, out
    assert_match(/rack: provided by Rusp/, rusp("gems:check", "--fast", dir: dir)[0])
    stack = File.read(File.join(dir, "tmp/rusp/rack_stack.rb"))
    assert_match "app = StampMiddleware.new(app, \"x-stamp\")", stack
    assert_operator stack.index("StampMiddleware.new").to_i, :<, stack.index("OuterMiddleware.new").to_i # (the innermost built first)
    assert_match "app = EnvMiddleware.new(app) if Rusp.env.name == \"production\"", stack
    assert_match "app = EnvMiddleware.new(app) if Rusp.env.name == \"staging\"", stack
    pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "0" }, File.join(dir, "bin/rackapp"), chdir: dir, out: File::NULL, err: File::NULL)
    begin
      40.times do
        break if (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
        sleep 0.25
      end
      r = Net::HTTP.start("127.0.0.1", PORT) { |h| h.get("/", { "X-Probe" => "probe" }) }
      assert_equal ["200", "home"], [r.code, r.body]
      assert_equal "GET probe", r["x-stamp"]
      assert_equal "production only", r["x-env"]
      # one session for the middleware and the controller, committed once after the chain
      assert_equal "false set by the controller", r["x-session"]
      cookie = r["set-cookie"].to_s.split(";").first.to_s
      refute_empty cookie
      r = Net::HTTP.start("127.0.0.1", PORT) { |h| h.get("/peek", { "Cookie" => cookie }) }
      assert_equal "set by the middleware / set by the controller / nil", r.body
      assert_equal "outer, then stamp", r["x-order"]
      assert_equal "by its block", r["x-configured"]
      r = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/blocked"))
      assert_equal ["403", "blocked"], [r.code, r.body]
      assert_equal "text/plain", r["content-type"]
      r = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/teapot"))
      assert_equal ["418", "short and stout"], [r.code, r.body]
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  # No registration, no Rack: no stack file, no Rack code in the binary
  # (the env's key names are not in it), none of the other files loaded
  # only when used, and the build is reproducible.
  def test_an_app_without_rack_middleware_has_none_of_it
    dir = new_app("plainapp")
    out, st = rusp("build", dir: dir)
    assert st.success?, out
    refute File.exist?(File.join(dir, "tmp/rusp/rack_stack.rb"))
    main = File.read(File.join(dir, "tmp/rusp/main.rb"))
    %w[rusp/server/rack rusp/record/prevent_writes rusp/record/sanitize rusp/support/compact_blank rusp/provided rusp_entry].each do |f|
      refute_match f, main
    end
    bin = File.binread(File.join(dir, "bin/plainapp"))
    refute bin.include?("rack.url_scheme"), "the binary holds the Rack layer"
    first = Digest::SHA256.hexdigest(bin)
    # (compiled again, not served from script/test's build cache)
    out, st = rusp("build", dir: dir, env: { "RUSP_TEST_BUILD_CACHE" => "0" })
    assert st.success?, out
    assert_equal first, Digest::SHA256.file(File.join(dir, "bin/plainapp")).hexdigest, "builds are reproducible"
  end
end
