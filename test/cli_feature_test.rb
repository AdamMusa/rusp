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
