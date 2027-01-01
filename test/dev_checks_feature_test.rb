# One checker over every file a Rusp app needs, black-box: a fresh `rusp
# new` app with a scaffold, a broken file of each kind saved in turn, and
# the same error from the language server's checks (`lsp.rb --check`, what
# the editor underlines), `rusp lint` and the console of a running `rusp
# server` (which also blocks the pages until the file is fixed).
#
#   ruby test/dev_checks_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "net/http"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-devchecks")
APP = File.join(WORK, "shop")
PORT = (ENV["RUSP_TEST_PORT"] || (8950 + rand(40))).to_i
LOG = File.join(WORK, "server.log")
ENVS = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_ENV" => nil, "PORT" => PORT.to_s }.freeze

def sh(*args)
  out, st = Open3.capture2e(ENVS, *args, chdir: APP)
  [out, st.success?]
end

out, st = Open3.capture2e(ENVS, RUSP, "new", "shop", chdir: WORK)
raise "rusp new failed:\n#{out}" unless st.success?
o, ok = sh(RUSP, "generate", "scaffold", "Product", "name:string", "price:integer")
raise o unless ok
o, ok = sh(RUSP, "db:migrate")
raise o unless ok

SERVER = Process.spawn(ENVS, RUSP, "server", chdir: APP, out: LOG, err: [:child, :out], pgroup: true)
Minitest.after_run do
  begin
    Process.kill("TERM", -SERVER)
    Timeout.timeout(20) { Process.wait(SERVER) }
  rescue StandardError
    Process.kill("KILL", -SERVER) rescue nil
  end
  FileUtils.rm_rf(WORK) unless ENV["RUSP_DEVCHECKS_KEEP"]
end

def get(path)
  Net::HTTP.start("127.0.0.1", PORT, read_timeout: 60) { |h| h.get(path, { "Accept" => "text/html" }) }
end

def wait_for(what, timeout = 180)
  deadline = Time.now + timeout
  loop do
    v = begin
      yield
    rescue StandardError
      nil
    end
    return v if v
    raise "#{what} never happened; server log:\n#{File.read(LOG)[-3000..]}" if Time.now > deadline
    sleep 0.5
  end
end

wait_for("the server answering", 600) { get("/products").code == "200" }

# [kind, file, what to write (nil: delete the file afterwards), the text the error carries]
CASES = [
  ["model", "app/models/product.rb", ->(t) { t.sub("class Product < ApplicationRecord\n", "class Product < ApplicationRecord\n  def probe_model\n    pricee_total(1)\n  end\n") }, "pricee_total"],
  ["migration", "db/migrate/20990101000000_probe_data.rb", ->(_) { "class ProbeData < Rusp::Migration\n  def change\n  end\n\n  def probe_never_run\n    Product.fnd_all\n  end\nend\n" }, "fnd_all"],
  ["test", "test/models/probe_test.rb", ->(_) { "require \"test_helper\"\n\nclass ProbeTest < Rusp::TestCase\n  def test_probe\n    Product.fnd_test\n  end\nend\n" }, "fnd_test"],
  ["view", "app/views/products/index.html.erb", ->(t) { t + "\n<%= @products.first.nmae %>\n<%= Product.fnd_view %>\n" }, "fnd_view"],
  ["image", "app/views/products/show.html.erb", ->(t) { t + "\n<%= image_tag \"probe-missing.png\" %>\n" }, "probe-missing.png"],
  ["stimulus", "app/views/products/new.html.erb", ->(t) { t + "\n<div data-controller=\"probe-ghost\"></div>\n" }, "probe-ghost"],
  ["yaml", "config/probe.yml", ->(_) { "development:\n  name: shop\n    port: 1\n" }, "a mapping under a key that already has a value"],
  ["javascript", "app/javascript/probe.js", ->(_) { "export function probe() {\n  if (true) {\n    return 1\n}\n" }, "is never closed"],
  ["stylesheet", "app/assets/stylesheets/probe.css", ->(_) { ".probe { background: url(\"probe-gone.png\") }\n" }, "probe-gone.png"],
  ["credentials", "app/controllers/products_controller.rb", ->(t) { t.sub("  def index\n", "  def index\n    Rusp.credentials.probe_secret\n") }, "probe_secret"]
].freeze

class DevChecksTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def test_00_model = check_case(0)
  def test_01_migration = check_case(1)
  def test_02_test = check_case(2)
  def test_03_view = check_case(3)
  def test_04_image = check_case(4)
  def test_05_stimulus = check_case(5)
  def test_06_yaml = check_case(6)
  def test_07_javascript = check_case(7)
  def test_08_stylesheet = check_case(8)
  def test_09_credentials = check_case(9)

  def check_case(i)
    kind, rel, make, text = CASES[i]
    path = File.join(APP, rel)
    before = File.exist?(path) ? File.read(path) : nil
    File.write(path, make.call(before.to_s))
    begin
      # the language server's checks (the editor's diagnostics), from its
      # sources as `rusp server` runs them where the binary isn't built
      lsp, = sh("ruby", "-E", "UTF-8:UTF-8", "-r", File.join(ROOT, "cli/stubs"), "-e", "RUSP_LSP_INTERPRETED = true; load ARGV.shift",
                File.join(ROOT, "gems/rusp_lsp/lsp.rb"), "--check", APP, "--warnings", "--home", ROOT)
      assert_match(/#{Regexp.escape(rel)}:\d+:\d+: error: .*#{Regexp.escape(text)}/, lsp, "rusp lsp --check (#{kind})")
      # rusp lint on that file
      lint, = sh(RUSP, "lint", rel)
      assert_match(/#{Regexp.escape(rel)}:\d+: .*#{Regexp.escape(text)}/, lint, "rusp lint (#{kind})")
      # rusp server's console, and the page it blocks
      line = wait_for("the #{kind} error in the console") { File.read(LOG).lines.find { |l| l.include?("error  #{rel}:") && l.include?(text) } }
      assert line, kind
      r = wait_for("the #{kind} error page", 60) { x = get("/products"); x.code == "500" && (x.body.include?(rel) || x.body.include?(text)) ? x : nil }
      assert_equal "500", r.code
    ensure
      before.nil? ? FileUtils.rm_f(path) : File.write(path, before)
    end
    wait_for("the #{kind} fix serving") { get("/products").code == "200" }
  end
end
