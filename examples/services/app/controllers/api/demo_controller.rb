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
  # n counts renders (a hit renders nothing); cookie=before sets a cookie
  # ahead of cache_page (as a before_action would), cookie=render while
  # rendering; big=1 pads the page past the gzip threshold.
  $demo_renders = 0
  def cached_page
    cookies[:seen] = "1" if params[:cookie].to_s == "before"
    return if cache_page("demo:shared:" + params[:k].to_s)
    cookies[:mine] = "x" if params[:cookie].to_s == "render"
    flash.now[:notice] = params[:flash].to_s unless params[:flash].to_s.empty?
    $demo_renders += 1
    body = "flash=#{flash[:notice]}"
    body += " n=#{$demo_renders}" if params[:n].to_s == "1"
    body += " token=#{form_authenticity_token} again=#{form_authenticity_token}." if params[:token].to_s == "1"
    body += " pad=" + ("abcdefgh" * 120) if params[:big].to_s == "1"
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
           Rusp.cache.write("doomed:fixed", true)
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
    render json: { "runs" => runs, "requests" => Rusp.cache.read("requests").to_s.to_i,
                   "sql_queries_here" => $sql_queries, "cache_store" => Rusp.cache_store.to_s,
                   "comments" => Rusp.cache.read("comments:#{params[:post_id]}").to_s.to_i,
                   "flaky_attempts" => Rusp.cache.read("flaky:attempts").to_s.to_i,
                   "last_demo_event" => Rusp.cache.read("last_demo_event") }
  end

  def counter
    n = Rusp.cache.increment("hits:#{params[:name]}")
    render json: { "n" => n, "pid" => Rusp::Native.rusp_getpid }
  end

  def cache
    ttl = params[:ttl]
    unless params[:text].nil?
      Rusp.cache.write("greeting", { "text" => params[:text].to_s }, expires_in: ttl.nil? ? nil : ttl.to_f)
    end
    v = Rusp.cache.fetch("computed", expires_in: 60) { "computed once" }
    render json: { "greeting" => Rusp.cache.read("greeting"), "computed" => v }
  end

  # The shared store's API for the tests: op = write | read | fetch | multi | delete.
  def cache_ops
    k = params[:k].to_s
    ver = params[:version].to_s
    vopt = ver.empty? ? nil : ver
    ttl = params[:ttl].to_s
    tval = ttl.empty? ? nil : ttl.to_f
    before = Rusp::DB.version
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
        params[:v].to_s + "@" + Rusp::Native.rusp_getpid.to_s
      end
    when "multi"
      out = Rusp.cache.fetch_multi(params[:a].to_s, params[:b].to_s) { |key| "made:" + key }
    when "delete"
      Rusp.cache.delete(k)
    end
    render json: { "value" => out, "db_version_moved" => Rusp::DB.version != before, "pid" => Rusp::Native.rusp_getpid }
  end

  def presence
    render json: Rusp::Presence.list(params[:stream].to_s)
  end

  def make_admin
    u = User.find_by(email: params[:email].to_s)
    u.update(admin: true) if u
    render json: { "ok" => !u.nil? }
  end

  def instrumented
    v = Rusp.instrument("demo.work", size: 3) { [1, 2, 3].sum }
    render json: { "value" => v }
  end

  # POST /api/demo/batch?n=3&fail=2 (the 2nd item fails)
  def batch
    n = params[:n].to_i
    b = Rusp::Batch.new("demo", args: { "label" => "L" })
    n.times { |i| b.add(BatchItemJob, "n" => i + 1, "fail" => params[:fail].to_i == i + 1, "slow" => params[:slow].to_s == "1") }
    b.on_success(BatchSuccessJob).on_failure(BatchFailureJob).on_complete(BatchCompleteJob)
    b.dispatch
    render json: { "id" => b.id }
  end

  # POST /api/demo/chain?fail=2: three steps, the 2nd fails
  def chain
    c = Rusp::Chain.new(args: { "label" => "L", "fail" => params[:fail].to_s })
    3.times { |i| c.add(ChainStepJob, "step" => (i + 1).to_s) }
    c.on_failure(ChainFailedJob).dispatch
    render json: { "id" => c.id }
  end

  def chain_status
    c = Rusp::Chain.find(params[:id].to_i)
    runs = ScheduleRun.where("name LIKE ?", "chain:#{params[:id].to_i}:%").order(:id).pluck(:name)
    render json: { "chain" => c.nil? ? nil : c.as_json, "runs" => runs }
  end

  # The newest inbound emails (Rusp::InboundEmail) and what the mailboxes recorded.
  def inbound
    Rusp::InboundEmail.setup!
    rows = Rusp::DB.execute("SELECT id, status, mailbox, error FROM rusp_inbound_emails ORDER BY id DESC LIMIT 5")
    runs = ScheduleRun.where("name LIKE ?", "mail:%").order(:id).pluck(:name)
    render json: { "emails" => rows, "runs" => runs }
  end

  def batch_status
    b = Rusp::Batch.find(params[:id].to_i)
    if b.nil?
      head :not_found
      return
    end
    runs = ScheduleRun.where("name LIKE ?", "batch:%:#{b.id}%").order(:id).pluck(:name)
    render json: { "batch" => b.as_json, "runs" => runs, "items" => Rusp.cache.read("batch:#{b.id}:items").to_s.to_i }
  end

  def batch_cancel
    b = Rusp::Batch.find(params[:id].to_i)
    b.cancel unless b.nil?
    render json: { "batch" => b.nil? ? nil : b.as_json }
  end

  # POST /api/demo/hook?email=...: webhook + slack + sms notification, now
  def hook
    u = User.find_by(email: params[:email].to_s)
    u.notify_now(HookNotification.new(params[:text].to_s)) if u
    render json: { "ok" => !u.nil?, "sms" => Rusp.cache.read("sms:last") }
  end

  # POST /api/demo/webhook: Rusp::Webhook.deliver directly
  def webhook
    id = Rusp::Webhook.deliver(ENV["HOOK_URL"].to_s + params[:path].to_s, { "event" => "direct", "n" => 1 }, secret: "hook-secret")
    render json: { "job" => id }
  end

  # POST /api/demo/webhook_private: one delivery attempt as the job makes
  # it without RUSP_WEBHOOK_ALLOW_PRIVATE (the SSRF guard).
  def webhook_private
    status = begin
      Rusp::Webhook.post(ENV["HOOK_URL"].to_s + "/private", "{}", "", "{}", "x", false).to_s
    rescue Rusp::HTTP::Error => e
      e.message
    end
    render json: { "result" => status }
  end

  private

  # These endpoints exist for the test-suite only.
  def demo_only
    head :not_found unless ENV["RUSP_DEMO"] == "1"
  end
end
