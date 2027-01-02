/* fload: the one load generator of bench/fresh (every server is measured
 * with it). Threads, each with its own kqueue (epoll on Linux is not
 * needed: the harness runs on macOS), drive keep-alive HTTP/1.1 or
 * Action Cable WebSocket connections and record every latency in a
 * log-linear histogram (<1% error), merged at the end.
 *
 *   cc -O2 -pthread -o bench/fresh/bin/fload bench/fresh/loadgen/fload.c
 *
 *   fload http   -addr 127.0.0.1:7400 -c 64 -t 4 -d 5 -w 1 -path '/items/{id}.json'
 *   fload http   ... -method POST -path /items.json -ctype application/json \
 *                    -body '{"item":{"name":"n{n}","qty":{id}}}' -H 'Sec-Fetch-Site: same-origin'
 *   fload echo   -addr 127.0.0.1:7400 -c 1000 -t 4 -d 5 -w 1 -path /cable
 *   fload fanout -addr 127.0.0.1:7400 -c 1000 -t 4 -d 5 -w 1 -path /cable -inflight 8
 *
 * {id} is a random integer in 1..-ids (default 1000), {n} a number unique
 * to the request. One request is in flight per connection (closed loop).
 *
 * echo: every client sends {"action":"echo","t":<ns>} to RoomChannel and
 * waits for the reply; latency is the round trip.
 * fanout: -c subscribers plus one publisher; the publisher keeps -inflight
 * broadcasts {"action":"broadcast","t":<ns>,"s":<seq>} outstanding, a
 * broadcast being done once every subscriber has it (or after 5 s, its
 * missing deliveries counted as errors); latency is per delivery, from the
 * publisher's send.
 *
 * Output (one line): mode=... conns=N ok=N errors=N rate=<per s>
 *   p50=<ms> p99=<ms> p999=<ms> max=<ms> [connect_failed=N]
 * rate is requests/s (http), round trips/s (echo) or deliveries/s (fanout).
 */
#include <sys/types.h>
#include <sys/socket.h>
#include <sys/event.h>
#include <sys/time.h>
#include <sys/resource.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { M_HTTP, M_ECHO, M_FANOUT };
enum { S_CONNECTING, S_UPGRADE, S_WELCOME, S_SUBSCRIBING, S_READY, S_DEAD };

#define NB 8192
typedef struct { uint64_t b[NB]; uint64_t n, max; } hist_t;

static int bidx(uint64_t v) {
  if (v < 256) return (int)v;
  int lz = 63 - __builtin_clzll(v);
  int shift = lz - 7;
  int i = (shift + 1) * 128 + (int)((v >> shift) & 127);
  return i < NB ? i : NB - 1;
}
static uint64_t bval(int i) {
  if (i < 256) return (uint64_t)i;
  int shift = i / 128 - 1, sub = i % 128;
  return ((uint64_t)(128 + sub) << shift) + ((1ull << shift) >> 1);
}
static void hadd(hist_t *h, uint64_t v) { h->b[bidx(v)]++; h->n++; if (v > h->max) h->max = v; }
static double hq(hist_t *h, double q) {
  if (h->n == 0) return 0;
  uint64_t want = (uint64_t)(q * (double)h->n);
  if (want >= h->n) want = h->n - 1;
  uint64_t c = 0;
  for (int i = 0; i < NB; i++) { c += h->b[i]; if (c > want) return (double)bval(i); }
  return (double)h->max;
}

