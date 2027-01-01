/* Mutation fuzzer for the C fragments that read untrusted bytes, compiled
   with ASan+UBSan by test/fuzz/native.rb (which extracts the fragments from
   the Ruby sources). Every input is copied into a buffer of exactly its
   size, so a read one byte past it is reported -- in the server the bytes
   sit in a larger Spinel buffer, where an over-read goes unnoticed.

   Targets (each also checks its results, not only that it does not crash):
     head    HttpGuard.rusp_head_parse, against rusp_head_valid and against
             itself on every prefix (incremental parsing must agree);
     cable   CableNative.rusp_cable_scan (offsets in bounds) and
             rusp_ws_unmask (unmasking twice restores the bytes);
     pg      PGNative.rusp_pg_rows into the rusp_rr_* result store, driven
             as PG::Connection#read_rows drives it, then every cell read back;
     mysql   MyNative.rusp_my_cols + rusp_my_rows, as the MySQL adapter
             drives them, then every cell and name read back;
     ws      WsNative (lib/rusp/cable/sockets.rb): a WebSocket's frames fed
             in random chunks through rusp_ws_begin/next/end (and the String
             path, rusp_ws_begin_s), every message in bounds and copied out
             whole; subscriptions, streams and fan-out driven by the bytes
             (adds, removes, deliveries, lookups by identifier), each
             socket's queue and tables freed at the end;
     escape  Escape's in-place writers (html, JSON string, integer, the
             streamed-row html) against reference escapers, over a stand-in
             for Spinel's String runtime whose growth moves the buffer;
     params  ParamsNative.rusp_pa_build (JSON and urlencoded bodies, query
             strings) and the arena readers: every entry in bounds and found
             where Params expects it, decoding deterministic, the readers
             safe on garbage. (Its differential check against the Ruby
             decoder runs in test/fuzz/parsers.rb, compiled by Spinel.)
     route   RouteNative.rusp_rt_match over a fixed trie: every captured
             segment inside the path, left to right, a *glob last. (Its
             differential check against Router#walk runs in parsers.rb.)
     wshs    WsNative.rusp_ws_hs, the upgrade handshake answered in C: what
             it takes is a head HttpGuard.rusp_head_parse takes whole, the
             socket it opens writes the 101 (with the right accept key for
             the RFC's sample) and the welcome to a real socket, its kept
             head is the target and the lines it keeps; the head table and
             the socket freed after;
     wsdata  a scanned message's data re-emitted from its bytes
             (rusp_ws_view_json, rusp_ws_send_view, rusp_ws_deliver_view,
             rusp_ws_dv_find) and the subscribe lookup by identifier
             (rusp_ws_known_sub): the JSON well formed, every key once,
             lookups answering the last field of a key, and tokens that do
             not describe the bytes refused;
     filter  Telemetry's secret filter (rusp_tm_filter, every log line):
             bounds, no NUL before the end, idempotent; first from four
             threads at once against single-threaded answers (event loops
             of one process run in parallel threads).

   usage: native_harness TARGET ITERS SEED FILE... */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <limits.h>
#include <unistd.h>
#include <strings.h>
#include <sys/socket.h>

int sp_ffi_bin_len;

/* ---- a stand-in for the Spinel String runtime (Escape) ------------------ */
#define SP_RUNTIME_H 1
typedef struct { char *data; int64_t len, cap; int frozen; } sp_String;
static sp_String *fz_out;
static sp_String *sp_str_fd_owner(const char *p) { return fz_out && fz_out->data == p ? fz_out : NULL; }
static int sp_String_is_immutable(sp_String *s) { return s->frozen; }
/* as the runtime's: afterwards cap > need. The bytes move every time (the
   old block freed), and the new block is exactly cap bytes, so ASan sees
   any write past what was asked for and any use of the old block. */
static int sp_fd_grow(sp_String *s, int64_t need) {
  if (need < s->cap) return 1;
  int64_t cap = need + 1;
  char *n = (char *)malloc((size_t)cap);
  if (!n) return 0;
  memcpy(n, s->data, (size_t)s->cap);
  free(s->data);
  s->data = n;
  s->cap = cap;
  return 1;
}
static void sp_fd_publish(sp_String *s) { (void)s; }
/* The shared regions the fragments map (rusp_shared_map is native.rb's:
   the lean master's arena, else an anonymous shared mapping). */
#include <sys/mman.h>
void *rusp_shared_map(const char *tag, size_t n, int *fresh) {
  (void)tag;
  if (fresh) *fresh = 1;
  void *m = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
  return m == MAP_FAILED ? NULL : m;
}

/* lib/rusp/server/native.rb's: a buffer allocated on first use (the cable
   fragment's read buffer) */
void *rusp_lazy_buf(void **slot, size_t n) {
  if (!*slot) {
    *slot = calloc(1, n);
    if (!*slot) abort();
  }
  return *slot;
}

#include "frag_guard.c"   /* lib/rusp/security/http_guard.rb */
#include "frag_cable.c"   /* lib/rusp/cable/cable.rb (CableNative) */
#include "frag_rr.c"      /* lib/rusp/record/adapters/sqlite.rb (rusp_rr_*) */
#include "frag_pg.c"      /* gems/rusp_pg/postgresql.rb (PGNative) */
#include "frag_my.c"      /* gems/rusp_mysql/mysql.rb (MyNative) */
#include "frag_escape.c"  /* lib/rusp/view/escape.rb */
#include "frag_rsa.c"     /* lib/rusp/crypto/rsa.rb (the private operation) */
#include "frag_digest.c"  /* lib/rusp/crypto/digest.rb (SHA-1 for the handshake) */
#include "frag_ws.c"      /* lib/rusp/cable/sockets.rb (WsNative) */
#include "frag_params.c"  /* lib/rusp/server/params.rb (ParamsNative) */
#include "frag_route.c"   /* lib/rusp/routing/router.rb (RouteNative) */
#include "frag_tm.c"      /* lib/rusp/telemetry/native.rb */
#include <pthread.h>

static uint64_t rs = 88172645463325252ull;
static uint64_t rnd(void) { rs ^= rs << 13; rs ^= rs >> 7; rs ^= rs << 17; return rs; }
typedef struct { uint8_t *p; size_t n; } blob;
static blob seeds[4096]; static int ns = 0;
static void add(const uint8_t *p, size_t n) {
  if (ns < 4096 && n) { seeds[ns].p = malloc(n); memcpy(seeds[ns].p, p, n); seeds[ns].n = n; ns++; }
}
static long fails = 0, deep = 0; /* deep: inputs that got all the way (a head, a message, rows) */
static const char *target;
static uint8_t *cur; static size_t curn;
#define CHECK(c, ...) do { if (!(c)) { fz_fail(__LINE__, #c); } } while (0)
static void fz_fail(int line, const char *what) {
  fails++;
  char path[64]; snprintf(path, sizeof path, "fail-%s-%ld.bin", target, fails);
  FILE *f = fopen(path, "wb"); if (f) { fwrite(cur, 1, curn, f); fclose(f); }
  fprintf(stderr, "FAILED CHECK (line %d): %s -> %s\n", line, what, path);
  if (fails > 20) exit(1);
}
static uint8_t *dup_exact(const uint8_t *d, size_t n) {
  uint8_t *b = malloc(n ? n : 1);
  if (n) memcpy(b, d, n);
  return b;
}

