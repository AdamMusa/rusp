# The C coroutine engine (lib/rusp/server/coroutine.rb), compiled by Spinel
# on its own (test/fixtures/coroutine/probe.rb) and run:
#   * resume and park answers, nesting off the loop's stack;
#   * a SystemStackError from a deep recursion, and an exception that is
#     not a StandardError, end only their coroutine (resume answers -1),
#     and later coroutines run;
#   * tasks and channels pass values in order; an exception raised after
#     a park reaches the task's caller; a rescue inside a coroutine
#     catches one raised after a park and may park again in its clause;
#   * cancellation raises Rusp::Cancelled at the park point and ensure
#     blocks run; a timed-out Channel#pop raises it too;
#   * break, next and a method's return from inside blocks, across parks;
#   * the GC keeps what parked coroutines hold (200 of them, several
#     collections), and runs while a coroutine allocates;
#   * 100,000 short coroutines leave nothing live and only the warm pool
#     of stacks mapped;
#   * all of it with compact parking (the default: one shared run stack, a
#     parked coroutine keeps a copy of what it used, read by the GC through
#     an address translation) and with private stacks.
# Building the probe is also the check that the trampoline's direct call
# of Rusp.co_entry matches the C Spinel generates for it: a renamed or
# re-typed method is a compile error here.
#
#   SPINEL=/path/to/spinel ruby test/coroutine_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "timeout"

ROOT = File.expand_path("..", __dir__)
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && File.executable?(f) }
WORK = Dir.mktmpdir("rusp-co")
Minitest.after_run { FileUtils.rm_rf(WORK) }

class CoroutineTest < Minitest::Test
  PROBE = File.join(ROOT, "test/fixtures/coroutine/probe.rb")

  def self.binary(incremental)
    @bins ||= {}
    @bins[incremental] ||= begin
      out = File.join(WORK, incremental ? "probe-inc" : "probe")
      args = [SPINEL_BIN, PROBE, "-o", out]
      args << "--incremental" if incremental
      log, st = Open3.capture2e(*args)
      [st.success? && File.executable?(out) ? out : nil, log]
    end
  end

  def run_probe(bin, env = {})
    out = +""
    st = nil
    Timeout.timeout(600) do
      out, st = Open3.capture2e(env, bin)
    end
    [out, st]
  end

  def assert_probe(incremental, env = {})
    skip "no Spinel (SPINEL=/path/to/spinel)" unless SPINEL_BIN
    bin, log = self.class.binary(incremental)
    assert bin, "the probe did not compile (a changed Rusp.co_entry signature fails here):\n#{log}"
    out, st = run_probe(bin, env)
    $stderr.puts out.lines.grep(/^stats /).join
    fails = out.lines.grep(/^FAIL/)
    assert fails.empty?, fails.join
    assert st.success?, out
    assert_includes out, "all ok"
    %w[on resume\ parks stack\ overflow\ contained raise\ across\ park cancel\ runs\ ensure
       break\ next\ return\ across\ parks gc\ keeps\ parked\ roots churn\ leaks\ nothing].each do |name|
      assert_match(/^ok #{Regexp.escape(name)}$/, out)
    end
  end

  def test_engine
    assert_probe(false)
  end

  # The smallest stacks (asking for 16 KB gets the floor: Spinel's 64 KB
  # allocator margin plus 64 KB): the deep recursion overflows sooner,
  # everything else still fits.
  def test_engine_small_stacks
    assert_probe(false, "RUSP_CO_COMPACT" => "0", "RUSP_CO_STACK_KB" => "16", "RUSP_CO_POOL" => "8")
  end

  # Private stacks (RUSP_CO_COMPACT=0): each coroutine on a stack of its
  # own instead of the shared run stack with a copy kept while parked.
  def test_engine_private_stacks
    assert_probe(false, "RUSP_CO_COMPACT" => "0")
  end

  # Development builds compile in parts (--incremental): the trampoline
  # must still find Rusp.co_entry.
  def test_engine_incremental_build
    assert_probe(true)
  end
end
