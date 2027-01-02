# The app's layout: `rusp new` writes the conventional layout's names and
# places, and only the files a fresh app uses (the build reads them, the
# app runs them, or a developer needs them on day one): exactly the kept
# paths of test/fixtures/conventional_app_paths.txt, no empty folders, no
# empty files. Then an app built
# from it with an existing app's config files: config/application.rb with
# its require lines and settings Rusp has no knob for, an environment file
# in the `Rails.application.configure do` form, an initializer, and
# storage.yml / cache.yml / queue.yml. The build warns about what it does
# not use; the binary applies the rest; `rusp test` runs the app's tests.
#
#   RUSP_TEST_PORT=9500 ruby test/layout_feature_test.rb
require "minitest/autorun"
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "9500").to_i + 6
WORK = Dir.mktmpdir("rusp-layout")
APP = File.join(WORK, "shop")
Minitest.after_run { FileUtils.rm_rf(WORK) }

# The conventional layout's paths and what rusp new does with each, checked
# in (test/fixtures/conventional_app_paths.txt): kept, renamed (to the path
# its reason names first), replaced, left-out, or rusp (a file Rusp adds).
REFERENCE = File.read(File.join(ROOT, "test/fixtures/conventional_app_paths.txt")).lines
                .reject { |l| l.start_with?("#") || l.strip.empty? }.map { |l| l.chomp.split("\t") }.freeze
RENAMED = REFERENCE.select { |r| r[1] == "renamed" }.map { |r| r[2].to_s[/\A[^:\s]+/] }.freeze
LAYOUT = (REFERENCE.select { |r| %w[kept rusp].include?(r[1]) }.map(&:first) + RENAMED).sort.freeze
NOT_GENERATED = REFERENCE.select { |r| %w[left-out replaced renamed].include?(r[1]) }.map(&:first).freeze

def rusp(*args, dir: APP, env: {})
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
end

SKIP_REASON = File.executable?(RUSP) ? nil : "bin/rusp is not built (cli/build.sh)"

