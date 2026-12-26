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

  # versions, fetch_multi and race_condition_ttl: op = write | read | fetch | multi
  def cache_ops
    k = params[:k].to_s
    ver = params[:version].to_s
    vopt = ver.empty? ? nil : ver
    ttl = params[:ttl].to_s
    tval = ttl.empty? ? nil : ttl.to_f
    out = nil
    case params[:op].to_s
    when "write"
      Rusp.cache.write(k, params[:v].to_s, expires_in: tval, version: vopt)
    when "read"
      out = Rusp.cache.read(k, version: vopt)
    when "fetch"
      race = params[:race].to_s
      slow = params[:slow].to_s
      out = Rusp.cache.fetch(k, expires_in: tval, version: vopt, race_condition_ttl: race.empty? ? nil : race.to_f) do
        sleep(slow.to_f) unless slow.empty?
        params[:v].to_s
      end
    when "multi"
      out = Rusp.cache.fetch_multi(params[:a].to_s, params[:b].to_s) { |key| "made:" + key }
    end
    render json: { "value" => out }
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
