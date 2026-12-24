/* Hand-written C WebSocket server: the "what would a C programmer do"
 * ceiling for bench/ws_run.rb (Action Cable JSON protocol, port 7315).
 *
 *   cc -O2 -o bench/bin/c-ws bench/c-ws/server.c -lpthread
 *   PORT=7315 THREADS=8 bench/bin/c-ws
 *
 * Self-contained: RFC 6455 handshake with an embedded SHA-1 and base64,
 * frame parsing with unmasking (8 bytes at a time), ping/pong/close,
 * fragmented messages, UTF-8 validation of text messages, close codes
 * 1002/1007/1009 on protocol errors.
 *
 * Protocol (the same as bench/ws-{go,rust,bun,node} and examples/wsbench):
 *   on connect                  -> {"type":"welcome"}
 *   {"command":"subscribe","identifier":I}
 *                               -> {"identifier":I,"type":"confirm_subscription"}
 *                                  (I must decode to an object with "channel":"BenchChannel")
 *   {"command":"message","identifier":I,"data":D}, D = JSON text of an object
 *     with "action":"echo"      -> {"identifier":I,"message":<D re-serialized>} to the sender
 *     with "action":"broadcast" -> the same to every subscriber on every loop
 * The envelope is parsed with a small validating JSON scanner, the data
 * string is unescaped and parsed as JSON, and the message is re-serialized
 * (compact: the scanner re-emits every token; numbers keep their digits).
 *
 * Threading: one event loop (kqueue on macOS/BSD, epoll on Linux) per core,
 * all sharing one listening socket; each wake-up accepts a single
 * connection so connections spread over the loops. A connection lives on
 * one loop for its whole life; nothing about it is shared.
 *
 * Broadcast: each loop keeps an array of its own subscribers. A broadcast
 * frame is built once; the originating loop copies it into its local
 * subscribers' output buffers immediately and queues one refcounted copy
 * for every other loop. At the end of the pass the queued frames go to
 * each other loop's inbox (a mutex-guarded array, one lock per loop per
 * pass, not per message) and that loop is woken (EVFILT_USER / eventfd)
 * unless a wake-up is already pending (an atomic flag coalesces them).
 *
 * Corking: frames for a socket are appended to its output buffer during a
 * pass and leave in a single write() per socket at the end of the pass
 * (uWebSockets does the same). Output buffers come from a per-loop free
 * list and go back to it once drained, so an idle socket holds no buffer:
 * about 100 bytes of user-space state plus the kernel's socket buffers.
 */
#define _GNU_SOURCE
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/resource.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <signal.h>
#ifdef __linux__
#include <sys/epoll.h>
#include <sys/eventfd.h>
#else
#include <sys/event.h>
#endif

#define SCRATCH (64 * 1024)
#define MAX_MESSAGE (1 << 20)       /* close 1009 above this */
#define MAX_PENDING (16 << 20)      /* a socket this far behind is dropped */
#define OUTBUF 4096
#define FREELIST 256

/* ---- SHA-1 (FIPS 180-1), only for the handshake ---------------------------- */
static uint32_t rol(uint32_t x, int n) { return (x << n) | (x >> (32 - n)); }

static void sha1_block(uint32_t h[5], const uint8_t *p) {
  uint32_t w[80];
  for (int i = 0; i < 16; i++) w[i] = (uint32_t)p[4 * i] << 24 | (uint32_t)p[4 * i + 1] << 16 | (uint32_t)p[4 * i + 2] << 8 | p[4 * i + 3];
  for (int i = 16; i < 80; i++) w[i] = rol(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);
  uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
  for (int i = 0; i < 80; i++) {
    uint32_t f, k;
    if (i < 20) { f = (b & c) | (~b & d); k = 0x5A827999; }
    else if (i < 40) { f = b ^ c ^ d; k = 0x6ED9EBA1; }
    else if (i < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC; }
    else { f = b ^ c ^ d; k = 0xCA62C1D6; }
    uint32_t t = rol(a, 5) + f + e + k + w[i];
    e = d; d = c; c = rol(b, 30); b = a; a = t;
  }
  h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
}

static void sha1(const uint8_t *msg, size_t len, uint8_t out[20]) {
  uint32_t h[5] = { 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0 };
  size_t i = 0;
  for (; i + 64 <= len; i += 64) sha1_block(h, msg + i);
  uint8_t tail[128] = { 0 };
  size_t r = len - i;
  memcpy(tail, msg + i, r);
  tail[r] = 0x80;
  size_t tl = r + 1 + 8 <= 64 ? 64 : 128;
  uint64_t bits = (uint64_t)len * 8;
  for (int k = 0; k < 8; k++) tail[tl - 1 - k] = (uint8_t)(bits >> (8 * k));
  sha1_block(h, tail);
  if (tl == 128) sha1_block(h, tail + 64);
  for (int k = 0; k < 5; k++) { out[4 * k] = (uint8_t)(h[k] >> 24); out[4 * k + 1] = (uint8_t)(h[k] >> 16); out[4 * k + 2] = (uint8_t)(h[k] >> 8); out[4 * k + 3] = (uint8_t)h[k]; }
}