static inline uint64_t now_ns(void) {
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

/* ---- options ---- */
static int mode = M_HTTP, conns = 64, nthreads = 4, inflight = 8, ids = 1000;
static double dur = 5, warm = 1;
static const char *path = "/", *method = "GET", *body = NULL, *ctype = NULL;
static char extra_hdrs[4096];
static struct sockaddr_in addr;
static char hostport[64];
static const char *IDENT = "{\\\"channel\\\":\\\"RoomChannel\\\"}";

/* ---- phases shared by every thread ---- */
static _Atomic int ready_conns, failed_conns;
static _Atomic int phase; /* 0 connecting, 1 warm-up, 2 measuring, 3 done */
static uint64_t t_measure, t_end;

/* fan-out bookkeeping */
#define RING 4096
static _Atomic uint32_t fo_done[RING];
static uint64_t fo_sent_at[RING];
static _Atomic uint64_t fo_completed_seq; /* broadcasts completed (any order) */
static int fo_kq = -1;                    /* the publisher thread's kqueue (EVFILT_USER) */
static int nsubs;

typedef struct conn {
  int fd, state, idx;
  uint64_t sent;          /* send time of the request in flight (0: none) */
  char *in; size_t len, cap;
  struct thread *th;
  int publisher, counted, tries;
} conn_t;

typedef struct thread {
  int id, kq, n, first;
  conn_t *cs;
  hist_t h;
  uint64_t ok, errors, reconnects;
  uint64_t rng, serial;
  int connecting, next_connect;
  pthread_t tid;
  /* publisher state */
  uint64_t seq_next, oldest, expired;
} thread_t;

static thread_t *threads;

static uint64_t xs(uint64_t *s) { uint64_t x = *s; x ^= x << 13; x ^= x >> 7; x ^= x << 17; return *s = x; }

static void die(const char *m) { perror(m); exit(2); }

static void add_ev(int kq, int fd, int filt, int flags, void *ud) {
  struct kevent ev; EV_SET(&ev, fd, filt, flags, 0, 0, ud);
  if (kevent(kq, &ev, 1, NULL, 0, NULL) < 0 && errno != ENOENT) die("kevent add");
}

static void conn_close(conn_t *c) {
  if (c->fd >= 0) {
    struct linger l = { 1, 0 }; /* RST: no TIME_WAIT on the client side */
    setsockopt(c->fd, SOL_SOCKET, SO_LINGER, &l, sizeof l);
    close(c->fd);
  }
  c->fd = -1; c->len = 0; c->sent = 0;
}

static int start_connect(conn_t *c) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  fcntl(fd, F_SETFL, O_NONBLOCK);
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
  int r = connect(fd, (struct sockaddr *)&addr, sizeof addr);
  if (r < 0 && errno != EINPROGRESS) { close(fd); return -1; }
  c->fd = fd; c->state = S_CONNECTING; c->len = 0; c->sent = 0;
  add_ev(c->th->kq, fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, c);
  add_ev(c->th->kq, fd, EVFILT_READ, EV_ADD, c);
  c->th->connecting++;
  return 0;
}

static int write_all(conn_t *c, const char *b, size_t n) {
  while (n) {
    ssize_t w = write(c->fd, b, n);
    if (w < 0) {
      if (errno == EAGAIN) { /* tiny requests: the socket buffer never fills; spin once */
        struct timespec ts = { 0, 20000 }; nanosleep(&ts, NULL); continue;
      }
      return -1;
    }
    b += w; n -= (size_t)w;
  }
  return 0;
}

/* ---- HTTP ---- */
static size_t subst(char *out, size_t cap, const char *tpl, uint64_t id, uint64_t n) {
  size_t o = 0;
  for (const char *p = tpl; *p && o + 24 < cap; p++) {
    if (p[0] == '{' && !strncmp(p, "{id}", 4)) { o += (size_t)snprintf(out + o, cap - o, "%llu", (unsigned long long)id); p += 3; }
    else if (p[0] == '{' && !strncmp(p, "{n}", 3)) { o += (size_t)snprintf(out + o, cap - o, "%llu", (unsigned long long)n); p += 2; }
    else out[o++] = *p;
  }
  out[o] = 0;
  return o;
}

static int http_send(conn_t *c) {
  thread_t *t = c->th;
  char p[512], b[1024], req[4096];
  uint64_t id = xs(&t->rng) % (uint64_t)ids + 1;
  uint64_t n = ((uint64_t)t->id << 40) | ++t->serial;
  subst(p, sizeof p, path, id, n);
  size_t bl = body ? subst(b, sizeof b, body, id, n) : 0;
  int rl;
  if (body)
    rl = snprintf(req, sizeof req, "%s %s HTTP/1.1\r\nHost: %s\r\n%sContent-Type: %s\r\nContent-Length: %zu\r\n\r\n%s",
                  method, p, hostport, extra_hdrs, ctype ? ctype : "application/json", bl, b);
  else
    rl = snprintf(req, sizeof req, "%s %s HTTP/1.1\r\nHost: %s\r\n%s\r\n", method, p, hostport, extra_hdrs);
  c->sent = now_ns();
  return write_all(c, req, (size_t)rl);
}

