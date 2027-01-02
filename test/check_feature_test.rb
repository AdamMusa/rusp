# `rusp check`, end to end, on one scratch app changed step by step: a
# clean app passes; a Spinel-compilable gem (vendored, pure Ruby) passes; a
# C-extension gem, a gem that evaluates a String and app code that defines
# methods with run-time names fail together, each with the gem's name or
# the file and line; a bad config key is named with the closest one; a
# Spinel of another revision than rusp.lock fails. --json and the exit
# status are checked each time, and no binary is ever written.
#
#   SPINEL=/path/to/spinel ruby test/check_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
WORK = Dir.mktmpdir("rusp-check")
APP = File.join(WORK, "shop")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, env: {}, dir: APP)
  base = { "SPINEL" => SPINEL_BIN, "RUSP_SPINEL_UNLOCKED" => nil, "RUSP_SKIP_SPINEL_CHECK" => "1",
           "RUSP_CACHE_DIR" => File.join(WORK, "cache") }
  out, st = Open3.capture2e(base.merge(env), RUSP, *args, chdir: dir)
  [out.lines.reject { |l| l.include?("warning: inline RBS") }.join, st]
end

def check_json(env: {})
  out, st = rusp("check", "--json", env: env)
  [JSON.parse(out[/\{.*\}/m] || "{}"), st, out]
end