static size_t base64(const uint8_t *in, size_t n, char *out) {
  static const char T[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  size_t o = 0, i = 0;
  for (; i + 3 <= n; i += 3) {
    uint32_t v = (uint32_t)in[i] << 16 | (uint32_t)in[i + 1] << 8 | in[i + 2];
    out[o++] = T[v >> 18]; out[o++] = T[(v >> 12) & 63]; out[o++] = T[(v >> 6) & 63]; out[o++] = T[v & 63];
  }
  if (n - i == 1) { uint32_t v = (uint32_t)in[i] << 16; out[o++] = T[v >> 18]; out[o++] = T[(v >> 12) & 63]; out[o++] = '='; out[o++] = '='; }
  else if (n - i == 2) { uint32_t v = (uint32_t)in[i] << 16 | (uint32_t)in[i + 1] << 8; out[o++] = T[v >> 18]; out[o++] = T[(v >> 12) & 63]; out[o++] = T[(v >> 6) & 63]; out[o++] = '='; }
  return o;
}

/* ---- buffers ----------------------------------------------------------------- */
typedef struct { char *p; size_t len, cap; } buf_t;

static void buf_grow(buf_t *b, size_t need) {
  size_t c = b->cap ? b->cap : 256;
  while (c < need) c *= 2;
  char *p = realloc(b->p, c);
  if (!p) { perror("realloc"); exit(1); }
  b->p = p; b->cap = c;
}
static inline void reserve(buf_t *b, size_t extra) { if (b->len + extra > b->cap) buf_grow(b, b->len + extra); }
static inline void put(buf_t *b, const void *s, size_t n) { reserve(b, n); memcpy(b->p + b->len, s, n); b->len += n; }
static inline void putch(buf_t *b, char c) { reserve(b, 1); b->p[b->len++] = c; }
#define PUT(b, lit) put((b), lit, sizeof(lit) - 1)
static void buf_free(buf_t *b) { free(b->p); b->p = NULL; b->len = b->cap = 0; }

/* ---- connection and loop state ---------------------------------------------- */
enum { S_HTTP, S_OPEN, S_CLOSING };

typedef struct conn {
  int fd;
  int sub_idx;                 /* index in loop->rooms[room], -1 if not subscribed */
  int room;                    /* "room":"r<N>" of the identifier (bench/scale_run.rb), else 0 */
  uint8_t state, closed, dirty, want_write, frag_op;
  buf_t in;                    /* unparsed tail of the input (usually empty, then unallocated) */
  buf_t out; size_t out_off;   /* corked output */
  buf_t frag;                  /* fragmented message being reassembled */
  char *ident; size_t ident_len; /* raw JSON string token of the subscription identifier */
} conn_t;

typedef struct { atomic_int refs; uint32_t len; int room; char data[]; } msg_t;

typedef struct { msg_t **v; int n, cap; } msgvec_t;
static void msgvec_push(msgvec_t *q, msg_t *m) {
  if (q->n == q->cap) { q->cap = q->cap ? q->cap * 2 : 64; q->v = realloc(q->v, sizeof *q->v * (size_t)q->cap); }
  q->v[q->n++] = m;
}

typedef struct { conn_t **v; int n, cap; } connvec_t;
static void connvec_push(connvec_t *q, conn_t *c) {
  if (q->n == q->cap) { q->cap = q->cap ? q->cap * 2 : 64; q->v = realloc(q->v, sizeof *q->v * (size_t)q->cap); }
  q->v[q->n++] = c;
}

typedef struct loop {
  int ep;
#ifdef __linux__
  int efd;
#endif
  connvec_t *rooms; int nrooms; /* subscribers per room (room 0: the plain BenchChannel) */
  connvec_t dirty, dead;
  msgvec_t outgoing;           /* broadcasts made on this loop during this pass */
  pthread_mutex_t mu;          /* guards inbox */
  msgvec_t inbox, spare;
  atomic_int wake_pending;
  char *scratch;
  buf_t tmp, tmp2, frame;
  char *free_bufs[FREELIST]; int nfree;
} loop_t;

static int lfds[64], nlfds, nloops;
static loop_t *loops;
static char LISTENER_TAG[64]; /* udata sentinels for the listeners (PORTS=a-b listens on several) */
#define IS_LISTENER(ud) ((char *)(ud) >= LISTENER_TAG && (char *)(ud) < LISTENER_TAG + 64)
#ifdef __linux__
static char WAKE_TAG;     /* epoll data.ptr sentinel for the eventfd */
#endif

/* ---- poller ------------------------------------------------------------------- */
#ifdef __linux__
static void poll_add(loop_t *l, int fd, void *ud, uint32_t extra) {
  struct epoll_event e = { .events = EPOLLIN | extra, .data.ptr = ud };
  epoll_ctl(l->ep, EPOLL_CTL_ADD, fd, &e);
}
static void poll_write(loop_t *l, conn_t *c, int on) {
  struct epoll_event e = { .events = EPOLLIN | (on ? EPOLLOUT : 0), .data.ptr = c };
  epoll_ctl(l->ep, EPOLL_CTL_MOD, c->fd, &e);
}
static void wake(loop_t *l) { uint64_t one = 1; ssize_t r = write(l->efd, &one, sizeof one); (void)r; }
#else
static void poll_add(loop_t *l, int fd, void *ud, uint32_t extra) {
  (void)extra;
  struct kevent e; EV_SET(&e, fd, EVFILT_READ, EV_ADD, 0, 0, ud);
  kevent(l->ep, &e, 1, NULL, 0, NULL);
}
static void poll_write(loop_t *l, conn_t *c, int on) {
  struct kevent e; EV_SET(&e, c->fd, EVFILT_WRITE, on ? EV_ADD | EV_ENABLE : EV_DELETE, 0, 0, c);
  kevent(l->ep, &e, 1, NULL, 0, NULL);
}
static void wake(loop_t *l) {
  struct kevent e; EV_SET(&e, 1, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
  kevent(l->ep, &e, 1, NULL, 0, NULL);
}
#endif

/* ---- output: corking ------------------------------------------------------------ */
static void conn_close(loop_t *l, conn_t *c) {
  if (c->closed) return;
  c->closed = 1;
  if (c->sub_idx >= 0) { /* swap-remove from this loop's subscribers */
    connvec_t *subs = &l->rooms[c->room];
    conn_t *last = subs->v[--subs->n];
    subs->v[c->sub_idx] = last;
    last->sub_idx = c->sub_idx;
    c->sub_idx = -1;
  }
  close(c->fd);
  connvec_push(&l->dead, c); /* freed after this pass: later events may still name it */
}

static void release_out(loop_t *l, conn_t *c) {
  if (c->out.cap == OUTBUF && l->nfree < FREELIST) l->free_bufs[l->nfree++] = c->out.p;
  else free(c->out.p);
  c->out.p = NULL; c->out.len = c->out.cap = 0; c->out_off = 0;
}

/* Reserves n bytes in c's output buffer and marks it for the end-of-pass flush. */
static char *cork(loop_t *l, conn_t *c, size_t n) {
  if (!c->out.p) {
    if (n <= OUTBUF && l->nfree) c->out.p = l->free_bufs[--l->nfree];
    else c->out.p = malloc(OUTBUF);
    c->out.cap = OUTBUF; c->out.len = 0; c->out_off = 0;
  }
  if (!c->dirty) { c->dirty = 1; connvec_push(&l->dirty, c); }
  reserve(&c->out, n);
  char *p = c->out.p + c->out.len;
  c->out.len += n;
  return p;
}

static void flush(loop_t *l, conn_t *c) {
  while (c->out_off < c->out.len) {
    ssize_t w = write(c->fd, c->out.p + c->out_off, c->out.len - c->out_off);
    if (w < 0) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN) {
        if (!c->want_write) { c->want_write = 1; poll_write(l, c, 1); }
        if (c->out.len - c->out_off > MAX_PENDING) conn_close(l, c);
        return;
      }
      conn_close(l, c);
      return;
    }
    c->out_off += (size_t)w;
  }
  release_out(l, c);
  if (c->want_write) { c->want_write = 0; poll_write(l, c, 0); }
  if (c->state == S_CLOSING) conn_close(l, c);
}

