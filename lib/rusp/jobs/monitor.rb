# The job monitor: queues, jobs by state, retry and discard, pausing a
# queue, recurring entries, and the error and backtrace of failed jobs.
#
#   # config/routes.rb
#   mount Rusp::Jobs => "/jobs"
#
# Access: signed-in admins only, in every environment, unless the app says
# otherwise (docs/modules.md):
#
#   Rusp::Jobs.authenticate_with { |c| c.current_user&.admin? }   # its own rule (all must pass)
#   config.jobs.public = true                                       # open to everyone (RUSP_JOBS_PUBLIC=1)
#
# or a routes constraint around the mount. The controller is
# RuspJobsController (written by `rusp build` with the default rule, or
# the app's own app/controllers/rusp_jobs_controller.rb); pages are
# built here as strings, or app/views/rusp_jobs/index.html.erb and
# show.html.erb when the app has them (@jobs_list, @jobs_queues, @job).
#
# Everything goes through Rusp::Jobs' public functions (list, find,
# queue_stats, retry_job, ...). Every change is a POST with the session's
# CSRF token. The pages are a live view (Rusp::ToolLive): counts, queues and
# the job lists change in place as jobs are enqueued, run, fail and finish
# (the runner and the workers broadcast: Jobs.rusp_changed), tabs and job
# pages open without page loads, and retry, discard and pause run in place. `rusp build` compiles this file in only when the routes
# mount Rusp::Jobs.
require_relative "../routing/mounts"

$rusp_jobs_history = true # keep the newest finished jobs for the "done" tab (Jobs.record_done)

