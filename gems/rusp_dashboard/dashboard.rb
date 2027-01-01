# /rusp/dashboard -- the operations dashboard, built in. Every page reads the telemetry every process
# writes to shared memory (rusp/telemetry_native), so what it shows is
# the whole server, whichever worker answers. Pages are live views pushed by
# the server (Rusp::Live on its own cable endpoint): what changed, once a
# second, and nothing when nothing did; hand-written
# CSS/JS only (lib/rusp/assets/dashboard.*), no CDN.
#
# Access: on in development. Anywhere else it is off (404) unless the
# app configures who may see it, in config/app.rb:
#
#   Rusp.dashboard authorize: ->(c) { User.find_by(id: c.session[:user_id])&.admin? }
#   Rusp.dashboard username: "ops", password: ENV["DASHBOARD_PASSWORD"]   # HTTP basic
#
# or with RUSP_DASHBOARD_USER / RUSP_DASHBOARD_PASSWORD, or `dashboard:
# username/password` in the encrypted credentials. Every action that
# changes something (job retry/discard, queue pause/resume) is a POST
# with the CSRF token and a confirmation. Traces and logs never hold
# cookies, headers other than traceparent/X-Request-Id, or values of
# password/token/secret-like parameters.
#
# `rusp build` compiles this in for development builds, or when
# config/initializers/telemetry.rb says `dashboard true`.
# (gem rusp_dashboard: Rusp's core libraries are required by name, from rusp's lib/, which
# `rusp build` puts on the load path when it compiles a tool gem in)
require "rusp/telemetry/report"
require "rusp/telemetry/os_data"
require "rusp/server/peer"
require "rusp/routing/mounts"
require "rusp/view/live_blocks"
require "rusp/view/tool_ui"

$rusp_dashboard_mounted = false # config/routes.rb mounts Rusp::Dashboard (`rusp build` sets it before config/app.rb runs)

