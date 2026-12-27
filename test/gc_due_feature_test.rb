# When the event loop collects between requests (Native.rusp_gc_due, read
# by EventLoop#run): a worker whose live set outweighs the room the
# collection policy leaves after it (Native.rusp_gc_policy) is not due
# again right after a collection, only once part of that room has been
# allocated. test/fixtures/gc_due/probe.rb, compiled by Spinel and run.
#
#   SPINEL=/path/to/spinel ruby test/gc_due_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "timeout"

ROOT = File.expand_path("..", __dir__)
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
WORK = Dir.mktmpdir("rusp-gc-due")
Minitest.after_run { FileUtils.rm_rf(WORK) }

class GcDueTest < Minitest::Test
  PROBE = File.join(ROOT, "test/fixtures/gc_due/probe.rb")

  def test_a_large_live_set_is_not_due_after_each_collection
    skip "set SPINEL to a Spinel binary" unless SPINEL_BIN
    bin = File.join(WORK, "probe")
    log, st = Open3.capture2e(SPINEL_BIN, PROBE, "-o", bin)
    assert st.success? && File.executable?(bin), "probe did not build:\n#{log}"
    out = +""
    rc = nil
    Timeout.timeout(300) { out, rc = Open3.capture2e(bin) }
    refute_match(/^FAIL/, out)
    assert rc.success?, out
    assert_match(/^ok half due only after a share of the room$/, out)
  end
end