/* Length of the first complete response in buf, 0 if incomplete, -1 if malformed. *status set;
   *closes set when the server said it closes the connection after it (Connection: close). */
static long http_complete(const char *buf, size_t len, int *status, int *closes) {
  const char *e = memmem(buf, len, "\r\n\r\n", 4);
  if (!e) return 0;
  size_t hl = (size_t)(e - buf) + 4;
  if (len < 12 || memcmp(buf, "HTTP/1.", 7)) return -1;
  *status = atoi(buf + 9);
  long clen = -1; int chunked = 0;
  for (const char *p = buf; p < e;) {
    const char *nl = memchr(p, '\n', (size_t)(e + 2 - p));
    if (!nl) break;
    nl++;
    if (!strncasecmp(p, "content-length:", 15)) clen = atol(p + 15);
    else if (!strncasecmp(p, "transfer-encoding:", 18) && memmem(p, (size_t)(nl - p), "chunked", 7)) chunked = 1;
    else if (!strncasecmp(p, "connection:", 11) && (memmem(p, (size_t)(nl - p), "close", 5) || memmem(p, (size_t)(nl - p), "Close", 5))) *closes = 1;
    p = nl;
  }
  if (chunked) {
    size_t o = hl;
    for (;;) {
      const char *le = memmem(buf + o, len - o, "\r\n", 2);
      if (!le) return 0;
      long sz = strtol(buf + o, NULL, 16);
      o = (size_t)(le - buf) + 2;
      if (sz == 0) { if (len < o + 2) return 0; return (long)(o + 2); }
      if (len < o + (size_t)sz + 2) return 0;
      o += (size_t)sz + 2;
    }
  }
  if (clen < 0) clen = 0;
  if (len < hl + (size_t)clen) return 0;
  return (long)(hl + (size_t)clen);
}

/* ---- WebSocket ---- */
static int ws_send_text(conn_t *c, const char *msg, size_t n) {
  unsigned char f[1024]; size_t o = 0;
  f[o++] = 0x81;
  if (n < 126) f[o++] = 0x80 | (unsigned char)n;
  else { f[o++] = 0x80 | 126; f[o++] = (unsigned char)(n >> 8); f[o++] = (unsigned char)n; }
  uint32_t r = (uint32_t)xs(&c->th->rng);
  unsigned char k[4] = { (unsigned char)r, (unsigned char)(r >> 8), (unsigned char)(r >> 16), (unsigned char)(r >> 24) };
  memcpy(f + o, k, 4); o += 4;
  for (size_t i = 0; i < n; i++) f[o + i] = (unsigned char)msg[i] ^ k[i & 3];
  return write_all(c, (char *)f, o + n);
}

static int ws_upgrade(conn_t *c) {
  char req[1024];
  int n = snprintf(req, sizeof req,
                   "GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
                   "Sec-WebSocket-Protocol: actioncable-v1-json, actioncable-unsupported\r\nOrigin: http://%s\r\n\r\n",
                   path, hostport, hostport);
  c->state = S_UPGRADE;
  return write_all(c, req, (size_t)n);
}

static int ws_subscribe(conn_t *c) {
  char m[256];
  int n = snprintf(m, sizeof m, "{\"command\":\"subscribe\",\"identifier\":\"%s\"}", IDENT);
  c->state = S_SUBSCRIBING;
  return ws_send_text(c, m, (size_t)n);
}

static int ws_action(conn_t *c, const char *action, uint64_t t, uint64_t seq) {
  char m[512];
  int n = snprintf(m, sizeof m,
                   "{\"command\":\"message\",\"identifier\":\"%s\",\"data\":\"{\\\"action\\\":\\\"%s\\\",\\\"t\\\":%llu,\\\"s\\\":%llu}\"}",
                   IDENT, action, (unsigned long long)t, (unsigned long long)seq);
  return ws_send_text(c, m, (size_t)n);
}

static uint64_t num_after(const char *p, size_t n, const char *key) {
  const char *k = memmem(p, n, key, strlen(key));
  if (!k) return 0;
  k += strlen(key);
  while (k < p + n && (*k == ' ' || *k == ':')) k++;
  uint64_t v = 0;
  while (k < p + n && *k >= '0' && *k <= '9') v = v * 10 + (uint64_t)(*k++ - '0');
  return v;
}

