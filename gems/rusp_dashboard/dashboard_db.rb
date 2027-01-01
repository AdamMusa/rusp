# The dashboard's database-backed pages (`rusp build` adds this file for
# apps with a database): Database (SQL fingerprints, SQLite file and page
# stats, migrations) and Jobs (queues, states, job
# detail, retry / discard / retry-all / pause-resume, the schedule, the
# runner's heartbeat), plus presence on the WebSockets page.
module Rusp
  module Dashboard
    #: (String, String) -> bool
    def self.job_action(kind, id)
      return false if id.to_i <= 0
      kind == "retry" ? Jobs.retry_job(id.to_i) : Jobs.discard_job(id.to_i)
    end

    #: (String, String) -> Integer
    def self.bulk_action(kind, queue)
      kind == "retry" ? Jobs.retry_all_failed(queue) : Jobs.discard_all_failed(queue)
    end

    #: (String, String) -> bool
    def self.queue_action(kind, queue)
      return false if queue.empty?
      kind == "pause" ? Jobs.pause_queue(queue) : Jobs.resume_queue(queue)
    end

    def self.cache_store_name
      Rusp.cache_store_label
    end

    # ---- Database ---------------------------------------------------------------------

    def self.pragma(name)
      rows = DB.schema_query("PRAGMA #{name}")
      return "" if rows.empty?
      r = rows[0]
      v = r[name]
      v.nil? ? r.values.first.to_s : v.to_s
    end

    def self.page_database(o)
      hp = procs_and_head
      procs = hp[1]
      n = TelemetryReport.total(procs, TelemetryReport::P_DB)
      us = TelemetryReport.total(procs, TelemetryReport::P_DB_US)
      out = +"<h1>Database</h1><div class=\"cards\">"
      out << card("Statements", num(n))
      out << card("Time in SQL", dur(us.to_f))
      out << card("Mean", n > 0 ? dur(us.to_f / n) : "-")
      if DB.kind > 0
        out << Dashboard.remote_database_cards
      else
        path = DB.path
        size = File.exist?(path) ? File.size(path) : 0
        wal = File.exist?(path + "-wal") ? File.size(path + "-wal") : 0
        out << card("File", bytes(size))
        out << card("WAL", bytes(wal))
        out << card("Page size", bytes(pragma("page_size").to_i))
        out << card("Pages", num(pragma("page_count").to_i))
        out << card("Free pages", num(pragma("freelist_count").to_i))
        out << card("Journal", pragma("journal_mode"))
        out << "</div><p class=\"muted\"><code>#{h(path)}</code> · SQLite #{h(DB.schema_query("SELECT sqlite_version() AS v")[0]["v"].to_s)}</p>"
      end
      win = opt(o, "window", "300").to_i
      win = 300 if win <= 0
      rp = window_res(win)
      out << window_tabs("database", o)
      out << series_charts(TelemetryReport.series(rp[0], rp[1]), rp[0], ["db"])
      sort = opt(o, "sort", "total")
      rows = TelemetryReport.sqls
      field = sort == "count" ? 1 : sort == "max" ? 4 : sort == "rows" ? 2 : 3
      rows = rows.sort_by { |r| -TelemetryReport.num(r, field) }
      out << "<h2>Statements by fingerprint</h2><p class=\"muted\">Literals and bound values are replaced by <code>?</code>: no data is recorded. The job runner's own polling is not counted.</p>"
      out << "<table><tr><th>SQL</th>"
      [["count", "Count"], ["total", "Total"], ["mean", "Mean"], ["max", "Max"], ["rows", "Rows"]].each do |c|
        label = c[1].to_s + (c[0] == sort ? " ▾" : "")
        if c[0] == "mean"
          out << "<th class=\"n\">#{label}</th>"
        else
          out << "<th class=\"n\"><a rusp-patch href=\"#{Dashboard.base}/database?window=#{win}&sort=#{c[0]}\">#{h(label)}</a></th>"
        end
      end
      out << "</tr>"
      rows.first(100).each do |r|
        c = TelemetryReport.int(r, 1)
        t = TelemetryReport.num(r, 3)
        out << "<tr><td><code>#{h(TelemetryReport.str(r, 0))}</code></td><td class=\"n\">#{num(c)}</td><td class=\"n\">#{dur(t)}</td>" \
               "<td class=\"n\">#{dur(c > 0 ? t / c : 0.0)}</td><td class=\"n\">#{dur(TelemetryReport.num(r, 4))}</td>" \
               "<td class=\"n\">#{num(TelemetryReport.int(r, 2))}</td></tr>"
      end
      out << "</table><h2>Tables</h2><table><tr><th>Table</th><th class=\"n\">Rows</th></tr>"
      DB.table_names.each do |t|
        cnt = DB.schema_query("SELECT COUNT(*) AS n FROM #{DB.quote_name(t)}")[0]["n"].to_i
        out << "<tr><td><code>#{h(t)}</code></td><td class=\"n\">#{num(cnt)}</td></tr>"
      end
      out << "</table><h2>Migrations</h2>"
      status = Rusp.migration_status
      if status.empty?
        out << "<p class=\"muted\">No migrations.</p>"
      else
        out << "<table><tr><th>Version</th><th>Name</th><th>Status</th></tr>"
        status.each do |m|
          up = m["status"].to_s == "up"
          out << "<tr><td class=\"mono\">#{h(m["version"].to_s)}</td><td>#{h(m["name"].to_s)}</td>" \
                 "<td class=\"#{up ? "ok" : "warn"}\">#{up ? "up" : "pending"}</td></tr>"
        end
        out << "</table>"
      end
      out
    end

    # PostgreSQL / MySQL: the database's size and the server's connections.
    def self.remote_database_cards
      out = +""
      if DB.kind == 1
        size = DB.schema_query("SELECT pg_database_size(current_database()) AS n")[0]["n"].to_i
        conns = DB.schema_query("SELECT COUNT(*) AS n FROM pg_stat_activity WHERE datname = current_database()")[0]["n"].to_i
      else
        size = DB.schema_query("SELECT COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0) AS n FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()")[0]["n"].to_i
        conns = DB.schema_query("SELECT COUNT(*) AS n FROM information_schema.PROCESSLIST WHERE DB = DATABASE()")[0]["n"].to_i
      end
      out << card("Size", bytes(size))
      out << card("Connections", num(conns))
      out << card("Statements cached", num(DB.remote.cached_statements))
      out << "</div><p class=\"muted\"><code>#{h(DB.config.describe)}</code> · #{h(DB.adapter_name)} #{h(DB.remote.server_version)}</p>"
      out
    end

    # ---- presence ---------------------------------------------------------------------

    def self.presence_section
      return "" unless DB.table_exists?("rusp_presence")
      rows = DB.schema_query("SELECT stream, COUNT(DISTINCT key) AS n, COUNT(*) AS c FROM rusp_presence GROUP BY stream ORDER BY n DESC LIMIT 100")
      out = +"<h2>Presence</h2>"
      if rows.empty?
        out << "<p class=\"muted\">Nobody tracked.</p>"
        return out
      end
      out << "<table><tr><th>Stream</th><th class=\"n\">Present (keys)</th><th class=\"n\">Connections</th></tr>"
      rows.each do |r|
        out << "<tr><td><code>#{h(r["stream"].to_s)}</code></td><td class=\"n\">#{r["n"].to_i}</td><td class=\"n\">#{r["c"].to_i}</td></tr>"
      end
      out << "</table>"
      out
    end

    # ---- Jobs -------------------------------------------------------------------------

    def self.post_button(action, label, csrf, confirm, danger = false, hidden = "")
      "<form class=\"inline\" method=\"post\" action=\"#{h(action)}\" data-confirm=\"#{h(confirm)}\" rusp-submit=\"dash_post\" rusp-value-_rl_to=\"#{h(action)}\">" \
        "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\">#{hidden}" \
        "<button#{danger ? " class=\"danger\"" : ""}>#{h(label)}</button></form>"
    end

    #: (String) -> String
    def self.ms_stamp(v)
      i = v.to_i
      return "-" if i <= 0
      i > 100_000_000_000 ? stamp(i * 1000) : stamp(i * 1_000_000)
    end

    # The runner process's slot.
    def self.runner_proc(procs)
      procs.each { |p| return p if TelemetryReport.int(p, TelemetryReport::P_KIND) == 2 }
      nil
    end

    def self.page_jobs(o)
      Jobs.ensure_setup
      csrf = o["csrf"].to_s
      state = opt(o, "state", "")
      queue = o["queue"].to_s
      hp = procs_and_head
      head = hp[0]
      procs = hp[1]
      now = TelemetryReport.int(head, 11)
      stats = Jobs.queue_stats
      totals = [0, 0, 0, 0, 0]
      stats.each_value { |a| 5.times { |i| totals[i] += a[i] } }
      state = totals[3] > 0 ? "failed" : "ready" if state.empty?
      out = +"<h1>Jobs</h1><div class=\"cards\">"
      rp = runner_proc(procs)
      if rp.nil?
        out << card("Job runner", "not running")
      else
        hb = TelemetryReport.int(rp, TelemetryReport::P_HEARTBEAT)
        alive = TelemetryReport.int(rp, TelemetryReport::P_ALIVE) == 1
        out << card("Job runner", alive ? "PID #{TelemetryReport.int(rp, TelemetryReport::P_PID)}" : "down")
        out << card("Heartbeat", hb > 0 ? ago(hb, now) : "-")
        out << card("Done (all time)", num(TelemetryReport.int(rp, TelemetryReport::P_JOBS_OK)))
        out << card("Failed attempts", num(TelemetryReport.int(rp, TelemetryReport::P_JOBS_FAIL)))
      end
      out << card("Enqueued", num(TelemetryReport.total(procs, TelemetryReport::P_JOBS_ENQ)))
      out << "</div>"
      out << series_charts(TelemetryReport.series(1, 300), 1, ["jobs"])
      # queues
      out << "<h2>Queues</h2><table><tr><th>queue</th><th class=\"n\">Ready</th><th class=\"n\">Scheduled</th><th class=\"n\">Running</th>" \
             "<th class=\"n\">Failed</th><th class=\"n\">Done (1 h)</th><th>Throughput (per minute, 1 h)</th><th>State</th><th></th></tr>"
      stats.keys.sort.each do |q|
        a = stats[q] || [0, 0, 0, 0, 0, 0]
        paused = a[5] == 1
        per_min = Jobs.done_per_minute(q).map(&:to_f)
        out << "<tr><td><a rusp-patch href=\"#{Dashboard.base}/jobs?queue=#{uri(q)}&state=#{state}\"><code>#{h(q)}</code></a></td>"
        5.times { |i| out << "<td class=\"n#{i == 3 && a[i] > 0 ? " bad" : ""}\">#{num(a[i])}</td>" }
        out << "<td style=\"width:180px\">#{sparkline(per_min)}</td>"
        out << "<td>#{paused ? "<span class=\"pill warn\">paused</span>" : "<span class=\"pill ok\">running</span>"}</td><td>"
        if paused
          out << post_button("#{Dashboard.base}/queues/#{uri(q)}/resume", "Resume", csrf, "Resume queue #{q}?")
        else
          out << post_button("#{Dashboard.base}/queues/#{uri(q)}/pause", "Pause", csrf, "Pause queue #{q}? Its jobs wait until it is resumed.")
        end
        out << " " + post_button("#{Dashboard.base}/jobs/retry_all", "Retry failed", csrf, "Retry all #{a[3]} failed jobs of #{q}?", false,
                                 "<input type=\"hidden\" name=\"queue\" value=\"#{h(q)}\">") if a[3] > 0
        out << "</td></tr>"
      end
      out << "</table>"
      out << "<p class=\"muted\">No jobs yet. Enqueue one with <code>bin/rusp generate job Cleanup</code>, then " \
             "<code>CleanupJob.perform_later</code>: its queue appears here.</p>" if stats.empty?
      # states
      out << "<div class=\"tabs\">"
      labels = { "ready" => totals[0], "scheduled" => totals[1], "running" => totals[2], "failed" => totals[3], "done" => totals[4] }
      Jobs::STATES.each do |s|
        on = s == state ? " class=\"on\"" : ""
        out << "<a#{on} rusp-patch href=\"#{Dashboard.base}/jobs?state=#{s}#{queue.empty? ? "" : "&queue=" + uri(queue)}\">#{s} (#{num(labels[s] || 0)}#{s == "done" ? " in 1 h" : ""})</a>"
      end
      out << "</div>"
      out << "<p>queue: <code>#{h(queue)}</code> · <a rusp-patch href=\"#{Dashboard.base}/jobs?state=#{state}\">all queues</a></p>" unless queue.empty?
      if state == "failed" && totals[3] > 0
        hidden = queue.empty? ? "" : "<input type=\"hidden\" name=\"queue\" value=\"#{h(queue)}\">"
        out << "<p>" + post_button("#{Dashboard.base}/jobs/retry_all", "Retry all failed", csrf, "Retry every failed job#{queue.empty? ? "" : " of " + queue}?", false, hidden) +
               " " + post_button("#{Dashboard.base}/jobs/discard_all", "Discard all failed", csrf, "Delete every failed job#{queue.empty? ? "" : " of " + queue}? This cannot be undone.", true, hidden) + "</p>"
      end
      jobs = Jobs.list(state, queue, 100)
      if jobs.empty?
        out << "<p class=\"muted\">No #{h(state)} jobs.</p>"
      else
        out << "<table><tr><th class=\"n\">ID</th><th>Job</th><th>queue</th><th class=\"n\">Attempts</th><th>Enqueued</th>"
        out << case state
               when "scheduled" then "<th>Runs at</th>"
               when "running" then "<th>Started</th>"
               when "failed" then "<th>Failed</th><th>Error</th>"
               when "done" then "<th>Finished</th><th class=\"n\">Waited</th><th class=\"n\">Ran</th>"
               else "<th>Due</th>"
               end
        out << "<th></th></tr>"
        jobs.each do |j|
          id = j["id"].to_s
          out << "<tr><td class=\"n\"><a rusp-patch href=\"#{Dashboard.base}/jobs/#{h(id)}\">#{h(id)}</a></td><td><code>#{h(j["class"].to_s)}</code></td>" \
                 "<td>#{h(j["queue"].to_s)}</td><td class=\"n\">#{h(j["attempts"].to_s)}</td><td>#{ms_stamp(j["created_at"].to_s)}</td>"
          case state
          when "scheduled" then out << "<td>#{ms_stamp(j["run_at"].to_s)}</td>"
          when "running" then out << "<td>#{ms_stamp(j["started_at"].to_s)}</td>"
          when "failed" then out << "<td>#{ms_stamp(j["failed_at"].to_s)}</td><td class=\"bad\">#{h(Telemetry.filter_secrets(j["error"].to_s)[0, 160].to_s)}</td>"
          when "done"
            started = j["started_at"].to_i
            fin = j["finished_at"].to_i
            out << "<td>#{ms_stamp(j["finished_at"].to_s)}</td><td class=\"n\">#{dur(((started - j["created_at"].to_i * 1000) * 1000).to_f)}</td>" \
                   "<td class=\"n\">#{dur(((fin - started) * 1000).to_f)}</td>"
          else out << "<td>#{ms_stamp(j["run_at"].to_s)}</td>"
          end
          out << "<td>"
          if state == "failed"
            out << post_button("#{Dashboard.base}/jobs/#{h(id)}/retry", "Retry", csrf, "Retry job #{id}?") + " "
          end
          if state == "failed" || state == "ready" || state == "scheduled"
            out << post_button("#{Dashboard.base}/jobs/#{h(id)}/discard", "Discard", csrf, "Delete job #{id}? This cannot be undone.", true,
                               "<input type=\"hidden\" name=\"state\" value=\"#{h(state)}\">")
          end
          out << "</td></tr>"
        end
        out << "</table>"
      end
      out << schedule_section
      out
    end

    # A tiny inline chart (no axes).
    #: (Array[Float]) -> String
    def self.sparkline(vals)
      mx = 0.0
      vals.each { |v| mx = v if v > mx }
      mx = 1.0 if mx <= 0
      pts = +""
      n = vals.size
      vals.each_with_index do |v, i|
        x = n > 1 ? i * 160.0 / (n - 1) : 160.0
        pts << "#{x.round(1)},#{(22 - 20 * v / mx).round(1)} "
      end
      "<svg viewBox=\"0 0 160 24\" style=\"height:24px\"><polyline class=\"s0\" points=\"#{pts}\"/></svg>"
    end

    # The scheduler's entries (when rusp/scheduler is compiled in), through
    # the jobs dashboard's extension point.
    def self.schedule_section
      data = Jobs.dashboard
      JobsController.rusp_build.rusp_dashboard_data(data)
      sched = data["schedule"]
      return "" unless sched.is_a?(Array)
      out = +"<h2>Schedule</h2>"
      return out + "<p class=\"muted\">No recurring entries.</p>" if sched.empty?
      out << "<table><tr><th>Name</th><th>Schedule</th><th>Runs</th><th>Next run</th><th class=\"n\">Runs so far</th><th>Last error</th></tr>"
      sched.each do |e|
        next unless e.is_a?(Hash)
        nxt = e["next_run_at"].to_s.to_i
        out << "<tr><td><code>#{h(e["name"].to_s)}</code></td><td>#{h(e["schedule"].to_s)} <span class=\"muted\">#{h(e["timezone"].to_s)}</span></td>" \
               "<td><code>#{h(e["target"].to_s)}</code></td><td>#{nxt > 0 ? stamp(nxt * 1_000_000) : "-"}</td>" \
               "<td class=\"n\">#{h(e["runs"].to_s)}</td><td class=\"bad\">#{h(e["last_error"].to_s)}</td></tr>"
      end
      out << "</table>"
      out
    end

    def self.page_job(o)
      Jobs.ensure_setup
      csrf = o["csrf"].to_s
      id = o["job"].to_s
      j = Jobs.find(id.to_i)
      out = +"<p><a rusp-patch href=\"#{Dashboard.base}/jobs\">← Jobs</a></p>"
      if j.nil?
        out << "<h1>Job #{h(id)} not found</h1><p class=\"muted\">It finished and left the history, or was discarded.</p>"
        return out
      end
      state = j["state"].to_s
      out << "<h1><code>#{h(j["class"].to_s)}</code> ##{h(id)} <span class=\"pill #{state == "failed" ? "bad" : state == "done" ? "ok" : ""}\">#{h(state)}</span></h1>"
      out << "<table><tr><th>queue</th><td>#{h(j["queue"].to_s)}</td></tr><tr><th>Attempts</th><td>#{h(j["attempts"].to_s)}</td></tr>"
      out << "<tr><th>Priority</th><td>#{h(j["priority"].to_s)}</td></tr>" unless j["priority"].to_s.empty?
      out << "<tr><th>Enqueued</th><td>#{ms_stamp(j["created_at"].to_s)}</td></tr>"
      out << "<tr><th>Run at</th><td>#{ms_stamp(j["run_at"].to_s)}</td></tr>" unless j["run_at"].to_s.empty?
      out << "<tr><th>Started</th><td>#{ms_stamp(j["started_at"].to_s)}</td></tr>" unless j["started_at"].to_s.empty?
      out << "<tr><th>Failed</th><td>#{ms_stamp(j["failed_at"].to_s)}</td></tr>" unless j["failed_at"].to_s.empty?
      unless j["finished_at"].to_s.empty?
        started = j["started_at"].to_i
        fin = j["finished_at"].to_i
        out << "<tr><th>Finished</th><td>#{ms_stamp(j["finished_at"].to_s)}</td></tr>"
        out << "<tr><th>Waited</th><td>#{dur(((started - j["created_at"].to_i * 1000) * 1000).to_f)}</td></tr>"
        out << "<tr><th>Ran for</th><td>#{dur(((fin - started) * 1000).to_f)}</td></tr>"
      end
      out << "<tr><th>Arguments</th><td><pre>#{h(Telemetry.filter_secrets(j["args"].to_s))}</pre></td></tr>"
      unless j["error"].to_s.empty?
        out << "<tr><th>Error</th><td class=\"bad\">#{h(Telemetry.filter_secrets(j["error"].to_s))}</td></tr>"
        out << "<tr><th>Backtrace</th><td><pre>#{h(Telemetry.filter_secrets(j["backtrace"].to_s))}</pre></td></tr>" unless j["backtrace"].to_s.empty?
      end
      out << "</table><p>"
      out << post_button("#{Dashboard.base}/jobs/#{h(id)}/retry", "Retry", csrf, "Retry job #{id}?") + " " if state == "failed"
      if state == "failed" || state == "ready" || state == "scheduled"
        out << post_button("#{Dashboard.base}/jobs/#{h(id)}/discard", "Discard", csrf, "Delete job #{id}? This cannot be undone.", true,
                           "<input type=\"hidden\" name=\"state\" value=\"#{h(state)}\">")
      end
      out << "</p>"
      out
    end
  end

  # /rusp/jobs (the job monitor's JSON API) under the dashboard's rules
  # when the dashboard is configured; as before (development, or
  # RUSP_JOBS_DASHBOARD=1) when it is not.
  def self.jobs_api_allowed?(controller)
    return Rusp.jobs_api_basic_ok?(controller) unless Dashboard.configured?
    Telemetry.ignore_request
    Dashboard.allow?(controller)
  end

  module Dashboard
    def self.mount_jobs_api
      return if $rusp_jobs_routes
      $rusp_jobs_routes = true
      Rusp.routes do
        get "/rusp/jobs", to: "rusp/jobs#index"
        post "/rusp/jobs/:id/retry", to: "rusp/jobs#retry_job"
        post "/rusp/jobs/:id/discard", to: "rusp/jobs#discard_job"
      end
    end
  end

  class JobsController
    # The /rusp/jobs data plus what extensions add (the schedule).
    def rusp_dashboard_data(data)
      rusp_dashboard_extra(data)
    end
  end

  # Which cache Rusp.cache is.
  def self.cache_store_label
    $rusp_cache_sqlite == true ? "SQLite file (shared by all processes)" : "memory (per process)"
  end
end
