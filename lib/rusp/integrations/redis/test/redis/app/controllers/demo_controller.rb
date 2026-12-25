# Endpoints the black-box test (test/redis_feature_test.rb) drives.
class DemoController < ApplicationController
  rate_limit to: 5, within: 60, only: [:limited]

  def read
    render json: { "value" => Rusp.cache.read(params[:key].to_s), "exist" => Rusp.cache.exist?(params[:key].to_s),
                   "store" => Rusp.cache_store.to_s, "pid" => Rusp::Native.rusp_getpid }
  end

  def write
    ttl = params[:ttl]
    Rusp.cache.write(params[:key].to_s, { "text" => params[:value].to_s }, expires_in: ttl.nil? ? nil : ttl.to_f)
    v = Rusp.cache.fetch("fetched:" + params[:key].to_s, expires_in: 60) { "computed:" + params[:value].to_s }
    render json: { "ok" => true, "fetched" => v }
  end

  def counter
    ttl = params[:ttl]
    n = Rusp.cache.increment(params[:key].to_s, (params[:by] || "1").to_i, expires_in: ttl.nil? ? nil : ttl.to_f)
    render json: { "n" => n }
  end

  def clear
    Rusp.cache.clear
    render json: { "ok" => true }
  end

  def broadcast
    Rusp.broadcast(params[:stream].to_s, { "text" => params[:text].to_s })
    render json: { "ok" => true }
  end

  def jobs
    key = params[:key].to_s
    id = case params[:kind].to_s
         when "record" then RecordJob.perform_later("key" => key, "value" => params[:value].to_s)
         when "later" then RecordJob.set(wait: 2).perform_later("key" => key, "value" => "later")
         when "flaky" then FlakyRedisJob.perform_later("key" => key)
         when "discard" then DiscardRedisJob.perform_later("key" => key)
         when "dead" then DeadRedisJob.perform_later("key" => key)
         when "unique" then UniqueRedisJob.perform_later("key" => key)
         else -1
         end
    render json: { "id" => id }
  end

  def counts
    render json: { "counts" => Rusp::RedisJobs.counts, "dead" => Rusp::RedisJobs.dead(10) }
  end

  def limited
    render json: { "ok" => true }
  end

  def throttle
    render json: { "throttled" => Rusp.throttled?("demo:" + params[:who].to_s, 3, 60) }
  end
end