/* ---- head ---------------------------------------------------------------- */
static long first_end(const uint8_t *b, long off, long n) {
  for (long i = off; i + 4 <= n; i++)
    if (b[i] == 13 && b[i + 1] == 10 && b[i + 2] == 13 && b[i + 3] == 10) return i;
  return -1;
}
static void t_head(const uint8_t *d, size_t n0) {
  long n = (long)n0;
  uint8_t *b = dup_exact(d, n0);
  long off = rnd() % 8 == 0 && n > 0 ? (long)(rnd() % (uint64_t)n) : 0;
  long max = 1 + (long)(rnd() % 100);
  long r = rusp_head_parse((const char *)b, off, n, max);
  CHECK(r >= -3);
  long fe = first_end(b, off, n);
  if (r >= 0) {
    deep++;
    CHECK(r >= off && r + 4 <= n);
    CHECK(fe == r);
    CHECK(rusp_head_valid((const char *)b, off, r, max) == 1);
    long info = rusp_head_info();
    if (info != -1) {
      long le = info & 0xFFFFF, s1 = (info >> 20) & 0xFFFFF, s2 = (info >> 40) & 0xFFFFF;
      CHECK(off + le + 1 < n && b[off + le] == 13 && b[off + le + 1] == 10);
      if (s1 != 0xFFFFF) CHECK(s1 < le && b[off + s1] == 32);
      if (s2 != 0xFFFFF) CHECK(s1 != 0xFFFFF && s2 > s1 && s2 < le && b[off + s2] == 32);
    }
  } else if (r == -1) {
    CHECK(fe < 0);
  } else if (fe >= 0) {
    long v = rusp_head_valid((const char *)b, off, fe, max);
    /* both refuse (a 400 or a 431: the two may count a malformed
       blank line differently) */
    CHECK(v != 1);
  }
  /* incremental: a prefix answers "more" or the same verdict */
  if (n > off) {
    long k = off + (long)(rnd() % (uint64_t)(n - off + 1));
    uint8_t *pb = dup_exact(b, (size_t)k);
    long r2 = rusp_head_parse((const char *)pb, off, k, max);
    if (r >= 0 && k < r + 4) CHECK(r2 == -1);
    else CHECK(r2 == r || r2 == -1);
    free(pb);
  }
  free(b);
}

/* ---- cable --------------------------------------------------------------- */
static int64_t cs_tok[8 + 6 * 64];
static unsigned char cs_kt[16 + 64 * 40];
static void t_cable(const uint8_t *d, size_t n0) {
  long n = (long)n0;
  uint8_t *b = dup_exact(d, n0);
  long p = rnd() % 8 == 0 && n > 0 ? (long)(rnd() % (uint64_t)n) : 0;
  if (rnd() % 512 == 0) memset(cs_kt, 0, sizeof cs_kt);
  long r = rusp_cable_scan(b, p, n, cs_tok, cs_kt);
  CHECK(r == 0 || r == 1);
  int64_t kc = ((int64_t *)cs_kt)[0];
  CHECK(kc >= 0 && kc <= 64);
  if (r == 1) {
    deep++;
    CHECK(cs_tok[0] >= p && cs_tok[1] >= 0 && cs_tok[0] + cs_tok[1] <= n);
    int64_t nf = cs_tok[2];
    CHECK(nf >= 0 && nf <= 64);
    for (int64_t j = 0; j < nf && j < 64; j++) {
      int64_t *f = cs_tok + 8 + 6 * j;
      CHECK(f[0] >= -1 && f[0] < kc);
      CHECK(f[1] >= p && f[2] >= 0 && f[1] + f[2] <= n);
      CHECK(f[3] >= 0 && f[3] <= 4);
      if (f[3] == 0) CHECK(f[4] >= p && f[5] >= 0 && f[4] + f[5] <= n);
      if (f[0] >= 0) {
        unsigned char *k = cs_kt + 16 + 40 * f[0];
        CHECK(k[0] == f[2] && memcmp(k + 1, b + f[1], (size_t)f[2]) == 0);
      }
    }
  }
  if (n >= 4) {
    uint8_t *o = dup_exact(b, n0);
    long m = (long)(rnd() % (uint64_t)(n - 3));
    long pl = n - m - 4;
    long len = pl > 0 ? (long)(rnd() % (uint64_t)(pl + 1)) : 0;
    rusp_ws_unmask(b, m, m + 4, len);
    for (long i = 0; i < len; i++) CHECK(b[m + 4 + i] == (o[m + 4 + i] ^ o[m + (i & 3)]));
    rusp_ws_unmask(b, m, m + 4, len);
    CHECK(memcmp(b, o, n0) == 0);
    free(o);
  }
  free(b);
}


/* ---- ws ------------------------------------------------------------------- */
/* Descriptors far above anything open: rusp_ws_free's close() of them
   fails harmlessly, and nothing is ever written (no flush is asked for). */
#define WS_FD0 900
static long ws_h;
static void t_ws(const uint8_t *d, size_t n0) {
  if (!ws_h) ws_h = rusp_ws_loop(-1, 1 << 20);
  long h = ws_h;
  int nsock = 1 + (int)(rnd() % 3);
  for (int i = 0; i < nsock; i++) CHECK(rusp_ws_open(h, WS_FD0 + i, 0, "", 0, 0) == 0);
  /* a few identifiers and streams, subscriptions on each socket */
  long cids[3], sids[3];
  static const char *raws[3] = { "{\\\"channel\\\":\\\"A\\\"}", "{\\\"channel\\\":\\\"B\\\",\\\"r\\\":1}", "x" };
  for (int i = 0; i < 3; i++) {
    const char *r = raws[i];
    char pre[96]; int pl = snprintf(pre, sizeof pre, "{\"identifier\":\"%s\",\"message\":", r);
    cids[i] = rusp_ws_ident_new(h, r, (long)strlen(r), pre, pl);
    CHECK(cids[i] > 0);
    sids[i] = rusp_ws_stream_new(h);
    CHECK(sids[i] > 0);
  }
  long wcap = 1 + (long)(rnd() % 300);
  uint8_t *wb = malloc((size_t)wcap);
  size_t pos = 0;
  int steps = 0;
  while (pos < n0 && steps++ < 4096) {
    int fdi = (int)(rnd() % (uint64_t)nsock);
    long fd = WS_FD0 + fdi;
    uint8_t ctl = d[pos];
    /* every 8th step (by the bytes) works the tables instead of reading */
    if ((ctl & 7) == 7) {
      pos++;
      int ci = (ctl >> 3) % 3, si = (ctl >> 5) % 3;
      switch (rnd() % 7) {
      case 0: { long r = rusp_ws_sub_add(h, fd, cids[ci], 1 + ci, 2); CHECK(r >= -2 && r <= 1); } break;
      case 1: { long r = rusp_ws_stream_add(h, fd, cids[ci], sids[si]); CHECK(r >= -1 && r <= 1); } break;
      case 2: { long r = rusp_ws_stream_del(h, fd, cids[ci], sids[si]); CHECK(r >= -1); } break;
      case 3: rusp_ws_sub_del(h, fd, cids[ci]); break;
      case 4: { long r = rusp_ws_deliver(h, sids[si], (const char *)d, (long)(n0 - pos < 64 ? n0 - pos : 64)); CHECK(r >= 0 && r <= nsock); } break;
      case 5: rusp_ws_send(h, fd, cids[ci], "{}", 2); break;
      default: {
        long r = rusp_ws_sub_at(h, fd, 0);
        if (r >= 0) CHECK(rusp_ws_sub_find(h, fd, r & 0xffffffff) == (r >> 32));
        for (long i = 0; i < 4; i++) { long sid = rusp_ws_sub_stream_at(h, fd, cids[ci], i); CHECK(sid == -1 || sid == sids[0] || sid == sids[1] || sid == sids[2]); }
      } break;
      }
      continue;
    }
    size_t len = 1 + rnd() % 200;
    if (pos + len > n0) len = n0 - pos;
    uint8_t *chunk = dup_exact(d + pos, len);
    pos += len;
    long r = rnd() % 4 == 0 ? rusp_ws_begin_s(h, fd, (const char *)chunk, (long)len, 1)
                            : rusp_ws_begin(h, fd, chunk, (long)len, wb, wcap, 1);
    if (r == 0) {
      int msgs = 0;
      for (;;) {
        long k = rusp_ws_next(h);
        CHECK(k >= -1 && k <= 3);
        if (k <= 0) break;
        long mlen = rusp_ws_mlen(h);
        CHECK(mlen >= 0 && mlen <= 1024 * 1024);
        if (k == 1) CHECK(rusp_ws_moff(h) >= 0 && rusp_ws_moff(h) + mlen <= (long)len);
        if (k == 2) CHECK(rusp_ws_moff(h) >= 0 && rusp_ws_moff(h) + mlen <= wcap);
        if (k == 3) {
          uint8_t *big = malloc(mlen ? (size_t)mlen : 1);
          CHECK(rusp_ws_take(h, big) == mlen);
          free(big);
        }
        /* lookups by the message's own bytes */
        if (k == 1 && mlen > 0) rusp_ws_sub_raw(h, fd, chunk, rusp_ws_moff(h), mlen < 40 ? mlen : 40);
        if (++msgs == 1) deep++;
      }
      rusp_ws_end(h);
    }
    free(chunk);
    if (rusp_ws_has(h, fd) == 2 || rnd() % 64 == 0) {
      /* (as EventLoop#ws_close: subscriptions, streams, then the socket) */
      long sr;
      while ((sr = rusp_ws_sub_at(h, fd, 0)) >= 0) {
        long cid = sr & 0xffffffff, sid;
        while ((sid = rusp_ws_sub_stream_at(h, fd, cid, 0)) > 0) CHECK(rusp_ws_stream_del(h, fd, cid, sid) >= 0);
        CHECK(rusp_ws_sub_del(h, fd, cid) == 0);
      }
      CHECK(rusp_ws_free(h, fd) == 0);
      CHECK(rusp_ws_open(h, fd, 0, "", 0, 0) == 0);
    }
  }
  rusp_ws_uncork(h, 0); /* (writes to descriptors that are not open: refused, the sockets marked dead) */
  for (int i = 0; i < nsock; i++) rusp_ws_free(h, WS_FD0 + i);
  while (rusp_ws_dead_pop(h) >= 0) {}
  for (int i = 0; i < 3; i++) {
    CHECK(rusp_ws_stream_size(h, sids[i]) == 0);
    CHECK(rusp_ws_stream_free(h, sids[i]) == 0);
    CHECK(rusp_ws_ident_free(h, cids[i]) == 0);
  }
  CHECK(rusp_ws_count(h) == 0);
  free(wb);
}

