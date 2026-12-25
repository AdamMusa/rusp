# The app's layout: `rusp new` writes the conventional layout of a Ruby
# web app (the paths an existing app already has, listed below), creating
# only files Rusp reads (empty folders get a .keep); then an app built
# from it with an existing app's config files: config/application.rb with
# its require lines and settings Rusp has no knob for, an environment file
# in the `Rails.application.configure do` form, an initializer, and
# storage.yml / cache.yml / queue.yml. The build warns about what it does
# not use; the binary applies the rest; `rusp test` runs the new app's tests.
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

# The paths a newly generated app of the conventional layout has that Rusp
# also generates, the same names in the same places.
LAYOUT = %w[
  .dockerignore .gitignore Dockerfile Gemfile README.md
  app/assets/images/.keep app/assets/stylesheets/application.css
  app/controllers/application_controller.rb app/controllers/concerns/.keep
  app/helpers/application_helper.rb
  app/javascript/application.js app/javascript/controllers/index.js
  app/jobs/application_job.rb app/mailers/application_mailer.rb
  app/models/application_record.rb app/models/concerns/.keep
  app/views/layouts/application.html.erb app/views/layouts/mailer.html.erb app/views/layouts/mailer.text.erb
  bin/dev bin/setup
  config/application.rb config/cable.yml config/cache.yml config/credentials.yml.enc config/database.yml
  config/environments/development.rb config/environments/production.rb config/environments/test.rb
  config/importmap.rb config/locales/en.yml config/master.key config/queue.yml config/routes.rb config/storage.yml
  db/seeds.rb lib/tasks/.keep log/.keep
  public/404.html public/422.html public/500.html public/icon.svg public/robots.txt
  storage/.keep
  test/application_system_test_case.rb test/fixtures/.keep test/helpers/.keep test/integration/.keep
  test/mailers/.keep test/models/.keep test/system/.keep test/test_helper.rb
  tmp/.keep vendor/.keep
].freeze

# Paths of that layout Rusp does not generate, because nothing in Rusp
# reads them; docs/migrating.md says what to do with each.
NOT_GENERATED = %w[config.ru Rakefile config/puma.rb config/boot.rb config/environment.rb bin/rails bin/rake].freeze

def rusp(*args, dir: APP, env: {})
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
end

SKIP_REASON = File.executable?(RUSP) ? nil : "bin/rusp is not built (cli/build.sh)"

if SKIP_REASON.nil?
  out, st = rusp("new", "shop", dir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
  NEW_FILES = Dir.glob("**/*", File::FNM_DOTMATCH, base: APP).reject { |f| f.end_with?("/.") || f == "." }.sort.freeze
  # an existing app's config files over the generated ones
  FileUtils.cp_r(File.join(ROOT, "test/fixtures/existing_app/."), APP)
  File.write(File.join(APP, "config/routes.rb"), "Rusp.routes do\n  root \"pages#home\"\n  get \"/settings\", to: \"pages#settings\"\nend\n")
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
  File.write(File.join(APP, "app/views/pages/home.html.erb"), "<h1>Welcome to Shop</h1>\n<%= image_tag \"logo.svg\", alt: \"logo\" %>\n")
  out, st = rusp("build")
  raise "rusp build failed:\n#{out}" unless st.success?
  BUILD_OUTPUT = out
end

class LayoutTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def test_a_new_app_has_the_conventional_layout
    missing = LAYOUT.reject { |f| NEW_FILES.include?(f) }
    assert missing.empty?, "missing: #{missing.join(", ")}"
    assert NEW_FILES.include?("test/controllers/pages_controller_test.rb")
    NOT_GENERATED.each { |f| refute NEW_FILES.include?(f), "#{f} is not generated" }
    %w[bin/rusp bin/dev bin/setup].each { |f| assert File.executable?(File.join(APP, f)), f }
    refute NEW_FILES.include?("config/app.rb"), "config/application.rb replaces config/app.rb"
    # each empty folder has a .keep and nothing else
    NEW_FILES.select { |f| f.end_with?("/.keep") }.each do |k|
      dir = File.dirname(k) + "/"
      others = NEW_FILES.select { |f| f.start_with?(dir) && f != k }
      assert_empty others, "#{k}: a .keep only in an empty folder"
    end
  end

  def test_b_the_guide_covers_what_is_not_generated
    guide = File.join(ROOT, "docs/migrating.md")
    skip "docs/migrating.md is not written yet" unless File.exist?(guide)
    text = File.read(guide)
    NOT_GENERATED.each { |f| assert_includes text, File.basename(f), "docs/migrating.md mentions #{f}" }
  end

  def test_c_the_build_warns_about_settings_it_does_not_use
    %w[config.load_defaults config.autoload_lib config.generators config.enable_reloading config.eager_load
       config.active_job.queue_adapter config.action_mailer.raise_delivery_errors config.filter_parameters].each do |s|
      assert_match s, BUILD_OUTPUT
    end
    warned = BUILD_OUTPUT.lines.grep(/settings Rusp does not use/).join
    %w[config.time_zone config.hosts config.log_level config.cache_store config.active_storage].each { |s| refute_match s, warned }
    built = File.read(File.join(APP, "build/application.rb"))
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
      assert_match %r{<link rel="stylesheet" href="/assets/application-\h{16}\.css">}, home, "app/assets/stylesheets"
      assert_match %r{<img src="/assets/logo-\h{16}\.svg" alt="logo">}, home, "app/assets/images"
      css = get(home[%r{/assets/application-\h{16}\.css}])
      assert_equal "200", css.code
      assert_equal "public, max-age=31556952", css["cache-control"], "config.public_file_server.headers"
      missing = get("/nowhere")
      assert_equal "404", missing.code
      assert_match "The page you were looking for doesn't exist", missing.body, "public/404.html"
    end
  end

  def test_e_rusp_test_runs_the_new_apps_tests
    out, st = rusp("test")
    assert st.success?, out
    assert_match(/2 runs, \d+ assertions, 0 failures, 0 errors/, out)
  end
end
