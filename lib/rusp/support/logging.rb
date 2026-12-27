# Operations: log levels and formats, request logs with request ids, the
# built-in health check. (.env loading: rusp/support/environment.)
#
#   RUSP_LOG_LEVEL=debug|info|warn|error   (default info; warn under test)
#   RUSP_LOG_FORMAT=json                   one JSON object per line
#   RUSP_LOG=1                             log every request (always on
#                                           in development)
#
# A logged request carries a request id: the client's X-Request-Id when it
# is a sane token (a proxy's, so ids line up end to end), else a new one;
# the response echoes it in X-Request-Id. Request logging (and so request
# ids) is off by default in production, where it would cost a write per
# request; turn it on with RUSP_LOG=1.
#
#   GET /up -> 200 "OK"   (Rusp.health_check "/healthz", body: "ok" to
#                          change it, Rusp.health_check false to drop it)
require_relative "environment" # Rusp::DotEnv, Rusp.env (loaded first by lib/rusp.rb)

module Rusp
  # The JSON request log line, formatted in C: no Hash, no JSON.generate,
  # the timestamp prefix made once a second. In an event loop that runs
  # alone in its process the lines are kept in a buffer and written with
  # one write(2) per pass of the loop (or at 32 KB); elsewhere each line is
  # written at once.
  module LogNative
    ffi_source <<~C
      #include <stdlib.h>
      #include <string.h>
      #include <time.h>
      #include <unistd.h>
      #include <errno.h>
      static char *rusp_al_buf = 0;
      static long rusp_al_len = 0, rusp_al_cap = 0, rusp_al_batch = 0;
      static time_t rusp_al_sec = (time_t)-1;
      static char rusp_al_ts[32];
      static void rusp_al_room(long n) {
        if (rusp_al_len + n <= rusp_al_cap) return;
        long cap = rusp_al_cap ? rusp_al_cap : 65536;
        while (cap < rusp_al_len + n) cap *= 2;
        char *b = realloc(rusp_al_buf, (size_t)cap);
        if (!b) return;
        rusp_al_buf = b; rusp_al_cap = cap;
      }
      static void rusp_al_raw(const char *s, long n) {
        rusp_al_room(n);
        if (rusp_al_len + n > rusp_al_cap) return;
        memcpy(rusp_al_buf + rusp_al_len, s, (size_t)n); rusp_al_len += n;
      }
      #define RUSP_AL_LIT(s) rusp_al_raw(s, (long)sizeof(s) - 1)
      static void rusp_al_num(long v) {
        char t[24]; int i = 24, neg = v < 0;
        unsigned long u = neg ? (unsigned long)(-v) : (unsigned long)v;
        do { t[--i] = (char)('0' + u % 10); u /= 10; } while (u);
        if (neg) t[--i] = '-';
        rusp_al_raw(t + i, 24 - i);
      }
      /* A JSON string: quotes, backslashes and control bytes escaped;
         other bytes (UTF-8) as they are. */
      static void rusp_al_str(const char *s, long n) {
        static const char hex[] = "0123456789abcdef";
        rusp_al_room(n * 6 + 2);
        if (rusp_al_len + n * 6 + 2 > rusp_al_cap) return;
        char *o = rusp_al_buf + rusp_al_len;
        *o++ = '"';
        for (long i = 0; i < n; i++) {
          unsigned char c = (unsigned char)s[i];
          if (c >= 0x80) {
            /* UTF-8 as it is; a malformed sequence (header bytes are not
               checked as UTF-8) becomes U+FFFD, so the line stays JSON */
            long k = c >= 0xF0 && c <= 0xF4 ? 3 : c >= 0xE0 ? 2 : c >= 0xC2 && c <= 0xDF ? 1 : -1;
            if (c >= 0xF5) k = -1;
            long j = 1;
            while (k > 0 && j <= k && i + j < n && ((unsigned char)s[i + j] & 0xC0) == 0x80) j++;
            if (k > 0 && j == k + 1) { memcpy(o, s + i, (size_t)(k + 1)); o += k + 1; i += k; }
            else { memcpy(o, "\\\\ufffd", 6); o += 6; }
            continue;
          }
          if (c >= 0x20 && c != '"' && c != '\\\\') { *o++ = (char)c; continue; }
          *o++ = '\\\\';
          if (c == '"' || c == '\\\\') *o++ = (char)c;
          else if (c == '\\n') *o++ = 'n';
          else if (c == '\\r') *o++ = 'r';
          else if (c == '\\t') *o++ = 't';
          else { *o++ = 'u'; *o++ = '0'; *o++ = '0'; *o++ = hex[c >> 4]; *o++ = hex[c & 15]; }
        }
        *o++ = '"';
        rusp_al_len = o - rusp_al_buf;
      }
      long rusp_access_flush(void) {
        long off = 0;
        while (off < rusp_al_len) {
          ssize_t w = write(2, rusp_al_buf + off, (size_t)(rusp_al_len - off));
          if (w < 0 && errno == EINTR) continue;
          if (w <= 0) break; /* (a log that cannot be written is dropped, never waited on) */
          off += w;
        }
        rusp_al_len = 0;
        return off;
      }
      long rusp_access_batch(long on) { rusp_al_batch = on; if (!on) rusp_access_flush(); return 0; }
      long rusp_access_log(const char *method, long mlen, const char *path, long plen, long status, long ms,
                           const char *rid, long rlen, const char *query, long qlen, const char *ua, long ulen) {
        struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
        if (ts.tv_sec != rusp_al_sec) {
          struct tm tm; gmtime_r(&ts.tv_sec, &tm);
          strftime(rusp_al_ts, sizeof rusp_al_ts, "%Y-%m-%dT%H:%M:%S.", &tm);
          rusp_al_sec = ts.tv_sec;
        }
        long msec = ts.tv_nsec / 1000000;
        char frac[5] = { (char)('0' + msec / 100), (char)('0' + msec / 10 % 10), (char)('0' + msec % 10), 'Z', 0 };
        RUSP_AL_LIT("{\\"time\\":\\"");
        rusp_al_raw(rusp_al_ts, (long)strlen(rusp_al_ts));
        rusp_al_raw(frac, 4);
        RUSP_AL_LIT("\\",\\"level\\":\\"info\\",\\"pid\\":");
        rusp_al_num((long)getpid());
        RUSP_AL_LIT(",\\"request_id\\":");
        rusp_al_str(rid, rlen);
        RUSP_AL_LIT(",\\"method\\":");
        rusp_al_str(method, mlen);
        RUSP_AL_LIT(",\\"path\\":");
        rusp_al_str(path, plen);
        RUSP_AL_LIT(",\\"status\\":");
        rusp_al_num(status);
        RUSP_AL_LIT(",\\"duration_ms\\":");
        rusp_al_num(ms);
        if (qlen > 0) { RUSP_AL_LIT(",\\"query\\":"); rusp_al_str(query, qlen); }
        if (ulen >= 0) { RUSP_AL_LIT(",\\"user_agent\\":"); rusp_al_str(ua, ulen); }
        RUSP_AL_LIT("}\\n");
        if (!rusp_al_batch || rusp_al_len >= 32768) rusp_access_flush();
        return 0;
      }
    C

    ffi_func :rusp_access_log, [:str, :long, :str, :long, :long, :long, :str, :long, :str, :long, :str, :long], :long
    ffi_func :rusp_access_flush, [], :long
    ffi_func :rusp_access_batch, [:long], :long
  end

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
      v = ENV["RUSP_LOG_LEVEL"].to_s
      return level_from(v) unless v.empty?
      ENV["RUSP_ENV"] == "test" ? WARN : INFO
    end

    $rusp_log_level = Logging.default_level
    $rusp_log_json = ENV["RUSP_LOG_FORMAT"] == "json"
    $rusp_rid_prefix = ""
    $rusp_rid_seq = 0

    def self.level
      $rusp_log_level
    end

    def self.level=(l)
      $rusp_log_level = l.is_a?(Integer) ? l : level_from(l.to_s)
    end

    def self.json?
      $rusp_log_json
    end

    def self.json=(on)
      $rusp_log_json = on
    end

    #: (Integer) -> bool
    def self.enabled?(lvl)
      lvl >= $rusp_log_level
    end

    def self.timestamp
      Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end

    # The JSON field name "pid", spelled without that literal. A program
    # that converts Strings to Symbols anywhere (to_sym, a computed send)
    # makes Spinel count every String literal as a method name it may call,
    # and "pid" names Process.detach's Thread#pid: the literal alone linked
    # the threaded runtime (thread-local runtime state, a GC sweep thread)
    # into every Rusp app, ~15% of the request path's CPU.
    PID_KEY = ["p", "id"].join

    #: (Integer, String) -> void
    def self.write(lvl, msg)
      return if lvl < $rusp_log_level
      LogNative.rusp_access_flush # (request lines buffered before this one go first)
      # Telemetry: the line also goes to the shared log ring (the
      # dashboard's Logs page), and carries the current request id.
      rid = ""
      rid = Telemetry.log_line(lvl, msg) if $rusp_telemetry
      # No password=/token=/secret= values in any log line (an error's
      # context names the request target with its query string), telemetry
      # or not.
      msg = Telemetry.filter_secrets(msg)
      if $rusp_log_json
        h = { "time" => timestamp, "level" => NAMES[lvl].to_s, PID_KEY => Native.rusp_getpid, "msg" => msg }
        h["request_id"] = rid unless rid.empty?
        $stderr.write(JSON.generate(h) + "
")
      else
        tag = lvl == INFO ? "" : NAMES[lvl].to_s.upcase + " "
        tag = "[#{rid}] #{tag}" unless rid.empty?
        $stderr.write("#{Time.now.strftime("%H:%M:%S")} [rusp #{Native.rusp_getpid}] #{tag}#{msg}\n")
      end
    end

    # The id for one request: the client's X-Request-Id if it is a short
    # token of safe characters, else "<random per process>-<counter>".
    #: (Rusp::Request) -> String
    def self.request_id(req)
      return Telemetry.request_id if $rusp_telemetry && Telemetry.active? # telemetry hook: one id for logs and traces
      given = req["x-request-id"]
      return given if given && !given.empty? && given.size <= 128 && given.match?(/\A[A-Za-z0-9_.:\-]+\z/)
      if $rusp_rid_prefix.empty?
        $rusp_rid_prefix = SecureRandom.hex(4)
      end
      $rusp_rid_seq += 1
      $rusp_rid_prefix + "-" + $rusp_rid_seq.to_s(36)
    end

    # One line per request, text or JSON.
    #: (Rusp::Request, Rusp::Response, Integer, String) -> void
    def self.request(req, res, ms, rid)
      return if INFO < $rusp_log_level
      if $rusp_log_json
        q = req.query_string
        q = Telemetry.filter_secrets(q) unless q.empty?
        ua = req["user-agent"]
        m = req.request_method
        pth = req.path
        LogNative.rusp_access_log(m, m.bytesize, pth, pth.bytesize, res.status, ms, rid, rid.bytesize, q, q.bytesize,
                                  ua.nil? ? "" : ua, ua.nil? ? -1 : ua.bytesize)
      else
        write(INFO, "#{req.request_method} #{req.query_string.empty? ? req.target : req.path + "?" + Telemetry.filter_secrets(req.query_string)} -> #{res.status} (#{ms}ms) [#{rid}]")
      end
    end
  end

  # Rusp.logger.info("...") and friends, for app code.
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

  # In config/app.rb: Rusp.health_check "/healthz", body: "ok" -- or false.
  # database: true also runs SELECT 1 on every check (503 when it fails);
  # Rusp.health_probe(:name) { ... } adds probes (rusp/support/health).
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
  # HEALTHCHECK`): 200 once the app has booted and is serving; 503 with
  # the reason while a supervision group is failed (a crash loop past its
  # restart intensity, lib/rusp/server/supervision.rb), and while the
  # server drains before stopping (RUSP_DRAIN_DELAY_MS).
  class HealthController < Controller
    def show
      if $rusp_draining
        render plain: "DRAINING", status: 503
        return
      end
      bad = Supervision.health_failure
      if bad.empty?
        render plain: HEALTH[1].to_s
      else
        render plain: "FAILED: #{bad}", status: 503
      end
    end

    # Framework controllers write the dispatch `rusp build` generates for
    # app controllers (see Controller.rusp_action_id).
    def self.rusp_action_id(name)
      name == "show" ? 0 : -1
    end

    def rusp_action(id)
      id == 0 ? show : rusp_no_action(id)
    end
  end
  CONTROLLERS["Rusp::HealthController"] = HealthController

end
