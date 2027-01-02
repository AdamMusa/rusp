# `rusp convert APP NEW_APP` (cli/convert.rb) on the app of
# test/fixtures/rails_app: a model, a controller and its views, a migration
# tagged [8.0], an initializer, the settings files and scripts an existing
# app has, and a Gemfile with built-in gems (rails, puma, sqlite3, bcrypt...),
# a gem Spinel compiles (shouty, with its dependency tinydep), a C extension
# (fastparse) and a gem Rusp replaces under its own API (devise); an import
# map with a package vendored as a folder (vendor/javascript/highlight.js/);
# two packs (packs/blog, packs/shop: a model, a controller, a view, routes
# and migrations each; a test and a concern overriding default_render with
# view_assigns and view_context in blog, plain code in shop/app/services)
# added by config/application.rb's config.paths loop, and a flat code
# folder (extras/) in config.autoload_paths. rusp build reads those Rails
# settings itself, so convert leaves them as written. The fixture
# gems come from a scratch RubyGems directory (RUSP_GEM_PATH).
#
# A second fixture, test/fixtures/rails_inertia_app, is an Inertia + React
# app built with Vite (config/vite.json, vite.config.ts, package.json), with
# a Rails-style CSP initializer, i18n settings with a locale glob outside
# config/, and Stimulus pins of the import map.
#
# Checks: the source app is untouched; the new app has the app's files and
# not the ones Rusp does not read; the mechanical rewrites; the Gemfile;
# CONVERSION.md; and that the result builds (the converter's own check) and
# its binary serves the pages.
#
#   RUSP_TEST_PORT=10340 ruby test/convert_feature_test.rb
require "minitest/autorun"
require "net/http"
require "json"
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
  # an Inertia + Vite app (test/fixtures/rails_inertia_app), converted without the build check
  ISRC = File.join(WORK, "pages-rails")
  IDEST = File.join(WORK, "pages")
  FileUtils.cp_r(File.join(ROOT, "test/fixtures/rails_inertia_app"), ISRC)
  IOUT, ISTATUS = Open3.capture2e(ENVS, RUSP, "convert", ISRC, IDEST, "--no-check", "--verbose", chdir: WORK)
  IREPORT = File.exist?(File.join(IDEST, "CONVERSION.md")) ? File.read(File.join(IDEST, "CONVERSION.md")) : ""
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
       app/javascript/application.js vendor/javascript/highlight.js/core.js vendor/javascript/highlight.js/languages/ruby.js
       packs/blog/app/models/post.rb packs/blog/app/controllers/posts_controller.rb packs/blog/app/views/posts/index.html.erb
       packs/blog/config/routes.rb packs/shop/app/models/item.rb packs/shop/app/controllers/shop/items_controller.rb
       packs/shop/app/views/shop/items/index.html.erb packs/shop/config/routes.rb packs/blog/db/migrate/20250102000000_create_posts.rb
       packs/shop/db/migrate/20250103000000_create_items.rb packs/blog/test/models/post_test.rb packs/shop/app/services/price_formatter.rb
       extras/item_badge.rb app/views/notes/index.json.jbuilder app/views/notes/_note.json.jbuilder].each do |f|
      assert File.exist?(File.join(DEST, f)), "#{f} is copied"
    end
    # what `rusp new` writes, which the app had no version of
    %w[bin/rusp Dockerfile].each { |f| assert File.exist?(File.join(DEST, f)), "#{f} from rusp new" }
    assert File.executable?(File.join(DEST, "bin/rusp"))
    # what Rusp does not read
    %w[config.ru Rakefile Procfile Gemfile.lock .ruby-version .rubocop.yml bin/rails config/boot.rb config/environment.rb
       config/puma.rb config/initializers/inflections.rb
       app/views/pwa/manifest.json.erb node_modules/left-pad/index.js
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
    out, = Open3.capture2(ENVS.merge("RUSP_MASTER_KEY" => nil, "RAILS_MASTER_KEY" => nil), RUSP, "credentials:fetch", "aws.access_key_id", "-e", "production", chdir: DEST) # (standard output: the value alone)
    assert_equal "AKIAPRODUCTION\n", out
    # Rusp creates its own attachment tables
    refute File.exist?(File.join(DEST, "db/migrate/20250104000002_create_active_storage_tables.active_storage.rb"))
    assert_match(/^\| db\/migrate\/20250104000002_create_active_storage_tables\.active_storage\.rb \| an Active Storage migration .*storage_blobs/, REPORT)
    # the app's own users: rusp new's sign-in is not added beside them
    assert_equal ["db/migrate/20250104000000_create_users.rb"], Dir.glob("db/migrate/*_create_users.rb", base: DEST)
    assert_equal ["db/migrate/20250104000001_create_sessions.rb"], Dir.glob("db/migrate/*_create_sessions.rb", base: DEST)
    assert_equal File.read(File.join(SRC, "app/models/user.rb")), read("app/models/user.rb")
    %w[app/controllers/registrations_controller.rb app/controllers/two_factor_controller.rb app/controllers/magic_links_controller.rb
       app/controllers/confirmations_controller.rb app/controllers/admin/application_controller.rb
       app/admin/user_admin.rb test/integration/authentication_test.rb].each do |f|
      refute File.exist?(File.join(DEST, f)), "#{f}: rusp new's sign-in, not the app's"
    end
    # bin/rails generate authentication's own files, as they are
    %w[app/controllers/concerns/authentication.rb app/controllers/sessions_controller.rb app/controllers/passwords_controller.rb
       app/models/current.rb app/mailers/passwords_mailer.rb test/test_helpers/session_test_helper.rb test/fixtures/users.yml].each do |f|
      assert_equal File.read(File.join(SRC, f)), read(f), "#{f}: the app's own"
    end
    assert_match "include Authentication", read("app/controllers/application_controller.rb")
    assert_match "Rusp::Admin.http_basic", read("config/admin.rb")
    assert_match "rusp new notebook --skip-auth", OUT.gsub(/\e\[[\d;]*m/, "")
    refute Dir.exist?(File.join(DEST, "app/views/pwa")), "no empty folder"
    refute Dir.exist?(File.join(DEST, "node_modules"))
  end

  def test_c_the_rewrites
    mig = read("db/migrate/20250101000000_create_notes.rb")
    assert_match "class CreateNotes < ActiveRecord::Migration[8.0]\n", mig # (the tag is kept: Rusp accepts it)
    app = read("config/application.rb")
    assert_match "class Application < Rusp::Application", app
    assert_match "module Notebook", app
    assert_match "config.time_zone = \"UTC\"", app
    refute_match(/^require /, app) # (the app's own require_relative stays)
    refute_match "Bundler", app
    refute_match "load_defaults", app
    assert_match "config.autoload_lib(ignore: %w[assets tasks middleware])", app, "rusp build compiles lib/ as Rails autoloads it"
    # Rack middleware stays as written: rusp build reads the registrations (cli/rack.rb)
    assert_match "require_relative \"../lib/middleware/notebook_stamp\"", app
    assert_match "config.middleware.use NotebookStamp", app
    assert_match "config.middleware.insert_before ActionDispatch::Static, Rack::Deflater,", app
    # the code paths stay as written: rusp build reads them
    assert_match "Dir[root.join(\"packs/*\")].select { |path| File.directory?(path) }.sort.each do |pack|", app
    assert_match "config.paths[\"app\"] << File.join(pack, \"app\")", app
    assert_match "config.paths[\"db/migrate\"] << File.join(pack, \"db/migrate\")", app
    assert_match "config.autoload_paths << Rails.root.join(\"extras\")", app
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
    assert_match "filter_parameters += [ :body ]", init, "a setting Rusp has (the request log filters it)"
    assert File.exist?(File.join(DEST, "config/initializers/filter_parameter_logging.rb")), "the filter list is kept"
    assert_match 'get "up" => "rusp/health#show", as: :rails_health_check', read("config/routes.rb")
    # Action Cable's endpoint, which Rails mounts itself (the app streams Turbo broadcasts)
    assert_match(/\ARails\.application\.routes\.draw do\n  cable "\/cable"/, read("config/routes.rb"))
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
    %w[rails propshaft sqlite3 puma bcrypt bootsnap debug rubocop-rails-omakase ostruct].each do |name|
      refute_match(/^\s*gem "#{name}"/, g, "#{name} is built in: removed")
    end
    assert_match(/^gem "shouty", "~> 1.2"$/, g)
    assert_match(/^gem "rusp_sqlite"$/, g, "the SQLite driver gem becomes Rusp's adapter gem")
    # a gem Rusp has the tool of, and one it cannot compile: dropped, not commented out
    refute_match(/gem "fastparse"/, g)
    refute_match(/gem "devise"/, g)
    refute_match(/# rusp:/, g)
    refute_match(/^ruby /, g)
    refute_match(/^group :development, :test/, g, "a group left with no gem goes")
    # the development gems, as rusp new writes them (the emptied development group went)
    assert_match(/^group :development do\n  gem "rusp_linter"\n  gem "rusp_console"\n  gem "rusp_lsp"\nend\n\z/, g)
    refute_match(/^\s*gem "web-console"/, g)
  end

  def test_e_the_report
    assert_match "| Files rewritten |", REPORT
    { "config.ru" => "the binary is the server", "Rakefile" => "rusp task NAME", "config/puma.rb" => "the binary is the server",
      "node_modules/" => "import maps", "tmp/" => "scratch" }.each do |path, why|
      assert_match(/^\| #{Regexp.escape(path)} \| .*#{Regexp.escape(why)}/, REPORT, path)
    end
    assert_match "| config/application.rb:14 | `config.load_defaults` |", REPORT
    assert_match(/\| `puma` \| the HTTP server is Rusp's own/, REPORT)
    assert_match(/\| `ostruct` \| OpenStruct is built into Spinel/, REPORT)
    assert_match(/\| `sqlite3` \| gem "rusp_sqlite": Rusp's adapter/, REPORT)
    assert_match(/\| `fastparse` \| a C extension.* \| not called in app\/, lib\/, config\/ or test\/ \|/, REPORT)
    assert_match(/Dropped for Rusp's built-in tools.*\n\n.*\n.*\n\| `devise` \| authentication is built in/, REPORT)
    assert_match("fastparse (the gems table says where the app used each)", REPORT[/## To check\n.*?(?=\n## )/m].to_s)
    assert_match "* `shouty`: Spinel compiles it", REPORT
    refute_match(/Migration\[x\.y\] ->/, REPORT)
    assert_match "| `rusp build` | builds |", REPORT
    # what works differently, or was not carried over
    check = REPORT[/## To check\n.*?(?=\n## )/m].to_s
    refute_match "Jbuilder", check, "compiled by rusp build: copied"
    assert_match "storage/ (the SQLite databases and uploads) is not copied", check
    assert_match "Active Storage", check.sub("active_storage_*", "Active Storage") # (the attachment tables)
    assert_match(/^  To check \(\d+\):\n    - storage\/ \(the SQLite databases and uploads\) is not copied/, OUT.gsub(/\e\[[\d;]*m/, ""))
    refute_match(/^\| config\/(credentials|master\.key)/, REPORT[/## Left out.*?(?=\n## |\z)/m].to_s, "the credentials are not left out")
    refute_match(/^\| config\/(credentials|master\.key)/, REPORT[/## Rusp's own file kept.*?(?=\n## |\z)/m].to_s)
    assert_match "cd #{DEST}", REPORT
    # one line per step, each with its time; not the files rusp new writes
    plain = OUT.gsub(/\e\[[\d;]*m/, "")
    %w[new gemfile copy scan build boot].each do |step|
      assert_match(/^ +#{step}  .*  \d+(\.\d+)?(ms|s)$|^ +#{step}  .*  \d+m \d+s$/, plain, "the #{step} step's line, timed")
    end
    assert_match(/^ +copy  \d+ files \(\d+ as they were, \d+ rewritten\), \d+ left out/, plain)
    assert_match(/^ +gemfile  \d+ kept, .*removed \(built in\)/, plain)
    assert_match(/^ +build  builds  /, plain)
    # (no spinner in a pipe: the long steps say when they start)
    assert_match(/^ +gemfile  Checking the Gemfile's gems with Spinel .*\.\.\.\n/, plain)
    assert_match(/^ +build  Building the converted app .*\.\.\.\n/, plain)
    refute_match(/^ +create  app\/models\/application_record\.rb/, plain, "rusp new's own lines are muted")
    refute_match(/^ +route  /, plain)
    # one set of next steps, the conversion's, at the end (not the new app's)
    refute_match "generate scaffold", plain
    refute_match(/Created \S+, a Rusp/, plain)
    assert_match(/^Converted #{Regexp.escape(SRC)} to #{Regexp.escape(DEST)} in [\dms. ]+: it builds\.\n/, plain)
    assert_match(/create  #{Regexp.escape(DEST)}\/CONVERSION\.md/, plain)
    assert_match(/Next steps.*\n.*cd #{Regexp.escape(DEST)} .*\n.*bin\/rusp db:migrate .*\n.*bin\/rusp server /, plain)
    # --verbose: every file, as rusp new writes them
    assert_match(/^ +create  config\/routes\.rb$/, IOUT)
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
      assert_match "<p>1 note</p>", res.body    # lib/notebook/note_count.rb, autoloaded (config.autoload_lib); lib/assets is not
      assert_equal "stamped", res["x-notebook"], "the app's Rack middleware (config.middleware.use)"
      assert_match "<turbo-cable-stream-source", res.body # turbo_stream_from "notes" (the seed's create broadcast to it: broadcasts_to)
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
      # the Jbuilder templates, compiled: a .json path renders them
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/notes.json"))
      assert_equal "200", res.code, res.body
      assert_match "application/json", res["content-type"].to_s
      assert_equal [{ "id" => 1, "title" => "Welcome" }], JSON.parse(res.body)
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/notes/1.json"))
      assert_equal "200", res.code, res.body
      doc = JSON.parse(res.body)
      assert_equal [1, "Welcome", 3], [doc["id"], doc["title"], doc["words"]]
      refute_empty doc["meta"]["created_at"].to_s
      assert_match %r{/notes/1\z}, doc["url"].to_s
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/notes/new"))
      assert_equal "200", res.code, File.read(File.join(WORK, "server.log"))
      assert_match "name=\"note[title]\"", res.body
      # the packs: their models, controllers, views and routes compiled like app/'s
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/posts"))
      assert_equal "200", res.code, File.read(File.join(WORK, "server.log"))
      assert_match "<h1>Blog pack</h1>", res.body
      assert_match "Posts: 0", res.body
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/shop/items"))
      assert_equal "200", res.code, File.read(File.join(WORK, "server.log"))
      assert_match "<h1>Shop pack</h1>", res.body
      assert_match "Mug (1200 cents) [premium]", res.body # the seed, the pack model's method, its app/services and extras/ code
      assert_match "Items: 1", res.body
      # default_render overridden in a concern; view_assigns and view_context
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/posts/summary"))
      assert_equal "200", res.code, File.read(File.join(WORK, "server.log"))
      assert_equal "assigns: heading,posts; context: true", res.body
      res = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/posts"))
      assert_match "<h1>Blog pack</h1>", res.body, "super: the template, as before"
      out, st = Open3.capture2e(env, bin, "db:status", chdir: DEST)
      assert_match "20250103000000", out, "the pack's own db/migrate"
      # the app's own sign-in (bin/rails generate authentication's files, as they are)
      sign_in_flow
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  # Signed out, /account goes to the sign-in form; its POST (CSRF token,
  # User.authenticate_by, a session row, cookies.signed.permanent) signs
  # in, and /account then shows Current.user.
  def sign_in_flow
    Net::HTTP.start("127.0.0.1", PORT) do |http|
      res = http.get("/account")
      assert_equal "302", res.code, res.body
      assert_match %r{/session/new\z}, res["location"].to_s
      jar = {}
      keep = ->(r) { r.get_fields("set-cookie").to_a.each { |c| k, v = c.split(";").first.split("=", 2); jar[k] = v } }
      cookie = -> { jar.map { |k, v| "#{k}=#{v}" }.join("; ") }
      form = http.get("/session/new")
      assert_equal "200", form.code, form.body
      assert_match 'name="email_address"', form.body
      keep.call(form)
      token = form.body[/name="authenticity_token" value="([^"]+)"/, 1].to_s
      refute_empty token, form.body
      post = lambda do |password|
        req = Net::HTTP::Post.new("/session")
        req["Cookie"] = cookie.call
        req.set_form_data("authenticity_token" => token, "email_address" => "ann@example.com", "password" => password)
        http.request(req)
      end
      res = post.call("not-the-password")
      assert_equal "302", res.code, res.body
      assert_match %r{/session/new\z}, res["location"].to_s, "a wrong password: back to the form"
      refute jar.key?("session_id")
      res = post.call("secret-password")
      assert_equal "302", res.code, res.body
      keep.call(res)
      assert jar.key?("session_id"), res.to_hash.inspect
      assert_match(/Max-Age=\d{9}/, res.get_fields("set-cookie").find { |c| c.start_with?("session_id=") }.to_s, "a permanent cookie")
      req = Net::HTTP::Get.new("/account")
      req["Cookie"] = cookie.call
      res = http.request(req)
      assert_equal "200", res.code, res.body
      assert_equal "Signed in as ann@example.com", res.body, "the seed's address, normalized"
      # over the rate limit (to: 10 a client): the controller's with: handler, not a 429
      9.times { post.call("not-the-password") }
      res = post.call("not-the-password")
      assert_equal "302", res.code, "rate_limit with: -> { redirect_to new_session_path, alert: \"Try again later.\" }"
    end
  end

  # The app's own tests, bin/rails generate authentication's among them
  # (sessions and passwords controller tests, the user model test, users.yml
  # with its ERB, SessionTestHelper's sign_in_as), run by rusp test as they are.
  def test_o_the_apps_own_tests_pass
    out, st = Open3.capture2e(ENVS, File.join(DEST, "bin/rusp"), "test", chdir: DEST)
    assert st.success?, out
    assert_match(/\b0 failures, 0 errors\b/, out)
    refute_match(/\b0 runs\b|\b0 tests\b/, out)
  end

  def iread(rel)
    File.read(File.join(IDEST, rel))
  end

  def test_g_inertia_and_vite_gems_stay
    assert ISTATUS.success?, IOUT
    g = iread("Gemfile")
    assert_match(/^gem "inertia_rails", "~> 3.22"$/, g, "provided by Rusp: the line stays")
    refute_match(/^\s*gem "vite_rails"/, g, "Vite is built in: removed")
    refute_match(/^\s*#\s*gem "inertia_rails"/, g)
    # the development gems join the development group that is left
    assert_match(/^group :development do\n  gem "rusp_linter"\n  gem "rusp_console"\n  gem "rusp_lsp"\nend\n/, g)
    refute_match(/gem "whenever"/, g, "dropped: recurring jobs are built in")
    assert_equal 1, g.scan(/^group :development do/).size
    assert_match(/\* `inertia_rails`: provided by Rusp \(gems\/inertia_rails\)/, IREPORT)
    assert_match(/\| `vite_rails` \| Vite is built in/, IREPORT)
    refute_match(/uses the inertia_rails gem/, IREPORT, "the app's Inertia calls need no person")
    refute_match(/InertiaRails\.configuration/, IREPORT.split("## Rewritten").first.to_s)
  end

  def test_h_the_frontend_is_kept_and_old_builds_left_out
    %w[package.json package-lock.json tsconfig.json vite.config.ts config/vite.json app/frontend/entrypoints/application.jsx
       app/frontend/pages/Home.jsx config/initializers/inertia_rails.rb test/integration/pages_test.rb].each do |f|
      assert File.exist?(File.join(IDEST, f)), "#{f} is kept"
    end
    %w[public/vite-dev/manifest.json public/vite/assets/application-old.js bin/vite].each do |f|
      refute File.exist?(File.join(IDEST, f)), "#{f} is left out"
    end
    assert_match(/^\| public\/vite-dev\/ \| files the old stack's Vite gem built/, IREPORT)
    assert_match(/^\| bin\/vite \| /, IREPORT)
    assert_equal File.read(File.join(ISRC, "config/vite.json")), iread("config/vite.json")
  end

  # An app whose routes serve its PWA files (rails/pwa#manifest, as Rails 8
  # writes them, uncommented): they come along, for Rusp's PWA controller.
  def test_n_a_routed_pwa_comes_along
    %w[app/views/pwa/manifest.json.erb app/views/pwa/service-worker.js].each { |f| assert File.exist?(File.join(IDEST, f)), f }
    assert_match "get \"manifest\" => \"rails/pwa#manifest\"", iread("config/routes.rb")
    assert_match(/^pin "rusp-offline", to: "rusp-offline.js"/, iread("config/importmap.rb"), "the runtime its service worker loads")
    refute_match "rails/pwa", IREPORT[/## Needs a human.*?## Rewritten/m].to_s
    refute_match(/^\| app\/views\/pwa\//, IREPORT)
  end

  def test_i_csp_i18n_and_stimulus
    csp = iread("config/initializers/content_security_policy.rb")
    assert_match "Rusp.content_security_policy do |policy|", csp
    assert_match "policy.script_src  :self, :nonce", csp
    assert_match "policy.img_src     :self, :data", csp
    refute_match "Rails.application.configure", csp
    refute_match "nonce_generator", csp
    lang = iread("config/initializers/languages.rb")
    assert_match "I18n.available_locales = %i[en fr]", lang
    assert_match "I18n.default_locale = :en", lang
    assert_match 'Rusp.locale_files "extra/locales/*.yml"', lang
    assert File.exist?(File.join(IDEST, "extra/locales/fr.yml")), "the glob's files come along"
    im = iread("config/importmap.rb")
    assert_match(/^pin "@hotwired\/stimulus", to: "stimulus.min.js"$/, im, "Rusp ships Stimulus")
    assert_match(/^pin "@hotwired\/stimulus-loading", to: "stimulus-loading.js"$/, im)
    human = IREPORT[/## Needs a human.*?## Rewritten/m].to_s
    refute_match "content_security_policy", human
    refute_match "languages.rb", human
    refute_match "importmap.rb", human
    %w[config/initializers/content_security_policy.rb config/initializers/languages.rb].each do |f|
      out, st = Open3.capture2e("ruby", "-c", File.join(IDEST, f))
      assert st.success?, "#{f}: #{out}"
    end
  end

  # Needs rusp build's ready blocks and Dir-listing expansion (the commit
  # that adds them) to build the result; the conversion itself is checked here.
  def test_j_initialization_hooks_are_kept
    hooks = iread("config/initializers/hooks.rb")
    assert_equal File.read(File.join(ISRC, "config/initializers/hooks.rb")), hooks
    assert File.exist?(File.join(IDEST, "lib/ext/greeting.rb"))
    refute_match(/^\| config\/initializers\/hooks\.rb \|/, IREPORT, "not left out")
    refute_match "hooks.rb", IREPORT[/## Needs a human.*?## Rewritten/m].to_s
  end

  # rusp test runs the tests beside each pack (packs/blog/test).
  def test_k_pack_tests_run
    out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_GEM_PATH" => GEMS }, File.join(DEST, "bin/rusp"), "test", "packs/blog/test", "-v", chdir: DEST)
    assert st.success?, out
    assert_match(/^PostTest#\S.* = \d+ ms = \.$/, out)
    refute_match(/^NoteTest#/, out, "only the pack's folder was asked for")
  end

  # rusp build's report of Spinel's refusals (`error: ...` then `--> file:line`,
  # colored or not, under any locale) becomes one problem per refusal, at the
  # app's file; the SQLite line and the closing count are not problems.
  def test_l_the_build_report_is_read
    script = <<~'RUBY'
      module RuspCLI
        def self.self_command = []
        def self.capture(_argv) = File.binread(ARGV[0])
        def self.say(_m) = nil
      end
      require ARGV[2]
      RuspCLI.convert_check(ARGV[1])
      $cv_check.each { |c| puts c.join(" | ") }
      puts RuspCLI.convert_build_line
    RUBY
    out, st = Open3.capture2e({ "LANG" => "C", "LC_ALL" => "C" }, "ruby", "-e", script, File.join(ROOT, "test/fixtures/convert/build_refusals.log"),
                              WORK, File.join(ROOT, "cli/convert.rb"))
    assert st.success?, out
    assert_equal ["Spinel refusal | app/controllers/magic_links_controller.rb:20 | undefined (undefined method 'find_by_magic_link_token' " \
                  "for a Class: no class in the program defines a class method 'find_by_magic_link_token' (NoMethodError))",
                  "Spinel refusal | db/migrate/20250101000000_create_things.rb:51 | undefined (undefined method 'configuration' " \
                  "for a Class: no class in the program defines a class method 'configuration' (NoMethodError))",
                  "2 problems (2 Spinel refusal)"], out.lines.map(&:chomp)
  end

  # A gem's Spinel probe has a time limit (RUSP_GEMS_PROBE_TIMEOUT): a
  # probe that runs on is stopped, with its process group, and said so.
  def test_m_a_probe_has_a_time_limit
    script = <<~'RUBY'
      module RuspCLI
        def self.windows_host? = false
        def self.capture(_a) = ""
      end
      src = File.read(ARGV[0])
      RuspCLI.module_eval(src[src.index("  def self.gems_probe_timeout")...src.index("  # The feature that loads a gem")])
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      out, why = RuspCLI.capture_limited(["sh", "-c", "echo started; sleep 60 & sleep 60; echo finished"], 1)
      puts [out.strip, why, (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t) < 20].inspect
      puts RuspCLI.capture_limited(["sh", "-c", "echo quick"], 30).inspect
      ENV["RUSP_GEMS_PROBE_TIMEOUT"] = "0"
      puts RuspCLI.gems_probe_timeout
      ENV.delete("RUSP_GEMS_PROBE_TIMEOUT")
      puts RuspCLI.gems_probe_timeout
    RUBY
    out, st = Open3.capture2e("ruby", "-e", script, File.join(ROOT, "cli/gems.rb"))
    assert st.success?, out
    assert_equal ['["started", "timeout", true]', '["quick\n", ""]', "0", "1800"], out.lines.map(&:chomp)
  end
end
