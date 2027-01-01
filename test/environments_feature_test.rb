# Per-environment configuration, end to end: an app writes
# config/environments/<env>.rb for the environments it has settings for
# (`rusp new` writes none: they would restate the defaults); `rusp build`
# compiles them all into the binary and the one RUSP_ENV names runs at
# boot (production when RUSP_ENV is unset in a release build). Settings
# map to Rusp's existing knobs, and an environment variable (or .env in
# development) beats a config file, which beats the default.
#
#   RUSP_TEST_PORT=9500 ruby test/environments_feature_test.rb
require "minitest/autorun"
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "9500").to_i + 5
WORK = Dir.mktmpdir("rusp-envs")
APP = File.join(WORK, "envapp")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, env: {}, dir: APP)
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
end

SKIP_REASON = File.executable?(RUSP) ? nil : "bin/rusp is not built (cli/build.sh)"

if SKIP_REASON.nil?
  # No database (and so no authentication or admin, which keep their data
  # in it): a smaller, faster build.
  out, st = rusp("new", "envapp", "--skip-active-record", dir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
  NEW_OUTPUT = out
  File.write(File.join(APP, "config/routes.rb"), "Rusp.routes do\n  root \"pages#home\"\n  get \"/env\", to: \"pages#env\"\nend\n")
  File.write(File.join(APP, "app/controllers/pages_controller.rb"), <<~RUBY)
    class PagesController < ApplicationController
      def home
      end

      def env
        render plain: "\#{Rusp.env} production?=\#{Rusp.env.production?} development?=\#{Rusp.env.development?} " \\
                      "test?=\#{Rusp.env.test?} staging?=\#{Rusp.env.is?(:staging)} log=\#{ENV["RUSP_LOG_LEVEL"]}"
      end
    end
  RUBY
  FileUtils.mkdir_p(File.join(APP, "app/views/pages"))
  File.write(File.join(APP, "app/views/pages/home.html.erb"), "<h1>Envapp</h1>\n")
  FileUtils.mkdir_p(File.join(APP, "config/environments")) # (rusp new writes none)
  File.write(File.join(APP, "config/environments/production.rb"), <<~RUBY)
    Rusp.configure do |config|
      config.log_level = :warn
      config.hosts = ["envapp.example.com"]
      config.hosts << "127.0.0.1"
      config.public_file_server.headers = { "X-Env-File" => "production" }
      config.asset_host = "https://cdn.example.com"
      config.action_mailer.default_url_options = { host: "envapp.example.com" }
      config.action_mailer.smtp_settings = { address: "smtp.example.com", password: "hunter2", domain: "envapp.example.com",
                                             authentication: :plain, enable_starttls_auto: true, tls: true, open_timeout: 5 }
      config.set("RUSP_MAX_BODY_BYTES", 1234)
    end
  RUBY
  File.write(File.join(APP, "config/environments/staging.rb"), "Rusp.configure do |config|\n  config.log_level = :error\nend\n")
  File.write(File.join(APP, "config/environments/development.rb"), "Rusp.configure do |config|\n  config.log_level = :info\nend\n")
  out, st = rusp("build")
  raise "rusp build failed:\n#{out}" unless st.success?
  FileUtils.cp(File.join(APP, "bin/envapp"), File.join(WORK, "envapp-bin"))
end

class EnvironmentsTest < Minitest::Test
  BIN = File.join(WORK, "envapp-bin")
  BASE_ENV = { "SECRET_KEY_BASE" => "e" * 64, "RUSP_ENV" => nil, "RUSP_LOG_LEVEL" => nil, "RUSP_HOSTS" => nil,
               "RUSP_ASSET_HOST" => nil, "RUSP_MAIL_HOST" => nil, "RUSP_HOST" => nil, "SMTP_HOST" => nil }

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def config(env = {}, dir: WORK)
    out, = Open3.capture2e(BASE_ENV.merge(env), BIN, "config", chdir: dir)
    out
  end

  def serve(env = {})
    pid = Process.spawn(BASE_ENV.merge({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "0" }).merge(env), BIN,
                        chdir: WORK, out: File::NULL, err: File::NULL)
    40.times do
      break if (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
      sleep 0.25
    end
    yield
  ensure
    Process.kill("TERM", pid)
    Process.wait(pid)
  end

  def get(path, headers = {})
    Net::HTTP.start("127.0.0.1", PORT) { |h| h.get(path, headers) }
  end

  def test_new_writes_no_environment_file
    refute NEW_OUTPUT.include?("config/environments/"), "rusp new writes no file that restates the defaults"
  end

  def test_unset_rusp_env_is_production_in_a_release_build
    out = config
    assert_match "environment: production", out
    assert_match "log_level (RUSP_LOG_LEVEL) = warn  -- config/environments/production.rb", out
    assert_match "hosts (RUSP_HOSTS) = envapp.example.com,127.0.0.1  -- config/environments/production.rb", out
    assert_match "action_mailer.default_url_options.host (RUSP_MAIL_HOST) = envapp.example.com", out
    assert_match "RUSP_MAX_BODY_BYTES (RUSP_MAX_BODY_BYTES) = 1234", out
    assert_match "action_mailer.smtp_settings.password (SMTP_PASSWORD) = [filtered]", out
    # The other usual SMTP keys: the EHLO name, TLS from the start; the rest accepted
    assert_match "action_mailer.smtp_settings.domain (SMTP_DOMAIN) = envapp.example.com", out
    assert_match "action_mailer.smtp_settings.tls (SMTP_TLS) = tls", out
    refute_match "hunter2", out
  end

  def test_environment_variables_beat_the_config_file
    out = config({ "RUSP_LOG_LEVEL" => "debug", "RUSP_HOSTS" => "other.example.com" })
    assert_match "log_level (RUSP_LOG_LEVEL) = debug  -- environment variable", out
    assert_match "hosts (RUSP_HOSTS) = other.example.com  -- environment variable", out
  end

  def test_other_environments_select_their_file
    out = config({ "RUSP_ENV" => "staging" })
    assert_match "environment: staging", out
    assert_match "log_level (RUSP_LOG_LEVEL) = error  -- config/environments/staging.rb", out
    refute_match "RUSP_HOSTS", out
    out = config({ "RUSP_ENV" => "development" })
    assert_match "environment: development", out
    assert_match "config/environments/development.rb", out
  end

  def test_dotenv_beats_the_config_file_in_development
    dir = File.join(WORK, "dotenv")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, ".env"), "RUSP_LOG_LEVEL=error\n")
    assert_match "log_level (RUSP_LOG_LEVEL) = error  -- environment variable", config({ "RUSP_ENV" => "development" }, dir: dir)
    # production never reads .env
    assert_match "log_level (RUSP_LOG_LEVEL) = warn  -- config/environments/production.rb", config({}, dir: dir)
  end

  def test_the_app_sees_the_environment_and_the_settings
    serve do
      res = get("/env", { "Host" => "127.0.0.1" })
      assert_equal "200", res.code
      assert_equal "production production?=true development?=false test?=false staging?=false log=warn", res.body
      # config.hosts: another Host header is refused
      refute_equal "200", get("/env", { "Host" => "evil.example.com" }).code
      # config.asset_host and config.public_file_server.headers
      home = get("/", { "Host" => "127.0.0.1" }).body
      assert_match %r{href="https://cdn\.example\.com/assets/application-\h{16}\.css"}, home
      css = get("/assets/application.css", { "Host" => "127.0.0.1" })
      assert_equal "production", css["x-env-file"]
    end
    serve("RUSP_ENV" => "staging") do
      assert_match(/\Astaging production\?=false .* staging\?=true log=error\z/, get("/env", { "Host" => "anything" }).body)
    end
  end
end
