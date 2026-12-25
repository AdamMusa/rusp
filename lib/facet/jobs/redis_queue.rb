# The job queue in Redis (Sidekiq-style), instead of the app's database.
#
#   # config/app.rb
#   Facet.job_queue :redis          # REDIS_URL (FACET_JOBS_REDIS_URL for another server)
#
# The Facet::Job API is unchanged: perform_later, set(wait:, wait_until:,
# queue:, priority:), unique_for, retry_on / discard_on with their waits,
# callbacks, FACET_QUEUES ordering, batches and chains (their bookkeeping
# stays in the database). What moves to Redis is the queue itself:
#
#   <ns>seq                  INCR: job ids
#   <ns>job:<id>             a hash: class_name, args, queue, priority, attempts, ...
#   <ns>scheduled            sorted set by run_at: jobs waiting (due or not)
#   <ns>running              sorted set by start time: claimed jobs
#   <ns>dead                 sorted set by failure time: jobs that failed for good
#   <ns>lock:<sha256>        unique_for locks (SET NX EX)
#   <ns>runner:<id>          a runner's heartbeat (PX 60 s, refreshed every 10 s)
#
# (<ns> is FACET_JOBS_NAMESPACE, default "facet:jobs:".) Reliable-queue
# semantics: a runner claims a job with one Lua script that takes the best
# due job (FACET_QUEUES order, then priority, then run_at, among the 100
# earliest due) out of `scheduled` and into `running` atomically, so two
# runners, on one server or several, never take the same job. A job leaves
# `running` only when it finished, was discarded, failed for good or was
# rescheduled for a retry. A runner that dies with jobs claimed stops
# refreshing its heartbeat; any runner then puts its jobs back (on start,
# and every 30 s): at-least-once delivery, as with the database queue.
#
# Every enqueue and claim is a round trip that blocks the calling process.
# Not supported with Redis (they read the database queue): the jobs page of
# the dashboard and its retry/discard buttons, paused queues
# (`Facet::RedisJobs.counts`, `dead`, `retry_dead(id)` and `discard(id)` are
# the Redis equivalents). Not Redis Cluster: the scripts name keys they
# compute.
require_relative "../net/redis"