/* ---- the result store, read back ----------------------------------------- */
static void rr_readback(long h, long ncols) {
  rusp_rr *r = RUSP_RR(h);
  if (r->nrows > 0) deep++;
  CHECK(r->dlen <= r->dcap && r->n <= r->cap);
  for (long k = 0; k < r->n; k++) {
    rusp_rr_cell *c = &r->cells[k];
    if (c->num == 0) CHECK(c->off >= 0 && c->len >= 0 && c->off + c->len <= r->dlen);
  }
  long rows = 0;
  while (rusp_rr_step(h) && rows < 100000) {
    rows++;
    for (long i = -1; i <= ncols + 1; i++) {
      long t = rusp_rr_type(h, i), nm = rusp_rr_num(h, i);
      CHECK(t >= 1 && t <= 5 && nm >= 0 && nm <= 2);
      (void)rusp_rr_int(h, i); (void)rusp_rr_dbl(h, i);
      const char *s = rusp_rr_text(h, i);
      volatile unsigned x = 0;
      for (int q = 0; q < sp_ffi_bin_len; q++) x += (unsigned char)s[q];
    }
  }
  CHECK(rows == rusp_rr_rows(h));
}

/* ---- pg ------------------------------------------------------------------ */
static long pg_h;
static void t_pg(const uint8_t *d, size_t n0) {
  if (n0 < 1) return;
  long ncols = d[0] & 7;
  if ((long)n0 < 1 + ncols) return;
  if (!pg_h) pg_h = rusp_rr_new();
  long h = pg_h;
  rusp_rr_begin(h);
  rusp_rr_set_ncols(h, ncols);
  for (long i = 0; i < ncols; i++) rusp_rr_set_kind(h, i, d[1 + i] % 6, 0);
  long n = (long)n0 - 1 - ncols;
  uint8_t *b = dup_exact(d + 1 + ncols, (size_t)n);
  long pos = 0;
  rusp_pg_changes_take();
  for (int guard = 0; guard < 10000; guard++) {
    long np = rusp_pg_rows(h, (const char *)b, pos, n);
    long st = rusp_pg_stop();
    CHECK(np >= pos && np <= n);
    if (st == 2) { pos = np; if (pos >= n) break; continue; }
    if (st == 1) { CHECK(rusp_pg_need() > n - np); break; }
    if (st != 4) { CHECK(st == 3 || st == 6); break; }
    /* a message for Ruby: take it whole, as take_message would */
    if (n - np < 5) break;
    uint32_t len = rusp_pg_u32(b + np + 1);
    if (len < 4 || (long)len + 1 > n - np) break;
    pos = np + (long)len + 1;
  }
  (void)rusp_pg_changes_take();
  rr_readback(h, ncols);
  free(b);
}

/* ---- mysql --------------------------------------------------------------- */
static long my_h;
static void t_mysql(const uint8_t *d, size_t n0) {
  if (n0 < 2) return;
  long ncols = d[0] & 7, eof = d[1] & 1;
  if (!my_h) my_h = rusp_rr_new();
  long h = my_h;
  rusp_rr_begin(h);
  long n = (long)n0 - 2;
  uint8_t *b = dup_exact(d + 2, (size_t)n);
  long pos = rusp_my_cols(h, (const char *)b, 0, n, ncols, eof);
  long st = rusp_my_stop();
  CHECK(pos >= 0 && pos <= n);
  if (st == 0) {
    rusp_rr_set_ncols(h, ncols);
    for (long i = 0; i <= ncols; i++) {
      const char *s = rusp_rr_name(h, i);
      volatile unsigned x = 0;
      for (int q = 0; q < sp_ffi_bin_len; q++) x += (unsigned char)s[q];
    }
    for (int guard = 0; guard < 10000; guard++) {
      long np = rusp_my_rows(h, (const char *)b, pos, n, ncols);
      st = rusp_my_stop();
      CHECK(np >= pos && np <= n);
      if (st == 2) {
        (void)rusp_my_eofkind(); (void)rusp_my_status(); (void)rusp_my_changes(); (void)rusp_my_lastid();
        pos = np;
        break;
      }
      if (st == 1) { CHECK(rusp_my_need() > n - np); break; }
      if (st != 4 && st != 5) { CHECK(st == 3 || st == 6); break; }
      /* a packet for Ruby (read_packet) */
      if (n - np < 4) break;
      long len = rusp_my_u24(b + np);
      if (4 + len > n - np) break;
      pos = np + 4 + len;
    }
  } else {
    CHECK(pos == 0);
    CHECK(st == 1 || st == 3 || st == 5 || st == 6);
  }
  rr_readback(h, ncols);
  free(b);
}