if SKIP_REASON.nil?
  out, st = rusp("new", "shop", dir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
  NEW_FILES = Dir.glob("**/*", File::FNM_DOTMATCH, base: APP).reject { |f| f.end_with?("/.") || f == "." }
                 .select { |f| File.file?(File.join(APP, f)) }.map { |f| f.sub(%r{\Adb/migrate/\d+_}, "db/migrate/TIMESTAMP_") }.sort.freeze
  NEW_ROUTES = File.read(File.join(APP, "config/routes.rb")).freeze
  # an existing app's config files over the generated ones
  FileUtils.cp_r(File.join(ROOT, "test/fixtures/existing_app/."), APP)
  # (the generated routes keep their authentication and tools: rusp test runs the authentication's tests)
  routes = File.join(APP, "config/routes.rb")
  File.write(routes, File.read(routes).sub("  # root \"posts#index\"\n", "  root \"pages#home\"\n  get \"/settings\", to: \"pages#settings\"\n"))
  File.write(File.join(APP, "app/controllers/pages_controller.rb"), <<~RUBY)
    class PagesController < ApplicationController
      def home
      end

      def settings
        render plain: "booted=\#{SHOP_BOOTED_AFTER_RUSP} init=\#{SHOP_INITIALIZED} cache=\#{Rusp.cache_store} queues=\#{ENV["RUSP_QUEUES"]} " \\
                      "storage=\#{ENV["RUSP_STORAGE_SERVICE"]}:\#{ENV["RUSP_STORAGE_PATH"]} tz=\#{ENV["TZ"]}"
      end
    end
  RUBY
  FileUtils.mkdir_p(File.join(APP, "app/assets/images"))
  File.write(File.join(APP, "app/assets/images/logo.svg"), "<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n")
  FileUtils.mkdir_p(File.join(APP, "app/views/pages"))
  File.write(File.join(APP, "app/views/pages/home.html.erb"), "<h1>Welcome to Shop</h1>\n<%= image_tag \"logo.svg\", alt: \"logo\" %>\n")
  FileUtils.mkdir_p(File.join(APP, "test/controllers"))
  File.write(File.join(APP, "test/controllers/pages_controller_test.rb"), <<~RUBY)
    class PagesControllerTest < Rusp::IntegrationTest
      def test_home
        get "/"
        assert_response :success
        assert_select_text "Welcome to Shop"
      end

      def test_health_check
        get "/up"
        assert_response :success
      end
    end
  RUBY
  out, st = rusp("build")
  raise "rusp build failed:\n#{out}" unless st.success?
  BUILD_OUTPUT = out
end

class LayoutTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def test_a_new_app_writes_exactly_the_lean_layout
    assert_equal LAYOUT, NEW_FILES, "rusp new writes exactly the kept paths (test/fixtures/conventional_app_paths.txt)"
    NOT_GENERATED.each { |f| refute NEW_FILES.include?(f), "#{f} is not generated" }
    REFERENCE.each { |r| refute r[2].to_s.strip.empty?, "#{r[0]}: a reason" }
    %w[bin/rusp bin/dev].each { |f| assert File.executable?(File.join(APP, f)), f }
    refute File.exist?(File.join(APP, "bin/setup")), "no bin/setup: rusp check --fix sets up the toolchain"
    refute NEW_FILES.any? { |f| f.end_with?(".keep") }, "no empty folders"
    NEW_FILES.each do |f|
      next if f.end_with?(".key", ".enc", ".png")
      text = File.read(f.include?("TIMESTAMP_") ? Dir.glob(File.join(APP, f.sub("TIMESTAMP", "*"))).first.to_s : File.join(APP, f))
      refute text.lines.all? { |l| l.strip.empty? || l.lstrip.start_with?("#") }, "#{f} has content"
    end
    # the vendored Stimulus through the import map
    assert_match "pin \"@hotwired/stimulus\", to: \"stimulus.min.js\"", File.read(File.join(APP, "config/importmap.rb"))
    # and Turbo (Drive, Frames, Streams, hover prefetch), imported by every page
    assert_match "pin \"@hotwired/turbo-rails\", to: \"turbo.min.js\"", File.read(File.join(APP, "config/importmap.rb"))
    assert_match(/^import "@hotwired\/turbo-rails"$/, File.read(File.join(APP, "app/javascript/application.js")))
    # no start page of its own: development shows Rusp's welcome page until a root route
    refute_match(/^\s*root\b/, NEW_ROUTES)
    assert_match "# root \"posts#index\"", NEW_ROUTES
  end

  def test_b_the_guide_says_what_rusp_leaves_out
    text = File.read(File.join(ROOT, "docs/migrating.md"))
    assert_match "conventional_app_paths.txt", text
    %w[bin/rails bin/rake Rakefile].each { |f| assert_includes text, "`#{f}`", "docs/migrating.md: #{f}" }
  end

  def test_c_the_build_warns_about_settings_it_does_not_use
    %w[config.load_defaults config.autoload_lib config.generators config.enable_reloading config.eager_load
       config.active_job.queue_adapter config.action_mailer.raise_delivery_errors].each do |s|
      assert_match s, BUILD_OUTPUT
    end
    warned = BUILD_OUTPUT.lines.grep(/settings Rusp does not use/).join
    %w[config.time_zone config.hosts config.log_level config.cache_store config.active_storage config.filter_parameters].each { |s| refute_match s, warned }
    built = File.read(File.join(APP, "tmp/rusp/application.rb"))
    assert_match "# (rusp build) require \"rails/all\"", built
    assert_equal File.read(File.join(APP, "config/application.rb")).lines.size, built.lines.size, "line for line"
  end

  def serve(env = {})
    pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "0", "SECRET_KEY_BASE" => "l" * 64, "RUSP_ENV" => nil, "TZ" => nil }.merge(env),
                        File.join(APP, "bin/shop"), chdir: APP, out: File.join(WORK, "server.log"), err: [:child, :out])
    40.times do
      break if (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
      sleep 0.25
    end
    yield
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end

  def get(path, host = "127.0.0.1")
    Net::HTTP.start("127.0.0.1", PORT) { |h| h.get(path, { "Host" => host }) }
  end

  def test_d_the_binary_applies_the_settings
    out, = Open3.capture2e({ "RUSP_ENV" => nil, "TZ" => nil, "SECRET_KEY_BASE" => "l" * 64 }, File.join(APP, "bin/shop"), "config", chdir: APP)
    assert_match "time_zone (TZ) = UTC0  -- config/application.rb", out
    assert_match "hosts (RUSP_HOSTS) = shop.example.com,127.0.0.1  -- config/environments/production.rb", out
    assert_match "action_mailer.default_url_options.host (RUSP_MAIL_HOST) = shop.example.com  -- config/application.rb", out
    assert_match "log_level (RUSP_LOG_LEVEL) = warn  -- config/environments/production.rb", out
    assert_match "trust_proxy (RUSP_TRUST_PROXY) = 1  -- config/environments/production.rb", out
    assert_match "cache_store (RUSP_CACHE_STORE) = sqlite", out
    assert_match "storage.yml local.RUSP_STORAGE_PATH (RUSP_STORAGE_PATH) = uploads", out
    assert_match "public_file_server.headers[cache-control] = public, max-age=31556952", out
    serve do
      res = get("/settings")
      assert_equal "200", res.code
      assert_equal "booted=production init=yes cache=sqlite queues=critical,default,mailers storage=disk:uploads tz=UTC0", res.body
      refute_equal "200", get("/settings", "evil.example.com").code, "config.hosts"
      home = get("/").body
      assert_match %r{<link rel="stylesheet" href="/assets/application-\h{16}\.css" data-turbo-track="reload">}, home, "app/assets/stylesheets"
      assert_match %r{<img src="/assets/logo-\h{16}\.svg" alt="logo">}, home, "app/assets/images"
      assert_match %r{"@hotwired/stimulus":\s*"/stimulus\.min[\w-]*\.js"}, home, "the import map pins the vendored Stimulus"
      assert_match %r{"@hotwired/turbo-rails":\s*"/turbo\.min-\h{16}\.js"}, home, "the import map pins the vendored Turbo"
      turbo = get(home[%r{/turbo\.min-\h{16}\.js}])
      assert_equal "200", turbo.code
      assert_match "export{", turbo.body
      stim = get(home[%r{/stimulus\.min[\w-]*\.js}])
      assert_equal "200", stim.code
      assert_match "class", stim.body
      css = get(home[%r{/assets/application-\h{16}\.css}])
      assert_equal "200", css.code
      assert_equal "public, max-age=31556952", css["cache-control"], "config.public_file_server.headers"
      missing = get("/nowhere")
      assert_equal "404", missing.code
      assert_match "Page not found", missing.body, "public/404.html"
    end
  end

  def test_e_rusp_test_runs_the_apps_tests
    out, st = rusp("test")
    assert st.success?, out
    # the start page's two tests and the authentication's three
    assert_match(/5 runs, \d+ assertions, 0 failures, 0 errors/, out)
  end
end