module Facet
  module RedisJobs
    CLAIM = <<~LUA
      local ids = redis.call('ZRANGEBYSCORE', KEYS[1], '-inf', ARGV[1], 'LIMIT', 0, 100)
      if #ids == 0 then return false end
      local order = {}
      local named = 0
      local star = false
      for q in string.gmatch(ARGV[4], '[^,]+') do
        if q == '*' then star = true else named = named + 1; order[q] = named end
      end
      local restrict = ARGV[4] ~= '' and not star
      local best, bq, bp, bs = nil, 0, 0, 0
      for _, id in ipairs(ids) do
        local h = KEYS[3] .. id
        local q = redis.call('HGET', h, 'queue')
        if not q then
          redis.call('ZREM', KEYS[1], id)
        else
          local rank = order[q]
          if rank == nil and not restrict then rank = named + 1 end
          if rank ~= nil then
            local p = tonumber(redis.call('HGET', h, 'priority') or '0') or 0
            local s = tonumber(redis.call('ZSCORE', KEYS[1], id)) or 0
            if best == nil or rank < bq or (rank == bq and (p < bp or (p == bp and s < bs))) then
              best, bq, bp, bs = id, rank, p, s
            end
          end
        end
      end
      if best == nil then return false end
      redis.call('ZREM', KEYS[1], best)
      redis.call('ZADD', KEYS[2], ARGV[2], best)
      local h = KEYS[3] .. best
      redis.call('HSET', h, 'status', 'running', 'runner', ARGV[3], 'started_at', ARGV[2])
      return redis.call('HMGET', h, 'id', 'class_name', 'args', 'attempts', 'queue', 'unique_key', 'created_at')
    LUA

    REAP = <<~LUA
      local ids = redis.call('ZRANGE', KEYS[1], 0, -1)
      local n = 0
      for _, id in ipairs(ids) do
        local h = KEYS[3] .. id
        local r = redis.call('HGET', h, 'runner')
        if not r or redis.call('EXISTS', KEYS[4] .. r) == 0 then
          redis.call('ZREM', KEYS[1], id)
          if redis.call('EXISTS', h) == 1 then
            redis.call('HSET', h, 'status', 'ready')
            redis.call('ZADD', KEYS[2], ARGV[1], id)
            n = n + 1
          end
        end
      end
      return n
    LUA

    @@client = nil
    @@runner_id = ""
    @@next_beat = 0
    @@next_reap = 0

    #: () -> String
    def self.ns
      n = ENV["FACET_JOBS_NAMESPACE"].to_s
      n.empty? ? "facet:jobs:" : n
    end

    #: () -> Facet::Redis
    def self.client
      c = @@client
      return c if !c.nil? && c.owner_pid == Native.facet_getpid
      url = ENV["FACET_JOBS_REDIS_URL"].to_s
      c = url.empty? ? Facet.redis : Redis.new(url)
      @@client = c
      c
    end

    #: () -> String
    def self.runner_id
      r = @@runner_id
      return r if !r.empty? && r.start_with?(Native.facet_getpid.to_s + "-")
      r = Native.facet_getpid.to_s + "-" + SecureRandom.hex(6)
      @@runner_id = r
      r
    end

    #: (String, untyped, Integer, String, Integer, Integer) -> Integer
    def self.push(class_name, args, run_at, queue, priority, unique)
      c = RedisJobs.client
      n = RedisJobs.ns
      now = Time.now.to_i
      json = JSON.generate(args)
      key = ""
      id = c.call("INCR", n + "seq").to_i
      if unique > 0
        key = class_name + ":" + json
        got = c.call("SET", n + "lock:" + Digest::SHA256.hexdigest(key), id.to_s, "NX", "EX", unique)
        return 0 if got.nil?
      end
      res = c.pipeline([["MULTI"],
                        ["HSET", n + "job:" + id.to_s, "id", id.to_s, "class_name", class_name, "args", json, "queue", queue.to_s,
                         "priority", priority.to_i.to_s, "attempts", "0", "unique_key", key, "created_at", now.to_s,
                         "run_at", run_at.to_s, "status", "ready"],
                        ["ZADD", n + "scheduled", run_at.to_s, id.to_s],
                        ["EXEC"]])
      res.each { |r| raise Redis::CommandError, r.message.to_s if r.is_a?(Redis::CommandError) }
      JobsNative.facet_jobs_wake if $facet_jobs_lazy # a lazily started runner: ask the master for it
      Telemetry.job_enqueued(class_name, queue.to_s) if $facet_telemetry # telemetry hook
      id
    end

    #: (String) -> void
    def self.unlock(key)
      RedisJobs.client.call("DEL", RedisJobs.ns + "lock:" + Digest::SHA256.hexdigest(key)) unless key.empty?
      nil
    end

    # The heartbeat, and putting back the jobs of runners that stopped
    # beating (throttled).
    #: (bool) -> void
    def self.housekeeping(force)
      now = (Time.now.to_f * 1000).to_i
      c = RedisJobs.client
      n = RedisJobs.ns
      if force || now >= @@next_beat
        @@next_beat = now + 10_000
        c.call("SET", n + "runner:" + RedisJobs.runner_id, "1", "PX", "60000")
      end
      if force || now >= @@next_reap
        @@next_reap = now + 30_000
        back = c.call("EVAL", REAP, "4", n + "running", n + "scheduled", n + "job:", n + "runner:", Time.now.to_i).to_i
        Facet.log("job runner: #{back} job(s) of a runner that stopped put back in the Redis queue") if back > 0
      end
      nil
    end

    #: () -> void
    def self.recover
      RedisJobs.housekeeping(true)
    rescue Redis::Error => e
      Facet.log_error(e, "job runner (Redis queue)")
    end

    # Claims and runs one due job; false when there was none.
    #: () -> bool
    def self.work_one
      RedisJobs.housekeeping(false)
      c = RedisJobs.client
      n = RedisJobs.ns
      started = (Time.now.to_f * 1000).to_i
      row = c.call("EVAL", CLAIM, "3", n + "scheduled", n + "running", n + "job:", Time.now.to_i, started,
                   RedisJobs.runner_id, Jobs.queue_order.join(","))
      return false unless row.is_a?(Array) && row.size == 7
      id = row[0].to_s.to_i
      cname = row[1].to_s
      args_json = row[2].to_s
      attempts = row[3].to_s.to_i + 1
      queue = row[4].to_s
      ukey = row[5].to_s
      hkey = n + "job:" + id.to_s
      job = Facet.facet_job_for(cname)
      Telemetry.job_start(cname, queue, id, attempts) if $facet_telemetry # telemetry hook: job trace
      begin
        raise Error, "unknown job class #{cname} (not compiled into this binary)" if job.nil?
        Jobs.execute(job, JSON.parse(args_json), id, queue, attempts)
        c.pipeline([["DEL", hkey], ["ZREM", n + "running", id.to_s]])
        RedisJobs.unlock(ukey)
        Jobs.batch_progress(args_json, true) # facet/jobs/batch
        Jobs.chain_progress(args_json, true, cname) # facet/jobs/chain
        Telemetry.job_stop(cname, queue, attempts, 0) if $facet_telemetry # telemetry hook
      rescue => e
        rule = job.nil? ? ["retry", 1, 0] : job.facet_rule_for(e)
        msg = "#{e.class}: #{e.message}"
        bt = (e.backtrace || []).first(15).join("\n")
        max = rule[1].to_i
        if rule[0] == "discard"
          c.pipeline([["DEL", hkey], ["ZREM", n + "running", id.to_s]])
          RedisJobs.unlock(ukey)
          Facet.log("job #{cname}##{id} discarded: #{msg}")
          Jobs.batch_progress(args_json, false)
          Jobs.chain_progress(args_json, false, cname)
          Telemetry.job_failed(e, cname, queue, attempts, 3, 0) if $facet_telemetry # telemetry hook
        elsif attempts >= max
          now = Time.now.to_i
          c.pipeline([["MULTI"],
                      ["HSET", hkey, "status", "dead", "attempts", attempts.to_s, "last_error", msg, "failed_at", now.to_s, "backtrace", bt],
                      ["ZREM", n + "running", id.to_s], ["ZADD", n + "dead", now.to_s, id.to_s], ["EXEC"]])
          RedisJobs.unlock(ukey)
          Facet.log("job #{cname}##{id} failed for good after #{attempts} attempts: #{msg}")
          Jobs.batch_progress(args_json, false)
          Jobs.chain_progress(args_json, false, cname)
          Telemetry.job_failed(e, cname, queue, attempts, 2, 0) if $facet_telemetry # telemetry hook
        else
          delay = Jobs.backoff(rule[2].to_i, attempts)
          at = Time.now.to_i + delay
          c.pipeline([["MULTI"],
                      ["HSET", hkey, "status", "ready", "attempts", attempts.to_s, "last_error", msg, "run_at", at.to_s, "backtrace", bt],
                      ["ZREM", n + "running", id.to_s], ["ZADD", n + "scheduled", at.to_s, id.to_s], ["EXEC"]])
          Facet.log("job #{cname}##{id} failed (attempt #{attempts}/#{max}), retrying in #{delay}s: #{msg}")
          Telemetry.job_failed(e, cname, queue, attempts, 1, delay) if $facet_telemetry # telemetry hook
        end
      end
      true
    end

    # {"ready", "scheduled", "running", "failed"}
    def self.counts
      c = RedisJobs.client
      n = RedisJobs.ns
      now = Time.now.to_i.to_s
      r = c.pipeline([["ZCOUNT", n + "scheduled", "-inf", now], ["ZCOUNT", n + "scheduled", "(" + now, "+inf"],
                      ["ZCARD", n + "running"], ["ZCARD", n + "dead"]])
      { "ready" => r[0].to_i, "scheduled" => r[1].to_i, "running" => r[2].to_i, "failed" => r[3].to_i }
    end

    # The newest jobs that failed for good: [{id, class, queue, args, attempts, error, failed_at}]
    def self.dead(limit = 50)
      c = RedisJobs.client
      n = RedisJobs.ns
      out = []
      ids = c.call("ZREVRANGE", n + "dead", "0", (limit.to_i - 1).to_s)
      return out unless ids.is_a?(Array)
      ids.each do |i|
        h = c.call("HMGET", n + "job:" + i.to_s, "class_name", "queue", "args", "attempts", "last_error", "failed_at")
        next unless h.is_a?(Array) && h.size == 6
        out << { "id" => i.to_s.to_i, "class" => h[0].to_s, "queue" => h[1].to_s, "args" => h[2].to_s,
                 "attempts" => h[3].to_s.to_i, "error" => h[4].to_s, "failed_at" => h[5].to_s.to_i }
      end
      out
    end

    # A dead job runs again (attempts reset).
    def self.retry_dead(id)
      c = RedisJobs.client
      n = RedisJobs.ns
      return false if c.call("ZREM", n + "dead", id.to_s).to_i == 0
      c.pipeline([["HSET", n + "job:" + id.to_s, "status", "ready", "attempts", "0"],
                  ["ZADD", n + "scheduled", Time.now.to_i.to_s, id.to_s]])
      true
    end

    # Deletes a waiting or dead job.
    def self.discard(id)
      c = RedisJobs.client
      n = RedisJobs.ns
      r = c.pipeline([["ZREM", n + "scheduled", id.to_s], ["ZREM", n + "dead", id.to_s], ["DEL", n + "job:" + id.to_s]])
      r[2].to_i > 0
    end
  end

  module Jobs
    def self.redis_push(class_name, args, run_at, queue, priority, unique)
      RedisJobs.push(class_name, args, run_at, queue, priority, unique)
    end

    def self.redis_work_one
      RedisJobs.work_one
    end

    def self.redis_recover
      RedisJobs.recover
    end
  end

  # Facet.job_queue :redis (or :database, the default). FACET_JOBS_ADAPTER
  # (redis/database) overrides it at run time.
  def self.job_queue(name)
    n = ENV["FACET_JOBS_ADAPTER"].to_s
    n = name.to_s if n.empty?
    raise ArgumentError, "job_queue: :redis or :database" unless n == "redis" || n == "database"
    $facet_jobs_redis = n == "redis"
    nil
  end
end