/* ---- escape -------------------------------------------------------------- */
static size_t ref_html(const uint8_t *s, size_t n, char *o) {
  size_t k = 0;
  for (size_t i = 0; i < n; i++) {
    switch (s[i]) {
      case '&': memcpy(o + k, "&amp;", 5); k += 5; break;
      case '<': memcpy(o + k, "&lt;", 4); k += 4; break;
      case '>': memcpy(o + k, "&gt;", 4); k += 4; break;
      case '"': memcpy(o + k, "&quot;", 6); k += 6; break;
      case '\'': memcpy(o + k, "&#39;", 5); k += 5; break;
      default: o[k++] = (char)s[i];
    }
  }
  return k;
}
static size_t ref_json(const uint8_t *s, size_t n, char *o, int safe) {
  static const char hex[] = "0123456789abcdef";
  size_t k = 0;
  o[k++] = '"';
  for (size_t i = 0; i < n; i++) {
    uint8_t c = s[i];
    if (safe && c == 0xE2 && i + 2 < n && s[i + 1] == 0x80 && (s[i + 2] == 0xA8 || s[i + 2] == 0xA9)) {
      memcpy(o + k, s[i + 2] == 0xA8 ? "\\u2028" : "\\u2029", 6); k += 6; i += 2; continue;
    }
    if (c == '"') { o[k++] = '\\'; o[k++] = '"'; }
    else if (c == '\\') { o[k++] = '\\'; o[k++] = '\\'; }
    else if (c == '\n') { o[k++] = '\\'; o[k++] = 'n'; }
    else if (c == '\r') { o[k++] = '\\'; o[k++] = 'r'; }
    else if (c == '\t') { o[k++] = '\\'; o[k++] = 't'; }
    else if (c == '\b') { o[k++] = '\\'; o[k++] = 'b'; }
    else if (c == '\f') { o[k++] = '\\'; o[k++] = 'f'; }
    else if (c < 0x20 || (safe && (c == '<' || c == '>' || c == '&'))) {
      o[k++] = '\\'; o[k++] = 'u'; o[k++] = '0'; o[k++] = '0'; o[k++] = hex[c >> 4]; o[k++] = hex[c & 15];
    } else o[k++] = (char)c;
  }
  o[k++] = '"';
  return k;
}
static sp_String *new_out(size_t prefix) {
  sp_String *s = calloc(1, sizeof *s);
  s->cap = (int64_t)prefix + 1 + (int64_t)(rnd() % 64);
  s->data = malloc((size_t)s->cap);
  memset(s->data, 'p', prefix);
  s->len = (int64_t)prefix;
  s->data[prefix] = 0;
  return s;
}
static void free_out(sp_String *s) { free(s->data); free(s); }
static void t_escape(const uint8_t *d, size_t n) {
  uint8_t *src = dup_exact(d, n);
  char *ref = malloc(n * 12 + 64);
  size_t pre = rnd() % 40;
  /* html */
  fz_out = new_out(pre);
  long r = rusp_html_append(fz_out->data, (const char *)src, (long)n);
  size_t k = ref_html(src, n, ref);
  CHECK(r == (long)(pre + k) && fz_out->len == r && fz_out->data[r] == 0 && memcmp(fz_out->data + pre, ref, k) == 0);
  long sc = rusp_html_scan((const char *)src, (long)n);
  size_t fi = 0; while (fi < n && !rusp_html_extra[src[fi]]) fi++;
  CHECK(sc == (fi == n ? -1 : (long)fi));
  /* aliasing: src inside the buffer is declined */
  CHECK(rusp_html_append(fz_out->data, fz_out->data + 1, fz_out->len - 1 > 0 ? fz_out->len - 1 : 0) == -1);
  free_out(fz_out);
  /* JSON */
  int safe = (int)(rnd() & 1);
  rusp_json_set_html_safe(safe);
  fz_out = new_out(pre);
  r = rusp_json_str_append(fz_out->data, (const char *)src, (long)n);
  k = ref_json(src, n, ref, safe);
  CHECK(r == (long)(pre + k) && fz_out->len == r && memcmp(fz_out->data + pre, ref, k) == 0);
  free_out(fz_out);
  rusp_json_set_html_safe(1);
  /* integer */
  long v = 0;
  if (n >= 8) memcpy(&v, src, 8); else v = (long)(rnd() % 2000) - 1000;
  if (rnd() % 16 == 0) v = rnd() & 1 ? LONG_MIN : LONG_MAX;
  fz_out = new_out(pre);
  r = rusp_int_append(fz_out->data, v);
  char tmp[32]; int tk = snprintf(tmp, sizeof tmp, "%ld", v);
  CHECK(r == (long)pre + tk && memcmp(fz_out->data + pre, tmp, (size_t)tk) == 0);
  free_out(fz_out);
  /* a streamed row: html at a write position, twice, then done */
  fz_out = new_out(pre);
  void *hv = rusp_out_handle(fz_out->data);
  char *w = rusp_out_at(hv);
  w = rusp_out_html(hv, w, (const char *)src, (long)n);
  CHECK(w != NULL);
  if (w) {
    size_t half = n / 2;
    w = rusp_out_html(hv, w, (const char *)src, (long)half);
    CHECK(w != NULL);
    if (w) {
      rusp_out_done(hv, w);
      k = ref_html(src, n, ref);
      size_t k2 = ref_html(src, half, ref + k);
      CHECK(fz_out->len == (int64_t)(pre + k + k2) && memcmp(fz_out->data + pre, ref, k + k2) == 0);
    }
  }
  free_out(fz_out);
  fz_out = NULL;
  free(ref);
  free(src);
}

/* ---- rsa ----------------------------------------------------------------- */
/* input: u32 key length, the packed key (n, e, p, q, dP, dQ, qInv as
   length-prefixed fields), then the message and the random bytes (|n|
   each; short inputs are padded). Signs fresh, then with the returned
   blinding pair, then with a garbage pair: memory safety, and every
   answer is the full 3|n| or nothing. */
/* ---- params -------------------------------------------------------------- */
/* Input: byte 0 the body kind (0 none, 1 urlencoded, 2 JSON), byte 1 where
   the body ends and the query string starts (a fraction of the rest). The
   arena is checked entry by entry: in bounds, every key found at its last
   entry, every key under a prefix found by sub_any and sub_find as
   Params#require builds its table, form fields valid UTF-8, and the same
   input decoded again gives the same arena. The readers also get garbage
   arenas. */
static long pa_brute_last(const uint8_t *a, long alen, long ko0, long kn0) {
  long off = 0, found = -1, ko, kn, vo, vn; int ty;
  while (off < alen) {
    long nx = pa_at(a, alen, off, &ko, &kn, &vo, &vn, &ty);
    if (nx < 0) return -2;
    if (kn == kn0 && memcmp(a + ko, a + ko0, (size_t)kn) == 0) found = pa_pack(vo, vn, ty);
    off = nx;
  }
  return found;
}
static void t_params(const uint8_t *d, size_t n0) {
  if (n0 < 2) return;
  long kind = d[0] % 3;
  size_t rest = n0 - 2, bl = rest * d[1] / 255;
  uint8_t *body = dup_exact(d + 2, bl), *qs = dup_exact(d + 2 + bl, rest - bl);
  long max_obj = 1 + (long)(rnd() % 1000), max_keys = rnd() % 4 == 0 ? 0 : 1 + (long)(rnd() % 10000);
  long max_entries = (long)(rnd() % 1000);
  const char *r = rusp_pa_build((const char *)body, (long)bl, kind, (const char *)qs, (long)(rest - bl), max_obj, max_keys, max_entries);
  long st = rusp_pa_res();
  CHECK(st == 0 || st == -1);
  if (st == 0) {
    long alen = sp_ffi_bin_len;
    uint8_t *a = dup_exact((const uint8_t *)r, (size_t)alen);
    long off = 0, entries = 0, ko, kn, vo, vn, cut; int ty;
    while (off < alen) {
      long nx = pa_at(a, alen, off, &ko, &kn, &vo, &vn, &ty);
      CHECK(nx > off);
      if (nx <= off) break;
      entries++;
      CHECK(ty >= 0 && ty <= 3);
      if (kind != 2) CHECK(ty == 0 && pa_utf8(a + ko, (size_t)kn) && pa_utf8(a + vo, (size_t)vn));
      if (ty == 1) CHECK(vn == 0);
      long want = pa_brute_last(a, alen, ko, kn);
      CHECK(rusp_pa_find((const char *)a, alen, (const char *)a + ko, kn) == want);
      /* the prefix before the first "[", and the sub-key it gives */
      const uint8_t *br = kn > 0 ? memchr(a + ko, '[', (size_t)kn) : NULL;
      if (br) {
        long pl = (long)(br - (a + ko));
        if (pa_under(a, ko, kn, (const char *)a + ko, pl, &cut)) {
          CHECK(rusp_pa_sub_any((const char *)a, alen, (const char *)a + ko, pl) == 1);
          long rl = kn - pl - 2;
          char *rel = malloc((size_t)(rl > 0 ? rl : 1));
          memcpy(rel, a + ko + pl + 1, (size_t)cut);
          memcpy(rel + cut, a + ko + pl + 1 + cut + 1, (size_t)(rl - cut));
          long got = rusp_pa_sub_find((const char *)a, alen, (const char *)a + ko, pl, rel, rl);
          CHECK(got >= 0);
          free(rel);
        }
      }
      off = nx;
    }
    CHECK(entries <= max_entries);
    if (entries > 0) deep++;
    /* deterministic */
    const char *r2 = rusp_pa_build((const char *)body, (long)bl, kind, (const char *)qs, (long)(rest - bl), max_obj, max_keys, max_entries);
    CHECK(rusp_pa_res() == 0 && sp_ffi_bin_len == alen && memcmp(r2, a, (size_t)alen) == 0);
    free(a);
  }
  /* the readers on bytes that are not an arena */
  uint8_t *g = dup_exact(d, n0);
  long k = (long)(rnd() % (n0 + 1));
  rusp_pa_find((const char *)g, (long)n0, (const char *)g, k > 8 ? 8 : k);
  rusp_pa_sub_find((const char *)g, (long)n0, (const char *)g, k > 4 ? 4 : k, (const char *)g, k > 6 ? 6 : k);
  rusp_pa_sub_any((const char *)g, (long)n0, (const char *)g, k > 4 ? 4 : k);
  long ct = rusp_pa_ctype((const char *)g, 0, (long)n0);
  CHECK(ct >= -1 && ct <= 3);
  free(g); free(body); free(qs);
}

