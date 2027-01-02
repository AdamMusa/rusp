# Rusp::Actor and Rusp::Supervisor (lib/rusp/server/actor.rb), compiled by
# Spinel (test/fixtures/actor/probe.rb) and run:
#   * mailbox order (one message inline, more in the box), started before
#     the first message, ask from the loop, a task and another actor;
#   * let it crash: an exception in receive or started, and a stack
#     overflow, end only that actor; ask raises the handler's exception;
#   * monitors (Down with the reason, :noproc, demonitor), links (a crash
#     takes the linked actor down, a normal end does not, trap_exit turns
#     it into an Exit message, kill is untrappable, unlink, a chain of
#     10,000 links ends with no recursion), stop on itself and on others;
#   * a handler that waits (a timer, a channel, an ask) holds up no other
#     actor; kill while it waits runs its ensure;
#   * supervisors: one_for_one, one_for_all, rest_for_one, temporary and
#     transient children, the restart intensity, a supervision tree;
#   * churn leaves nothing live and reuses ids; the collector keeps what
#     mailboxes hold;
#   * with compact parking (the default) and with private stacks.
#
#   SPINEL=/path/to/spinel ruby test/actor_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "timeout"

ROOT = File.expand_path("..", __dir__)
def runnable?(f) = File.executable?(f) || (Gem.win_platform? && File.file?(f))
SPINEL_BIN = [ENV["SPINEL"].to_s, File.expand_path("~/spinel-src-dl/spinel/spinel")].find { |f| !f.empty? && runnable?(f) }
WORK = Dir.mktmpdir("rusp-actor")
Minitest.after_run { FileUtils.rm_rf(WORK) }

class ActorTest < Minitest::Test
  PROBE = File.join(ROOT, "test/fixtures/actor/probe.rb")
  CHECKS = [
    "mailbox order", "ask answers", "started first", "ask from a task",
    "a crash ends only its actor", "a crash in started ends it", "ask raises the handler's exception",
    "stack overflow ends only its actor",
    "monitor: Down with the exception", "monitor: Down on a normal stop", "demonitor: no Down",
    "monitor an ended actor: Down :noproc", "the watcher lives on",
    "link: a crash takes the linked actor down", "trap_exit: an Exit message instead",
    "link: a normal end takes no one down", "trap_exit: Exit for :shutdown too",
    "stop on a trapping actor: an Exit message", "kill: untrappable", "unlink",
    "a chain of 10,000 links ends, no recursion",
    "stop on itself: after the current message", "stop's reason reaches watchers",
    "a waiting handler holds up no one", "the waiting handler finishes", "a handler waits on a channel",
    "kill while its handler waits: ensure runs", "an actor asks another", "ask to a crashing actor raises there",
    "ask to an ended actor raises", "ask with a timeout",
    "one_for_one restarts that child", "one_for_one: the reason is kept", "one_for_all restarts every child in order",
    "rest_for_one restarts it and the ones after", "temporary and transient (normal end): not restarted",
    "past the intensity the supervisor gives up", "a tree: the failed supervisor is restarted by its parent",
    "stopping a tree stops every actor in it",
    "churn: ended actors leave nothing live", "churn: ids are reused", "the collector keeps what mailboxes hold",
  ].freeze

  def self.binary
    @binary ||= begin
      out = File.join(WORK, "probe")
      out += ".exe" if Gem.win_platform?
      log, st = Open3.capture2e(SPINEL_BIN, PROBE, "-o", out)
      [st.success? && File.exist?(out) ? out : nil, log]
    end
  end

  def assert_probe(env = {})
    skip "no Spinel (SPINEL=/path/to/spinel)" unless SPINEL_BIN
    bin, log = self.class.binary
    assert bin, "the probe did not compile:\n#{log}"
    out = +""
    st = nil
    Timeout.timeout(600) { out, st = Open3.capture2e(env, bin) }
    $stderr.puts out.lines.grep(/^stats /).join
    fails = out.lines.grep(/^FAIL/)
    assert fails.empty?, fails.join
    assert st.success?, out
    assert_includes out, "all ok"
    CHECKS.each { |name| assert_match(/^ok #{Regexp.escape(name)}$/, out) }
  end

  def test_actors_compact_parking
    assert_probe
  end

  def test_actors_private_stacks
    assert_probe("RUSP_CO_COMPACT" => "0")
  end
end