static void publisher_fill(thread_t *t, conn_t *pub);

/* A WebSocket client that failed before it was ready: connect again (at
 * most 100 times, 5 ms apart, only while connecting), else count it failed. */
static void ws_retry(conn_t *c) {
  conn_close(c);
  if (atomic_load(&phase) == 0 && ++c->tries <= 100) {
    struct timespec ts = { 0, 5000000 }; nanosleep(&ts, NULL);
    if (start_connect(c) == 0) return;
  }
  c->state = S_DEAD;
  atomic_fetch_add(&failed_conns, 1);
}

static void on_text(conn_t *c, const char *p, size_t n) {
  thread_t *t = c->th;
  if (c->state == S_WELCOME) {
    if (memmem(p, n, "welcome", 7)) { if (ws_subscribe(c) < 0) c->state = S_DEAD; }
    return;
  }
  if (c->state == S_SUBSCRIBING) {
    if (memmem(p, n, "confirm_subscription", 20)) { c->state = S_READY; atomic_fetch_add(&ready_conns, 1); }
    else if (memmem(p, n, "reject_subscription", 19)) { c->state = S_DEAD; atomic_fetch_add(&failed_conns, 1); }
    return;
  }
  if (c->state != S_READY) return;
  if (memmem(p, n, "\"type\":\"ping\"", 13)) return;
  if (!memmem(p, n, "\"t\"", 3)) return;
  uint64_t now = now_ns();
  int ph = atomic_load(&phase);
  if (mode == M_ECHO) {
    if (c->sent) {
      if (ph == 2 && now < t_end) { hadd(&t->h, now - c->sent); t->ok++; }
      c->sent = 0;
    }
    if (ph >= 1 && ph < 3) { c->sent = now_ns(); if (ws_action(c, "echo", c->sent, 0) < 0) c->state = S_DEAD; }
  } else if (mode == M_FANOUT) {
    if (c->publisher) return;
    uint64_t ts = num_after(p, n, "\"t\""), seq = num_after(p, n, "\"s\"");
    if (seq == 0) return;
    if (ph == 2 && now >= t_measure && now < t_end) { hadd(&t->h, now - ts); t->ok++; }
    uint32_t d = atomic_fetch_add(&fo_done[seq % RING], 1) + 1;
    if (d == (uint32_t)nsubs) {
      atomic_fetch_add(&fo_completed_seq, 1);
      struct kevent ev; EV_SET(&ev, 1, EVFILT_USER, 0, NOTE_TRIGGER, 0, NULL);
      kevent(fo_kq, &ev, 1, NULL, 0, NULL);
    }
  }
}

/* Parses frames in c->in; returns -1 on a dead socket. */
static int ws_frames(conn_t *c) {
  size_t o = 0;
  while (c->len - o >= 2) {
    unsigned char *b = (unsigned char *)c->in + o;
    int op = b[0] & 15;
    uint64_t n = b[1] & 127; size_t h = 2;
    if (n == 126) { if (c->len - o < 4) break; n = ((uint64_t)b[2] << 8) | b[3]; h = 4; }
    else if (n == 127) { if (c->len - o < 10) break; n = 0; for (int i = 0; i < 8; i++) n = (n << 8) | b[2 + i]; h = 10; }
    if (b[1] & 0x80) h += 4; /* (servers do not mask) */
    if (c->len - o < h + n) break;
    const char *pl = (const char *)b + h;
    if (op == 1 || op == 0) on_text(c, pl, (size_t)n);
    else if (op == 8) return -1;
    else if (op == 9) { /* ping -> pong */
      unsigned char f[6] = { 0x8a, 0x80, 0, 0, 0, 0 };
      if (n == 0) write_all(c, (char *)f, 6);
    }
    o += h + (size_t)n;
  }
  if (o) { memmove(c->in, c->in + o, c->len - o); c->len -= o; }
  return c->state == S_DEAD ? -1 : 0;
}

