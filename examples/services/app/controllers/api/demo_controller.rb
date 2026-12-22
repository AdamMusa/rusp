module Api
end

# Endpoints the black-box tests drive: enqueue demo jobs, read what the
# scheduler, jobs, cache and presence did.
class Api::DemoController < ApplicationController
  skip_forgery_protection
  before_action :demo_only

  def jobs
    kind = params[:kind].to_s
    id = case kind
         when "flaky" then FlakyJob.perform_later
         when "doomed" then DoomedJob.perform_later("n" => 1)
         when "discarded" then DiscardedJob.perform_later
         when "unique" then UniqueJob.perform_later("key" => params[:key].to_s)
         when "fix_doomed"
           Facet.cache.write("doomed:fixed", true)
           0
         when "ordered"
           at = Time.now.to_i + 1
           OrderedJob.set(wait_until: at, priority: 5).perform_later("label" => "low")
           OrderedJob.set(wait_until: at, priority: -5).perform_later("label" => "high")
           OrderedJob.set(wait_until: at, queue: :critical, priority: 10).perform_later("label" => "critical")
         else -1
         end
    render json: { "id" => id }
  end

  def stats
    runs = ScheduleRun.order(:id).to_a.map { |r| { "name" => r.name.to_s, "tick" => r.tick.to_i } }
    render json: { "runs" => runs, "requests" => Facet.cache.read("requests").to_s.to_i,
                   "sql_queries_here" => $sql_queries, "cache_store" => Facet.cache_store.to_s,
                   "comments" => Facet.cache.read("comments:#{params[:post_id]}").to_s.to_i,
                   "flaky_attempts" => Facet.cache.read("flaky:attempts").to_s.to_i,
                   "last_demo_event" => Facet.cache.read("last_demo_event") }
  end

  def counter
    n = Facet.cache.increment("hits:#{params[:name]}")
    render json: { "n" => n, "pid" => Facet::Native.facet_getpid }
  end

  def cache
    ttl = params[:ttl]
    unless params[:text].nil?
      Facet.cache.write("greeting", { "text" => params[:text].to_s }, expires_in: ttl.nil? ? nil : ttl.to_f)
    end
    v = Facet.cache.fetch("computed", expires_in: 60) { "computed once" }
    render json: { "greeting" => Facet.cache.read("greeting"), "computed" => v }
  end

  def presence
    render json: Facet::Presence.list(params[:stream].to_s)
  end

  def make_admin
    u = User.find_by(email: params[:email].to_s)
    u.update(admin: true) if u
    render json: { "ok" => !u.nil? }
  end

  def instrumented
    v = Facet.instrument("demo.work", size: 3) { [1, 2, 3].sum }
    render json: { "value" => v }
  end

  private

  # These endpoints exist for the test-suite only.
  def demo_only
    head :not_found unless ENV["FACET_DEMO"] == "1"
  end
end
