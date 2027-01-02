# Request logs -- Started, Processing, the parameters, each statement with
# its source, templates and partials, Completed -- and the instrumentation
# events gems subscribe to.
#
#   Started GET "/posts" for 127.0.0.1 at 2026-12-28 10:00:00 -0500
#   Processing by PostsController#index as HTML
#     Parameters: {"page" => "2"}
#     Post Load (0.4ms)  SELECT "posts".* FROM "posts" LIMIT ?  [["LIMIT", 20]]
#     ↳ app/views/posts/index.html.erb
#     Rendered collection of posts/_post.html.erb [3 times] (Duration: 0.6ms | GC: 0.0ms)
#     Rendered posts/index.html.erb within layouts/application (Duration: 1.9ms | GC: 0.0ms)
#     Rendered layout layouts/application.html.erb (Duration: 3.1ms | GC: 0.0ms)
#   Completed 200 OK in 7ms (Views: 3.4ms | ActiveRecord: 0.6ms (1 query, 0 cached) | GC: 0.5ms)
#
# On while requests are logged (RUSP_LOG=1, and in development), in the
# text format: the info lines (Started, Processing, Parameters, Redirected
# to, Completed, and an error after its Completed line) at the info level,
# the SQL (RUSP_LOG_SQL), template and partial lines at the debug level --
# development's default, so production at its default level writes the
# first kind only. A request's lines, the app's own log lines among them,
# go out together when it ends, in one write. With RUSP_LOG_FORMAT=json a
# request stays one JSON object (rusp/support/logging, log_json).
#
# Timings come from the monotonic clock in microseconds (Native.rusp_now_us)
# and GC time from the collector's own clock (Native.rusp_gc_us); queries
# and cached queries are counted by the database layer. Off, every hook in
# the framework is one global read ($rusp_rl: the request being logged,
# nil when none).
#
# Events: process_action.action_controller, start_processing.action_controller,
# redirect_to.action_controller, sql.active_record, render_template.action_view,
# render_partial.action_view, render_collection.action_view,
# enqueue.active_job, perform.active_job and deliver.action_mailer are
# published on Rusp.events while something subscribes to them
# (Rusp.subscribe, or ActiveSupport::Notifications.subscribe from a gem),
# whether requests are logged or not.

$rusp_rl = nil          # the request being logged or instrumented now (Rusp::RequestLog::Entry)
$rusp_rl_on = false     # requests are logged in text, or someone subscribes to the events above
$rusp_rlog = false      # requests are logged in text
$rusp_rl_events = false # someone subscribes to the events above
$rusp_rl_sql = false    # SQL statements are logged (RUSP_LOG_SQL; development's default)
$rusp_rl_raw = false    # request lines as they are, without the time/pid prefix (development)
$rusp_rl_color = false  # SQL lines in color (a terminal, no NO_COLOR)
$rusp_rl_db = false     # the database layer is in this program (Completed lines carry its time)
$rusp_rl_load = ""      # the model a query about to run loads (Record.rusp_rows_of)
$rusp_rl_stamp_s = -1   # the second the timestamps below are of
$rusp_rl_stamp = ""     # "2026-12-28 10:00:00 -0500" (Started lines)
$rusp_rl_hms = ""       # "10:00:00" (the prefix of production's lines)
$rusp_rl_sqlon = false  # statements are timed and counted for the request log
$rusp_rl_bus_events = false # Rusp.subscribe listens to one of the events (rusp/support/events)
$rusp_rl_as_events = false  # ActiveSupport::Notifications.subscribe does (lib/rusp/provided/active_support.rb)
$rusp_instrumenting = false # an event's subscribers are running (their own queries publish nothing)
# (rusp/support/events sets these too: the switches of a program that has it)
$rusp_sql_events = false
$rusp_http_events = false
$rusp_sql_watched = false
$rusp_request_watched = false