/* ---- route --------------------------------------------------------------- */
/* Input: byte 0 picks the verb, the rest is the path (copied to a buffer of
   exactly its size). The trie: /posts/:id(/comments/:cid), /files/ + glob,
   /:slug with a constrained POST, /a/:x/b/:y/c/:z. */
static long rt_h;
static void rt_build(void) {
  rt_h = rusp_rt_new();
  /* id, param, leaf, leaf_ruby, glob, glob_ruby; then its static children */
  rusp_rt_node(rt_h, 0, 3, 0, 0, 0, 0);
  rusp_rt_child(rt_h, "posts", 5, 1); rusp_rt_child(rt_h, "files", 5, 2); rusp_rt_child(rt_h, "a", 1, 7);
  rusp_rt_node(rt_h, 1, 4, 1 | 2, 0, 0, 0);
  rusp_rt_node(rt_h, 2, -1, 0, 0, 1, 0);
  rusp_rt_node(rt_h, 3, -1, 1 | 2, 2, 0, 0);
  rusp_rt_node(rt_h, 4, -1, 1 | 8 | 16, 0, 0, 0);
  rusp_rt_child(rt_h, "comments", 8, 5);
  rusp_rt_node(rt_h, 5, 6, 1 | 2, 0, 0, 0);
  rusp_rt_node(rt_h, 6, -1, 1, 0, 0, 0);
  rusp_rt_node(rt_h, 7, 8, 0, 0, 0, 0);
  rusp_rt_node(rt_h, 8, -1, 0, 0, 0, 0);
  rusp_rt_child(rt_h, "b", 1, 9);
  rusp_rt_node(rt_h, 9, 10, 0, 0, 0, 0);
  rusp_rt_node(rt_h, 10, -1, 0, 0, 0, 0);
  rusp_rt_child(rt_h, "c", 1, 11);
  rusp_rt_node(rt_h, 11, 12, 0, 0, 0, 0);
  rusp_rt_node(rt_h, 12, -1, 1, 0, 0, 0);
}
static void t_route(const uint8_t *d, size_t n0) {
  if (!rt_h) rt_build();
  if (n0 < 1) return;
  static const long verbs[] = { 1, 2, 4, 8, 16, 32, 64, 0, -1 };
  long verb = verbs[d[0] % 9];
  size_t n = n0 - 1;
  uint8_t *p = dup_exact(d + 1, n);
  long len = (long)n;
  if (len > 0 && (rnd() & 1)) len = (long)(rnd() % (uint64_t)(n + 1)); /* (the router trims trailing slashes) */
  long r = rusp_rt_match(rt_h, (const char *)p, len, verb);
  CHECK(r >= -2 && r < 13 * 2);
  long ns = rusp_rt_nseg();
  CHECK(ns >= 0 && ns <= 64);
  if (r >= 0) {
    deep++;
    long prev = 0;
    for (long i = 0; i < ns; i++) {
      long sg = rusp_rt_seg(i);
      long off = sg & 0xFFFFFF, sl = (sg >> 24) & 0xFFFFFF, glob = (sg >> 48) & 1;
      CHECK(sg >= 0 && off >= prev && off + sl <= len);
      if (glob) CHECK(i == ns - 1 && off + sl == len && (r & 1) == 1);
      else CHECK(sl > 0 && memchr(p + off, '/', (size_t)sl) == NULL);
      prev = off + sl;
    }
  } else {
    CHECK(ns == 0);
  }
  CHECK(rusp_rt_seg(ns) == -1 && rusp_rt_seg(-1) == -1);
  free(p);
}

static void t_rsa(const uint8_t *d, size_t n0) {
  if (n0 < 4) return;
  size_t kl = ((size_t)d[0] << 24) | ((size_t)d[1] << 16) | ((size_t)d[2] << 8) | d[3];
  if (kl > n0 - 4) kl = n0 - 4;
  uint8_t *key = dup_exact(d + 4, kl);
  long nb = kl >= 4 ? (long)(((size_t)key[0] << 24) | ((size_t)key[1] << 16) | ((size_t)key[2] << 8) | key[3]) : 0;
  if (nb < 0 || nb > 1100) nb = 128;
  if (nb == 0) nb = 128;
  size_t rest = n0 - 4 - kl;
  uint8_t *msg = calloc((size_t)nb, 1), *rb = calloc((size_t)nb, 1);
  for (long i = 0; i < nb; i++) {
    msg[i] = (size_t)i < rest ? d[4 + kl + i] : (uint8_t)rnd();
    rb[i] = (size_t)(nb + i) < rest ? d[4 + kl + nb + i] : (uint8_t)rnd();
  }
  msg[0] = 0;
  uint8_t *m = dup_exact(msg, (size_t)nb), *r = dup_exact(rb, (size_t)nb);
  const char *out = rusp_rsa_private((const char *)key, (long)kl, (const char *)m, nb, (const char *)r, nb, "", 0);
  long res = rusp_rsa_result();
  CHECK(res == -1 || (res == nb && sp_ffi_bin_len == 3 * nb));
  if (res == nb) {
    deep++;
    uint8_t *pair = dup_exact((const uint8_t *)out + nb, (size_t)(2 * nb));
    uint8_t *sig1 = dup_exact((const uint8_t *)out, (size_t)nb);
    out = rusp_rsa_private((const char *)key, (long)kl, (const char *)m, nb, "", 0, (const char *)pair, 2 * nb);
    CHECK(rusp_rsa_result() == nb && memcmp(out, sig1, (size_t)nb) == 0); /* deterministic signature, any blinding */
    for (long i = 0; i < 2 * nb; i++) pair[i] ^= (uint8_t)rnd();
    out = rusp_rsa_private((const char *)key, (long)kl, (const char *)m, nb, "", 0, (const char *)pair, 2 * nb);
    res = rusp_rsa_result();
    CHECK(res == -1 || (res == nb && memcmp(out, sig1, (size_t)nb) == 0)); /* a bad pair: refused, never a wrong signature */
    free(pair); free(sig1);
  }
  free(key); free(msg); free(rb); free(m); free(r);
}

/* ---- wshs ------------------------------------------------------------------ */
/* A close frame (payload p[0, n), masked with a zero key) to a fresh socket:
   what the socket writes back must be want[0, wn). */
