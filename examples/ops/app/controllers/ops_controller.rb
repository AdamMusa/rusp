# Endpoints the telemetry test drives.
class OpsController < ApplicationController
  skip_forgery_protection

  # Which worker answered.
  def pid
    render plain: Facet::Native.facet_getpid.to_s
  end

  # An app event: /ops/order?plan=pro&total=12.5&items=3&latency=40
  def order
    Facet::Telemetry.emit("ops.order",
                          { "total" => params[:total].to_s.to_f, "items" => params[:items].to_s.to_f,
                            "latency" => params[:latency].to_s.to_f },
                          { "plan" => params[:plan].to_s })
    render plain: "ok"
  end

  def boom
    raise ArgumentError, "kaboom password=hunter2"
  end

  def slow
    sleep((params[:ms] || "250").to_s.to_i / 1000.0)
    render plain: "slow"
  end

  # Two queries, a cache miss then a hit (key ops:<k>), a custom span.
  def work
    key = "ops:" + params[:k].to_s
    Note.count
    Facet::Telemetry.span("crunch numbers") { Note.where(title: "x").count }
    Facet.cache.fetch(key) { "v" }
    Facet.cache.fetch(key) { "v" }
    render plain: Facet::Telemetry.traceparent
  end

  # A log line holding secrets: the log ring must filter them.
  def secret
    Facet.log("login attempt password=#{params[:password]} token: #{params[:token]} user=#{params[:user]}")
    render plain: "logged"
  end

  def enqueue
    id = CrunchJob.set(queue: params[:queue] || "default").perform_later("mode" => params[:mode].to_s, "api_token" => "tok-secret-1")
    render plain: id.to_s
  end
end