module Rusp
  DASHBOARD_AUTH = []
  # [username, password] for HTTP basic auth ("" = not configured)
  DASHBOARD_BASIC = ["", ""]
  # [mounted (0/1), configured in code (0/1)]
  DASHBOARD_STATE = [0, 0]
  # Where the dashboard is mounted: Rusp.dashboard path: "/dashboard",
  # or RUSP_DASHBOARD_PATH; /rusp/dashboard when neither is set.
  DASHBOARD_PATH = ["/rusp/dashboard"]

  # Rusp.dashboard authorize: ->(controller) { ... }  /  Rusp.dashboard { |c| ... }
  # Rusp.dashboard username: "ops", password: "..."
  # Rusp.dashboard path: "/dashboard"   (set it in the first Rusp.dashboard call)
  def self.dashboard(authorize: nil, username: nil, password: nil, path: nil, &block)
    Dashboard.set_path(path.to_s) unless path.nil?
    DASHBOARD_AUTH << block if block
    DASHBOARD_AUTH << authorize unless authorize.nil?
    DASHBOARD_BASIC[0] = username.to_s unless username.nil?
    DASHBOARD_BASIC[1] = password.to_s unless password.nil?
    DASHBOARD_STATE[1] = 1
    Dashboard.mount!
    nil
  end

  module Dashboard
    PAGES = [["home", "Home"], ["metrics", "Metrics"], ["requests", "Requests"], ["traces", "Traces"],
             ["database", "Database"], ["websockets", "WebSockets"], ["cache", "Cache"], ["logs", "Logs"],
             ["errors", "Errors"], ["jobs", "Jobs"], ["supervision", "Supervision"], ["os", "OS data"]]
    # The mount path, without a trailing slash.
    def self.base
      if DASHBOARD_STATE[0] == 0
        env = ENV["RUSP_DASHBOARD_PATH"].to_s
        set_path(env) unless env.empty?
      end
      DASHBOARD_PATH[0]
    end

    def self.cable_path
      base + "/cable"
    end

    # "/dashboard", "dashboard/" and "/ops/dashboard" are all fine; "" and "/"
    # keep the default (the dashboard needs a path of its own).
    def self.set_path(path)
      p = path.strip
      p = "/" + p unless p.start_with?("/")
      p = p[0, p.length - 1] while p.length > 1 && p.end_with?("/")
      DASHBOARD_PATH[0] = p unless p == "/" || p.include?("//") || p.include?("..") || p.include?("?") || p.include?("#")
    end
    WINDOWS = [[300, "5 min"], [900, "15 min"], [3600, "1 hour"], [86_400, "24 hours"]]

    def self.development?
      ENV["RUSP_ENV"] == "development"
    end

    # Basic-auth credentials: Rusp.dashboard, then the environment, then
    # the encrypted credentials (build/telemetry.rb wires those in).
    def self.basic_credentials
      u = DASHBOARD_BASIC[0].to_s
      p = DASHBOARD_BASIC[1].to_s
      if p.empty?
        u = ENV["RUSP_DASHBOARD_USER"].to_s
        p = ENV["RUSP_DASHBOARD_PASSWORD"].to_s
      end
      if p.empty?
        c = Dashboard.credentials_pair
        u = c[0].to_s
        p = c[1].to_s
      end
      u = "admin" if u.empty?
      [u, p]
    end

    # (redefined by build/telemetry.rb when the app has credentials)
    def self.credentials_pair
      ["", ""]
    end

    # Is access configured at all (outside development)?
    def self.configured?
      return true if development? && ENV["RUSP_DASHBOARD"] != "0"
      !DASHBOARD_AUTH.empty? || !basic_credentials[1].empty?
    end

    # Draws the routes (once) when the dashboard is on for this process:
    # development, or access configured. Called after config/app.rb.
    def self.mount!
      return if DASHBOARD_STATE[0] == 1 || $rusp_dashboard_mounted
      return unless ENV["RUSP_DASHBOARD"] != "0" && configured?
      b = Dashboard.base # (reads RUSP_DASHBOARD_PATH while not yet mounted)
      DASHBOARD_STATE[0] = 1
      Telemetry.enable!
      ToolShell.register("Dashboard", "activity", b)
      Rusp.routes do
        cable b + "/cable"
        get b, to: "rusp/dashboard#index"
        get b + "/traces/:id", to: "rusp/dashboard#trace"
        get b + "/jobs/:id", to: "rusp/dashboard#job"
        post b + "/jobs/retry_all", to: "rusp/dashboard#retry_all"
        post b + "/jobs/discard_all", to: "rusp/dashboard#discard_all"
        post b + "/jobs/:id/retry", to: "rusp/dashboard#retry_job"
        post b + "/jobs/:id/discard", to: "rusp/dashboard#discard_job"
        post b + "/queues/:queue/pause", to: "rusp/dashboard#pause_queue"
        post b + "/queues/:queue/resume", to: "rusp/dashboard#resume_queue"
        get b + "/:page", to: "rusp/dashboard#show_page"
      end
      Dashboard.mount_jobs_api
    end

    def self.mounted?
      DASHBOARD_STATE[0] == 1
    end

    # The access check for every dashboard request (and /rusp/jobs):
    # answers true, or renders the 404 / 401 / 403 on `c` and answers false.
    #: (Rusp::Controller) -> bool
    def self.allow?(c)
      unless configured?
        c.head(:not_found)
        return false
      end
      if development? && ENV["RUSP_DASHBOARD"] != "0"
        # open in development to clients on this machine (Rusp::Peer); others
        # need the rules production needs, and without any get 404
        return true if Rusp.dev_client?(c.request)
        if DASHBOARD_AUTH.empty? && basic_credentials[1].to_s.empty?
          c.head(:not_found)
          return false
        end
      end
      cred = basic_credentials
      unless cred[1].to_s.empty?
        given = c.http_basic_credentials
        ok = !given.nil? && Rusp.secure_compare(given[0].to_s, cred[0].to_s) && Rusp.secure_compare(given[1].to_s, cred[1].to_s)
        unless ok
          c.request_http_basic_authentication("Rusp dashboard")
          return false
        end
      end
      DASHBOARD_AUTH.each do |a|
        allowed = begin
          a.call(c)
        rescue => e
          Rusp.log_error(e, "Rusp.dashboard authorize")
          false
        end
        unless allowed
          c.render plain: "Forbidden\n", status: 403
          return false
        end
      end
      true
    end

    # rusp/dashboard_db mounts /rusp/jobs with the dashboard.
    def self.mount_jobs_api
      nil
    end

    # ---- mounted from config/routes.rb ----------------------------------------------------

    # Rules from Rusp::Dashboard.authenticate_with (the mounted dashboard).
    HOOKS = []

    # `mount Rusp::Dashboard => "/dashboard"` (RUSP_DASHBOARD_PATH moves it,
    # RUSP_DASHBOARD=0 turns it off). Access: RuspDashboardController's
    # before_action (signed-in admins, the app's authenticate_with rules,
    # or everyone with config.dashboard.public).
    #: (Rusp::Router, String) -> void
    def self.rusp_mount(r, at)
      env = ENV["RUSP_DASHBOARD_PATH"].to_s
      b = Rusp.tool_path(env.empty? ? at : env, "/dashboard")
      DASHBOARD_PATH[0] = b
      return if ENV["RUSP_DASHBOARD"] == "0"
      DASHBOARD_STATE[0] = 1
      Rusp.tool_mount_access(r, "dashboard") # an authenticate block or constraint around the mount line
      Telemetry.enable!
      ToolShell.register("Dashboard", "activity", b)
      Rusp.tool_warn_public("the dashboard", b, "config.dashboard.public") if Dashboard.public?
      r.cable b + "/cable"
      r.get b, to: "rusp_dashboard#index"
      r.get b + "/data/:page", to: "rusp_dashboard#data"
      r.get b + "/traces/:id", to: "rusp_dashboard#trace"
      r.get b + "/jobs/:id", to: "rusp_dashboard#job"
      r.post b + "/jobs/retry_all", to: "rusp_dashboard#retry_all"
      r.post b + "/jobs/discard_all", to: "rusp_dashboard#discard_all"
      r.post b + "/jobs/:id/retry", to: "rusp_dashboard#retry_job"
      r.post b + "/jobs/:id/discard", to: "rusp_dashboard#discard_job"
      r.post b + "/queues/:queue/pause", to: "rusp_dashboard#pause_queue"
      r.post b + "/queues/:queue/resume", to: "rusp_dashboard#resume_queue"
      r.get b + "/:page", to: "rusp_dashboard#show_page"
      nil
    end

    # Rusp::Dashboard.authenticate_with { |controller| ... }: who may see
    # the mounted dashboard, instead of the default (a signed-in admin).
    # Several rules must all pass.
    # Rusp::Dashboard.authenticate :admin -- deprecated: behind a signed-in
    # admin in every environment; `authenticate :user, ->(u) { u.admin? } do
    # mount Rusp::Dashboard => "/dashboard" end` in config/routes.rb replaces it.
    def self.authenticate(who = :admin)
      Rusp.tool_login("dashboard")
    end

    def self.authenticate_with(&block)
      HOOKS << block
      nil
    end

    # config.dashboard.public = true (RUSP_DASHBOARD_PUBLIC=1).
    def self.public?
      ENV["RUSP_DASHBOARD_PUBLIC"] == "1"
    end

    # ---- formatting ---------------------------------------------------------------------

    #: (String) -> String
    def self.h(s)
      Rusp.escape_html(s)
    end

    # Microseconds as a short duration.
    #: (Float) -> String
    def self.dur(us)
      return "0" if us <= 0
      return format("%.0f µs", us) if us < 1000
      return format("%.2f ms", us / 1000.0) if us < 10_000
      return format("%.1f ms", us / 1000.0) if us < 1_000_000
      format("%.2f s", us / 1_000_000.0)
    end

    #: (Integer) -> String
    def self.bytes(n)
      return "#{n} B" if n < 1024
      return format("%.1f KB", n / 1024.0) if n < 1024 * 1024
      return format("%.1f MB", n / 1048576.0) if n < 1024 * 1024 * 1024
      format("%.2f GB", n / 1073741824.0)
    end

    # A process's private memory (TelemetryReport::P_PRIV), "-" when unknown.
    #: (Array[String]) -> String
    def self.priv_cell(p)
      v = TelemetryReport.int(p, TelemetryReport::P_PRIV)
      v > 0 ? bytes(v) : "-"
    end

    MEMORY_NOTE = "RSS counts every page a process has in memory, also the ones it shares with the others " \
                  "(the program image the workers were forked from); Private is what the process alone holds. " \
                  "The memory total adds each process's private memory and the shared pages once."

    #: (Integer) -> String
    def self.num(n)
      return n.to_s if n.abs < 10_000
      x = n.abs.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
      n < 0 ? "-" + x : x
    end

    # Seconds as "3d 4h", "5m 2s".
    #: (Integer) -> String
    def self.span_s(s)
      return "#{s}s" if s < 60
      return "#{s / 60}m #{s % 60}s" if s < 3600
      return "#{s / 3600}h #{(s % 3600) / 60}m" if s < 86_400
      "#{s / 86_400}d #{(s % 86_400) / 3600}h"
    end

    #: (Integer) -> String
    def self.clock(wall_us)
      Time.at(wall_us / 1_000_000).strftime("%H:%M:%S")
    end

    #: (Integer) -> String
    def self.stamp(wall_us)
      Time.at(wall_us / 1_000_000).strftime("%Y-%m-%d %H:%M:%S")
    end

    #: (Integer, Integer) -> String
    def self.ago(wall_us, now_us)
      d = (now_us - wall_us) / 1_000_000
      d = 0 if d < 0
      span_s(d) + " ago"
    end

    def self.now_us
      (Time.now.to_f * 1_000_000).to_i
    end

    #: (Integer) -> String
    def self.status_class(st)
      return "bad" if st >= 500
      return "warn" if st >= 400
      "ok"
    end

    #: (String, String) -> String
    def self.card(label, value)
      "<div class=\"card\"><span>#{h(label)}</span><b>#{h(value)}</b></div>"
    end

    #: (Hash[String, String], String, String) -> String
    def self.opt(o, k, default)
      v = o[k]
      v.nil? || v.empty? ? default : v
    end

    #: (String) -> String
    def self.uri(s)
      Rusp.uri_escape(s)
    end

    # A query string from options (only the non-empty ones).
    #: (Hash[String, String], Array[String]) -> String
    def self.query(o, keys)
      parts = [""]
      parts.pop
      keys.each do |k|
        v = o[k].to_s
        parts << "#{k}=#{uri(v)}" unless v.empty?
      end
      parts.empty? ? "" : "?" + parts.join("&")
    end

    # ---- charts (server-side SVG) -------------------------------------------------------

    #: (Float) -> Float
    def self.nice_max(v)
      return 1.0 if v <= 0
      e = 10.0**Math.log10(v).floor
      [1.0, 2.0, 2.5, 5.0, 10.0].each do |m|
        return m * e if v <= m * e
      end
      10.0 * e
    end

    #: (Float, String) -> String
    def self.axis_label(v, unit)
      return dur(v * 1000.0) if unit == "ms"
      return format("%.0f", v) if v >= 100 || v == v.floor
      format("%.2f", v).sub(/0+\z/, "").sub(/\.\z/, "")
    end

    # A line chart: one polyline per series, the time axis from the first
    # to the last point.
    #: (String, Array[String], Array[Array[Float]], Integer, Integer, String) -> String
    def self.chart(title, names, lines, t_first, t_last, unit)
      w = 640.0
      ht = 160.0
      left = 52.0
      bottom = 18.0
      top = 6.0
      mx = 0.0
      lines.each { |l| l.each { |v| mx = v if v > mx } }
      mx = nice_max(mx)
      out = +"<figure class=\"chart\"><figcaption>#{h(title)}"
      names.each_with_index { |nm, i| out << " <span class=\"key s#{i}\">#{h(nm)}</span>" } if names.size > 1
      out << "</figcaption><svg viewBox=\"0 0 640 160\" role=\"img\" aria-label=\"#{h(title)}\">"
      3.times do |g|
        frac = g / 2.0
        y = (ht - bottom) - (ht - bottom - top) * frac
        out << "<line class=\"grid\" x1=\"#{left.to_i}\" x2=\"#{w.to_i}\" y1=\"#{y.round(1)}\" y2=\"#{y.round(1)}\"/>"
        out << "<text x=\"#{(left - 4).to_i}\" y=\"#{(y + 3).round(1)}\" text-anchor=\"end\">#{h(axis_label(mx * frac, unit))}</text>"
      end
      lines.each_with_index do |l, i|
        n = l.size
        next if n == 0
        pts = +""
        l.each_with_index do |v, j|
          x = n == 1 ? w : left + (w - left - 2) * j / (n - 1).to_f
          y = (ht - bottom) - (ht - bottom - top) * (v / mx)
          pts << "#{x.round(1)},#{y.round(1)} "
        end
        out << "<polyline class=\"s#{i}\" points=\"#{pts}\"/>"
      end
      out << "<text x=\"#{left.to_i}\" y=\"#{(ht - 4).to_i}\">#{h(Time.at(t_first).strftime("%H:%M:%S"))}</text>"
      out << "<text x=\"#{w.to_i}\" y=\"#{(ht - 4).to_i}\" text-anchor=\"end\">#{h(Time.at(t_last).strftime("%H:%M:%S"))}</text>"
      out << "</svg></figure>"
      out
    end

    # The time series for a window: [resolution, points].
    #: (Integer) -> Array[Integer]
    def self.window_res(seconds)
      return [60, seconds / 60] if seconds > 3600
      [1, seconds]
    end

    #: (Array[Array[String]], Integer, Float) -> Array[Float]
    def self.col(rows, field, scale)
      rows.map { |r| TelemetryReport.num(r, field) * scale }
    end

    # Standard charts over `rows` (from TelemetryReport.series).
    def self.series_charts(rows, res, which)
      return "" if rows.empty?
      t0 = TelemetryReport.int(rows[0], 0)
      t1 = TelemetryReport.int(rows[rows.size - 1], 0)
      per = 1.0 / res
      out = +"<div class=\"charts\">"
      which.each do |c|
        case c
        when "throughput"
          out << chart("Requests / s", ["req/s"], [col(rows, TelemetryReport::S_REQ, per)], t0, t1, "")
        when "latency"
          out << chart("Latency (per #{res == 1 ? "second" : "minute"})", ["p50", "p95", "p99"],
                       [col(rows, TelemetryReport::S_P50, 0.001), col(rows, TelemetryReport::S_P95, 0.001),
                        col(rows, TelemetryReport::S_P99, 0.001)], t0, t1, "ms")
        when "errors"
          out << chart("Errors / s", ["5xx", "4xx"], [col(rows, TelemetryReport::S_ERR5, per), col(rows, TelemetryReport::S_ERR4, per)], t0, t1, "")
        when "db"
          out << chart("SQL statements / s", ["queries"], [col(rows, TelemetryReport::S_DB, per)], t0, t1, "")
        when "jobs"
          out << chart("Jobs / s", ["done", "failed"], [col(rows, TelemetryReport::S_JOBS_OK, per), col(rows, TelemetryReport::S_JOBS_FAIL, per)], t0, t1, "")
        when "cable"
          out << chart("WebSocket messages / s", ["in", "broadcasts"], [col(rows, TelemetryReport::S_WS_IN, per), col(rows, TelemetryReport::S_BCAST, per)], t0, t1, "")
        when "cache"
          out << chart("Cache fetches / s", ["hits", "misses"], [col(rows, TelemetryReport::S_HIT, per), col(rows, TelemetryReport::S_MISS, per)], t0, t1, "")
        end
      end
      out << "</div>"
      out
    end

    def self.window_tabs(page, o)
      cur = opt(o, "window", "300")
      out = +"<div class=\"tabs\">"
      WINDOWS.each do |w|
        on = w[0].to_s == cur ? " class=\"on\"" : ""
        out << "<a#{on} href=\"#{Dashboard.base}/#{page}?window=#{w[0]}\">#{h(w[1].to_s)}</a>"
      end
      out << "</div>"
      out
    end

    # ---- pages -----------------------------------------------------------------------------

    # One page's body (no layout): what the live component re-renders.
    #: (String, Hash[String, String]) -> String
    def self.render_page(page, o)
      body = case page
             when "metrics" then page_metrics(o)
             when "requests" then page_requests(o)
             when "traces" then o["trace"].to_s.empty? ? page_traces(o) : page_trace(o["trace"].to_s)
             when "database" then Dashboard.page_database(o)
             when "websockets" then page_websockets(o)
             when "cache" then page_cache(o)
             when "logs" then page_logs(o)
             when "errors" then page_errors(o)
             when "jobs" then o["job"].to_s.empty? ? Dashboard.page_jobs(o) : Dashboard.page_job(o)
             when "supervision" then page_supervision(o)
             when "os" then page_os(o)
             else page_home(o)
             end
      "<span class=\"clock\">#{h(Time.now.strftime("%H:%M:%S"))}</span>" + body
    end

    # The machine: CPUs, load, memory, swap, the disk the app runs from,
    # and every server process with its memory, CPU and open sockets.
    def self.page_os(o)
      hp = procs_and_head
      head = hp[0]
      procs = hp[1]
      mem = OSData.memory_kb
      disk = OSData.disk_kb(".")
      swap = OSData.swap_used_kb
      out = +"<h1>OS data</h1><div class=\"cards\">"
      out << card("OS", "#{TelemetryReport.str(head, 4)} #{TelemetryReport.str(head, 5)}")
      out << card("Arch / CPUs", "#{TelemetryReport.str(head, 6)} / #{TelemetryReport.str(head, 10)}")
      out << card("Load (1, 5, 15 min)", "#{TelemetryReport.str(head, 7)} #{TelemetryReport.str(head, 8)} #{TelemetryReport.str(head, 9)}")
      out << card("Memory", mem[0] > 0 ? bytes(mem[0] * 1024) : "?")
      out << card("Memory available", mem[1] >= 0 ? bytes(mem[1] * 1024) : "?")
      out << card("Memory used", mem[0] > 0 && mem[1] >= 0 ? "#{((mem[0] - mem[1]) * 100.0 / mem[0]).round(1)}%" : "?")
      out << card("Swap used", swap >= 0 ? bytes(swap * 1024) : "?")
      out << card("Disk", disk[0] > 0 ? bytes(disk[0] * 1024) : "?")
      out << card("Disk free", disk[1] >= 0 ? bytes(disk[1] * 1024) : "?")
      out << card("Server memory", bytes(TelemetryReport.memory_total(procs)))
      out << "</div><h2>Processes</h2><table><tr><th>Process</th><th class=\"n\">PID</th><th class=\"n\">RSS</th><th class=\"n\">Private</th>" \
             "<th class=\"n\">CPU time</th><th class=\"n\">Open sockets</th><th class=\"n\">WebSockets</th><th class=\"n\">Requests</th></tr>"
      procs.each do |p|
        next unless TelemetryReport.int(p, TelemetryReport::P_ALIVE) == 1
        pid = TelemetryReport.int(p, TelemetryReport::P_PID)
        socks = OSData.sockets(pid)
        cpu = TelemetryReport.int(p, TelemetryReport::P_CPU_USER) + TelemetryReport.int(p, TelemetryReport::P_CPU_SYS)
        out << "<tr><td>#{h(TelemetryReport.process_name(p))}</td><td class=\"n\">#{pid}</td>" \
               "<td class=\"n\">#{bytes(TelemetryReport.int(p, TelemetryReport::P_RSS))}</td><td class=\"n\">#{priv_cell(p)}</td><td class=\"n\">#{cpu > 0 ? dur(cpu.to_f) : "-"}</td>" \
               "<td class=\"n\">#{socks >= 0 ? socks.to_s : "-"}</td><td class=\"n\">#{TelemetryReport.int(p, TelemetryReport::P_WS_OPEN)}</td>" \
               "<td class=\"n\">#{num(TelemetryReport.int(p, TelemetryReport::P_REQ))}</td></tr>"
      end
      out << "</table><p class=\"muted\">Open sockets count each process's TCP connections (HTTP keep-alive and WebSockets), " \
             "its listening socket and its channel to the supervisor. #{MEMORY_NOTE}</p>"
      out
    end

    # GET <path>/data/<page>: the numbers of a page as JSON.
    #: (String) -> Hash[String, untyped]
    def self.data_json(page)
      hp = procs_and_head
      head = hp[0]
      procs = hp[1]
      list = procs.map do |p|
        pid = TelemetryReport.int(p, TelemetryReport::P_PID)
        alive = TelemetryReport.int(p, TelemetryReport::P_ALIVE) == 1
        { "name" => TelemetryReport.process_name(p), "pid" => pid, "alive" => alive,
          "rss" => TelemetryReport.int(p, TelemetryReport::P_RSS),
          "private" => TelemetryReport.int(p, TelemetryReport::P_PRIV),
          "cpu_us" => TelemetryReport.int(p, TelemetryReport::P_CPU_USER) + TelemetryReport.int(p, TelemetryReport::P_CPU_SYS),
          "requests" => TelemetryReport.int(p, TelemetryReport::P_REQ), "errors_5xx" => TelemetryReport.int(p, TelemetryReport::P_ERR5),
          "websockets" => TelemetryReport.int(p, TelemetryReport::P_WS_OPEN), "restarts" => TelemetryReport.int(p, TelemetryReport::P_RESTARTS),
          "sockets" => alive ? OSData.sockets(pid) : -1 }
      end
      series = TelemetryReport.series(1, 60).map do |r|
        { "t" => TelemetryReport.int(r, TelemetryReport::S_T), "requests" => TelemetryReport.int(r, TelemetryReport::S_REQ),
          "p50_us" => TelemetryReport.int(r, TelemetryReport::S_P50), "p99_us" => TelemetryReport.int(r, TelemetryReport::S_P99) }
      end
      mem = OSData.memory_kb
      disk = OSData.disk_kb(".")
      os = { "cpus" => TelemetryReport.str(head, 10), "load" => [TelemetryReport.str(head, 7), TelemetryReport.str(head, 8), TelemetryReport.str(head, 9)],
             "memory_kb" => mem[0], "memory_available_kb" => mem[1], "swap_used_kb" => OSData.swap_used_kb,
             "disk_kb" => disk[0], "disk_free_kb" => disk[1] }
      { "page" => page, "rusp" => Rusp::VERSION, "environment" => ENV["RUSP_ENV"].to_s.empty? ? "production" : ENV["RUSP_ENV"].to_s,
        "uptime_s" => (TelemetryReport.int(head, 11) - TelemetryReport.int(head, 2)) / 1_000_000,
        "processes" => list, "memory" => TelemetryReport.memory_total(procs), "requests" => TelemetryReport.total(procs, TelemetryReport::P_REQ),
        "sql" => TelemetryReport.total(procs, TelemetryReport::P_DB),
        "cache_hits" => TelemetryReport.total(procs, TelemetryReport::P_HIT), "cache_misses" => TelemetryReport.total(procs, TelemetryReport::P_MISS),
        "jobs_done" => TelemetryReport.total(procs, TelemetryReport::P_JOBS_OK), "jobs_failed" => TelemetryReport.total(procs, TelemetryReport::P_JOBS_FAIL),
        "websockets" => TelemetryReport.total(procs, TelemetryReport::P_WS_OPEN), "os" => os, "per_second" => series }
    end

    def self.procs_and_head
      all = TelemetryReport.info
      head = all.empty? ? [""] : all[0]
      procs = all.size > 1 ? all[1..].to_a : [[""]].reject { |x| x.size > 0 }
      [head, procs.reject { |p| p.size < 30 }]
    end

    # Has a route of the app answered yet? (Assets, unmatched paths and
    # the tools' own pages are not the app's traffic.)
    def self.app_traffic?
      TelemetryReport.routes.any? do |r|
        a = TelemetryReport.str(r, 2)
        a != "-#-" && !a.start_with?("rusp_") && !a.start_with?("rusp/")
      end
    end

    def self.page_home(o)
      hp = procs_and_head
      head = hp[0]
      procs = hp[1]
      now = TelemetryReport.int(head, 11)
      created = TelemetryReport.int(head, 2)
      up = (now - created) / 1_000_000
      size = File.exist?($0) ? File.size($0) : 0
      out = +"<h1>#{h(Dashboard.app_name)}</h1><div class=\"cards\">"
      out << card("Rusp", Rusp::VERSION)
      rev = Telemetry.spinel_revision
      out << card("Spinel", rev.empty? ? "?" : rev[0, 10].to_s)
      out << card("Uptime", span_s(up))
      out << card("Environment", ENV["RUSP_ENV"].to_s.empty? ? "production" : ENV["RUSP_ENV"].to_s)
      out << card("Workers", TelemetryReport.int(head, 1).to_s)
      out << card("Requests", num(TelemetryReport.total(procs, TelemetryReport::P_REQ)))
      out << card("Memory (all)", bytes(TelemetryReport.memory_total(procs)))
      out << card("Binary", bytes(size)) unless Native::INTERPRETED # (no binary under `rusp server`)
      out << card("OS", "#{TelemetryReport.str(head, 4)} #{TelemetryReport.str(head, 5)}")
      out << card("Arch / CPUs", "#{TelemetryReport.str(head, 6)} / #{TelemetryReport.str(head, 10)}")
      out << card("Load", "#{TelemetryReport.str(head, 7)} #{TelemetryReport.str(head, 8)} #{TelemetryReport.str(head, 9)}")
      out << card("Trace sampling", "#{(Telemetry.sample_rate * 100).round(1)}% (slow > #{Telemetry.slow_ms.to_i} ms)")
      out << "</div>"
      if !Dashboard.app_traffic?
        # no request served yet: what will be here, and where to send one
        out << ToolShell.blank(ToolArt.chart, "Waiting for the first request",
                               "Requests per second, latency and errors appear here, pushed live once a second, as soon as your app serves its first page.",
                               "<a class=\"btn primary\" href=\"/\" target=\"_blank\" rel=\"noopener\">#{ToolIcons.svg("eye")}Open your app</a>",
                               "", ToolShell.docs("telemetry-and-dashboard.md"), "What the dashboard shows")
      else
        rows = TelemetryReport.series(1, 300)
        out << series_charts(rows, 1, ["throughput", "latency"])
      end
      out << "<h2>Processes</h2><table><tr><th>Process</th><th class=\"n\">PID</th><th>State</th><th class=\"n\">Up</th>" \
             "<th class=\"n\">RSS</th><th class=\"n\">Private</th><th class=\"n\">CPU time</th><th class=\"n\">CPU %</th><th class=\"n\">Requests</th>" \
             "<th class=\"n\">5xx</th><th class=\"n\">WebSockets</th><th class=\"n\">Restarts</th><th class=\"n\">Heartbeat</th></tr>"
      procs.each do |p|
        alive = TelemetryReport.int(p, TelemetryReport::P_ALIVE) == 1
        started = TelemetryReport.int(p, TelemetryReport::P_STARTED)
        cpu = TelemetryReport.int(p, TelemetryReport::P_CPU_USER) + TelemetryReport.int(p, TelemetryReport::P_CPU_SYS)
        life = now - started
        pct = life > 0 ? cpu * 100.0 / life : 0.0
        hb = TelemetryReport.int(p, TelemetryReport::P_HEARTBEAT)
        rss = TelemetryReport.int(p, TelemetryReport::P_RSS)
        out << "<tr><td>#{h(TelemetryReport.process_name(p))}</td><td class=\"n\">#{TelemetryReport.int(p, TelemetryReport::P_PID)}</td>" \
               "<td class=\"#{alive ? "ok" : "bad"}\">#{alive ? "running" : "gone"}</td><td class=\"n\">#{span_s(life / 1_000_000)}</td>" \
               "<td class=\"n\">#{rss > 0 ? bytes(rss) : "-"}</td><td class=\"n\">#{rss > 0 ? priv_cell(p) : "-"}</td><td class=\"n\">#{cpu > 0 ? dur(cpu.to_f) : "-"}</td>" \
               "<td class=\"n\">#{format("%.1f", pct)}</td><td class=\"n\">#{num(TelemetryReport.int(p, TelemetryReport::P_REQ))}</td>" \
               "<td class=\"n\">#{num(TelemetryReport.int(p, TelemetryReport::P_ERR5))}</td>" \
               "<td class=\"n\">#{TelemetryReport.int(p, TelemetryReport::P_WS_OPEN)}</td>" \
               "<td class=\"n\">#{TelemetryReport.int(p, TelemetryReport::P_RESTARTS)}</td>" \
               "<td class=\"n\">#{hb > 0 ? ago(hb, now) : "-"}</td></tr>"
      end
      out << "</table><p class=\"muted\">Master PID #{TelemetryReport.int(head, 3)}; this page was rendered by PID #{TelemetryReport.int(head, 12)}. #{MEMORY_NOTE}</p>"
      out
    end

    SORTS = { "count" => 3, "errors" => 5, "p50" => 8, "p95" => 9, "p99" => 10, "max" => 7, "total" => 6 }

    def self.page_metrics(o)
      win = opt(o, "window", "300").to_i
      win = 300 if win <= 0
      rp = window_res(win)
      rows = TelemetryReport.series(rp[0], rp[1])
      out = +"<h1>Metrics</h1>" + window_tabs("metrics", o)
      out << series_charts(rows, rp[0], ["throughput", "latency", "errors", "db"])
      sort = opt(o, "sort", "count")
      field = SORTS[sort] || 3
      routes = TelemetryReport.routes
      routes = routes.sort_by { |r| -TelemetryReport.num(r, field) }
      out << "<h2>Routes</h2><table><tr><th>Route</th><th>Action</th>"
      [["count", "Requests"], ["errors", "5xx"], ["total", "Time"], ["p50", "p50"], ["p95", "p95"], ["p99", "p99"], ["max", "Max"]].each do |c|
        mark = c[0] == sort ? " ▾" : ""
        out << "<th class=\"n\"><a href=\"#{Dashboard.base}/metrics?window=#{win}&sort=#{c[0]}\">#{h(c[1].to_s)}#{mark}</a></th>"
      end
      out << "<th class=\"n\">4xx</th></tr>"
      routes.each do |r|
        out << "<tr><td><code>#{h(TelemetryReport.str(r, 0))} #{h(TelemetryReport.str(r, 1))}</code></td><td>#{h(TelemetryReport.str(r, 2))}</td>" \
               "<td class=\"n\">#{num(TelemetryReport.int(r, 3))}</td>" \
               "<td class=\"n #{TelemetryReport.int(r, 5) > 0 ? "bad" : ""}\">#{num(TelemetryReport.int(r, 5))}</td>" \
               "<td class=\"n\">#{dur(TelemetryReport.num(r, 6))}</td><td class=\"n\">#{dur(TelemetryReport.num(r, 8))}</td>" \
               "<td class=\"n\">#{dur(TelemetryReport.num(r, 9))}</td><td class=\"n\">#{dur(TelemetryReport.num(r, 10))}</td>" \
               "<td class=\"n\">#{dur(TelemetryReport.num(r, 7))}</td><td class=\"n\">#{num(TelemetryReport.int(r, 4))}</td></tr>"
      end
      out << "</table>"
      out << app_metrics_table
      out
    end

    def self.app_metrics_table
      return "" if Telemetry::METRICS.empty?
      rows = TelemetryReport.metrics
      out = +"<h2>App metrics <span class=\"muted\">(config/initializers/telemetry.rb)</span></h2><table><tr><th>Metric</th><th>Kind</th><th>Tags</th>" \
             "<th class=\"n\">Count</th><th class=\"n\">Value</th><th class=\"n\">p50</th><th class=\"n\">p95</th><th class=\"n\">p99</th><th class=\"n\">Min</th><th class=\"n\">Max</th></tr>"
      Telemetry::METRICS.each do |m|
        mine = rows.select { |r| TelemetryReport.int(r, 0) == m.id }
        if mine.empty?
          out << "<tr><td><code>#{h(m.name)}</code></td><td>#{h(m.kind)}</td><td class=\"muted\" colspan=\"8\">no data yet</td></tr>"
          next
        end
        mine.each do |r|
          unit = m.unit.empty? ? "" : " " + m.unit
          value = case m.kind
                  when "counter" then num(TelemetryReport.int(r, 2))
                  when "sum" then format("%.6g", TelemetryReport.num(r, 3)) + unit
                  when "last_value" then format("%.6g", TelemetryReport.num(r, 6)) + unit
                  else format("%.6g", TelemetryReport.num(r, 3) / [TelemetryReport.num(r, 2), 1.0].max) + unit + " avg"
                  end
          pct = m.kind == "summary" || m.kind == "distribution"
          out << "<tr><td><code>#{h(m.name)}</code></td><td>#{h(m.kind)}</td><td><code>#{h(TelemetryReport.str(r, 1))}</code></td>" \
                 "<td class=\"n\">#{num(TelemetryReport.int(r, 2))}</td><td class=\"n\">#{h(value)}</td>"
          if pct
            [8, 9, 10, 4, 5].each { |i| out << "<td class=\"n\">#{format("%.4g", TelemetryReport.num(r, i))}</td>" }
          else
            out << "<td colspan=\"5\"></td>"
          end
          out << "</tr>"
        end
      end
      out << "</table>"
      out
    end

    #: (Array[Array[String]], bool) -> String
    def self.requests_table(rows, show_route)
      out = +"<table><tr><th>Time</th><th>Method</th><th>Path</th>"
      out << "<th>Route</th>" if show_route
      out << "<th class=\"n\">Status</th><th class=\"n\">Duration</th><th>Trace</th></tr>"
      rows.each do |r|
        st = TelemetryReport.int(r, 2)
        flags = TelemetryReport.int(r, 4)
        tid = TelemetryReport.str(r, 5)
        link = (flags & 4) != 0 ? "<a href=\"#{Dashboard.base}/traces/#{h(tid)}\">view</a>" : "<span class=\"muted\">not sampled</span>"
        tags = +""
        tags << " <span class=\"pill warn\">slow</span>" if (flags & 2) != 0
        out << "<tr><td class=\"mono\">#{clock(TelemetryReport.int(r, 0))}</td><td>#{h(TelemetryReport.str(r, 6))}</td>" \
               "<td><code>#{h(TelemetryReport.str(r, 7))}</code>#{tags}</td>"
        out << "<td><code>#{h(TelemetryReport.str(r, 8))}</code></td>" if show_route
        out << "<td class=\"n #{status_class(st)}\">#{st}</td><td class=\"n\">#{dur(TelemetryReport.num(r, 1))}</td><td>#{link}</td></tr>"
      end
      out << "</table>"
      out
    end

    def self.page_requests(o)
      out = +"<h1>Requests</h1>"
      slow_us = (Telemetry.slow_ms * 1000).to_i
      slow = TelemetryReport.recent(50, slow_us, 0)
      errs = TelemetryReport.recent(50, 0, 1)
      out << "<div class=\"cards\">" + card("Slow threshold", "#{Telemetry.slow_ms.to_i} ms") +
             card("Sampling", "#{(Telemetry.sample_rate * 100).round(1)}%") + "</div>"
      out << "<h2>Slow requests (over #{Telemetry.slow_ms.to_i} ms)</h2>"
      out << (slow.empty? ? "<p class=\"muted\">None.</p>" : requests_table(slow, true))
      out << "<h2>Failed requests (5xx)</h2>"
      out << (errs.empty? ? "<p class=\"muted\">None.</p>" : requests_table(errs, true))
      out << "<h2>Recent requests <span class=\"muted\">(those whose trace was kept: sampled, slow or failed)</span></h2>"
      out << requests_table(TelemetryReport.recent(100, 0, 0), true)
      out << "<p class=\"muted\">Every request is counted (Metrics); only kept ones are listed here.</p>"
      out
    end

    KINDS = ["", "request", "job", "cable"]

    def self.page_traces(o)
      q = o["q"].to_s
      st = o["status"].to_s
      min = o["min_ms"].to_s
      kind = o["kind"].to_s
      sc = case st
           when "errors" then 1
           when "2xx" then 2
           when "3xx" then 3
           when "4xx" then 4
           when "5xx" then 5
           else 0
           end
      kn = KINDS.index(kind) || 0
      rows = TelemetryReport.traces(200, q, sc, (min.to_f * 1000).to_i, kn)
      out = +"<h1>Traces</h1><form class=\"filters\" method=\"get\" action=\"#{Dashboard.base}/traces\">"
      out << "<label>Route, path or name<input name=\"q\" value=\"#{h(q)}\"></label>"
      out << "<label>Status<select name=\"status\">"
      ["", "errors", "2xx", "3xx", "4xx", "5xx"].each { |v| out << "<option value=\"#{v}\"#{v == st ? " selected" : ""}>#{v.empty? ? "any" : v}</option>" }
      out << "</select></label><label>Kind<select name=\"kind\">"
      KINDS.each { |v| out << "<option value=\"#{v}\"#{v == kind ? " selected" : ""}>#{v.empty? ? "any" : v}</option>" }
      out << "</select></label><label>Min duration (ms)<input name=\"min_ms\" size=\"6\" value=\"#{h(min)}\"></label>"
      out << "<button>Filter</button></form>"
      out << "<p class=\"muted\">Kept: #{(Telemetry.sample_rate * 100).round(1)}% of traces, plus every error and every one over #{Telemetry.slow_ms.to_i} ms.</p>"
      if rows.empty?
        out << "<p class=\"muted\">No traces match.</p>"
        return out
      end
      out << "<table><tr><th>Time</th><th>Kind</th><th>Name</th><th>Path</th><th class=\"n\">Status</th><th class=\"n\">Duration</th><th class=\"n\">Spans</th><th>Trace</th></tr>"
      rows.each do |r|
        k = TelemetryReport.int(r, 3)
        flags = TelemetryReport.int(r, 4)
        stv = TelemetryReport.int(r, 2)
        tid = TelemetryReport.str(r, 5)
        tags = +""
        tags << " <span class=\"pill bad\">error</span>" if (flags & 1) != 0
        tags << " <span class=\"pill warn\">slow</span>" if (flags & 2) != 0
        out << "<tr><td class=\"mono\">#{clock(TelemetryReport.int(r, 0))}</td><td>#{h(KINDS[k] || "")}</td>" \
               "<td>#{h(TelemetryReport.str(r, 9))}#{tags}</td><td><code>#{h(TelemetryReport.str(r, 6))} #{h(TelemetryReport.str(r, 7))}</code></td>" \
               "<td class=\"n #{status_class(stv)}\">#{stv}</td><td class=\"n\">#{dur(TelemetryReport.num(r, 1))}</td>" \
               "<td class=\"n\">#{TelemetryReport.int(r, 10)}</td><td><a class=\"mono\" href=\"#{Dashboard.base}/traces/#{h(tid)}\">#{h(tid[0, 12].to_s)}…</a></td></tr>"
      end
      out << "</table>"
      out
    end

    # The waterfall of one trace.
    #: (String) -> String
    def self.page_trace(id)
      recs = TelemetryReport.trace(id)
      out = +"<p><a href=\"#{Dashboard.base}/traces\">← Traces</a></p>"
      if recs.empty?
        out << "<h1>Trace not found</h1><p class=\"muted\">#{h(id)} is no longer in memory (each process keeps its newest traces).</p>"
        return out
      end
      t = recs[0]
      total = TelemetryReport.num(t, 1)
      total = 1.0 if total <= 0
      st = TelemetryReport.int(t, 2)
      out << "<h1>#{h(TelemetryReport.str(t, 9).empty? ? TelemetryReport.str(t, 7) : TelemetryReport.str(t, 9))}</h1><div class=\"cards\">"
      out << card("Duration", dur(TelemetryReport.num(t, 1)))
      out << card("Status", st.to_s)
      out << card("Started", stamp(TelemetryReport.int(t, 0)))
      out << card("Process", "PID #{TelemetryReport.int(t, 12)}")
      out << card("Spans", TelemetryReport.int(t, 10).to_s + (TelemetryReport.int(t, 16) > 0 ? " (+#{TelemetryReport.int(t, 16)} dropped)" : ""))
      out << "</div><table><tr><th>Trace id</th><td class=\"mono\">#{h(id)}</td></tr>"
      out << "<tr><th>Request</th><td><code>#{h(TelemetryReport.str(t, 6))} #{h(TelemetryReport.str(t, 7))}</code></td></tr>"
      out << "<tr><th>Route</th><td><code>#{h(TelemetryReport.str(t, 8))}</code></td></tr>"
      out << "<tr><th>Request id</th><td class=\"mono\">#{h(TelemetryReport.str(t, 13))}</td></tr>"
      parent = TelemetryReport.str(t, 15)
      out << "<tr><th>Parent span</th><td class=\"mono\">#{parent == "0000000000000000" ? "(root)" : h(parent)}</td></tr>"
      out << "<tr><th>Error</th><td class=\"bad\">#{h(TelemetryReport.str(t, 11))}</td></tr>" unless TelemetryReport.str(t, 11).empty?
      out << "</table><h2>Waterfall</h2><table><tr><th>Span</th><th class=\"n\">Start</th><th class=\"n\">Duration</th><th style=\"width:45%\"></th></tr>"
      out << "<tr><td><b>#{h(KINDS[TelemetryReport.int(t, 3)] || "trace")}</b></td><td class=\"n\">0</td><td class=\"n\">#{dur(total)}</td>" \
             "<td><div class=\"wf\"><i style=\"left:0%;width:100%\"></i></div></td></tr>"
      recs[1..].to_a.each_with_index do |s, i|
        kind = TelemetryReport.int(s, 0)
        err = TelemetryReport.int(s, 1) == 1
        start = TelemetryReport.num(s, 3)
        d = TelemetryReport.num(s, 4)
        depth = Dashboard.span_depth(recs, i + 1)
        left = (start / total * 100.0)
        width = d / total * 100.0
        left = 100.0 if left > 100.0
        width = 100.0 - left if left + width > 100.0
        out << "<tr><td style=\"padding-left:#{9 + depth * 14}px\"><span class=\"pill\">#{h(Telemetry::SPAN_NAMES[kind] || "span")}</span> " \
               "<code>#{h(TelemetryReport.str(s, 5))}</code></td><td class=\"n\">#{dur(start)}</td><td class=\"n\">#{dur(d)}</td>" \
               "<td><div class=\"wf\"><i class=\"k#{kind}#{err ? " err" : ""}\" style=\"left:#{format("%.2f", left)}%;width:#{format("%.2f", width)}%\"></i></div></td></tr>"
      end
      out << "</table>"
      out
    end

    # Nesting depth of span record i (1-based in recs; parent 0 = root).
    #: (Array[Array[String]], Integer) -> Integer
    def self.span_depth(recs, i)
      d = 0
      p = TelemetryReport.int(recs[i], 2)
      while p > 0 && d < 16 && p < recs.size
        d += 1
        p = TelemetryReport.int(recs[p], 2)
      end
      d
    end

    def self.page_websockets(o)
      hp = procs_and_head
      procs = hp[1]
      out = +"<h1>WebSockets</h1><div class=\"cards\">"
      out << card("Open connections", num(TelemetryReport.total(procs, TelemetryReport::P_WS_OPEN)))
      out << card("Subscriptions", num(TelemetryReport.total(procs, TelemetryReport::P_WS_SUBS)))
      out << card("Connections so far", num(TelemetryReport.total(procs, TelemetryReport::P_WS_CONNECTS)))
      out << card("Messages in", num(TelemetryReport.total(procs, TelemetryReport::P_WS_MSGS)))
      out << card("Broadcasts", num(TelemetryReport.total(procs, TelemetryReport::P_BCAST)))
      out << "</div>"
      out << series_charts(TelemetryReport.series(1, 300), 1, ["cable"])
      out << "<h2>Per worker</h2><table><tr><th>Process</th><th class=\"n\">PID</th><th class=\"n\">Open</th><th class=\"n\">Subscriptions</th>" \
             "<th class=\"n\">Connects</th><th class=\"n\">Disconnects</th><th class=\"n\">Messages in</th><th class=\"n\">Broadcasts</th></tr>"
      procs.each do |p|
        next if TelemetryReport.int(p, TelemetryReport::P_KIND) == 3 && TelemetryReport.int(p, TelemetryReport::P_REQ) == 0
        out << "<tr><td>#{h(TelemetryReport.process_name(p))}</td><td class=\"n\">#{TelemetryReport.int(p, TelemetryReport::P_PID)}</td>"
        [TelemetryReport::P_WS_OPEN, TelemetryReport::P_WS_SUBS, TelemetryReport::P_WS_CONNECTS, TelemetryReport::P_WS_DISCONNECTS,
         TelemetryReport::P_WS_MSGS, TelemetryReport::P_BCAST].each { |f| out << "<td class=\"n\">#{num(TelemetryReport.int(p, f))}</td>" }
        out << "</tr>"
      end
      out << "</table><h2>Streams</h2>"
      streams = TelemetryReport.streams.sort_by { |s| -TelemetryReport.int(s, 1) }
      if streams.empty?
        out << "<p class=\"muted\">No streams yet.</p>"
      else
        out << "<table><tr><th>Stream</th><th class=\"n\">Subscribers</th><th class=\"n\">Broadcasts</th></tr>"
        streams.first(200).each do |s|
          next if s[0].to_s.start_with?("rusp_live:") && TelemetryReport.int(s, 1) == 0
          out << "<tr><td><code>#{h(TelemetryReport.str(s, 0))}</code></td><td class=\"n\">#{num(TelemetryReport.int(s, 1))}</td>" \
                 "<td class=\"n\">#{num(TelemetryReport.int(s, 2))}</td></tr>"
        end
        out << "</table>"
      end
      out << Dashboard.presence_section
      out
    end

    def self.page_cache(o)
      hp = procs_and_head
      procs = hp[1]
      hits = TelemetryReport.total(procs, TelemetryReport::P_HIT)
      miss = TelemetryReport.total(procs, TelemetryReport::P_MISS)
      ratio = hits + miss > 0 ? hits * 100.0 / (hits + miss) : 0.0
      out = +"<h1>Cache</h1><div class=\"cards\">"
      out << card("Hits", num(hits))
      out << card("Misses", num(miss))
      out << card("Hit ratio", format("%.1f%%", ratio))
      out << card("Store", Dashboard.cache_store_name)
      out << "</div>"
      out << series_charts(TelemetryReport.series(1, 300), 1, ["cache"])
      out << "<p class=\"muted\">Counted at <code>Rusp.cache.fetch</code>; each hit or miss also appears as a span in the request's trace.</p>"
      out
    end

    # The supervision tree (lib/rusp/server/supervision.rb), as the master
    # last published it: groups nested as declared, with their strategy,
    # restart intensity and status; each child's kind, state, pid, uptime,
    # restarts and last exit; the boot steps with their timing; dynamic
    # children by id; and the unique-task keys running now (live).
    # `bin/<app> supervisor` prints the same tree.
    def self.page_supervision(o)
      recs = Supervision.live_records
      now = Supervision.wall_ms
      out = +"<h1>Supervision</h1>"
      m = recs.find { |r| Supervision.field(r, 0) == "M" }
      if m.nil?
        return out + "<p class=\"muted\">No supervision tree: this server runs without a master (RUSP_WORKERS=0).</p>"
      end
      rows = Supervision.rows(recs, now)
      failed = rows.count { |r| r[0] == "group" && r[3] == "FAILED" }
      children = rows.count { |r| r[0] == "child" && r[2] != "step" }
      running = rows.count { |r| r[0] == "child" && r[3] == "running" && r[2] != "step" }
      dynamic = rows.count { |r| r[0] == "child" && r[2] == "dynamic" }
      restarts = 0
      rows.each { |r| restarts += r[6].to_i if r[0] == "child" }
      tasks = Supervision.tasks_in_flight
      out << "<div class=\"cards\">"
      out << card("Master PID", Supervision.field(m, 1))
      out << card("Up", Supervision.span_text(now - Supervision.int(m, 3)))
      out << card("Children running", "#{running} of #{children}")
      out << card("Dynamic children", dynamic.to_s)
      out << card("Restarts", num(restarts))
      out << card("Groups failed", failed.to_s)
      out << card("Unique tasks running", tasks.size.to_s)
      out << "</div><h2>Tree</h2>"
      out << "<table><tr><th>Child</th><th>Kind</th><th>State</th><th class=\"n\">PID</th><th class=\"n\">Up</th>" \
             "<th class=\"n\">Restarts</th><th>Policy</th><th class=\"n\">Shutdown</th><th>Heartbeat</th><th>Last exit</th></tr>"
      rows.each do |r|
        if r[0] == "group"
          bad = r[3] == "FAILED"
          pad = r[8].to_i * 1.5
          out << "<tr><th colspan=\"10\" style=\"padding-left:#{pad}em\">#{h(r[1])} <span class=\"muted\">#{h(r[2])}; at most #{h(r[4])}; " \
                 "#{h(r[5])} restart(s) in the window</span> <span class=\"pill #{bad ? "bad" : "ok"}\">#{h(r[3])}</span>" \
                 "#{bad ? " <span class=\"bad\">retry in #{h(r[6])}: #{h(r[7])}</span>" : ""}</th></tr>"
        else
          st = r[3]
          cls = st == "running" || st == "done" ? "ok" : st == "held" || st == "restarting" || st == "failed" ? "bad" : st == "stopping" ? "warn" : "muted"
          pad = (r[11].to_i + 1) * 1.5
          out << "<tr><td style=\"padding-left:#{pad}em\">#{h(r[1])}</td><td>#{h(r[2])}</td><td class=\"#{cls}\">#{h(st)}</td>" \
                 "<td class=\"n\">#{h(r[4])}</td><td class=\"n\">#{h(r[5])}</td><td class=\"n\">#{h(r[6])}</td><td>#{h(r[7])}</td>" \
                 "<td class=\"n\">#{h(r[8])}</td><td>#{h(r[9])}</td><td>#{h(r[10])}</td></tr>"
        end
      end
      out << "</table>"
      steps = rows.select { |r| r[0] == "child" && r[2] == "step" }
      unless steps.empty?
        out << "<h2>Boot steps</h2><table><tr><th>Step</th><th>State</th><th>Result</th></tr>"
        steps.each do |r|
          out << "<tr><td>#{h(r[1])}</td><td class=\"#{r[3] == "done" ? "ok" : r[3] == "failed" ? "bad" : "muted"}\">#{h(r[3])}</td>" \
                 "<td>#{h(r[10].sub(/, [^,]* ago\z/, ""))}</td></tr>"
        end
        out << "</table>"
      end
      out << "<h2>Replacements</h2>"
      evs = Supervision.events(recs)
      if evs.empty?
        out << "<p class=\"muted\">None: no child has crashed, stalled or been retired.</p>"
      else
        out << "<table><tr><th>When</th><th>Child</th><th>What</th><th>Reason</th><th class=\"n\">Exit to accepting</th></tr>"
        evs.each do |e|
          out << "<tr><td>#{h(e[0].to_s)}</td><td>#{h(e[1].to_s)}</td><td class=\"#{e[2] == "crash" || e[2] == "stall" ? "bad" : "warn"}\">#{h(e[2].to_s)}</td>" \
                 "<td>#{h(e[3].to_s)}</td><td class=\"n\">#{h(e[4].to_s)}</td></tr>"
        end
        out << "</table>"
      end
      out << "<h2>Unique tasks running</h2>"
      if tasks.empty?
        out << "<p class=\"muted\">None (Rusp.unique_task).</p>"
      else
        out << "<table><tr><th>Key</th><th class=\"n\">Runner PID</th><th class=\"n\">Running for</th><th class=\"n\">Waiting</th></tr>"
        tasks.each do |t|
          out << "<tr><td>#{h(t[0].to_s)}</td><td class=\"n\">#{h(t[1].to_s)}</td>" \
                 "<td class=\"n\">#{dur(t[2].to_s.to_f * 1000.0)}</td><td class=\"n\">#{h(t[3].to_s)}</td></tr>"
        end
        out << "</table>"
      end
      out << "<p class=\"muted\">Groups start in this order and stop in reverse; workers are placed by the elastic " \
             "controller (idle: not needed by the load). Published by the master on every change.</p>"
      out
    end

    LEVELS = ["debug", "info", "warn", "error"]

    def self.page_logs(o)
      lvl = LEVELS.index(o["level"].to_s) || 0
      q = o["q"].to_s
      rows = TelemetryReport.logs(300, lvl, q)
      out = +"<h1>Logs</h1><form class=\"filters\" method=\"get\" action=\"#{Dashboard.base}/logs\">"
      out << "<label>Contains<input name=\"q\" value=\"#{h(q)}\"></label><label>Level<select name=\"level\">"
      LEVELS.each_with_index { |l, i| out << "<option#{i == lvl ? " selected" : ""}>#{l}</option>" }
      out << "</select></label><button>Filter</button></form>"
      out << "<p class=\"muted\">The newest lines of every process (values of password, token, secret... parameters filtered).</p>"
      out << "<table><tr><th>Time</th><th>Level</th><th class=\"n\">PID</th><th>Request</th><th>Message</th></tr>"
      rows.each do |r|
        l = TelemetryReport.int(r, 1)
        cls = l >= 3 ? "bad" : l == 2 ? "warn" : ""
        rid = TelemetryReport.str(r, 3)
        out << "<tr><td class=\"mono\">#{clock(TelemetryReport.int(r, 0))}</td><td class=\"#{cls}\">#{h(LEVELS[l] || "")}</td>" \
               "<td class=\"n\">#{TelemetryReport.int(r, 2)}</td><td class=\"mono\">#{h(rid[0, 16].to_s)}</td>" \
               "<td><pre>#{h(TelemetryReport.str(r, 4))}</pre></td></tr>"
      end
      out << "</table>"
      out
    end

    def self.page_errors(o)
      rows = TelemetryReport.errors.sort_by { |r| -TelemetryReport.int(r, 6) }
      now = now_us
      out = +"<h1>Errors</h1>"
      if rows.empty?
        out << "<p class=\"muted\">No exceptions recorded.</p>"
        return out
      end
      out << "<table><tr><th>Exception</th><th>Where</th><th class=\"n\">Count</th><th>First seen</th><th>Last seen</th><th>Trace</th></tr>"
      rows.each do |r|
        tid = TelemetryReport.str(r, 7)
        out << "<tr><td><b class=\"bad\">#{h(TelemetryReport.str(r, 0))}</b><br>#{h(TelemetryReport.str(r, 1))}" \
               "<details><summary class=\"muted\">backtrace</summary><pre>#{h(TelemetryReport.str(r, 3))}</pre></details></td>" \
               "<td><code>#{h(TelemetryReport.str(r, 2))}</code></td><td class=\"n\">#{num(TelemetryReport.int(r, 4))}</td>" \
               "<td>#{ago(TelemetryReport.int(r, 5), now)}</td><td>#{ago(TelemetryReport.int(r, 6), now)}</td>" \
               "<td>#{tid.empty? ? "" : "<a href=\"#{Dashboard.base}/traces/#{h(tid)}\">last</a>"}</td></tr>"
      end
      out << "</table>"
      out
    end

    # ---- pages that need the database (rusp/dashboard_db replaces these) ---------------------

    def self.page_database(o)
      "<h1>Database</h1><p class=\"muted\">This app has no database.</p>"
    end

    def self.page_jobs(o)
      "<h1>Jobs</h1><p class=\"muted\">This app has no background jobs (they need the database).</p>"
    end

    def self.page_job(o)
      page_jobs(o)
    end

    def self.presence_section
      ""
    end

    def self.job_action(kind, id)
      false
    end

    def self.bulk_action(kind, queue)
      0
    end

    def self.queue_action(kind, queue)
      false
    end

    def self.cache_store_name
      "memory (per process)"
    end

    # The app's name: its binary's (bin/<app>, named after the app's folder),
    # or under `rusp server` (an interpreter running build/main.rb) the
    # folder's.
    def self.app_name
      n = Native::INTERPRETED ? File.basename(Dir.pwd) : File.basename($0)
      n.empty? ? "Rusp" : n
    end

    # ---- the layout ----------------------------------------------------------------------------

    ICONS = { "home" => "home", "metrics" => "activity", "requests" => "list", "traces" => "code", "database" => "database",
              "websockets" => "refresh", "cache" => "grid", "logs" => "file", "errors" => "alert", "jobs" => "layers",
              "supervision" => "shield", "os" => "table" }

    #: (String, String, String, String) -> String
    # The page: the head, then the live view (DashboardLive), which renders
    # the whole shell (the tabs too: they follow a live navigation).
    def self.layout(page, body, csrf, notice)
      extra = "<meta name=\"action-cable-url\" content=\"#{Dashboard.cable_path}\"><meta name=\"csrf-token\" content=\"#{h(csrf)}\">" \
              "<script src=\"#{Rusp.asset_path("/rusp.js")}\" defer></script><script src=\"#{Rusp.asset_path("/rusp/dashboard.js")}\" defer></script>"
      ToolShell.head(Dashboard.title(page) + " · Dashboard", extra, "", "") + body + "</body></html>"
    end

    #: (String) -> String
    def self.title(page)
      PAGES.find { |p| p[0] == page }.to_a[1].to_s
    end

    # The shell around a page's HTML: the tabs (the page's current), the
    # top bar and the notice, its links to the dashboard's own pages live
    # patches (rusp.js sends the URL over the socket; without JavaScript
    # they are plain links).
    #: (String, String, String) -> String
    def self.shell(page, inner, notice)
      nav = [["", "", "", ""]]
      nav.clear
      PAGES.each do |p|
        href = p[0] == "home" ? Dashboard.base : "#{Dashboard.base}/#{p[0]}"
        nav << [p[1].to_s, ICONS[p[0].to_s].to_s, href, p[0] == page ? "1" : ""]
      end
      top = "<span class=\"who\">#{ToolIcons.svg("activity")} #{h(app_name)}</span>"
      html = ToolShell.shell("Dashboard", "activity", Dashboard.base, nav, top, "<div class=\"dash\">" + inner + "</div>", notice)
      b = Dashboard.base
      html = html.gsub("<a href=\"" + b + "\"", "<a rusp-patch href=\"" + b + "\"").gsub("<a href=\"" + b + "/", "<a rusp-patch href=\"" + b + "/")
                 .gsub("<a class=\"brand\" href=\"" + b + "\"", "<a class=\"brand\" rusp-patch href=\"" + b + "\"")
      Dashboard.live_forms(html)
    end

    # A job action of the dashboard, by its POST's path: done, then
    # [the notice, the URL of the page it leads to] (["", ""] for no action).
    # The controller's actions and the live view's forms (DashboardLive) both run it.
    #: (String, String, String) -> Array[String]
    def self.run_action(path, queue, state)
      b = Dashboard.base
      return ["", ""] unless path.start_with?(b + "/")
      parts = path[(b.length + 1)..].to_s.split("/")
      if parts.size == 2 && parts[0] == "jobs" && parts[1] == "retry_all"
        return ["#{Dashboard.bulk_action("retry", queue)} failed job(s) queued again.", b + "/jobs?state=ready"]
      elsif parts.size == 2 && parts[0] == "jobs" && parts[1] == "discard_all"
        return ["#{Dashboard.bulk_action("discard", queue)} failed job(s) discarded.", b + "/jobs?state=failed"]
      elsif parts.size == 3 && parts[0] == "jobs" && parts[2] == "retry"
        id = parts[1].to_s
        ok = Dashboard.job_action("retry", id)
        return [ok ? "Job #{id} queued again." : "Job #{id} is not a failed job.", b + "/jobs?state=failed"]
      elsif parts.size == 3 && parts[0] == "jobs" && parts[2] == "discard"
        id = parts[1].to_s
        ok = Dashboard.job_action("discard", id)
        return [ok ? "Job #{id} discarded." : "Job #{id} could not be discarded (running or gone).", b + "/jobs?state=" + state]
      elsif parts.size == 3 && parts[0] == "queues" && (parts[2] == "pause" || parts[2] == "resume")
        q = Params.unescape(parts[1].to_s)
        Dashboard.queue_action(parts[2].to_s, q)
        return [(parts[2] == "pause" ? "Paused" : "Resumed") + " queue #{q}.", b + "/jobs"]
      end
      ["", ""]
    end

    # The dashboard's own forms as live forms: a POST (a job action) runs in
    # the live view and a GET (the filters) navigates as it is typed in; the
    # page's own submit without JavaScript.
    #: (String) -> String
    def self.live_forms(html)
      b = Dashboard.base
      out = +""
      i = 0
      n = html.length
      while i < n
        j = html.index("<form ", i)
        if j.nil?
          out << html[i, n - i].to_s
          break
        end
        e = html.index(">", j)
        break if e.nil?
        out << html[i, j - i].to_s
        tag = html[j, e - j + 1].to_s
        a = tag.index("action=\"")
        action = a.nil? ? "" : tag[(a + 8)...tag.index("\"", a + 8).to_i].to_s
        if !action.start_with?(b + "/") || tag.include?(" rusp-")
          out << tag
        elsif tag.include?("method=\"post\"")
          out << "<form rusp-submit=\"dash_post\" rusp-value-_rl_to=\"" << h(action) << "\"" << tag[5..].to_s
        else
          out << "<form rusp-submit=\"dash_get\" rusp-change=\"dash_get\" rusp-value-_rl_to=\"" << h(action) << "\"" << tag[5..].to_s
        end
        i = e + 1
      end
      out
    end

    # A URL's page of the dashboard: [page, option key, its value] (["", "", ""]
    # for another URL: a data page, an action, elsewhere).
    #: (String) -> Array[String]
    def self.page_of(path)
      b = Dashboard.base
      return ["home", "", ""] if path == b || path == b + "/"
      return ["", "", ""] unless path.start_with?(b + "/")
      rest = path[(b.length + 1)..].to_s
      parts = rest.split("/")
      return ["traces", "trace", parts[1].to_s] if parts.size == 2 && parts[0] == "traces"
      return ["jobs", "job", parts[1].to_s] if parts.size == 2 && parts[0] == "jobs" && !parts[1].to_s.empty?
      return [rest, "", ""] if parts.size == 1 && PAGES.any? { |p| p[0] == rest }
      ["", "", ""]
    end

    OPTION_KEYS = %w[window sort q status min_ms kind level state queue trace job]
  end

  # The page's live part, pushed by the server: while the page is open the
  # worker holding its socket reads the telemetry again once a second
  # (DashboardLive.tick, at telemetry's sample) and sends what changed
  # as a block diff (Rusp::LiveBlocks: the rows, cards and charts that
  # moved, not the page); nothing travels when nothing changed, and the
  # browser sends nothing at all.
  class DashboardLive < Live
    def mount(params)
      @dash_page = "#{params[:page]}"
      o = Params.table
      Dashboard::OPTION_KEYS.each do |k|
        v = "#{params[k]}"
        o[k] = v unless v.empty?
      end
      o["csrf"] = "#{params[:csrf]}"
      @dash_opts = o
      @dash_ts = "#{params[:ts]}".to_i
      @dash_notice = "#{params[:notice]}"
      subscribe("rusp_dashboard") if connected? # (DashboardLive.tick, once a second)
    end

    # Telemetry's sample, once a second in each worker: its open dashboard
    # pages render again (a message to this worker's own views only: every
    # worker ticks for its own).
    def self.tick
      l = $rusp_loop
      l.cable_deliver("rusp_live:rusp_dashboard", "{\"rusp_info\":{\"tick\":\"1\"}}") unless l.nil?
      nil
    end

    # The dashboard's live forms (Dashboard.live_forms): the filters
    # navigate as they are typed in; a job action runs here (its form's CSRF
    # token must be the page's: the socket joined with the signed token of
    # a page its access rule let in), then its page shows, with the notice.
    def rusp_dispatch(name, params)
      to = "#{params[:_rl_to]}"
      if name == "dash_get"
        q = +""
        params.to_unsafe_h.each do |k, v|
          next if k.start_with?("_rl_") || k == "_target" || k == "authenticity_token" || v.to_s.empty?
          q << (q.empty? ? "?" : "&") << Params.escape(k) << "=" << Params.escape(v)
        end
        url = to + q
        return nil unless dash_go(url)
        push_patch(to: url, replace: !"#{params[:_target]}".empty?)
      elsif name == "dash_post"
        csrf = "#{@dash_opts["csrf"]}"
        return nil if csrf.empty? || "#{params[:authenticity_token]}" != csrf
        res = Dashboard.run_action(to, "#{params[:queue]}", "#{params[:state]}")
        return nil if res[1].empty?
        return nil unless dash_go(res[1])
        @dash_notice = res[0]
        push_patch(to: res[1])
      end
      nil
    end

    def rusp_handles_params?
      true
    end

    # A live navigation (a link of the dashboard, the back button): the URL's
    # page renders in place and the address bar follows; a URL that is not
    # a page of the dashboard loads.
    def handle_params(params, uri)
      return nil unless connected? # (the page's own render: its controller chose the page from the request)
      url = uri.to_s
      i = url.index("://")
      local = i.nil? ? url : url[(url.index("/", i + 3) || url.length)..].to_s
      redirect(to: local) unless dash_go(local)
      nil
    end

    # Shows the page of a local URL (path and query); false when it is no page of the dashboard.
    #: (String) -> bool
    def dash_go(local)
      path = local
      q = path.index("?")
      query = q.nil? ? "" : path[(q + 1)..].to_s
      path = path[0, q] unless q.nil?
      pg = Dashboard.page_of(path)
      return false if pg[0].empty?
      o = Params.table
      query.split("&").each do |pair|
        kv = pair.split("=", 2)
        k = Params.unescape(kv[0].to_s)
        o[k] = Params.unescape(kv[1].to_s) if Dashboard::OPTION_KEYS.include?(k) && !kv[1].to_s.empty?
      end
      o[pg[1]] = pg[2] unless pg[1].empty?
      o["csrf"] = "#{@dash_opts["csrf"]}"
      return true if pg[0] == @dash_page && o == @dash_opts # (the page on screen: the join, a patch to itself; its notice stays)
      @dash_opts = o
      @dash_page = pg[0]
      @dash_notice = ""
      true
    end

    # The tick: render again (handle_info's render pushes only the diff).
    def handle_info(message)
      nil
    end

    #: (Rusp::LiveWriter) -> void
    def rusp_diff_template(w)
      LiveBlocks.write(w, rusp_render)
    end

    def rusp_render
      # A token minted more than 12 hours ago stops updating.
      return "<p class=\"muted\">This dashboard page is stale: reload it.</p>" if Time.now.to_i - @dash_ts.to_i > 43_200
      $rusp_tm_quiet = true
      html = Dashboard.shell(@dash_page.to_s, Dashboard.render_page(@dash_page.to_s, @dash_opts), @dash_notice.to_s)
      $rusp_tm_quiet = false
      html
    end

    def dashboard?
      true
    end
  end

  module Telemetry
    # Telemetry's once-a-second sample, then the open dashboard pages
    # render again (DashboardLive.tick).
    def self.tick(now_ms)
      return if now_ms < $rusp_tm_next_sample
      $rusp_tm_next_sample = now_ms + 1000
      TelemetryNative.rusp_tm_sample
      Telemetry.console_tick(now_ms) if SETTINGS[2] > 0.0
      DashboardLive.tick
    end
  end

  class LiveChannel
    # The dashboard's own refreshes are not traced or counted.
    def rusp_tm_quiet?
      l = @live
      !l.nil? && l.is_a?(DashboardLive)
    end
  end

  module Dashboard
    # The pages and actions, shared by the built-in controller at
    # /rusp/dashboard and the mounted one (RuspDashboardController,
    # `mount Rusp::Dashboard => "/dashboard"`).
    module Actions
      def dash_index
        rusp_dashboard_page("home")
      end

      def dash_show_page
        name = "#{params[:page]}"
        return head(:not_found) unless Dashboard::PAGES.any? { |p| p[0] == name }
        rusp_dashboard_page(name)
      end

      def dash_trace
        rusp_dashboard_page("traces", "trace", "#{params[:id]}")
      end

      def dash_job
        rusp_dashboard_page("jobs", "job", "#{params[:id]}")
      end

      def dash_retry_job
        dash_run_action
      end

      def dash_discard_job
        dash_run_action
      end

      def dash_retry_all
        dash_run_action
      end

      def dash_discard_all
        dash_run_action
      end

      def dash_pause_queue
        dash_run_action
      end

      def dash_resume_queue
        dash_run_action
      end

      # A job action (the POST's path): done, then the page it leads to, with its notice.
      def dash_run_action
        res = Dashboard.run_action(request.path, "#{params[:queue]}", "#{params[:state]}")
        return head(:not_found) if res[1].empty?
        redirect_to res[1], notice: res[0]
      end

      # The numbers behind the pages, as JSON: GET <path>/data/<page>
      # (home, os, processes, metrics, database, websockets, cache, jobs).
      def dash_data
        Telemetry.ignore_request
        $rusp_tm_quiet = true
        body = Dashboard.data_json("#{params[:page]}")
        $rusp_tm_quiet = false
        response.headers["Cache-Control"] = "no-store"
        render json: body
      end

      def rusp_dashboard_page(name, key = "", value = "")
        $rusp_tm_quiet = true
        o = Params.table
        Dashboard::OPTION_KEYS.each do |k|
          v = "#{params[k]}"
          o[k] = v unless v.empty?
        end
        o[key] = value unless key.empty?
        csrf = "#{form_authenticity_token}"
        o["csrf"] = csrf
        response.headers["Cache-Control"] = "no-store"
        if "#{params[:fragment]}" == "1"
          html = Dashboard.render_page(name, o)
          $rusp_tm_quiet = false
          render html: html
          return
        end
        notice = "#{flash.notice}"
        lp = { "page" => name, "csrf" => csrf, "ts" => Time.now.to_i.to_s, "notice" => notice }
        o.each { |k, v| lp[k] = v unless k == "csrf" }
        live = live_render(DashboardLive, id: "rusp-dash", params: lp)
        $rusp_tm_quiet = false
        render html: Dashboard.layout(name, live.to_s, csrf, notice)
      end
    end
  end

  class DashboardController < Controller
    include Dashboard::Actions
    protect_from_forgery

    # Hand-written dispatch (the framework's controllers are not scanned by
    # `rusp build`); every action passes the access guard first.
    ACTIONS = %w[index show_page trace job retry_job discard_job retry_all discard_all pause_queue resume_queue]

    def self.rusp_action_id(name)
      i = ACTIONS.index(name)
      i.nil? ? -1 : i
    end

    def rusp_action(id)
      rusp_dashboard_guard
      return nil if performed?
      case id
      when 0 then dash_index
      when 1 then dash_show_page
      when 2 then dash_trace
      when 3 then dash_job
      when 4 then dash_retry_job
      when 5 then dash_discard_job
      when 6 then dash_retry_all
      when 7 then dash_discard_all
      when 8 then dash_pause_queue
      when 9 then dash_resume_queue
      else rusp_no_action(id)
      end
      nil
    end

    private

    def rusp_dashboard_guard
      Telemetry.ignore_request
      Dashboard.allow?(self)
    end
  end

  CONTROLLERS["Rusp::DashboardController"] = DashboardController