def write(rel, text)
  path = File.join(APP, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
end

def vendor_gem(name, version, files)
  dir = "vendor/gems/#{name}-#{version}"
  write("#{dir}/#{name}.gemspec", "Gem::Specification.new do |s|\n  s.name = #{name.dump}\n  s.version = #{version.dump}\n" \
                                  "  s.files = Dir[\"lib/**/*.rb\"]\n  s.require_paths = [\"lib\"]\nend\n")
  files.each { |rel, text| write("#{dir}/#{rel}", text) }
end

class CheckTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "Spinel is not installed (SPINEL=/path/to/spinel)" unless SPINEL_BIN
    skip "no bin/rusp (cli/build.sh)" unless File.executable?(RUSP)
    return if File.exist?(File.join(APP, "config/routes.rb"))
    out, st = rusp("new", "shop", dir: WORK)
    raise "rusp new failed:\n#{out}" unless st.success?
    # SQLite and the rest of the toolchain (Spinel is SPINEL here: --fix
    # installs nothing, it compiles SQLite if needed and checks the lock)
    out, st = rusp("check", "--fix")
    raise "rusp check --fix failed:\n#{out}" unless st.success?
  end

  def binaries
    Dir.glob(File.join(APP, "{bin/shop,tmp/rusp/shop*}")).reject { |f| f.end_with?(".rb") }
  end

  def test_a_a_clean_app_passes
    out, st = rusp("check")
    assert st.success?, out
    assert_match(/(?:✓|ok)\s+spinel\s.*the revision of rusp\.lock/, out)
    assert_match(/(?:✓|ok)\s+fluxpinel\s/, out)
    assert_match(/(?:✓|ok)\s+lock\s/, out)
    assert_match(/(?:✓|ok)\s+code\s/, out)
    assert_match "No problems found", out
    refute_match "The app builds.", out, "plain rusp check stops before Spinel: it cannot say the app builds"
    out, st = rusp("check", "--deep")
    assert st.success?, out
    assert_match "The app builds.", out
    data, st, raw = check_json
    assert st.success?, raw
    assert_equal true, data["ok"]
    assert_equal [], data["problems"]
    assert_equal %w[spinel fluxpinel cc sqlite lock gems config code], data["steps"].map { |s| s["name"] }
    assert_empty binaries, "rusp check writes no binary"
  end

  # A check never deletes or replaces what `rusp build` built (`rusp
  # doctor` is a check: one in an app removed bin/<app>, and the next run
  # rebuilt it from scratch).
  def test_a_b_a_check_leaves_the_built_binaries
    built = { "bin/shop" => "built server\n", "bin/shop-tasks" => "built tasks\n" }
    built.each { |rel, text| write(rel, text) }
    out, st = rusp("check", "--deep") # (Spinel's front end: the build's compile step, as far as it goes)
    assert st.success?, out
    built.each { |rel, text| assert_equal text, File.read(File.join(APP, rel)), "#{rel} after rusp check --deep" }
    out, st = rusp("doctor")
    assert st.success?, out
    built.each { |rel, text| assert_equal text, File.read(File.join(APP, rel)), "#{rel} after rusp doctor" }
  ensure
    built.each_key { |rel| FileUtils.rm_f(File.join(APP, rel)) }
  end

  # --fix (which `rusp upgrade` runs) gives an app Rusp's error pages: a
  # missing one is written, one still as an older `rusp new` wrote it is
  # replaced, one the app edited is kept.
  def test_a_c_fix_adds_the_error_pages
    legacy = "<!doctype html>\n<html lang=\"en\">\n<head>\n  <meta charset=\"utf-8\">\n  <meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" \
             "  <title>The page you were looking for doesn't exist (404)</title>\n  <style>body{font:16px/1.5 system-ui,sans-serif;max-width:600px;margin:80px auto;padding:0 20px;color:#1d1d1f}</style>\n" \
             "</head>\n<body>\n  <h1>The page you were looking for doesn't exist</h1>\n  <p>You may have mistyped the address or the page may have moved.</p>\n</body>\n</html>\n"
    write("public/404.html", legacy)
    write("public/500.html", "<p>our own 500</p>\n")
    FileUtils.rm_f(File.join(APP, "public/422.html"))
    out, st = rusp("check", "--fix")
    assert st.success?, out
    assert_match "error pages: wrote public/404.html, public/422.html", out
    assert_match "<span class=\"title\">Page not found</span>", File.read(File.join(APP, "public/404.html")), "the old page, replaced"
    assert_match "<span class=\"title\">The change you wanted was rejected</span>", File.read(File.join(APP, "public/422.html")), "the missing page, written"
    assert_equal "<p>our own 500</p>\n", File.read(File.join(APP, "public/500.html")), "an edited page is kept"
    out, st = rusp("check", "--fix")
    assert st.success?, out
    refute_match "error pages:", out, "nothing more to write"
  end

  def test_b_a_spinel_compilable_gem_passes
    vendor_gem("tinyfmt", "0.1.0", "lib/tinyfmt.rb" => "module Tinyfmt\n  def self.money(cents)\n    format(\"$%d.%02d\", cents / 100, cents % 100)\n  end\nend\n")
    write("Gemfile", "source \"https://rubygems.org\"\ngem \"rusp_sqlite\"\ngem \"tinyfmt\"\n")
    write("app/helpers/money_helper.rb", "require \"tinyfmt\"\n\nmodule MoneyHelper\n  def money(cents)\n    Tinyfmt.money(cents)\n  end\nend\n")
    out, st = rusp("check")
    refute st.success?, out
    assert_match "rusp.lock: does not pin tinyfmt (Gemfile)", out # no Gemfile.lock: the lock records the version
    out, st = rusp("check", "--fix")
    assert st.success?, out
    assert_match "rusp.lock: updated to match the Gemfile", out
    assert_match(/^gem tinyfmt 0\.1\.0$/, File.read(File.join(APP, "rusp.lock")))
    assert_match(/(?:✓|ok)\s+gems\s+1 gem resolved/, out)
    assert_empty binaries
  end

  def test_c_refused_gems_and_run_time_code_fail_together
    refused_gems_and_run_time_code
  ensure
    # whatever failed, the next tests get the app back as it was
    write("Gemfile", "source \"https://rubygems.org\"\ngem \"rusp_sqlite\"\ngem \"tinyfmt\"\n")
    FileUtils.rm_f(File.join(APP, "app/models/greeter.rb"))
    FileUtils.rm_f(File.join(APP, "app/controllers/calc_controller.rb"))
    FileUtils.rm_f(File.join(WORK, "greeter.rb"))
  end

  def refused_gems_and_run_time_code
    vendor_gem("fastparse", "1.2.0", "lib/fastparse.rb" => "module Fastparse\nend\n",
                                     "ext/fastparse/extconf.rb" => "require \"mkmf\"\ncreate_makefile(\"fastparse\")\n",
                                     "ext/fastparse/fastparse.c" => "void Init_fastparse(void) {}\n")
    vendor_gem("plugger", "0.2.0", "lib/plugger.rb" => "module Plugger\n  def self.run(code)\n    eval(code)\n  end\nend\n")
    write("Gemfile", "source \"https://rubygems.org\"\ngem \"rusp_sqlite\"\ngem \"tinyfmt\"\ngem \"fastparse\"\ngem \"plugger\"\n")
    write("app/controllers/calc_controller.rb", "class CalcController < ApplicationController\n  def show\n    blk = proc { 1 }\n    render plain: blk.binding.local_variables.size.to_s\n  end\nend\n")
    write("app/models/greeter.rb", "class Greeter\n  def self.add(name)\n    define_method(name) { \"hello\" }\n  end\nend\n\nGreeter.add(ENV[\"GREETING\"].to_s)\n")
    out, st = rusp("check")
    refute st.success?, out
    assert_match(/(?:✗|FAIL)\s+gems\s+2 problems/, out)
    assert_match(/fastparse.*C extension/, out)
    assert_match(%r{vendor/gems/plugger-0\.2\.0/lib/plugger\.rb:3: .*plugger 0\.2\.0: eval}, out)
    # (a model: the build's own model step refuses it before Spinel sees it)
    assert_match(%r{app/models/greeter\.rb:\d+: .*define_method}, out)
    # without the model: Spinel's own refusal of the controller, file:line:
    # construct (why) -- Spinel's analysis runs with --deep only
    File.rename(File.join(APP, "app/models/greeter.rb"), File.join(WORK, "greeter.rb"))
    out2, = rusp("check")
    refute_match "calc_controller", out2 # (the refused gems still fail it)
    assert_match "rusp check --deep", out2
    out2, st2 = rusp("check", "--deep")
    refute st2.success?, out2
    assert_match(%r{app/controllers/calc_controller\.rb:4: binding \(a call Spinel does not compile\)}, out2)
    assert_match "fix: pass the values explicitly", out2
    File.rename(File.join(WORK, "greeter.rb"), File.join(APP, "app/models/greeter.rb"))
    FileUtils.rm_f(File.join(APP, "app/controllers/calc_controller.rb"))
    data, st, raw = check_json
    refute st.success?, raw
    assert_equal false, data["ok"]
    gems = data["problems"].select { |p| p["category"] == "gems" }
    assert_equal %w[fastparse plugger], gems.map { |p| p["gem"] }.sort, raw
    plug = gems.find { |p| p["gem"] == "plugger" }
    assert_equal 3, plug["line"]
    code = data["problems"].find { |p| p["category"] == "code" }
    refute_nil code, raw
    assert_equal "app/models/greeter.rb", code["file"]
    assert_kind_of Integer, code["line"]
    assert_match "define_method", code["message"]
    assert_empty binaries
    # `rusp build` stops on the same refusal and prints it the same way
    write("Gemfile", "source \"https://rubygems.org\"\ngem \"rusp_sqlite\"\ngem \"tinyfmt\"\n")
    out, st = rusp("build")
    refute st.success?
    assert_match(%r{app/models/greeter\.rb:\d+: .*define_method}, out)
    FileUtils.rm_f(File.join(APP, "app/models/greeter.rb"))
  end

  def test_d_a_bad_config_key_is_named
    path = File.join(APP, "config/database.yml")
    had = File.exist?(path) # (rusp new writes none for SQLite, the default)
    saved = had ? File.read(path) : "development:\n  adapter: sqlite3\n  database: db/development.sqlite3\n"
    File.write(path, saved.sub(/^(\s+)adapter:/) { "#{$1}adaptor:" })
    out, st = rusp("check")
    refute st.success?, out
    assert_match(%r{config/database\.yml:\d+: \w+: unknown key `adaptor`}, out)
    assert_match "did you mean `adapter`?", out
    File.write(path, saved)
  end

  def test_e_a_lock_mismatch_fails
    fake = File.join(WORK, "spinel-other")
    File.write(fake, "#!/bin/sh\nif [ \"$1\" = \"-v\" ]; then echo \"spinel 2026 (deadbee12) [cc]\"; exit 0; fi\nexec #{SPINEL_BIN.dump} \"$@\"\n")
    File.chmod(0o755, fake)
    out, st = rusp("check", env: { "SPINEL" => fake })
    refute st.success?, out
    assert_match(/(?:✗|FAIL)\s+spinel\s+Spinel mismatch: this app is locked to Spinel \h{12} \(rusp\.lock\), but the Spinel in use is deadbee12/, out)
    assert_match(/(?:-|skip)\s+code\s/, out)
    data, = check_json(env: { "SPINEL" => fake })
    assert_equal "spinel", data["problems"].first["category"]
    assert_equal "deadbee12", data["spinel"]["active"]
    # and clean again with the locked Spinel
    out, st = rusp("check")
    assert st.success?, out
  end
end