static void close_case(long h, const char *p, int n, const char *want, int wn) {
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) return;
  CHECK(rusp_ws_open(h, sv[0], 0, "", 0, 0) == 0);
  char f[64] = { (char)0x88, (char)(0x80 | n), 0, 0, 0, 0 };
  memcpy(f + 6, p, (size_t)n);
  CHECK(rusp_ws_begin_s(h, sv[0], f, 6 + n, 0) == 0);
  while (rusp_ws_next(h) > 0) {}
  rusp_ws_end(h);
  rusp_ws_flush_now(h, sv[0]);
  char out[64];
  long got = (long)read(sv[1], out, sizeof out);
  CHECK(got == wn && memcmp(out, want, (size_t)wn) == 0);
  CHECK(rusp_ws_free(h, sv[0]) == 0);
  close(sv[1]);
}
static void close_cases(long h) {
  close_case(h, "", 0, "\x88\x00", 2);                         /* nothing: nothing back */
  close_case(h, "\x03\xe8ok", 4, "\x88\x02\x03\xe8", 4);         /* 1000 and a reason: 1000 */
  close_case(h, "\x0f\xa0", 2, "\x88\x02\x0f\xa0", 4);           /* 4000 (private use): 4000 */
  close_case(h, "\x03\xe7", 2, "\x88\x02\x03\xea", 4);           /* 999: 1002 */
  close_case(h, "\x03\xed", 2, "\x88\x02\x03\xea", 4);           /* 1005 (never sent): 1002 */
  close_case(h, "\x0b\xb8", 2, "\x88\x02\x0b\xb8", 4);           /* 3000: 3000 */
  close_case(h, "\x07\xd0", 2, "\x88\x02\x03\xea", 4);           /* 2000 (reserved): 1002 */
  close_case(h, "\x03", 1, "\x88\x02\x03\xea", 4);               /* one byte: 1002 */
  close_case(h, "\x03\xe8\xff", 3, "\x88\x02\x03\xef", 4);       /* a reason not UTF-8: 1007 */
  close_case(h, "\x03\xe8\xed\xa0\x80", 5, "\x88\x02\x03\xef", 4); /* a surrogate: 1007 */
  close_case(h, "\x03\xe8\xc3\xa9", 4, "\x88\x02\x03\xe8", 4);  /* UTF-8: 1000 */
}

/* The idle timeout (rusp_ws_sweep, 2,000 ms): half way a probe, closed only
   once probed and still silent, kept by a pong. */
static void idle_cases(long h) {
  int a[2], b[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, a) != 0 || socketpair(AF_UNIX, SOCK_STREAM, 0, b) != 0) return;
  CHECK(rusp_ws_open(h, a[0], 0, "", 0, 0) == 0);
  CHECK(rusp_ws_open(h, b[0], 0, "", 0, 0) == 0);
  long top = (a[0] > b[0] ? a[0] : b[0]) + 1;
  char out[16];
  rusp_ws_pass(h, 900);
  CHECK(rusp_ws_sweep(h, 0, top, 60000, 2000) == 0);  /* not half way yet */
  rusp_ws_pass(h, 2600);                               /* a late visit, past the limit: */
  CHECK(rusp_ws_sweep(h, 0, top, 60000, 2000) == 0);  /* probed, not closed */
  CHECK(rusp_ws_has(h, a[0]) == 1 && rusp_ws_has(h, b[0]) == 1);
  rusp_ws_uncork(h, 0);
  CHECK(read(a[1], out, sizeof out) == 2 && memcmp(out, "\x89\x00", 2) == 0);
  CHECK(read(b[1], out, sizeof out) == 2 && memcmp(out, "\x89\x00", 2) == 0);
  /* b answers with a (masked, empty) pong */
  CHECK(rusp_ws_begin_s(h, b[0], "\x8a\x80\x01\x02\x03\x04", 6, 2700) == 0);
  while (rusp_ws_next(h) > 0) {}
  rusp_ws_end(h);
  rusp_ws_pass(h, 3700);
  CHECK(rusp_ws_sweep(h, 0, top, 60000, 2000) == 1);  /* a, probed and silent: closed */
  CHECK(rusp_ws_has(h, a[0]) == 2 && rusp_ws_has(h, b[0]) == 1);
  rusp_ws_pass(h, 5000);                               /* b: half way again, probed again */
  CHECK(rusp_ws_sweep(h, 0, top, 60000, 2000) == 0 && rusp_ws_has(h, b[0]) == 1);
  CHECK(rusp_ws_free(h, a[0]) == 0 && rusp_ws_free(h, b[0]) == 0);
  close(a[1]); close(b[1]);
}

static long hs_h;
static void t_wshs(const uint8_t *d, size_t n0) {
  if (!hs_h) {
    hs_h = rusp_ws_loop(-1, 1 << 20);
    CHECK(rusp_ws_cable_path(hs_h, "/cable", 6) == 0);
    CHECK(rusp_ws_cable_path(hs_h, "/c2", 3) == 0);
    close_cases(hs_h);
    idle_cases(hs_h);
  }
  long h = hs_h;
  rusp_ws_hs_flags(h, (rnd() % 8 == 0 ? 1 : 0) | (rnd() % 4 == 0 ? 2 : 0));
  long n = (long)n0;
  uint8_t *b = dup_exact(d, n0);
  int sv[2];
  if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) { free(b); return; }
  long mf = 1 + (long)(rnd() % 120);
  long c = rusp_ws_hs(h, sv[0], b, n, 0, 8192, mf, 1);
  CHECK(rusp_ws_has(h, sv[0]) == 0);
  long r = rusp_ws_hs(h, sv[0], b, n, 0, 8192, mf, 0);
  CHECK(r == 0 || r == 1);
  CHECK(c == r);
  if (r == 1) {
    deep++;
    CHECK(rusp_head_parse((const char *)b, 0, n, 200) == n - 4);
    CHECK(rusp_ws_has(h, sv[0]) == 1);
    const char *hd = rusp_ws_head_bin(h, sv[0]);
    long hl = sp_ffi_bin_len;
    CHECK(hl >= 2 && hd[0] == '/');
    const char *nl = memchr(hd, '\n', (size_t)hl);
    CHECK(nl != NULL);
    if (nl) {
      CHECK(nl - hd < n && memcmp(hd, b + 4, (size_t)(nl - hd)) == 0);
      long rest = hl - (long)(nl - hd) - 1;
      CHECK(rest == 0 || (rest >= 2 && hd[hl - 2] == 13 && hd[hl - 1] == 10));
      for (const char *q = nl + 1; q + 14 <= hd + hl; q++)
        if ((q == nl + 1 || q[-1] == 10) && (strncasecmp(q, "upgrade:", 8) == 0 || strncasecmp(q, "sec-websocket-", 14) == 0)) CHECK(0);
    }
    CHECK(rusp_ws_flush_now(h, sv[0]) == 1);
    char out[1024];
    long got = (long)read(sv[1], out, sizeof out - 1);
    CHECK(got > 40);
    if (got > 40) {
      out[got] = 0;
      CHECK(memcmp(out, "HTTP/1.1 101 Switching Protocols\r\n", 34) == 0);
      CHECK(memcmp(out + got - 20, "\x81\x12{\"type\":\"welcome\"}", 20) == 0);
      static const char sample[] = "\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";
      long sl = (long)sizeof sample - 1;
      int has = 0;
      for (long q = 0; q + sl <= n && !has; q++) has = memcmp(b + q, sample, (size_t)sl) == 0;
      if (has) CHECK(strstr(out, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != NULL);
    }
    /* shared frames around one of its own: joined for one write, in order */
    static long f1, f2;
    if (!f1) { f1 = rusp_ws_frame(h, "\x81\x01x", 3); f2 = rusp_ws_frame(h, "\x81\x02yy", 4); }
    CHECK(rusp_ws_share(h, sv[0], f1) == 1);
    CHECK(rusp_ws_send_frame(h, sv[0], 1, "abc", 3) == 1);
    CHECK(rusp_ws_share(h, sv[0], f2) == 1);
    CHECK(rusp_ws_flush_now(h, sv[0]) == 1);
    got = (long)read(sv[1], out, sizeof out);
    CHECK(got == 12 && memcmp(out, "\x81\x01x\x81\x03" "abc\x81\x02yy", 12) == 0);
    CHECK(rusp_ws_head_set(h, sv[0], "/x\nA: b\r\n", 10) == 0);
    rusp_ws_head_bin(h, sv[0]);
    CHECK(sp_ffi_bin_len == 10);
    CHECK(rusp_ws_free(h, sv[0]) == 0); /* (closes sv[0]) */
    rusp_ws_head_bin(h, sv[0]);
    CHECK(sp_ffi_bin_len == 0);
  } else {
    CHECK(rusp_ws_has(h, sv[0]) == 0);
    close(sv[0]);
  }
  close(sv[1]);
  free(b);
}

