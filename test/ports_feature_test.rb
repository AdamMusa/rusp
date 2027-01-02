# The port blocks script/test gives the suites it runs at once
# (test/support/ports.rb): reserved for real, so two suites (in one run or
# in two runs on the machine) never share a port, and a port some other
# program holds is never handed out.
#
#   ruby -Itest test/ports_feature_test.rb
require "minitest/autorun"
require "socket"
require "tmpdir"
require_relative "support/ports"

class PortsTest < Minitest::Test
  # A Random that answers the given block numbers in turn.
  class Seq
    def initialize(*n) = @n = n
    def rand(_max) = @n.shift || 0
  end

  def setup
    @dir = Dir.mktmpdir("rusp-port-locks")
    @was = ENV["RUSP_TEST_PORT_LOCKS"]
    ENV["RUSP_TEST_PORT_LOCKS"] = @dir
    @held = []
  end

  def teardown
    @held.each(&:release)
    ENV["RUSP_TEST_PORT_LOCKS"] = @was
    FileUtils.rm_rf(@dir)
  end

  def reserve(*seq)
    b = RuspTestPorts.reserve(rng: Seq.new(*seq))
    @held << b
    b
  end

  def block_number_free_of_listeners
    (100...RuspTestPorts::BLOCKS).find { |i| RuspTestPorts.free?(RuspTestPorts::FIRST + i * RuspTestPorts::SIZE) }
  end

  def test_two_reservations_never_share_a_block
    i = block_number_free_of_listeners
    a = reserve(i)
    b = reserve(i, i + 1) # the same block first: taken, so the next
    refute_equal a.base, b.base
    assert_equal RuspTestPorts::FIRST + i * RuspTestPorts::SIZE, a.base
    assert_equal a.base + RuspTestPorts::SIZE, b.base
  end

  def test_a_block_with_a_port_in_use_is_skipped
    i = block_number_free_of_listeners
    busy = RuspTestPorts::FIRST + i * RuspTestPorts::SIZE + 17
    server = TCPServer.new("127.0.0.1", busy)
    begin
      refute RuspTestPorts.free?(busy - 17)
      b = reserve(i, i + 1)
      assert_equal busy - 17 + RuspTestPorts::SIZE, b.base, "the block holding #{busy} is passed over"
    ensure
      server.close
    end
  end

  def test_a_block_another_process_holds_is_skipped
    i = block_number_free_of_listeners
    base = RuspTestPorts::FIRST + i * RuspTestPorts::SIZE
    lock = File.join(@dir, "#{base}.lock")
    r, w = IO.pipe
    pid = Process.spawn("ruby", "-e", "f = File.open(#{lock.dump}, File::RDWR | File::CREAT); f.flock(File::LOCK_EX); puts 1; $stdout.flush; sleep 30", out: w)
    w.close
    r.gets # (the other process holds the lock)
    b = reserve(i, i + 1)
    refute_equal base, b.base
  ensure
    Process.kill("KILL", pid) rescue nil
    Process.wait(pid) rescue nil
  end

  def test_a_released_block_can_be_taken_again
    i = block_number_free_of_listeners
    a = RuspTestPorts.reserve(rng: Seq.new(i))
    a.release
    b = reserve(i)
    assert_equal a.base, b.base
  end

  def test_blocks_stay_below_the_ephemeral_range
    last = RuspTestPorts::FIRST + (RuspTestPorts::BLOCKS - 1) * RuspTestPorts::SIZE
    assert_operator last + RuspTestPorts::SIZE - 1, :<, 49_152
    assert_operator RuspTestPorts::FIRST, :>=, 1024
  end
end