module Rusp
  # rusp build leaves the request log out (-D RUSP_REQUEST_LOG=false) of a
  # release build that neither configures it (config.log_requests, RUSP_LOG
  # or RUSP_REQUEST_LOG=1 at build time) nor loads a part that listens to
  # its events: each hook below is then an empty method, ~50 KB less code.
  RUSP_REQUEST_LOG = true unless defined?(RUSP_REQUEST_LOG)

  module RequestLog
    EVENT_NAMES = ["process_action.action_controller", "start_processing.action_controller",
                   "redirect_to.action_controller", "sql.active_record", "render_template.action_view",
                   "render_partial.action_view", "render_collection.action_view", "enqueue.active_job",
                   "perform.active_job", "deliver.action_mailer"]

    # The default filters (what a generated app's
    # config/initializers/filter_parameter_logging.rb lists): parameters
    # whose name contains one of these are logged as [FILTERED].
    DEFAULT_FILTERS = ["passw", "email", "secret", "token", "_key", "crypt", "salt", "certificate", "otp", "ssn", "cvv", "cvc"]
    FILTERS = [""]
    FILTERS.pop

    # The framework's own tables: not logged (still timed and counted).
    INTERNAL = /\b(sqlite_master|sqlite_schema|rusp_jobs|rusp_job_locks|rusp_job_queues|rusp_jobs_done|rusp_schedule|rusp_presence|rusp_cache|schema_migrations)\b|\APRAGMA/

    CLEAR = "\e[0m"
    BOLD = "\e[1m"
    RED = "\e[31m"
    GREEN = "\e[32m"
    YELLOW = "\e[33m"
    BLUE = "\e[34m"
    MAGENTA = "\e[35m"
    CYAN = "\e[36m"
    WHITE = "\e[37m"

    # One request: its timings, counts and lines.
    class Entry
      attr_accessor :t0, :gc0, :db_us, :queries, :cached, :view_us, :viewed, :routed, :quiet,
                    :controller, :action, :controller_path, :fmt, :frame, :location, :error,
                    :v_t0, :v_g0, :v_d0, :skip_partial, :params, :silent
      attr_reader :levels, :texts

      #: (Integer, Integer) -> void
      def initialize(t0, gc0)
        @t0 = t0
        @gc0 = gc0
        @db_us = 0
        @queries = 0
        @cached = 0
        @view_us = 0
        @viewed = false
        @routed = false
        @quiet = false
        @controller = ""
        @action = ""
        @controller_path = ""
        @fmt = ""
        @frame = ""
        @location = ""
        @error = ""
        @v_t0 = 0
        @v_g0 = 0
        @v_d0 = 0
        @skip_partial = false
        @silent = false
        @params = Params::NONE
        @levels = [0]
        @levels.pop
        @texts = [""]
        @texts.pop
      end

      #: (Integer, String) -> void
      def add(lvl, text)
        @levels << lvl
        @texts << text
      end
    end

    # ---- boot -------------------------------------------------------------------------

    # From Rusp.run, once the environment is read: what is logged, and how.
    #: (bool, bool) -> void
    def self.boot(log_requests, dev)
      unless RUSP_REQUEST_LOG
        # (requests are then logged one line each, as with RUSP_LOG_FORMAT=json: Logging.request)
        Rusp.log("requests are logged one line each: this binary was built without the multi-line request log (rebuild with RUSP_REQUEST_LOG=1, or set config.log_requests)") if log_requests && !$rusp_log_json
        return nil
      end
      $rusp_rlog = log_requests && !$rusp_log_json
      $rusp_rl_raw = dev
      sql = ENV["RUSP_LOG_SQL"].to_s
      $rusp_rl_sql = sql == "1" || (dev && sql != "0" && Logging.enabled?(Logging::DEBUG))
      RequestLog.sql_lines_alone if sql == "1" && !$rusp_rlog
      nc = ENV["NO_COLOR"].to_s.empty?
      col = ENV["RUSP_LOG_COLOR"].to_s
      $rusp_rl_color = nc && !$rusp_log_json && (col == "1" || (col != "0" && Native.rusp_isatty(2) == 1))
      RequestLog.filters_boot
      RequestLog.refresh_flags
      nil
    end

    # The switches the framework's hooks read, from what is logged and who
    # listens (EventBus#refresh calls this when subscriptions change).
    def self.refresh_flags
      $rusp_rl_events = $rusp_rl_bus_events || $rusp_rl_as_events
      $rusp_rl_on = $rusp_rlog || $rusp_rl_events
      $rusp_rl_sqlon = $rusp_rl_on || $rusp_rl_sql # (request logs time and count the statements)
      $rusp_sql_watched = $rusp_sql_events || $rusp_telemetry || $rusp_rl_sqlon # telemetry hook: it times the ORM's SQL too
      $rusp_request_watched = $rusp_http_events || $rusp_rl_on
      nil
    end

    #: () -> void
    def self.filters_boot
      FILTERS.clear
      v = ENV["RUSP_FILTER_PARAMETERS"]
      if v.nil?
        DEFAULT_FILTERS.each { |f| FILTERS << f }
      else
        v.split(",").each do |f|
          s = f.strip.downcase
          FILTERS << s unless s.empty?
        end
      end
      nil
    end

    # Is a parameter (or a column bound in a statement) of this name filtered?
    #: (String) -> bool
    def self.filtered?(name)
      return false if name.empty?
      d = name.downcase
      FILTERS.each { |f| return true if d.include?(f) }
      false
    end

    # ---- times ------------------------------------------------------------------------

    # Microseconds as milliseconds with one decimal ("0.4").
    #: (Integer) -> String
    def self.ms1(us)
      us = 0 if us < 0
      t = (us + 50) / 100
      "#{t / 10}.#{t % 10}"
    end

    # ... with two decimals (job durations: "3.21").
    #: (Integer) -> String
    def self.ms2(us)
      us = 0 if us < 0
      t = (us + 5) / 10
      f = t % 100
      "#{t / 100}.#{f < 10 ? "0" : ""}#{f}"
    end

    #: (Integer) -> Float
    def self.msf(us)
      us / 1000.0
    end

    # (Duration: 1.9ms | GC: 0.0ms)
    #: (Integer, Integer) -> String
    def self.dur(us, gc_us)
      "(Duration: #{ms1(us)}ms | GC: #{ms1(gc_us)}ms)"
    end

    # The time as Started lines give it, made once a second.
    #: () -> String
    def self.stamp
      s = Native.rusp_wall_s
      if s != $rusp_rl_stamp_s
        t = Time.now
        $rusp_rl_stamp = t.strftime("%Y-%m-%d %H:%M:%S %z")
        $rusp_rl_hms = t.strftime("%H:%M:%S")
        $rusp_rl_stamp_s = s
      end
      $rusp_rl_stamp
    end

    # ---- a request --------------------------------------------------------------------

    # App#call: the request starts (only while $rusp_rl_on).
    #: (Rusp::Request) -> void
    def self.start(req)
      return nil unless RUSP_REQUEST_LOG
      e = Entry.new(Native.rusp_now_us, Native.rusp_gc_us)
      $rusp_rl = e
      return nil unless $rusp_rlog && Logging.enabled?(Logging::INFO)
      t = req.query_string.empty? ? req.target : req.path + "?" + Telemetry.filter_secrets(req.query_string)
      e.add(Logging::INFO, "Started #{req.request_method} \"#{t}\" for #{req.remote_ip} at #{RequestLog.stamp}")
      nil
    end

    # App#dispatch: a route was found.
    #: (Rusp::Route, Rusp::Request, Hash[String, String]) -> void
    def self.processing(route, req, route_params)
      return nil unless RUSP_REQUEST_LOG
      e = $rusp_rl
      return nil if e.nil?
      e.routed = true
      e.controller = route.controller_class.name.to_s
      e.action = route.action
      e.controller_path = route.controller_path
      e.fmt = req.format.to_s
      if $rusp_rl_events || $rusp_rlog
        begin
          e.params = Params.new(req, route_params).to_unsafe_h
        rescue StandardError
          e.params = Params::NONE # (a malformed body: the action meets it, if it reads params)
        end
      end
      if $rusp_rl_events && RequestLog.listening?("start_processing.action_controller")
        RequestLog.publish("start_processing.action_controller", RequestLog.action_payload(e, req), 0)
      end
      return nil unless $rusp_rlog && Logging.enabled?(Logging::INFO)
      e.add(Logging::INFO, "Processing by #{e.controller}##{e.action} as #{e.fmt.upcase}")
      unless e.params.empty?
        e.add(Logging::INFO, "  Parameters: #{RequestLog.params_text(e.params)}")
      end
      nil
    end

    # A static file answered the request: not logged (a page's assets would
    # bury the page's own lines).
    def self.quiet
      e = $rusp_rl
      e.quiet = true unless e.nil?
      nil
    end

    # A request answered with a line of its own instead (development's
    # "blocked" line while the checks hold errors): none of its lines, its
    # status whatever it is.
    #: () -> void
    def self.silence
      e = $rusp_rl
      e.silent = true unless e.nil?
      nil
    end

    #: (String, Rusp::Request, Integer) -> void
    def self.redirect(url, req, status)
      return nil unless RUSP_REQUEST_LOG
      e = $rusp_rl
      return nil if e.nil?
      full = url.start_with?("/") && !url.start_with?("//") ? req.base_url + url : url
      e.location = full
      if $rusp_rl_events && RequestLog.listening?("redirect_to.action_controller")
        RequestLog.publish("redirect_to.action_controller", { "location" => full, "status" => status }, 0)
      end
      e.add(Logging::INFO, "Redirected to #{Telemetry.filter_secrets(full)}") if $rusp_rlog && Logging.enabled?(Logging::INFO)
      nil
    end

    # An exception the request ended on (logged after its Completed line):
    # the app's frames of its backtrace, relative to the app, or every
    # frame when none is the app's.
    #: (Exception) -> void
    def self.exception(ex)
      return nil unless RUSP_REQUEST_LOG
      e = $rusp_rl
      return nil if e.nil?
      bt = ex.backtrace || []
      s = +"#{ex.class.name} (#{Telemetry.filter_secrets(ex.message.to_s)}):\n"
      here = Dir.pwd + "/"
      app = bt.select { |l| l.to_s.start_with?(here) && !l.to_s.include?("/lib/rusp/") }
      show = app.empty? ? bt : app
      unless show.empty?
        s << "\n"
        show.first(15).each { |l| s << l.to_s.delete_prefix(here) << "\n" }
      end
      e.error = s
      nil
    end

    # App#call: the request has its response.
    #: (Rusp::Request, Rusp::Response, String) -> void
    def self.finish(req, res, rid)
      return nil unless RUSP_REQUEST_LOG
      e = $rusp_rl
      $rusp_rl = nil
      return nil if e.nil?
      total = Native.rusp_now_us - e.t0
      gc = Native.rusp_gc_us - e.gc0
      st = res.status
      if $rusp_rl_events && e.routed && RequestLog.listening?("process_action.action_controller")
        h = RequestLog.action_payload(e, req)
        h["status"] = st
        h["view_runtime"] = e.viewed ? RequestLog.msf(e.view_us) : nil
        h["db_runtime"] = RequestLog.msf(e.db_us)
        h["gc_runtime"] = RequestLog.msf(gc)
        h["queries_count"] = e.queries
        h["cached_queries_count"] = e.cached
        h["location"] = e.location unless e.location.empty?
        RequestLog.publish("process_action.action_controller", h, total)
      end
      return nil unless $rusp_rlog
      return nil if (e.quiet && st < 400) || e.silent
      if Logging.enabled?(Logging::INFO)
        e.add(Logging::INFO, "No route matches [#{req.request_method}] \"#{req.path}\"") if !e.routed && st == 404
        reason = Rusp.reason_phrase(st)
        s = +"Completed #{st} #{reason} in #{(total + 500) / 1000}ms ("
        s << "Views: #{ms1(e.view_us)}ms | " if e.viewed
        if $rusp_rl_db
          s << "ActiveRecord: #{ms1(e.db_us)}ms (#{e.queries} #{e.queries == 1 ? "query" : "queries"}, #{e.cached} cached) | "
        end
        s << "GC: #{ms1(gc)}ms)"
        e.add(Logging::INFO, s)
      end
      unless e.error.empty?
        if $rusp_rl_raw
          e.add(Logging::ERROR, "\n" + e.error.chomp)
        else
          e.error.each_line { |l| e.add(Logging::ERROR, l.chomp) unless l.strip.empty? }
        end
      end
      RequestLog.flush(e, rid)
      nil
    end

    # An exception escaped the request (Rusp.log_escape): what it logged so
    # far goes out, and the request is no longer the one being logged.
    def self.abandon
      return nil unless RUSP_REQUEST_LOG
      e = $rusp_rl
      $rusp_rl = nil
      RequestLog.flush(e, "") if !e.nil? && $rusp_rlog
      nil
    end

    # The request's lines, in one write.
    #: (Rusp::RequestLog::Entry, String) -> void
    def self.flush(e, rid)
      texts = e.texts
      return nil if texts.empty?
      levels = e.levels
      out = +""
      raw = $rusp_rl_raw
      pre = ""
      unless raw
        RequestLog.stamp
        pre = "#{$rusp_rl_hms} [rusp #{Native.rusp_getpid}] "
        pre += "[#{rid}] " unless rid.empty?
      end
      out << "\n" if raw
      i = 0
      n = texts.size
      while i < n
        lvl = levels[i]
        t = texts[i]
        Telemetry.log_line(lvl, t) if $rusp_telemetry
        if raw
          out << t << "\n"
        else
          out << pre
          out << Logging::NAMES[lvl].to_s.upcase << " " unless lvl == Logging::INFO
          out << t << "\n"
        end
        i += 1
      end
      $stderr.write(out)
      nil
    end

    # A log line written while a request is being logged (Logging.write):
    # kept with the request's, in order, its secrets filtered as every log
    # line's are. (The request's own lines are filtered as they are made:
    # parameters and bound values by name, the target's query string as
    # free text.)
    #: (Integer, String) -> bool
    def self.capture(lvl, msg)
      return false unless RUSP_REQUEST_LOG
      e = $rusp_rl
      return false if e.nil? || !$rusp_rlog
      e.add(lvl, Telemetry.filter_secrets(msg))
      true
    end

    # ---- parameters -------------------------------------------------------------------

    # {"post" => {"title" => "Hi", "password" => "[FILTERED]"}, "commit" => "Save"}:
    # the flat form names ("post[title]") nested again, filtered values
    # replaced.
    #: (Hash[String, String]) -> String
    def self.params_text(t)
      keys = [""]
      keys.pop
      vals = [""]
      vals.pop
      t.each do |k, v|
        keys << k
        vals << v
      end
      RequestLog.nest_text(keys, vals)
    end

    # The keys (each the rest of a form name after a common prefix) and
    # their values as a Hash literal.
    #: (Array[String], Array[String]) -> String
    def self.nest_text(keys, vals)
      order = [""]
      order.pop
      i = 0
      while i < keys.size
        h = RequestLog.head_of(keys[i])
        order << h unless order.include?(h)
        i += 1
      end
      parts = [""]
      parts.pop
      array = !order.empty? && order.all?(&:empty?)
      order.each do |h|
        sub_k = [""]
        sub_k.pop
        sub_v = [""]
        sub_v.pop
        leaf = nil
        j = 0
        while j < keys.size
          k = keys[j]
          if RequestLog.head_of(k) == h
            rest = RequestLog.rest_of(k)
            if rest.empty?
              leaf = vals[j]
              if array
                parts << RequestLog.value_text(h, vals[j])
              end
            else
              sub_k << rest
              sub_v << vals[j]
            end
          end
          j += 1
        end
        next if array
        v = if !sub_k.empty?
              RequestLog.nest_text(sub_k, sub_v)
            else
              RequestLog.value_text(h, leaf.to_s)
            end
        parts << "#{h.inspect} => #{v}"
      end
      array ? "[#{parts.join(", ")}]" : "{#{parts.join(", ")}}"
    end

    # "post[title]" -> "post"; "[title]" -> "title"; "[]" -> ""
    #: (String) -> String
    def self.head_of(k)
      if k.start_with?("[")
        e = k.index("]")
        return e.nil? ? k : k[1, e - 1].to_s
      end
      b = k.index("[")
      b.nil? ? k : k[0, b].to_s
    end

    # "post[title]" -> "[title]"; "[title][x]" -> "[x]"
    #: (String) -> String
    def self.rest_of(k)
      if k.start_with?("[")
        e = k.index("]")
        return e.nil? ? "" : k[(e + 1)..].to_s
      end
      b = k.index("[")
      b.nil? ? "" : k[b..].to_s
    end

    #: (String, String) -> String
    def self.value_text(name, v)
      return "\"[FILTERED]\"" if RequestLog.filtered?(name)
      return "nil" if Params.null?(v)
      v.inspect
    end

    # ---- SQL --------------------------------------------------------------------------

    # A statement ran (DB.query, DB.value, DB.execute; t0: Native.rusp_now_us
    # when it started).
    #: (String, Array[untyped], Integer) -> void
    def self.sql(sql, binds, t0)
      return nil unless RUSP_REQUEST_LOG
      d = Native.rusp_now_us - t0
      model = $rusp_rl_load
      $rusp_rl_load = ""
      e = $rusp_rl
      tx = RequestLog.transaction_sql?(sql)
      unless e.nil?
        e.db_us += d
        e.queries += 1 unless tx
      end
      if $rusp_rl_events && RequestLog.listening?("sql.active_record")
        inl = RequestLog.sql_inline?
        RequestLog.publish("sql.active_record", { "sql" => inl ? RequestLog.inline_sql(sql, binds) : sql,
                                                  "name" => RequestLog.sql_name(sql, model), "cached" => false,
                                                  "binds" => inl ? [] : binds }, d)
      end
      RequestLog.sql_line(sql, binds, model, d, false) if $rusp_rl_sql
      nil
    end

    # A query answered by the query cache (Record.rusp_rows_of).
    #: (String, String, Array[untyped]) -> void
    def self.sql_cached(model, sql, binds)
      return nil unless RUSP_REQUEST_LOG
      e = $rusp_rl
      unless e.nil?
        e.queries += 1
        e.cached += 1
      end
      if $rusp_rl_events && RequestLog.listening?("sql.active_record")
        inl = RequestLog.sql_inline?
        RequestLog.publish("sql.active_record", { "sql" => inl ? RequestLog.inline_sql(sql, binds) : sql,
                                                  "name" => RequestLog.sql_name(sql, model), "cached" => true,
                                                  "binds" => inl ? [] : binds }, 0)
      end
      RequestLog.sql_line(sql, binds, model, 0, true) if $rusp_rl_sql
      nil
    end

    #: (String, Array[untyped], String, Integer, bool) -> void
    def self.sql_line(sql, binds, model, d, cached)
      return nil if sql.match?(INTERNAL)
      name = "#{RequestLog.sql_name(sql, model)} (#{ms1(d)}ms)"
      name = "CACHE " + name if cached
      # (SQLite's statements with their values written in; a server
      # database's with the binds after them)
      inl = RequestLog.sql_inline?
      text = (inl ? RequestLog.inline_sql(sql, binds) : sql).gsub(/\s+/, " ").strip
      b = inl ? "" : RequestLog.binds_text(sql, binds)
      if $rusp_rl_color
        nc = name.start_with?("SQL ") || name.start_with?("CACHE SQL ") ? MAGENTA : CYAN
        name = BOLD + nc + name + CLEAR
        text = BOLD + RequestLog.sql_color(text) + text + CLEAR
      end
      line = "  #{name}  #{text}"
      line += "  #{b}" unless b.empty?
      e = $rusp_rl
      if !e.nil? && $rusp_rlog
        e.add(Logging::INFO, line)
        src = e.frame
        src = "app/controllers/#{e.controller_path}_controller.rb:in '#{e.controller}##{e.action}'" if src.empty? && e.routed
        e.add(Logging::INFO, "  ↳ #{src}") unless src.empty?
      else
        Logging.write_always(Logging::INFO, line.lstrip)
      end
      nil
    end

    # A statement's color, by its kind.
    #: (String) -> String
    def self.sql_color(sql)
      u = sql.lstrip.upcase
      return RED if u.start_with?("ROLLBACK")
      return WHITE if u.start_with?("LOCK") || (u.start_with?("SELECT") && u.include?(" FOR UPDATE"))
      return BLUE if u.start_with?("SELECT") || u.start_with?("WITH")
      return GREEN if u.start_with?("INSERT")
      return YELLOW if u.start_with?("UPDATE")
      return RED if u.start_with?("DELETE")
      return CYAN if u.end_with?("TRANSACTION") || u.start_with?("BEGIN") || u.start_with?("COMMIT") ||
                     u.start_with?("SAVEPOINT") || u.start_with?("RELEASE")
      MAGENTA
    end

    #: (String) -> bool
    def self.transaction_sql?(sql)
      c = sql.getbyte(0).to_i
      return false if c == 83 || c == 115 || c == 73 || c == 105 || c == 85 || c == 117 # SELECT, INSERT, UPDATE
      u = sql.lstrip.upcase
      u.start_with?("BEGIN") || u.start_with?("COMMIT") || u.start_with?("ROLLBACK") || u.start_with?("SAVEPOINT") ||
        u.start_with?("RELEASE") || u.start_with?("END")
    end

    # "Post Load", "Post Count", "Post Exists?", "Post Create", "Post
    # Update", "Post Destroy", "TRANSACTION", or "SQL".
    #: (String, String) -> String
    def self.sql_name(sql, model)
      s = sql.lstrip
      return "TRANSACTION" if RequestLog.transaction_sql?(s)
      u = s[0, 8].to_s.upcase
      if u.start_with?("SELECT") || u.start_with?("WITH")
        m = model.empty? ? RequestLog.model_for(RequestLog.table_after(s, "FROM")) : model
        return "SQL" if m.empty?
        up = s[0, 40].to_s.upcase
        return "#{m} Count" if up.start_with?("SELECT COUNT(")
        return "#{m} Exists?" if up.start_with?("SELECT 1 AS ONE")
        return "#{m} Sum" if up.start_with?("SELECT SUM(")
        return "#{m} Load"
      end
      return RequestLog.named(RequestLog.table_after(s, "INTO"), "Create") if u.start_with?("INSERT")
      return RequestLog.named(RequestLog.table_after(s, "UPDATE"), "Update") if u.start_with?("UPDATE")
      return RequestLog.named(RequestLog.table_after(s, "FROM"), "Destroy") if u.start_with?("DELETE")
      "SQL"
    end

    #: (String, String) -> String
    def self.named(table, what)
      m = RequestLog.model_for(table)
      m.empty? ? "SQL" : "#{m} #{what}"
    end

    # The table named after a keyword ("FROM", "INTO", "UPDATE"), unquoted.
    #: (String, String) -> String
    def self.table_after(sql, kw)
      up = sql.upcase
      i = up.index(kw + " ")
      return "" if i.nil?
      j = i + kw.length + 1
      j += 1 while j < sql.length && sql[j] == " "
      k = j
      k += 1 while k < sql.length && !" (,\n\t;".include?(sql[k].to_s)
      sql[j, k - j].to_s.delete("\"`[]").split(".").last.to_s
    end

    # "blog_posts" -> "BlogPost"
    #: (String) -> String
    def self.model_for(table)
      return "" if table.empty? || table.match?(INTERNAL)
      Inflect.singularize(table).split("_").map(&:capitalize).join
    end

    # [["id", 1], ["LIMIT", 1]]: each bound value with the column (or
    # LIMIT/OFFSET) it is compared with or inserted into; filtered names
    # as [FILTERED].
    #: (String, Array[untyped]) -> String
    def self.binds_text(sql, binds)
      return "" if binds.empty?
      names = RequestLog.bind_names(sql, binds.size)
      parts = [""]
      parts.pop
      i = 0
      while i < binds.size
        n = i < names.size ? names[i] : ""
        b = binds[i]
        v = if RequestLog.filtered?(n)
              "\"[FILTERED]\""
            elsif b.nil?
              "nil"
            elsif b.is_a?(String)
              b.bytesize > 300 ? (b[0, 300].to_s + "...").inspect : b.inspect
            else
              b.to_s
            end
        parts << "[#{n.empty? ? "nil" : n.inspect}, #{v}]"
        i += 1
      end
      "[#{parts.join(", ")}]"
    end

    # The statement with its values in place of the ?s, as SQLite's
    # statements are logged: 'text' (quotes doubled), 12, 2.5, TRUE, FALSE, NULL;
    # a filtered column's value is '[FILTERED]'.
    #: (String, Array[untyped]) -> String
    def self.inline_sql(sql, binds)
      return sql if binds.empty?
      names = RequestLog.bind_names(sql, binds.size)
      out = +""
      quote = ""
      bi = 0
      sql.each_char do |ch|
        if !quote.empty?
          out << ch
          quote = "" if ch == quote
        elsif ch == "'" || ch == "\""
          quote = ch
          out << ch
        elsif ch == "?" && bi < binds.size
          n = bi < names.size ? names[bi] : ""
          out << (RequestLog.filtered?(n) ? "'[FILTERED]'" : RequestLog.sql_literal(binds[bi]))
          bi += 1
        else
          out << ch
        end
      end
      out
    end

    #: (untyped) -> String
    def self.sql_literal(v)
      return "NULL" if v.nil?
      return "TRUE" if v == true
      return "FALSE" if v == false
      return "'" + v.gsub("'", "''") + "'" if v.is_a?(String)
      v.to_s
    end

    # The names placeholders stand for, in order: INSERT's column list, or
    # the column (or LIMIT/OFFSET) before each ? or $n.
    #: (String, Integer) -> Array[String]
    def self.bind_names(sql, n)
      out = [""]
      out.pop
      s = sql.lstrip
      if s[0, 6].to_s.upcase == "INSERT"
        o = s.index("(")
        c = o.nil? ? nil : s.index(")", o)
        if o && c
          s[(o + 1)...c].to_s.split(",").each { |col| out << col.strip.delete("\"`[]") }
          return out
        end
      end
      i = 0
      while i < s.length && out.size < n
        ch = s[i]
        if ch == "?" || (ch == "$" && i + 1 < s.length && s[i + 1].to_s.match?(/\d/))
          out << RequestLog.name_before(s, i)
        end
        i += 1
      end
      out
    end

    # The identifier before position i, past an operator: `"posts"."id" = ?` -> "id".
    #: (String, Integer) -> String
    def self.name_before(s, i)
      j = i - 1
      j -= 1 while j >= 0 && " =<>!(,".include?(s[j].to_s)
      # IN (?, ?), LIKE ?, IS ?
      w = j
      w -= 1 while w >= 0 && s[w].to_s.match?(/[A-Za-z]/)
      word = s[w + 1, j - w].to_s.upcase
      if word == "LIMIT" || word == "OFFSET"
        return word
      end
      if word == "IN" || word == "LIKE" || word == "IS" || word == "NOT" || word == "ILIKE"
        j = w
        j -= 1 while j >= 0 && s[j] == " "
      end
      e = j
      while j >= 0
        c = s[j].to_s
        break unless c.match?(/[A-Za-z0-9_"`.]/)
        j -= 1
      end
      s[j + 1, e - j].to_s.delete("\"`").split(".").last.to_s
    end

    # ---- views ------------------------------------------------------------------------

    # "posts/index" -> "posts/index.html.erb"; "posts/post" as a partial ->
    # "posts/_post.html.erb"; "mail.text" -> "mail.text.erb"
    #: (String, bool) -> String
    def self.template_file(name, partial)
      base = name
      ext = ".html.erb"
      if base.end_with?(".text")
        base = base.delete_suffix(".text")
        ext = ".text.erb"
      elsif base.end_with?(".turbo_stream")
        base = base.delete_suffix(".turbo_stream")
        ext = ".turbo_stream.erb"
      end
      if partial
        i = base.rindex("/")
        base = i.nil? ? "_" + base : base[0, i + 1].to_s + "_" + base[(i + 1)..].to_s
      end
      base + ext
    end

    # A template starts rendering (Controller#render_template_into): queries
    # from here on are the template's.
    #: (Rusp::RequestLog::Entry, String) -> void
    def self.view_begin(e, name)
      return nil unless RUSP_REQUEST_LOG
      e.v_t0 = Native.rusp_now_us
      e.v_g0 = Native.rusp_gc_us
      e.v_d0 = e.db_us
      e.frame = "app/views/" + RequestLog.template_file(name, false) if $rusp_rl_sql
      nil
    end

    # The template has rendered (before its layout, which renders next).
    #: (Rusp::RequestLog::Entry, String, String) -> void
    def self.view_mid(e, name, layout)
      return nil unless RUSP_REQUEST_LOG
      now = Native.rusp_now_us
      gc = Native.rusp_gc_us
      file = RequestLog.template_file(name, false)
      e.frame = "app/views/layouts/" + RequestLog.template_file(layout, false) if $rusp_rl_sql && !layout.empty?
      if $rusp_rl_events && RequestLog.listening?("render_template.action_view")
        RequestLog.publish("render_template.action_view",
                           { "identifier" => "app/views/" + file, "layout" => layout.empty? ? nil : "layouts/" + layout },
                           now - e.v_t0)
      end
      return nil unless $rusp_rlog && Logging.enabled?(Logging::DEBUG)
      w = layout.empty? ? "" : " within layouts/#{layout}"
      e.add(Logging::DEBUG, "  Rendered #{file}#{w} #{RequestLog.dur(now - e.v_t0, gc - e.v_g0)}")
      nil
    end

    # The layout has rendered around it: the view time (the database's
    # share inside it left out).
    #: (Rusp::RequestLog::Entry, String) -> void
    def self.view_end(e, layout)
      return nil unless RUSP_REQUEST_LOG
      now = Native.rusp_now_us
      gc = Native.rusp_gc_us
      e.viewed = true
      e.view_us += now - e.v_t0 - (e.db_us - e.v_d0)
      e.frame = "" # (the action's again)
      return nil if layout.empty?
      return nil unless $rusp_rlog && Logging.enabled?(Logging::DEBUG)
      e.add(Logging::DEBUG, "  Rendered layout layouts/#{RequestLog.template_file(layout, false)} #{RequestLog.dur(now - e.v_t0, gc - e.v_g0)}")
      nil
    end

    # A partial starts rendering: its file is the source of queries until
    # it ends. Answers the source to go back to then.
    #: (Rusp::RequestLog::Entry, String) -> String
    def self.partial_begin(e, name)
      return "" unless RUSP_REQUEST_LOG
      prev = e.frame
      e.frame = "app/views/" + RequestLog.template_file(name, true) if $rusp_rl_sql
      prev
    end

    # A partial has rendered (t0, gc0: when it started; prev: the source
    # to go back to; skip: an item of a collection, which has a line of
    # its own).
    #: (Rusp::RequestLog::Entry, String, Integer, Integer, String, bool) -> void
    def self.partial_done(e, name, t0, gc0, prev, skip)
      return nil unless RUSP_REQUEST_LOG
      e.frame = prev
      return nil if skip
      now = Native.rusp_now_us
      file = RequestLog.template_file(name, true)
      if $rusp_rl_events && RequestLog.listening?("render_partial.action_view")
        RequestLog.publish("render_partial.action_view", { "identifier" => "app/views/" + file }, now - t0)
      end
      return nil unless $rusp_rlog && Logging.enabled?(Logging::DEBUG)
      e.add(Logging::DEBUG, "  Rendered #{file} #{RequestLog.dur(now - t0, Native.rusp_gc_us - gc0)}")
      nil
    end

    # A collection has rendered: one line for all its items (hits >= 0: a
    # cached collection, so many items came from the cache).
    #: (Rusp::RequestLog::Entry, String, Integer, Integer, Integer, Integer) -> void
    def self.collection_done(e, name, count, hits, t0, gc0)
      return nil unless RUSP_REQUEST_LOG
      now = Native.rusp_now_us
      file = RequestLog.template_file(name, true)
      if $rusp_rl_events && RequestLog.listening?("render_collection.action_view")
        RequestLog.publish("render_collection.action_view",
                           { "identifier" => "app/views/" + file, "count" => count, "cache_hits" => hits < 0 ? 0 : hits }, now - t0)
      end
      return nil unless $rusp_rlog && Logging.enabled?(Logging::DEBUG)
      what = hits >= 0 ? "[#{hits} / #{count} cache hits]" : "[#{count} #{count == 1 ? "time" : "times"}]"
      e.add(Logging::DEBUG, "  Rendered collection of #{file} #{what} #{RequestLog.dur(now - t0, Native.rusp_gc_us - gc0)}")
      nil
    end

    # Fragment caching: "Read fragment" / "Write fragment" (debug).
    #: (String, String, Integer) -> void
    def self.fragment(verb, key, t0)
      return nil unless RUSP_REQUEST_LOG
      e = $rusp_rl
      return nil if e.nil? || !$rusp_rlog || !Logging.enabled?(Logging::DEBUG)
      e.add(Logging::DEBUG, "  #{verb} fragment #{key} (#{ms1(Native.rusp_now_us - t0)}ms)")
      nil
    end

    # ---- jobs, mail, cable ------------------------------------------------------------

    #: (String, Integer, String, String) -> void
    def self.enqueued(job, id, queue, args_json)
      return nil unless RUSP_REQUEST_LOG
      if $rusp_rl_events && RequestLog.listening?("enqueue.active_job")
        RequestLog.publish("enqueue.active_job", { "job" => job, "job_id" => id, "queue" => queue }, 0)
      end
      return nil unless $rusp_rlog && Logging.enabled?(Logging::INFO)
      a = args_json == "{}" || args_json.empty? ? "" : " with arguments: #{args_json}"
      Logging.write(Logging::INFO, "Enqueued #{job} (Job ID: #{id}) to Rusp(#{queue})#{a}")
      nil
    end

    # A job is about to run: its start time (Native.rusp_now_us).
    #: (String, Integer, String, untyped) -> Integer
    def self.performing(job, id, queue, args)
      return 0 unless RUSP_REQUEST_LOG
      if $rusp_rlog && Logging.enabled?(Logging::INFO)
        a = JSON.generate(args)
        a = a == "{}" ? "" : " with arguments: #{a}"
        Logging.write(Logging::INFO, "[#{job}] [#{id}] Performing #{job} (Job ID: #{id}) from Rusp(#{queue})#{a}")
      end
      Native.rusp_now_us
    end

    #: (String, Integer, String, Integer, String) -> void
    def self.performed(job, id, queue, t0, error)
      return nil unless RUSP_REQUEST_LOG
      d = Native.rusp_now_us - t0
      if $rusp_rl_events && RequestLog.listening?("perform.active_job")
        h = { "job" => job, "job_id" => id, "queue" => queue }
        h["exception"] = error unless error.empty?
        RequestLog.publish("perform.active_job", h, d)
      end
      return nil unless $rusp_rlog
      if error.empty?
        Logging.write(Logging::INFO, "[#{job}] [#{id}] Performed #{job} (Job ID: #{id}) from Rusp(#{queue}) in #{ms2(d)}ms") if Logging.enabled?(Logging::INFO)
      else
        Logging.write(Logging::ERROR, "[#{job}] [#{id}] Error performing #{job} (Job ID: #{id}) from Rusp(#{queue}) in #{ms2(d)}ms: #{error}")
      end
      nil
    end

    #: (String, Integer) -> void
    def self.mail(subject, t0)
      return nil unless RUSP_REQUEST_LOG
      d = Native.rusp_now_us - t0
      if $rusp_rl_events && RequestLog.listening?("deliver.action_mailer")
        RequestLog.publish("deliver.action_mailer", { "subject" => subject }, d)
      end
      return nil unless $rusp_rlog && Logging.enabled?(Logging::INFO)
      Logging.write(Logging::INFO, "Delivered mail #{subject.inspect} (#{ms1(d)}ms)")
      nil
    end

    # The cable lines: kind as Telemetry.cable numbers them (1 a
    # socket opened, 2 closed, 3 subscribed, 4 unsubscribed, 5 a stream
    # started, 6 stopped, 7 a broadcast; 8 a subscription rejected, 9 an
    # action ran), what (the path, stream or action), channel (its class).
    #: (Integer, String, String) -> void
    def self.cable(kind, what, channel)
      return nil unless RUSP_REQUEST_LOG
      return nil unless $rusp_rlog
      lvl = kind == 7 ? Logging::DEBUG : Logging::INFO
      return nil unless Logging.enabled?(lvl)
      line = case kind
             when 1 then "Started GET \"#{what}\" [WebSocket] at #{RequestLog.stamp}\nSuccessfully upgraded to WebSocket"
             when 2 then "Finished \"#{what.empty? ? "/cable" : what}\" [WebSocket] at #{RequestLog.stamp}"
             when 3 then "#{channel} is transmitting the subscription confirmation"
             when 4 then "#{channel} unsubscribed"
             when 5 then "#{channel} is streaming from #{what}"
             when 6 then "#{channel} stopped streaming from #{what}"
             when 7 then "[ActionCable] Broadcasting to #{what}"
             when 8 then "#{channel} is transmitting the subscription rejection"
             else "#{channel}##{what}"
             end
      Logging.write(lvl, line)
      nil
    end

    # ---- events -----------------------------------------------------------------------

    #: (Rusp::RequestLog::Entry, Rusp::Request) -> Hash[String, untyped]
    def self.action_payload(e, req)
      h = {}
      h["controller"] = e.controller
      h["action"] = e.action
      h["params"] = e.params
      h["format"] = e.fmt
      h["method"] = req.request_method
      h["path"] = req.target
      h
    end

    # Is something subscribed to the event?
    #: (String) -> bool
    def self.listening?(name)
      ($rusp_rl_bus_events && RequestLog.bus_listening?(name)) ||
        ($rusp_rl_as_events && RequestLog.notifications_listening?(name))
    end

    # Publishes the event (d: its duration in microseconds) to both kinds of
    # subscriber; one that fails is logged and never breaks what it
    # observes, and a subscriber's own queries publish nothing.
    #: (String, Hash[String, untyped], Integer) -> void
    def self.publish(name, payload, d)
      return nil if $rusp_instrumenting
      $rusp_instrumenting = true
      begin
        RequestLog.bus_publish(name, payload, d) if $rusp_rl_bus_events
        RequestLog.notifications_publish(name, payload, d) if $rusp_rl_as_events
      rescue => e
        Rusp.log_error(e, "subscriber of #{name}")
      end
      $rusp_instrumenting = false
      nil
    end

    # The subscribers' side, redefined by the files that have them (each a
    # redefinition: they load after this file): rusp/support/events
    # (Rusp.subscribe) and lib/rusp/provided/active_support.rb (a gem's
    # ActiveSupport::Notifications.subscribe). A program without them has
    # no subscriber.
    #: (String) -> bool
    def self.bus_listening?(name)
      false
    end

    #: (String, Hash[String, untyped], Integer) -> void
    def self.bus_publish(name, payload, d)
      nil
    end

    # Are statements logged with their values written in (SQLite)? The
    # database layer redefines this.
    #: () -> bool
    def self.sql_inline?
      false
    end

    #: (String) -> bool
    def self.notifications_listening?(name)
      false
    end

    #: (String, Hash[String, untyped], Integer) -> void
    def self.notifications_publish(name, payload, d)
      nil
    end

    # RUSP_LOG_SQL=1 where requests are not logged in text (production
    # without RUSP_LOG=1, JSON logs): a line per statement, by
    # rusp/support/events' log subscriber (it redefines this).
    #: () -> void
    def self.sql_lines_alone
      nil
    end
  end
end
