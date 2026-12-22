# Required by every benchmark harness: refuse to run unless bench/lock.sh
# holds the machine-wide benchmark lock for us (see bench/lock.sh).
#
#   bench/lock.sh run ruby bench/run.rb     # normal use
#   FACET_BENCH_NOLOCK=1 ruby bench/run.rb  # humans on a machine they know is quiet
require "shellwords"

module BenchLock
  def self.require!
    if ENV["FACET_BENCH_NOLOCK"] == "1"
      $stderr.puts "bench: FACET_BENCH_NOLOCK=1, running without the benchmark lock"
      return
    end
    dir = ENV["FACET_BENCH_LOCK_DIR"] || "/tmp/facet-bench.lock"
    want = ENV["FACET_BENCH_LOCK"].to_s
    owner = File.read(File.join(dir, "owner")).split.first rescue nil
    return if !want.empty? && owner == want
    script = File.expand_path("lock.sh", __dir__)
    abort "bench: not holding the benchmark lock. Run through it:\n" \
          "  #{[script, "run", "ruby", $PROGRAM_NAME, *ARGV].shelljoin}\n" \
          "(or set FACET_BENCH_NOLOCK=1 if you are a human and the machine is quiet)"
  end
end
BenchLock.require!
