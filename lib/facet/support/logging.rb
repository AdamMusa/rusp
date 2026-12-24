# Operations: log levels and formats, request logs with request ids, the
# built-in health check, and .env loading in development.
#
#   FACET_LOG_LEVEL=debug|info|warn|error   (default info; warn under test)
#   FACET_LOG_FORMAT=json                   one JSON object per line
#   FACET_LOG=1                             log every request (always on
#                                           in development)
#
# A logged request carries a request id: the client's X-Request-Id when it
# is a sane token (a proxy's, so ids line up end to end), else a new one;
# the response echoes it in X-Request-Id. Request logging (and so request
# ids) is off by default in production, where it would cost a write per
# request; turn it on with FACET_LOG=1.
#
#   GET /up -> 200 "OK"   (Facet.health_check "/healthz", body: "ok" to
#                          change it, Facet.health_check false to drop it)
module Facet
  # ---- .env ------------------------------------------------------------------------

  # KEY=value lines (optionally `export KEY=value`, quoted values, # comments)
  # into ENV, never overriding a variable that is already set.
  module DotEnv
    #: (String) -> Integer
    def self.load(path)
      return 0 unless File.exist?(path)
      n = 0
      File.read(path).each_line do |raw|
        line = raw.strip
        next if line.empty? || line.start_with?("#")
        line = line.delete_prefix("export ").strip
        eq = line.index("=")
        next if eq.nil?
        k = line[0, eq].to_s.strip
        next unless k.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)
        v = line[(eq + 1)..].to_s.strip
        if v.length >= 2 && v.start_with?("\"") && v.end_with?("\"")
          v = v[1, v.length - 2].to_s.gsub("\\n", "\n").gsub("\\\"", "\"")
        elsif v.length >= 2 && v.start_with?("'") && v.end_with?("'")
          v = v[1, v.length - 2].to_s
        else
          v = v.sub(/\s+#.*\z/, "")
        end
        next if ENV.key?(k)
        ENV[k] = v
        n += 1
      end
      n
    end
  end
end

# Development (and an unset FACET_ENV) reads .env from the working
# directory before anything reads the environment. Production never does.
if ENV["FACET_DOTENV"] != "0" && (ENV["FACET_ENV"].to_s.empty? || ENV["FACET_ENV"] == "development")
  Facet::DotEnv.load(".env")
end

module Facet
  module Logging
    DEBUG = 0
    INFO = 1
    WARN = 2
    ERROR = 3
    NAMES = ["debug", "info", "warn", "error"]

    #: (String) -> Integer
    def self.level_from(name)
      case name.downcase
      when "debug" then DEBUG
      when "warn", "warning" then WARN
      when "error", "fatal" then ERROR
      else INFO
      end
    end

    def self.default_level
      v = ENV["FACET_LOG_LEVEL"].to_s
      return level_from(v) unless v.empty?
      ENV["FACET_ENV"] == "test" ? WARN : INFO
    end

    $facet_log_level = Logging.default_level
    $facet_log_json = ENV["FACET_LOG_FORMAT"] == "json"
    $facet_rid_prefix = ""
    $facet_rid_seq = 0

    def self.level
      $facet_log_level
    end

    def self.level=(l)
      $facet_log_level = l.is_a?(Integer) ? l : level_from(l.to_s)
    end

    def self.json?
      $facet_log_json
    end

    def self.json=(on)
      $facet_log_json = on
    end

    #: (Integer) -> bool
    def self.enabled?(lvl)
      lvl >= $facet_log_level
    end

    def self.timestamp
      Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end

    # The JSON field name "pid", spelled without that literal. A program
    # that converts Strings to Symbols anywhere (to_sym, a computed send)
    # makes Spinel count every String literal as a method name it may call,
    # and "pid" names Process.detach's Thread#pid: the literal alone linked
    # the threaded runtime (thread-local runtime state, a GC sweep thread)
    # into every Facet app, ~15% of the request path's CPU.
    PID_KEY = ["p", "id"].join

    #: (Integer, String) -> void
    def self.write(lvl, msg)
      return if lvl < $facet_log_level
      # Telemetry: the line also goes to the shared log ring (the
      # dashboard's Logs page), and carries the current request id.
      rid = ""
      rid = Telemetry.log_line(lvl, msg) if $facet_telemetry
      # No password=/token=/secret= values in any log line (an error's
      # context names the request target with its query string), telemetry
      # or not.
      msg = Telemetry.filter_secrets(msg)
      if $facet_log_json
        h = { "time" => timestamp, "level" => NAMES[lvl].to_s, PID_KEY => Native.facet_getpid, "msg" => msg }
        h["request_id"] = rid unless rid.empty?
        $stderr.write(JSON.generate(h) + "
")
      else
        tag = lvl == INFO ? "" : NAMES[lvl].to_s.upcase + " "
        tag = "[#{rid}] #{tag}" unless rid.empty?
        $stderr.write("#{Time.now.strftime("%H:%M:%S")} [facet #{Native.facet_getpid}] #{tag}#{msg}\n")
      end
    end

    # The id for one request: the client's X-Request-Id if it is a short
    # token of safe characters, else "<random per process>-<counter>".
    #: (Facet::Request) -> String
    def self.request_id(req)
      return Telemetry.request_id if $facet_telemetry && Telemetry.active? # telemetry hook: one id for logs and traces
      given = req["x-request-id"]
      return given if given && !given.empty? && given.size <= 128 && given.match?(/\A[A-Za-z0-9_.:\-]+\z/)
      if $facet_rid_prefix.empty?
        $facet_rid_prefix = SecureRandom.hex(4)
      end
      $facet_rid_seq += 1
      $facet_rid_prefix + "-" + $facet_rid_seq.to_s(36)
    end

    # One line per request, text or JSON.
    #: (Facet::Request, Facet::Response, Integer, String) -> void
    def self.request(req, res, ms, rid)
      return if INFO < $facet_log_level
      if $facet_log_json
        h = { "time" => timestamp, "level" => "info", PID_KEY => Native.facet_getpid, "request_id" => rid,
              "method" => req.request_method, "path" => req.path, "status" => res.status, "duration_ms" => ms }
        q = req.query_string
        h["query"] = Telemetry.filter_secrets(q) unless q.empty?
        ua = req["user-agent"]
        h["user_agent"] = ua unless ua.nil?
        $stderr.write(JSON.generate(h) + "\n")
      else
        write(INFO, "#{req.request_method} #{req.query_string.empty? ? req.target : req.path + "?" + Telemetry.filter_secrets(req.query_string)} -> #{res.status} (#{ms}ms) [#{rid}]")
      end
    end
  end

  # Facet.logger.info("...") and friends, for app code.
  class Logger
    def debug(msg); Logging.write(Logging::DEBUG, msg.to_s); end
    def info(msg);  Logging.write(Logging::INFO, msg.to_s); end
    def warn(msg);  Logging.write(Logging::WARN, msg.to_s); end
    def error(msg); Logging.write(Logging::ERROR, msg.to_s); end
    def debug?; Logging.enabled?(Logging::DEBUG); end
  end

  LOGGER = Logger.new

  def self.logger
    LOGGER
  end

  # ---- health check ----------------------------------------------------------

  HEALTH = ["/up", "OK", ""] # path ("" = none), body, "1" when the database is probed

  # In config/app.rb: Facet.health_check "/healthz", body: "ok" -- or false.
  # database: true also runs SELECT 1 on every check (503 when it fails);
  # Facet.health_probe(:name) { ... } adds probes (facet/support/health).
  def self.health_check(path, body: "OK", database: false)
    if path == false || path.nil?
      HEALTH[0] = ""
    else
      p = path.to_s
      HEALTH[0] = p.start_with?("/") ? p : "/" + p
    end
    HEALTH[1] = body.to_s
    HEALTH[2] = database ? "1" : ""
  end

  # Answers GET /up (load balancers, uptime monitors, `docker
  # HEALTHCHECK`): 200 once the app has booted and is serving.
  class HealthController < Controller
    def show
      render plain: HEALTH[1].to_s
    end

    # Framework controllers write the dispatch `facet build` generates for
    # app controllers (see Controller.facet_action_id).
    def self.facet_action_id(name)
      name == "show" ? 0 : -1
    end

    def facet_action(id)
      id == 0 ? show : facet_no_action(id)
    end
  end
  CONTROLLERS["Facet::HealthController"] = HealthController

end
