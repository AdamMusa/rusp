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
end