static void on_readable(conn_t *c) {
  thread_t *t = c->th;
  for (;;) {
    if (c->cap - c->len < 16384) { c->cap = c->cap ? c->cap * 2 : 32768; c->in = realloc(c->in, c->cap); }
    ssize_t r = read(c->fd, c->in + c->len, c->cap - c->len);
    if (r == 0 || (r < 0 && errno != EAGAIN)) goto dead;
    if (r < 0) break;
    c->len += (size_t)r;
    if ((size_t)r < c->cap - c->len + (size_t)r) break; /* short read: drained */
  }
  if (mode == M_HTTP) {
    for (;;) {
      int st = 0, closes = 0;
      long n = http_complete(c->in, c->len, &st, &closes);
      if (n < 0) goto dead;
      if (n == 0) break;
      uint64_t now = now_ns();
      int ph = atomic_load(&phase);
      if (ph == 2 && c->sent && now < t_end) {
        if (st >= 200 && st < 400) { hadd(&t->h, now - c->sent); t->ok++; }
        else { t->errors++; if (getenv("FLOAD_DEBUG")) fprintf(stderr, "status %d: %.*s\n", st, (int)(n < 200 ? n : 200), c->in); }
      }
      memmove(c->in, c->in + n, c->len - (size_t)n); c->len -= (size_t)n;
      c->sent = 0;
      if (closes) {
        /* The server ends the connection here (a keep-alive request limit,
           as Puma's after 999): a new one, as a browser would, not an error. */
        conn_close(c);
        t->reconnects++;
        if (ph < 3) start_connect(c);
        return;
      }
      if (ph < 3 && http_send(c) < 0) goto dead;
    }
    return;
  }
  if (c->state == S_UPGRADE) {
    char *e = memmem(c->in, c->len, "\r\n\r\n", 4);
    if (!e) return;
    if (strncmp(c->in, "HTTP/1.1 101", 12)) goto dead;
    size_t hl = (size_t)(e - c->in) + 4;
    memmove(c->in, c->in + hl, c->len - hl); c->len -= hl;
    c->state = S_WELCOME;
  }
  if (ws_frames(c) < 0) goto dead;
  return;
dead:
  if (getenv("FLOAD_DEBUG")) fprintf(stderr, "dead state=%d sent=%d errno=%d len=%zu [%.*s]\n", c->state, c->sent != 0, errno, c->len, (int)c->len, c->in);
  if (c->state != S_READY && c->state != S_DEAD && mode != M_HTTP) { ws_retry(c); return; }
  if (mode == M_HTTP) {
    if (c->sent && atomic_load(&phase) == 2) t->errors++;
    conn_close(c);
    t->reconnects++;
    if (atomic_load(&phase) < 3) start_connect(c);
  } else {
    if (c->state == S_READY) { atomic_fetch_sub(&ready_conns, 1); t->errors++; }
    c->state = S_DEAD;
    conn_close(c);
  }
}

static void on_connected(conn_t *c) {
  thread_t *t = c->th;
  t->connecting--;
  int err = 0; socklen_t el = sizeof err;
  getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &err, &el);
  if (err) {
    conn_close(c);
    if (mode == M_HTTP) { if (atomic_load(&phase) < 3) start_connect(c); }
    else ws_retry(c);
    return;
  }
  if (mode == M_HTTP) {
    c->state = S_READY;
    if (!c->counted) { c->counted = 1; atomic_fetch_add(&ready_conns, 1); }
    if (atomic_load(&phase) >= 1 && http_send(c) < 0) { conn_close(c); start_connect(c); }
  } else {
    if (ws_upgrade(c) < 0) ws_retry(c);
  }
}

static void publisher_fill(thread_t *t, conn_t *pub) {
  /* keep `inflight` broadcasts outstanding; expire one older than 2 s */
  uint64_t now = now_ns();
  while (t->oldest < t->seq_next) {
    uint32_t d = atomic_load(&fo_done[t->oldest % RING]);
    if (d >= (uint32_t)nsubs) { t->oldest++; continue; }
    if (now - fo_sent_at[t->oldest % RING] > 5000000000ull) {
      if (atomic_load(&phase) == 2) t->errors += (uint64_t)nsubs - d;
      atomic_store(&fo_done[t->oldest % RING], (uint32_t)nsubs);
      t->expired++; t->oldest++;
      continue;
    }
    break;
  }
  int ph = atomic_load(&phase);
  if (ph < 1 || ph >= 3 || pub->state != S_READY) return;
  for (;;) {
    uint64_t done = atomic_load(&fo_completed_seq) + t->expired;
    if ((int64_t)(t->seq_next - 1 - done) >= inflight || t->seq_next - t->oldest >= RING - 1) break;
    uint64_t s = t->seq_next++;
    atomic_store(&fo_done[s % RING], 0);
    uint64_t ts = now_ns();
    fo_sent_at[s % RING] = ts;
    if (ws_action(pub, "broadcast", ts, s) < 0) { pub->state = S_DEAD; return; }
  }
}