end

# The supervision page's rows (only an app with the dashboard carries them;
# `bin/<app> supervisor` formats the same text in C).
module Rusp
  module Supervision
    # "3d 4h", "2h 05m", "4m 12s", "9s".
    #: (Integer) -> String
    def self.span_text(ms)
      s = ms / 1000
      s = 0 if s < 0
      return "#{s / 86_400}d #{(s % 86_400) / 3600}h" if s >= 86_400
      return "#{s / 3600}h #{format("%02d", (s % 3600) / 60)}m" if s >= 3600
      return "#{s / 60}m #{format("%02d", s % 60)}s" if s >= 60
      "#{s}s"
    end
    # The rows of the tree for display (the dashboard and `bin/<app>
    # supervisor` show the same): one per group, then its children.
    #   group row: ["group", name, strategy, status, limit, recent, retry in, reason, depth]
    #   child row: ["child", id, kind, state, pid, uptime, restarts, policy, shutdown, heartbeat, last exit, depth]
    #: (Array[Array[String]], Integer) -> Array[Array[String]]
    def self.rows(recs, now_wall)
      out = [[""]]
      out.pop
      recs.each do |r|
        case field(r, 0)
        when "G"
          failed = field(r, 6) == "failed"
          retry_at = int(r, 8)
          out << ["group", field(r, 1), field(r, 2), failed ? "FAILED" : "running",
                  "#{field(r, 3)} in #{field(r, 4)}s, cool-down #{field(r, 5)}s", field(r, 7),
                  failed && retry_at > 0 ? span_text(retry_at - now_wall) : "", field(r, 9), field(r, 11)]
        when "C"
          pid = int(r, 7)
          started = int(r, 8)
          st = field(r, 6)
          running = st == "running" || st == "stopping"
          exited = int(r, 11)
          last = field(r, 10)
          last = "#{last}, #{span_text(now_wall - exited)} ago" if !last.empty? && exited > 0
          hb_ms = int(r, 12)
          beat = int(r, 13)
          hb = if hb_ms <= 0 then "-"
               elsif beat > 0 then "#{span_text(now_wall - beat)} ago (timeout #{span_text(hb_ms)})"
               else "none yet (timeout #{span_text(hb_ms)})"
               end
          out << ["child", field(r, 2), field(r, 3), st, pid > 0 ? pid.to_s : "-",
                  running && started > 0 ? span_text(now_wall - started) : "-", field(r, 9), field(r, 4),
                  "#{int(r, 5) / 1000}s", hb, last.empty? ? "-" : last, field(r, 14)]
        end
      end
      out
    end

    # The replacements the master logged (crashes, stalls, heartbeats,
    # error-budget and memory-cap retirements), newest first:
    #   [when (wall clock), child, what, reason, restart latency]
    #: (Array[Array[String]]) -> Array[Array[String]]
    def self.events(recs)
      out = [[""]]
      out.pop
      recs.reverse_each do |r|
        next unless field(r, 0) == "E"
        ms = int(r, 5)
        out << [Time.at(int(r, 1) / 1000).strftime("%Y-%m-%d %H:%M:%S"), field(r, 2), field(r, 3), field(r, 4),
                ms >= 0 ? "#{ms} ms" : "-"]
      end
      out
    end

  end
end
