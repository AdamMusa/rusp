# `rusp convert APP NEW_APP` (cli/convert.rb) on the app of
# test/fixtures/rails_app: a model, a controller and its views, a migration
# tagged [8.0], an initializer, the settings files and scripts an existing
# app has, and a Gemfile with built-in gems (rails, puma, sqlite3, bcrypt...),
# a gem Spinel compiles (shouty, with its dependency tinydep), a C extension
# (fastparse) and a gem Rusp replaces under its own API (devise); an import
# map with a package vendored as a folder (vendor/javascript/highlight.js/). The fixture
# gems come from a scratch RubyGems directory (RUSP_GEM_PATH).
#
# Checks: the source app is untouched; the new app has the app's files and
# not the ones Rusp does not read; the mechanical rewrites; the Gemfile;
# CONVERSION.md; and that the result builds (the converter's own check) and
# its binary serves the pages.
#
#   RUSP_TEST_PORT=10340 ruby test/convert_feature_test.rb
require "minitest/autorun"
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"
require "digest"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "10340").to_i
WORK = Dir.mktmpdir("rusp-convert")
SRC = File.join(WORK, "notebook-rails")
DEST = File.join(WORK, "notebook")
GEMS = File.join(WORK, "gempath")
Minitest.after_run { FileUtils.rm_rf(WORK) }

SPINEL = File.exist?(File.join(ROOT, "cli/config.rb")) ? File.read(File.join(ROOT, "cli/config.rb"))[/^SPINEL = "([^"]*)"/, 1].to_s : ""
READY = File.executable?(RUSP) && File.executable?(SPINEL)

# Every file of a tree with its digest.
def tree_digest(dir)
  Dir.glob("**/*", File::FNM_DOTMATCH, base: dir).sort.reject { |f| File.directory?(File.join(dir, f)) }
     .map { |f| "#{f} #{Digest::SHA256.file(File.join(dir, f)).hexdigest}" }
end

ENVS = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_GEM_PATH" => GEMS }.freeze

if READY
  # the app, plus the run-time files an app has (not checked in)
  FileUtils.cp_r(File.join(ROOT, "test/fixtures/rails_app"), SRC)
  FileUtils.mkdir_p(File.join(SRC, "tmp/cache"))
  File.write(File.join(SRC, "tmp/cache/x"), "cache")
  FileUtils.mkdir_p(File.join(SRC, "storage"))
  File.write(File.join(SRC, "storage/development.sqlite3"), "data")
  FileUtils.mkdir_p(File.join(SRC, "node_modules/left-pad"))
  File.write(File.join(SRC, "node_modules/left-pad/index.js"), "module.exports = 1\n")
  # credentials as `bin/rails credentials:edit` writes them (and their keys, not checked in)
  FileUtils.cp_r(File.join(ROOT, "test/fixtures/rails_credentials/config/."), File.join(SRC, "config"))
  File.chmod(0o755, File.join(SRC, "bin/rails"), File.join(SRC, "bin/setup"), File.join(SRC, "bin/dev"))
  # the gems, laid out as a RubyGems directory
  %w[shouty-1.2.0 tinydep-0.3.0 fastparse-0.1.0].each do |g|
    FileUtils.mkdir_p(File.join(GEMS, "gems"))
    FileUtils.mkdir_p(File.join(GEMS, "specifications"))
    FileUtils.cp_r(File.join(ROOT, "test/fixtures/gems", g), File.join(GEMS, "gems", g))
    spec = Dir.glob(File.join(GEMS, "gems", g, "*.gemspec")).first
    FileUtils.cp(spec, File.join(GEMS, "specifications", "#{g}.gemspec"))
  end
  BEFORE = tree_digest(SRC)
  OUT, STATUS = Open3.capture2e(ENVS, RUSP, "convert", SRC, DEST, chdir: WORK)
  REPORT = File.exist?(File.join(DEST, "CONVERSION.md")) ? File.read(File.join(DEST, "CONVERSION.md")) : ""
end

class ConvertTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "bin/rusp or Spinel missing (SPINEL=... cli/build.sh)" unless READY
  end

  def read(rel)
    File.read(File.join(DEST, rel))
  end

  def test_a_the_source_app_is_untouched
    assert STATUS.success?, OUT
    assert_equal BEFORE, tree_digest(SRC)
  end

  def test_b_the_layout
    # the app's own code and data
    %w[app/models/note.rb app/controllers/notes_controller.rb app/views/notes/index.html.erb app/views/notes/new.html.erb
       app/views/layouts/application.html.erb app/assets/stylesheets/application.css db/migrate/20250101000000_create_notes.rb
       db/seeds.rb lib/tasks/notes.rake lib/notebook/version.rb test/models/note_test.rb test/fixtures/notes.yml public/404.html
       config/routes.rb config/initializers/greeting.rb config/locales/en.yml README.md config/importmap.rb
       app/javascript/application.js vendor/javascript/highlight.js/core.js vendor/javascript/highlight.js/languages/ruby.js].each do |f|
      assert File.exist?(File.join(DEST, f)), "#{f} is copied"
    end
    # what `rusp new` writes, which the app had no version of
    %w[bin/rusp Dockerfile].each { |f| assert File.exist?(File.join(DEST, f)), "#{f} from rusp new" }
    assert File.executable?(File.join(DEST, "bin/rusp"))
    # what Rusp does not read
    %w[config.ru Rakefile Procfile Gemfile.lock .ruby-version .rubocop.yml bin/rails config/boot.rb config/environment.rb
       config/puma.rb config/initializers/filter_parameter_logging.rb config/initializers/inflections.rb
       app/views/notes/index.json.jbuilder app/views/pwa/manifest.json.erb node_modules/left-pad/index.js
       tmp/cache/x storage/development.sqlite3 log/development.log].each do |f|
      refute File.exist?(File.join(DEST, f)), "#{f} is left out"
    end
    # the credentials and their keys, as they are: Rusp reads that format
    %w[config/credentials.yml.enc config/master.key config/credentials/production.yml.enc config/credentials/production.key].each do |f|
      assert_equal File.binread(File.join(SRC, f)), File.binread(File.join(DEST, f)), "#{f} is copied as it is"
    end
    assert_equal 0o600, File.stat(File.join(DEST, "config/credentials/production.key")).mode & 0o777
    assert_match "/config/credentials/*.key", read(".gitignore")
    out, st = Open3.capture2e(ENVS.merge("RUSP_MASTER_KEY" => nil, "RAILS_MASTER_KEY" => nil, "RUSP_ENV" => nil), RUSP, "credentials:show", chdir: DEST)
    assert st.success?, out
    assert_match "api_key: sk_test_rails_51", out
    out, = Open3.capture2e(ENVS.merge("RUSP_MASTER_KEY" => nil, "RAILS_MASTER_KEY" => nil), RUSP, "credentials:fetch", "aws.access_key_id", "-e", "production", chdir: DEST)
    assert_equal "AKIAPRODUCTION\n", out
    refute Dir.exist?(File.join(DEST, "app/views/pwa")), "no empty folder"
    refute Dir.exist?(File.join(DEST, "node_modules"))
  end

  def test_c_the_rewrites
    mig = read("db/migrate/20250101000000_create_notes.rb")
    assert_match "class CreateNotes < ActiveRecord::Migration\n", mig
    refute_match "[8.0]", mig
    app = read("config/application.rb")
    assert_match "class Application < Rusp::Application", app
    assert_match "module Notebook", app
    assert_match "config.time_zone = \"UTC\"", app
    refute_match "require", app
    refute_match "Bundler", app
    refute_match "load_defaults", app
    refute_match "autoload_lib", app
    dev = read("config/environments/development.rb")
    assert_match "Rusp.configure do |config|", dev
    refute_match "enable_reloading", dev
    refute_match "caching-dev.txt", dev
    prod = read("config/environments/production.rb")
    refute_match "after_initialize", prod, "a block setting goes whole, its if/end included"
    refute_match "Note.create!", prod
    refute_match ".tap", prod, "a setting whose value goes on with .method lines goes whole"
    %w[config/application.rb config/environments/development.rb config/environments/test.rb config/environments/production.rb
       config/initializers/greeting.rb config/routes.rb].each do |f|
      out, st = Open3.capture2e("ruby", "-c", File.join(DEST, f))
      assert st.success?, "#{f}: #{out}"
    end
    init = read("config/initializers/greeting.rb")
    assert_match "NOTEBOOK_GREETING = \"Notes, converted (v\#{Notebook::VERSION})\"", init
    assert_match "require \"notebook/version\"", init
    refute_match "filter_parameters", init
    assert_match "# rusp: GET /up is built in", read("config/routes.rb")
    helper = read("test/test_helper.rb")
    refute_match "config/environment", helper
    refute_match "rails/test_help", helper
    assert_match "fixtures :all", helper
    # Rusp's own scripts replace the stock ones; the README's commands name rusp
    refute_match "bin/rails", read("bin/setup")
    assert_match "bin/rusp", read("bin/setup")
    readme = read("README.md")
    assert_match "bin/rusp db:migrate", readme
    assert_match "bin/rusp server", readme
    refute_match "bin/rails", readme
    db = read("config/database.yml")
    refute_match "cache_migrate", db
    assert_match "storage/production.sqlite3", db
  end

  def test_d_the_gemfile
    g = read("Gemfile")
    %w[rails propshaft sqlite3 puma bcrypt bootsnap debug rubocop-rails-omakase].each do |name|
      refute_match(/^\s*gem "#{name}"/, g, "#{name} is built in: removed")
    end
    assert_match(/^gem "shouty", "~> 1.2"$/, g)
    assert_match(/^gem "rusp_sqlite"$/, g, "the SQLite driver gem becomes Rusp's adapter gem")
    assert_match(/^# rusp: a C extension: .*\n# gem "fastparse"/, g)
    assert_match(/^# rusp: .*rusp generate authentication\n# gem "devise"/, g)
    refute_match(/^ruby /, g)
    refute_match(/^group/, g, "a group left with no gem goes")
  end

  def test_e_the_report
    assert_match "| Files rewritten |", REPORT
    { "config.ru" => "the binary is the server", "Rakefile" => "rusp task NAME", "config/puma.rb" => "the binary is the server",
      "app/views/notes/index.json.jbuilder" => "Jbuilder", "node_modules/" => "import maps", "tmp/" => "scratch",
      "config/initializers/filter_parameter_logging.rb" => "no parameter filter setting" }.each do |path, why|
      assert_match(/^\| #{Regexp.escape(path)} \| .*#{Regexp.escape(why)}/, REPORT, path)
    end
    assert_match "| config/application.rb:12 | `config.load_defaults` |", REPORT
    assert_match(/\| `puma` \| the HTTP server is Rusp's own/, REPORT)
    assert_match(/\| `sqlite3` \| gem "rusp_sqlite": Rusp's adapter/, REPORT)
    assert_match(/\| `fastparse` \| a C extension/, REPORT)
    assert_match "* `shouty`: Spinel compiles it", REPORT
    assert_match(/\| db\/migrate\/20250101000000_create_notes\.rb \| ActiveRecord::Migration\[x\.y\] -> ActiveRecord::Migration \|/, REPORT)
    assert_match "| `rusp build` | builds |", REPORT
    refute_match(/^\| config\/(credentials|master\.key)/, REPORT[/## Left out.*?(?=\n## |\z)/m].to_s, "the credentials are not left out")
    refute_match(/^\| config\/(credentials|master\.key)/, REPORT[/## Rusp's own file kept.*?(?=\n## |\z)/m].to_s)
    assert_match "cd #{DEST}", REPORT
    assert_match(/\d+ files converted automatically/, OUT)
    assert_match "rusp build: builds", OUT
  end

  def test_f_it_builds_and_serves
    bin = File.join(DEST, "bin/notebook")
    assert File.executable?(bin), OUT
    env = { "PORT" => PORT.to_s, "RUSP_WORKERS" => "0", "SECRET_KEY_BASE" => "k" * 64, "RUSP_ENV" => nil }
    out, st = Open3.capture2e(env, bin, "db:migrate", chdir: DEST)
    assert st.success?, out
    out, st = Open3.capture2e(env, bin, "db:seed", chdir: DEST)
    assert st.success?, out
    pid = Process.spawn(env, bin, chdir: DEST, out: File.join(WORK, "server.log"), err: [:child, :out])
    begin
      ok = false
      60.times do
        ok = (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
        break if ok
        sleep 0.25
      end
      assert ok, File.read(File.join(WORK, "server.log"))
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/"))
      assert_equal "200", res.code, File.read(File.join(WORK, "server.log"))
      assert_match "<h1>Notes</h1>", res.body
      assert_match "Notes, converted (v1.4.2)", res.body # the initializer ran, and required lib/notebook/version.rb
      assert_match "Welcome", res.body          # the seed
      # a package vendored as a folder named like a file, pinned into and with pin_all_from
      core = res.body[%r{"highlight\.js":"(/assets/highlight\.js/core-\h+\.js)"}, 1]
      assert core, res.body
      assert_match %r{"languages/ruby":"/assets/highlight\.js/languages/ruby-\h+\.js"}, res.body
      js = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}#{core}"))
      assert_equal "200", js.code
      assert_match "registerLanguage", js.body
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/notes/1"))
      assert_equal "200", res.code, File.read(File.join(WORK, "server.log"))
      assert_match "WELCOME!", res.body         # the shouty gem, compiled in
      assert_match "Words: 3", res.body         # Set and StringIO with no require, as the app had them
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/notes/new"))
      assert_equal "200", res.code, File.read(File.join(WORK, "server.log"))
      assert_match "name=\"note[title]\"", res.body
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end
end