static void *run(void *arg) {
  thread_t *t = arg;
  struct kevent evs[512];
  conn_t *pub = NULL;
  if (mode == M_FANOUT && t->id == 0) {
    fo_kq = t->kq;
    struct kevent ev; EV_SET(&ev, 1, EVFILT_USER, EV_ADD | EV_CLEAR, 0, 0, NULL);
    kevent(t->kq, &ev, 1, NULL, 0, NULL);
    pub = &t->cs[0];
    t->seq_next = 1; t->oldest = 1;
  }
  int started_load = 0;
  for (;;) {
    int ph = atomic_load(&phase);
    if (ph == 3) break;
    /* ramp: at most 128 connects in progress per thread */
    while (t->next_connect < t->n && t->connecting < 64) {
      conn_t *c = &t->cs[t->next_connect++];
      if (start_connect(c) < 0) { if (mode == M_HTTP) { c->state = S_DEAD; atomic_fetch_add(&failed_conns, 1); } else ws_retry(c); }
    }
    if (ph >= 1 && !started_load) {
      started_load = 1;
      for (int i = 0; i < t->n; i++) {
        conn_t *c = &t->cs[i];
        if (c->fd < 0 || c->state != S_READY) continue;
        if (mode == M_HTTP) { if (http_send(c) < 0) { conn_close(c); start_connect(c); } }
        else if (mode == M_ECHO) { c->sent = now_ns(); if (ws_action(c, "echo", c->sent, 0) < 0) c->state = S_DEAD; }
      }
      if (pub) publisher_fill(t, pub);
    }
    struct timespec to = { 0, 5000000 };
    int n = kevent(t->kq, NULL, 0, evs, 512, &to);
    for (int i = 0; i < n; i++) {
      if (evs[i].filter == EVFILT_USER) continue;
      conn_t *c = evs[i].udata;
      if (c->fd < 0 || (int)evs[i].ident != c->fd) continue;
      if (evs[i].filter == EVFILT_WRITE) { if (c->state == S_CONNECTING) on_connected(c); }
      else if (evs[i].filter == EVFILT_READ) {
        if (c->state == S_CONNECTING) continue; /* the write event comes first */
        on_readable(c);
      }
    }
    if (pub && started_load) publisher_fill(t, pub);
  }
  return NULL;
}

static void usage(void) {
  fprintf(stderr, "usage: fload http|echo|fanout -addr HOST:PORT [-c N] [-t THREADS] [-d SECS] [-w SECS] [-path P]\n"
                  "       [-method M] [-body B] [-ctype T] [-H 'Name: value']... [-ids N] [-inflight N]\n");
  exit(2);
}

