# frozen_string_literal: true

# Blocks of 50 ports for the suites script/test runs at once (each suite
# takes RUSP_TEST_PORT .. +49), reserved for real: a block is held with a
# lock file under a directory every script/test run on this machine shares
# (any worktree, any session of the same user), and every port in it must
# bind on 127.0.0.1 before it is handed out, so a port some other program
# (or an older runner) holds is skipped too. Blocks stay below 49152: the
# ephemeral range outgoing connections take their ports from.
#
#   block = RuspTestPorts.reserve   # => #<RuspTestPorts::Block base=23450>
#   block.base                      # the first port
#   block.release                   # (or at exit)
require "socket"
require "tmpdir"
require "fileutils"

module RuspTestPorts
  FIRST = 20_000
  LAST = 49_151 # (the ephemeral range starts at 49152)
  SIZE = 50
  BLOCKS = (LAST - FIRST + 1) / SIZE

  Block = Struct.new(:base, :lock) do
    def release
      lock&.flock(File::LOCK_UN)
      lock&.close
      self.lock = nil
    end

    def inspect = "#<RuspTestPorts::Block base=#{base}>"
  end

  module_function

  def dir
    d = ENV["RUSP_TEST_PORT_LOCKS"].to_s
    d = File.join(Dir.tmpdir, "rusp-test-ports") if d.empty?
    FileUtils.mkdir_p(d)
    d
  end

  # Every port of the block binds now.
  def free?(base)
    (base...(base + SIZE)).all? do |p|
      s = TCPServer.new("127.0.0.1", p)
      s.close
      true
    rescue SystemCallError
      false
    end
  end

  # A block no other script/test run holds and whose ports are free; held
  # until released or this process exits.
  def reserve(tries: 200, rng: Random.new)
    tries.times do
      base = FIRST + rng.rand(BLOCKS) * SIZE
      f = File.open(File.join(dir, "#{base}.lock"), File::RDWR | File::CREAT, 0o644)
      unless f.flock(File::LOCK_EX | File::LOCK_NB)
        f.close
        next
      end
      return Block.new(base, f) if free?(base)

      f.flock(File::LOCK_UN)
      f.close
    end
    raise "no free block of #{SIZE} ports after #{tries} tries (#{dir})"
  end
end