module Rusp
  module JobsMonitor
    PATH = ["/jobs"]
    HOOKS = []

    def self.path
      PATH[0]
    end

    # config.jobs.public = true (RUSP_JOBS_PUBLIC=1): no access rule at all.
    def self.public?
      ENV["RUSP_JOBS_PUBLIC"] == "1"
    end

    #: (Rusp::Router, String) -> void
    def self.draw(r, at)
      env = ENV["RUSP_JOBS_PATH"].to_s
      p = Rusp.tool_path(env.empty? ? at : env, "/jobs")
      PATH[0] = p
      return if ENV["RUSP_JOBS_MONITOR"] == "0"
      Rusp.tool_warn_public("the job monitor", p, "config.jobs.public") if JobsMonitor.public?
      r.cable p + "/cable" # the monitor's live view (Rusp::ToolLive)
      r.get p, to: "rusp_jobs#index"
      r.get p + "/data", to: "rusp_jobs#data"
      r.get p + "/recurring", to: "rusp_jobs#recurring"
      r.post p + "/retry_all", to: "rusp_jobs#retry_all"
      r.post p + "/discard_all", to: "rusp_jobs#discard_all"
      r.get p + "/jobs/:id", to: "rusp_jobs#show"
      r.post p + "/jobs/:id/retry", to: "rusp_jobs#retry_job"
      r.post p + "/jobs/:id/discard", to: "rusp_jobs#discard_job"
      r.post p + "/queues/:queue/pause", to: "rusp_jobs#pause"
      r.post p + "/queues/:queue/resume", to: "rusp_jobs#resume"
      nil
    end

    def self.h(s)
      Rusp.escape_html(s.to_s)
    end

    def self.u(s)
      Rusp.uri_escape(s.to_s)
    end

    #: (String) -> String
    def self.stamp(v)
      i = v.to_i
      return "-" if i <= 0
      t = i > 100_000_000_000 ? i / 1000 : i
      Time.at(t).strftime("%Y-%m-%d %H:%M:%S")
    end

    #: (Integer) -> String
    def self.dur_ms(ms)
      return "-" if ms < 0
      return "#{ms} ms" if ms < 1000
      s = ms / 1000.0
      s < 120 ? "#{s.round(1)} s" : "#{(s / 60).round(1)} min"
    end

    STYLE = "*{box-sizing:border-box}body{margin:0;font:14px/1.45 system-ui,sans-serif;color:#1d1d1f;background:#f5f5f7}" \
            "header{display:flex;align-items:center;gap:16px;padding:10px 20px;background:#1d1d1f;color:#fff}" \
            "header a{color:#fff;text-decoration:none;opacity:.8}header a.on,header b{opacity:1;font-weight:600}" \
            "main{max-width:1200px;margin:0 auto;padding:18px 20px}h1{font-size:20px;margin:0 0 12px}h2{font-size:16px;margin:22px 0 8px}" \
            ".cards{display:flex;gap:10px;flex-wrap:wrap}.card{background:#fff;border:1px solid #e5e5ea;border-radius:8px;padding:10px 14px;min-width:120px}" \
            ".card b{display:block;font-size:20px}.card span{color:#6e6e73;font-size:12px}" \
            "table{width:100%;border-collapse:collapse;background:#fff;border:1px solid #e5e5ea}th,td{text-align:left;padding:7px 10px;border-bottom:1px solid #eee;vertical-align:top}" \
            "th{font-size:12px;color:#6e6e73;font-weight:600}.n{text-align:right}.bad{color:#b00020}.muted{color:#6e6e73}" \
            ".tabs{margin:14px 0 8px}.tabs a{display:inline-block;padding:6px 12px;margin-right:4px;border-radius:6px;background:#e5e5ea;color:inherit;text-decoration:none}" \
            ".tabs a.on{background:#1d1d1f;color:#fff}form.inline{display:inline}button{font:inherit;padding:3px 10px;border-radius:6px;border:1px solid #c7c7cc;background:#fff;cursor:pointer}" \
            "button.danger{color:#b00020}.pill{display:inline-block;padding:1px 8px;border-radius:10px;font-size:12px;background:#e5e5ea}" \
            ".pill.ok{background:#d9f2df}.pill.warn{background:#fff1cc}.pill.bad{background:#fde2e1}pre{white-space:pre-wrap;word-break:break-word;margin:0;font-size:12px}" \
            ".notice{background:#e8f5e9;padding:8px 12px;border-radius:6px;margin-bottom:12px}" \
            "@media (prefers-color-scheme:dark){body{background:#1c1c1e;color:#f2f2f7}.card,table{background:#2c2c2e;border-color:#3a3a3c}" \
            "th,td{border-color:#3a3a3c}.tabs a{background:#3a3a3c}.tabs a.on{background:#f2f2f7;color:#1d1d1f}a{color:#8ab4ff}" \
            "button{background:#3a3a3c;color:#f2f2f7;border-color:#48484a}button.danger,.bad{color:#ff8a80}.pill{background:#3a3a3c}" \
            ".pill.ok{background:#1e4d2b}.pill.warn{background:#5c4813}.pill.bad{background:#5c1f1b}.notice{background:#1e4d2b}}"

    #: (String, String, String) -> String
    def self.layout(title, current, body)
      base = JobsMonitor.path
      o = +"<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
      o << "<meta name=\"robots\" content=\"noindex\"><title>#{h(title)} · Jobs</title><style>#{STYLE}</style>#{ToolLive.head_tags(base)}</head><body>"
      o << ToolLive.root_open("jobs", base) << "<header><b>Jobs</b>"
      o << "<a#{current == "jobs" ? " class=\"on\"" : ""} href=\"#{h(base)}\">Queues and jobs</a>"
      o << "<a#{current == "recurring" ? " class=\"on\"" : ""} href=\"#{h(base)}/recurring\">Recurring</a>"
      o << "</header><main>#{body}</main>" << ToolLive.root_close << "</body></html>"
      o
    end

    #: (String, String, String, String, bool, String) -> String
    def self.button(action, label, csrf, confirm, danger, hidden)
      "<form class=\"inline\" method=\"post\" action=\"#{h(action)}\" onsubmit=\"return confirm(#{h(JSON.quote(confirm))})\">" \
        "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\">#{hidden}" \
        "<button#{danger ? " class=\"danger\"" : ""}>#{h(label)}</button></form>"
    end

    # Totals over every queue: ready, scheduled, running, failed, done (1 h).
    #: (Hash[String, Array[Integer]]) -> Array[Integer]
    def self.totals(stats)
      t = [0, 0, 0, 0, 0]
      stats.each_value { |a| 5.times { |i| t[i] += a[i].to_i } }
      t
    end

    #: (String, String, String, String) -> String
    def self.index_html(state, queue, csrf, notice)
      base = JobsMonitor.path
      stats = Jobs.queue_stats
      t = JobsMonitor.totals(stats)
      st = state
      st = t[3] > 0 ? "failed" : "ready" unless Jobs::STATES.include?(st)
      o = +""
      o << "<div class=\"notice\">#{h(notice)}</div>" unless notice.empty?
      o << "<h1>Queues and jobs</h1><div class=\"cards\">"
      [["Ready", 0], ["Scheduled", 1], ["Running", 2], ["Failed", 3], ["Done (1 h)", 4]].each do |c|
        o << "<div class=\"card\"><b class=\"#{c[1] == 3 && t[3] > 0 ? "bad" : ""}\">#{t[c[1].to_i]}</b><span>#{c[0]}</span></div>"
      end
      o << "</div><h2>Queues</h2><table><tr><th>queue</th><th class=\"n\">Ready</th><th class=\"n\">Scheduled</th><th class=\"n\">Running</th>" \
           "<th class=\"n\">Failed</th><th class=\"n\">Done (1 h)</th><th>State</th><th></th></tr>"
      stats.keys.sort.each do |q|
        a = stats[q] || [0, 0, 0, 0, 0, 0]
        paused = a[5].to_i == 1
        o << "<tr><td><a href=\"#{h(base)}?queue=#{u(q)}&state=#{h(st)}\"><code>#{h(q)}</code></a></td>"
        5.times { |i| o << "<td class=\"n#{i == 3 && a[i].to_i > 0 ? " bad" : ""}\">#{a[i].to_i}</td>" }
        o << "<td>#{paused ? "<span class=\"pill warn\">paused</span>" : "<span class=\"pill ok\">running</span>"}</td><td>"
        if paused
          o << button("#{base}/queues/#{u(q)}/resume", "Resume", csrf, "Resume queue #{q}?", false, "")
        else
          o << button("#{base}/queues/#{u(q)}/pause", "Pause", csrf, "Pause queue #{q}? Its jobs wait until it is resumed.", false, "")
        end
        if a[3].to_i > 0
          o << " " << button("#{base}/retry_all", "Retry failed", csrf, "Retry the #{a[3]} failed job(s) of #{q}?", false,
                             "<input type=\"hidden\" name=\"queue\" value=\"#{h(q)}\">")
        end
        o << "</td></tr>"
      end
      o << "</table>"
      o << "<p class=\"muted\">No jobs yet. Enqueue one with <code>bin/rusp generate job Cleanup</code>, then " \
           "<code>CleanupJob.perform_later</code>: its queue appears here.</p>" if stats.empty?
      o << "<nav class=\"tabs\">"
      Jobs::STATES.each do |s|
        n = s == "ready" ? t[0] : s == "scheduled" ? t[1] : s == "running" ? t[2] : s == "failed" ? t[3] : t[4]
        o << "<a#{s == st ? " class=\"on\"" : ""} href=\"#{h(base)}?state=#{s}#{queue.empty? ? "" : "&queue=" + u(queue)}\">#{s.capitalize} (#{n})</a>"
      end
      o << "</nav>"
      o << "<p>queue <code>#{h(queue)}</code> · <a href=\"#{h(base)}?state=#{h(st)}\">all queues</a></p>" unless queue.empty?
      hidden = queue.empty? ? "" : "<input type=\"hidden\" name=\"queue\" value=\"#{h(queue)}\">"
      if st == "failed" && t[3] > 0
        o << "<p>" << button("#{base}/retry_all", "Retry all failed", csrf, "Retry every failed job?", false, hidden) << " "
        o << button("#{base}/discard_all", "Discard all failed", csrf, "Delete every failed job? This cannot be undone.", true, hidden) << "</p>"
      end
      jobs = Jobs.list(st, queue, 200)
      if jobs.empty?
        o << "<p class=\"muted\">No #{h(st)} jobs.</p>"
        return o
      end
      o << "<table><tr><th class=\"n\">ID</th><th>Job</th><th>queue</th><th class=\"n\">Attempts</th><th>Enqueued</th>"
      o << case st
           when "scheduled" then "<th>Runs at</th>"
           when "running" then "<th>Started</th>"
           when "failed" then "<th>Failed</th><th>Error</th>"
           when "done" then "<th>Finished</th><th class=\"n\">Ran</th>"
           else "<th>Due</th>"
           end
      o << "<th></th></tr>"
      jobs.each do |j|
        id = j["id"].to_s
        o << "<tr><td class=\"n\"><a href=\"#{h(base)}/jobs/#{h(id)}\">#{h(id)}</a></td><td><code>#{h(j["class"])}</code></td>"
        o << "<td>#{h(j["queue"])}</td><td class=\"n\">#{h(j["attempts"])}</td><td>#{stamp(j["created_at"].to_s)}</td>"
        case st
        when "scheduled" then o << "<td>#{stamp(j["run_at"].to_s)}</td>"
        when "running" then o << "<td>#{stamp(j["started_at"].to_s)}</td>"
        when "failed"
          o << "<td>#{stamp(j["failed_at"].to_s)}</td><td class=\"bad\">#{h(JobsMonitor.hide_secrets(j["error"].to_s)[0, 160].to_s)}</td>"
        when "done"
          o << "<td>#{stamp(j["finished_at"].to_s)}</td><td class=\"n\">#{dur_ms(j["finished_at"].to_i - j["started_at"].to_i)}</td>"
        else o << "<td>#{stamp(j["run_at"].to_s)}</td>"
        end
        o << "<td>"
        o << button("#{base}/jobs/#{id}/retry", "Retry", csrf, "Retry job #{id}?", false, "") << " " if st == "failed"
        if st == "failed" || st == "ready" || st == "scheduled"
          o << button("#{base}/jobs/#{id}/discard", "Discard", csrf, "Delete job #{id}? This cannot be undone.", true, "")
        end
        o << "</td></tr>"
      end
      o << "</table>"
      o
    end

    #: (Hash[String, String], String, String) -> String
    def self.show_html(j, csrf, notice)
      base = JobsMonitor.path
      id = j["id"].to_s
      state = j["state"].to_s
      o = +"<p><a href=\"#{h(base)}?state=#{h(state)}\">&larr; Jobs</a></p>"
      o << "<div class=\"notice\">#{h(notice)}</div>" unless notice.empty?
      o << "<h1><code>#{h(j["class"])}</code> ##{h(id)} <span class=\"pill #{state == "failed" ? "bad" : state == "done" ? "ok" : ""}\">#{h(state)}</span></h1>"
      o << "<table>"
      [["queue", "queue"], ["Attempts", "attempts"], ["Priority", "priority"]].each do |kv|
        v = j[kv[1].to_s].to_s
        o << "<tr><th>#{kv[0]}</th><td>#{h(v)}</td></tr>" unless v.empty?
      end
      [["Enqueued", "created_at"], ["Run at", "run_at"], ["Started", "started_at"], ["Failed", "failed_at"], ["Finished", "finished_at"]].each do |kv|
        v = j[kv[1].to_s].to_s
        o << "<tr><th>#{kv[0]}</th><td>#{stamp(v)}</td></tr>" unless v.empty? || v == "0"
      end
      o << "<tr><th>Arguments</th><td><pre>#{h(JobsMonitor.hide_secrets(j["args"].to_s))}</pre></td></tr>"
      unless j["error"].to_s.empty?
        o << "<tr><th>Error</th><td class=\"bad\"><pre>#{h(JobsMonitor.hide_secrets(j["error"].to_s))}</pre></td></tr>"
        bt = j["backtrace"].to_s
        o << "<tr><th>Backtrace</th><td><pre>#{h(JobsMonitor.hide_secrets(bt))}</pre></td></tr>" unless bt.empty?
      end
      o << "</table><p>"
      o << button("#{base}/jobs/#{id}/retry", "Retry", csrf, "Retry job #{id}?", false, "") << " " if state == "failed"
      if state == "failed" || state == "ready" || state == "scheduled"
        o << button("#{base}/jobs/#{id}/discard", "Discard", csrf, "Delete job #{id}? This cannot be undone.", true, "")
      end
      o << "</p>"
      o
    end

    # Secret-looking argument values and error text are hidden.
    #: (String) -> String
    def self.hide_secrets(s)
      s.gsub(/("(?:[\w-]*(?:password|passwd|secret|token|api_key|apikey|authorization|cookie|session|credential|private_key|otp))"\s*:\s*)"(?:\\.|[^"\\])*"/i) { |m| m.sub(/:\s*".*\z/m, ": \"[FILTERED]\"") }
    end

    # The recurring entries of config/schedule.rb, when the scheduler is
    # compiled in.
    #: () -> Array[Hash[String, String]]
    def self.recurring
      data = Jobs.dashboard
      JobsController.rusp_build.rusp_monitor_extra(data)
      out = [{ "" => "" }]
      out.clear
      sched = data["schedule"]
      return out unless sched.is_a?(Array)
      sched.each do |e|
        next unless e.is_a?(Hash)
        row = { "name" => e["name"].to_s }
        row["schedule"] = e["schedule"].to_s
        row["timezone"] = e["timezone"].to_s
        row["target"] = e["target"].to_s
        row["next_run_at"] = e["next_run_at"].to_s
        row["runs"] = e["runs"].to_s
        row["last_error"] = e["last_error"].to_s
        out << row
      end
      out
    end

    #: () -> String
    def self.recurring_html
      rows = JobsMonitor.recurring
      o = +"<h1>Recurring jobs</h1>"
      return o + "<p class=\"muted\">No recurring entries (config/schedule.rb).</p>" if rows.empty?
      o << "<table><tr><th>Name</th><th>Schedule</th><th>Runs</th><th>Next run</th><th class=\"n\">Runs so far</th><th>Last error</th></tr>"
      rows.each do |e|
        o << "<tr><td><code>#{h(e["name"])}</code></td><td>#{h(e["schedule"])} <span class=\"muted\">#{h(e["timezone"])}</span></td>"
        o << "<td><code>#{h(e["target"])}</code></td><td>#{stamp(e["next_run_at"].to_s)}</td><td class=\"n\">#{h(e["runs"])}</td>"
        o << "<td class=\"bad\">#{h(e["last_error"])}</td></tr>"
      end
      o << "</table>"
      o
    end

    # The controller's actions (RuspJobsController includes this; its
    # before_action, written by `rusp build`, decides who may use them).
    module Actions
      def jobs_index
        @jobs_queues = Jobs.queue_stats
        @jobs_list = Jobs.list("#{params[:state]}".empty? ? "ready" : "#{params[:state]}", "#{params[:queue]}", 200)
        return render("rusp_jobs/index") if rusp_view?("rusp_jobs/index")
        response.headers["Cache-Control"] = "no-store"
        render html: JobsMonitor.layout("Queues", "jobs", JobsMonitor.index_html("#{params[:state]}", "#{params[:queue]}", "#{form_authenticity_token}",
                                                                              "#{flash.notice}"))
      end

      def jobs_show
        j = Jobs.find("#{params[:id]}".to_i)
        if j.nil?
          render html: JobsMonitor.layout("Not found", "jobs", "<h1>Job #{JobsMonitor.h(params[:id])} not found</h1>" \
                                                               "<p class=\"muted\">It finished and left the history, or was discarded.</p>"), status: 404
          return
        end
        @job = j
        return render("rusp_jobs/show") if rusp_view?("rusp_jobs/show")
        response.headers["Cache-Control"] = "no-store"
        render html: JobsMonitor.layout("Job #{j["id"]}", "jobs", JobsMonitor.show_html(j, "#{form_authenticity_token}", "#{flash.notice}"))
      end

      def jobs_recurring
        render html: JobsMonitor.layout("Recurring", "recurring", JobsMonitor.recurring_html)
      end

      # The monitor's numbers as JSON (counts per state, per queue, paused queues).
      def jobs_data
        stats = Jobs.queue_stats
        t = JobsMonitor.totals(stats)
        queues = { "" => { "" => 0 } }
        queues.clear
        stats.each do |q, a|
          queues[q] = { "ready" => a[0].to_i, "scheduled" => a[1].to_i, "running" => a[2].to_i, "failed" => a[3].to_i, "done" => a[4].to_i,
                        "paused" => a[5].to_i }
        end
        counts = { "ready" => t[0], "scheduled" => t[1], "running" => t[2], "failed" => t[3], "done" => t[4] }
        response.headers["Cache-Control"] = "no-store"
        render json: { "counts" => counts, "queues" => queues }
      end

      def jobs_retry
        id = "#{params[:id]}"
        ok = id.match?(/\A\d+\z/) && Jobs.retry_job(id.to_i)
        Jobs.rusp_changed
        redirect_to JobsMonitor.path + "/jobs/" + id, notice: ok ? "Job #{id} queued again." : "Job #{id} is not a failed job."
      end

      def jobs_discard
        id = "#{params[:id]}"
        ok = id.match?(/\A\d+\z/) && Jobs.discard_job(id.to_i)
        Jobs.rusp_changed
        redirect_to JobsMonitor.path, notice: ok ? "Job #{id} discarded." : "Job #{id} could not be discarded (running or gone)."
      end

      def jobs_retry_all
        n = Jobs.retry_all_failed("#{params[:queue]}")
        Jobs.rusp_changed
        redirect_to JobsMonitor.path + "?state=ready", notice: "#{n} failed job(s) queued again."
      end

      def jobs_discard_all
        n = Jobs.discard_all_failed("#{params[:queue]}")
        Jobs.rusp_changed
        redirect_to JobsMonitor.path + "?state=failed", notice: "#{n} failed job(s) discarded."
      end

      def jobs_pause
        q = "#{params[:queue]}"
        Jobs.pause_queue(q) unless q.empty?
        Jobs.rusp_changed
        redirect_to JobsMonitor.path, notice: "Paused queue #{q}."
      end

      def jobs_resume
        q = "#{params[:queue]}"
        Jobs.resume_queue(q) unless q.empty?
        Jobs.rusp_changed
        redirect_to JobsMonitor.path, notice: "Resumed queue #{q}."
      end
    end
  end

  module Jobs
    # [the last broadcast (ms), a change held back (0/1), a flush scheduled (0/1)]
    LIVE_STATE = [0, 0, 0]
    LIVE_EVERY_MS = 100

    # A job moved (enqueued, started, finished, failed, retried,
    # discarded, a queue paused): the open monitors render again. At most
    # one broadcast per LIVE_EVERY_MS from a process; the change of a burst
    # held back goes at the end of it (a coroutine in a worker, the next
    # pass of the runner's loop).
    def self.rusp_changed
      st = LIVE_STATE
      now = Native.rusp_now_ms
      if now - st[0] < LIVE_EVERY_MS
        st[1] = 1
        if st[2] == 0 && Co.on?
          st[2] = 1
          Rusp.spawn do
            Rusp.sleep_ms(LIVE_EVERY_MS)
            LIVE_STATE[2] = 0
            Jobs.rusp_changed_flush
          end
        end
        return nil
      end
      st[0] = now
      st[1] = 0
      ToolLive.changed("jobs", "")
      nil
    end

    def self.rusp_changed_flush
      st = LIVE_STATE
      return nil if st[1] == 0 || Native.rusp_now_ms - st[0] < LIVE_EVERY_MS
      Jobs.rusp_changed
    end

    # `mount Rusp::Jobs => "/jobs"` in config/routes.rb.
    #: (Rusp::Router, String) -> void
    def self.rusp_mount(r, at)
      JobsMonitor.draw(r, at)
    end

    # Rusp::Jobs.authenticate_with { |controller| ... }: who may use the
    # monitor, instead of the default (a signed-in admin). Several rules
    # must all pass.
    def self.authenticate_with(&block)
      JobsMonitor::HOOKS << block
      nil
    end
  end

  class JobsController
    # The schedule (with rusp/scheduler), for the recurring page.
    def rusp_monitor_extra(data)
      rusp_dashboard_extra(data)
    end
  end
end
