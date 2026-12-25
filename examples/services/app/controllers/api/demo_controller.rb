module Api
end

# Endpoints the black-box tests drive: enqueue demo jobs, read what the
# scheduler, jobs, cache and presence did.
class Api::DemoController < ApplicationController
  skip_forgery_protection
  before_action :demo_only

  # A page cached under a key that does not name the viewer (an app's
  # mistake): the framework must not keep one viewer's CSRF token or flash
  # for the next.
  def cached_page
    return if cache_page("demo:shared:" + params[:k].to_s)
    flash.now[:notice] = params[:flash].to_s unless params[:flash].to_s.empty?
    body = "flash=#{flash[:notice]}"
    body += " token=#{form_authenticity_token}" if params[:token].to_s == "1"
    render plain: body
  end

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

  # POST /api/demo/batch?n=3&fail=2 (the 2nd item fails)
  def batch
    n = params[:n].to_i
    b = Facet::Batch.new("demo", args: { "label" => "L" })
    n.times { |i| b.add(BatchItemJob, "n" => i + 1, "fail" => params[:fail].to_i == i + 1, "slow" => params[:slow].to_s == "1") }
    b.on_success(BatchSuccessJob).on_failure(BatchFailureJob).on_complete(BatchCompleteJob)
    b.dispatch
    render json: { "id" => b.id }
  end

  # POST /api/demo/chain?fail=2: three steps, the 2nd fails
  def chain
    c = Facet::Chain.new(args: { "label" => "L", "fail" => params[:fail].to_s })
    3.times { |i| c.add(ChainStepJob, "step" => (i + 1).to_s) }
    c.on_failure(ChainFailedJob).dispatch
    render json: { "id" => c.id }
  end

  def chain_status
    c = Facet::Chain.find(params[:id].to_i)
    runs = ScheduleRun.where("name LIKE ?", "chain:#{params[:id].to_i}:%").order(:id).pluck(:name)
    render json: { "chain" => c.nil? ? nil : c.as_json, "runs" => runs }
  end

  # The newest inbound emails (Facet::InboundEmail) and what the mailboxes recorded.
  def inbound
    Facet::InboundEmail.setup!
    rows = Facet::DB.execute("SELECT id, status, mailbox, error FROM facet_inbound_emails ORDER BY id DESC LIMIT 5")
    runs = ScheduleRun.where("name LIKE ?", "mail:%").order(:id).pluck(:name)
    render json: { "emails" => rows, "runs" => runs }
  end

  def batch_status
    b = Facet::Batch.find(params[:id].to_i)
    if b.nil?
      head :not_found
      return
    end
    runs = ScheduleRun.where("name LIKE ?", "batch:%:#{b.id}%").order(:id).pluck(:name)
    render json: { "batch" => b.as_json, "runs" => runs, "items" => Facet.cache.read("batch:#{b.id}:items").to_s.to_i }
  end

  def batch_cancel
    b = Facet::Batch.find(params[:id].to_i)
    b.cancel unless b.nil?
    render json: { "batch" => b.nil? ? nil : b.as_json }
  end

  # POST /api/demo/hook?email=...: webhook + slack + sms notification, now
  def hook
    u = User.find_by(email: params[:email].to_s)
    u.notify_now(HookNotification.new(params[:text].to_s)) if u
    render json: { "ok" => !u.nil?, "sms" => Facet.cache.read("sms:last") }
  end

  # POST /api/demo/webhook: Facet::Webhook.deliver directly
  def webhook
    id = Facet::Webhook.deliver(ENV["HOOK_URL"].to_s + params[:path].to_s, { "event" => "direct", "n" => 1 }, secret: "hook-secret")
    render json: { "job" => id }
  end

  # POST /api/demo/webhook_private: one delivery attempt as the job makes
  # it without FACET_WEBHOOK_ALLOW_PRIVATE (the SSRF guard).
  def webhook_private
    status = begin
      Facet::Webhook.post(ENV["HOOK_URL"].to_s + "/private", "{}", "", "{}", "x", false).to_s
    rescue Facet::HTTP::Error => e
      e.message
    end
    render json: { "result" => status }
  end

  private

  # These endpoints exist for the test-suite only.
  def demo_only
    head :not_found unless ENV["FACET_DEMO"] == "1"
  end
end
