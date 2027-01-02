# rusp.lock, end to end, with no network: a new app gets a lock; a Spinel
# of another revision is refused with the message; RUSP_SPINEL_UNLOCKED=1
# builds anyway and leaves the lock alone; a matching build passes; an app
# without a lock gets one at its first build; `rusp spinel:install` builds
# the locked revision into a scratch cache from a file clone of the local
# Spinel checkout, and the app then uses it without SPINEL; `rusp
# spinel:update` moves the lock, rebuilds and runs the app's tests.
#
#   SPINEL=/path/to/spinel ruby test/spinel_lock_feature_test.rb
#   RUSP_TEST_SPINEL_CACHE=DIR ...   # a cache where spinel:install ran already
#                                    # (building Spinel takes minutes); kept
#
# The local Spinel checkout (SPINEL's directory) is only read: cloned with
# `git clone`, its vendor/prism and vendor/rbs copied. Skips without it.
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require_relative "support/spinel_shim"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
SPINEL_DIR = SPINEL_BIN ? SpinelShim.real_dir(File.dirname(SPINEL_BIN)) : "" # (cloned: the real directory, not script/test's shim)
PINNED = File.read(File.join(ROOT, "SPINEL_VERSION")).lines.first.strip
WORK = Dir.mktmpdir("rusp-lock")
APP = File.join(WORK, "locked")
CACHE = ENV["RUSP_TEST_SPINEL_CACHE"].to_s.empty? ? File.join(WORK, "spinels") : File.expand_path(ENV["RUSP_TEST_SPINEL_CACHE"])
Minitest.after_run { FileUtils.rm_rf(WORK) }

# A Spinel that says it is another revision (`-v`) and is the real one
# otherwise; FAKE_ONLY answers -v and fails everything else.
def fake_spinel(name, rev, real: true)
  path = File.join(WORK, name)
  File.write(path, "#!/bin/sh\nif [ \"$1\" = \"-v\" ]; then echo \"spinel 2026.12.22 (#{rev}) [cc]\"; exit 0; fi\n" +
                   (real ? "exec #{SPINEL_BIN.dump} \"$@\"\n" : "exit 1\n"))
  File.chmod(0o755, path)
  path
end

def rusp(*args, env: {}, dir: APP)
  base = { "SPINEL" => SPINEL_BIN, "RUSP_SPINEL_CACHE" => CACHE, "RUSP_SPINEL_UNLOCKED" => nil,
           "RUSP_SPINEL_REPO" => SPINEL_DIR, "RUSP_SKIP_SPINEL_CHECK" => "1" }
  out, st = Open3.capture2e(base.merge(env), RUSP, *args, chdir: dir)
  [out.lines.reject { |l| l.include?("warning: inline RBS") }.join, st]
end

def lock_rev
  File.read(File.join(APP, "rusp.lock"))[/^spinel (\h+)$/, 1].to_s
end

class SpinelLockTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "Spinel is not installed (SPINEL=/path/to/spinel)" unless SPINEL_BIN
    skip "no bin/rusp (cli/build.sh)" unless File.executable?(RUSP)
  end

  # The checkout's revision when SPINEL's directory is a Spinel checkout's
  # top (not a folder inside another repository, such as a test build
  # cache's copy of an install under this checkout's tmp/), else the pin.
  def full_pinned
    top = IO.popen(["git", "-C", SPINEL_DIR, "rev-parse", "--show-toplevel"], err: File::NULL, &:read).to_s.strip
    return PINNED unless !top.empty? && File.realpath(top) == File.realpath(SPINEL_DIR)

    out = IO.popen(["git", "-C", SPINEL_DIR, "rev-parse", "HEAD"], err: File::NULL, &:read).to_s.strip
    out.empty? ? PINNED : out
  end

  def test_a_a_new_app_gets_a_lock
    out, st = rusp("new", "locked", dir: WORK)
    assert st.success?, out
    assert_match "create  rusp.lock", out
    lock = File.read(File.join(APP, "rusp.lock"))
    assert_match(/^spinel \h{40}$/, lock)
    assert_equal full_pinned, lock_rev
    assert_match(/^rusp \d+\.\d+\.\d+/, lock)
    assert_match "Commit it", lock
  end

  def test_b_a_mismatching_spinel_is_refused
    fake = fake_spinel("spinel-other", "deadbee12")
    out, st = rusp("build", env: { "SPINEL" => fake })
    refute st.success?, out
    assert_match "Spinel mismatch: this app is locked to Spinel #{lock_rev[0, 12]} (rusp.lock), but the Spinel in use is deadbee12 (#{fake})", out
    assert_match(/rusp check --fix|the locked Spinel is installed/, out)
    assert_match "rusp spinel:update deadbee12", out
    assert_match "RUSP_SPINEL_UNLOCKED=1 rusp build", out
    refute File.exist?(File.join(APP, "bin/locked")), "nothing is built"
    out, st = rusp("server", env: { "SPINEL" => fake })
    refute st.success?
    assert_match "Spinel mismatch", out
  end

  def test_c_the_unlocked_override_builds_and_keeps_the_lock
    before = File.read(File.join(APP, "rusp.lock"))
    fake = fake_spinel("spinel-other", "deadbee12")
    out, st = rusp("build", env: { "SPINEL" => fake, "RUSP_SPINEL_UNLOCKED" => "1" })
    assert st.success?, out
    assert_match "RUSP_SPINEL_UNLOCKED=1: building with Spinel deadbee12", out
    assert File.executable?(File.join(APP, "bin/locked")), out
    assert_equal before, File.read(File.join(APP, "rusp.lock"))
  end

  def test_d_a_matching_build_passes
    FileUtils.rm_f(File.join(APP, "bin/locked"))
    out, st = rusp("build")
    assert st.success?, out
    refute_match "mismatch", out
    assert File.executable?(File.join(APP, "bin/locked")), out
  end

  def test_e_an_app_without_a_lock_gets_one_at_its_first_build
    saved = File.read(File.join(APP, "rusp.lock"))
    File.delete(File.join(APP, "rusp.lock"))
    # the real revision for -v, then the compile fails: the lock comes first
    fake = fake_spinel("spinel-same", PINNED[0, 9], real: false)
    out, = rusp("build", env: { "SPINEL" => fake })
    assert_match "create  rusp.lock (Spinel #{PINNED[0, 12]}, the one in use", out
    assert_equal PINNED[0, 9], lock_rev[0, 9]
    File.write(File.join(APP, "rusp.lock"), saved)
  end

  def test_f_spinel_install_builds_the_locked_revision
    skip "#{SPINEL_DIR} is not a git checkout" unless File.directory?(File.join(SPINEL_DIR, ".git"))
    skip "#{SPINEL_DIR}/vendor has no prism and rbs (they would be fetched)" unless File.directory?(File.join(SPINEL_DIR, "vendor/prism/include"))
    seeded = File.executable?(File.join(CACHE, lock_rev, "spinel"))
    out, st = rusp("spinel:install", env: { "SPINEL" => nil })
    assert st.success?, out
    assert_match "rusp: building Spinel #{lock_rev[0, 12]}", out unless seeded
    bin = File.join(CACHE, lock_rev, "spinel")
    assert File.executable?(bin), out
    assert_match "this app's builds use it", out
    assert_match "(#{lock_rev[0, 9]})", IO.popen([bin, "-v"], &:read)
    # without SPINEL the app uses it
    out, = rusp("doctor", env: { "SPINEL" => nil, "PORT" => "10210" })
    # (rusp doctor is rusp check)
    assert_match(/(?:✓|ok)\s+spinel\s+\h+ \(#{Regexp.escape(bin)}\), the revision of rusp\.lock/, out)
    assert_match(/(?:✓|ok)\s+lock\s+rusp\.lock pins Spinel #{lock_rev[0, 12]}/, out)
    # installed already: nothing to do
    out, st = rusp("spinel:install", env: { "SPINEL" => nil })
    assert st.success?, out
    refute_match "fetching", out
  end

  def test_g_spinel_update_moves_the_lock
    bin = File.join(CACHE, full_pinned, "spinel")
    skip "spinel:install did not run (test_f)" unless File.executable?(bin)
    path = File.join(APP, "rusp.lock")
    File.write(path, File.read(path).sub(/^spinel \h+$/, "spinel 1111111111111111111111111111111111111111"))
    out, st = rusp("build", env: { "SPINEL" => nil })
    refute st.success?
    assert_match "locked to Spinel 111111111111", out
    out, st = rusp("spinel:update", env: { "SPINEL" => nil })
    assert st.success?, out
    assert_match "update  rusp.lock: Spinel 111111111111 -> #{full_pinned[0, 12]}", out
    assert_match "Commit rusp.lock", out
    assert_equal full_pinned, lock_rev
    assert File.executable?(File.join(APP, "bin/locked")), out
  end
end