static size_t ws_header(uint8_t *h, uint8_t op, size_t len) {
  h[0] = 0x80 | op;
  if (len < 126) { h[1] = (uint8_t)len; return 2; }
  if (len < 65536) { h[1] = 126; h[2] = (uint8_t)(len >> 8); h[3] = (uint8_t)len; return 4; }
  h[1] = 127;
  for (int i = 0; i < 8; i++) h[2 + i] = (uint8_t)(len >> (56 - 8 * i));
  return 10;
}

static void send_frame(loop_t *l, conn_t *c, uint8_t op, const void *payload, size_t len) {
  uint8_t h[10];
  size_t hl = ws_header(h, op, len);
  char *p = cork(l, c, hl + len);
  memcpy(p, h, hl);
  memcpy(p + hl, payload, len);
}

static void send_raw(loop_t *l, conn_t *c, const void *bytes, size_t len) { memcpy(cork(l, c, len), bytes, len); }

static void fail(loop_t *l, conn_t *c, uint16_t code) {
  uint8_t b[2] = { (uint8_t)(code >> 8), (uint8_t)code };
  send_frame(l, c, 0x8, b, 2);
  c->state = S_CLOSING;
}

/* ---- JSON scanner ------------------------------------------------------------------ */
static inline const char *skip_ws(const char *p, const char *e) {
  while (p < e && (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r')) p++;
  return p;
}
static inline int hexval(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

/* p at the opening quote. Validates the string; s, n = raw contents between the quotes. */
static const char *scan_str(const char *p, const char *e, const char **s, size_t *n, int *esc) {
  const char *st = ++p;
  int x = 0;
  while (p < e) {
    unsigned char c = (unsigned char)*p;
    if (c == '"') { *s = st; *n = (size_t)(p - st); *esc = x; return p + 1; }
    if (c == '\\') {
      x = 1;
      if (++p >= e) return NULL;
      c = (unsigned char)*p;
      if (c == 'u') {
        if (e - p < 5 || hexval(p[1]) < 0 || hexval(p[2]) < 0 || hexval(p[3]) < 0 || hexval(p[4]) < 0) return NULL;
        p += 5;
        continue;
      }
      if (c != '"' && c != '\\' && c != '/' && c != 'b' && c != 'f' && c != 'n' && c != 'r' && c != 't') return NULL;
    } else if (c < 0x20) return NULL;
    p++;
  }
  return NULL;
}

static void put_utf8(buf_t *o, uint32_t cp) {
  reserve(o, 4);
  char *w = o->p + o->len;
  if (cp < 0x80) *w++ = (char)cp;
  else if (cp < 0x800) { *w++ = (char)(0xC0 | cp >> 6); *w++ = (char)(0x80 | (cp & 63)); }
  else if (cp < 0x10000) { *w++ = (char)(0xE0 | cp >> 12); *w++ = (char)(0x80 | ((cp >> 6) & 63)); *w++ = (char)(0x80 | (cp & 63)); }
  else { *w++ = (char)(0xF0 | cp >> 18); *w++ = (char)(0x80 | ((cp >> 12) & 63)); *w++ = (char)(0x80 | ((cp >> 6) & 63)); *w++ = (char)(0x80 | (cp & 63)); }
  o->len = (size_t)(w - o->p);
}

/* Unescapes a validated raw string token into o. */
static void unescape(const char *s, size_t n, buf_t *o) {
  reserve(o, n);
  size_t run = 0;
  for (size_t i = 0; i < n; i++) {
    if (s[i] != '\\') continue;
    put(o, s + run, i - run);
    char c = s[++i];
    switch (c) {
      case 'b': putch(o, '\b'); break;
      case 'f': putch(o, '\f'); break;
      case 'n': putch(o, '\n'); break;
      case 'r': putch(o, '\r'); break;
      case 't': putch(o, '\t'); break;
      case 'u': {
        uint32_t cp = (uint32_t)(hexval(s[i + 1]) << 12 | hexval(s[i + 2]) << 8 | hexval(s[i + 3]) << 4 | hexval(s[i + 4]));
        i += 4;
        if (cp >= 0xD800 && cp <= 0xDBFF && i + 6 < n && s[i + 1] == '\\' && s[i + 2] == 'u') {
          uint32_t lo = (uint32_t)(hexval(s[i + 3]) << 12 | hexval(s[i + 4]) << 8 | hexval(s[i + 5]) << 4 | hexval(s[i + 6]));
          if (lo >= 0xDC00 && lo <= 0xDFFF) { cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00); i += 6; }
        }
        if (cp >= 0xD800 && cp <= 0xDFFF) cp = 0xFFFD; /* lone surrogate */
        put_utf8(o, cp);
        break;
      }
      default: putch(o, c); /* " \ / */
    }
    run = i + 1;
  }
  put(o, s + run, n - run);
}

static int key_is(const char *s, size_t n, int esc, const char *lit, size_t ln, buf_t *tmp) {
  if (!esc) return n == ln && memcmp(s, lit, ln) == 0;
  tmp->len = 0;
  unescape(s, n, tmp);
  return tmp->len == ln && memcmp(tmp->p, lit, ln) == 0;
}
#define KEY_IS(s, n, esc, lit, tmp) key_is(s, n, esc, lit, sizeof(lit) - 1, tmp)

static const char *scan_lit(const char *p, const char *e, const char *lit, size_t n, buf_t *o) {
  if ((size_t)(e - p) < n || memcmp(p, lit, n) != 0) return NULL;
  if (o) put(o, lit, n);
  return p + n;
}

/* Validates one JSON value at p; if o is non-NULL re-emits it compactly. */
static const char *scan_value(const char *p, const char *e, buf_t *o, int depth) {
  p = skip_ws(p, e);
  if (p >= e) return NULL;
  switch (*p) {
    case '"': {
      const char *s; size_t n; int x;
      const char *q = scan_str(p, e, &s, &n, &x);
      if (q && o) put(o, p, (size_t)(q - p));
      return q;
    }
    case '{': case '[': {
      char close = *p == '{' ? '}' : ']';
      int obj = *p == '{';
      if (depth > 64) return NULL;
      if (o) putch(o, *p);
      p = skip_ws(p + 1, e);
      if (p < e && *p == close) { if (o) putch(o, close); return p + 1; }
      for (;;) {
        if (obj) {
          p = skip_ws(p, e);
          if (p >= e || *p != '"') return NULL;
          const char *s; size_t n; int x;
          const char *q = scan_str(p, e, &s, &n, &x);
          if (!q) return NULL;
          if (o) put(o, p, (size_t)(q - p));
          p = skip_ws(q, e);
          if (p >= e || *p != ':') return NULL;
          if (o) putch(o, ':');
          p++;
        }
        p = scan_value(p, e, o, depth + 1);
        if (!p) return NULL;
        p = skip_ws(p, e);
        if (p >= e) return NULL;
        if (*p == ',') { if (o) putch(o, ','); p++; continue; }
        if (*p == close) { if (o) putch(o, close); return p + 1; }
        return NULL;
      }
    }
    case 't': return scan_lit(p, e, "true", 4, o);
    case 'f': return scan_lit(p, e, "false", 5, o);
    case 'n': return scan_lit(p, e, "null", 4, o);
    default: {
      const char *st = p;
      if (*p == '-') p++;
      if (p >= e) return NULL;
      if (*p == '0') p++;
      else if (*p >= '1' && *p <= '9') while (p < e && *p >= '0' && *p <= '9') p++;
      else return NULL;
      if (p < e && *p == '.') { p++; if (p >= e || *p < '0' || *p > '9') return NULL; while (p < e && *p >= '0' && *p <= '9') p++; }
      if (p < e && (*p == 'e' || *p == 'E')) {
        p++;
        if (p < e && (*p == '+' || *p == '-')) p++;
        if (p >= e || *p < '0' || *p > '9') return NULL;
        while (p < e && *p >= '0' && *p <= '9') p++;
      }
      if (o) put(o, st, (size_t)(p - st));
      return p;
    }
  }
}

/* ---- UTF-8 validation (text frames must be valid UTF-8) ------------------------------ */
static int utf8_ok(const uint8_t *s, size_t n) {
  size_t i = 0;
  while (i < n) {
    if (i + 8 <= n) {
      uint64_t v; memcpy(&v, s + i, 8);
      if (!(v & 0x8080808080808080ULL)) { i += 8; continue; }
    }
    uint8_t c = s[i];
    if (c < 0x80) { i++; continue; }
    size_t k; uint32_t cp;
    if ((c & 0xE0) == 0xC0) { k = 1; cp = c & 0x1F; if (c < 0xC2) return 0; }
    else if ((c & 0xF0) == 0xE0) { k = 2; cp = c & 0x0F; }
    else if ((c & 0xF8) == 0xF0 && c <= 0xF4) { k = 3; cp = c & 0x07; }
    else return 0;
    if (i + k >= n) return 0; /* truncated sequence */
    for (size_t j = 1; j <= k; j++) {
      if ((s[i + j] & 0xC0) != 0x80) return 0;
      cp = cp << 6 | (s[i + j] & 0x3F);
    }
    if ((k == 2 && cp < 0x800) || (k == 3 && (cp < 0x10000 || cp > 0x10FFFF)) || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
    i += k + 1;
  }
  return 1;
}

/* ---- Action Cable --------------------------------------------------------------------- */
static connvec_t *room_subs(loop_t *l, int room) {
  if (room >= l->nrooms) {
    int n = l->nrooms ? l->nrooms : 1;
    while (n <= room) n *= 2;
    l->rooms = realloc(l->rooms, sizeof *l->rooms * (size_t)n);
    memset(l->rooms + l->nrooms, 0, sizeof *l->rooms * (size_t)(n - l->nrooms));
    l->nrooms = n;
  }
  return &l->rooms[room];
}

static void broadcast(loop_t *l, int room, const char *frame, size_t len) {
  if (room < l->nrooms) { connvec_t *s = &l->rooms[room]; for (int i = 0; i < s->n; i++) send_raw(l, s->v[i], frame, len); }
  if (nloops > 1) {
    msg_t *m = malloc(sizeof *m + len);
    atomic_init(&m->refs, nloops - 1);
    m->len = (uint32_t)len;
    m->room = room;
    memcpy(m->data, frame, len);
    msgvec_push(&l->outgoing, m);
  }
}

/* Is the (raw, escaped) identifier a JSON object whose "channel" is "BenchChannel"? */
static int known_channel(loop_t *l, const char *raw, size_t n, int esc) {
  buf_t *t = &l->tmp2;
  t->len = 0;
  if (esc) unescape(raw, n, t); else put(t, raw, n);
  const char *p = skip_ws(t->p, t->p + t->len), *e = t->p + t->len;
  if (p >= e || *p != '{') return 0;
  p = skip_ws(p + 1, e);
  if (p < e && *p == '}') return 0;
  for (;;) {
    p = skip_ws(p, e);
    if (p >= e || *p != '"') return 0;
    const char *ks, *vs; size_t kn, vn; int kx, vx;
    p = scan_str(p, e, &ks, &kn, &kx);
    if (!p) return 0;
    p = skip_ws(p, e);
    if (p >= e || *p != ':') return 0;
    p = skip_ws(p + 1, e);
    if (p < e && *p == '"' && !kx && kn == 7 && memcmp(ks, "channel", 7) == 0) {
      if (!scan_str(p, e, &vs, &vn, &vx)) return 0;
      return !vx && vn == 12 && memcmp(vs, "BenchChannel", 12) == 0;
    }
    p = scan_value(p, e, NULL, 1);
    if (!p) return 0;
    p = skip_ws(p, e);
    if (p < e && *p == ',') { p++; continue; }
    return 0;
  }
}

static void on_text(loop_t *l, conn_t *c, const char *msg, size_t n) {
  const char *p = msg, *e = msg + n;
  const char *cmd = NULL, *ident = NULL, *data = NULL;
  size_t cmd_n = 0, ident_n = 0, data_n = 0;
  int cmd_x = 0, ident_x = 0, data_x = 0;

  /* 1. the envelope */
  p = skip_ws(p, e);
  if (p >= e || *p != '{') return;
  p = skip_ws(p + 1, e);
  if (p < e && *p == '}') return;
  for (;;) {
    p = skip_ws(p, e);
    if (p >= e || *p != '"') return;
    const char *ks; size_t kn; int kx;
    p = scan_str(p, e, &ks, &kn, &kx);
    if (!p) return;
    p = skip_ws(p, e);
    if (p >= e || *p != ':') return;
    p = skip_ws(p + 1, e);
    if (p < e && *p == '"') {
      const char *vs; size_t vn; int vx;
      const char *q = scan_str(p, e, &vs, &vn, &vx);
      if (!q) return;
      if (KEY_IS(ks, kn, kx, "command", &l->tmp)) { cmd = vs; cmd_n = vn; cmd_x = vx; }
      else if (KEY_IS(ks, kn, kx, "identifier", &l->tmp)) { ident = vs; ident_n = vn; ident_x = vx; }
      else if (KEY_IS(ks, kn, kx, "data", &l->tmp)) { data = vs; data_n = vn; data_x = vx; }
      p = q;
    } else if (!(p = scan_value(p, e, NULL, 1))) return;
    p = skip_ws(p, e);
    if (p < e && *p == ',') { p++; continue; }
    if (p < e && *p == '}') break;
    return;
  }
  if (skip_ws(p + 1, e) != e || !cmd || !ident) return;

  if (KEY_IS(cmd, cmd_n, cmd_x, "subscribe", &l->tmp)) {
    buf_t *o = &l->frame;
    o->len = 10; reserve(o, 0);
    int ok = known_channel(l, ident, ident_n, ident_x);
    PUT(o, "{\"identifier\":\""); put(o, ident, ident_n);
    if (ok) PUT(o, "\",\"type\":\"confirm_subscription\"}"); else PUT(o, "\",\"type\":\"reject_subscription\"}");
    send_frame(l, c, 0x1, o->p + 10, o->len - 10);
    if (ok && c->sub_idx < 0) {
      /* known_channel left the unescaped identifier in tmp2 */
      const char *r = memmem(l->tmp2.p, l->tmp2.len, "\"room\":\"r", 9);
      c->room = r ? atoi(r + 9) : 0;
      if (c->room < 0 || c->room > (1 << 22)) c->room = 0;
      free(c->ident);
      c->ident = malloc(ident_n);
      memcpy(c->ident, ident, ident_n);
      c->ident_len = ident_n;
      connvec_t *subs = room_subs(l, c->room);
      c->sub_idx = subs->n;
      connvec_push(subs, c);
    }
    return;
  }
  if (!KEY_IS(cmd, cmd_n, cmd_x, "message", &l->tmp) || !data) return;
  if (c->sub_idx < 0 || c->ident_len != ident_n || memcmp(c->ident, ident, ident_n) != 0) return; /* not subscribed */

  /* 2. the data: unescape the string, parse it as a JSON object, find "action" */
  buf_t *d = &l->tmp;
  d->len = 0;
  if (data_x) unescape(data, data_n, d); else put(d, data, data_n);
  const char *dp = skip_ws(d->p, d->p + d->len), *de = d->p + d->len;
  if (dp >= de || *dp != '{') return;

  /* 3. serialize {"identifier":I,"message":<data>} after a 10-byte gap for the frame header */
  buf_t *o = &l->frame;
  o->len = 10; reserve(o, 0);
  PUT(o, "{\"identifier\":\""); put(o, ident, ident_n); PUT(o, "\",\"message\":{");
  const char *act = NULL; size_t act_n = 0; int act_x = 0;
  dp = skip_ws(dp + 1, de);
  if (dp < de && *dp == '}') dp++;
  else for (;;) {
    dp = skip_ws(dp, de);
    if (dp >= de || *dp != '"') return;
    const char *ks; size_t kn; int kx;
    const char *q = scan_str(dp, de, &ks, &kn, &kx);
    if (!q) return;
    put(o, dp, (size_t)(q - dp)); putch(o, ':');
    dp = skip_ws(q, de);
    if (dp >= de || *dp != ':') return;
    dp = skip_ws(dp + 1, de);
    if (dp < de && *dp == '"' && KEY_IS(ks, kn, kx, "action", &l->tmp2)) {
      const char *vs; size_t vn; int vx;
      if (!scan_str(dp, de, &vs, &vn, &vx)) return;
      act = vs; act_n = vn; act_x = vx;
    }
    dp = scan_value(dp, de, o, 1);
    if (!dp) return;
    dp = skip_ws(dp, de);
    if (dp < de && *dp == ',') { putch(o, ','); dp++; continue; }
    if (dp < de && *dp == '}') { dp++; break; }
    return;
  }
  if (skip_ws(dp, de) != de || !act) return;
  PUT(o, "}}");

  size_t plen = o->len - 10;
  uint8_t h[10];
  size_t hl = ws_header(h, 0x1, plen);
  char *frame = o->p + 10 - hl;
  memcpy(frame, h, hl);
  if (KEY_IS(act, act_n, act_x, "echo", &l->tmp2)) send_raw(l, c, frame, hl + plen);
  else if (KEY_IS(act, act_n, act_x, "broadcast", &l->tmp2)) broadcast(l, c->room, frame, hl + plen);
}

/* ---- frames ------------------------------------------------------------------------------ */
static void unmask(uint8_t *p, size_t n, const uint8_t m[4]) {
  uint32_t m32; memcpy(&m32, m, 4);
  uint64_t m64 = (uint64_t)m32 << 32 | m32;
  size_t i = 0;
  for (; i + 8 <= n; i += 8) { uint64_t v; memcpy(&v, p + i, 8); v ^= m64; memcpy(p + i, &v, 8); }
  for (; i < n; i++) p[i] ^= m[i & 3];
}

static void on_message(loop_t *l, conn_t *c, uint8_t op, const char *p, size_t n) {
  if (op != 0x1) return; /* Action Cable is text; binary messages are ignored */
  if (!utf8_ok((const uint8_t *)p, n)) { fail(l, c, 1007); return; }
  on_text(l, c, p, n);
}

/* Parses complete frames from data; returns bytes consumed. */
static size_t on_frames(loop_t *l, conn_t *c, uint8_t *data, size_t len) {
  size_t off = 0;
  while (c->state == S_OPEN && !c->closed && len - off >= 2) {
    uint8_t *p = data + off;
    uint8_t fin = p[0] & 0x80, op = p[0] & 0x0F;
    uint64_t plen = p[1] & 0x7F;
    size_t hl = 2;
    if (p[0] & 0x70) { fail(l, c, 1002); break; }        /* no extensions negotiated */
    if (!(p[1] & 0x80)) { fail(l, c, 1002); break; }     /* clients must mask */
    if (plen == 126) {
      if (len - off < 4) break;
      plen = (uint64_t)p[2] << 8 | p[3]; hl = 4;
    } else if (plen == 127) {
      if (len - off < 10) break;
      plen = 0;
      for (int i = 0; i < 8; i++) plen = plen << 8 | p[2 + i];
      hl = 10;
    }
    if (plen > MAX_MESSAGE) { fail(l, c, 1009); break; }
    if (len - off < hl + 4 + plen) break;               /* incomplete */
    uint8_t *payload = p + hl + 4;
    unmask(payload, (size_t)plen, p + hl);
    off += hl + 4 + (size_t)plen;
    if (op & 0x8) {                                      /* control frames */
      if (!fin || plen > 125) { fail(l, c, 1002); break; }
      if (op == 0x8) {                                   /* close: echo the code, then hang up */
        send_frame(l, c, 0x8, payload, plen >= 2 ? 2 : 0);
        c->state = S_CLOSING;
      } else if (op == 0x9) send_frame(l, c, 0xA, payload, (size_t)plen);
      else if (op != 0xA) fail(l, c, 1002);
    } else if (op == 0x0) {                              /* continuation */
      if (!c->frag_op) { fail(l, c, 1002); break; }
      if (c->frag.len + plen > MAX_MESSAGE) { fail(l, c, 1009); break; }
      put(&c->frag, payload, (size_t)plen);
      if (fin) {
        on_message(l, c, c->frag_op, c->frag.p, c->frag.len);
        c->frag_op = 0;
        buf_free(&c->frag);
      }
    } else if (op == 0x1 || op == 0x2) {
      if (c->frag_op) { fail(l, c, 1002); break; }       /* new message inside a fragmented one */
      if (fin) on_message(l, c, op, (const char *)payload, (size_t)plen);
      else { c->frag_op = op; put(&c->frag, payload, (size_t)plen); }
    } else { fail(l, c, 1002); break; }
  }
  return off;
}

/* ---- HTTP upgrade ------------------------------------------------------------------------- */
static int has_token(const char *v, size_t n, const char *tok) {
  size_t tl = strlen(tok);
  for (size_t i = 0; i + tl <= n; i++) if (strncasecmp(v + i, tok, tl) == 0) return 1;
  return 0;
}

static void http_error(loop_t *l, conn_t *c, const char *status) {
  char b[128];
  int n = snprintf(b, sizeof b, "HTTP/1.1 %s\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", status);
  send_raw(l, c, b, (size_t)n);
  c->state = S_CLOSING;
}

/* Returns bytes consumed (0 = need more). */
static size_t on_http(loop_t *l, conn_t *c, const char *data, size_t len) {
  const char *end = memmem(data, len, "\r\n\r\n", 4);
  if (!end) { if (len > 8192) http_error(l, c, "431 Request Header Fields Too Large"); return 0; }
  size_t used = (size_t)(end - data) + 4;
  const char *line = memchr(data, '\n', (size_t)(end - data));
  if (!line || len < 14 || memcmp(data, "GET ", 4) != 0) { http_error(l, c, "400 Bad Request"); return used; }
  const char *path = data + 4, *sp = memchr(path, ' ', (size_t)(line - path));
  if (!sp) { http_error(l, c, "400 Bad Request"); return used; }
  const char *q = memchr(path, '?', (size_t)(sp - path));
  size_t pl = (size_t)((q ? q : sp) - path);
  if (pl != 6 || memcmp(path, "/cable", 6) != 0) { http_error(l, c, "404 Not Found"); return used; }
  const char *key = NULL; size_t key_n = 0;
  int upgrade = 0, version = 0, proto = 0;
  for (const char *h = line + 1; h < end;) {
    const char *eol = memchr(h, '\n', (size_t)(end + 2 - h));
    if (!eol) break;
    const char *colon = memchr(h, ':', (size_t)(eol - h));
    if (colon) {
      size_t kn = (size_t)(colon - h);
      const char *v = colon + 1, *ve = eol;
      while (v < ve && (*v == ' ' || *v == '\t')) v++;
      while (ve > v && (ve[-1] == '\r' || ve[-1] == ' ')) ve--;
      size_t vn = (size_t)(ve - v);
      if (kn == 7 && !strncasecmp(h, "upgrade", 7)) upgrade = has_token(v, vn, "websocket");
      else if (kn == 17 && !strncasecmp(h, "sec-websocket-key", 17)) { key = v; key_n = vn; }
      else if (kn == 21 && !strncasecmp(h, "sec-websocket-version", 21)) version = vn == 2 && !memcmp(v, "13", 2);
      else if (kn == 22 && !strncasecmp(h, "sec-websocket-protocol", 22)) proto = has_token(v, vn, "actioncable-v1-json");
    }
    h = eol + 1;
  }
  if (!upgrade || !key || key_n != 24) { http_error(l, c, "400 Bad Request"); return used; }
  if (!version) {
    static const char r426[] = "HTTP/1.1 426 Upgrade Required\r\nSec-WebSocket-Version: 13\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    send_raw(l, c, r426, sizeof r426 - 1);
    c->state = S_CLOSING;
    return used;
  }
  uint8_t kb[60], digest[20];
  memcpy(kb, key, 24);
  memcpy(kb + 24, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11", 36);
  sha1(kb, 60, digest);
  char accept_key[32];
  size_t an = base64(digest, 20, accept_key);
  buf_t *o = &l->tmp;
  o->len = 0;
  PUT(o, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ");
  put(o, accept_key, an);
  if (proto) PUT(o, "\r\nSec-WebSocket-Protocol: actioncable-v1-json");
  PUT(o, "\r\n\r\n");
  send_raw(l, c, o->p, o->len);
  send_frame(l, c, 0x1, "{\"type\":\"welcome\"}", 18); /* corked: leaves with the 101 */
  c->state = S_OPEN;
  return used;
}

/* ---- event handlers ------------------------------------------------------------------------- */
static void on_read(loop_t *l, conn_t *c) {
  ssize_t r = read(c->fd, l->scratch, SCRATCH);
  if (r <= 0) {
    if (r < 0 && (errno == EAGAIN || errno == EINTR)) return;
    conn_close(l, c);
    return;
  }
  if (c->state == S_CLOSING) return; /* draining until we hang up */
  uint8_t *data; size_t len;
  int in_scratch = c->in.len == 0;
  if (in_scratch) { data = (uint8_t *)l->scratch; len = (size_t)r; }
  else { put(&c->in, l->scratch, (size_t)r); data = (uint8_t *)c->in.p; len = c->in.len; }
  size_t used = 0;
  if (c->state == S_HTTP) used = on_http(l, c, (const char *)data, len);
  if (c->state == S_OPEN) used += on_frames(l, c, data + used, len - used);
  if (c->closed) return;
  size_t rest = len - used;
  if (c->state == S_CLOSING) rest = 0;
  if (in_scratch) { if (rest) put(&c->in, data + used, rest); }
  else if (rest) { memmove(c->in.p, c->in.p + used, rest); c->in.len = rest; }
  else buf_free(&c->in);
}

static void on_accept(loop_t *l, int lfd) {
  int fd = accept(lfd, NULL, NULL); /* one per wake-up: the other loops take the next ones */
  if (fd < 0) return;
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
#ifdef SO_NOSIGPIPE
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
#endif
  fcntl(fd, F_SETFL, O_NONBLOCK);
  conn_t *c = calloc(1, sizeof *c);
  c->fd = fd;
  c->sub_idx = -1;
  poll_add(l, fd, c, 0);
}

static void drain_inbox(loop_t *l) {
  atomic_store(&l->wake_pending, 0); /* before taking the queue: a later push wakes us again */
  pthread_mutex_lock(&l->mu);
  msgvec_t got = l->inbox;
  l->inbox = l->spare;
  pthread_mutex_unlock(&l->mu);
  for (int i = 0; i < got.n; i++) {
    msg_t *m = got.v[i];
    if (m->room < l->nrooms) { connvec_t *s = &l->rooms[m->room]; for (int k = 0; k < s->n; k++) send_raw(l, s->v[k], m->data, m->len); }
    if (atomic_fetch_sub(&m->refs, 1) == 1) free(m);
  }
  got.n = 0;
  l->spare = got;
}

static void publish_outgoing(loop_t *l) {
  for (int k = 0; k < nloops; k++) {
    loop_t *o = &loops[k];
    if (o == l) continue;
    pthread_mutex_lock(&o->mu);
    for (int i = 0; i < l->outgoing.n; i++) msgvec_push(&o->inbox, l->outgoing.v[i]);
    pthread_mutex_unlock(&o->mu);
    if (!atomic_exchange(&o->wake_pending, 1)) wake(o);
  }
  l->outgoing.n = 0;
}

static void end_of_pass(loop_t *l, int woken) {
  if (l->outgoing.n) publish_outgoing(l);
  if (woken) drain_inbox(l);
  for (int i = 0; i < l->dirty.n; i++) { /* one write per socket per pass */
    conn_t *c = l->dirty.v[i];
    c->dirty = 0;
    if (c->closed) continue;
    if (!c->want_write) flush(l, c);
    else if (c->out.len - c->out_off > MAX_PENDING) conn_close(l, c); /* stalled reader */
  }
  l->dirty.n = 0;
  for (int i = 0; i < l->dead.n; i++) {
    conn_t *c = l->dead.v[i];
    buf_free(&c->in); buf_free(&c->frag);
    if (c->out.p) release_out(l, c);
    free(c->ident); free(c);
  }
  l->dead.n = 0;
}

static void *loop_main(void *arg) {
  loop_t *l = arg;
#ifdef __linux__
  struct epoll_event evs[256];
  for (;;) {
    int n = epoll_wait(l->ep, evs, 256, -1), woken = 0;
    for (int i = 0; i < n; i++) {
      void *ud = evs[i].data.ptr;
      if (IS_LISTENER(ud)) { on_accept(l, lfds[(char *)ud - LISTENER_TAG]); continue; }
      if (ud == &WAKE_TAG) { uint64_t v; ssize_t r = read(l->efd, &v, sizeof v); (void)r; woken = 1; continue; }
      conn_t *c = ud;
      if (c->closed) continue;
      if (evs[i].events & (EPOLLIN | EPOLLERR | EPOLLHUP)) on_read(l, c);
      if (!c->closed && (evs[i].events & EPOLLOUT)) flush(l, c);
    }
    end_of_pass(l, woken);
  }
#else
  struct kevent evs[256];
  for (;;) {
    int n = kevent(l->ep, NULL, 0, evs, 256, NULL), woken = 0;
    for (int i = 0; i < n; i++) {
      if (evs[i].filter == EVFILT_USER) { woken = 1; continue; }
      if (IS_LISTENER(evs[i].udata)) { on_accept(l, lfds[(char *)evs[i].udata - LISTENER_TAG]); continue; }
      conn_t *c = evs[i].udata;
      if (c->closed) continue;
      if (evs[i].filter == EVFILT_READ) on_read(l, c);
      else if (evs[i].filter == EVFILT_WRITE) flush(l, c);
    }
    end_of_pass(l, woken);
  }
#endif
  return NULL;
}

static void raise_nofile(void) {
  struct rlimit r;
  if (getrlimit(RLIMIT_NOFILE, &r) != 0) return;
  rlim_t want[] = { r.rlim_max, 1 << 20, 65536, 24576, 10240 };
  for (size_t i = 0; i < sizeof want / sizeof *want; i++) {
    if (want[i] > r.rlim_max || want[i] <= r.rlim_cur) continue;
    struct rlimit n = { want[i], r.rlim_max };
    if (setrlimit(RLIMIT_NOFILE, &n) == 0) return;
  }
}

int main(void) {
  signal(SIGPIPE, SIG_IGN);
  raise_nofile();
  int port = getenv("PORT") ? atoi(getenv("PORT")) : 7315;
  long n = getenv("THREADS") ? atol(getenv("THREADS")) : sysconf(_SC_NPROCESSORS_ONLN);
  if (n < 1) n = 1;
  if (n > 256) n = 256;
  nloops = (int)n;

  /* PORTS=a-b (bench/scale_run.rb): one listener per port, so clients
     are not capped by the ephemeral ports of one 4-tuple. */
  int plo = port, phi = port;
  if (getenv("PORTS") && sscanf(getenv("PORTS"), "%d-%d", &plo, &phi) < 2) phi = plo;
  if (phi - plo >= 64) phi = plo + 63;
  for (int p = plo; p <= phi; p++) {
    int lfd = socket(AF_INET, SOCK_STREAM, 0);
    int one = 1;
    setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = { 0 };
    a.sin_family = AF_INET; a.sin_port = htons((unsigned short)p); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(lfd, (void *)&a, sizeof a) < 0) { perror("bind"); return 1; }
    listen(lfd, 4096);
    fcntl(lfd, F_SETFL, O_NONBLOCK);
    lfds[nlfds++] = lfd;
  }

  /* Every loop's poller exists before any thread runs, so any loop can wake any other. */
  loops = calloc((size_t)n, sizeof *loops);
  for (int i = 0; i < nloops; i++) {
    loop_t *l = &loops[i];
    pthread_mutex_init(&l->mu, NULL);
    l->scratch = malloc(SCRATCH);
#ifdef __linux__
    l->ep = epoll_create1(0);
    l->efd = eventfd(0, EFD_NONBLOCK);
    for (int k = 0; k < nlfds; k++) poll_add(l, lfds[k], &LISTENER_TAG[k], EPOLLEXCLUSIVE);
    poll_add(l, l->efd, &WAKE_TAG, 0);
#else
    l->ep = kqueue();
    for (int k = 0; k < nlfds; k++) poll_add(l, lfds[k], &LISTENER_TAG[k], 0);
    struct kevent e; EV_SET(&e, 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
    kevent(l->ep, &e, 1, NULL, 0, NULL);
#endif
  }
  pthread_t t[256];
  for (int i = 0; i < nloops; i++) pthread_create(&t[i], NULL, loop_main, &loops[i]);
  for (int i = 0; i < nloops; i++) pthread_join(t[i], NULL);
  return 0;
}
