# Writes a value into the cache.
class RecordJob < Rusp::Job
  def perform(args)
    Rusp.cache.write("job:" + args["key"].to_s, { "value" => args["value"].to_s, "pid" => Rusp::Native.rusp_getpid,
                                                     "at" => Time.now.to_i })
  end
end

# Fails twice, then succeeds.
class FlakyRedisJob < Rusp::Job
  retry_on attempts: 4, wait: 0

  def perform(args)
    n = Rusp.cache.increment("flaky:" + args["key"].to_s)
    raise "not yet (#{n})" if n < 3
    Rusp.cache.write("flakydone:" + args["key"].to_s, n)
  end
end

class DiscardMe < StandardError
end

# Discarded at once.
class DiscardRedisJob < Rusp::Job
  discard_on DiscardMe

  def perform(args)
    Rusp.cache.increment("discard:" + args["key"].to_s)
    raise DiscardMe, "go away"
  end
end

# Fails for good after two attempts.
class DeadRedisJob < Rusp::Job
  retry_on attempts: 2, wait: 0

  def perform(args)
    Rusp.cache.increment("dead:" + args["key"].to_s)
    raise "always"
  end
end

# Dropped when queued twice within a minute.
class UniqueRedisJob < Rusp::Job
  unique_for 60

  def perform(args)
    Rusp.cache.increment("unique:" + args["key"].to_s)
  end
end