int main(int argc, char **argv) {
  if (argc < 2) usage();
  if (!strcmp(argv[1], "http")) mode = M_HTTP;
  else if (!strcmp(argv[1], "echo")) { mode = M_ECHO; path = "/cable"; }
  else if (!strcmp(argv[1], "fanout")) { mode = M_FANOUT; path = "/cable"; }
  else usage();
  const char *a = "127.0.0.1:8080";
  for (int i = 2; i < argc; i++) {
    const char *k = argv[i], *v = i + 1 < argc ? argv[i + 1] : NULL;
    if (!v) usage();
    if (!strcmp(k, "-addr")) a = v;
    else if (!strcmp(k, "-c")) conns = atoi(v);
    else if (!strcmp(k, "-t")) nthreads = atoi(v);
    else if (!strcmp(k, "-d")) dur = atof(v);
    else if (!strcmp(k, "-w")) warm = atof(v);
    else if (!strcmp(k, "-path")) path = v;
    else if (!strcmp(k, "-method")) method = v;
    else if (!strcmp(k, "-body")) body = v;
    else if (!strcmp(k, "-ctype")) ctype = v;
    else if (!strcmp(k, "-ids")) ids = atoi(v);
    else if (!strcmp(k, "-inflight")) inflight = atoi(v);
    else if (!strcmp(k, "-H")) { strlcat(extra_hdrs, v, sizeof extra_hdrs); strlcat(extra_hdrs, "\r\n", sizeof extra_hdrs); }
    else usage();
    i++;
  }
  signal(SIGPIPE, SIG_IGN);
  struct rlimit rl = { 200000, 200000 };
  setrlimit(RLIMIT_NOFILE, &rl);
  char host[64]; int port;
  const char *colon = strrchr(a, ':');
  if (!colon) usage();
  snprintf(host, sizeof host, "%.*s", (int)(colon - a), a);
  port = atoi(colon + 1);
  snprintf(hostport, sizeof hostport, "%s:%d", host, port);
  memset(&addr, 0, sizeof addr);
  addr.sin_family = AF_INET; addr.sin_port = htons((uint16_t)port);
  inet_pton(AF_INET, host, &addr.sin_addr);

  int total = conns + (mode == M_FANOUT ? 1 : 0);
  nsubs = conns;
  if (nthreads > total) nthreads = total;
  threads = calloc((size_t)nthreads, sizeof *threads);
  conn_t *all = calloc((size_t)total, sizeof *all);
  int off = 0;
  for (int i = 0; i < nthreads; i++) {
    thread_t *t = &threads[i];
    t->id = i; t->kq = kqueue(); t->rng = 0x9e3779b97f4a7c15ull ^ ((uint64_t)(i + 1) * 0xbf58476d1ce4e5b9ull);
    t->n = total / nthreads + (i < total % nthreads ? 1 : 0);
    t->cs = all + off;
    for (int j = 0; j < t->n; j++) { t->cs[j].fd = -1; t->cs[j].th = t; t->cs[j].idx = off + j; }
    off += t->n;
  }
  if (mode == M_FANOUT) all[0].publisher = 1;
  uint64_t t0 = now_ns();
  for (int i = 0; i < nthreads; i++) pthread_create(&threads[i].tid, NULL, run, &threads[i]);
  /* wait until every connection is ready (or failed), at most 60 s */
  while (atomic_load(&ready_conns) + atomic_load(&failed_conns) < total) {
    usleep(2000);
    if (now_ns() - t0 > 60000000000ull) break;
  }
  uint64_t connect_ms = (now_ns() - t0) / 1000000;
  int ready = atomic_load(&ready_conns), failed = total - ready;
  if (ready == 0 || (mode == M_FANOUT && all[0].state != S_READY)) {
    atomic_store(&phase, 3);
    for (int i = 0; i < nthreads; i++) pthread_join(threads[i].tid, NULL);
    printf("mode=%s conns=%d ok=0 errors=0 rate=0 p50=0 p99=0 p999=0 max=0 connect_failed=%d connect_ms=%llu\n",
           argv[1], conns, failed, (unsigned long long)connect_ms);
    return 1;
  }
  if (mode == M_FANOUT) nsubs = ready - 1;
  atomic_store(&phase, 1);
  usleep((useconds_t)(warm * 1e6));
  t_measure = now_ns();
  t_end = t_measure + (uint64_t)(dur * 1e9);
  atomic_store(&phase, 2);
  usleep((useconds_t)(dur * 1e6));
  usleep(20000);
  atomic_store(&phase, 3);
  for (int i = 0; i < nthreads; i++) pthread_join(threads[i].tid, NULL);
  hist_t *h = calloc(1, sizeof *h);
  uint64_t ok = 0, errs = 0;
  for (int i = 0; i < nthreads; i++) {
    thread_t *t = &threads[i];
    for (int b = 0; b < NB; b++) h->b[b] += t->h.b[b];
    h->n += t->h.n; if (t->h.max > h->max) h->max = t->h.max;
    ok += t->ok; errs += t->errors;
  }
  for (int i = 0; i < total; i++) conn_close(&all[i]);
  printf("mode=%s conns=%d ok=%llu errors=%llu rate=%.0f p50=%.3f p99=%.3f p999=%.3f max=%.3f connect_failed=%d connect_ms=%llu\n",
         argv[1], conns, (unsigned long long)ok, (unsigned long long)errs, (double)ok / dur,
         hq(h, 0.50) / 1e6, hq(h, 0.99) / 1e6, hq(h, 0.999) / 1e6, (double)h->max / 1e6, failed,
         (unsigned long long)connect_ms);
  return 0;
}
