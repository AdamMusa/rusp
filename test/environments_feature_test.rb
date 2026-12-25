# Per-environment configuration, end to end: `facet new` writes
# config/environments/{development,test,production}.rb; `facet build`
# compiles them all into the binary and the one FACET_ENV names runs at
# boot (production when FACET_ENV is unset in a release build). Settings
# map to Facet's existing knobs, and an environment variable (or .env in
# development) beats a config file, which beats the default.
#
#   FACET_TEST_PORT=9500 ruby test/environments_feature_test.rb
require "minitest/autorun"
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
FACET = File.join(ROOT, "bin/facet")
PORT = (ENV["FACET_TEST_PORT"] || "9500").to_i + 5
WORK = Dir.mktmpdir("facet-envs")
APP = File.join(WORK, "envapp")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def facet(*args, env: {}, dir: APP)
  Open3.capture2e({ "FACET_SKIP_SPINEL_CHECK" => "1" }.merge(env), FACET, *args, chdir: dir)
end

SKIP_REASON = File.executable?(FACET) ? nil : "bin/facet is not built (cli/build.sh)"

if SKIP_REASON.nil?
  out, st = facet("new", "envapp", dir: WORK)
  raise "facet new failed:\n#{out}" unless st.success?
  NEW_OUTPUT = out
  # No database: a smaller, faster build.
  FileUtils.rm_rf(File.join(APP, "app/models"))
  File.write(File.join(APP, "config/routes.rb"), "Facet.routes do\n  root \"pages#home\"\n  get \"/env\", to: \"pages#env\"\nend\n")
  File.write(File.join(APP, "app/controllers/pages_controller.rb"), <<~RUBY)
    class PagesController < ApplicationController
      def home
      end

      def env
        render plain: "\#{Facet.env} production?=\#{Facet.env.production?} development?=\#{Facet.env.development?} " \\
                      "test?=\#{Facet.env.test?} staging?=\#{Facet.env.is?(:staging)} log=\#{ENV["FACET_LOG_LEVEL"]}"
      end
    end
  RUBY
  File.write(File.join(APP, "config/environments/production.rb"), <<~RUBY)
    Facet.configure do |config|
      config.log_level = :warn
      config.hosts = ["envapp.example.com"]
      config.hosts << "127.0.0.1"
      config.public_file_server.headers = { "X-Env-File" => "production" }
      config.asset_host = "https://cdn.example.com"
      config.action_mailer.default_url_options = { host: "envapp.example.com" }
      config.action_mailer.smtp_settings = { address: "smtp.example.com", password: "hunter2" }
      config.set("FACET_MAX_BODY_BYTES", 1234)
    end
  RUBY
  File.write(File.join(APP, "config/environments/staging.rb"), "Facet.configure do |config|\n  config.log_level = :error\nend\n")
  out, st = facet("build")
  raise "facet build failed:\n#{out}" unless st.success?
  FileUtils.cp(File.join(APP, "bin/envapp"), File.join(WORK, "envapp-bin"))
end

class EnvironmentsTest < Minitest::Test
  BIN = File.join(WORK, "envapp-bin")
  BASE_ENV = { "SECRET_KEY_BASE" => "e" * 64, "FACET_ENV" => nil, "FACET_LOG_LEVEL" => nil, "FACET_HOSTS" => nil,
               "FACET_ASSET_HOST" => nil, "FACET_MAIL_HOST" => nil, "FACET_HOST" => nil, "SMTP_HOST" => nil }

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  def config(env = {}, dir: WORK)
    out, = Open3.capture2e(BASE_ENV.merge(env), BIN, "config", chdir: dir)
    out
  end

  def serve(env = {})
    pid = Process.spawn(BASE_ENV.merge({ "PORT" => PORT.to_s, "FACET_WORKERS" => "0" }).merge(env), BIN,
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

  def test_new_writes_the_three_files
    %w[development test production].each do |e|
      src = File.read(File.join(APP, "config/environments/#{e}.rb"))
      assert_match "Facet.configure do |config|", src
    end
  end

  def test_unset_facet_env_is_production_in_a_release_build
    out = config
    assert_match "environment: production", out
    assert_match "log_level (FACET_LOG_LEVEL) = warn  -- config/environments/production.rb", out
    assert_match "hosts (FACET_HOSTS) = envapp.example.com,127.0.0.1  -- config/environments/production.rb", out
    assert_match "action_mailer.default_url_options.host (FACET_MAIL_HOST) = envapp.example.com", out
    assert_match "FACET_MAX_BODY_BYTES (FACET_MAX_BODY_BYTES) = 1234", out
    assert_match "action_mailer.smtp_settings.password (SMTP_PASSWORD) = [filtered]", out
    refute_match "hunter2", out
  end

  def test_environment_variables_beat_the_config_file
    out = config({ "FACET_LOG_LEVEL" => "debug", "FACET_HOSTS" => "other.example.com" })
    assert_match "log_level (FACET_LOG_LEVEL) = debug  -- environment variable", out
    assert_match "hosts (FACET_HOSTS) = other.example.com  -- environment variable", out
  end

  def test_other_environments_select_their_file
    out = config({ "FACET_ENV" => "staging" })
    assert_match "environment: staging", out
    assert_match "log_level (FACET_LOG_LEVEL) = error  -- config/environments/staging.rb", out
    refute_match "FACET_HOSTS", out
    out = config({ "FACET_ENV" => "development" })
    assert_match "environment: development", out
    assert_match "config/environments/development.rb", out
  end

  def test_dotenv_beats_the_config_file_in_development
    dir = File.join(WORK, "dotenv")
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, ".env"), "FACET_LOG_LEVEL=error\n")
    assert_match "log_level (FACET_LOG_LEVEL) = error  -- environment variable", config({ "FACET_ENV" => "development" }, dir: dir)
    # production never reads .env
    assert_match "log_level (FACET_LOG_LEVEL) = warn  -- config/environments/production.rb", config({}, dir: dir)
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
      assert_match %r{href="https://cdn\.example\.com/app-\h{16}\.css"}, home
      css = get("/app.css", { "Host" => "127.0.0.1" })
      assert_equal "production", css["x-env-file"]
    end
    serve("FACET_ENV" => "staging") do
      assert_match(/\Astaging production\?=false .* staging\?=true log=error\z/, get("/env", { "Host" => "anything" }).body)
    end
  end
end
