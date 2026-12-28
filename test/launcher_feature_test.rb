# The gem launcher (exe/rusp) and its per-user cache, which holds the
# program it runs: a cache directory another user can write to, or one
# reached through a symbolic link, must never be used as it is. Runs the
# launcher from this checkout with a stand-in Spinel (a script that only
# records that it ran), so nothing is compiled.
#
#   ruby test/launcher_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)

class LauncherTest < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("rusp-launcher")
    @mark = File.join(@dir, "spinel-ran")
    @spinel = File.join(@dir, "spinel")
    File.write(@spinel, "#!/bin/sh\ntouch #{@mark}\nexit 1\n")
    File.chmod(0o755, @spinel)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def launch(cache)
    Open3.capture2e({ "SPINEL" => @spinel, "RUSP_CACHE_DIR" => cache, "XDG_CACHE_HOME" => nil },
                    RbConfig.ruby, File.join(ROOT, "exe/rusp"), "new", "x", chdir: @dir)
  end

  def test_a_world_writable_cache_is_made_private
    cache = File.join(@dir, "shared-cache")
    Dir.mkdir(cache)
    File.chmod(0o777, cache)
    _out, = launch(cache)
    assert File.exist?(@mark), "the stand-in Spinel was run"
    assert_equal 0o700, File.stat(cache).mode & 0o777, "the cache is tightened to 0700"
    Dir.glob(File.join(cache, "cli-*")).each { |d| assert_equal 0o700, File.stat(d).mode & 0o777 }
  end

  def test_b_a_symlinked_cache_is_refused
    real = File.join(@dir, "elsewhere")
    Dir.mkdir(real)
    link = File.join(@dir, "linked-cache")
    File.symlink(real, link)
    out, st = launch(link)
    refute st.success?
    assert_match(/symbolic link; refusing/, out)
    refute File.exist?(@mark), "nothing was compiled into it"
  end

  def test_c_a_new_cache_is_private
    cache = File.join(@dir, "a", "b", "cache")
    launch(cache)
    assert_equal 0o700, File.stat(cache).mode & 0o777
  end

  # `rusp upgrade` to a version whose framework ships the development gems
  # adds those an app's Gemfile does not name (an app made before then has
  # no development group, and `rusp console` / `rusp lint` ask for the
  # line); going back before that version takes them out again. The
  # launcher's own edit (upgrade_edits), run on Gemfiles of each shape.
  def gemfile_after(text, v)
    File.write(File.join(@dir, "Gemfile"), text)
    script = <<~'RUBY'
      launcher = ARGV[0]
      src = File.read(launcher, encoding: "UTF-8").sub(/^RuspLauncher\.main\(ARGV\)\s*\z/, "")
      eval(src, TOPLEVEL_BINDING, launcher)
      e = RuspLauncher.upgrade_edits(ARGV[1], "0" * 40, "").find { |f, _, _| f == "Gemfile" }
      print(e ? e[2] : File.read("Gemfile"))
    RUBY
    out, st = Open3.capture2e(RbConfig.ruby, "-e", script, File.join(ROOT, "exe/rusp"), v, chdir: @dir)
    assert st.success?, out
    out
  end

  def test_d_upgrade_adds_the_development_gems
    old = "gem \"rusp\", \"0.1.0.alpha2\"\ngem \"rusp_sqlite\"\n"
    assert_equal "gem \"rusp\", \"0.1.0.alpha3\"\ngem \"rusp_sqlite\", \"0.1.0.alpha3\"\n\n" \
                 "group :development do\n  gem \"rusp_linter\"\n  gem \"rusp_console\"\nend\n", gemfile_after(old, "0.1.0.alpha3")
    # into the development group there is, and only what it lacks
    grouped = "gem \"rusp_sqlite\"\n\ngroup :development do\n  gem \"rusp_console\"\n  gem \"web\"\nend\n"
    assert_equal "gem \"rusp_sqlite\", \"0.1.0.alpha3\"\n\ngroup :development do\n  gem \"rusp_linter\"\n" \
                 "  gem \"rusp_console\", \"0.1.0.alpha3\"\n  gem \"web\"\nend\n", gemfile_after(grouped, "0.1.0.alpha3")
    # back before the development gems: their lines go
    assert_equal "gem \"rusp_sqlite\", \"0.1.0.alpha2\"\n\ngroup :development do\n  gem \"web\"\nend\n",
                 gemfile_after(grouped, "0.1.0.alpha2")
  end

  # `rusp upgrade` to a version whose new apps load Turbo adds the pin and
  # the import to an app on the import map that names Turbo nowhere, and
  # leaves alone one that chose (a comment, its own pin, turbo_include_tag).
  def turbo_after(files, v = "0.1.0.alpha4")
    files.each do |f, text|
      FileUtils.mkdir_p(File.dirname(File.join(@dir, f)))
      File.write(File.join(@dir, f), text)
    end
    script = <<~'RUBY'
      launcher = ARGV[0]
      src = File.read(launcher, encoding: "UTF-8").sub(/^RuspLauncher\.main\(ARGV\)\s*\z/, "")
      eval(src, TOPLEVEL_BINDING, launcher)
      RuspLauncher.turbo_edits(ARGV[1]).each { |f, _, text| print("== #{f}\n#{text}") }
    RUBY
    out, st = Open3.capture2e(RbConfig.ruby, "-e", script, File.join(ROOT, "exe/rusp"), v, chdir: @dir)
    assert st.success?, out
    out
  end

  APP_FILES = {
    "config/importmap.rb" => "# modules\npin \"application\"\npin \"@hotwired/stimulus\", to: \"stimulus.min.js\"\n",
    "app/javascript/application.js" => "// Loaded by every page.\nimport \"controllers\"\n",
    "app/views/layouts/application.html.erb" => "<head><%= javascript_importmap_tags %></head>\n"
  }.freeze

  def test_e_upgrade_turns_turbo_on_where_the_app_did_not_choose
    assert_equal "== config/importmap.rb\n# modules\npin \"application\"\n" \
                 "pin \"@hotwired/turbo-rails\", to: \"turbo.min.js\"          # Turbo 8, vendored with Rusp\n" \
                 "pin \"@hotwired/stimulus\", to: \"stimulus.min.js\"\n" \
                 "== app/javascript/application.js\n// Loaded by every page.\nimport \"@hotwired/turbo-rails\"\nimport \"controllers\"\n",
                 turbo_after(APP_FILES)
    assert_equal "", turbo_after(APP_FILES, "0.1.0.alpha3"), "before Turbo was the default"
  end

  def test_f_upgrade_leaves_an_app_that_chose
    assert_equal "", turbo_after(APP_FILES.merge("config/importmap.rb" => "pin \"application\"\n# No Turbo or Stimulus (rusp new --skip-hotwire)\n"))
    assert_equal "", turbo_after(APP_FILES.merge("config/importmap.rb" => "pin \"application\"\npin \"@hotwired/turbo\", to: \"turbo.min.js\"\n"))
    assert_equal "", turbo_after(APP_FILES.merge("app/views/layouts/application.html.erb" => "<%= turbo_include_tag %><%= javascript_importmap_tags %>\n"))
    assert_equal "", turbo_after(APP_FILES.merge("app/views/layouts/application.html.erb" => "<%= rusp_javascript_tag %>\n")), "no import map in a layout"
  end
end