/* ---- wsdata ------------------------------------------------------------------ */
/* The JSON of a scanned data object, the plain way (byte by byte), to check
   rusp_ws_view_json against. */
static long dv_ref_str(char *o, const uint8_t *s, long n, int html) {
  long w = 0;
  o[w++] = '"';
  for (long i = 0; i < n; i++) {
    uint8_t c = s[i];
    if (c < 32 || c == '"' || c == '\\' || (html && (c == '<' || c == '>' || c == '&'))) w += sprintf(o + w, "\\u%04x", c);
    else o[w++] = (char)c;
  }
  o[w++] = '"';
  return w;
}
static long dv_ref_json(char *o, const uint8_t *b, const int64_t *tok, int html) {
  long w = 0, nf = tok[2];
  o[w++] = '{';
  int first = 1;
  for (long j = 0; j < nf; j++) {
    const int64_t *f = tok + 8 + 6 * j, *v = f;
    int dup = 0;
    for (long q = 0; q < j; q++) { const int64_t *g = tok + 8 + 6 * q; if (g[2] == f[2] && memcmp(b + g[1], b + f[1], (size_t)f[2]) == 0) dup = 1; }
    if (dup) continue;
    for (long q = j + 1; q < nf; q++) { const int64_t *g = tok + 8 + 6 * q; if (g[2] == f[2] && memcmp(b + g[1], b + f[1], (size_t)f[2]) == 0) v = g; }
    if (!first) o[w++] = ',';
    first = 0;
    w += dv_ref_str(o + w, b + f[1], f[2], html);
    o[w++] = ':';
    if (v[3] == 0) w += dv_ref_str(o + w, b + v[4], v[5], html);
    else if (v[3] == 1) w += sprintf(o + w, "%lld", (long long)v[4]);
    else w += sprintf(o + w, "%s", v[3] == 2 ? "true" : v[3] == 3 ? "false" : "null");
  }
  o[w++] = '}';
  return w;
}

static long dv_h, dv_cid, dv_sid, dv_iter;
#define DV_FD (WS_FD0 + 40)
static void t_wsdata(const uint8_t *d, size_t n0) {
  if (!dv_h) {
    dv_h = rusp_ws_loop(-1, 1 << 20);
    static const char raw[] = "{\\\"channel\\\":\\\"A\\\"}";
    static const char pre[] = "{\"identifier\":\"{\\\"channel\\\":\\\"A\\\"}\",\"message\":";
    dv_cid = rusp_ws_ident_new(dv_h, raw, (long)strlen(raw), pre, (long)strlen(pre));
    CHECK(dv_cid > 0);
    dv_sid = rusp_ws_stream_new(dv_h);
  }
  long h = dv_h;
  if (dv_iter++ % 256 == 0) {
    if (rusp_ws_has(h, DV_FD)) { rusp_ws_stream_del(h, DV_FD, dv_cid, dv_sid); rusp_ws_sub_del(h, DV_FD, dv_cid); rusp_ws_free(h, DV_FD); }
    CHECK(rusp_ws_open(h, DV_FD, 0, "", 0, 0) == 0);
    CHECK(rusp_ws_sub_add(h, DV_FD, dv_cid, 0, 4) == 1);
    CHECK(rusp_ws_stream_add(h, DV_FD, dv_cid, dv_sid) >= 0);
  }
  long n = (long)n0;
  uint8_t *b = dup_exact(d, n0);
  long k = rusp_ws_known_sub(h, b, 0, n);
  CHECK(k == -1 || k == 0 || k == dv_cid);
  if (rusp_cable_scan(b, 0, n, cs_tok, cs_kt) == 1) {
    deep++;
    CHECK(cs_tok[3] >= 0 && cs_tok[4] >= 0 && cs_tok[3] + cs_tok[4] <= n);
    CHECK(cs_tok[5] >= -2);
    if (cs_tok[5] != -2) CHECK(cs_tok[6] >= 0 && cs_tok[7] >= 0 && cs_tok[6] + cs_tok[7] <= n);
    int html = (int)(rnd() % 2);
    const char *j = rusp_ws_view_json(h, b, n, cs_tok, html);
    long jl = sp_ffi_bin_len;
    CHECK(jl >= 2 && j[0] == '{' && j[jl - 1] == '}');
    char *js = malloc((size_t)jl + 1);
    memcpy(js, j, (size_t)jl); js[jl] = 0;
    char *rj = malloc((size_t)n * 6 + 64);
    long rl = dv_ref_json(rj, b, cs_tok, html);
    CHECK(rl == jl && memcmp(rj, js, (size_t)jl) == 0);
    free(rj);
    for (long q = 0; q < jl; q++) CHECK((unsigned char)js[q] >= 32 && (unsigned char)js[q] < 128 && (!html || (js[q] != '<' && js[q] != '>' && js[q] != '&')));
    int64_t nf = cs_tok[2];
    for (int64_t f = 0; f < nf; f++) {
      int64_t *fl = cs_tok + 8 + 6 * f;
      long o = rusp_ws_dv_find(b, n, cs_tok, (const char *)b + fl[1], fl[2]);
      CHECK(o >= 8 + 6 * f && (o - 8) % 6 == 0 && o < 8 + 6 * nf);
      /* the key once in the JSON (keys free of < > &, whose escapes change
         them, and of : and , -- a key ':true,' after "t":true reads twice:
         "t":true,":true,": -- found by a text search for "key":) */
      if (fl[2] < 60 && !memchr(b + fl[1], '<', (size_t)fl[2]) && !memchr(b + fl[1], '>', (size_t)fl[2]) && !memchr(b + fl[1], '&', (size_t)fl[2]) &&
          !memchr(b + fl[1], ':', (size_t)fl[2]) && !memchr(b + fl[1], ',', (size_t)fl[2])) {
        char pat[64]; pat[0] = '"'; memcpy(pat + 1, b + fl[1], (size_t)fl[2]); pat[fl[2] + 1] = '"'; pat[fl[2] + 2] = ':'; pat[fl[2] + 3] = 0;
        int count = 0;
        for (char *q = js; (q = strstr(q, pat)); q++) if (q == js + 1 || q[-1] == ',') count++;
        CHECK(count == 1);
      }
    }
    free(js);
    CHECK(rusp_ws_dv_find(b, n, cs_tok, "\x01no such key", 12) == -1);
    CHECK(rusp_ws_send_view(h, DV_FD, dv_cid, b, n, cs_tok, html) >= 0);
    CHECK(rusp_ws_deliver_view(h, dv_sid, b, n, cs_tok, html) >= 0);
    /* tokens that do not describe these bytes: refused, never read */
    if (nf > 0) {
      int64_t *fl = cs_tok + 8 + 6 * (rnd() % (uint64_t)nf);
      int64_t save = fl[1];
      fl[1] = n + 1 + (int64_t)(rnd() % 1000);
      CHECK(rusp_ws_send_view(h, DV_FD, dv_cid, b, n, cs_tok, html) == -1);
      CHECK(rusp_ws_dv_find(b, n, cs_tok, "a", 1) == -1);
      rusp_ws_view_json(h, b, n, cs_tok, html);
      CHECK(sp_ffi_bin_len == 0);
      fl[1] = save;
    }
  }
  free(b);
}

/* A large append into a small buffer: rusp_room's "size it once" path
   asked the runtime for half the room and counted on its doubling; this
   stand-in grows to exactly what is asked, so ASan sees any write past
   the room actually granted. */
static void escape_fixed(void) {
  for (size_t n = 16; n < 4096; n = n * 3 / 2 + 1) {
    char *src = malloc(n);
    memset(src, 'a', n);
    fz_out = new_out(2);
    long r = rusp_html_append(fz_out->data, src, (long)n);
    cur = (uint8_t *)src; curn = n;
    CHECK(r == (long)(2 + n) && fz_out->len == r && fz_out->data[r] == 0);
    free_out(fz_out);
    fz_out = new_out(2);
    r = rusp_json_str_append(fz_out->data, src, (long)n);
    CHECK(r == (long)(2 + n + 2));
    free_out(fz_out);
    fz_out = NULL;
    free(src);
  }
}

