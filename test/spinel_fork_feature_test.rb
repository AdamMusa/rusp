# The repository half of the Spinel pin, offline: a stand-in "fork" (a
# file:// git repository whose Makefile builds a tiny spinel that only
# answers -v) is pinned in an app's rusp.lock. `rusp spinel:install` clones
# it from there, not from RUSP_SPINEL_REPO's absence or the default, and
# records the repository with the install; `rusp check` accepts it; pinning
# another repository at the same revision is a mismatch that `rusp check`
# reports and `rusp build` refuses. New apps record the repository of the
# Spinel they were made with.
#
#   SPINEL=/path/to/spinel ruby test/spinel_fork_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
WORK = Dir.mktmpdir("rusp-fork")
APP = File.join(WORK, "forked")
FORK = File.join(WORK, "spinel-fork")
CACHE = File.join(WORK, "spinels")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, env: {}, dir: APP)
  base = { "SPINEL" => nil, "RUSP_SPINEL_CACHE" => CACHE, "RUSP_SPINEL_REPO" => nil, "RUSP_SPINEL_UNLOCKED" => nil }
  Open3.capture2e(base.merge(env), RUSP, *args, chdir: dir)
end

def git(*args, dir: FORK)
  out, st = Open3.capture2e("git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", *args, chdir: dir)
  raise "git #{args.join(" ")}: #{out}" unless st.success?
  out
end

# A repository Spinel's install script can build in a second: `make deps`
# does nothing, `make` writes a spinel that prints its own revision.
def make_fork
  FileUtils.mkdir_p(FORK)
  File.write(File.join(FORK, "fake-spinel.in"), "#!/bin/sh\necho \"spinel 2026.12.25 (REV) [fork]\"\n")
  File.write(File.join(FORK, "Makefile"), <<~MAKE)
    all:
    \tmkdir -p bin
    \tsed "s/REV/$$(git rev-parse --short=9 HEAD)/" fake-spinel.in > bin/spinel
    \tchmod +x bin/spinel
    \tln -sf bin/spinel spinel
    deps:
    \t@true
  MAKE
  git("init", "-q")
  git("add", ".")
  git("commit", "-q", "-m", "a fork")
  git("rev-parse", "HEAD").strip
end

def set_lock(rev, repo)
  path = File.join(APP, "rusp.lock")
  text = File.read(path).sub(/^spinel \h+$/, "spinel #{rev}").sub(/^spinel_repo \S+$/, "spinel_repo #{repo}")
  File.write(path, text)
end

class SpinelForkTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "Spinel is not installed (SPINEL=/path/to/spinel)" unless SPINEL_BIN
    skip "no bin/rusp (cli/build.sh)" unless File.executable?(RUSP)
  end

  def test_a_a_new_app_records_the_repository
    out, st = rusp("new", "forked", dir: WORK, env: { "SPINEL" => SPINEL_BIN })
    assert st.success?, out
    lock = File.read(File.join(APP, "rusp.lock"))
    assert_match(/^spinel \h{40}$/, lock)
    assert_match(%r{^spinel_repo \S+$}, lock)
  end

  def test_b_install_clones_from_the_pinned_repository
    rev = make_fork
    set_lock(rev, "file://#{FORK}")
    out, st = rusp("spinel:install")
    assert st.success?, out
    assert_match "fetching Spinel #{rev} from file://#{FORK}", out
    assert_equal "file://#{FORK}", File.read(File.join(CACHE, rev, ".rusp-repository")).strip
    assert_match "(#{rev[0, 9]})", IO.popen([File.join(CACHE, rev, "spinel"), "-v"], &:read)
    out, = rusp("check")
    assert_match(/ok\s+spinel\s+#{rev[0, 9]} \(.*\), the revision of rusp\.lock \(file:\/\/#{Regexp.escape(FORK)}\)/, out)
  end

  def test_c_another_repository_is_a_mismatch
    rev = File.read(File.join(APP, "rusp.lock"))[/^spinel (\h+)$/, 1]
    set_lock(rev, "file:///nowhere/else")
    out, st = rusp("check")
    refute st.success?
    assert_match "Spinel repository mismatch: rusp.lock pins Spinel #{rev[0, 12]} from file:///nowhere/else, " \
                 "but the Spinel in use came from file://#{FORK}", out
    out, st = rusp("build")
    refute st.success?
    assert_match "Spinel repository mismatch: this app is locked to Spinel #{rev[0, 12]} from file:///nowhere/else", out
    refute File.exist?(File.join(APP, "bin/forked")), "nothing is built"
    out, = rusp("build", env: { "RUSP_SPINEL_UNLOCKED" => "1" })
    assert_match "RUSP_SPINEL_UNLOCKED=1: building with Spinel #{rev[0, 9]}", out
  end

  def test_d_a_lock_without_a_repository_means_upstream
    path = File.join(APP, "rusp.lock")
    rev = File.read(path)[/^spinel (\h+)$/, 1]
    File.write(path, File.read(path).sub(/^spinel_repo \S+\n/, ""))
    out, st = rusp("check")
    refute st.success?
    # (whatever SPINEL_VERSION's second line says: a lock from before the field was made from upstream)
    assert_match "Spinel repository mismatch: rusp.lock pins Spinel #{rev[0, 12]} from https://github.com/matz/spinel, " \
                 "but the Spinel in use came from file://#{FORK}", out
  end
end
