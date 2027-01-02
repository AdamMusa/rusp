# Tailwind CSS as tailwindcss-rails lays it out (cli/tailwind.rb), on an app
# `rusp new` writes, with a stand-in for the Tailwind CLI
# (TAILWINDCSS_INSTALL_DIR/tailwindcss: a script that logs its arguments
# and writes the output file). Runs `rusp build --sources` (the Ruby half
# of a build: no Spinel compile), so it needs neither Spinel nor Tailwind.
#
# Checks: the stylesheet is built into app/assets/builds/tailwind.css and
# embedded at /assets/tailwind.css, its source is not; an unchanged app
# does not run the CLI again, an edited view does; a Tailwind 3 app
# passes config/tailwind.config.js; without a CLI, a tailwind.css built
# before is served, and with none the build warns.
#
#   ruby test/tailwind_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "exe/rusp")
WORK = Dir.mktmpdir("rusp-tailwind")
Minitest.after_run { FileUtils.rm_rf(WORK) }

FAKE_CLI = <<~SH
  #!/bin/sh
  # a stand-in for the Tailwind CLI: logs its arguments, writes -o's file
  [ "$1" = "--help" ] && { echo "tailwindcss v${FAKE_MAJOR:-4}.0.0"; exit 0; }
  echo "$@" >> "$(dirname "$0")/calls.log"
  while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift;; esac; shift; done
  mkdir -p "$(dirname "$out")"
  echo ".built-by-fake{color:red}" > "$out"
SH

class TailwindFeatureTest < Minitest::Test
  def setup
    @app = File.join(WORK, "app#{name.hash.abs}")
    FileUtils.rm_rf(@app)
    out, st = Open3.capture2e(env, RbConfig.ruby, RUSP, "new", File.basename(@app), "--skip-auth", chdir: WORK)
    assert st.success?, out
    @bin = File.join(@app, "fakebin")
    FileUtils.mkdir_p(@bin)
    File.write(File.join(@bin, "tailwindcss"), FAKE_CLI)
    File.chmod(0o755, File.join(@bin, "tailwindcss"))
  end

  def env(extra = {})
    { "LANG" => "en_US.UTF-8", "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_GEM_PATH" => "" }.merge(extra)
  end

  def build(extra = { "TAILWINDCSS_INSTALL_DIR" => @bin })
    Open3.capture2e(env(extra), RbConfig.ruby, RUSP, "build", "--sources", chdir: @app)
  end

  def calls
    f = File.join(@bin, "calls.log")
    File.exist?(f) ? File.read(f).lines : []
  end

  def assets_rb
    File.read(File.join(@app, "tmp/rusp/assets.rb"))
  end

  def write(rel, text)
    FileUtils.mkdir_p(File.dirname(File.join(@app, rel)))
    File.write(File.join(@app, rel), text)
  end

  def test_tailwind_4_built_embedded_and_rebuilt_on_change
    write("app/assets/tailwind/application.css", "@import \"tailwindcss\";\n")
    out, st = build
    assert st.success?, out
    assert_match(/tailwind\s+app\/assets\/tailwind\/application\.css -> app\/assets\/builds\/tailwind\.css/, out)
    assert_equal ".built-by-fake{color:red}\n", File.read(File.join(@app, "app/assets/builds/tailwind.css"))
    assert_includes assets_rb, "\"/assets/tailwind.css\""
    refute_includes assets_rb, "tailwind/application.css" # the source is not served
    assert_equal 1, calls.size
    assert_includes calls[0], "--minify"
    assert_includes calls[0], "-i app/assets/tailwind/application.css -o app/assets/builds/tailwind.css"
    # nothing changed: the CLI does not run again
    out, st = build
    assert st.success?, out
    assert_equal 1, calls.size, out
    # a view changed: it runs again (a new class name may be in it)
    sleep 0.05
    write("app/views/pages/extra.html.erb", "<p class=\"text-red-500\">x</p>\n")
    out, st = build
    assert st.success?, out
    assert_equal 2, calls.size, out
  end

  def test_tailwind_3_passes_its_config
    write("app/assets/stylesheets/application.tailwind.css", "@tailwind base;\n")
    write("config/tailwind.config.js", "module.exports = { content: ['./app/views/**/*'] }\n")
    out, st = build("TAILWINDCSS_INSTALL_DIR" => @bin, "FAKE_MAJOR" => "3")
    assert st.success?, out
    assert_includes calls[0].to_s, "-i app/assets/stylesheets/application.tailwind.css -o app/assets/builds/tailwind.css -c config/tailwind.config.js"
  end

  def test_without_a_cli_a_built_stylesheet_is_served
    write("app/assets/tailwind/application.css", "@import \"tailwindcss\";\n")
    write("app/assets/builds/tailwind.css", ".prebuilt{}\n")
    none = { "TAILWINDCSS_INSTALL_DIR" => File.join(WORK, "nothing-here"), "PATH" => "/usr/bin:/bin", "RUSP_GEM_PATH" => "" }
    out, st = build(none)
    assert st.success?, out
    assert_match(/no Tailwind 4 CLI here: app\/assets\/builds\/tailwind\.css is served as it was built/, out)
    assert_includes assets_rb, "\"/assets/tailwind.css\""
    FileUtils.rm_f(File.join(@app, "app/assets/builds/tailwind.css"))
    out, st = build(none)
    assert st.success?, out
    assert_match(/warning: app\/assets\/tailwind\/application\.css: no Tailwind 4 CLI to build app\/assets\/builds\/tailwind\.css/, out)
  end
end