/* ---- filter --------------------------------------------------------------- */
static void t_filter(const uint8_t *d, size_t n) {
  uint8_t *src = dup_exact(d, n);
  const char *out = rusp_tm_filter((const char *)src, (long)n);
  size_t k = strlen(out);
  CHECK(k < tm_out_cap); /* (the output is cut at the buffer, never past it) */
  /* all of it is readable as a C string (a NUL in the text cut the line) */
  char *ref = malloc(tm_out_cap);
  CHECK(tm_redact((const char *)src, n, ref, tm_out_cap) == k);
  free(ref);
  char *once = malloc(k + 1); memcpy(once, out, k + 1);
  if (k == n && memcmp(once, src, n) == 0) {
    /* nothing filtered */
  } else {
    deep++;
  }
  /* filtering what was filtered changes nothing (the marker is no secret) */
  const char *twice = rusp_tm_filter(once, (long)k);
  CHECK(strlen(twice) == k && memcmp(twice, once, k) == 0);
  free(once); free(src);
}

/* Four threads filter lines of many sizes at once; each answer must be the
   one a single thread computed (a shared output buffer was overwritten,
   or reallocated from under another thread's tm_redact). */
#define FT_N 24
static char *ft_in[FT_N], *ft_want[FT_N]; static size_t ft_len[FT_N];
static long ft_bad = 0;
static void *ft_run(void *arg) {
  long id = (long)arg;
  for (int r = 0; r < 400; r++) {
    int i = (int)((r * 7 + id * 5) % FT_N);
    const char *got = rusp_tm_filter(ft_in[i], (long)ft_len[i]);
    if (strcmp(got, ft_want[i]) != 0) __atomic_fetch_add(&ft_bad, 1, __ATOMIC_SEQ_CST);
  }
  return NULL;
}
static void filter_threads(void) {
  for (int i = 0; i < FT_N; i++) {
    size_t n = 64 + ((size_t)i * i * 211) % 70000;
    char *s = malloc(n + 1);
    for (size_t j = 0; j < n; j++) s[j] = (char)('a' + (j * 31 + i) % 26);
    memcpy(s, "GET /x?password=", 16);
    if (n > 40) memcpy(s + n - 20, "&token=abcdef ", 14);
    s[n] = 0;
    ft_in[i] = s; ft_len[i] = n;
    const char *w = rusp_tm_filter(s, (long)n);
    ft_want[i] = strdup(w);
  }
  pthread_t th[4];
  for (long t = 0; t < 4; t++) pthread_create(&th[t], NULL, ft_run, (void *)t);
  for (int t = 0; t < 4; t++) pthread_join(th[t], NULL);
  cur = (uint8_t *)"threads"; curn = 7;
  CHECK(ft_bad == 0);
  for (int i = 0; i < FT_N; i++) { free(ft_in[i]); free(ft_want[i]); }
}

int main(int argc, char **argv) {
  if (argc < 4) { fprintf(stderr, "usage: native_harness TARGET ITERS SEED FILE...\n"); return 2; }
  target = argv[1];
  long iters = atol(argv[2]); rs ^= (uint64_t)atol(argv[3]) * 0x9e3779b97f4a7c15ull;
  void (*fn)(const uint8_t *, size_t) =
    !strcmp(target, "head") ? t_head : !strcmp(target, "cable") ? t_cable : !strcmp(target, "pg") ? t_pg :
    !strcmp(target, "mysql") ? t_mysql : !strcmp(target, "escape") ? t_escape : !strcmp(target, "rsa") ? t_rsa : !strcmp(target, "ws") ? t_ws :
    !strcmp(target, "params") ? t_params : !strcmp(target, "route") ? t_route :
    !strcmp(target, "wshs") ? t_wshs : !strcmp(target, "wsdata") ? t_wsdata :
    !strcmp(target, "filter") ? t_filter : NULL;
  if (!fn) { fprintf(stderr, "unknown target %s\n", target); return 2; }
  if (fn == t_filter) filter_threads();
  if (fn == t_escape) escape_fixed();
  static uint8_t fbuf[1 << 20];
  for (int i = 4; i < argc; i++) {
    FILE *f = fopen(argv[i], "rb"); if (!f) continue;
    size_t n = fread(fbuf, 1, sizeof fbuf, f); fclose(f);
    add(fbuf, n);
  }
  if (!ns) { fprintf(stderr, "no seeds\n"); return 2; }
  int nseed = ns;
  static uint8_t d[1 << 18];
  /* every seed once as it is (ITERS 0: replay the files given) */
  for (int i = 0; i < nseed; i++) { cur = seeds[i].p; curn = seeds[i].n; fn(seeds[i].p, seeds[i].n); }
  for (long it = 0; it < iters; it++) {
    blob *s = &seeds[rnd() % (uint64_t)ns];
    size_t n = s->n < sizeof d ? s->n : sizeof d;
    memcpy(d, s->p, n);
    int k = rnd() % 10 == 0 ? 0 : 1 + (int)(rnd() % 6);
    while (k--) {
      size_t i = n ? rnd() % n : 0;
      switch (rnd() % 11) {
      case 0: if (n) d[i] = (uint8_t)rnd(); break;
      case 1: if (n) d[i] ^= (uint8_t)(1 << (rnd() % 8)); break;
      case 2: if (n > 1) n = i + 1; break;
      case 3: if (n + 9 < sizeof d) {
          static const uint8_t magic[][9] = { {0xff,0xff,0xff,0xff}, {0x7f,0xff,0xff,0xff}, {0,0,0,0}, {0x80,0,0,0},
            {0xfe,0xff,0xff,0xff,0xff,0xff,0xff,0xff,0x7f}, {0xfc,0xff,0xff}, {0xfd,0xff,0xff,0xff}, {0xfb}, {0,0,0,4} };
          int mi = (int)(rnd() % 9); size_t ml = mi == 4 ? 9 : 4;
          memmove(d + i + ml, d + i, n - i); memcpy(d + i, magic[mi], ml); n += ml;
        } break;
      case 4: if (n) { size_t l = 1 + rnd() % 64; if (i + l > n) l = n - i; memmove(d + i, d + i + l, n - i - l); n -= l; } break;
      case 5: if (n && n + 300 < sizeof d) { size_t l = 1 + rnd() % 256; if (i + l > n) l = n - i; memmove(d + i + l, d + i, n - i); n += l; } break;
      case 6: { blob *o = &seeds[rnd() % (uint64_t)ns]; size_t j = rnd() % o->n, l = o->n - j; if (i + l > sizeof d) l = sizeof d - i; memcpy(d + i, o->p + j, l); n = i + l; } break;
      case 7: if (n + 2 < sizeof d) { static const char cs[] = "\r\n\0\t \\\"{}:,%&<>'\xe2\x80\xa8"; memmove(d + i + 1, d + i, n - i); d[i] = (uint8_t)cs[rnd() % (sizeof cs - 1)]; n++; } break;
      case 8: if (n) { uint32_t v = (uint32_t)rnd() % 300; d[i] = (uint8_t)v; } break;
      case 9: if (n > 1 && n + 2 < sizeof d) { size_t r = 1 + rnd() % 32; if (n + r * 16 < sizeof d) { size_t l = 1 + rnd() % 16; if (i + l > n) l = n - i; for (size_t q = 0; q < r; q++) { memmove(d + i + l, d + i, n - i); n += l; } } } break;
      default: if (n > 8) { size_t a = rnd() % n, b = rnd() % n; uint8_t t = d[a]; d[a] = d[b]; d[b] = t; } break;
      }
    }
    cur = d; curn = n;
    fn(d, n);
    if (ns < 4096 && rnd() % 2048 == 0) add(d, n);
    if ((it + 1) % 200000 == 0) fprintf(stderr, "%s: %ld inputs\n", target, it + 1);
  }
  fprintf(stderr, "%s done: %ld inputs (%ld parsed whole), %d seeds, %ld failed checks\n", target, iters, deep, nseed, fails);
  return fails ? 1 : 0;
}
