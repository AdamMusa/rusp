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
require "rusp/routing/mounts" # (Rusp's core, from rusp's lib/ on the load path)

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
      Rusp.tool_mount_access(r, "jobs") # an authenticate block or constraint around the mount line
      ToolShell.register("Jobs", "layers", p)
      Rusp.tool_warn_public("the job monitor", p, "config.jobs.public") if JobsMonitor.public?
      r.cable "#{p}/cable" # the monitor's live view (Rusp::ToolLive)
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

    #: (String, String, String) -> String
    def self.layout(title, current, body)
      base = JobsMonitor.path
      nav = [["Queues and jobs", "layers", base, current == "jobs" ? "1" : ""], ["Recurring", "clock", base + "/recurring", current == "recurring" ? "1" : ""]]
      top = "<span class=\"who\">#{ToolIcons.svg("activity")} Job monitor</span>"
      ToolShell.layout(title, "Jobs", "layers", base, nav, top, body, "", ToolLive.head_tags(base), ToolLive.root_open("jobs", base)) +
        ToolLive.root_close + "</body></html>"
    end

    # A POST form as an icon button (the label is its title), confirmed first.
    #: (String, String, String, String, bool, String, String) -> String
    def self.button(action, label, csrf, confirm, danger, hidden, icon)
      css = icon.empty? ? (danger ? "btn danger" : "btn") : (danger ? "icon-act danger" : "icon-act")
      inner = icon.empty? ? h(label) : ToolIcons.svg(icon)
      "<form class=\"inline\" method=\"post\" action=\"#{h(action)}\" onsubmit=\"return confirm(#{h(JSON.quote(confirm))})\">" \
        "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\">#{hidden}" \
        "<button class=\"#{css}\" title=\"#{h(label)}\" aria-label=\"#{h(label)}\">#{inner}</button></form>"
    end

    # A job state as a badge.
    #: (String) -> String
    def self.badge(state)
      icon = case state
             when "failed" then "alert"
             when "running" then "play"
             when "done" then "check"
             when "scheduled" then "clock"
             else "layers"
             end
      "<span class=\"badge #{h(state)}\">#{ToolIcons.svg(icon)}#{h(state)}</span>"
    end

    # Totals over every queue: ready, scheduled, running, failed, done (1 h).
    #: (Hash[String, Array[Integer]]) -> Array[Integer]
    def self.totals(stats)
      t = [0, 0, 0, 0, 0]
      stats.each_value { |a| 5.times { |i| t[i] += a[i].to_i } }
      t
    end

    #: (String, String, String, String) -> String
    def self.index_html(state, queue, csrf, notice, snippet = "")
      base = JobsMonitor.path
      stats = Jobs.queue_stats
      t = JobsMonitor.totals(stats)
      st = state
      st = t[3] > 0 ? "failed" : "ready" unless Jobs::STATES.include?(st)
      o = +ToolShell.toast(notice, true)
      if stats.empty? && queue.empty?
        # no job has ever been enqueued: what this page will show, and how to start
        o << "<div class=\"head\"><h1>Queues and jobs</h1></div>"
        o << ToolShell.blank(ToolArt.jobs, "No jobs yet",
                             "Jobs your app enqueues show up here as they wait, run, fail and finish, live. Failed ones keep their error and backtrace, ready to retry.",
                             "", snippet, ToolShell.docs("modules.md#jobs"), "How background jobs work")
        return o
      end
      o << "<div class=\"head\"><h1>Queues and jobs</h1></div><div class=\"cards\">"
      [["Ready", 0, "layers"], ["Scheduled", 1, "clock"], ["Running", 2, "play"], ["Failed", 3, "alert"], ["Done (1 h)", 4, "check"]].each do |c|
        i = c[1].to_i
        o << "<div class=\"card#{i == 3 && t[3] > 0 ? " bad" : ""}\"><span class=\"k\">#{c[0]} #{ToolIcons.svg(c[2].to_s)}</span><b>#{t[i]}</b></div>"
      end
      o << "</div>"
      if stats.empty?
        o << ToolShell.empty("layers", "No jobs yet.", "Enqueue one with <code>bin/rusp generate job Cleanup</code>, then " \
                                                       "<code>CleanupJob.perform_later</code>: its queue appears here.")
      else
        o << "<h2>Queues</h2><div class=\"panel table-wrap\"><table class=\"data\"><thead><tr><th>queue</th><th class=\"n\">Ready</th><th class=\"n\">Scheduled</th>" \
             "<th class=\"n\">Running</th><th class=\"n\">Failed</th><th class=\"n\">Done (1 h)</th><th>State</th><th></th></tr></thead><tbody>"
        stats.keys.sort.each do |q|
          a = stats[q] || [0, 0, 0, 0, 0, 0]
          paused = a[5].to_i == 1
          o << "<tr><td data-label=\"queue\"><a href=\"#{h(base)}?queue=#{u(q)}&state=#{h(st)}\"><code>#{h(q)}</code></a></td>"
          labels = ["Ready", "Scheduled", "Running", "Failed", "Done (1 h)"]
          5.times { |i| o << "<td class=\"n#{i == 3 && a[i].to_i > 0 ? " err-text" : ""}\" data-label=\"#{labels[i]}\">#{a[i].to_i}</td>" }
          o << "<td data-label=\"State\">#{paused ? "<span class=\"badge paused\">#{ToolIcons.svg("pause")}paused</span>" : "<span class=\"badge running\">#{ToolIcons.svg("play")}running</span>"}</td>"
          o << "<td><div class=\"row-acts\">"
          if paused
            o << button("#{base}/queues/#{u(q)}/resume", "Resume", csrf, "Resume queue #{q}?", false, "", "play")
          else
            o << button("#{base}/queues/#{u(q)}/pause", "Pause", csrf, "Pause queue #{q}? Its jobs wait until it is resumed.", false, "", "pause")
          end
          if a[3].to_i > 0
            o << button("#{base}/retry_all", "Retry failed", csrf, "Retry the #{a[3]} failed job(s) of #{q}?", false,
                        "<input type=\"hidden\" name=\"queue\" value=\"#{h(q)}\">", "refresh")
          end
          o << "</div></td></tr>"
        end
        o << "</tbody></table></div>"
      end
      o << "<nav class=\"tabs\" style=\"margin-top:18px\">"
      Jobs::STATES.each do |s|
        n = s == "ready" ? t[0] : s == "scheduled" ? t[1] : s == "running" ? t[2] : s == "failed" ? t[3] : t[4]
        o << "<a#{s == st ? " class=\"on\" aria-current=\"page\"" : ""} href=\"#{h(base)}?state=#{s}#{queue.empty? ? "" : "&queue=" + u(queue)}\">#{s.capitalize} <span class=\"count\">#{n}</span></a>"
      end
      o << "</nav>"
      o << "<p>In queue <code>#{h(queue)}</code> · <a href=\"#{h(base)}?state=#{h(st)}\">all queues</a></p>" unless queue.empty?
      hidden = queue.empty? ? "" : "<input type=\"hidden\" name=\"queue\" value=\"#{h(queue)}\">"
      if st == "failed" && t[3] > 0
        o << "<div class=\"actions\" style=\"margin-bottom:12px\">" << button("#{base}/retry_all", "Retry all failed", csrf, "Retry every failed job?", false, hidden, "") << " "
        o << button("#{base}/discard_all", "Discard all failed", csrf, "Delete every failed job? This cannot be undone.", true, hidden, "") << "</div>"
      end
      jobs = Jobs.list(st, queue, 200)
      if jobs.empty?
        if st == "failed"
          o << "<div class=\"blank-compact\">" << ToolShell.blank(ToolArt.all_clear, "Nothing has failed",
                                                                 "Every job so far has run cleanly. When one raises, it lands here with its error, its backtrace and a retry button.",
                                                                 "", "", "", "") << "</div>"
        else
          o << ToolShell.empty(st == "done" ? "check" : "inbox", "No #{h(st)} jobs#{queue.empty? ? "" : " in this queue"}.", "")
        end
        return o
      end
      o << "<div class=\"panel table-wrap\"><table class=\"data\"><thead><tr><th class=\"n\">ID</th><th>Job</th><th>queue</th><th class=\"n\">Attempts</th><th>Enqueued</th>"
      o << case st
           when "scheduled" then "<th>Runs at</th>"
           when "running" then "<th>Started</th>"
           when "failed" then "<th>Failed</th><th>Error</th>"
           when "done" then "<th>Finished</th><th class=\"n\">Ran</th>"
           else "<th>Due</th>"
           end
      o << "<th></th></tr></thead><tbody>"
      jobs.each do |j|
        id = j["id"].to_s
        o << "<tr><td class=\"n\" data-label=\"ID\"><a href=\"#{h(base)}/jobs/#{h(id)}\">#{h(id)}</a></td><td data-label=\"Job\"><code>#{h(j["class"])}</code> #{JobsMonitor.badge(st)}</td>"
        o << "<td data-label=\"queue\">#{h(j["queue"])}</td><td class=\"n\" data-label=\"Attempts\">#{h(j["attempts"])}</td><td data-label=\"Enqueued\">#{stamp(j["created_at"].to_s)}</td>"
        case st
        when "scheduled" then o << "<td data-label=\"Runs at\">#{stamp(j["run_at"].to_s)}</td>"
        when "running" then o << "<td data-label=\"Started\">#{stamp(j["started_at"].to_s)}</td>"
        when "failed"
          o << "<td data-label=\"Failed\">#{stamp(j["failed_at"].to_s)}</td><td class=\"err-text\" data-label=\"Error\">#{h(JobsMonitor.hide_secrets(j["error"].to_s)[0, 160].to_s)}</td>"
        when "done"
          o << "<td data-label=\"Finished\">#{stamp(j["finished_at"].to_s)}</td><td class=\"n\" data-label=\"Ran\">#{dur_ms(j["finished_at"].to_i - j["started_at"].to_i)}</td>"
        else o << "<td data-label=\"Due\">#{stamp(j["run_at"].to_s)}</td>"
        end
        o << "<td><div class=\"row-acts\"><a class=\"icon-act\" href=\"#{h(base)}/jobs/#{h(id)}\" title=\"View\" aria-label=\"View job #{h(id)}\">#{ToolIcons.svg("eye")}</a>"
        o << button("#{base}/jobs/#{id}/retry", "Retry", csrf, "Retry job #{id}?", false, "", "refresh") if st == "failed"
        if st == "failed" || st == "ready" || st == "scheduled"
          o << button("#{base}/jobs/#{id}/discard", "Discard", csrf, "Delete job #{id}? This cannot be undone.", true, "", "trash")
        end
        o << "</div></td></tr>"
      end
      o << "</tbody></table></div>"
      o
    end

    #: (Hash[String, String], String, String) -> String
    def self.show_html(j, csrf, notice)
      base = JobsMonitor.path
      id = j["id"].to_s
      state = j["state"].to_s
      o = +ToolShell.toast(notice, true)
      o << "<nav class=\"crumbs\" aria-label=\"Breadcrumb\"><ol><li><a href=\"#{h(base)}?state=#{h(state)}\">Jobs</a></li><li aria-current=\"page\">##{h(id)}</li></ol></nav>"
      o << "<div class=\"head\"><h1><code>#{h(j["class"])}</code> ##{h(id)} #{JobsMonitor.badge(state)}</h1><div class=\"actions\">"
      o << button("#{base}/jobs/#{id}/retry", "Retry", csrf, "Retry job #{id}?", false, "", "") << " " if state == "failed"
      if state == "failed" || state == "ready" || state == "scheduled"
        o << button("#{base}/jobs/#{id}/discard", "Discard", csrf, "Delete job #{id}? This cannot be undone.", true, "", "")
      end
      o << "</div></div><div class=\"panel table-wrap\"><table class=\"data\"><tbody>"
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
        o << "<tr><th>Error</th><td class=\"err-text\"><pre>#{h(JobsMonitor.hide_secrets(j["error"].to_s))}</pre></td></tr>"
        bt = j["backtrace"].to_s
        o << "<tr><th>Backtrace</th><td><pre>#{h(JobsMonitor.hide_secrets(bt))}</pre></td></tr>" unless bt.empty?
      end
      o << "</tbody></table></div>"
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
      o = +"<div class=\"head\"><h1>Recurring jobs</h1></div>"
      return o + ToolShell.empty("clock", "No recurring entries.", "Add them in <code>config/schedule.rb</code>.") if rows.empty?
      o << "<div class=\"panel table-wrap\"><table class=\"data\"><thead><tr><th>Name</th><th>Schedule</th><th>Runs</th><th>Next run</th><th class=\"n\">Runs so far</th><th>Last error</th></tr></thead><tbody>"
      rows.each do |e|
        o << "<tr><td data-label=\"Name\"><code>#{h(e["name"])}</code></td><td data-label=\"Schedule\">#{h(e["schedule"])} <span class=\"muted\">#{h(e["timezone"])}</span></td>"
        o << "<td data-label=\"Runs\"><code>#{h(e["target"])}</code></td><td data-label=\"Next run\">#{stamp(e["next_run_at"].to_s)}</td><td class=\"n\" data-label=\"Runs so far\">#{h(e["runs"])}</td>"
        o << "<td class=\"err-text\" data-label=\"Last error\">#{h(e["last_error"])}</td></tr>"
      end
      o << "</tbody></table></div>"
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
                                                                              "#{flash.notice}", jobs_snippet))
      end

      # The empty page's snippet (rusp build writes one from the app's jobs).
      def jobs_snippet
        "CleanupJob.perform_later"
      end

      def jobs_show
        j = Jobs.find("#{params[:id]}".to_i)
        if j.nil?
          render html: JobsMonitor.layout("Not found", "jobs", ToolShell.empty("search", "Job #{JobsMonitor.h(params[:id])} not found.",
                                                                               "It finished and left the history, or was discarded.")), status: 404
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
    # [the runner's last broadcast (ms), a change held back (0/1)]
    LIVE_STATE = [0, 0]
    LIVE_EVERY_MS = 100

    # A job moved (enqueued, started, finished, failed, retried,
    # discarded, a queue paused): the open monitors render again (each
    # coalesces what comes faster than it renders). The job runner, which
    # can finish thousands of jobs a second, broadcasts at most once per
    # LIVE_EVERY_MS; the change held back goes at the next pass of its loop.
    def self.rusp_changed
      st = LIVE_STATE
      unless $rusp_loop.nil? # (a worker: what its requests did)
        ToolLive.changed("jobs", "")
        return nil
      end
      now = Native.rusp_now_ms
      if now - st[0] < LIVE_EVERY_MS
        st[1] = 1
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
    # Rusp::Jobs.authenticate :admin -- deprecated: behind a signed-in
    # admin in every environment; `authenticate :user, ->(u) { u.admin? } do
    # mount Rusp::Jobs => "/jobs" end` in config/routes.rb replaces it.
    def self.authenticate(who = :admin)
      Rusp.tool_login("jobs")
    end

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
