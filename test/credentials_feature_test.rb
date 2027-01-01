# Encrypted credentials, end to end, in a scratch app: the file format
# shared with Rails (ActiveSupport::EncryptedFile: AES-128-GCM through
# MessageEncryptor, base64(encrypted)--base64(iv)--base64(auth tag), the
# contents a Marshal-serialized String), both ways; per-environment files
# and which one the app reads; a wrong key and a missing key, in the
# commands and in the app; files of earlier Rusp versions; the app API
# (Rusp.credentials and Rails.application.credentials: [:key], dig,
# methods, config.require_master_key); the .gitignore entries and the git
# diff driver.
#
# The fixtures in test/fixtures/rails_credentials/ were written by
# ActiveSupport 8.1.4 (railties' `credentials:edit` runs the same class)
# under throwaway keys, with:
#
#   cfg = ->(path, key) { ActiveSupport::EncryptedConfiguration.new(config_path: path, key_path: key,
#                                                                  env_key: "UNSET", raise_if_missing_key: true) }
#   File.write("config/master.key", ActiveSupport::EncryptedFile.generate_key)
#   cfg.("config/credentials.yml.enc", "config/master.key").change { |tmp| File.binwrite(tmp, MAIN) }
#   File.write("config/credentials/production.key", ActiveSupport::EncryptedFile.generate_key)
#   cfg.("config/credentials/production.yml.enc", "config/credentials/production.key").write(PRODUCTION)
#
# (`change` stores what the editor saved, read back as bytes: Marshal of
# a binary String; `write` of a fresh file stores a UTF-8 String, with its
# encoding as an instance variable: both forms are read.) Where
# ActiveSupport is installed, the test also has it read what Rusp writes
# and write files Rusp then reads and edits.
#
#   RUSP_TEST_PORT=12140 ruby test/credentials_feature_test.rb
Encoding.default_external = Encoding::UTF_8
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "net/http"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
FIXTURE = File.join(ROOT, "test/fixtures/rails_credentials")
WORK = Dir.mktmpdir("rusp-credentials")
APP = File.join(WORK, "vault")
PORT = (ENV["RUSP_TEST_PORT"] || "12140").to_i
Minitest.after_run { FileUtils.rm_rf(WORK) }

SPINEL = File.exist?(File.join(ROOT, "cli/config.rb")) ? File.read(File.join(ROOT, "cli/config.rb"))[/^SPINEL = "([^"]*)"/, 1].to_s : ""
READY = File.executable?(RUSP)
COMPILES = READY && File.executable?(SPINEL)
ACTIVE_SUPPORT = begin
  require "active_support"
  require "active_support/encrypted_configuration"
  true
rescue LoadError
  false
end

MAIN = <<~YAML
  # aws:
  #   access_key_id: 123
  secret_key_base: 3b1c0f6e2b9b2a0c4d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b0c9d8e7f6a5b4c3d2e1f0a9b8c7d6e5f4a3b2c1d0e9f8a7b6c5
  api_key: sk_test_rails_51
  greeting: "héllo, wörld"
  aws:
    access_key_id: AKIAFIXTURE
    secret_access_key: 'wJal/rXUtnFEMI+K7MDENG'
  stripe:
    keys:
      publishable: pk_test_deep
  pem: |
    -----BEGIN FIXTURE-----
    line two
    -----END FIXTURE-----
YAML
PRODUCTION = "api_key: sk_live_production\naws:\n  access_key_id: AKIAPRODUCTION\n"

# The commands never see these unless a test sets them. (RUSP_NESTED: no
# closing "done in" line on standard error, which the outputs compared here
# would carry; launcher_feature_test tests that line.)
CLEAN_ENV = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_MASTER_KEY" => nil, "RAILS_MASTER_KEY" => nil, "RUSP_MASTER_KEY_FILE" => nil,
              "RUSP_ENV" => nil, "VISUAL" => nil, "EDITOR" => nil, "RUSP_NESTED" => "1" }.freeze

def rusp(*args, env: {}, dir: APP)
  out, st = Open3.capture2e(CLEAN_ENV.merge(env), RUSP, *args, chdir: dir)
  [out, st]
