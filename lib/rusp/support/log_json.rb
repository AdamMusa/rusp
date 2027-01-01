# JSON request logs formatted in C (RUSP_LOG_FORMAT=json), loaded by
# `rusp build` when the app asks for JSON logs: `config.log_format = :json`
# in a config file, or RUSP_LOG_FORMAT=json at build time. Without it the
# same lines are made in Ruby (rusp/support/logging), one Hash,
# JSON.generate and write(2) per request.
#
# Same fields, same order: time, level, pid, request_id, method, path,
# status, duration_ms, query (secrets filtered), user_agent. Strings are
# JSON-escaped, and malformed UTF-8 in a header becomes U+FFFD.
module Rusp
  # The JSON request log line, formatted in C: no Hash, no JSON.generate,
  # the timestamp prefix made once a second. With one event loop per
  # process the lines are kept in a buffer and written with one write(2)
  # per tick of the loop (10 a second under load), at 32 KB, before any
  # other log line and at exit; with several loops, each at once.
  module LogNative
    ffi_source <<~C
      #include <stdlib.h>
      #include <string.h>
      #include <time.h>
      #include <unistd.h>
      #include <errno.h>
      static char *rusp_al_buf = 0;
      static intptr_t rusp_al_len = 0, rusp_al_cap = 0, rusp_al_batch = -1;
      static time_t rusp_al_sec = (time_t)-1;
      static char rusp_al_ts[32];
      static void rusp_al_room(intptr_t n) {
        if (rusp_al_len + n <= rusp_al_cap) return;
        intptr_t cap = rusp_al_cap ? rusp_al_cap : 65536;
        while (cap < rusp_al_len + n) cap *= 2;
        char *b = realloc(rusp_al_buf, (size_t)cap);
        if (!b) return;
        rusp_al_buf = b; rusp_al_cap = cap;
      }
      static void rusp_al_raw(const char *s, intptr_t n) {
        rusp_al_room(n);
        if (rusp_al_len + n > rusp_al_cap) return;
        memcpy(rusp_al_buf + rusp_al_len, s, (size_t)n); rusp_al_len += n;
      }
      #define RUSP_AL_LIT(s) rusp_al_raw(s, (intptr_t)sizeof(s) - 1)
      static void rusp_al_num(intptr_t v) {
        char t[24]; int i = 24, neg = v < 0;
        uintptr_t u = neg ? (uintptr_t)(-v) : (uintptr_t)v;
        do { t[--i] = (char)('0' + u % 10); u /= 10; } while (u);
        if (neg) t[--i] = '-';
        rusp_al_raw(t + i, 24 - i);
      }
      /* A JSON string: quotes, backslashes and control bytes escaped;
         other bytes (UTF-8) as they are. */
      static void rusp_al_str(const char *s, intptr_t n) {
        static const char hex[] = "0123456789abcdef";
        rusp_al_room(n * 6 + 2);
        if (rusp_al_len + n * 6 + 2 > rusp_al_cap) return;
        char *o = rusp_al_buf + rusp_al_len;
        *o++ = '"';
        for (intptr_t i = 0; i < n; i++) {
          unsigned char c = (unsigned char)s[i];
          if (c >= 0x80) {
            /* UTF-8 as it is; a malformed sequence (header bytes are not
               checked as UTF-8) becomes U+FFFD, so the line stays JSON */
            intptr_t k = c >= 0xF0 && c <= 0xF4 ? 3 : c >= 0xE0 ? 2 : c >= 0xC2 && c <= 0xDF ? 1 : -1;
            if (c >= 0xF5) k = -1;
            intptr_t j = 1;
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
      intptr_t rusp_access_flush(void) {
        intptr_t off = 0;
        while (off < rusp_al_len) {
          ssize_t w = write(2, rusp_al_buf + off, (size_t)(rusp_al_len - off));
          if (w < 0 && errno == EINTR) continue;
          if (w <= 0) break; /* (a log that cannot be written is dropped, never waited on) */
          off += w;
        }
        rusp_al_len = 0;
        return off;
      }
      static void rusp_al_atexit(void) { rusp_access_flush(); }
      intptr_t rusp_access_log(const char *method, intptr_t mlen, const char *path, intptr_t plen, intptr_t status, intptr_t ms,
                           const char *rid, intptr_t rlen, const char *query, intptr_t qlen, const char *ua, intptr_t ulen) {
        if (rusp_al_batch < 0) {
          /* Buffered when each process runs one event loop (RUSP_THREADS
             unset or 1): the loop's tick writes the lines, and so does any
             other log line and the process's exit. With several loops
             sharing this buffer, each line is written at once. */
          const char *t = getenv("RUSP_THREADS");
          rusp_al_batch = (!t || !t[0] || (t[0] == '1' && !t[1])) ? 1 : 0;
          if (rusp_al_batch) atexit(rusp_al_atexit);
        }
        struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
        if (ts.tv_sec != rusp_al_sec) {
          struct tm tm; gmtime_r(&ts.tv_sec, &tm);
          strftime(rusp_al_ts, sizeof rusp_al_ts, "%Y-%m-%dT%H:%M:%S.", &tm);
          rusp_al_sec = ts.tv_sec;
        }
        intptr_t msec = ts.tv_nsec / 1000000;
        char frac[5] = { (char)('0' + msec / 100), (char)('0' + msec / 10 % 10), (char)('0' + msec % 10), 'Z', 0 };
        RUSP_AL_LIT("{\\"time\\":\\"");
        rusp_al_raw(rusp_al_ts, (intptr_t)strlen(rusp_al_ts));
        rusp_al_raw(frac, 4);
        RUSP_AL_LIT("\\",\\"level\\":\\"info\\",\\"pid\\":");
        rusp_al_num((intptr_t)getpid());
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
  end

  module Logging
    class << self
      alias_method :rusp_ruby_request, :request
      alias_method :rusp_ruby_write, :write
    end

    #: (Rusp::Request, Rusp::Response, Integer, String) -> void
    def self.request(req, res, ms, rid)
      return rusp_ruby_request(req, res, ms, rid) unless $rusp_log_json
      return if INFO < $rusp_log_level
      q = req.query_string
      q = Telemetry.filter_secrets(q) unless q.empty?
      ua = req["user-agent"]
      m = req.request_method
      pth = req.path
      LogNative.rusp_access_log(m, m.bytesize, pth, pth.bytesize, res.status, ms, rid, rid.bytesize, q, q.bytesize,
                                ua.nil? ? "" : ua, ua.nil? ? -1 : ua.bytesize)
      nil
    end

    # Request lines buffered before another line go out first.
    #: (Integer, String) -> void
    def self.write(lvl, msg)
      LogNative.rusp_access_flush
      rusp_ruby_write(lvl, msg)
    end
  end

  class EventLoop
    alias_method :rusp_tick_without_log, :tick

    # The tick (ten times a second while busy) writes the buffered lines.
    def tick(now)
      LogNative.rusp_access_flush
      rusp_tick_without_log(now)
    end
    private :tick
  end
end
