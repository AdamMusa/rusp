# The facet command end to end, in a scratch app: new, generators (and
# the tests they write), `facet test` (passing and failing), build, the
# db: tasks, runner, credentials, destroy, doctor, help.
#
#   ruby test/cli_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
FACET = File.join(ROOT, "bin/facet")
WORK = Dir.mktmpdir("facet-cli")
APP = File.join(WORK, "shop")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def facet(*args, env: {}, dir: APP)
  out, st = Open3.capture2e({ "FACET_SKIP_SPINEL_CHECK" => "1" }.merge(env), FACET, *args, chdir: dir)
  [out.lines.reject { |l| l.include?("define_method") }.join, st]
end

out, st = facet("new", "shop", dir: WORK)
raise "facet new failed:\n#{out}" unless st.success?
facet("generate", "scaffold", "Product", "name:string", "price:integer", "available:boolean")
facet("generate", "migration", "AddSkuToProducts", "sku:string")
facet("generate", "mailer", "Orders", "confirmation")
facet("generate", "job", "Restock")
# the other generators; what they write is compiled and tested with the app
# below (resource, notification and listener, which add tables and SQL
# instrumentation the db: task checks would see, come later, in test_f2)
facet("generate", "middleware", "RequestStamp")
facet("generate", "component", "Badge", "label", "tone")
facet("generate", "live", "Clock")
facet("generate", "serializer", "Product", "id", "name", "price")
facet("generate", "validator", "Sku")
facet("generate", "integration_test", "Storefront")
facet("generate", "system_test", "Browsing")
File.write(File.join(APP, "db/seeds.rb"), "Product.create!(name: \"Seeded\", price: 3)\nputs \"seeded \#{Product.count}\"\n")

class CliTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def test_a_new_app_layout
    %w[Dockerfile .dockerignore test/test_helper.rb test/integration/pages_test.rb db/seeds.rb
       test/models/product_test.rb test/fixtures/products.yml test/integration/products_test.rb
       app/mailers/orders_mailer.rb test/mailers/orders_mailer_test.rb app/jobs/restock_job.rb].each do |f|
      assert File.exist?(File.join(APP, f)), f
    end
    assert_match "config/master.key", File.read(File.join(APP, ".gitignore"))
    mig = Dir.glob(File.join(APP, "db/migrate/*_add_sku_to_products.rb")).first
    assert_match "add_column :products, :sku, :string", File.read(mig)
  end

  def test_a2_more_generators
    %w[app/middleware/request_stamp.rb app/components/badge_component.rb app/components/badge_component.html.erb
       app/live/clock_live.rb app/live/clock_live.html.erb app/resources/product_resource.rb app/validators/sku_validator.rb
       test/integration/storefront_test.rb test/system/browsing_test.rb].each do |f|
      assert File.exist?(File.join(APP, f)), f
    end
    assert_match "Facet.use RequestStamp.new", File.read(File.join(APP, "config/app.rb"))
    assert_match "attributes :id, :name, :price", File.read(File.join(APP, "app/resources/product_resource.rb"))
    assert_match "def initialize(label:, tone:)", File.read(File.join(APP, "app/components/badge_component.rb"))
  end

  def test_b_generated_tests_pass
    out, st = facet("test")
    assert st.success?, out
    assert_match(/(\d+) runs, \d+ assertions, 0 failures, 0 errors/, out)
    assert_operator out[/(\d+) runs/, 1].to_i, :>=, 10
  end

  def test_c_failures_are_reported_with_file_and_line
    path = File.join(APP, "test/models/broken_test.rb")
    File.write(path, "class BrokenTest < Facet::TestCase\n  def test_fails\n    x = 1\n    assert_equal 2, x\n  end\n\n" \
                     "  test \"raises\" do\n    raise ArgumentError, \"boom\"\n  end\nend\n")
    out, st = facet("test", "test/models/broken_test.rb")
    refute st.success?
    assert_match "BrokenTest#test_fails [test/models/broken_test.rb:4]", out
    assert_match "Expected: 2", out
    assert_match "BrokenTest#test_raises", out
    assert_match "ArgumentError: boom", out
    assert_match "2 runs, 1 assertions, 1 failures, 1 errors", out
    out, st = facet("test", "-n", "test_fails")
    assert_match "1 runs", out
    refute st.success?
  ensure
    File.delete(path) if File.exist?(path)
  end

  def test_d_db_tasks
    out, st = facet("build")
    assert st.success?, out
    env = { "DATABASE_PATH" => File.join(WORK, "dev.sqlite3") }
    bin = File.join(APP, "bin/shop")
    run = ->(*a) { Open3.capture2e(env, bin, *a, chdir: APP) }
    out, = run.call("db:migrate")
    assert_match "2 migration(s) applied", out
    out, = run.call("db:rollback")
    assert_match "rolled back", out
    assert_match "add sku to products", out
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
    File.write(editor, "#!/bin/sh\nprintf 'api_key: sk_123\\nsmtp:\\n  password: pw\\n' > \"$1\"\n")
    File.chmod(0o755, editor)
    out, st = facet("credentials:edit", env: { "EDITOR" => editor })
    assert st.success?, out
    assert File.exist?(File.join(APP, "config/master.key"))
    refute_match "sk_123", File.read(File.join(APP, "config/credentials.yml.enc"))
    out, = facet("credentials:show")
    assert_match "api_key: sk_123", out
    env = { "DATABASE_PATH" => File.join(WORK, "dev.sqlite3") }
    out, st = facet("runner", "Facet.migrate!; puts \"n=\#{Product.count} key=\#{Facet.credentials[:api_key]} " \
                              "pw=\#{Facet.credentials.dig(:smtp, :password)} argv=\#{ARGV.join('-')}\"", "x", "y", env: env)
    assert st.success?, out
    assert_match "n=0 key=sk_123 pw=pw argv=x-y", out
    out, = facet("credentials:show", env: { "FACET_MASTER_KEY" => "0" * 64 })
    assert_match "wrong master key", out
  end

  # facet console: IRB on Fluxpinel with the app's models (skipped where
  # Fluxpinel is not built).
  def test_e3_console
    spinel = File.read(File.join(ROOT, "cli/config.rb"))[/SPINEL = "(.*)"/, 1].to_s
    interp = ENV["FACET_INTERPRETER"] || File.join(File.dirname(spinel), "fluxpinel/build/fluxpinel")
    skip "Fluxpinel is not built" unless File.exist?(interp)
    env = { "FACET_SKIP_SPINEL_CHECK" => "1", "DATABASE_PATH" => File.join(WORK, "console.sqlite3") }
    console = lambda do |input, *args|
      out, st = Open3.capture2e(env, FACET, "console", *args, stdin_data: input, chdir: APP)
      assert st.success?, out
      out
    end
    out = console.call("Facet.migrate!\nProduct.create!(name: \"Kept\", price: 2).name\nProduct.count\n")
    assert_match "Loading development environment", out
    assert_match(/"Kept"\nProduct.count\n1\n/, out)
    out = console.call("Product.create!(name: \"Gone\", price: 1)\nProduct.where(name: \"Gone\").count\n" \
                       "app.get \"/products\"\napp.body.include?(\"Gone\")\n", "--sandbox")
    assert_match "rolled back on exit", out
    assert_match(/count\n1\n/, out)
    assert_match(%r{app.get "/products"\n200\n}, out)
    assert_match(/include\?\("Gone"\)\ntrue/, out)
    out = console.call("Product.pluck(:name)\n", "-e", "development")
    assert_match(/\["Kept"\]/, out) # the sandboxed row was rolled back
  end

  def test_f_destroy
    facet("destroy", "job", "Restock")
    facet("destroy", "scaffold", "Product")
    refute File.exist?(File.join(APP, "app/models/product.rb"))
    refute File.exist?(File.join(APP, "app/views/products"))
    refute File.exist?(File.join(APP, "test/integration/products_test.rb"))
    refute File.exist?(File.join(APP, "app/jobs/restock_job.rb"))
    assert Dir.exist?(File.join(APP, "app/jobs")), "standard directories stay"
    refute_match "resources :products", File.read(File.join(APP, "config/routes.rb"))
  end

  def test_f2_policy_generator_and_destroying_the_rest
    facet("generate", "resource", "Supplier", "name:string")
    assert File.exist?(File.join(APP, "app/controllers/suppliers_controller.rb"))
    assert File.exist?(File.join(APP, "app/models/supplier.rb"))
    assert_match "resources :suppliers", File.read(File.join(APP, "config/routes.rb"))
    facet("generate", "notification", "RestockNeeded")
    facet("generate", "listener", "StockCounter", "stock.changed")
    assert_match "class RestockNeeded < Facet::Notification", File.read(File.join(APP, "app/notifications/restock_needed.rb"))
    assert_match 'listen "stock.changed"', File.read(File.join(APP, "app/listeners/stock_counter.rb"))
    out, = facet("generate", "policy", "Product")
    assert_match "create  app/policies/application_policy.rb", out
    assert_match "class ProductPolicy < ApplicationPolicy", File.read(File.join(APP, "app/policies/product_policy.rb"))
    assert File.exist?(File.join(APP, "test/policies/product_policy_test.rb"))
    %w[policy:Product notification:RestockNeeded listener:StockCounter middleware:RequestStamp component:Badge live:Clock
       serializer:Product validator:Sku integration_test:Storefront system_test:Browsing resource:Supplier].each do |kn|
      k, n = kn.split(":")
      facet("destroy", k, n)
    end
    %w[app/policies/product_policy.rb app/notifications/restock_needed.rb app/listeners/stock_counter.rb app/middleware/request_stamp.rb
       app/components/badge_component.rb app/live/clock_live.rb app/resources/product_resource.rb
       app/validators/sku_validator.rb test/system/browsing_test.rb app/controllers/suppliers_controller.rb].each do |f|
      refute File.exist?(File.join(APP, f)), f
    end
    refute_match "RequestStamp", File.read(File.join(APP, "config/app.rb"))
    refute_match "resources :suppliers", File.read(File.join(APP, "config/routes.rb"))
  end

  def test_g_doctor_and_help
    out, st = facet("doctor", env: { "PORT" => ((ENV["FACET_TEST_PORT"] || "8590").to_i + 9).to_s })
    assert st.success?, out
    assert_match "ok    spinel", out
    assert_match "SQLite", out
    out, = facet("help", "test")
    assert_match "facet test [FILE[:LINE]", out
    out, = facet("db:rollback", "--help")
    assert_match "STEP=n", out
    _out, st = facet("no-such-command")
    refute st.success?
  end
end
