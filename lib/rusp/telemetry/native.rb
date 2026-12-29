# Rusp::TelemetryNative -- the C half of Rusp's telemetry (see
# rusp/telemetry). Its own module and ffi_source block, so the shared
# Rusp::Native glue is untouched.
#
# Memory: one anonymous MAP_SHARED mapping created in the master before
# any fork, holding one fixed-layout *slot* per process (every worker, the
# job runner, the master). A process writes only its own slot, so the hot
# path takes no locks and no atomics; a reader (the worker serving the
# dashboard, the exporter) walks every slot and merges. Multi-field ring
# records carry a sequence number (odd while being written) so a reader
# skips a record it caught half-written. A worker that restarts gets its
# old slot back: counters and time series survive it.
#
# Per slot: process info and counters, a per-second ring (one hour) and a
# per-minute ring (one day) of request/job/db/cable/cache counts with a
# latency histogram, per-route stats with a sqrt(2)-step latency
# histogram, SQL fingerprints, app metric series, two trace rings (sampled,
# and errors/slow ones), recent requests, log lines, grouped errors and
# WebSocket stream subscriber counts.
#
# Readers get merged views as text: records separated by \x1e, fields by
# \x1f (text written into the slots never contains either byte).
module Rusp
  module TelemetryNative
    ffi_source <<-C
      #include <sys/types.h>
      #include <inttypes.h>
      #include <sys/mman.h>
      #include <sys/time.h>
      #include <sys/resource.h>
      #include <sys/utsname.h>
      #include <stdint.h>
      #include <stddef.h>
      #include <string.h>
      #include <stdlib.h>
      #include <stdio.h>
      #include <stdarg.h>
      #include <math.h>
      #include <time.h>
      #include <unistd.h>
      #include <signal.h>
      #include <errno.h>
      #include <fcntl.h>
      #ifdef __APPLE__
      #include <mach/mach.h>
      #include <mach/mach_vm.h>
      #include <mach/shared_region.h>
      #endif

      #define TM_MAGIC 0x31544d5446ULL
      #define TM_SEC 3600
      #define TM_MIN 1440
      #define TM_HB 24
      #define TM_FB 80
      #define TM_MB 96
      #define TM_ROUTES 256
      #define TM_SQLS 128
      #define TM_SERIES 256
      #define TM_TRACES 48
      #define TM_KEEP 32
      #define TM_SPANS 32
      #define TM_RECENT 128
      #define TM_LOGS 256
      #define TM_ERRS 64
      #define TM_STREAMS 128
      #define TM_STACK 16
      #define TM_RS "\\x1e"
      #define TM_US "\\x1f"

      typedef struct {
        int64_t t;
        uint32_t req, err5, err4, jobs_ok, jobs_fail, db_n, ws_in, bcast, hit, miss, mail, renders;
        uint64_t dur_us, db_us;
        uint32_t hist[TM_HB];
      } tm_tick;

      typedef struct {
        uint64_t hash;
        char verb[8]; char pattern[104]; char action[80];
        uint64_t count, err4, err5, sum_us, max_us, min_us;
        uint32_t h[TM_FB];
      } tm_route;

      typedef struct { uint64_t hash, count, rows, sum_us, max_us; char text[216]; } tm_sql;

      typedef struct {
        uint64_t hash; int32_t metric; int32_t pad; char tags[96];
        uint64_t count; double sum, min, max, last; int64_t last_us;
        uint32_t h[TM_MB];
      } tm_series;

      typedef struct {
        uint8_t kind, err; uint16_t parent; uint32_t start_us; uint32_t dur_us; char text[116];
      } tm_span;

      typedef struct {
        uint64_t seq;
        int64_t wall_us;
        uint8_t tid[16];
        uint64_t span_id, parent_id;
        uint32_t dur_us; uint16_t status; uint8_t kind, flags;
        uint16_t nspans, dropped; uint32_t pid;
        char method[8]; char path[112]; char route[96]; char name[64]; char rid[64]; char error[160];
        tm_span spans[TM_SPANS];
      } tm_trace;

      typedef struct {
        uint64_t seq; int64_t wall_us; uint32_t dur_us; uint16_t status; uint8_t kind, flags;
        uint8_t tid[16]; char method[8]; char path[112]; int32_t route; int32_t pad;
      } tm_recent;

      typedef struct { uint64_t seq; int64_t wall_us; int32_t level; int32_t pid; char rid[48]; char msg[200]; } tm_log;

      typedef struct {
        uint64_t seq, hash, count; int64_t first_us, last_us;
        uint8_t tid[16]; char cls[64]; char msg[200]; char where[96]; char bt[1200];
      } tm_err;

      typedef struct { uint64_t hash; int64_t subs; uint64_t msgs; char name[96]; } tm_stream;

      typedef struct {
        int64_t pid, kind, idx, started_us, heartbeat_us, rss, cpu_user_us, cpu_sys_us, restarts, priv;
        int64_t req, err5, err4, ws_open, ws_connects, ws_disconnects, ws_msgs, ws_subs, bcast, hit, miss,
                mails, jobs_enq, jobs_ok, jobs_fail, jobs_retry, db_n, db_us, renders, render_us, kept;
        int64_t status[6];
        int64_t cur_sec; /* the second the per-second ring was last written for (not yet folded into minutes) */
        uint64_t trace_seq, keep_seq, recent_seq, log_seq, err_seq;
        tm_tick sec[TM_SEC];
        tm_tick min[TM_MIN];
        tm_route routes[TM_ROUTES];
        tm_sql sqls[TM_SQLS];
        tm_series series[TM_SERIES];
        tm_trace traces[TM_TRACES];
        tm_trace keep[TM_KEEP];
        tm_recent recent[TM_RECENT];
        tm_log logs[TM_LOGS];
        tm_err errs[TM_ERRS];
        tm_stream streams[TM_STREAMS];
      } tm_slot;

      typedef struct { uint64_t magic; int64_t nslots, nworkers, created_us, master_pid; int64_t pad[3]; } tm_head;

      static char *tm_base = 0;
      static tm_slot *tm_me = 0;
      static int64_t tm_nslots = 0, tm_nworkers = 0;
      static double tm_rate = 0.1;
      static int64_t tm_slow_us = 500000;
      static _Thread_local uint64_t tm_rng = 0x9E3779B97F4A7C15ULL;
      /* The request being traced and the filter's output: per thread, since
         a process's event loops run in parallel threads (RUSP_THREADS), and
         a shared tm_out let one thread's log line overwrite -- or realloc
         from under -- another's (a heap use-after-free in tm_redact). The
         shared-memory slot and rings above stay per process. */
      static _Thread_local tm_trace tm_cur;
      static _Thread_local int tm_active = 0, tm_sampled = 0;
      static _Thread_local int64_t tm_t0 = 0;
      static _Thread_local int tm_stack[TM_STACK];
      static _Thread_local int tm_depth = 0;
      static _Thread_local int tm_route_idx = -1;
      static _Thread_local int64_t tm_last_dur = 0;
      static int64_t tm_wall_off = 0; /* wall clock = monotonic + this (refreshed every second) */
      static _Thread_local int tm_hdr_done = 0;      /* the request's header block was read (traceparent, X-Request-Id) */
      static _Thread_local int tm_ids = 0;           /* trace and span ids drawn (lazily: only kept traces need them) */
      static int tm_unmatched = -1;    /* route-table index of "(unmatched)" */
      static tm_tick *tm_sec_tick(int64_t sec);
      static _Thread_local char *tm_out = 0;
      static _Thread_local size_t tm_out_len = 0, tm_out_cap = 0;

      /* Monotonic microseconds. On macOS mach_absolute_time is a register
         read (clock_gettime costs several times more), and the hot path
         reads the clock two or three times per request. */
      #ifdef __APPLE__
      #include <mach/mach_time.h>
      static uint64_t tm_tb_numer = 0, tm_tb_denom = 1;
      static int64_t tm_mono_us(void) {
        if (!tm_tb_numer) { mach_timebase_info_data_t tb; mach_timebase_info(&tb); tm_tb_denom = (uint64_t)tb.denom * 1000; tm_tb_numer = tb.numer; }
        return (int64_t)(mach_absolute_time() * tm_tb_numer / tm_tb_denom);
      }
      #else
      static int64_t tm_mono_us(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
      }
      #endif
      static int64_t tm_wall_us(void) {
        struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
        return (int64_t)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
      }
      static void tm_seed(void);
      static _Thread_local int tm_rng_seeded = 0; /* (a thread other than the one that ran tm_seed) */
      static uint64_t tm_rand(void) {
        if (!tm_rng_seeded) { tm_rng_seeded = 1; tm_seed(); }
        uint64_t x = tm_rng; x ^= x >> 12; x ^= x << 25; x ^= x >> 27; tm_rng = x;
        return x * 0x2545F4914F6CDD1DULL;
      }
      static void tm_seed(void) {
        tm_rng_seeded = 1;
        tm_rng ^= (uint64_t)tm_wall_us() * 0x9E3779B97F4A7C15ULL ^ ((uint64_t)getpid() << 32);
        if (!tm_rng) tm_rng = 1;
        int fd = open("/dev/urandom", O_RDONLY);
        if (fd >= 0) { uint64_t r = 0; if (read(fd, &r, sizeof r) == (ssize_t)sizeof r) tm_rng ^= r; close(fd); }
        if (!tm_rng) tm_rng = 1;
        tm_rand();
      }
      static uint64_t tm_fnv(const char *s, size_t n, uint64_t h) {
        if (!h) h = 1469598103934665603ULL;
        for (size_t i = 0; i < n; i++) { h ^= (unsigned char)s[i]; h *= 1099511628211ULL; }
        return h ? h : 1;
      }
      static tm_slot *tm_slot_at(int64_t i) {
        return (tm_slot *)(tm_base + 4096 + (size_t)i * sizeof(tm_slot));
      }
      static void tm_wbegin(uint64_t *seq) { __atomic_store_n(seq, *seq | 1, __ATOMIC_RELEASE); __atomic_thread_fence(__ATOMIC_SEQ_CST); }
      static void tm_wend(uint64_t *seq) { __atomic_thread_fence(__ATOMIC_SEQ_CST); __atomic_store_n(seq, (*seq | 1) + 1, __ATOMIC_RELEASE); }
      /* Copies a record a writer may be updating; 0 if it was mid-write. */
      static int tm_snap(void *dst, const void *src, size_t n) {
        uint64_t s1 = __atomic_load_n((const uint64_t *)src, __ATOMIC_ACQUIRE);
        if (s1 & 1) return 0;
        memcpy(dst, src, n);
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        uint64_t s2 = __atomic_load_n((const uint64_t *)src, __ATOMIC_ACQUIRE);
        return s1 == s2 && s1 != 0;
      }

      /* Text into a fixed field: valid UTF-8 only (invalid bytes become
         '?', a cut never splits a character), no record/field separators,
         control characters as spaces (newlines kept when keep_nl). */
      static void tm_copy(char *dst, size_t cap, const char *src, size_t len, int keep_nl) {
        size_t o = 0, i = 0;
        if (!src) len = 0;
        while (i < len && o + 1 < cap) {
          unsigned char c = (unsigned char)src[i];
          if (c < 0x80) {
            if (c == '\\n' && keep_nl) dst[o++] = '\\n';
            else if (c < 0x20 || c == 0x7f) dst[o++] = ' ';
            else dst[o++] = (char)c;
            i++; continue;
          }
          int n = (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 0;
          int ok = n > 0 && i + n <= len;
          for (int k = 1; ok && k < n; k++) if (((unsigned char)src[i + k] & 0xC0) != 0x80) ok = 0;
          if (ok && n == 2 && c < 0xC2) ok = 0;
          if (!ok) { dst[o++] = '?'; i++; continue; }
          if (o + n >= cap) break;
          memcpy(dst + o, src + i, n); o += n; i += n;
        }
        dst[o] = 0;
      }

      /* ---- secret filtering ------------------------------------------------ */
      static const char *tm_secret_words[] = { "password", "passwd", "secret", "token", "authorization", "api_key",
                                              "apikey", "api-key", "cookie", "session", "credential", "private_key", "otp", "signature", 0 };
      static int tm_lower(int c) { return c >= 'A' && c <= 'Z' ? c + 32 : c; }
      static int tm_word_char(int c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'; }
      static int tm_hex_char(int c) { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F'); }
      /* Can a key word start at s[i]? After a non-letter, at a camelCase
         hump ("accessToken", "clientSecret") or after a percent escape
         ("user%5Bpassword%5D=", as browsers send brackets in a query). */
      static int tm_word_start(const char *s, size_t i) {
        if (i == 0) return 1;
        int p = (unsigned char)s[i - 1], c = (unsigned char)s[i];
        if (!((p >= 'a' && p <= 'z') || (p >= 'A' && p <= 'Z'))) return 1;
        if (c >= 'A' && c <= 'Z' && p >= 'a' && p <= 'z') return 1;
        return i >= 3 && s[i - 3] == '%' && tm_hex_char((unsigned char)s[i - 2]) && tm_hex_char(p);
      }
      /* Writes `s` to `out` (cap bytes) with the value of every key=value,
         key: value, "key":"value" whose key names a secret replaced by
         [FILTERED]. Answers the length written. */
      static size_t tm_redact(const char *s, size_t n, char *out, size_t cap) {
        size_t o = 0, i = 0;
        while (i < n && o + 1 < cap) {
          int hit = -1;
          if (tm_word_char((unsigned char)s[i]) && tm_word_start(s, i)) {
            for (int w = 0; tm_secret_words[w]; w++) {
              const char *word = tm_secret_words[w]; size_t wl = strlen(word), k = 0;
              while (k < wl && i + k < n && tm_lower((unsigned char)s[i + k]) == word[k]) k++;
              /* a longer word is another word: "AuthorizationNotPerformed: ..."
                 (an exception's class in a log line) or "tokenizer=" name no secret */
              if (k == wl && !(i + wl < n && ((s[i + wl] >= 'a' && s[i + wl] <= 'z') || (s[i + wl] >= 'A' && s[i + wl] <= 'Z')))) { hit = w; break; }
            }
          }
          if (hit < 0) { out[o++] = s[i++]; continue; }
          /* the rest of the key name, a closing quote, spaces, then = or : */
          size_t j = i;
          while (j < n && tm_word_char((unsigned char)s[j])) j++;
          size_t key_end = j;
          if (j < n && (s[j] == '"' || s[j] == '\\'')) j++;
          if (j < n && s[j] == ']') j++;
          else if (j + 2 < n && s[j] == '%' && s[j + 1] == '5' && (s[j + 2] == 'D' || s[j + 2] == 'd')) j += 3;
          while (j < n && s[j] == ' ') j++;
          if (j >= n || (s[j] != '=' && s[j] != ':')) {
            while (i < key_end && o + 1 < cap) out[o++] = s[i++];
            continue;
          }
          j++;
          while (j < n && s[j] == ' ') j++;
          size_t vstart = j;
          char q = 0;
          if (j < n && (s[j] == '"' || s[j] == '\\'')) { q = s[j]; j++; vstart = j; }
          size_t vend = j;
          if (q) { while (vend < n && s[vend] != q) vend++; }
          else if (!strcmp(tm_secret_words[hit], "authorization") || !strcmp(tm_secret_words[hit], "cookie")) { while (vend < n && s[vend] != '\\n' && s[vend] != '\\r') vend++; }
          else { while (vend < n && s[vend] != '&' && s[vend] != ' ' && s[vend] != ',' && s[vend] != ';' && s[vend] != '\\n' && s[vend] != ')' && s[vend] != '}') vend++; }
          /* copy the key and separator, then the marker */
          while (i < vstart && o + 1 < cap) out[o++] = s[i++];
          const char *mark = "[FILTERED]";
          for (size_t k = 0; mark[k] && o + 1 < cap; k++) out[o++] = mark[k];
          i = vend;
        }
        out[o] = 0;
        return o;
      }
      static void tm_copy_redacted(char *dst, size_t cap, const char *src, size_t len, int keep_nl) {
        char tmp[2048];
        if (!src) { dst[0] = 0; return; }
        if (len > sizeof tmp - 64) len = sizeof tmp - 64;
        size_t n = tm_redact(src, len, tmp, sizeof tmp);
        tm_copy(dst, cap, tmp, n, keep_nl);
      }

      /* ---- histograms ------------------------------------------------------ */
      /* sqrt(2) steps: bucket k holds [2^(k/2), 2^((k+1)/2)). */
      static int tm_fb_index(uint64_t v, int nb) {
        if (v < 1) return 0;
        int e = 63 - __builtin_clzll(v);
        uint64_t b = 1ULL << e;
        int half = e < 50 ? (v - b) * 1000 >= b * 414 : (v - b) >= b / 1000 * 414;
        int k = 2 * e + half;
        return k >= nb ? nb - 1 : k;
      }
      static double tm_fb_lo(int k) { return k == 0 ? 0.0 : pow(2.0, k / 2.0); }
      static double tm_fb_hi(int k) { return pow(2.0, (k + 1) / 2.0); }
      /* Factor-2 steps from 16 us for the per-second rings. */
      static int tm_hb_index(uint64_t us) {
        if (us < 16) return 0;
        int k = 64 - __builtin_clzll(us / 16);
        return k >= TM_HB ? TM_HB - 1 : k;
      }
      static double tm_hb_lo(int k) { return k == 0 ? 0.0 : 16.0 * (double)(1ULL << (k - 1)); }
      static double tm_hb_hi(int k) { return 16.0 * (double)(1ULL << k); }

      /* q-quantile of merged counts, interpolated inside the bucket and
         clamped to the observed [minv, maxv]. */
      static double tm_pct_fb(const uint64_t *h, int nb, uint64_t total, double q, double scale, double minv, double maxv) {
        if (!total) return 0.0;
        double rank = q * (double)total; if (rank < 1) rank = 1;
        uint64_t cum = 0;
        for (int k = 0; k < nb; k++) {
          if (!h[k]) continue;
          if ((double)(cum + h[k]) >= rank) {
            double lo = tm_fb_lo(k) / scale, hi = tm_fb_hi(k) / scale;
            if (lo < minv) lo = minv;
            if (hi > maxv) hi = maxv;
            if (hi < lo) hi = lo;
            double f = (rank - (double)cum) / (double)h[k];
            return lo + f * (hi - lo);
          }
          cum += h[k];
        }
        return maxv;
      }
      static double tm_pct_hb(const uint64_t *h, uint64_t total, double q) {
        if (!total) return 0.0;
        double rank = q * (double)total; if (rank < 1) rank = 1;
        uint64_t cum = 0;
        for (int k = 0; k < TM_HB; k++) {
          if (!h[k]) continue;
          if ((double)(cum + h[k]) >= rank) {
            double f = (rank - (double)cum) / (double)h[k];
            return tm_hb_lo(k) + f * (tm_hb_hi(k) - tm_hb_lo(k));
          }
          cum += h[k];
        }
        return tm_hb_hi(TM_HB - 1);
      }

      /* ---- output buffer --------------------------------------------------- */
      static void tm_out_reset(void) {
        if (!tm_out) { tm_out_cap = 65536; tm_out = malloc(tm_out_cap); }
        tm_out_len = 0; if (tm_out) tm_out[0] = 0;
      }
      static void tm_put(const char *fmt, ...) {
        if (!tm_out) return;
        for (;;) {
          va_list ap; va_start(ap, fmt);
          int n = vsnprintf(tm_out + tm_out_len, tm_out_cap - tm_out_len, fmt, ap);
          va_end(ap);
          if (n < 0) return;
          if (tm_out_len + (size_t)n < tm_out_cap) { tm_out_len += (size_t)n; return; }
          size_t nc = tm_out_cap * 2; while (nc < tm_out_len + (size_t)n + 1) nc *= 2;
          char *p = realloc(tm_out, nc); if (!p) return;
          tm_out = p; tm_out_cap = nc;
        }
      }
      static void tm_hex(const uint8_t *b, int n, char *out) {
        static const char *x = "0123456789abcdef";
        for (int i = 0; i < n; i++) { out[2 * i] = x[b[i] >> 4]; out[2 * i + 1] = x[b[i] & 15]; }
        out[2 * n] = 0;
      }
      static int tm_unhex(const char *s, int n, uint8_t *out) {
        for (int i = 0; i < n; i++) {
          int v = 0;
          for (int k = 0; k < 2; k++) {
            char c = s[2 * i + k]; int d;
            if (c >= '0' && c <= '9') d = c - '0'; else if (c >= 'a' && c <= 'f') d = c - 'a' + 10;
            else if (c >= 'A' && c <= 'F') d = c - 'A' + 10; else return 0;
            v = v * 16 + d;
          }
          out[i] = (uint8_t)v;
        }
        return 1;
      }

      /* ---- setup ----------------------------------------------------------- */
      /* Maps the shared region (master, before any fork): one slot per
         worker, one for the job runner, one for the master. */
      void *rusp_shared_map(const char *tag, size_t n, int *fresh); /* native.rb */
      intptr_t rusp_tm_create(intptr_t nworkers) {
        if (tm_base) return 1;
        if (nworkers < 0) nworkers = 0;
        if (nworkers > 256) nworkers = 256;
        int64_t nslots = nworkers + 2;
        size_t size = 4096 + (size_t)nslots * sizeof(tm_slot);
        int fresh = 1;
        void *p = rusp_shared_map("tm", size, &fresh);
        if (!p) return 0;
        tm_base = (char *)p;
        tm_head *h = (tm_head *)tm_base;
        if (!fresh) { /* (a process of the lean master: the region is set up; Telemetry.forked takes its slot) */
          tm_nslots = h->nslots; tm_nworkers = h->nworkers;
          tm_me = tm_slot_at(tm_nslots - 1);
          tm_wall_off = tm_wall_us() - tm_mono_us();
          tm_seed();
          return 1;
        }
        h->magic = TM_MAGIC; h->nslots = nslots; h->nworkers = nworkers;
        h->created_us = tm_wall_us(); h->master_pid = getpid();
        tm_nslots = nslots; tm_nworkers = nworkers;
        tm_me = tm_slot_at(nslots - 1);
        tm_me->pid = getpid(); tm_me->kind = 3; tm_me->idx = -2; tm_me->started_us = h->created_us;
        tm_wall_off = tm_wall_us() - tm_mono_us();
        tm_seed();
        return 1;
      }
      intptr_t rusp_tm_slot_size(void) { return (intptr_t)sizeof(tm_slot); }

      /* In a forked child: take over the slot of worker `idx` (-1: the job
         runner). The slot's previous owner, if any, has died. */
      intptr_t rusp_tm_attach(intptr_t idx) {
        if (!tm_base) return 0;
        int64_t s;
        if (idx < 0) s = tm_nworkers;
        else s = tm_nworkers > 0 ? idx % tm_nworkers : tm_nslots - 1;
        tm_me = tm_slot_at(s);
        int64_t pid = getpid();
        if (tm_me->pid != 0 && tm_me->pid != pid) tm_me->restarts++;
        tm_me->pid = pid; tm_me->kind = idx < 0 ? 2 : 1; tm_me->idx = idx;
        tm_me->priv = 0; /* (this process's own, at its first sample) */
        tm_me->started_us = tm_wall_us(); tm_me->heartbeat_us = tm_me->started_us;
        tm_wall_off = tm_wall_us() - tm_mono_us();
        tm_active = 0; tm_depth = 0;
        tm_seed();
        return s;
      }

      intptr_t rusp_tm_config(double rate, intptr_t slow_us) {
        tm_rate = rate < 0 ? 0 : rate > 1 ? 1 : rate;
        tm_slow_us = slow_us > 0 ? slow_us : 500000;
        return 1;
      }

      /* The resident memory only this process holds: RSS counts every page a
         process has in memory, also those it shares with its master since
         the fork (copy-on-write) and with the other workers, so the RSS of
         the processes added up counts the shared pages once per process.
         macOS: the regions' pages as top(1) counted its RPRVT -- a private
         region's resident pages, and of a copy-on-write region still shared
         the pages this process has copied. Linux: smaps_rollup's
         Private_Clean + Private_Dirty, else statm's resident less shared.
         -1 when it cannot be read. */
      static int64_t tm_private_bytes(void) {
      #ifdef __APPLE__
        mach_vm_address_t a = 0;
        mach_vm_size_t sz = 0;
        int64_t prv = 0, ps = (int64_t)vm_page_size;
        for (int n = 0; n < 100000; n++) {
          vm_region_extended_info_data_t e;
          mach_msg_type_number_t cnt = VM_REGION_EXTENDED_INFO_COUNT;
          mach_port_t obj = MACH_PORT_NULL;
          if (mach_vm_region(mach_task_self(), &a, &sz, VM_REGION_EXTENDED_INFO, (vm_region_info_t)&e, &cnt, &obj) != KERN_SUCCESS) break;
          /* (the system's shared library cache is every process's: not this one's) */
          int shlib = a >= SHARED_REGION_BASE && a < SHARED_REGION_BASE + SHARED_REGION_SIZE;
          if (!shlib) {
            if (e.share_mode == SM_PRIVATE || e.share_mode == SM_PRIVATE_ALIASED || e.share_mode == SM_LARGE_PAGE ||
                (e.share_mode == SM_COW && e.ref_count == 1)) prv += (int64_t)e.pages_resident * ps;
            else if (e.share_mode == SM_COW) prv += (int64_t)e.pages_shared_now_private * ps;
          }
          a += sz;
        }
        return prv;
      #else
        FILE *f = fopen("/proc/self/smaps_rollup", "r");
        if (f) {
          char line[256];
          int64_t kb = 0, v = 0;
          int seen = 0;
          while (fgets(line, sizeof line, f)) {
            if (sscanf(line, "Private_Clean: %" SCNd64, &v) == 1 || sscanf(line, "Private_Dirty: %" SCNd64, &v) == 1) { kb += v; seen++; }
          }
          fclose(f);
          if (seen > 0) return kb * 1024;
        }
        f = fopen("/proc/self/statm", "r");
        if (!f) return -1;
        intptr_t pages = 0, res = 0, shr = 0;
        int got = fscanf(f, "%" SCNdPTR " %" SCNdPTR " %" SCNdPTR, &pages, &res, &shr);
        fclose(f);
        return got == 3 ? (int64_t)(res - shr) * sysconf(_SC_PAGESIZE) : -1;
      #endif
      }
      static int tm_priv_every;

      /* CPU time, resident memory and a heartbeat for this process. */
      intptr_t rusp_tm_sample(void) {
        if (!tm_me) return 0;
        struct rusage ru;
        if (getrusage(RUSAGE_SELF, &ru) == 0) {
          tm_me->cpu_user_us = (int64_t)ru.ru_utime.tv_sec * 1000000 + ru.ru_utime.tv_usec;
          tm_me->cpu_sys_us = (int64_t)ru.ru_stime.tv_sec * 1000000 + ru.ru_stime.tv_usec;
        }
      #ifdef __APPLE__
        mach_task_basic_info_data_t info; mach_msg_type_number_t cnt = MACH_TASK_BASIC_INFO_COUNT;
        if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO, (task_info_t)&info, &cnt) == KERN_SUCCESS)
          tm_me->rss = (int64_t)info.resident_size;
      #else
        FILE *f = fopen("/proc/self/statm", "r");
        if (f) { intptr_t a = 0, b = 0; if (fscanf(f, "%" SCNdPTR " %" SCNdPTR, &a, &b) == 2) tm_me->rss = (int64_t)b * sysconf(_SC_PAGESIZE); fclose(f); }
      #endif
        /* (a walk of the process's regions: every fifth sample) */
        if (tm_priv_every-- <= 0 || tm_me->priv == 0) { tm_me->priv = tm_private_bytes(); tm_priv_every = 4; }
        tm_me->heartbeat_us = tm_wall_us();
        tm_wall_off = tm_me->heartbeat_us - tm_mono_us();
        tm_sec_tick(tm_me->heartbeat_us / 1000000);
        return 1;
      }

      /* ---- the time-series rings ----------------------------------------------------- */
      static void tm_tick_add(tm_tick *d, const tm_tick *k) {
        d->req += k->req; d->err5 += k->err5; d->err4 += k->err4; d->jobs_ok += k->jobs_ok; d->jobs_fail += k->jobs_fail;
        d->db_n += k->db_n; d->ws_in += k->ws_in; d->bcast += k->bcast; d->hit += k->hit; d->miss += k->miss;
        d->mail += k->mail; d->renders += k->renders; d->dur_us += k->dur_us; d->db_us += k->db_us;
        for (int b = 0; b < TM_HB; b++) d->hist[b] += k->hist[b];
      }
      /* Second `s` is over: add it to its minute (the per-minute ring is
         written once a second, not once per event). */
      static void tm_fold(tm_slot *m, int64_t s) {
        tm_tick *k = &m->sec[s % TM_SEC];
        if (k->t != s) return;
        int64_t t = s / 60 * 60;
        tm_tick *d = &m->min[(t / 60) % TM_MIN];
        if (d->t != t) { memset(d, 0, sizeof *d); d->t = t; }
        tm_tick_add(d, k);
      }
      /* This process's tick for second `sec` (wall clock). */
      static tm_tick *tm_sec_tick(int64_t sec) {
        tm_slot *m = tm_me;
        if (m->cur_sec != sec) {
          if (m->cur_sec && m->cur_sec < sec) tm_fold(m, m->cur_sec);
          m->cur_sec = sec;
        }
        tm_tick *k = &m->sec[sec % TM_SEC];
        if (k->t != sec) { memset(k, 0, sizeof *k); k->t = sec; }
        return k;
      }
      static int64_t tm_now_sec(void) { return (tm_mono_us() + tm_wall_off) / 1000000; }
      #define TM_BUMP(field, v) do { if (tm_me) { tm_sec_tick(tm_now_sec())->field += (v); } } while (0)

      /* ---- traces and spans ------------------------------------------------------- */
      /* The value of header `name` (lower case) in a raw header block, one
         line at a time; -1 if absent. */
      static int tm_hdr(const char *h, intptr_t n, const char *name, const char **val) {
        size_t nl = strlen(name);
        const char *p = h, *end = h + n;
        while (p < end) {
          const char *e = memchr(p, '\\n', (size_t)(end - p));
          if (!e) e = end;
          if ((size_t)(e - p) > nl && p[nl] == ':' && tm_lower((unsigned char)p[0]) == name[0]) {
            size_t k = 1; while (k < nl && tm_lower((unsigned char)p[k]) == name[k]) k++;
            if (k == nl) {
              const char *v = p + nl + 1; while (v < e && (*v == ' ' || *v == '\\t')) v++;
              const char *ve = e; while (ve > v && (ve[-1] == '\\r' || ve[-1] == ' ')) ve--;
              *val = v; return (int)(ve - v);
            }
          }
          p = e + 1;
        }
        return -1;
      }
      static void tm_begin_trace(int kind) {
        int64_t now = tm_mono_us();
        tm_cur.kind = (uint8_t)kind; tm_cur.flags = 0; tm_cur.nspans = 0; tm_cur.dropped = 0; tm_cur.status = 0;
        tm_cur.parent_id = 0; tm_cur.error[0] = 0; tm_cur.rid[0] = 0; tm_cur.route[0] = 0; tm_cur.name[0] = 0;
        tm_cur.path[0] = 0; tm_cur.method[0] = 0;
        tm_cur.wall_us = now + tm_wall_off;
        tm_t0 = now;
        tm_depth = 0;
        tm_route_idx = -1;
        tm_active = 1;
        tm_hdr_done = kind != 1;
        tm_ids = 0;
        tm_sampled = tm_rate >= 1.0 || (tm_rate > 0 && (double)(tm_rand() >> 11) / 9007199254740992.0 < tm_rate);
      }
      /* A request parked mid-way (lib/rusp/server/park.rb): its trace in
         progress is set aside while other requests run, and put back when
         it resumes. */
      typedef struct {
        tm_trace cur; int64_t t0; int stack[TM_STACK];
        int depth, route_idx, active, sampled, hdr_done, ids;
      } tm_parked;
      intptr_t rusp_tm_park_save(void) {
        if (!tm_active) return 0;
        tm_parked *p = (tm_parked *)malloc(sizeof *p);
        if (!p) return 0;
        memcpy(&p->cur, &tm_cur, sizeof tm_cur);
        memcpy(p->stack, tm_stack, sizeof tm_stack);
        p->t0 = tm_t0; p->depth = tm_depth; p->route_idx = tm_route_idx; p->active = tm_active;
        p->sampled = tm_sampled; p->hdr_done = tm_hdr_done; p->ids = tm_ids;
        tm_active = 0;
        return (intptr_t)(intptr_t)p;
      }
      intptr_t rusp_tm_park_restore(intptr_t h) {
        tm_parked *p = (tm_parked *)(intptr_t)h;
        if (!p) { tm_active = 0; return 0; }
        memcpy(&tm_cur, &p->cur, sizeof tm_cur);
        memcpy(tm_stack, p->stack, sizeof tm_stack);
        tm_t0 = p->t0; tm_depth = p->depth; tm_route_idx = p->route_idx; tm_active = p->active;
        tm_sampled = p->sampled; tm_hdr_done = p->hdr_done; tm_ids = p->ids;
        free(p);
        return 1;
      }
      /* The trace and span ids, drawn on first need. */
      static void tm_need_ids(void) {
        if (tm_ids) return;
        tm_ids = 1;
        uint64_t a = tm_rand(), b = tm_rand();
        memcpy(tm_cur.tid, &a, 8); memcpy(tm_cur.tid + 8, &b, 8);
        tm_cur.span_id = tm_rand();
      }
      /* The request id: the client's X-Request-Id, else the trace id. */
      static const char *tm_rid_now(void) {
        tm_need_ids();
        if (!tm_cur.rid[0]) tm_hex(tm_cur.tid, 16, tm_cur.rid);
        return tm_cur.rid;
      }
      /* Raw bytes into a fixed field (cleaned when read back). */
      static void tm_raw(char *dst, size_t cap, const char *src, size_t len) {
        if (!src) { dst[0] = 0; return; }
        if (len > cap - 1) len = cap - 1;
        memcpy(dst, src, len); dst[len] = 0;
      }
      /* A field written raw, made valid UTF-8 without separators for output. */
      static const char *tm_cl(char *buf, size_t cap, const char *src) {
        tm_copy(buf, cap, src, strnlen(src, cap - 1), 0);
        return buf;
      }
      /* kind 5 (cache keys) and 9 (custom spans) carry user text: filtered;
         the rest (actions, fingerprinted SQL, template names) is copied raw. */
      static int tm_span_open(int kind, const char *text, size_t len, int64_t start_us) {
        if (!tm_active) return -1;
        if (tm_cur.nspans >= TM_SPANS) { tm_cur.dropped++; return -1; }
        int i = tm_cur.nspans++;
        tm_span *s = &tm_cur.spans[i];
        s->kind = (uint8_t)kind; s->err = 0;
        s->parent = (uint16_t)(tm_depth > 0 ? tm_stack[tm_depth - 1] + 1 : 0);
        int64_t st = start_us - tm_t0; if (st < 0) st = 0;
        s->start_us = (uint32_t)st; s->dur_us = 0;
        if (kind == 5 || kind == 9) tm_copy_redacted(s->text, sizeof s->text, text, len, 0);
        else tm_raw(s->text, sizeof s->text, text, len);
        return i;
      }

      /* A request begins. Nothing is read from the request here: its
         header block (traceparent, X-Request-Id), method and path are handed
         over only when needed (rusp_tm_req_headers / rusp_tm_req_detail),
         since every String passed to C is copied. */
      intptr_t rusp_tm_req_begin(void) {
        if (!tm_me) return 0;
        tm_begin_trace(1);
        return 1;
      }

      /* The trace context from the raw header block (once per request):
         a W3C traceparent's trace id and parent span, the client's
         X-Request-Id. */
      intptr_t rusp_tm_req_headers(const char *raw, intptr_t off, intptr_t len) {
        if (!tm_active || tm_hdr_done) return 0;
        tm_hdr_done = 1;
        if (!raw || len <= 0) return 0;
        const char *v; int n = tm_hdr(raw + off, len, "traceparent", &v);
        if (n == 55 && v[0] == '0' && v[1] == '0' && v[2] == '-' && v[35] == '-' && v[52] == '-') {
          uint8_t tid[16], sid[8], fl[1];
          if (tm_unhex(v + 3, 16, tid) && tm_unhex(v + 36, 8, sid) && tm_unhex(v + 53, 1, fl)) {
            int zero = 1; for (int i = 0; i < 16; i++) if (tid[i]) zero = 0;
            if (!zero) {
              tm_need_ids();
              memcpy(tm_cur.tid, tid, 16);
              uint64_t p = 0; for (int i = 0; i < 8; i++) p = (p << 8) | sid[i];
              tm_cur.parent_id = p;
              tm_cur.flags |= 8;
              tm_cur.rid[0] = 0;
            }
          }
        }
        n = tm_hdr(raw + off, len, "x-request-id", &v);
        if (n > 0 && n <= 60) {
          int ok = 1;
          for (int i = 0; i < n; i++) { char c = v[i]; if (!(tm_word_char((unsigned char)c) || c == '.' || c == ':')) ok = 0; }
          if (ok) { memcpy(tm_cur.rid, v, n); tm_cur.rid[n] = 0; }
        }
        return 1;
      }

      /* Registers a route in this process's table (once per route per
         process); answers its index. */
      intptr_t rusp_tm_route_register(const char *verb, const char *pattern, const char *ctrl, const char *action) {
        if (!tm_me) return -1;
        uint64_t h = tm_fnv(verb, strlen(verb), 0);
        h = tm_fnv(" ", 1, h); h = tm_fnv(pattern, strlen(pattern), h);
        int start = (int)(h % TM_ROUTES);
        for (int p = 0; p < TM_ROUTES; p++) {
          int i = (start + p) % TM_ROUTES;
          tm_route *r = &tm_me->routes[i];
          if (r->hash == h) return i;
          if (r->hash == 0) {
            tm_copy(r->verb, sizeof r->verb, verb, strlen(verb), 0);
            tm_copy(r->pattern, sizeof r->pattern, pattern, strlen(pattern), 0);
            char a[160]; snprintf(a, sizeof a, "%s#%s", ctrl, action);
            tm_copy(r->action, sizeof r->action, a, strlen(a), 0);
            r->min_us = UINT64_MAX;
            __atomic_store_n(&r->hash, h, __ATOMIC_RELEASE);
            return i;
          }
        }
        return -1;
      }

      /* The router matched `idx` (from rusp_tm_route_register): the
         controller action span opens (its text is filled in from the route
         table only if the trace is kept). */
      intptr_t rusp_tm_route(intptr_t idx) {
        if (!tm_active || !tm_me) return 0;
        tm_route_idx = (int)idx;
        if (idx >= 0 && idx < TM_ROUTES) {
          int s = tm_span_open(2, "", 0, tm_mono_us());
          if (s >= 0 && tm_depth < TM_STACK) tm_stack[tm_depth++] = s;
        }
        return 1;
      }

      intptr_t rusp_tm_span_begin(intptr_t kind, const char *text, intptr_t len) {
        int s = tm_span_open((int)kind, text, (size_t)len, tm_mono_us());
        if (s >= 0 && tm_depth < TM_STACK) tm_stack[tm_depth++] = s;
        return s;
      }

      static void tm_span_close(int idx, int64_t now, int err) {
        tm_span *s = &tm_cur.spans[idx];
        int64_t d = now - tm_t0 - (int64_t)s->start_us; if (d < 0) d = 0;
        s->dur_us = (uint32_t)(d > 0xFFFFFFFFLL ? 0xFFFFFFFFLL : d);
        if (err) s->err = 1;
      }

      intptr_t rusp_tm_span_end(intptr_t idx, intptr_t err) {
        if (!tm_active || idx < 0 || idx >= tm_cur.nspans) return 0;
        int64_t now = tm_mono_us();
        tm_span *s = &tm_cur.spans[idx];
        tm_span_close((int)idx, now, (int)err);
        /* pop it (and anything left open above it) */
        while (tm_depth > 0) { int top = tm_stack[--tm_depth]; if (top == idx) break; tm_span_close(top, now, 0); }
        if (tm_me) {
          if (s->kind == 4) { tm_me->renders++; tm_me->render_us += s->dur_us; TM_BUMP(renders, 1); }
          else if (s->kind == 8) { tm_me->mails++; TM_BUMP(mail, 1); }
        }
        return 1;
      }

      /* Counters without a trace: mail, render outside requests. */
      intptr_t rusp_tm_count(intptr_t what) {
        if (!tm_me) return 0;
        if (what == 1) { tm_me->mails++; TM_BUMP(mail, 1); }
        else if (what == 2) { tm_me->jobs_enq++; }
        return 1;
      }

      /* A finished, sampled-or-kept trace goes into one of the rings. */
      static void tm_store_trace(int keep) {
        tm_need_ids();
        tm_rid_now();
        tm_cur.pid = (uint32_t)tm_me->pid;
        if (tm_cur.kind == 1 && tm_route_idx >= 0 && tm_route_idx < TM_ROUTES) {
          tm_route *r = &tm_me->routes[tm_route_idx];
          memcpy(tm_cur.route, r->pattern, sizeof tm_cur.route - 1); tm_cur.route[sizeof tm_cur.route - 1] = 0;
          memcpy(tm_cur.name, r->action, sizeof tm_cur.name - 1); tm_cur.name[sizeof tm_cur.name - 1] = 0;
          for (int i = 0; i < tm_cur.nspans; i++)
            if (tm_cur.spans[i].kind == 2 && !tm_cur.spans[i].text[0]) tm_raw(tm_cur.spans[i].text, sizeof tm_cur.spans[i].text, r->action, strlen(r->action));
        }
        tm_trace *ring = keep ? tm_me->keep : tm_me->traces;
        uint64_t *seqp = keep ? &tm_me->keep_seq : &tm_me->trace_seq;
        int n = keep ? TM_KEEP : TM_TRACES;
        tm_trace *t = &ring[*seqp % n];
        (*seqp)++;
        tm_wbegin(&t->seq);
        memcpy((char *)t + sizeof(uint64_t), (char *)&tm_cur + sizeof(uint64_t),
               offsetof(tm_trace, spans) - sizeof(uint64_t) + sizeof(tm_span) * tm_cur.nspans);
        tm_wend(&t->seq);
        tm_me->kept++;
      }
      static void tm_finish(int64_t dur, int64_t now, int keep_anyway) {
        while (tm_depth > 0) tm_span_close(tm_stack[--tm_depth], now, 0);
        tm_cur.dur_us = (uint32_t)(dur > 0xFFFFFFFFLL ? 0xFFFFFFFFLL : dur);
        tm_last_dur = dur;
        int err = (tm_cur.flags & 1) != 0;
        int slow = dur >= tm_slow_us;
        if (slow) tm_cur.flags |= 2;
        if (tm_sampled) tm_cur.flags |= 4;
        if (err || slow || keep_anyway) tm_store_trace(1);
        else if (tm_sampled) tm_store_trace(0);
        tm_active = 0;
      }

      /* The request is answered: counters, rings, route stats, recent
         requests, and the trace (kept if sampled, an error, or slow). */
      /* The request is answered: counters, the per-second ring, route
         stats. Answers 1 when the trace is to be kept (sampled, failed or
         slow): the caller then hands over the request's text with
         rusp_tm_req_detail, which stores it. */
      intptr_t rusp_tm_req_end(intptr_t status) {
        if (!tm_active || !tm_me || tm_cur.kind != 1) { tm_active = 0; return 0; }
        int64_t now = tm_mono_us();
        int64_t dur = now - tm_t0; if (dur < 0) dur = 0;
        uint64_t d = (uint64_t)dur;
        tm_cur.status = (uint16_t)status;
        if (status >= 500) tm_cur.flags |= 1;
        tm_slot *m = tm_me;
        m->req++;
        int sc = (int)(status / 100); if (sc < 1 || sc > 5) sc = 0;
        m->status[sc]++;
        tm_tick *a = tm_sec_tick((now + tm_wall_off) / 1000000);
        a->req++; a->dur_us += d; a->hist[tm_hb_index(d)]++;
        if (status >= 500) { m->err5++; a->err5++; } else if (status >= 400) { m->err4++; a->err4++; }
        int ri = tm_route_idx;
        if (ri < 0) {
          if (tm_unmatched < 0) tm_unmatched = (int)rusp_tm_route_register("*", "(unmatched)", "-", "-");
          ri = tm_route_idx = tm_unmatched;
        }
        if (ri >= 0) {
          tm_route *r = &m->routes[ri];
          r->count++; r->sum_us += d; if (d > r->max_us) r->max_us = d; if (d < r->min_us) r->min_us = d;
          if (status >= 500) r->err5++; else if (status >= 400) r->err4++;
          r->h[tm_fb_index(d, TM_FB)]++;
        }
        tm_last_dur = dur;
        tm_cur.dur_us = (uint32_t)(d > 0xFFFFFFFFULL ? 0xFFFFFFFFULL : d);
        if (dur >= tm_slow_us) tm_cur.flags |= 2;
        while (tm_depth > 0) tm_span_close(tm_stack[--tm_depth], now, 0);
        if ((tm_cur.flags & 3) || tm_sampled) return 1;
        tm_active = 0;
        return 0;
      }

      /* A kept request's text: method, path and query string (secret-looking
         parameters filtered), into the recent-requests ring and its trace. */
      intptr_t rusp_tm_req_detail(const char *raw, intptr_t off, intptr_t len, const char *method, const char *path, const char *query) {
        if (!tm_active || !tm_me || tm_cur.kind != 1) return 0;
        rusp_tm_req_headers(raw, off, len);
        tm_slot *m = tm_me;
        tm_recent *rc = &m->recent[m->recent_seq % TM_RECENT];
        m->recent_seq++;
        tm_wbegin(&rc->seq);
        rc->wall_us = tm_cur.wall_us; rc->dur_us = tm_cur.dur_us;
        rc->status = tm_cur.status; rc->kind = 1; rc->flags = (uint8_t)((tm_cur.flags & 3) | 4);
        tm_need_ids();
        memcpy(rc->tid, tm_cur.tid, 16);
        tm_raw(rc->method, sizeof rc->method, method, strnlen(method, sizeof rc->method));
        size_t pl = strnlen(path, sizeof rc->path);
        tm_raw(rc->path, sizeof rc->path, path, pl);
        if (query && query[0] && pl + 2 < sizeof rc->path) {
          char q[512]; size_t qn = tm_redact(query, strnlen(query, 400), q, sizeof q);
          rc->path[pl] = '?';
          tm_raw(rc->path + pl + 1, sizeof rc->path - pl - 1, q, qn);
        }
        rc->route = tm_route_idx;
        tm_wend(&rc->seq);
        memcpy(tm_cur.method, rc->method, sizeof tm_cur.method);
        memcpy(tm_cur.path, rc->path, sizeof tm_cur.path);
        if (tm_sampled) tm_cur.flags |= 4;
        tm_store_trace((tm_cur.flags & 3) != 0);
        tm_active = 0;
        return 1;
      }

      /* An exception (any process): grouped by class and first frame; the
         active trace, if any, is marked as failed. */
      intptr_t rusp_tm_error(const char *cls, const char *msg, const char *where, const char *bt) {
        if (!tm_me) return 0;
        const char *nl = strchr(bt, '\\n');
        size_t first = nl ? (size_t)(nl - bt) : strlen(bt);
        uint64_t h = tm_fnv(cls, strlen(cls), 0); h = tm_fnv(bt, first, h);
        int64_t now = tm_wall_us();
        if (tm_active) {
          tm_cur.flags |= 1;
          char e[400]; snprintf(e, sizeof e, "%s: %s", cls, msg);
          tm_copy_redacted(tm_cur.error, sizeof tm_cur.error, e, strlen(e), 0);
          if (tm_depth > 0) tm_cur.spans[tm_stack[tm_depth - 1]].err = 1;
        }
        int start = (int)(h % TM_ERRS), pick = -1;
        int64_t oldest = INT64_MAX;
        for (int p = 0; p < 8; p++) {
          int i = (start + p) % TM_ERRS;
          tm_err *x = &tm_me->errs[i];
          if (x->hash == h || x->hash == 0) { pick = i; break; }
          if (x->last_us < oldest) { oldest = x->last_us; pick = i; }
        }
        tm_err *x = &tm_me->errs[pick];
        tm_wbegin(&x->seq);
        if (x->hash != h) {
          x->count = 0; x->first_us = now;
          tm_copy(x->cls, sizeof x->cls, cls, strlen(cls), 0);
          x->hash = h;
        }
        x->count++; x->last_us = now;
        tm_copy_redacted(x->msg, sizeof x->msg, msg, strlen(msg), 1);
        tm_copy(x->where, sizeof x->where, where, strlen(where), 0);
        tm_copy_redacted(x->bt, sizeof x->bt, bt, strlen(bt), 1);
        if (tm_active) { tm_need_ids(); memcpy(x->tid, tm_cur.tid, 16); } else memset(x->tid, 0, 16);
        tm_wend(&x->seq);
        tm_me->err_seq++;
        return 1;
      }

      /* ---- SQL --------------------------------------------------------------------- */
      /* Fingerprint: literals become ?, IN lists one ?, whitespace one space. */
      static size_t tm_sql_norm(const char *s, size_t n, char *out, size_t cap) {
        size_t o = 0, i = 0; int space = 0;
        /* one pass writes at most 4 bytes (a space, then "(?)") and the NUL
           follows: o + 2 < cap let "(?" end at out[cap - 1] and the NUL land
           at out[cap], one byte past the stack buffer. */
        while (i < n && o + 5 < cap) {
          unsigned char c = (unsigned char)s[i];
          if (c == ' ' || c == '\\n' || c == '\\t' || c == '\\r') { space = 1; i++; continue; }
          if (space && o > 0) out[o++] = ' ';
          space = 0;
          if (c == '\\'') {
            i++; while (i < n) { if (s[i] == '\\'') { if (i + 1 < n && s[i + 1] == '\\'') { i += 2; continue; } i++; break; } i++; }
            out[o++] = '?'; continue;
          }
          if ((c >= '0' && c <= '9') && (o == 0 || !tm_word_char((unsigned char)out[o - 1]))) {
            while (i < n && ((s[i] >= '0' && s[i] <= '9') || s[i] == '.')) i++;
            out[o++] = '?'; continue;
          }
          if (c == '(' ) {
            /* (?, ?, ?) -> (?) */
            size_t j = i + 1; int only = 1, any = 0;
            while (j < n && s[j] != ')') {
              char d = s[j];
              if (d == '?' || (d >= '0' && d <= '9')) any = 1;
              else if (!(d == ',' || d == ' ' || d == '.' || d == '-')) { only = 0; break; }
              j++;
            }
            if (only && any && j < n) { out[o++] = '('; out[o++] = '?'; if (o + 1 < cap) out[o++] = ')'; i = j + 1; continue; }
          }
          out[o++] = (char)c; i++;
        }
        out[o] = 0;
        return o;
      }

      /* For the regression test: normalizes into a 1024-byte buffer that is
         followed by canary bytes; 1 when they survived. */
      intptr_t rusp_tm_sql_norm_check(const char *sql, intptr_t len) {
        struct { char norm[1024]; char canary[16]; } b;
        memset(b.canary, 0x5a, sizeof b.canary);
        tm_sql_norm(sql, (size_t)len, b.norm, sizeof b.norm);
        for (size_t k = 0; k < sizeof b.canary; k++) if (b.canary[k] != 0x5a) return 0;
        return 1;
      }

      /* Statements already fingerprinted by this process: the SQL text's
         64-bit hash (8 bytes a step) to its slot in the statements table,
         so a statement seen before costs a hash and a few counter updates
         instead of the normalization pass (a few thousand instructions per
         query, the most of what metrics cost a request). Per process, and
         checked against the slot's own hash (after a fork the table is the
         new process's). */
      #define TM_SQLC 512
      static struct { uint64_t raw, norm; int64_t len; int32_t slot; } tm_sqlc[TM_SQLC];
      static uint64_t tm_hash64(const char *s, size_t n) {
        uint64_t h = 0x9E3779B97F4A7C15ULL ^ (uint64_t)n;
        size_t i = 0;
        for (; i + 8 <= n; i += 8) {
          uint64_t w; memcpy(&w, s + i, 8);
          h ^= w; h *= 0xff51afd7ed558ccdULL; h ^= h >> 32;
        }
        uint64_t w = 0; memcpy(&w, s + i, n - i);
        h ^= w; h *= 0xc4ceb9fe1a85ec53ULL; h ^= h >> 29;
        return h ? h : 1;
      }

      intptr_t rusp_tm_db(const char *sql, intptr_t len, intptr_t dur_us, intptr_t rows) {
        if (!tm_me) return 0;
        uint64_t raw = tm_hash64(sql, (size_t)len);
        int ci = (int)(raw % TM_SQLC);
        if (tm_sqlc[ci].raw == raw && tm_sqlc[ci].len == len) {
          tm_sql *q = &tm_me->sqls[tm_sqlc[ci].slot];
          if (q->hash == tm_sqlc[ci].norm) {
            tm_slot *m = tm_me;
            m->db_n++; m->db_us += dur_us;
            TM_BUMP(db_n, 1); TM_BUMP(db_us, (uint64_t)dur_us);
            q->count++; q->rows += rows > 0 ? rows : 0; q->sum_us += dur_us; if ((uint64_t)dur_us > q->max_us) q->max_us = dur_us;
            if (tm_active) { /* the span's text: the fingerprint the slot keeps */
              int s = tm_span_open(3, q->text, strnlen(q->text, sizeof q->text), tm_mono_us() - dur_us);
              if (s >= 0) tm_cur.spans[s].dur_us = (uint32_t)dur_us;
            }
            return 1;
          }
        }
        char norm[1024];
        size_t n = tm_sql_norm(sql, (size_t)len, norm, sizeof norm);
        uint64_t h = tm_fnv(norm, n, 0);
        tm_slot *m = tm_me;
        m->db_n++; m->db_us += dur_us;
        TM_BUMP(db_n, 1); TM_BUMP(db_us, (uint64_t)dur_us);
        int start = (int)(h % TM_SQLS), pick = -1;
        uint64_t least = UINT64_MAX;
        for (int p = 0; p < 16; p++) {
          int i = (start + p) % TM_SQLS;
          tm_sql *q = &m->sqls[i];
          if (q->hash == h) { pick = i; break; }
          if (q->hash == 0) { pick = i; break; }
          if (q->count < least) { least = q->count; pick = i; }
        }
        tm_sql *q = &m->sqls[pick];
        if (q->hash != h) {
          q->hash = 0; q->count = 0; q->rows = 0; q->sum_us = 0; q->max_us = 0;
          tm_copy(q->text, sizeof q->text, norm, n, 0);
          __atomic_store_n(&q->hash, h, __ATOMIC_RELEASE);
        }
        q->count++; q->rows += rows > 0 ? rows : 0; q->sum_us += dur_us; if ((uint64_t)dur_us > q->max_us) q->max_us = dur_us;
        tm_sqlc[ci].raw = raw; tm_sqlc[ci].len = len; tm_sqlc[ci].slot = pick; tm_sqlc[ci].norm = h;
        if (tm_active) {
          int s = tm_span_open(3, norm, n, tm_mono_us() - dur_us);
          if (s >= 0) tm_cur.spans[s].dur_us = (uint32_t)dur_us;
        }
        return 1;
      }

      /* ---- jobs ------------------------------------------------------------------- */
      intptr_t rusp_tm_job_begin(const char *cls, const char *queue, intptr_t id, intptr_t attempt) {
        if (!tm_me) return 0;
        tm_begin_trace(2);
        tm_copy(tm_cur.name, sizeof tm_cur.name, cls, strlen(cls), 0);
        snprintf(tm_cur.route, sizeof tm_cur.route, "queue:%.80s", queue);
        snprintf(tm_cur.path, sizeof tm_cur.path, "%.60s #%" PRIdPTR " (attempt %" PRIdPTR ")", cls, id, attempt);
        snprintf(tm_cur.method, sizeof tm_cur.method, "JOB");
        int s = tm_span_open(6, cls, strlen(cls), tm_t0);
        if (s >= 0 && tm_depth < TM_STACK) tm_stack[tm_depth++] = s;
        return 1;
      }
      /* outcome: 0 done, 1 will retry, 2 failed for good, 3 discarded */
      intptr_t rusp_tm_job_end(intptr_t outcome) {
        if (!tm_me) return 0;
        if (outcome == 0) { tm_me->jobs_ok++; TM_BUMP(jobs_ok, 1); }
        else { tm_me->jobs_fail++; TM_BUMP(jobs_fail, 1); if (outcome == 1) tm_me->jobs_retry++; }
        if (!tm_active || tm_cur.kind != 2) { tm_active = 0; return 0; }
        int64_t now = tm_mono_us();
        int64_t dur = now - tm_t0; if (dur < 0) dur = 0;
        tm_cur.status = (uint16_t)(outcome == 0 ? 200 : 500);
        if (outcome != 0) tm_cur.flags |= 1;
        tm_finish(dur, now, 0);
        return 1;
      }

      /* ---- WebSockets ------------------------------------------------------------- */
      static tm_stream *tm_stream_for(const char *name) {
        uint64_t h = tm_fnv(name, strlen(name), 0);
        int start = (int)(h % TM_STREAMS);
        for (int p = 0; p < TM_STREAMS; p++) {
          tm_stream *s = &tm_me->streams[(start + p) % TM_STREAMS];
          if (s->hash == h) return s;
          if (s->hash == 0) {
            tm_copy(s->name, sizeof s->name, name, strlen(name), 0);
            __atomic_store_n(&s->hash, h, __ATOMIC_RELEASE);
            return s;
          }
        }
        return 0;
      }
      /* what: 1 connect, 2 disconnect, 3 subscribe (channel), 4 unsubscribe,
         5 stream_from (+1), 6 stream stopped (-1), 7 broadcast, 8 message in */
      intptr_t rusp_tm_cable(intptr_t what, const char *name) {
        if (!tm_me) return 0;
        tm_slot *m = tm_me;
        switch (what) {
          case 1: m->ws_open++; m->ws_connects++; break;
          case 2: if (m->ws_open > 0) m->ws_open--; m->ws_disconnects++; break;
          case 3: m->ws_subs++; break;
          case 4: if (m->ws_subs > 0) m->ws_subs--; break;
          case 5: case 6: {
            tm_stream *s = tm_stream_for(name ? name : "");
            if (!s) s = tm_stream_for("(other)");
            if (s) { s->subs += what == 5 ? 1 : -1; if (s->subs < 0) s->subs = 0; }
            break;
          }
          case 7: { m->bcast++; TM_BUMP(bcast, 1); tm_stream *s = tm_stream_for(name ? name : ""); if (s) s->msgs++; break; }
          case 8: m->ws_msgs++; TM_BUMP(ws_in, 1); break;
        }
        return 1;
      }
      intptr_t rusp_tm_msg_begin(const char *channel, const char *action) {
        if (!tm_me) return 0;
        tm_begin_trace(3);
        char a[160]; snprintf(a, sizeof a, "%s#%s", channel, action);
        tm_copy(tm_cur.name, sizeof tm_cur.name, a, strlen(a), 0);
        tm_copy(tm_cur.route, sizeof tm_cur.route, channel, strlen(channel), 0);
        tm_copy(tm_cur.path, sizeof tm_cur.path, a, strlen(a), 0);
        snprintf(tm_cur.method, sizeof tm_cur.method, "WS");
        int s = tm_span_open(7, a, strlen(a), tm_t0);
        if (s >= 0 && tm_depth < TM_STACK) tm_stack[tm_depth++] = s;
        return 1;
      }
      intptr_t rusp_tm_msg_end(intptr_t err) {
        if (!tm_active || tm_cur.kind != 3) { tm_active = 0; return 0; }
        int64_t now = tm_mono_us();
        int64_t dur = now - tm_t0; if (dur < 0) dur = 0;
        if (err) tm_cur.flags |= 1;
        tm_cur.status = (uint16_t)(err ? 500 : 200);
        tm_finish(dur, now, 0);
        return 1;
      }

      /* ---- cache, logs, metrics ---------------------------------------------------------- */
      intptr_t rusp_tm_cache(intptr_t hit, const char *key, intptr_t len) {
        if (!tm_me) return 0;
        if (hit) { tm_me->hit++; TM_BUMP(hit, 1); } else { tm_me->miss++; TM_BUMP(miss, 1); }
        if (tm_active) {
          char t[160]; snprintf(t, sizeof t, "cache %s %.*s", hit ? "hit" : "miss", (int)(len > 120 ? 120 : len), key);
          int s = tm_span_open(5, t, strlen(t), tm_mono_us());
          if (s >= 0) tm_cur.spans[s].dur_us = 0;
        }
        return 1;
      }

      intptr_t rusp_tm_log(intptr_t level, const char *msg, intptr_t len) {
        if (!tm_me) return 0;
        tm_log *l = &tm_me->logs[tm_me->log_seq % TM_LOGS];
        tm_me->log_seq++;
        tm_wbegin(&l->seq);
        l->wall_us = tm_wall_us(); l->level = (int32_t)level; l->pid = (int32_t)getpid();
        if (tm_active) { const char *r = tm_rid_now(); tm_copy(l->rid, sizeof l->rid, r, strlen(r), 0); } else l->rid[0] = 0;
        tm_copy_redacted(l->msg, sizeof l->msg, msg, (size_t)len, 1);
        tm_wend(&l->seq);
        return 1;
      }

      const char *rusp_tm_rid(void) { return tm_active ? tm_rid_now() : ""; }
      intptr_t rusp_tm_active(void) { return tm_active; }

      const char *rusp_tm_traceparent(void) {
        static _Thread_local char tp[64];
        if (!tm_active) return "";
        tm_need_ids();
        char tid[33]; tm_hex(tm_cur.tid, 16, tid);
        uint64_t sid = tm_cur.span_id;
        if (tm_depth > 0) sid ^= (uint64_t)(tm_stack[tm_depth - 1] + 1) * 0x9E3779B97F4A7C15ULL;
        snprintf(tp, sizeof tp, "00-%s-%016llx-%s", tid, (unsigned long long)sid, tm_sampled ? "01" : "00");
        return tp;
      }

      /* Filtered copy of a string (Rusp::Telemetry.filter). */
      const char *rusp_tm_filter(const char *s, intptr_t len) {
        tm_out_reset();
        if (len < 0) len = 0;
        size_t cap = (size_t)len * 2 + 64;
        if (cap > tm_out_cap) { char *p = realloc(tm_out, cap); if (!p) return ""; tm_out = p; tm_out_cap = cap; }
        size_t k = tm_redact(s, (size_t)len, tm_out, tm_out_cap);
        /* (the result is read up to its first NUL: one in the text, from a
           decoded parameter, hid the rest of the log line) */
        for (size_t i = 0; i < k; i++) if (!tm_out[i]) tm_out[i] = '?';
        return tm_out;
      }

      /* One observation of app metric `id` with tag string `tags`. */
      intptr_t rusp_tm_metric(intptr_t id, const char *tags, double v) {
        if (!tm_me) return 0;
        uint64_t h = tm_fnv(tags, strlen(tags), (uint64_t)(id + 1) * 1099511628211ULL);
        int start = (int)(h % TM_SERIES), pick = -1;
        for (int p = 0; p < TM_SERIES; p++) {
          int i = (start + p) % TM_SERIES;
          tm_series *s = &tm_me->series[i];
          if (s->hash == h || s->hash == 0) { pick = i; break; }
        }
        if (pick < 0) return 0;
        tm_series *s = &tm_me->series[pick];
        if (s->hash != h) {
          s->metric = (int32_t)id;
          tm_copy(s->tags, sizeof s->tags, tags, strlen(tags), 0);
          s->min = v; s->max = v;
          __atomic_store_n(&s->hash, h, __ATOMIC_RELEASE);
        }
        s->count++; s->sum += v; s->last = v; s->last_us = tm_mono_us() + tm_wall_off;
        if (v < s->min) s->min = v;
        if (v > s->max) s->max = v;
        double sc = v * 1024.0;
        s->h[tm_fb_index(sc <= 0 ? 0 : (uint64_t)sc, TM_MB)]++;
        return 1;
      }

      /* ---- readers: merged text views ------------------------------------------------- */
      static int tm_alive(int64_t pid) { return pid > 0 && (kill((pid_t)pid, 0) == 0 || errno == EPERM); }

      const char *rusp_tm_info(void) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        struct utsname u; memset(&u, 0, sizeof u); uname(&u);
        double la[3] = {0, 0, 0}; getloadavg(la, 3);
        tm_put("%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%.2f" TM_US "%.2f" TM_US "%.2f" TM_US "%" PRIdPTR TM_US "%lld" TM_US "%" PRIdPTR TM_RS,
               (long long)h->nslots, (long long)h->nworkers, (long long)h->created_us, (long long)h->master_pid,
               u.sysname, u.release, u.machine, la[0], la[1], la[2], sysconf(_SC_NPROCESSORS_ONLN),
               (long long)tm_wall_us(), (intptr_t)getpid());
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          tm_put("%lld" TM_US "%lld" TM_US "%lld" TM_US "%d" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US
                 "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US
                 "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US
                 "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_US "%lld" TM_RS,
                 (long long)i, (long long)s->kind, (long long)s->pid, tm_alive(s->pid), (long long)s->started_us,
                 (long long)s->heartbeat_us, (long long)s->rss, (long long)s->cpu_user_us, (long long)s->cpu_sys_us,
                 (long long)s->restarts, (long long)s->req, (long long)s->err5, (long long)s->err4, (long long)s->ws_open,
                 (long long)s->ws_connects, (long long)s->ws_disconnects, (long long)s->ws_msgs, (long long)s->ws_subs,
                 (long long)s->bcast, (long long)s->hit, (long long)s->miss, (long long)s->mails, (long long)s->jobs_enq,
                 (long long)s->jobs_ok, (long long)s->jobs_fail, (long long)s->jobs_retry, (long long)s->db_n,
                 (long long)s->db_us, (long long)s->renders, (long long)s->render_us, (long long)s->kept,
                 (long long)s->status[1], (long long)s->status[2], (long long)s->status[3], (long long)s->status[4],
                 (long long)s->status[5], (long long)s->idx, (long long)s->priv);
        }
        return tm_out;
      }

      /* `points` buckets of `res` seconds (1 or 60) ending now, merged. */
      const char *rusp_tm_series(intptr_t res, intptr_t points) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        int n = res >= 60 ? TM_MIN : TM_SEC;
        if (res >= 60) res = 60; else res = 1;
        if (points > n) points = n;
        if (points < 1) points = 1;
        int64_t now = tm_wall_us() / 1000000 / res * res;
        for (intptr_t p = points - 1; p >= 0; p--) {
          int64_t t = now - p * res;
          uint64_t req = 0, e5 = 0, e4 = 0, dur = 0, db = 0, dbus = 0, jok = 0, jf = 0, wsin = 0, bc = 0, hit = 0, miss = 0, mail = 0, rn = 0;
          uint64_t hist[TM_HB]; memset(hist, 0, sizeof hist);
          for (int64_t i = 0; i < h->nslots; i++) {
            tm_slot *s = tm_slot_at(i);
            if (!s->pid) continue;
            tm_tick *k = res == 60 ? &s->min[(t / 60) % TM_MIN] : &s->sec[t % TM_SEC];
            tm_tick extra; memset(&extra, 0, sizeof extra);
            if (res == 60) {
              /* this process's current second is folded into its minute only when it ends */
              int64_t cs = s->cur_sec;
              if (cs >= t && cs < t + 60 && s->sec[cs % TM_SEC].t == cs) tm_tick_add(&extra, &s->sec[cs % TM_SEC]);
              if (k->t != t) k = &extra; else { tm_tick_add(&extra, k); k = &extra; }
            } else if (k->t != t) continue;
            req += k->req; e5 += k->err5; e4 += k->err4; dur += k->dur_us; db += k->db_n; dbus += k->db_us;
            jok += k->jobs_ok; jf += k->jobs_fail; wsin += k->ws_in; bc += k->bcast; hit += k->hit; miss += k->miss;
            mail += k->mail; rn += k->renders;
            for (int b = 0; b < TM_HB; b++) hist[b] += k->hist[b];
          }
          tm_put("%lld" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US
                 "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%.0f" TM_US "%.0f" TM_US "%.0f" TM_RS,
                 (long long)t, (unsigned long long)req, (unsigned long long)e5, (unsigned long long)e4, (unsigned long long)dur,
                 (unsigned long long)db, (unsigned long long)dbus, (unsigned long long)jok, (unsigned long long)jf,
                 (unsigned long long)wsin, (unsigned long long)bc, (unsigned long long)hit, (unsigned long long)miss,
                 (unsigned long long)mail, (unsigned long long)rn,
                 tm_pct_hb(hist, req, 0.50), tm_pct_hb(hist, req, 0.95), tm_pct_hb(hist, req, 0.99));
        }
        return tm_out;
      }

      /* Routes merged across processes (by verb + pattern). Each record:
         verb, pattern, action, count, 4xx, 5xx, sum us, max us, p50, p95,
         p99 (us), then the sqrt(2) bucket counts as a comma list. */
      const char *rusp_tm_routes(intptr_t with_buckets) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        static _Thread_local uint64_t *seen; if (!seen && !(seen = calloc(TM_ROUTES * 4, sizeof *seen))) return tm_out; int nseen = 0;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int r = 0; r < TM_ROUTES; r++) {
            uint64_t hash = __atomic_load_n(&s->routes[r].hash, __ATOMIC_ACQUIRE);
            if (!hash) continue;
            int dup = 0; for (int k = 0; k < nseen; k++) if (seen[k] == hash) { dup = 1; break; }
            if (dup || nseen >= TM_ROUTES * 4) continue;
            seen[nseen++] = hash;
            tm_route *first = &s->routes[r];
            uint64_t cnt = 0, e4 = 0, e5 = 0, sum = 0, mx = 0, mn = UINT64_MAX; uint64_t hist[TM_FB]; memset(hist, 0, sizeof hist);
            for (int64_t j = i; j < h->nslots; j++) {
              tm_slot *o = tm_slot_at(j);
              if (!o->pid) continue;
              int st = (int)(hash % TM_ROUTES);
              for (int p = 0; p < TM_ROUTES; p++) {
                tm_route *x = &o->routes[(st + p) % TM_ROUTES];
                if (x->hash == 0) break;
                if (x->hash != hash) continue;
                cnt += x->count; e4 += x->err4; e5 += x->err5; sum += x->sum_us;
                if (x->max_us > mx) mx = x->max_us;
                if (x->count && x->min_us < mn) mn = x->min_us;
                for (int b = 0; b < TM_FB; b++) hist[b] += x->h[b];
                break;
              }
            }
            if (!cnt) continue;
            if (mn == UINT64_MAX) mn = 0;
            tm_put("%s" TM_US "%s" TM_US "%s" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%.0f" TM_US "%.0f" TM_US "%.0f" TM_US "%llu",
                   first->verb, first->pattern, first->action, (unsigned long long)cnt, (unsigned long long)e4,
                   (unsigned long long)e5, (unsigned long long)sum, (unsigned long long)mx,
                   tm_pct_fb(hist, TM_FB, cnt, 0.50, 1.0, (double)mn, (double)mx),
                   tm_pct_fb(hist, TM_FB, cnt, 0.95, 1.0, (double)mn, (double)mx),
                   tm_pct_fb(hist, TM_FB, cnt, 0.99, 1.0, (double)mn, (double)mx), (unsigned long long)mn);
            if (with_buckets) {
              tm_put(TM_US);
              for (int b = 0; b < TM_FB; b++) tm_put(b ? ",%llu" : "%llu", (unsigned long long)hist[b]);
            }
            tm_put(TM_RS);
          }
        }
        return tm_out;
      }

      const char *rusp_tm_sqls(void) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        static _Thread_local uint64_t *seen; if (!seen && !(seen = calloc(TM_SQLS * 8, sizeof *seen))) return tm_out; int nseen = 0;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int r = 0; r < TM_SQLS; r++) {
            uint64_t hash = __atomic_load_n(&s->sqls[r].hash, __ATOMIC_ACQUIRE);
            if (!hash) continue;
            int dup = 0; for (int k = 0; k < nseen; k++) if (seen[k] == hash) { dup = 1; break; }
            if (dup || nseen >= TM_SQLS * 8) continue;
            seen[nseen++] = hash;
            uint64_t cnt = 0, rows = 0, sum = 0, mx = 0;
            char text[216]; memcpy(text, s->sqls[r].text, sizeof text); text[215] = 0;
            for (int64_t j = i; j < h->nslots; j++) {
              tm_slot *o = tm_slot_at(j);
              if (!o->pid) continue;
              for (int q = 0; q < TM_SQLS; q++) {
                tm_sql *x = &o->sqls[q];
                if (x->hash != hash) continue;
                cnt += x->count; rows += x->rows; sum += x->sum_us; if (x->max_us > mx) mx = x->max_us;
              }
            }
            tm_put("%s" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_US "%llu" TM_RS, text, (unsigned long long)cnt,
                   (unsigned long long)rows, (unsigned long long)sum, (unsigned long long)mx);
          }
        }
        return tm_out;
      }

      /* App metric series merged by (metric, tags): id, tags, count, sum,
         min, max, last, last time, p50, p95, p99, bucket counts. */
      const char *rusp_tm_metrics(intptr_t with_buckets) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        static _Thread_local uint64_t *seen; if (!seen && !(seen = calloc(TM_SERIES * 8, sizeof *seen))) return tm_out; int nseen = 0;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int r = 0; r < TM_SERIES; r++) {
            uint64_t hash = __atomic_load_n(&s->series[r].hash, __ATOMIC_ACQUIRE);
            if (!hash) continue;
            int dup = 0; for (int k = 0; k < nseen; k++) if (seen[k] == hash) { dup = 1; break; }
            if (dup || nseen >= TM_SERIES * 8) continue;
            seen[nseen++] = hash;
            tm_series *f = &s->series[r];
            uint64_t cnt = 0; double sum = 0, mn = f->min, mx = f->max, last = f->last; int64_t lt = 0;
            uint64_t hist[TM_MB]; memset(hist, 0, sizeof hist);
            for (int64_t j = i; j < h->nslots; j++) {
              tm_slot *o = tm_slot_at(j);
              if (!o->pid) continue;
              int st = (int)(hash % TM_SERIES);
              for (int p = 0; p < TM_SERIES; p++) {
                tm_series *x = &o->series[(st + p) % TM_SERIES];
                if (x->hash == 0) break;
                if (x->hash != hash) continue;
                cnt += x->count; sum += x->sum;
                if (x->min < mn) mn = x->min;
                if (x->max > mx) mx = x->max;
                if (x->last_us > lt) { lt = x->last_us; last = x->last; }
                for (int b = 0; b < TM_MB; b++) hist[b] += x->h[b];
                break;
              }
            }
            tm_put("%d" TM_US "%s" TM_US "%llu" TM_US "%.17g" TM_US "%.17g" TM_US "%.17g" TM_US "%.17g" TM_US "%lld" TM_US "%.6g" TM_US "%.6g" TM_US "%.6g",
                   f->metric, f->tags, (unsigned long long)cnt, sum, mn, mx, last, (long long)lt,
                   tm_pct_fb(hist, TM_MB, cnt, 0.50, 1024.0, mn, mx), tm_pct_fb(hist, TM_MB, cnt, 0.95, 1024.0, mn, mx),
                   tm_pct_fb(hist, TM_MB, cnt, 0.99, 1024.0, mn, mx));
            if (with_buckets) {
              tm_put(TM_US);
              for (int b = 0; b < TM_MB; b++) tm_put(b ? ",%llu" : "%llu", (unsigned long long)hist[b]);
            }
            tm_put(TM_RS);
          }
        }
        return tm_out;
      }

      /* Upper bound of bucket k (for Prometheus `le`), in value units. */
      double rusp_tm_bucket_hi(intptr_t k, double scale) { return tm_fb_hi((int)k) / scale; }

      typedef struct { int64_t wall; int slot; int idx; int ring; } tm_ref;
      static int tm_ref_cmp(const void *a, const void *b) {
        int64_t x = ((const tm_ref *)a)->wall, y = ((const tm_ref *)b)->wall;
        return x < y ? 1 : x > y ? -1 : 0;
      }

      /* Recent requests (newest first): wall us, dur us, status, kind,
         flags, trace id, method, path, route. */
      const char *rusp_tm_recent(intptr_t limit, intptr_t min_dur_us, intptr_t only_flags) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        size_t cap = (size_t)h->nslots * TM_RECENT;
        tm_ref *refs = malloc(sizeof(tm_ref) * cap); if (!refs) return tm_out;
        size_t n = 0;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int r = 0; r < TM_RECENT; r++) {
            tm_recent *x = &s->recent[r];
            if (!x->seq || x->wall_us == 0) continue;
            refs[n].wall = x->wall_us; refs[n].slot = (int)i; refs[n].idx = r; n++;
          }
        }
        qsort(refs, n, sizeof(tm_ref), tm_ref_cmp);
        intptr_t out = 0;
        for (size_t k = 0; k < n && out < limit; k++) {
          tm_recent c;
          if (!tm_snap(&c, &tm_slot_at(refs[k].slot)->recent[refs[k].idx], sizeof c)) continue;
          if ((int64_t)c.dur_us < min_dur_us) continue;
          if (only_flags && !(c.flags & only_flags)) continue;
          char tid[33]; tm_hex(c.tid, 16, tid);
          c.method[sizeof c.method - 1] = 0; c.path[sizeof c.path - 1] = 0;
          char mb[16], pb[256];
          const char *route = c.route >= 0 && c.route < TM_ROUTES ? tm_slot_at(refs[k].slot)->routes[c.route].pattern : "";
          tm_put("%lld" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%s" TM_RS,
                 (long long)c.wall_us, c.dur_us, (unsigned)c.status, (unsigned)c.kind, (unsigned)c.flags, tid,
                 tm_cl(mb, sizeof mb, c.method), tm_cl(pb, sizeof pb, c.path), route);
          out++;
        }
        free(refs);
        return tm_out;
      }

      static int tm_ci_contains(const char *hay, const char *needle) {
        if (!needle || !needle[0]) return 1;
        size_t nl = strlen(needle);
        for (const char *p = hay; *p; p++) {
          size_t k = 0; while (k < nl && p[k] && tm_lower((unsigned char)p[k]) == tm_lower((unsigned char)needle[k])) k++;
          if (k == nl) return 1;
        }
        return 0;
      }

      /* Trace headers (newest first), filtered: text (route, path or
         name contains), status class (0 = any; 1 = errors), min duration,
         kind (0 = any). wall, dur, status, kind, flags, trace id, method,
         path, route, name, spans, error, pid. */
      const char *rusp_tm_traces(intptr_t limit, const char *text, intptr_t status_class, intptr_t min_dur_us, intptr_t kind) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        size_t cap = (size_t)h->nslots * (TM_TRACES + TM_KEEP);
        tm_ref *refs = malloc(sizeof(tm_ref) * cap); if (!refs) return tm_out;
        size_t n = 0;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int r = 0; r < TM_TRACES; r++) if (s->traces[r].seq && s->traces[r].wall_us) { refs[n].wall = s->traces[r].wall_us; refs[n].slot = (int)i; refs[n].idx = r; refs[n].ring = 0; n++; }
          for (int r = 0; r < TM_KEEP; r++) if (s->keep[r].seq && s->keep[r].wall_us) { refs[n].wall = s->keep[r].wall_us; refs[n].slot = (int)i; refs[n].idx = r; refs[n].ring = 1; n++; }
        }
        qsort(refs, n, sizeof(tm_ref), tm_ref_cmp);
        intptr_t out = 0;
        static _Thread_local tm_trace t;
        for (size_t k = 0; k < n && out < limit; k++) {
          tm_slot *s = tm_slot_at(refs[k].slot);
          tm_trace *src = refs[k].ring ? &s->keep[refs[k].idx] : &s->traces[refs[k].idx];
          if (!tm_snap(&t, src, offsetof(tm_trace, spans))) continue;
          t.path[sizeof t.path - 1] = 0; t.route[sizeof t.route - 1] = 0; t.name[sizeof t.name - 1] = 0;
          t.method[sizeof t.method - 1] = 0; t.error[sizeof t.error - 1] = 0;
          if (kind && t.kind != kind) continue;
          if ((int64_t)t.dur_us < min_dur_us) continue;
          if (status_class == 1 && !(t.flags & 1)) continue;
          if (status_class >= 2 && t.status / 100 != status_class) continue;
          if (text && text[0] && !tm_ci_contains(t.route, text) && !tm_ci_contains(t.path, text) && !tm_ci_contains(t.name, text)) continue;
          char tid[33]; tm_hex(t.tid, 16, tid);
          char mb[16], pb[256], rb[200], nb[160];
          tm_put("%lld" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%u" TM_US "%s" TM_US "%u" TM_RS,
                 (long long)t.wall_us, t.dur_us, (unsigned)t.status, (unsigned)t.kind, (unsigned)t.flags, tid,
                 tm_cl(mb, sizeof mb, t.method), tm_cl(pb, sizeof pb, t.path), tm_cl(rb, sizeof rb, t.route),
                 tm_cl(nb, sizeof nb, t.name), (unsigned)t.nspans, t.error, t.pid);
          out++;
        }
        free(refs);
        return tm_out;
      }

      /* One trace by id: the header record (as in rusp_tm_traces plus
         request id, span id, parent span id, dropped spans), then one record
         per span: kind, err, parent (0 = the root, else span index + 1),
         start us, dur us, text, span id. */
      const char *rusp_tm_trace(const char *hex) {
        tm_out_reset();
        if (!tm_base || !hex || strlen(hex) != 32) return tm_out;
        uint8_t want[16];
        if (!tm_unhex(hex, 16, want)) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        static _Thread_local tm_trace t;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int ring = 0; ring < 2; ring++) {
            int nr = ring ? TM_KEEP : TM_TRACES;
            for (int r = 0; r < nr; r++) {
              tm_trace *src = ring ? &s->keep[r] : &s->traces[r];
              if (memcmp(src->tid, want, 16) != 0) continue;
              if (!tm_snap(&t, src, sizeof t)) continue;
              if (memcmp(t.tid, want, 16) != 0) continue;
              t.path[sizeof t.path - 1] = 0; t.route[sizeof t.route - 1] = 0; t.name[sizeof t.name - 1] = 0;
              t.method[sizeof t.method - 1] = 0; t.error[sizeof t.error - 1] = 0; t.rid[sizeof t.rid - 1] = 0;
              char mb[16], pb[256], rb[200], nb[160], ib[128];
              tm_put("%lld" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%u" TM_US "%s" TM_US "%u" TM_US "%s" TM_US "%016llx" TM_US "%016llx" TM_US "%u" TM_RS,
                     (long long)t.wall_us, t.dur_us, (unsigned)t.status, (unsigned)t.kind, (unsigned)t.flags, hex,
                     tm_cl(mb, sizeof mb, t.method), tm_cl(pb, sizeof pb, t.path), tm_cl(rb, sizeof rb, t.route),
                     tm_cl(nb, sizeof nb, t.name), (unsigned)t.nspans, t.error, t.pid, tm_cl(ib, sizeof ib, t.rid),
                     (unsigned long long)t.span_id, (unsigned long long)t.parent_id, (unsigned)t.dropped);
              for (int k = 0; k < t.nspans && k < TM_SPANS; k++) {
                tm_span *sp = &t.spans[k]; sp->text[sizeof sp->text - 1] = 0;
                char sb[256];
                tm_put("%u" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%u" TM_US "%s" TM_US "%016llx" TM_RS, (unsigned)sp->kind, (unsigned)sp->err,
                       (unsigned)sp->parent, sp->start_us, sp->dur_us, tm_cl(sb, sizeof sb, sp->text),
                       (unsigned long long)(t.span_id ^ ((uint64_t)(k + 1) * 0x9E3779B97F4A7C15ULL)));
              }
              return tm_out;
            }
          }
        }
        return tm_out;
      }

      /* Log lines, newest first: wall us, level, pid, request id, message. */
      const char *rusp_tm_logs(intptr_t limit, intptr_t min_level, const char *text) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        size_t cap = (size_t)h->nslots * TM_LOGS;
        tm_ref *refs = malloc(sizeof(tm_ref) * cap); if (!refs) return tm_out;
        size_t n = 0;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int r = 0; r < TM_LOGS; r++) if (s->logs[r].seq && s->logs[r].wall_us) { refs[n].wall = s->logs[r].wall_us; refs[n].slot = (int)i; refs[n].idx = r; n++; }
        }
        qsort(refs, n, sizeof(tm_ref), tm_ref_cmp);
        intptr_t out = 0;
        for (size_t k = 0; k < n && out < limit; k++) {
          tm_log l;
          if (!tm_snap(&l, &tm_slot_at(refs[k].slot)->logs[refs[k].idx], sizeof l)) continue;
          if (l.level < min_level) continue;
          l.rid[sizeof l.rid - 1] = 0; l.msg[sizeof l.msg - 1] = 0;
          if (text && text[0] && !tm_ci_contains(l.msg, text) && !tm_ci_contains(l.rid, text)) continue;
          tm_put("%lld" TM_US "%d" TM_US "%d" TM_US "%s" TM_US "%s" TM_RS, (long long)l.wall_us, l.level, l.pid, l.rid, l.msg);
          out++;
        }
        free(refs);
        return tm_out;
      }

      /* Error groups merged by hash: class, message, where, backtrace,
         count, first seen, last seen, last trace id. */
      const char *rusp_tm_errors(void) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        static _Thread_local uint64_t *seen; if (!seen && !(seen = calloc(TM_ERRS * 8, sizeof *seen))) return tm_out; int nseen = 0;
        static _Thread_local tm_err e, x;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          for (int r = 0; r < TM_ERRS; r++) {
            if (!tm_snap(&e, &s->errs[r], sizeof e) || !e.hash) continue;
            int dup = 0; for (int k = 0; k < nseen; k++) if (seen[k] == e.hash) { dup = 1; break; }
            if (dup || nseen >= TM_ERRS * 8) continue;
            seen[nseen++] = e.hash;
            uint64_t cnt = 0; int64_t first = e.first_us, last = 0;
            for (int64_t j = i; j < h->nslots; j++) {
              tm_slot *o = tm_slot_at(j);
              if (!o->pid) continue;
              for (int q = 0; q < TM_ERRS; q++) {
                if (o->errs[q].hash != e.hash || !tm_snap(&x, &o->errs[q], sizeof x) || x.hash != e.hash) continue;
                cnt += x.count;
                if (x.first_us < first) first = x.first_us;
                if (x.last_us > last) { last = x.last_us; memcpy(&e, &x, sizeof x); }
              }
            }
            e.cls[sizeof e.cls - 1] = 0; e.msg[sizeof e.msg - 1] = 0; e.where[sizeof e.where - 1] = 0; e.bt[sizeof e.bt - 1] = 0;
            int zero = 1; for (int b = 0; b < 16; b++) if (e.tid[b]) zero = 0;
            char tid[33]; if (zero) tid[0] = 0; else tm_hex(e.tid, 16, tid);
            tm_put("%s" TM_US "%s" TM_US "%s" TM_US "%s" TM_US "%llu" TM_US "%lld" TM_US "%lld" TM_US "%s" TM_US "%016llx" TM_RS,
                   e.cls, e.msg, e.where, e.bt, (unsigned long long)cnt, (long long)first, (long long)last, tid,
                   (unsigned long long)e.hash);
          }
        }
        return tm_out;
      }

      /* WebSocket streams merged by name: name, subscribers, broadcasts. */
      const char *rusp_tm_streams(void) {
        tm_out_reset();
        if (!tm_base) return tm_out;
        tm_head *h = (tm_head *)tm_base;
        static _Thread_local uint64_t *seen; if (!seen && !(seen = calloc(TM_STREAMS * 8, sizeof *seen))) return tm_out; int nseen = 0;
        for (int64_t i = 0; i < h->nslots; i++) {
          tm_slot *s = tm_slot_at(i);
          if (!s->pid) continue;
          int alive = tm_alive(s->pid);
          for (int r = 0; r < TM_STREAMS; r++) {
            uint64_t hash = __atomic_load_n(&s->streams[r].hash, __ATOMIC_ACQUIRE);
            if (!hash) continue;
            int dup = 0; for (int k = 0; k < nseen; k++) if (seen[k] == hash) { dup = 1; break; }
            if (dup || nseen >= TM_STREAMS * 8) continue;
            seen[nseen++] = hash;
            int64_t subs = 0; uint64_t msgs = 0;
            char name[96]; memcpy(name, s->streams[r].name, sizeof name); name[95] = 0;
            for (int64_t j = i; j < h->nslots; j++) {
              tm_slot *o = tm_slot_at(j);
              if (!o->pid) continue;
              int al = j == i ? alive : tm_alive(o->pid);
              for (int q = 0; q < TM_STREAMS; q++) {
                if (o->streams[q].hash != hash) continue;
                if (al) subs += o->streams[q].subs;
                msgs += o->streams[q].msgs;
              }
            }
            tm_put("%s" TM_US "%lld" TM_US "%llu" TM_RS, name, (long long)subs, (unsigned long long)msgs);
          }
        }
        return tm_out;
      }

      intptr_t rusp_tm_now_us(void) { return (intptr_t)tm_mono_us(); }
      /* The wall clock in us (the ORM's statements are timed from a
         Time.now.to_f; this ends them without another Time). */
      intptr_t rusp_tm_wall_us(void) { struct timeval tv; gettimeofday(&tv, 0); return (intptr_t)tv.tv_sec * ((intptr_t)1000000) + tv.tv_usec; }
      /* Forget the trace in progress (the dashboard does not observe itself). */
      intptr_t rusp_tm_discard(void) { tm_active = 0; tm_depth = 0; return 1; }
      /* Duration of the last finished request/job/message trace, in us. */
      intptr_t rusp_tm_last_dur(void) { return (intptr_t)tm_last_dur; }
      intptr_t rusp_tm_span_dur(intptr_t idx) { return tm_active && idx >= 0 && idx < tm_cur.nspans ? (intptr_t)tm_cur.spans[idx].dur_us : 0; }

      /* A dead worker's open sockets are gone: its replacement starts from
         zero open connections and subscriptions (counters stay). */
      intptr_t rusp_tm_reset_live(void) {
        if (!tm_me) return 0;
        tm_me->ws_open = 0; tm_me->ws_subs = 0;
        for (int r = 0; r < TM_STREAMS; r++) tm_me->streams[r].subs = 0;
        return 1;
      }
    C

    ffi_func :rusp_tm_create, [:long], :long
    ffi_func :rusp_tm_slot_size, [], :long
    ffi_func :rusp_tm_attach, [:long], :long
    ffi_func :rusp_tm_config, [:double, :long], :long
    ffi_func :rusp_tm_sample, [], :long
    ffi_func :rusp_tm_req_begin, [], :long
    ffi_func :rusp_tm_park_save, [], :long
    ffi_func :rusp_tm_park_restore, [:long], :long
    ffi_func :rusp_tm_req_headers, [:str, :long, :long], :long
    ffi_func :rusp_tm_req_detail, [:str, :long, :long, :str, :str, :str], :long
    ffi_func :rusp_tm_route_register, [:str, :str, :str, :str], :long
    ffi_func :rusp_tm_route, [:long], :long
    ffi_func :rusp_tm_span_begin, [:long, :str, :long], :long
    ffi_func :rusp_tm_span_end, [:long, :long], :long
    ffi_func :rusp_tm_count, [:long], :long
    ffi_func :rusp_tm_req_end, [:long], :long
    ffi_func :rusp_tm_error, [:str, :str, :str, :str], :long
    ffi_func :rusp_tm_db, [:str, :long, :long, :long], :long
    ffi_func :rusp_tm_sql_norm_check, [:str, :long], :long
    ffi_func :rusp_tm_job_begin, [:str, :str, :long, :long], :long
    ffi_func :rusp_tm_job_end, [:long], :long
    ffi_func :rusp_tm_cable, [:long, :str], :long
    ffi_func :rusp_tm_msg_begin, [:str, :str], :long
    ffi_func :rusp_tm_msg_end, [:long], :long
    ffi_func :rusp_tm_cache, [:long, :str, :long], :long
    ffi_func :rusp_tm_log, [:long, :str, :long], :long
    ffi_func :rusp_tm_rid, [], :str
    ffi_func :rusp_tm_active, [], :long
    ffi_func :rusp_tm_traceparent, [], :str
    ffi_func :rusp_tm_filter, [:str, :long], :str
    ffi_func :rusp_tm_metric, [:long, :str, :double], :long
    ffi_func :rusp_tm_info, [], :str
    ffi_func :rusp_tm_series, [:long, :long], :str
    ffi_func :rusp_tm_routes, [:long], :str
    ffi_func :rusp_tm_sqls, [], :str
    ffi_func :rusp_tm_metrics, [:long], :str
    ffi_func :rusp_tm_bucket_hi, [:long, :double], :double
    ffi_func :rusp_tm_recent, [:long, :long, :long], :str
    ffi_func :rusp_tm_traces, [:long, :str, :long, :long, :long], :str
    ffi_func :rusp_tm_trace, [:str], :str
    ffi_func :rusp_tm_logs, [:long, :long, :str], :str
    ffi_func :rusp_tm_errors, [], :str
    ffi_func :rusp_tm_streams, [], :str
    ffi_func :rusp_tm_reset_live, [], :long
    ffi_func :rusp_tm_now_us, [], :long
    ffi_func :rusp_tm_wall_us, [], :long
    ffi_func :rusp_tm_discard, [], :long
    ffi_func :rusp_tm_last_dur, [], :long
    ffi_func :rusp_tm_span_dur, [:long], :long
  end
end