end

def rusp!(*args, env: {}, dir: APP)
  out, st = rusp(*args, env: env, dir: dir)
  raise "rusp #{args.join(" ")} failed:\n#{out}" unless st.success?
  out
end

# An editor that replaces the file with `text`.
def editor(text)
  path = File.join(WORK, "editor-#{rand(1 << 30)}.sh")
  File.write(path, "#!/bin/sh\ncat > \"$1\" <<'RUSP_EOF'\n#{text}RUSP_EOF\n")
  File.chmod(0o755, path)
  path
end

def as_config(content, key)
  ActiveSupport::EncryptedConfiguration.new(config_path: content, key_path: key, env_key: "RUSP_TEST_UNSET_KEY", raise_if_missing_key: true)
end

def install_fixture(dir)
  FileUtils.rm_rf(File.join(dir, "config/credentials"))
  FileUtils.cp_r(File.join(FIXTURE, "config/."), File.join(dir, "config"))
end

if READY
  out, st = Open3.capture2e(CLEAN_ENV.to_h, RUSP, "new", "vault", chdir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
end

class CredentialsTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "bin/rusp missing (SPINEL=... cli/build.sh)" unless READY
  end

  def path(rel)
    File.join(APP, rel)
  end

  def key_of(rel)
    File.read(path(rel)).strip
  end

  def test_a_a_new_app_writes_the_shared_format
    key = key_of("config/master.key")
    assert_match(/\A[0-9a-f]{32}\z/, key, "a 128-bit key, 32 hex characters")
    assert_match(/\A[A-Za-z0-9+\/=]+--[A-Za-z0-9+\/=]{16}--[A-Za-z0-9+\/=]{24}\z/, File.read(path("config/credentials.yml.enc")).strip,
                 "base64(encrypted)--base64(12-byte iv)--base64(16-byte tag)")
    assert_match(/^secret_key_base: [0-9a-f]{128}$/, rusp!("credentials:show"))
    assert_match "/config/master.key", File.read(path(".gitignore"))
    if ACTIVE_SUPPORT
      assert_match(/\A[0-9a-f]{128}\z/, as_config(path("config/credentials.yml.enc"), path("config/master.key")).secret_key_base)
    end
  end

  def test_b_files_written_elsewhere_open_as_they_are
    install_fixture(APP)
    assert_equal MAIN, rusp!("credentials:show")
    assert_equal PRODUCTION, rusp!("credentials:show", "-e", "production")
    assert_equal PRODUCTION, rusp!("credentials:show", "--environment=prod"), "a short name expands, as -e prod does"
    assert_equal PRODUCTION, rusp!("credentials:show", env: { "RUSP_ENV" => "production" })
    assert_equal MAIN, rusp!("credentials:show", "-e", "staging"), "an environment without its own file reads the main one"
    assert_equal "AKIAFIXTURE\n", rusp!("credentials:fetch", "aws.access_key_id")
    assert_equal "pk_test_deep\n", rusp!("credentials:fetch", "stripe.keys.publishable")
    assert_equal "{\"access_key_id\" => \"AKIAFIXTURE\", \"secret_access_key\" => \"wJal/rXUtnFEMI+K7MDENG\"}\n", rusp!("credentials:fetch", "aws"),
                 "a mapping prints as the loaded Hash does"
    assert_equal "AKIAPRODUCTION\n", rusp!("credentials:fetch", "aws.access_key_id", "-e", "production")
    assert_equal "-----BEGIN FIXTURE-----\nline two\n-----END FIXTURE-----\n", rusp!("credentials:fetch", "pem")
    out, st = rusp("credentials:fetch", "aws.nope")
    refute st.success?
    assert_match "Invalid or missing credential path: aws.nope", out
    assert_includes rusp!("credentials:keys").lines.map(&:strip), "stripe.keys.publishable"
    # the key from the variables, which win over any key file
    key = key_of("config/master.key")
    FileUtils.mv(path("config/master.key"), File.join(WORK, "master.key.away"))
    assert_equal MAIN, rusp!("credentials:show", env: { "RAILS_MASTER_KEY" => key })
    assert_equal MAIN, rusp!("credentials:show", env: { "RUSP_MASTER_KEY" => key, "RAILS_MASTER_KEY" => "0" * 32 })
  ensure
    FileUtils.mv(File.join(WORK, "master.key.away"), path("config/master.key")) if File.exist?(File.join(WORK, "master.key.away"))
  end

  def test_c_a_wrong_key
    wrong = "f" * 32
    out, st = rusp("credentials:show", env: { "RAILS_MASTER_KEY" => wrong })
    refute st.success?
    assert_equal "rusp: Couldn't decrypt config/credentials.yml.enc. Perhaps you passed the wrong key?\n", out
    out, st = rusp("credentials:edit", env: { "RUSP_MASTER_KEY" => wrong, "EDITOR" => "true" })
    refute st.success?
    assert_match "Couldn't decrypt config/credentials.yml.enc. Perhaps you passed the wrong key?", out
    out, st = rusp("credentials:show", "-e", "production", env: { "RUSP_MASTER_KEY" => key_of("config/master.key") })
    refute st.success?, "the variable wins over config/credentials/production.key"
    assert_match "Couldn't decrypt config/credentials/production.yml.enc", out
    out, st = rusp("credentials:show", env: { "RUSP_MASTER_KEY" => "abc" })
    refute st.success?
    assert_match "Encryption key must be exactly 32 characters.", out
    refute_match wrong, out
  end

  def test_d_a_missing_key
    FileUtils.mv(path("config/master.key"), File.join(WORK, "master.key.away"))
    out, st = rusp("credentials:show")
    refute st.success?
    assert_equal "rusp: Missing 'config/master.key' to decrypt credentials. See `rusp credentials:help`.\n", out
    out, st = rusp("credentials:edit", env: { "EDITOR" => "true" })
    refute st.success?
    assert_match "Missing encryption key to decrypt file with. Ask your team for your master key and write it to " \
                 "config/master.key or put it in the ENV['RAILS_MASTER_KEY']", out
    refute File.exist?(path("config/master.key")), "no new key over a file it cannot open"
    out, st = rusp("credentials:show", "-e", "production")
    assert st.success?, "production has its own key: #{out}"
  ensure
    FileUtils.mv(File.join(WORK, "master.key.away"), path("config/master.key")) if File.exist?(File.join(WORK, "master.key.away"))
  end

  def test_e_rusp_edits_what_the_other_side_reads
    skip "ActiveSupport is not installed" unless ACTIVE_SUPPORT
    out = rusp!("credentials:edit", env: { "EDITOR" => editor("api_key: from_rusp\nnested:\n  deep: \"v é\"\n") })
    assert_match "Editing config/credentials.yml.enc...", out
    assert_match "File encrypted and saved.", out
    c = as_config(path("config/credentials.yml.enc"), path("config/master.key"))
    assert_equal({ api_key: "from_rusp", nested: { deep: "v é" } }, c.config)
    # -e staging: its own file and key, created, and the key kept out of git
    out = rusp!("credentials:edit", "-e", "staging", env: { "VISUAL" => editor("token: st4g\n"), "EDITOR" => "false" })
    assert_match "Adding config/credentials/staging.key to store the encryption key.", out
    assert_match "Adding config/credentials/staging.yml.enc to store encrypted credentials.", out
    assert_match "Ignoring /config/credentials/*.key so it won't end up in Git history", out
    key = key_of("config/credentials/staging.key")
    assert_match(/\A[0-9a-f]{32}\z/, key)
    refute_match key, out, "the key is never printed"
    assert_equal 0o600, File.stat(path("config/credentials/staging.key")).mode & 0o777
    assert_match "\n# Ignore key files for decrypting credentials and more.\n/config/credentials/*.key\n", File.read(path(".gitignore"))
    assert_equal "st4g", as_config(path("config/credentials/staging.yml.enc"), path("config/credentials/staging.key")).token
    # the editor's temporary file is gone
    assert_empty Dir.glob(path("tmp/*credentials*.yml")) + Dir.glob(path("tmp/*staging.yml"))
  end

  def test_f_the_other_side_edits_what_rusp_reads
    skip "ActiveSupport is not installed" unless ACTIVE_SUPPORT
    c = as_config(path("config/credentials.yml.enc"), path("config/master.key"))
    c.change { |tmp| File.binwrite(tmp, "api_key: from_elsewhere\nlist:\n  - one\n  - two\n") }
    assert_equal "api_key: from_elsewhere\nlist:\n  - one\n  - two\n", rusp!("credentials:show")
    assert_equal "two\n", rusp!("credentials:fetch", "list.1")
    c.write("fresh: ünïcode\n") # a UTF-8 String, as a new file is written
    assert_equal "fresh: ünïcode\n", rusp!("credentials:show")
    # and back once more: Rusp's edit of that file opens there
    rusp!("credentials:edit", env: { "EDITOR" => editor("fresh: again\n") })
    assert_equal "again", as_config(path("config/credentials.yml.enc"), path("config/master.key")).fresh
  end

  def test_g_files_of_earlier_rusp_versions
    dir = File.join(WORK, "old")
    FileUtils.mkdir_p(File.join(dir, "config"))
    # AES-256-GCM under a 64-character key, the plain text unserialized
    File.write(File.join(dir, "config/master.key"), "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff\n")
    File.write(File.join(dir, "config/credentials.yml.enc"),
               "cWgypXrMgsi3J8S0MgsZpc6GkZTKd0GmKsXnufozHPecFH9PfcNXSSXmB6t790IW--xKLfEQHdmhVjXrP7--hscwL8cs2FpDojae/eDXpg==\n")
    plain = "api_key: sk_live_123\naws:\n  access_key_id: AKIA\n"
    assert_equal plain, rusp!("credentials:show", dir: dir)
    out, st = rusp("credentials:edit", dir: dir, env: { "RUSP_MASTER_KEY" => File.read(File.join(dir, "config/master.key")).strip, "EDITOR" => "true" })
    refute st.success?, "a 64-character key in the variable: no new key behind its back"
    assert_match "unset RUSP_MASTER_KEY", out
    out = rusp!("credentials:edit", dir: dir, env: { "EDITOR" => "true" })
    assert_match "a new key", out
    assert_equal 0o600, File.stat(File.join(dir, "config/master.key")).mode & 0o777
    key = File.read(File.join(dir, "config/master.key")).strip
    assert_match(/\A[0-9a-f]{32}\z/, key)
    refute_match key, out
    assert_equal plain, rusp!("credentials:show", dir: dir)
    if ACTIVE_SUPPORT
      assert_equal "AKIA", as_config(File.join(dir, "config/credentials.yml.enc"), File.join(dir, "config/master.key")).aws[:access_key_id]
    end
  end

  def test_h_editors_and_invalid_yaml
    out = rusp!("credentials:edit")
    assert_match "No $VISUAL or $EDITOR to open file in. Assign one like this:", out
    assert_match "VISUAL=\"code --wait\" rusp credentials:edit", out
    before = File.read(path("config/credentials.yml.enc"))
    out, st = rusp("credentials:edit", env: { "EDITOR" => "false" })
    refute st.success?
    assert_match "Aborted changing file: nothing saved.", out
    assert_equal before, File.read(path("config/credentials.yml.enc"))
    assert_empty Dir.glob(path("tmp/*-credentials.yml")), "the decrypted copy is removed when the editor fails"
    # TERM while the editor runs: nothing saved, the copy removed; the copy was private from the start
    mode = File.join(WORK, "copy-mode")
    term = File.join(WORK, "term-editor.sh")
    File.write(term, "#!/bin/sh\nruby -e 'print File.stat(ARGV[0]).mode & 0777' \"$1\" > #{mode}\n" \
                     "kill -TERM $PPID\nsleep 1\nprintf 'x: 1\\n' > \"$1\"\n")
    File.chmod(0o755, term)
    out, st = rusp("credentials:edit", env: { "EDITOR" => term })
    refute st.success?
    assert_match "Aborted changing file: nothing saved. (SIGTERM)", out
    assert_equal "384", File.read(mode), "mode 600 from its creation" # 0o600
    assert_equal before, File.read(path("config/credentials.yml.enc"))
    assert_empty Dir.glob(path("tmp/*-credentials.yml"))
    # $VISUAL wins, its words split as a shell does
    out = rusp!("credentials:edit", env: { "VISUAL" => "sh '#{editor("bad yaml here\n")}'", "EDITOR" => "false" })
    assert_match "File encrypted and saved.", out
    assert_match "WARNING: Invalid YAML in 'config/credentials.yml.enc'.", out
    assert_match "Your application will not be able to load 'config/credentials.yml.enc' until the error has been fixed.", out
    assert_equal "bad yaml here\n", rusp!("credentials:show")
  end

  def test_i_git_diff_of_credentials
    system("git", "init", "-q", APP, out: File::NULL, err: File::NULL)
    out = rusp!("credentials:diff", "--enroll")
    assert_match "Enrolled project in credentials file diffing!", out
    attrs = File.read(path(".gitattributes"))
    assert_match "config/credentials/*.yml.enc diff=rails_credentials\nconfig/credentials.yml.enc diff=rails_credentials\n", attrs
    assert_match "already enrolled", rusp!("credentials:diff", "--enroll")
    out = rusp!("credentials:edit", env: { "EDITOR" => editor("api_key: diffed\n") })
    assert_match "Configured Git diff driver for credentials.", out
    conf, = Open3.capture2("git", "config", "--get", "diff.rails_credentials.textconv", chdir: APP)
    assert_equal "bin/rusp credentials:diff\n", conf
    assert_equal "api_key: diffed\n", rusp!("credentials:diff", "config/credentials.yml.enc")
    raw = File.read(path("config/credentials.yml.enc"))
    assert_equal raw, rusp!("credentials:diff", "config/credentials.yml.enc", env: { "RUSP_MASTER_KEY" => "e" * 32 }),
                 "what cannot be decrypted is shown as it is"
    assert_match "Disenrolled project from credentials file diffing!", rusp!("credentials:diff", "--disenroll")
    refute File.exist?(path(".gitattributes"))
    assert_match "not enrolled", rusp!("credentials:diff", "--disenroll")
  end

  # The app (one build, served on PORT): which file each environment
  # reads, the API, no key, a wrong key, config.require_master_key.
  def serve(env)
    log = File.join(WORK, "server.log")
    pid = Process.spawn(CLEAN_ENV.merge("PORT" => PORT.to_s, "RUSP_WORKERS" => "0", "SECRET_KEY_BASE" => "k" * 64).merge(env),
                        path("bin/vault"), chdir: APP, out: log, err: [:child, :out])
    up = false
    240.times do
      up = (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
      break if up || Process.waitpid(pid, Process::WNOHANG)
      sleep 0.25
    end
    return [nil, nil, File.read(log)] unless up
    probe = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/probe")).body.to_s
    plain = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/probe/plain")).body.to_s
    typed = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/probe/typed")).body.to_s
    [probe, plain, File.read(log), typed]
  ensure
    begin
      Process.kill("TERM", pid)
      Process.wait(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
  end

  def test_j_the_app_api
    skip "Spinel missing (SPINEL=... cli/build.sh)" unless COMPILES
    install_fixture(APP)
    # typed values, in an environment of their own
    rusp!("credentials:edit", "-e", "staging", env: { "EDITOR" => editor("port: 5432\nratio: 0.25\nflag: false\nmode: :fast\n" \
                                                                         "hosts:\n  - a.example\n  - name: b\ndb:\n  pool: 5\n") })
    File.write(path("app/models/vault_probe.rb"), <<~RUBY)
      class VaultProbe
        def self.report
          c = Rails.application.credentials
          [c[:api_key].to_s, c.dig(:aws, :access_key_id).to_s, c.aws.access_key_id.to_s, c.aws[:access_key_id].to_s,
           c.api_key!, c.key?(:aws).to_s, c.nope?.to_s, Rusp.credentials.dig(:stripe, :keys, :publishable).to_s,
           c.stripe.section(:keys)[:publishable].to_s, c.greeting.to_s, c.fetch(:nope, "dflt")].join("|")
        end

        def self.typed
          c = Rusp.credentials
          [(c[:port] + 1).to_s, (c.port.to_i * 2).to_s, c[:ratio].to_s, c.flag.to_s, c[:flag].inspect, c[:mode].inspect,
           c[:hosts][1][:name].to_s, c.dig(:hosts, 0).to_s, c[:db][:pool].to_s, c.keys.include?(:db).to_s,
           c[:db].to_h[:pool].to_s, c[:hosts].size.to_s].join("|")
        end
      end
    RUBY
    File.write(path("app/controllers/probe_controller.rb"), <<~RUBY)
      class ProbeController < ApplicationController
        def show
          render plain: VaultProbe.report
        end

        def plain
          render plain: Rusp.credentials[:api_key].inspect
        end

        def typed
          render plain: VaultProbe.typed
        end
      end
    RUBY
    # (rusp new writes no PagesController: development's welcome page stands at / until the app has a root)
    File.write(path("app/controllers/pages_controller.rb"), "class PagesController < ApplicationController\n  def home\n    render plain: \"vault\"\n  end\nend\n")
    File.write(path("config/routes.rb"), "Rusp.routes do\n  root \"pages#home\"\n  get \"/probe\", to: \"probe#show\"\n  get \"/probe/plain\", to: \"probe#plain\"\n  get \"/probe/typed\", to: \"probe#typed\"\nend\n")
    FileUtils.mkdir_p(path("config/environments"))
    File.write(path("config/environments/production.rb"), "Rusp.configure do |config|\n  config.require_master_key = true\nend\n")
    rusp!("build")
    probe, plain, log = serve("RUSP_ENV" => "development")
    assert_equal "sk_test_rails_51|AKIAFIXTURE|AKIAFIXTURE|AKIAFIXTURE|sk_test_rails_51|true|false|pk_test_deep|pk_test_deep|héllo, wörld|dflt",
                 probe.to_s.dup.force_encoding("UTF-8"), log # (nil when the server did not come up: log says why)
    assert_equal "\"sk_test_rails_51\"", plain
    probe, plain, log = serve("RUSP_ENV" => "production")
    assert_equal "sk_live_production|AKIAPRODUCTION|AKIAPRODUCTION|AKIAPRODUCTION|sk_live_production|true|false||||dflt", probe, log
    assert_equal "\"sk_live_production\"", plain, "production reads config/credentials/production.yml.enc and only it"
    _, _, log, typed = serve("RUSP_ENV" => "staging")
    assert_equal "5433|10864|0.25|false|false|:fast|b|a.example|5|true|5|2", typed, log
    # no key: no credentials, until config.require_master_key; a wrong key is refused
    FileUtils.mv(path("config/master.key"), File.join(WORK, "master.key.away"))
    _, plain, log = serve("RUSP_ENV" => "development")
    assert_equal "nil", plain, log
    _, plain, log = serve("RUSP_ENV" => "development", "RAILS_MASTER_KEY" => "d" * 32)
    assert_match "Couldn't decrypt config/credentials.yml.enc. Perhaps you passed the wrong key?", plain.to_s + log
    prod_key = key_of("config/credentials/production.key")
    FileUtils.mv(path("config/credentials/production.key"), File.join(WORK, "production.key.away"))
    probe, _, log = serve("RUSP_ENV" => "production")
    assert_nil probe, "no boot without the key"
    assert_match "Missing encryption key to decrypt file with.", log
    probe, plain, log = serve("RUSP_ENV" => "production", "RAILS_MASTER_KEY" => prod_key)
    assert_equal "\"sk_live_production\"", plain, log
    refute_match prod_key, log
  ensure
    FileUtils.mv(File.join(WORK, "master.key.away"), path("config/master.key")) if File.exist?(File.join(WORK, "master.key.away"))
    FileUtils.mv(File.join(WORK, "production.key.away"), path("config/credentials/production.key")) if File.exist?(File.join(WORK, "production.key.away"))
  end
end
