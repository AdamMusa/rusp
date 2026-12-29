# The rusp command end to end, in a scratch app: new, generators (and
# the tests they write), `rusp test` (passing and failing), build, the
# db: tasks, runner, credentials, destroy, doctor, help.
#
#   ruby test/cli_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "pty"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-cli")
APP = File.join(WORK, "shop")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, env: {}, dir: APP)
  out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }.merge(env), RUSP, *args, chdir: dir)
  [out.lines.reject { |l| l.include?("define_method") }.join, st]
end

# (authentication and the mounted tools have their own suites: auth_feature_test, modules_feature_test)
out, st = rusp("new", "shop", "--skip-auth", "--skip-tools", dir: WORK)
raise "rusp new failed:\n#{out}" unless st.success?
rusp("generate", "scaffold", "Product", "name:string", "price:integer", "available:boolean")
rusp("generate", "migration", "AddSkuToProducts", "sku:string")
rusp("generate", "mailer", "Orders", "confirmation")
rusp("generate", "job", "Restock")
# the other generators; what they write is compiled and tested with the app
# below (resource, notification and listener, which add tables and SQL
# instrumentation the db: task checks would see, come later, in test_f2)
rusp("generate", "middleware", "RequestStamp")
rusp("generate", "component", "Badge", "label", "tone")
rusp("generate", "live", "Clock")
rusp("generate", "serializer", "Product", "id", "name", "price")
rusp("generate", "validator", "Sku")
rusp("generate", "integration_test", "Storefront")
rusp("generate", "system_test", "Browsing")
File.write(File.join(APP, "db/seeds.rb"), "Product.create!(name: \"Seeded\", price: 3)\nputs \"seeded \#{Product.count}\"\n")
# A gem that requires the standard libraries Rusp implements itself
# (lib/rusp/stdlib): its `require "digest/sha2"`, "base64",
# "securerandom" get Rusp's, compiled (bin/shop db:seed, test_d) and on
# Fluxpinel (rusp runner, test_e2), instead of Spinel's packages over them.
FileUtils.mkdir_p(File.join(APP, "vendor/stdprobe/lib"))
File.write(File.join(APP, "vendor/stdprobe/stdprobe.gemspec"),
           "Gem::Specification.new do |s|\n  s.name = \"stdprobe\"\n  s.version = \"0.1.0\"\n  s.summary = \"probe\"\n  s.authors = [\"x\"]\n" \
           "  s.files = [\"lib/stdprobe.rb\"]\n  s.require_paths = [\"lib\"]\nend\n")
File.write(File.join(APP, "vendor/stdprobe/lib/stdprobe.rb"), <<~'PROBE')
  require "digest/sha2"
  require "digest/md5"
  require "base64"
  require "securerandom"

  module Stdprobe
    def self.check
      d = Digest::SHA256.new
      d << "a"
      d.update("bc")
      parts = []
      parts << (d.hexdigest == Digest::SHA256.hexdigest("abc") ? "sha256-ok" : "sha256-BAD")
      parts << (Digest::SHA2.new(512).hexdigest("abc") == Digest::SHA512.hexdigest("abc") ? "sha2-ok" : "sha2-BAD")
      parts << Digest::MD5.hexdigest("abc")
      parts << Base64.strict_encode64("hi")
      parts << SecureRandom.uuid_v7.size.to_s
      parts.join(" ")
    end
  end
PROBE
File.write(File.join(APP, "Gemfile"), File.read(File.join(APP, "Gemfile")) + "\ngem \"stdprobe\", path: \"vendor/stdprobe\"\n")
# (the db: tasks under Fluxpinel load no gems: only the compiled binary's db:seed has it)
File.write(File.join(APP, "db/seeds.rb"), File.read(File.join(APP, "db/seeds.rb")) + "puts Stdprobe.check if defined?(Stdprobe)\n")
PROBE_OUT = "sha256-ok sha2-ok 900150983cd24fb0d6963f7d28e17f72 aGk= 36"

class CliTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def test_a_new_app_layout
    %w[Dockerfile .dockerignore db/seeds.rb
       test/models/product_test.rb test/fixtures/products.yml test/controllers/products_controller_test.rb
       test/system/products_test.rb app/mailers/orders_mailer.rb app/mailers/application_mailer.rb
       app/views/orders_mailer/confirmation.html.erb test/mailers/orders_mailer_test.rb app/jobs/restock_job.rb
       app/jobs/application_job.rb].each do |f|
      assert File.exist?(File.join(APP, f)), f
    end
    assert_match "config/master.key", File.read(File.join(APP, ".gitignore"))
    mig = Dir.glob(File.join(APP, "db/migrate/*_add_sku_to_products.rb")).first
    assert_match "add_column :products, :sku, :string", File.read(mig)
    # the class form (the `Rusp.migration V, "name" do` form still runs)
    assert_match "class AddSkuToProducts < ActiveRecord::Migration[8.1]\n  def change\n    add_column", File.read(mig)
    create = Dir.glob(File.join(APP, "db/migrate/*_create_products.rb")).first
    assert_match "class CreateProducts < ActiveRecord::Migration[8.1]", File.read(create)
  end

  def test_a2_more_generators
    %w[app/middleware/request_stamp.rb app/components/badge_component.rb app/components/badge_component.html.erb
       app/live/clock_live.rb app/live/clock_live.html.erb app/resources/product_resource.rb app/validators/sku_validator.rb
       test/integration/storefront_test.rb test/system/browsing_test.rb].each do |f|
      assert File.exist?(File.join(APP, f)), f
    end
    assert_match "Rusp.use RequestStamp.new", File.read(File.join(APP, "config/application.rb"))
    assert_match "attributes :id, :name, :price", File.read(File.join(APP, "app/resources/product_resource.rb"))
    assert_match "def initialize(label:, tone:)", File.read(File.join(APP, "app/components/badge_component.rb"))
  end

  # Every command says how long it took, as its last line on standard error:
  # stdout (piped, --json) carries the command's own output alone.
  def test_a3_every_command_says_how_long_it_took
    env = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_NESTED" => nil }
    out, err, st = Open3.capture3(env, RUSP, "generate", "controller", "Timing", "show", chdir: APP)
    assert st.success?, out + err
    assert_match(/^done in \d+(ms|\.\d+s)\n\z/, err)
    refute_match(/done in|failed after/, out)
    _out, err, st = Open3.capture3(env, RUSP, "nosuchcommand", chdir: APP)
    refute st.success?
    assert_match(/^failed after \d+(ms|\.\d+s)\n\z/, err)
    out, err, = Open3.capture3(env, RUSP, "check", "--json", chdir: APP)
    require "json"
    assert JSON.parse(out), "stdout is the JSON document alone"
    assert_match(/^(done in|failed after) /, err)
    rusp("destroy", "controller", "Timing")
  end

  # rusp test runs on Fluxpinel: nothing is compiled.
  def test_b_generated_tests_pass
    out, st = rusp("test")
    assert st.success?, out
    assert_match(/(\d+) runs, \d+ assertions, 0 failures, 0 errors/, out)
    assert_operator out[/(\d+) runs/, 1].to_i, :>=, 10
    refute File.exist?(File.join(APP, "build/test_shop"))
  end

  def test_c_failures_are_reported_with_file_and_line
    path = File.join(APP, "test/models/broken_test.rb")
    File.write(path, "class BrokenTest < Rusp::TestCase\n  def test_fails\n    x = 1\n    assert_equal 2, x\n  end\n\n" \
                     "  test \"raises\" do\n    raise ArgumentError, \"boom\"\n  end\nend\n")
    out, st = rusp("test", "test/models/broken_test.rb")
    refute st.success?
    assert_match "BrokenTest#test_fails [test/models/broken_test.rb:4]", out
    assert_match "Expected: 2", out
    assert_match "BrokenTest#test_raises", out
    assert_match "ArgumentError: boom", out
    assert_match "2 runs, 1 assertions, 1 failures, 1 errors", out
    out, st = rusp("test", "-n", "test_fails")
    assert_match "1 runs", out
    refute st.success?
  ensure
    File.delete(path) if File.exist?(path)
  end

  def test_d_db_tasks
    out, st = rusp("build")
    assert st.success?, out
    env = { "DATABASE_PATH" => File.join(WORK, "dev.sqlite3") }
    bin = File.join(APP, "bin/shop")
    run = ->(*a) { Open3.capture2e(env, bin, *a, chdir: APP) }
    out, = run.call("db:migrate")
    assert_match(/^== \d+ CreateProducts: migrating =+$/, out)
    assert_match(/^-- create_table\(:products\)\n   -> \d+\.\d{4}s$/, out)
    assert_match(/^== \d+ AddSkuToProducts: migrated \(\d+\.\d{4}s\) =+$/, out)
    out, = run.call("db:rollback")
    assert_match(/^== \d+ AddSkuToProducts: reverting =+$/, out)
    assert_match(/^-- remove_column\(:products, :sku\)$/, out)
    assert_match(/AddSkuToProducts: reverted/, out)
    out, = run.call("db:status")
    assert_match(/up\s+\d+\s+create products/, out)
    assert_match(/down\s+\d+\s+add sku to products/, out)
    out, = run.call("db:seed")
    assert_match "seeded 1", out
    assert_match PROBE_OUT, out # the gem's stdlib requires, compiled
    out, = run.call("db:reset")
    assert_match "dropped", out
    assert_match "seeded 1", out
    out, st = run.call("db:rollback", "STEP=2")
    assert st.success?, out
    out, = run.call("db:version")
    assert_match "Current version: 0", out
  end

  def test_e_credentials_and_runner
    editor = File.join(WORK, "editor.sh")
    mode = File.join(WORK, "editor-mode")
    File.write(editor, "#!/bin/sh\nruby -e 'print File.stat(ARGV[0]).mode & 0777' \"$1\" > #{mode}\n" \
                       "printf 'api_key: sk_123\\nsmtp:\\n  password: pw\\n' > \"$1\"\n")
    File.chmod(0o755, editor)
    out, st = rusp("credentials:edit", env: { "EDITOR" => editor })
    assert st.success?, out
    assert File.exist?(File.join(APP, "config/master.key"))
    # created private (O_EXCL, mode 600), not written then chmod'ed
    assert_equal 0o600, File.stat(File.join(APP, "config/master.key")).mode & 0o777
    assert_equal "384", File.read(mode), "the decrypted copy the editor opens is private" # 0o600
    refute_match "sk_123", File.read(File.join(APP, "config/credentials.yml.enc"))
    out, = rusp("credentials:show")
    assert_match "api_key: sk_123", out
    env = { "DATABASE_PATH" => File.join(WORK, "dev.sqlite3") }
    out, st = rusp("runner", "Rusp.migrate!; puts \"n=\#{Product.count} key=\#{Rusp.credentials[:api_key]} " \
                              "pw=\#{Rusp.credentials.dig(:smtp, :password)} argv=\#{ARGV.join('-')}\"", "x", "y", env: env)
    assert st.success?, out
    assert_match "n=0 key=sk_123 pw=pw argv=x-y", out
    out, = rusp("credentials:show", env: { "RUSP_MASTER_KEY" => "0" * 64 })
    assert_match "Perhaps you passed the wrong key?", out
  end

  # The same gem on Fluxpinel: Rusp's Digest, Base64 and SecureRandom,
  # no Spinel package loaded over them.
  def test_e2_a_gems_stdlib_requires_on_fluxpinel
    env = { "DATABASE_PATH" => File.join(WORK, "dev.sqlite3") }
    out, st = rusp("runner", "puts Stdprobe.check; puts $LOADED_FEATURES.grep(%r{/packages/(digest|base64|securerandom)/}).size", env: env)
    assert st.success?, out
    assert_match "#{PROBE_OUT}\n0\n", out
  end

  # rusp console: IRB on Fluxpinel with the app's models (skipped where
  # Fluxpinel is not built).
  def test_e3_console
    spinel = File.read(File.join(ROOT, "cli/config.rb"))[/SPINEL = "(.*)"/, 1].to_s
    interp = ENV["RUSP_INTERPRETER"] || File.join(File.dirname(spinel), "fluxpinel/build/fluxpinel")
    skip "Fluxpinel is not built" unless File.exist?(interp)
    env = { "RUSP_SKIP_SPINEL_CHECK" => "1", "DATABASE_PATH" => File.join(WORK, "console.sqlite3") }
    console = lambda do |input, *args|
      out, st = Open3.capture2e(env, RUSP, "console", *args, stdin_data: input, chdir: APP)
      assert st.success?, out
      out
    end
    out = console.call("Rusp.migrate!\nProduct.create!(name: \"Kept\", price: 2).name\nProduct.count\n")
    assert_match "Loading development environment", out
    refute_match "Switch to inspect mode", out # (IRB's notice when stdin is not a terminal)
    assert_match(/^"Kept"\n1\n/, out) # (the results, without the input echoed)
    out = console.call("Product.create!(name: \"Gone\", price: 1)\nProduct.where(name: \"Gone\").count\n" \
                       "app.get \"/products\"\napp.body.include?(\"Gone\")\n", "--sandbox")
    assert_match "rolled back on exit", out
    assert_match(/^1\n200\ntrue\n/, out) # the count, app.get's status, the body has the row
    out = console.call("Product.pluck(:name)\n", "-e", "development")
    assert_match(/\["Kept"\]/, out) # the sandboxed row was rolled back
    # a relation answers Array methods from its records; a column name on it
    # is a NoMethodError naming the model's relation, at the input's line
    # and its inspect is #<ActiveRecord::Relation [...]>
    out = console.call("products = Product.all\nproducts[0].name\nproducts[-1..].size\nproducts[5]\nProduct.all\nproducts.name\n")
    assert_match(/^"Kept"\n1\nnil\n#<ActiveRecord::Relation \[#<Product id: \d+, name: "Kept", [^\]]*>\]>\n/, out)
    assert_match(/^\(irb\):6:in '<main>': undefined method 'name' for an instance of Product::ActiveRecord_Relation \(NoMethodError\)$/, out)
  end

  # IRB as a terminal starts it (TEST_IRB_FORCE_INTERACTIVE: its completor
  # is built): the regexp completor, no gem of the machine's Ruby (whose
  # repl_type_completor loaded rbs, whose `require "digest/sha2"` met
  # Rusp's Digest: "SHA256 is not a class"), and a `require "digest/sha2"`
  # after Rusp booted gets Rusp's Digest with CRuby's API.
  def test_e4_console_completor_and_stdlib_requires
    spinel = File.read(File.join(ROOT, "cli/config.rb"))[/SPINEL = "(.*)"/, 1].to_s
    interp = ENV["RUSP_INTERPRETER"] || File.join(File.dirname(spinel), "fluxpinel/build/fluxpinel")
    skip "Fluxpinel is not built" unless File.exist?(interp)
    env = { "RUSP_SKIP_SPINEL_CHECK" => "1", "DATABASE_PATH" => File.join(WORK, "console.sqlite3"),
            "TEST_IRB_FORCE_INTERACTIVE" => "1", "TERM" => "xterm", "IRB_COMPLETOR" => nil }
    input = "puts IRB.conf[:COMPLETOR].inspect\nputs ENV[\"GEM_PATH\"].inspect\n" \
            "require \"digest/sha2\"\nputs Digest::SHA2.new(256).update(\"ab\").update(\"c\").hexdigest\n" \
            "puts $LOADED_FEATURES.grep(%r{/packages/digest/}).size\n" \
            "puts \"tools=\#{$LOAD_PATH.grep(/rusp_(linter|lsp|console)/).size}\"\nexit\n"
    out, st = Open3.capture2e(env, RUSP, "console", stdin_data: input, chdir: APP)
    assert st.success?, out
    refute_match "is not a class", out
    refute_match "TypeCompletor", out
    assert_match(/^:regexp\r?$/, out)
    assert_match(/^""\r?$/, out) # GEM_PATH: nothing of the machine's Ruby
    assert_match "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", out
    assert_match(/^0\r?$/, out)
    # the gems of the last resolution, said nothing of; no development tool in the app
    refute_match(/^\s*gems\s/, out)
    assert_match "tools=0", out
  end

  def test_f_destroy
    rusp("destroy", "job", "Restock")
    rusp("destroy", "scaffold", "Product")
    refute File.exist?(File.join(APP, "app/models/product.rb"))
    refute File.exist?(File.join(APP, "app/views/products"))
    refute File.exist?(File.join(APP, "test/controllers/products_controller_test.rb"))
    refute File.exist?(File.join(APP, "test/system/products_test.rb"))
    refute File.exist?(File.join(APP, "app/jobs/restock_job.rb"))
    assert Dir.exist?(File.join(APP, "app/jobs")), "standard directories stay"
    refute_match "resources :products", File.read(File.join(APP, "config/routes.rb"))
  end

  def test_f2_policy_generator_and_destroying_the_rest
    rusp("generate", "resource", "Supplier", "name:string")
    assert File.exist?(File.join(APP, "app/controllers/suppliers_controller.rb"))
    assert File.exist?(File.join(APP, "app/models/supplier.rb"))
    assert_match "resources :suppliers", File.read(File.join(APP, "config/routes.rb"))
    rusp("generate", "notification", "RestockNeeded")
    rusp("generate", "listener", "StockCounter", "stock.changed")
    assert_match "class RestockNeeded < Rusp::Notification", File.read(File.join(APP, "app/notifications/restock_needed.rb"))
    assert_match 'listen "stock.changed"', File.read(File.join(APP, "app/listeners/stock_counter.rb"))
    out, = rusp("generate", "policy", "Product")
    assert_match "create  app/policies/application_policy.rb", out
    assert_match "class ProductPolicy < ApplicationPolicy", File.read(File.join(APP, "app/policies/product_policy.rb"))
    assert File.exist?(File.join(APP, "test/policies/product_policy_test.rb"))
    %w[policy:Product notification:RestockNeeded listener:StockCounter middleware:RequestStamp component:Badge live:Clock
       serializer:Product validator:Sku integration_test:Storefront system_test:Browsing resource:Supplier].each do |kn|
      k, n = kn.split(":")
      rusp("destroy", k, n)
    end
    %w[app/policies/product_policy.rb app/notifications/restock_needed.rb app/listeners/stock_counter.rb app/middleware/request_stamp.rb
       app/components/badge_component.rb app/live/clock_live.rb app/resources/product_resource.rb
       app/validators/sku_validator.rb test/system/browsing_test.rb app/controllers/suppliers_controller.rb].each do |f|
      refute File.exist?(File.join(APP, f)), f
    end
    refute_match "RequestStamp", File.read(File.join(APP, "config/application.rb"))
    refute_match "resources :suppliers", File.read(File.join(APP, "config/routes.rb"))
  end

  def test_g_doctor_and_help
    # doctor is rusp check (--fix compiles what is missing, like the shared SQLite)
    out, st = rusp("doctor", "--fix", env: { "PORT" => ((ENV["RUSP_TEST_PORT"] || "8590").to_i + 9).to_s })
    assert st.success?, out
    assert_match(/(?:✓|ok)\s+spinel\s/, out)
    assert_match(/(?:✓|ok)\s+sqlite\s/, out)
    assert_match "No problems found", out
    out, = rusp("help", "test")
    assert_match "rusp test [FILE[:LINE]", out
    out, = rusp("db:rollback", "--help")
    assert_match "STEP=n", out
    _out, st = rusp("no-such-command")
    refute st.success?
  end

  # An app command run from a folder inside the app works on the app, as
  # in its root (cli/app_root.rb); a path argument is read from the folder
  # it was typed in. Outside any app: what was looked for, and `rusp new`.
  def test_g2_app_commands_from_a_subfolder
    out, st = rusp("routes", dir: File.join(APP, "app/controllers"))
    assert st.success?, out
    refute_match(/^\s*gems\s/, out) # (only rusp build resolves and lists the gems)
    assert_match "Controller#Action", out
    path = File.join(APP, "app/models/linty.rb")
    File.write(path, "class Linty\n  def x = eval(\"1\")\nend\n")
    out, = rusp("lint", "linty.rb", dir: File.join(APP, "app/models")) # (app/models/linty.rb from the app's folder)
    assert_match "app/models/linty.rb:2: spinel/eval", out
    File.delete(path)
    out, st = rusp("generate", "job", "Subfolder", dir: File.join(APP, "app/models"))
    assert st.success?, out
    assert File.exist?(File.join(APP, "app/jobs/subfolder_job.rb")), out
    refute Dir.exist?(File.join(APP, "app/models/app")), "nothing generated in the subfolder"
    out, st = rusp("routes", dir: WORK)
    refute st.success?
    assert_match "not in a Rusp app: no config/routes.rb (or one-file app.rb) in #{File.realpath(WORK)} or any folder above it", out
    assert_match "`rusp new NAME` creates an app", out
  ensure
    File.delete(path) if path && File.exist?(path)
    rusp("destroy", "job", "Subfolder")
  end

  # A generator's name is checked before anything is written: a field
  # (the name forgotten), a setting, a keyword, a class Ruby has.
  def test_g3_generator_names_are_checked_first
    before = Dir.glob(File.join(APP, "**/*"), File::FNM_DOTMATCH).reject { |f| f.include?("/build/") || f.include?("/log/") || f.include?("/tmp/") }.sort
    [%w[model title:string body:text], %w[scaffold title:string], %w[migration a=b], %w[controller class index],
     %w[job Object], %w[mailer 9lives], %w[channel title:string], %w[resource name:string], %w[admin x:y]].each do |args|
      out, st = rusp("generate", *args)
      refute st.success?, "generate #{args.join(" ")}: #{out}"
      assert_match "generate #{args[0]}: `#{args[1]}` is not a valid name", out
      assert_match "  rusp generate #{args[0]} ", out
    end
    out, = rusp("generate", "model", "title:string", "body:text")
    assert_match "it looks like a field (NAME:TYPE); the name comes first, then the fields", out
    assert_match "rusp generate model Article title:string body:text", out
    after = Dir.glob(File.join(APP, "**/*"), File::FNM_DOTMATCH).reject { |f| f.include?("/build/") || f.include?("/log/") || f.include?("/tmp/") }.sort
    assert_equal before, after, "nothing written"
    out, st = rusp("destroy", "model", "title:string")
    refute st.success?
    assert_match "destroy model: `title:string` is not a valid name", out
    # files an older Rusp generated under such a name are still removed
    File.write(File.join(APP, "app/models/title:string.rb"), "class Title:string < ApplicationRecord\nend\n")
    out, st = rusp("destroy", "model", "title:string")
    assert st.success?, out
    refute File.exist?(File.join(APP, "app/models/title:string.rb"))
  end

  # The db: tasks load the models and migrations without the Gemfile's
  # gems (nothing resolved, no gems line); an app error that stops a
  # command is reported with the app's file and line, the code and a
  # hint, and --trace gives the raw backtrace.
  def test_g4_db_tasks_without_gems_and_app_errors_reported
    env = { "DATABASE_PATH" => File.join(WORK, "dev.sqlite3") }
    out, st = rusp("db:status", env: env)
    assert st.success?, out
    refute_match(/^\s*gems\s/, out)
    assert_match "Migration ID", out
    refute_match "stdprobe", File.read(File.join(APP, "build/db_main.rb"))
    path = File.join(APP, "app/models/broken.rb")
    File.write(path, "class Broken < ApplicationRecord\n  validates :name, presence: true\n  NOPE.call\nend\n")
    out, st = rusp("db:migrate", env: env)
    refute st.success?
    assert_match "rusp: NameError: uninitialized constant Broken::NOPE", out
    assert_match "  app/models/broken.rb:3\n", out
    assert_match(/^  > 3 \|   NOPE\.call$/, out)
    assert_match(/^    2 \|   validates :name/, out)
    assert_match "hint: Broken::NOPE is not defined", out
    refute_match "build/", out
    out, = rusp("runner", "puts 1", "--trace", env: env)
    assert_match "build/models/broken.rb:3", out # --trace: Ruby's own backtrace
    out, = rusp("db:status", env: env.merge("RUSP_TRACE" => "1"))
    assert_match "build/db_main.rb", out
  ensure
    File.delete(path) if path && File.exist?(path)
  end

  # A generator whose migration's name is taken stops before it writes
  # anything (--force replaces that migration, --skip keeps it); another
  # file that exists with other content is a conflict, kept, and fails the
  # command unless --skip.
  def test_g5_generators_and_existing_files
    out, st = rusp("generate", "scaffold", "Gadget", "name:string")
    assert st.success?, out
    first = Dir.glob(File.join(APP, "db/migrate/*_create_gadgets.rb"))
    assert_equal 1, first.size
    model = File.read(File.join(APP, "app/models/gadget.rb"))
    out, st = rusp("generate", "scaffold", "Gadget", "name:string", "size:integer")
    refute st.success?
    assert_match "Another migration is already named create_gadgets: db/migrate/#{File.basename(first[0])}. " \
                 "Use --force to replace this migration or --skip to ignore conflicted file.", out
    assert_equal first, Dir.glob(File.join(APP, "db/migrate/*_create_gadgets.rb"))
    assert_equal model, File.read(File.join(APP, "app/models/gadget.rb")), "nothing written"
    out, st = rusp("generate", "scaffold", "Gadget", "name:string", "--skip")
    assert st.success?, out
    assert_match "identical  app/models/gadget.rb", out
    assert_match "skip  db/migrate/#{File.basename(first[0])} (another migration is named create_gadgets)", out
    out, st = rusp("generate", "controller", "Gadgets", "index")
    refute st.success?
    assert_match "conflict  app/controllers/gadgets_controller.rb", out
    assert_match "already exist with other content and were left as they are", out
    out, st = rusp("generate", "scaffold", "Gadget", "name:string", "size:integer", "--force")
    assert st.success?, out
    assert_match "remove  db/migrate/#{File.basename(first[0])}", out
    now = Dir.glob(File.join(APP, "db/migrate/*_create_gadgets.rb"))
    assert_equal 1, now.size
    # (the new migration's own: within the same second as the first it has the
    # same version, so its content says it was replaced)
    assert_match "size", File.read(now[0])
  ensure
    rusp("destroy", "scaffold", "Gadget")
  end

  # create_table on a table that exists stops the migration, with the
  # migration's file and line; if_not_exists: true leaves the table.
  def test_g6_create_table_on_an_existing_table
    env = { "DATABASE_PATH" => File.join(WORK, "tables.sqlite3") }
    a = File.join(APP, "db/migrate/20991230000000_create_widgets.rb")
    b = File.join(APP, "db/migrate/20991231000000_create_widgets_again.rb")
    File.write(a, "class CreateWidgets < ActiveRecord::Migration[8.1]\n  def change\n    create_table :widgets do |t|\n      t.string :name\n    end\n  end\nend\n")
    File.write(b, "class CreateWidgetsAgain < ActiveRecord::Migration[8.1]\n  def change\n    create_table :widgets do |t|\n      t.string :name\n    end\n  end\nend\n")
    out, st = rusp("db:migrate:up", "VERSION=20991230000000", env: env)
    assert st.success?, out
    out, st = rusp("db:migrate:up", "VERSION=20991231000000", env: env)
    refute st.success?
    assert_match "table \"widgets\" already exists", out
    assert_match "db/migrate/20991231000000_create_widgets_again.rb:3", out
    assert_match "if_not_exists: true", out # (the hint)
    File.write(b, File.read(b).sub("create_table :widgets do", "create_table :widgets, if_not_exists: true do"))
    out, st = rusp("db:migrate:up", "VERSION=20991231000000", env: env)
    assert st.success?, out
  ensure
    [a, b].each { |f| File.delete(f) if f && File.exist?(f) }
  end

  # Colour and the Unicode marks: on a terminal in a UTF-8 locale, never in
  # a pipe, never with NO_COLOR / RUSP_NO_COLOR; ASCII in another locale.
  def test_h_colour_only_on_a_terminal
    tty = lambda do |env, *args|
      out = +""
      PTY.spawn({ "RUSP_SKIP_SPINEL_CHECK" => "1", "LANG" => "en_US.UTF-8", "LC_ALL" => nil, "NO_COLOR" => nil, "RUSP_NO_COLOR" => nil }.merge(env),
                RUSP, *args, chdir: WORK) do |r, _w, pid|
        begin
          r.each_line { |l| out << l }
        rescue Errno::EIO
          nil
        end
        Process.wait(pid)
      end
      out.force_encoding("UTF-8")
    end
    assert_match "\e[1mUsage:\e[0m", tty.call({}, "--help")
    refute_match "\e[", tty.call({ "NO_COLOR" => "1" }, "--help")
    refute_match "\e[", tty.call({ "RUSP_NO_COLOR" => "1" }, "--help")
    refute_match "\e[", rusp("--help", env: { "LANG" => "en_US.UTF-8" })[0]
    out = tty.call({ "NO_COLOR" => "1" }, "new", "colours")
    assert_match "╭─ Next steps", out
    assert_match(/\e\[1;32m +create\e\[0m  app\/models\/application_record\.rb/, tty.call({}, "new", "colours2"))
    out, = rusp("new", "plain", env: { "LANG" => "C", "LC_ALL" => nil, "LC_CTYPE" => nil }, dir: WORK)
    assert out.ascii_only?, out
    assert_match "+- Next steps", out
  end
end
