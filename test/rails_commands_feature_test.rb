# The commands and generators listed in test/fixtures/rails_commands.txt,
# through bin/rusp in scratch apps made by `rusp new`:
#
#   - every command either works (its help is its own, not the general
#     usage) or, with nothing to do in a Rusp app, prints one line saying
#     what to use instead and exits 0; an unknown name still fails;
#   - rusp new's options, the generators' field syntax and options, the
#     added generators and their destroy;
#   - about, notes, stats, secret, log:clear, tmp:clear, middleware,
#     initializers, time:zones, credentials:fetch / keys, db:system:change;
#   - on Fluxpinel (nothing compiled): routes -g / -c / -E / -u,
#     unused_routes, boot and the db: tasks on SQLite; on PostgreSQL and
#     MySQL when their servers are installed (started here on ports 9638
#     and 9639, else skipped).
#
#   ruby test/rails_commands_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "socket"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-cmds")
APP = File.join(WORK, "shop")
LIST = File.join(ROOT, "test/fixtures/rails_commands.txt")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, env: {}, dir: APP)
  out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_ENV" => nil }.merge(env), RUSP, *args, chdir: dir)
  # (without the time every command ends with on standard error)
  [out.lines.reject { |l| l.include?("define_method") || l.match?(/\A(done in|failed after) \d[\dms. ]*\n\z/) }.join, st]
end

def rusp!(*args, env: {}, dir: APP)
  out, st = rusp(*args, env: env, dir: dir)
  raise "rusp #{args.join(" ")} failed:\n#{out}" unless st.success?
  out
end

# [command, status, note] of each line.
ENTRIES = File.readlines(LIST).map(&:strip).reject { |l| l.empty? || l.start_with?("#") }.map { |l| l.split(" | ", 3) }

# (authentication and the mounted tools have their own suites: auth_feature_test, modules_feature_test)
rusp!("new", "shop", "--skip-auth", "--skip-tools", dir: WORK)
rusp!("generate", "scaffold", "Post", "title:string:index", "body:text", "published:boolean")
USAGE_START = rusp("help", "no-such-command")[0].lines.first.to_s

class RailsCommandsTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def read(rel, dir: APP)
    File.read(File.join(dir, rel))
  end

  def test_a_the_list_is_well_formed
    bad = ENTRIES.reject { |e| e.size == 3 && %w[done alias implemented pointer].include?(e[1]) }
    assert_empty bad, "lines of #{LIST}: COMMAND | done|alias|implemented|pointer | RUSP"
    names = ENTRIES.map(&:first)
    assert_equal names.uniq, names, "a command is listed twice"
    %w[new server console generate destroy test test:system dbconsole routes runner credentials:edit credentials:show
       db:create db:drop db:migrate db:rollback db:migrate:redo db:reset db:seed db:setup db:prepare db:version
       db:schema:load db:schema:dump db:migrate:status db:encryption:init about notes stats log:clear tmp:clear secret
       middleware initializers time:zones boot restart assets:precompile assets:clobber].each do |c|
      assert_includes names, c
    end
    %w[scaffold model controller migration resource mailer job channel authentication system_test integration_test task].each do |g|
      assert_includes names, "generate #{g}"
    end
  end

  # Each command (lines without options): a pointer prints its one line and
  # exits 0; any other has a help text of its own.
  def test_b_every_command_answers
    ENTRIES.each do |name, status, _|
      next if name.include?(" ")
      if status == "pointer"
        out, st = rusp(name)
        assert st.success?, "rusp #{name}: #{out}"
        assert_equal 1, out.lines.size, "rusp #{name} should print one line:\n#{out}"
        assert out.start_with?("rusp #{name}: "), out
      else
        out, st = rusp("help", name)
        assert st.success?, "rusp help #{name}: #{out}"
        refute_equal USAGE_START, out.lines.first.to_s, "rusp help #{name} prints the general usage: is #{name} a command?"
      end
    end
    out, st = rusp("frobnicate")
    refute st.success?, "an unknown command still fails"
    assert_match "rusp: unknown command `frobnicate`", out
    assert_match "rusp --help", out
  end

  # Each generator kind: the pointers print one line; the others are in
  # rusp generate --help (and run in the tests below).
  def test_c_every_generator_answers
    help = rusp!("generate", "--help")
    ENTRIES.each do |name, status, _|
      kind = name[/\Agenerate ([\w:]+)\z/, 1]
      next if kind.nil? || %w[field:type:index references digest token rich_text attachment].include?(kind)
      if status == "pointer"
        out, st = rusp("generate", kind, "Thing")
        assert st.success?, "rusp generate #{kind}: #{out}"
        assert_equal 1, out.lines.size, "rusp generate #{kind}:\n#{out}"
        assert out.start_with?("rusp generate #{kind}: "), out
      else
        assert_match(/\b#{Regexp.escape(kind.sub("active_record:", ""))}\b/, help, "rusp generate --help lists #{kind}")
      end
    end
  end

  def test_d_new_options
    out = rusp!("new", "lean", "-d", "postgresql", "--skip-docker", "-T", "-G", "--skip-ci", "-j", "esbuild", "--skip-kamal", "-M", dir: WORK)
    lean = File.join(WORK, "lean")
    %w[Dockerfile .dockerignore test .gitignore .github].each { |f| refute File.exist?(File.join(lean, f)), f }
    assert_match 'gem "rusp_pg"', read("Gemfile", dir: lean)
    assert_match "adapter: postgresql", read("config/database.yml", dir: lean)
    assert_match "--javascript=esbuild", out
    assert_match(/nothing to skip for --skip-kamal, -M/, out)
    assert File.exist?(File.join(lean, "app/javascript/application.js"))
    # Turbo by default: the pin and the import
    assert_match 'pin "@hotwired/turbo-rails", to: "turbo.min.js"', read("config/importmap.rb", dir: lean)
    assert_match 'import "@hotwired/turbo-rails"', read("app/javascript/application.js", dir: lean)

    rusp!("new", "plain", "--skip-hotwire", dir: WORK)
    plain = File.join(WORK, "plain")
    refute_match(/^pin "@hotwired/, read("config/importmap.rb", dir: plain))
    refute_match(/^import/, read("app/javascript/application.js", dir: plain))
    refute File.exist?(File.join(plain, "app/javascript/controllers"))
    assert_match "javascript_importmap_tags", read("app/views/layouts/application.html.erb", dir: plain)

    rusp!("new", "--database", "mariadb-trilogy", "mdb", "-J", dir: WORK)
    mdb = File.join(WORK, "mdb")
    assert_match 'gem "rusp_mysql"', read("Gemfile", dir: mdb)
    refute File.exist?(File.join(mdb, "app/javascript"))
    refute File.exist?(File.join(mdb, "config/importmap.rb"))
    refute_match "javascript_importmap_tags", read("app/views/layouts/application.html.erb", dir: mdb)

    rusp!("new", "nodb", "-O", dir: WORK)
    nodb = File.join(WORK, "nodb")
    %w[app/models Gemfile config/database.yml].each { |f| refute File.exist?(File.join(nodb, f)), f }

    out, st = rusp("new", "bad", "--frobnicate", dir: WORK)
    refute st.success?
    assert_match "unknown option --frobnicate", out
    refute File.exist?(File.join(WORK, "bad"))

    # app names: letters, digits, _ and -, starting with a letter, not a
    # reserved name nor a constant Ruby defines
    { "pgapp --database postgresql" => "use only letters, digits, _ and -", "my app" => "use only letters, digits, _ and -",
      "1app" => "it must start with a letter", "test" => "it is a reserved name", "rusp" => "it is a reserved name",
      "string" => "its module, String, is a constant Ruby already defines" }.each do |name, why|
      out, st = rusp("new", name, dir: WORK)
      refute st.success?, name
      assert_match "#{name.inspect} is not a valid app name: #{why}", out
      assert_match "usage: rusp new NAME", out
      refute File.exist?(File.join(WORK, name)), name
    end
    rusp!("new", "my-shop_2", "--skip-tools", dir: WORK)
    assert_match "module MyShop2", read("config/application.rb", dir: File.join(WORK, "my-shop_2"))
  end

  def test_e_field_syntax
    rusp!("generate", "model", "Account", "email:string:uniq", "name:index", "password:digest", "api_token:token",
          "avatar:attachment", "photos:attachments", "bio:rich_text", "price:decimal{10,2}")
    model = read("app/models/account.rb")
    ["has_secure_password\n", "has_secure_token :api_token", "has_one_attached :avatar", "has_many_attached :photos",
     "has_rich_text :bio", "validates :email, presence: true"].each { |l| assert_match l, model }
    mig = File.read(Dir.glob(File.join(APP, "db/migrate/*_create_accounts.rb")).first)
    ["t.string :email", "t.index :email, unique: true", "t.string :name", "t.index :name\n", "t.string :password_digest",
     "t.string :api_token", "t.index :api_token, unique: true", "t.text :bio", "t.decimal :price"].each { |l| assert_match l, mig }
    refute_match "avatar", mig
    refute_match "photos", mig
    refute_match "password_digest", read("test/fixtures/accounts.yml")

    rusp!("generate", "model", "Comment", "post:references", "author:references{polymorphic}", "body:text", "--skip-fixture")
    model = read("app/models/comment.rb")
    assert_match "belongs_to :post\n", model
    assert_match "belongs_to :author, polymorphic: true", model
    assert_match "t.references :author, polymorphic: true", File.read(Dir.glob(File.join(APP, "db/migrate/*_create_comments.rb")).first)
    refute File.exist?(File.join(APP, "test/fixtures/comments.yml"))

    rusp!("generate", "migration", "AddSkuToPosts", "sku:string:uniq", "stock:integer:index")
    mig = File.read(Dir.glob(File.join(APP, "db/migrate/*_add_sku_to_posts.rb")).first)
    assert_match "add_column :posts, :sku, :string", mig
    assert_match "add_index :posts, :sku, unique: true", mig
    assert_match "add_index :posts, :stock\n", mig
  end

  def test_f_generator_options
    routes = read("config/routes.rb")
    rusp!("generate", "controller", "Reports", "weekly", "--skip-routes")
    assert_equal routes, read("config/routes.rb")
    assert File.exist?(File.join(APP, "app/views/reports/weekly.html.erb"))

    rusp!("generate", "resource", "Tag", "name:string", "--no-test-framework", "--skip-migration")
    refute File.exist?(File.join(APP, "test/models/tag_test.rb"))
    assert_empty Dir.glob(File.join(APP, "db/migrate/*_create_tags.rb"))
    assert_match "resources :tags", read("config/routes.rb")

    rusp!("generate", "model", "Admin", "--parent=Account")
    assert_match "class Admin < Account", read("app/models/admin.rb")
    assert_empty Dir.glob(File.join(APP, "db/migrate/*_create_admins.rb"))

    rusp!("generate", "controller", "Gallery", "index", "--skip-template-engine")
    refute File.exist?(File.join(APP, "app/views/gallery/index.html.erb"))

    out, st = rusp("generate", "helper", "Nothing", "--pretend")
    assert st.success?
    assert_equal 1, out.lines.size
    refute File.exist?(File.join(APP, "app/helpers/nothing_helper.rb"))

    out, st = rusp("generate", "model", "Bad", "--frobnicate")
    refute st.success?
    assert_match "unknown option --frobnicate", out
  end

  def test_g_added_generators_and_destroy
    rusp!("generate", "helper", "Formatting")
    assert_match "module FormattingHelper", read("app/helpers/formatting_helper.rb")
    File.write(File.join(APP, "app/helpers/formatting_helper.rb"), "changed\n")
    # a file that exists with other content: a conflict, kept, and the
    # command fails; --skip keeps it without failing, --force replaces it
    out, st = rusp("generate", "helper", "Formatting")
    refute st.success?
    assert_match "conflict  app/helpers/formatting_helper.rb", out
    assert_equal "changed\n", read("app/helpers/formatting_helper.rb")
    assert_match "skip", rusp!("generate", "helper", "Formatting", "--skip")
    assert_equal "changed\n", read("app/helpers/formatting_helper.rb")
    rusp!("generate", "helper", "Formatting", "--force")
    assert_match "module FormattingHelper", read("app/helpers/formatting_helper.rb")

    out = rusp!("generate", "mailbox", "Support")
    assert_match "class SupportMailbox < Rusp::Mailbox", read("app/mailboxes/support_mailbox.rb")
    assert_match "Rusp.mailbox_routing", out
    rusp!("generate", "stimulus", "clipboard_copy")
    js = read("app/javascript/controllers/clipboard_copy_controller.js")
    assert_match 'data-controller="clipboard-copy"', js
    assert_match "export default class extends Controller", js
    rusp!("generate", "script", "backfill")
    assert_match "bin/rusp runner script/backfill.rb", read("script/backfill.rb")

    routes = read("config/routes.rb")
    rusp!("generate", "scaffold_controller", "Product", "name:string", "price:integer")
    %w[app/controllers/products_controller.rb app/views/products/index.html.erb app/views/products/_form.html.erb
       test/controllers/products_controller_test.rb].each { |f| assert File.exist?(File.join(APP, f)), f }
    refute File.exist?(File.join(APP, "app/models/product.rb"))
    assert_equal routes, read("config/routes.rb")

    FileUtils.rm_f(File.join(APP, "app/models/application_record.rb"))
    rusp!("generate", "application_record")
    assert_match "primary_abstract_class", read("app/models/application_record.rb")

    rusp!("destroy", "helper", "Formatting")
    rusp!("destroy", "mailbox", "Support")
    rusp!("destroy", "stimulus", "clipboard_copy")
    rusp!("destroy", "script", "backfill")
    rusp!("destroy", "scaffold_controller", "Product")
    %w[app/helpers/formatting_helper.rb app/mailboxes/support_mailbox.rb app/javascript/controllers/clipboard_copy_controller.js
       script/backfill.rb app/controllers/products_controller.rb app/views/products].each do |f|
      refute File.exist?(File.join(APP, f)), f
    end
    # what the field-syntax tests added goes too: the app is built below
    rusp!("destroy", "migration", "AddSkuToPosts")
    rusp!("destroy", "model", "Admin")
    rusp!("destroy", "model", "Comment")
    rusp!("destroy", "model", "Account")
    rusp!("destroy", "resource", "Tag")
    rusp!("destroy", "controller", "Reports")
    rusp!("destroy", "controller", "Gallery")
  end

  def test_h_commands_without_a_build
    File.write(File.join(APP, "app/models/post.rb"), read("app/models/post.rb") + "# TODO: an excerpt method\n")
    File.write(File.join(APP, "app/views/posts/index.html.erb"), read("app/views/posts/index.html.erb") + "<%# FIXME paginate %>\n")
    out = rusp!("notes")
    assert_match(%r{app/models/post\.rb:\n  \* \[ *\d+\] \[TODO\] an excerpt method}, out)
    assert_match(%r{app/views/posts/index\.html\.erb:\n  \* \[ *\d+\] \[FIXME\] paginate}, out)
    out = rusp!("notes", "-a", "FIXME")
    refute_match "TODO", out

    out = rusp!("stats")
    assert_match(/\| Controllers +\| +\d+ \| +\d+ \| +[1-9]/, out)
    assert_match(/\| Models +\|/, out)
    assert_match(/\| Controller tests +\|/, out)
    assert_match(/Code LOC: \d+ +Test LOC: \d+ +Code to Test Ratio: 1:[\d.]+/, out)

    out = rusp!("about")
    assert_match(/Rusp version +\d/, out)
    assert_match(/Database adapter +sqlite3 \(db\/development\.sqlite3\)/, out)
    assert_match(/Environment +development/, out)

    assert_match(/\A[0-9a-f]{128}\n\z/, rusp!("secret"))

    FileUtils.mkdir_p(File.join(APP, "log"))
    File.write(File.join(APP, "log/development.log"), "old lines\n")
    assert_match "truncate  log/development.log", rusp!("log:clear")
    assert_equal "", read("log/development.log")

    FileUtils.mkdir_p(File.join(APP, "tmp/cache/views"))
    File.write(File.join(APP, "tmp/cache/views/x"), "x")
    FileUtils.mkdir_p(File.join(APP, "tmp/pids"))
    File.write(File.join(APP, "tmp/pids/keep.pid"), "1")
    rusp!("tmp:clear")
    assert_empty Dir.children(File.join(APP, "tmp/cache"))
    assert File.exist?(File.join(APP, "tmp/pids/keep.pid"))

    rusp!("generate", "middleware", "Stamp")
    assert_match(/use Stamp\.new +# config\/application\.rb:\d+/, rusp!("middleware"))
    FileUtils.mkdir_p(File.join(APP, "config/initializers"))
    File.write(File.join(APP, "config/initializers/money.rb"), "# currency\n")
    assert_match "config/initializers/money.rb", rusp!("initializers")
    rusp!("destroy", "middleware", "Stamp")

    assert_match(%r{^America/New_York +US}, rusp!("time:zones", "US"))
    out = rusp!("time:zones[FR]")
    assert_match "Europe/Paris", out
    refute_match "America/", out
    refute_empty rusp!("time:zones:local").strip

    assert_match(/\A[0-9a-f]{128}\n\z/, rusp!("credentials:fetch", "secret_key_base"))
    assert_match(/^secret_key_base$/, rusp!("credentials:keys"))
    out, st = rusp("credentials:fetch", "no.such.key")
    refute st.success?
    assert_match "secret_key_base: ", rusp!("credentials:show", "-e", "production"), "no file of its own: the main one"
    rusp!("credentials:edit", "-e", "production", env: { "EDITOR" => "true", "VISUAL" => nil })
    assert File.exist?(File.join(APP, "config/credentials/production.yml.enc"))
    assert File.exist?(File.join(APP, "config/credentials/production.key"))
    refute_equal rusp!("credentials:show"), rusp!("credentials:show", "-e", "production"), "now its own file"
    assert_match "Enrolled", rusp!("credentials:diff", "--enroll")
    assert_match "Disenrolled", rusp!("credentials:diff", "--disenroll")

    rusp!("db:system:change", "--to=postgresql")
    assert_match 'gem "rusp_pg"', read("Gemfile")
    refute_match "rusp_sqlite", read("Gemfile")
    assert_match "adapter: postgresql", read("config/database.yml")
    rusp!("db:system:change", "--to=sqlite3")
    assert_match 'gem "rusp_sqlite"', read("Gemfile")
    assert_match "adapter: sqlite3", read("config/database.yml")
  end

  # Only `rusp build` compiles: every development command runs the app on
  # Fluxpinel, so none leaves a binary in tmp/rusp/ (tmp/rusp/<app>-dev,
  # tmp/rusp/test_<app>, tmp/rusp/runner_<app>) or bin/<app>.
  def test_h2_development_commands_compile_nothing
    env = { "DATABASE_PATH" => File.join(WORK, "nocompile.sqlite3") }
    [%w[db:create], %w[db:migrate], %w[db:version], %w[db:migrate:status], %w[db:seed], %w[db:rollback],
     %w[db:migrate], %w[db:reset], %w[db:drop], %w[db:prepare], %w[db:setup], %w[routes], %w[routes -g posts],
     ["runner", "puts Post.count"], %w[config], %w[boot], %w[test], %w[generate model Tag name:string],
     %w[db:migrate], %w[destroy model Tag]].each do |args|
      out, st = rusp(*args, env: env)
      assert st.success?, "rusp #{args.join(" ")}:\n#{out}"
      refute_match(/inline RBS|^\s*compile\s/, out, "rusp #{args.join(" ")}")
    end
    out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_ENV" => nil }.merge(env), RUSP, "console",
                              stdin_data: "Post.count\n", chdir: APP)
    assert st.success?, out
    built = Dir.glob(File.join(APP, "tmp/rusp", "*")).select { |f| File.file?(f) && File.executable?(f) }
    assert_empty built, "a development command compiled the app"
    assert_empty Dir.glob(File.join(APP, "tmp/rusp/*-dev*"))
    refute File.exist?(File.join(APP, "bin/shop"))
  end

  # Each rusp command here writes the app's sources and runs them on
  # Fluxpinel (nothing is compiled), the db: tasks included: each is its
  # own rusp command, seconds each.
  def test_i_routes_and_boot
    File.write(File.join(APP, "config/routes.rb"), read("config/routes.rb").sub(/end\s*\z/, "  get \"/ghost\", to: \"posts#ghost\"\nend\n"))
    out = rusp!("routes", "-g", "posts", "-E")
    assert_match(/--\[ Route 1 \]-+\nPrefix +\| posts\nVerb +\| GET\nURI +\| \/posts/, out)
    assert_match "Controller#Action | posts#ghost", out
    refute_match "pages#home", out
    out = rusp!("routes", "-c", "PostsController", "--unused")
    assert_match "Found 1 unused route:", out
    assert_match(/^ *Prefix Verb +URI Pattern +Controller#Action$/, out)
    assert_match(%r{^ +ghost +GET +/ghost +posts#ghost$}, out) # (`get "/ghost"` is named by its path: ghost)
    refute_match "posts#index", out
    assert_match "booted (development)", rusp!("boot")
  end

  def test_j_db_tasks_on_sqlite
    env = { "DATABASE_PATH" => File.join(WORK, "dev.sqlite3"), "RUSP_SKIP_SPINEL_CHECK" => "1" }
    bin = ->(*a) { rusp(*a, env: env)[0] }
    # rusp new writes no db/seeds.rb: db:seed says what to write, and succeeds
    refute File.exist?(File.join(APP, "db/seeds.rb"))
    assert_match "nothing to seed: write db/seeds.rb", rusp!("db:seed", env: env)
    File.write(File.join(APP, "db/seeds.rb"), "Post.create!(title: \"Seeded\", body: \"b\")\nputs \"seeded \#{Post.count}\"\n")
    out = rusp!("db:migrate:reset", env: env)
    assert_match "dropped", out
    assert_match(/^== \d+ CreatePosts: migrated \(\d+\.\d{4}s\) =+$/, out)
    # the banner, then the operation, then its statements' log lines
    sql = out.index("CREATE TABLE IF NOT EXISTS \"posts\"")
    assert_operator out.index("CreatePosts: migrating"), :<, sql if sql
    assert_operator out.index("-- create_table(:posts)"), :<, sql if sql
    refute_match(/^seeded/, out) # (a Spinel warning of the build may say "seeded signature")
    assert_match(/up\s+\d+\s+create posts/, bin.call("db:migrate:status"))
    assert_match(/^== \d+ CreatePosts: reverting =+\n-- drop_table\(:posts\)\n   -> /, bin.call("db:rollback"))
    assert_match "Current version: 0", bin.call("db:version")
    bin.call("db:migrate")
    # db/schema.rb after migrations: ActiveRecord::Schema[8.1].define
    schema = read("db/schema.rb")
    assert_match(/^ActiveRecord::Schema\[8\.1\]\.define\(version: \d{4}_\d\d_\d\d_\d{6}\) do$/, schema)
    assert_match(/create_table "posts", force: :cascade do \|t\|\n    t\.string "title"/, schema)
    out = bin.call("db:migrate")
    assert_match "Nothing to migrate: all 1 migration(s) are applied", out
    refute_match "0 migration(s) applied", out
    out = bin.call("db:migrate:redo")
    assert_match "CreatePosts: reverted", out
    assert_match "CreatePosts: migrated", out
    assert_match "seeded 1", bin.call("db:seed")
    bin.call("db:schema:dump")
    assert_match "create_table", read("db/schema.rb")
    assert_match(/loaded db\/schema.rb \(version \d+\)/, bin.call("db:schema:load"))
    assert_match(/up\s+\d+\s+create posts/, bin.call("db:migrate:status"))
    out = rusp!("db:seed:replant", env: env)
    assert_match "dropped", out
    assert_match "seeded 1", out
    assert_match "dropped", bin.call("db:drop")
    refute File.exist?(env["DATABASE_PATH"])
  end

  # PostgreSQL and MySQL: a throwaway server on 9638 / 9639, an app made with
  # rusp new -d, then db:migrate:reset through rusp (drop, create, migrate),
  # and db:migrate:status, db:drop, db:create, db:migrate.
  def server_db_tasks(name, adapter, url)
    rusp!("new", name, "-d", adapter, "--skip-auth", "--skip-tools", dir: WORK)
    dir = File.join(WORK, name)
    rusp!("generate", "model", "Note", "title:string:index", dir: dir)
    env = { "DATABASE_URL" => url }
    bin = ->(*a) { rusp(*a, env: env, dir: dir)[0] }
    out = rusp!("db:migrate:reset", env: env, dir: dir)
    assert_match "dropped database", out
    assert_match "created database", out
    assert_match "CreateNotes: migrated", out
    assert_match(/up\s+\d+\s+create notes/, bin.call("db:migrate:status"))
    assert_match "dropped database", bin.call("db:drop")
    assert_match "created database", bin.call("db:create")
    assert_match "CreateNotes: migrated", bin.call("db:migrate")
    assert_match "dropped database", bin.call("db:drop")
  end

  def find_bin(names, dirs)
    (dirs + ENV["PATH"].to_s.split(":")).find { |d| names.all? { |n| File.executable?(File.join(d, n)) } }
  end

  def test_k_db_tasks_on_postgresql
    bin = find_bin(%w[initdb pg_ctl postgres], ["/opt/homebrew/opt/postgresql@18/bin", "/opt/homebrew/opt/postgresql@17/bin",
                                                "/opt/homebrew/opt/postgresql/bin", "/usr/local/opt/postgresql/bin"] +
                                               Dir.glob("/usr/lib/postgresql/*/bin").sort.reverse)
    skip "PostgreSQL is not installed" if bin.nil?
    data = File.join(WORK, "pg")
    sock = Dir.mktmpdir("rusp-pg")
    loc = { "LANG" => "en_US.UTF-8", "LC_ALL" => "en_US.UTF-8" }
    out, st = Open3.capture2e(loc, File.join(bin, "initdb"), "-D", data, "-U", "rusp", "--auth=trust", "-E", "UTF8", "--locale=C")
    assert st.success?, out
    out, st = Open3.capture2e(loc, File.join(bin, "pg_ctl"), "-D", data, "-o", "-p 9638 -k #{sock} -c listen_addresses=127.0.0.1",
                              "-l", File.join(WORK, "pg.log"), "-w", "start")
    assert st.success?, out
    begin
      server_db_tasks("pgshop", "postgresql", "postgres://rusp@127.0.0.1:9638/pgshop_development")
    ensure
      Open3.capture2e(loc, File.join(bin, "pg_ctl"), "-D", data, "-m", "fast", "-w", "stop")
      FileUtils.rm_rf(sock)
    end
  end

  def test_l_db_tasks_on_mysql
    bin = find_bin(%w[mysqld mysql], ["/opt/homebrew/opt/mysql@8.4/bin", "/usr/local/opt/mysql@8.4/bin", "/opt/homebrew/bin", "/usr/sbin"])
    skip "MySQL is not installed" if bin.nil?
    data = File.join(WORK, "my")
    sock = Dir.mktmpdir("rusp-my")
    out, st = Open3.capture2e(File.join(bin, "mysqld"), "--no-defaults", "--initialize-insecure", "--datadir=#{data}")
    assert st.success?, out
    pid = Process.spawn(File.join(bin, "mysqld"), "--no-defaults", "--datadir=#{data}", "--port=9639", "--bind-address=127.0.0.1",
                        "--socket=#{File.join(sock, "mysql.sock")}", "--mysqlx=OFF", "--log-error=#{File.join(WORK, "my.err")}",
                        "--pid-file=#{File.join(WORK, "my.pid")}", "--skip-log-bin", out: File::NULL, err: File::NULL)
    begin
      Timeout.timeout(120) do
        begin
          TCPSocket.new("127.0.0.1", 9639).close
        rescue Errno::ECONNREFUSED, Errno::ECONNRESET
          sleep 0.2
          retry
        end
      end
      server_db_tasks("myshop", "mysql", "mysql2://root@127.0.0.1:9639/myshop_development")
    ensure
      Process.kill("TERM", pid)
      Process.wait(pid)
      FileUtils.rm_rf(sock)
    end
  end

  # An explicit SPINEL wins for every stage, and another Spinel always
  # means another build: `rusp build` with one SPINEL, then another, runs
  # the second for the revision check, the load-graph analysis and the
  # compile (fake compilers here, which log their command line and write a
  # stand-in binary), and says that it overrides rusp.lock's pin; the
  # development commands run the Fluxpinel beside it, each with its own
  # cache of the framework's C.
  def test_z_an_explicit_spinel_wins_for_every_stage
    # (the Spinel the suite runs with, whose revision its apps are locked to; else cli/config.rb's)
    real = ENV["SPINEL"].to_s
    real = File.read(File.join(ROOT, "cli/config.rb"))[/SPINEL = "(.*)"/, 1].to_s if real.empty?
    skip "no Spinel (SPINEL, cli/config.rb)" unless File.executable?(real)
    fakes = %w[a b].map do |n|
      dir = File.join(WORK, "spinel-#{n}")
      FileUtils.mkdir_p(File.join(dir, "bin"))
      path = File.join(dir, "spinel")
      File.write(path, <<~SH)
        #!/bin/sh
        echo "$*" >> #{(path + ".log").dump}
        case "$1" in -v|--version) exec #{real.dump} "$@" ;; esac
        out=""; prev=""
        for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
        [ -n "$out" ] && printf '#!/bin/sh\necho stand-in\n' > "$out" && chmod +x "$out"
        exit 0
      SH
      File.write(File.join(dir, "bin/fluxpinel"), "#!/bin/sh\necho \"fluxpinel-#{n} cache=$FLUXPINEL_CACHE\"\n")
      File.chmod(0o755, path)
      File.chmod(0o755, File.join(dir, "bin/fluxpinel"))
      path
    end
    caches = fakes.map do |f|
      name = File.basename(File.dirname(f))
      out, st = rusp("build", env: { "SPINEL" => f })
      assert st.success?, out
      assert_match "spinel  #{f} (overrides rusp.lock's ", out
      log = File.read(f + ".log")
      assert_match(/^-v$/, log, "#{name}: the revision check")
      assert_match(/--dump-load-graph/, log, "#{name}: the load graph")
      assert_match(%r{-o \S*bin/shop}, log, "#{name}: the compile")
      out, st = rusp("runner", "puts 1", env: { "SPINEL" => f, "RUSP_INTERPRETER" => nil, "FLUXPINEL_CACHE" => nil })
      assert st.success?, out
      assert_match "fluxpinel-#{name.delete_prefix("spinel-")} cache=", out # the Fluxpinel beside that Spinel
      out[/cache=(\S+)/, 1].to_s
    end
    refute_empty caches[0]
    refute_equal caches[0], caches[1], "each Fluxpinel binary has its own cache"
  ensure
    FileUtils.rm_f(File.join(APP, "bin/shop"))
  end
end
