# Required by every benchmark harness: refuse to run unless bench/lock.sh
# holds the machine-wide benchmark lock for us (see bench/lock.sh).
#
#   bench/lock.sh run ruby bench/run.rb     # normal use
#   RUSP_BENCH_NOLOCK=1 ruby bench/run.rb  # humans on a machine they know is quiet
require "shellwords"

module BenchLock
  def self.require!
    if ENV["RUSP_BENCH_NOLOCK"] == "1"
      $stderr.puts "bench: RUSP_BENCH_NOLOCK=1, running without the benchmark lock"
      return
    end
    dir = ENV["RUSP_BENCH_LOCK_DIR"] || "/tmp/facet-bench.lock"
    want = ENV["RUSP_BENCH_LOCK"].to_s
    owner = File.read(File.join(dir, "owner")).split.first rescue nil
    return if !want.empty? && owner == want
    script = File.expand_path("lock.sh", __dir__)
    abort "bench: not holding the benchmark lock. Run through it:\n" \
          "  #{[script, "run", "ruby", $PROGRAM_NAME, *ARGV].shelljoin}\n" \
          "(or set RUSP_BENCH_NOLOCK=1 if you are a human and the machine is quiet)"
  end
end
BenchLock.require!

# A production Rusp app refuses to start without a secret_key_base (as
# Rails does); a benchmark keeps a random one per boot, Rails' own
# SECRET_KEY_BASE_DUMMY=1. Every server a harness starts inherits it (the
# rivals ignore it).
ENV["SECRET_KEY_BASE_DUMMY"] ||= "1"
