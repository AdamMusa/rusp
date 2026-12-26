/* scaleload: the client side of bench/scale_run.rb. One kqueue loop per
 * process holding tens of thousands of WebSocket (actioncable-v1-json)
 * or HTTP/1.1 keep-alive connections in ~100 bytes of user memory each.
 * The harness runs several of these processes and drives them over stdin.
 *
 *   cc -O2 -o bench/bin/scaleload bench/scaleload/scaleload.c
 *
 *   scaleload -mode sub  -n 50000 -offset 0 -ports 44100-44103 -src 127.0.0.2-9 -lports 10240-65535
 *   scaleload -mode pub  -channels 1000 -ports 44100
 *   scaleload -mode http -n 50000 -path /hello ...
 *
 * Addressing (the 4-tuple limit): connection g (global index, offset + i)
 * goes to server port ports[g % P] from source address src[(g / P) % S];
 * with -lports it also binds the local port lports[(g / (P*S)) % L] with
 * SO_REUSEPORT, so one local port serves every (server port, source)
 * pair: P * S * L connections in all instead of S * 16k (or S * 55k).
 * A local port that is taken moves to the next one.
 *
 * Channels: with -channels K > 1, subscriber g subscribes to
 * {"channel":"BenchChannel","room":"r<g % K>"}; with K <= 1 to
 * {"channel":"BenchChannel"} (the stream every bench server calls "bench").
 *
 * stdin commands (one per line):
 *   go               start counting deliveries / responses (resets counters)
 *   stop             stop counting
 *   stats            print one JSON line of counters and histograms
 *   pub RATE SECS    (pub mode) publish RATE broadcasts/s for SECS seconds,
 *                    room of message id = (id - 1) % K; prints "pubdone ..."
 *   quit             reset every connection (RST: no TIME_WAIT) and exit
 * stdout: "progress ...", then "ready connected=N failed=F ms=T" once
 * every connection is open (or has failed), "lost N" lines as sockets drop.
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
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

enum { S_CONNECTING, S_HANDSHAKE, S_WELCOME, S_SUBSCRIBING, S_READY, S_DEAD };
enum { M_SUB, M_PUB, M_HTTP };

typedef struct {
  int fd;
  uint8_t state, http_busy;
  uint16_t confirms;   /* subscriptions still to be confirmed */
  uint32_t g;          /* global index */
  uint32_t lport_try;  /* local-port attempts so far */
  char *in; uint32_t in_len, in_cap;   /* partial frame / response */
  char *out; uint32_t out_len, out_off; /* bytes the kernel did not take */
  int64_t t0;          /* http: request sent at (ns) */
  uint8_t attempts;    /* connection attempts so far (refused ones are retried) */
} conn_t;

static int mode = M_SUB, nconn = 1000, offset_g = 0, channels = 1, conc = 512, body_size = 64;
static const char *path = "/cable", *host = "127.0.0.1";
static uint16_t ports[256]; static int nports = 0;
static struct in_addr srcs[64]; static int nsrc = 0;
static int lport_lo = 0, lport_hi = -1;
static int pubconns = 1, rooms_per_pub = 1; /* one room per publishing connection: servers that keep one subscription per socket (c-ws) serve them all */
static int kq;
static conn_t *conns;
static int next_open = 0, inflight = 0, connected = 0, failed = 0, lost = 0, done_connecting = 0, timeouts = 0;
static int64_t last_scan = 0;
#define OPEN_TIMEOUT_NS (20LL * 1000000000LL) /* a connection not subscribed 20 s after connect() failed */
static int64_t t_start, t_ready;
static int counting = 0, http_started = 0;
static uint64_t deliveries = 0, pings = 0, other_msgs = 0, bytes_in = 0;
static uint64_t responses = 0, http_errors = 0;
static int64_t max_us = 0;
#define NB 2048
static uint64_t hist[NB];
#define MAXID (1 << 18)
static uint32_t *idcnt; static int64_t *idlast; static int64_t *idt;
static char rbuf[1 << 18];
static char req_buf[512]; static int req_len;
/* publishing */
static int pub_rate = 0; static int64_t pub_until = 0, pub_next = 0; static uint64_t pub_sent = 0, pub_id = 0;
static int64_t pub_t0;

static int64_t now_ns(void) {
  struct timespec t; clock_gettime(CLOCK_REALTIME, &t);
  return (int64_t)t.tv_sec * 1000000000LL + t.tv_nsec;
}

static int bucket(int64_t us) {
  if (us < 32) return us < 0 ? 0 : (int)us;
  int msb = 63 - __builtin_clzll((uint64_t)us);
  int b = (msb - 4) * 32 + (int)((us >> (msb - 5)) & 31);
  return b >= NB ? NB - 1 : b;
}
static int64_t bucket_val(int b) { /* upper bound of bucket b */
  if (b < 32) return b;
  int msb = b / 32 + 4, sub = b % 32;
  return ((int64_t)(32 + sub + 1) << (msb - 5)) - 1;
}
static void record(int64_t us) {
  hist[bucket(us)]++;
  if (us > max_us) max_us = us;
}

static void parse_ports(const char *s) {
  char *d = strdup(s), *tok, *save = NULL;
  for (tok = strtok_r(d, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
    int a, b; if (sscanf(tok, "%d-%d", &a, &b) == 2) { for (int p = a; p <= b && nports < 256; p++) ports[nports++] = (uint16_t)p; }
    else if (nports < 256) ports[nports++] = (uint16_t)atoi(tok);
  }
  free(d);
}
/* "127.0.0.2-9" or "127.0.0.2,127.0.0.3" */
static void parse_srcs(const char *s) {
  char *d = strdup(s), *tok, *save = NULL;
  for (tok = strtok_r(d, ",", &save); tok; tok = strtok_r(NULL, ",", &save)) {
    char *dash = strchr(tok, '-');
    if (dash) {
      *dash = 0; int last = atoi(dash + 1);
      struct in_addr a; inet_pton(AF_INET, tok, &a);
      uint32_t h = ntohl(a.s_addr);
      for (uint32_t x = h; (x & 255) <= (uint32_t)last && nsrc < 64; x++) { srcs[nsrc].s_addr = htonl(x); nsrc++; if ((x & 255) == 255) break; }
    } else if (nsrc < 64) { inet_pton(AF_INET, tok, &srcs[nsrc]); nsrc++; }
  }
  free(d);
}

/* Registers interest; 0 on success. Under memory pressure the kernel can
 * refuse (ENOMEM): a socket it never reports would sit with its data
 * unread (seen at 100k connections: Recv-Q full, client still waiting),
 * so a refusal is retried for up to ~50 ms before giving up. */
static int watch(int fd, int filt, int flags, void *ud) {
  struct kevent ev; EV_SET(&ev, fd, filt, flags, 0, 0, ud);
  for (int i = 0; i < 50; i++) {
    if (kevent(kq, &ev, 1, NULL, 0, NULL) == 0) return 0;
    if (errno != ENOMEM && errno != EAGAIN && errno != EINTR && errno != ENOBUFS) return -1;
    usleep(1000);
  }
  return -1;
}

static void conn_free_bufs(conn_t *c) {
  free(c->in); c->in = NULL; c->in_len = c->in_cap = 0;
  free(c->out); c->out = NULL; c->out_len = c->out_off = 0;
}

static void open_next(void);

/* A connection refused or reset before it was subscribed is tried again,
   up to MAX_ATTEMPTS times, 50 ms later -- as a real client reconnects (a
   server's listen backlog, 128-1024 for most as written, overflows under
   2,000 handshakes in flight). */
#define MAX_ATTEMPTS 20
static int *retry_q; static int64_t *retry_at; static int rq_head = 0, rq_tail = 0, retries = 0;

/* A connection failed before it was ready, or dropped after. */
static void kill_conn(conn_t *c, int was_ready) {
  if (c->fd >= 0) close(c->fd);
  c->fd = -1;
  conn_free_bufs(c);
  if (c->state != S_READY && c->state != S_DEAD && retry_q && c->attempts < MAX_ATTEMPTS) {
    inflight--;
    c->state = S_DEAD;
    c->lport_try++;
    retry_q[rq_tail] = (int)(c - conns); retry_at[rq_tail] = now_ns() + 50000000LL; rq_tail++;
    retries++;
    return;
  }
  if (c->state != S_READY && c->state != S_DEAD) { inflight--; failed++; }
  else if (was_ready && c->state == S_READY) { connected--; lost++; }
  c->state = S_DEAD;
}

static void send_bytes(conn_t *c, const char *p, size_t n) {
  if (c->fd < 0) return;
  if (c->out_len == 0) {
    ssize_t w = send(c->fd, p, n, 0);
    if (w == (ssize_t)n) return;
    /* ENOBUFS: the kernel's network memory (mbufs) is exhausted -- transient: keep the bytes, retry */
    if (w < 0) { if (errno != EAGAIN && errno != ENOBUFS && errno != EINTR) { kill_conn(c, 1); return; } w = 0; }
    p += w; n -= (size_t)w;
    watch(c->fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, c);
  }
  c->out = realloc(c->out, c->out_len + n);
  memcpy(c->out + c->out_len, p, n); c->out_len += (uint32_t)n;
}

/* A masked client text frame (fixed key: the bytes on the wire are the
 * payload XOR 0x5a5a5a5a). */
static void send_text(conn_t *c, const char *p, size_t n) {
  char f[16 + 4096], *b = f;
  if (n > 4096) b = malloc(n + 16);
  size_t h = 0;
  b[h++] = (char)0x81;
  if (n < 126) b[h++] = (char)(0x80 | n);
  else { b[h++] = (char)(0x80 | 126); b[h++] = (char)(n >> 8); b[h++] = (char)n; }
  b[h++] = 0x5a; b[h++] = 0x5a; b[h++] = 0x5a; b[h++] = 0x5a;
  for (size_t i = 0; i < n; i++) b[h + i] = p[i] ^ 0x5a;
  send_bytes(c, b, h + n);
  if (b != f) free(b);
}
static void send_pong(conn_t *c, const char *p, size_t n) {
  char f[140]; if (n > 125) n = 125;
  f[0] = (char)0x8a; f[1] = (char)(0x80 | n); f[2] = f[3] = f[4] = f[5] = 0x5a;
  for (size_t i = 0; i < n; i++) f[6 + i] = p[i] ^ 0x5a;
  send_bytes(c, f, 6 + n);
}

static int ident_of(int room, char *out) { /* the identifier, JSON-escaped for the envelope */
  if (channels <= 1) return sprintf(out, "{\\\"channel\\\":\\\"BenchChannel\\\"}");
  return sprintf(out, "{\\\"channel\\\":\\\"BenchChannel\\\",\\\"room\\\":\\\"r%d\\\"}", room);
}

static void subscribe(conn_t *c, int room) {
  char id[128], m[256];
  ident_of(room, id);
  int n = snprintf(m, sizeof m, "{\"command\":\"subscribe\",\"identifier\":\"%s\"}", id);
  send_text(c, m, (size_t)n);
}

static void on_ready(conn_t *c) {
  c->state = S_READY; inflight--; connected++;
  if (connected % 1000 == 0) { printf("progress connected=%d failed=%d ms=%lld\n", connected, failed, (long long)((now_ns() - t_start) / 1000000)); fflush(stdout); }
  if (mode == M_HTTP) { c->t0 = now_ns(); send_bytes(c, req_buf, (size_t)req_len); c->http_busy = 1; }
}

static int64_t num_after(const char *p, size_t n, const char *key) {
  const char *k = memmem(p, n, key, strlen(key));
  if (!k) return -1;
  k += strlen(key);
  int64_t v = 0; int any = 0;
  while (k < p + n && *k >= '0' && *k <= '9') { v = v * 10 + (*k - '0'); k++; any = 1; }
  return any ? v : -1;
}

static void on_text(conn_t *c, const char *p, size_t n) {
  bytes_in += n;
  switch (c->state) {
    case S_WELCOME:
      if (memmem(p, n, "welcome", 7)) {
        if (mode == M_PUB) {
          int first = (int)(c->g) * rooms_per_pub, k = 0;
          for (int r = first; r < first + rooms_per_pub && r < (channels > 1 ? channels : 1); r++, k++) subscribe(c, r);
          c->confirms = (uint16_t)k;
        } else {
          subscribe(c, channels > 1 ? (int)(c->g % (uint32_t)channels) : 0);
          c->confirms = 1;
        }
        c->state = S_SUBSCRIBING;
      }
      return;
    case S_SUBSCRIBING:
      if (memmem(p, n, "confirm_subscription", 20)) { if (--c->confirms == 0) on_ready(c); }
      else if (memmem(p, n, "reject_subscription", 19)) kill_conn(c, 0);
      return;
    case S_READY:
      if (n > 14 && memcmp(p, "{\"type\":\"ping\"", 14) == 0) { pings++; return; }
      if (mode == M_PUB) return; /* the publisher drains its own broadcasts */
      {
        int64_t id = num_after(p, n, "\"id\":"), t = num_after(p, n, "\"t\":");
        if (id < 0 || t < 0) { other_msgs++; return; }
        if (!counting) return;
        int64_t now = now_ns();
        deliveries++;
        record((now - t) / 1000);
        if (id < MAXID) { idcnt[id]++; if (now > idlast[id]) idlast[id] = now; idt[id] = t; }
      }
      return;
    default: return;
  }
}

/* Frames in p[0, n); answers how many bytes were consumed. */
static size_t frames(conn_t *c, const char *p, size_t n) {
  size_t off = 0;
  while (off + 2 <= n && c->fd >= 0) {
    const uint8_t *b = (const uint8_t *)p + off;
    int op = b[0] & 15; uint64_t len = b[1] & 127; size_t h = 2;
    if (b[1] & 0x80) return off; /* servers never mask */
    if (len == 126) { if (off + 4 > n) break; len = ((uint64_t)b[2] << 8) | b[3]; h = 4; }
    else if (len == 127) { if (off + 10 > n) break; len = 0; for (int i = 2; i < 10; i++) len = (len << 8) | b[i]; h = 10; }
    if (off + h + len > n) break;
    const char *pl = p + off + h;
    if (op == 1 || op == 2 || op == 0) on_text(c, pl, (size_t)len);
    else if (op == 9) send_pong(c, pl, (size_t)len);
    else if (op == 8) { kill_conn(c, 1); return n; }
    off += h + (size_t)len;
  }
  return off;
}

static void http_input(conn_t *c, const char *p, size_t n, size_t *used) {
  size_t off = 0;
  while (off < n) {
    const char *e = memmem(p + off, n - off, "\r\n\r\n", 4);
    if (!e) break;
    size_t head = (size_t)(e - (p + off)) + 4;
    int64_t cl = 0;
    const char *h = p + off;
    for (const char *q = h; q < e; q++) {
      if ((*q == 'C' || *q == 'c') && (size_t)(e - q) > 15 && strncasecmp(q, "content-length:", 15) == 0) {
        q += 15; while (*q == ' ') q++; cl = strtoll(q, NULL, 10); break;
      }
    }
    if (off + head + (size_t)cl > n) break;
    if (memcmp(h, "HTTP/1.1 200", 12) != 0 && memcmp(h, "HTTP/1.0 200", 12) != 0) http_errors++;
    off += head + (size_t)cl;
    int64_t now = now_ns();
    if (counting) { responses++; record((now - c->t0) / 1000); }
    c->t0 = now;
    send_bytes(c, req_buf, (size_t)req_len);
  }
  *used = off;
}

static void handle_input(conn_t *c, const char *p, size_t n) {
  size_t used = 0;
  if (c->state == S_HANDSHAKE) {
    const char *e = memmem(p, n, "\r\n\r\n", 4);
    if (!e) { used = 0; goto keep; }
    if (memcmp(p, "HTTP/1.1 101", 12) != 0) { kill_conn(c, 0); return; }
    c->state = S_WELCOME;
    size_t h = (size_t)(e - p) + 4;
    used = h + frames(c, p + h, n - h);
  } else if (mode == M_HTTP) {
    http_input(c, p, n, &used);
  } else {
    used = frames(c, p, n);
  }
keep:
  if (c->fd < 0) return;
  size_t rest = n - used;
  if (rest == 0) { if (c->in) { free(c->in); c->in = NULL; c->in_len = c->in_cap = 0; } return; }
  if (p == c->in) { memmove(c->in, c->in + used, rest); c->in_len = (uint32_t)rest; return; }
  if (c->in_cap < rest) { c->in = realloc(c->in, rest); c->in_cap = (uint32_t)rest; }
  memcpy(c->in, p + used, rest); c->in_len = (uint32_t)rest;
}

static void on_readable(conn_t *c) {
  for (int rounds = 0; rounds < 4 && c->fd >= 0; rounds++) {
    ssize_t r = read(c->fd, rbuf, sizeof rbuf);
    if (r == 0 || (r < 0 && errno != EAGAIN && errno != EINTR && errno != ENOBUFS)) { kill_conn(c, 1); return; }
    if (r < 0) return;
    if (c->in_len) {
      if (c->in_cap < c->in_len + (size_t)r) { c->in_cap = c->in_len + (uint32_t)r; c->in = realloc(c->in, c->in_cap); }
      memcpy(c->in + c->in_len, rbuf, (size_t)r); c->in_len += (uint32_t)r;
      handle_input(c, c->in, c->in_len);
    } else {
      handle_input(c, rbuf, (size_t)r);
    }
    if (r < (ssize_t)sizeof rbuf) return;
  }
}

static void on_writable(conn_t *c) {
  if (c->state == S_CONNECTING) {
    int err = 0; socklen_t l = sizeof err;
    getsockopt(c->fd, SOL_SOCKET, SO_ERROR, &err, &l);
    if (err) { kill_conn(c, 0); return; }
    /* HTTP: connections open first, idle; requests start on "go" (a server
       busy answering the first ones would otherwise starve the accepts). */
    if (mode == M_HTTP) { c->state = S_READY; inflight--; connected++;
      if (connected % 1000 == 0) { printf("progress connected=%d failed=%d ms=%lld\n", connected, failed, (long long)((now_ns() - t_start) / 1000000)); fflush(stdout); }
      return; }
    c->state = S_HANDSHAKE;
    char hs[512];
    int n = snprintf(hs, sizeof hs, "GET %s HTTP/1.1\r\nHost: %s:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                     "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
                     "Sec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n", path, host, ports[c->g % (uint32_t)nports]);
    send_bytes(c, hs, (size_t)n);
    return;
  }
  if (c->out_len > c->out_off) {
    ssize_t w = send(c->fd, c->out + c->out_off, c->out_len - c->out_off, 0);
    if (w < 0 && errno != EAGAIN && errno != ENOBUFS && errno != EINTR) { kill_conn(c, 1); return; }
    if (w > 0) c->out_off += (uint32_t)w;
    if (c->out_off < c->out_len) { watch(c->fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, c); return; }
  }
  free(c->out); c->out = NULL; c->out_len = c->out_off = 0;
}

/* Starts connection c (socket, bind, non-blocking connect). */
static int start_conn(conn_t *c) {
  uint32_t g = c->g;
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return -1;
  int one = 1;
  fcntl(fd, F_SETFL, O_NONBLOCK);
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
  struct linger lg = { 1, 0 }; /* close = RST: no TIME_WAIT left behind */
  setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof lg);
  uint32_t P = (uint32_t)nports, S = nsrc > 0 ? (uint32_t)nsrc : 1;
  if (nsrc > 0 || lport_hi >= lport_lo) {
    struct sockaddr_in a; memset(&a, 0, sizeof a);
    a.sin_family = AF_INET; a.sin_len = sizeof a;
    a.sin_addr = nsrc > 0 ? srcs[(g / P) % S] : (struct in_addr){ htonl(INADDR_LOOPBACK) };
    int bound = 0;
    if (lport_hi >= lport_lo) {
      setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof one);
      uint32_t L = (uint32_t)(lport_hi - lport_lo + 1);
      for (int tries = 0; tries < 64; tries++) {
        a.sin_port = htons((uint16_t)(lport_lo + (g / (P * S) + c->lport_try * 7919u) % L));
        if (bind(fd, (struct sockaddr *)&a, sizeof a) == 0) { bound = 1; break; }
        c->lport_try++;
      }
    } else {
      a.sin_port = 0;
      bound = bind(fd, (struct sockaddr *)&a, sizeof a) == 0;
    }
    if (!bound) { close(fd); return -1; }
  }
  struct sockaddr_in d; memset(&d, 0, sizeof d);
  d.sin_family = AF_INET; d.sin_len = sizeof d; d.sin_port = htons(ports[g % P]);
  inet_pton(AF_INET, host, &d.sin_addr);
  if (connect(fd, (struct sockaddr *)&d, sizeof d) < 0 && errno != EINPROGRESS) {
    int e = errno; close(fd);
    return e == EADDRINUSE || e == EADDRNOTAVAIL ? -2 : -1;
  }
  c->fd = fd; c->state = S_CONNECTING; c->t0 = now_ns();
  if (watch(fd, EVFILT_READ, EV_ADD, c) < 0 || watch(fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, c) < 0) {
    c->fd = -1; c->state = S_DEAD; close(fd);
    return -2; /* (tried again at once, up to 8 times, like a busy port) */
  }
  return 0;
}

static void open_next(void) {
  int total = mode == M_PUB ? pubconns : nconn;
  int64_t now = rq_head < rq_tail ? now_ns() : 0;
  while (inflight < conc && rq_head < rq_tail && retry_at[rq_head] <= now) {
    conn_t *c = &conns[retry_q[rq_head++]];
    c->attempts++;
    int r = -2;
    for (int tries = 0; tries < 8 && r == -2; tries++) { r = start_conn(c); if (r == -2) c->lport_try++; }
    if (r < 0) { c->state = S_DEAD; failed++; continue; }
    inflight++;
  }
  while (inflight < conc && next_open < total) {
    conn_t *c = &conns[next_open];
    c->g = mode == M_PUB ? (uint32_t)next_open : (uint32_t)(offset_g + next_open);
    int r = -2;
    for (int tries = 0; tries < 8 && r == -2; tries++) { r = start_conn(c); if (r == -2) c->lport_try++; }
    next_open++;
    c->attempts = 1;
    if (r < 0) { c->state = S_DEAD; failed++; continue; }
    inflight++;
  }
  if (!done_connecting && next_open >= total && inflight == 0 && rq_head == rq_tail) {
    done_connecting = 1; t_ready = now_ns();
    printf("ready connected=%d failed=%d timeouts=%d retries=%d ms=%lld\n", connected, failed, timeouts, retries, (long long)((t_ready - t_start) / 1000000));
    fflush(stdout);
  }
}

static void print_stats(void) {
  printf("{\"retries\":%d,\"timeouts\":%d,\"connected\":%d,\"failed\":%d,\"lost\":%d,\"connect_ms\":%lld,\"deliveries\":%llu,\"responses\":%llu,"
         "\"http_errors\":%llu,\"pings\":%llu,\"other\":%llu,\"max_us\":%lld,\"pub_sent\":%llu,\"hist\":[",
         retries, timeouts, connected, failed, lost, (long long)((t_ready ? t_ready : now_ns()) - t_start) / 1000000,
         (unsigned long long)deliveries, (unsigned long long)responses, (unsigned long long)http_errors,
         (unsigned long long)pings, (unsigned long long)other_msgs, (long long)max_us, (unsigned long long)pub_sent);
  int first = 1;
  for (int b = 0; b < NB; b++) if (hist[b]) { printf("%s[%lld,%llu]", first ? "" : ",", (long long)bucket_val(b), (unsigned long long)hist[b]); first = 0; }
  int st[6] = { 0 }, total = mode == M_PUB ? pubconns : nconn;
  for (int i = 0; i < next_open && i < total; i++) st[conns[i].state]++;
  printf("],\"states\":[%d,%d,%d,%d,%d,%d],\"ids\":[", st[0], st[1], st[2], st[3], st[4], st[5]);
  first = 1;
  if (idcnt) for (int i = 0; i < MAXID; i++) if (idcnt[i]) {
    printf("%s[%d,%u,%lld]", first ? "" : ",", i, idcnt[i], (long long)((idlast[i] - idt[i]) / 1000)); first = 0;
  }
  printf("]}\n");
  fflush(stdout);
}

static void publish_some(void) {
  int64_t now = now_ns();
  if (now >= pub_until) {
    pub_rate = 0;
    printf("pubdone sent=%llu ms=%lld\n", (unsigned long long)pub_sent, (long long)((now - pub_t0) / 1000000));
    fflush(stdout);
    return;
  }
  char body[4096]; int bs = body_size < 4000 ? body_size : 4000;
  memset(body, 'x', (size_t)bs); body[bs] = 0;
  while (pub_next <= now) {
    pub_id++;
    int K = channels > 1 ? channels : 1;
    int room = (int)((pub_id - 1) % (uint64_t)K);
    conn_t *c = &conns[room / rooms_per_pub];
    if (c->state == S_READY) {
      char id[128], m[4600];
      ident_of(room, id);
      int n = snprintf(m, sizeof m,
                       "{\"command\":\"message\",\"identifier\":\"%s\",\"data\":\"{\\\"action\\\":\\\"broadcast\\\",\\\"id\\\":%llu,\\\"t\\\":%lld,\\\"body\\\":\\\"%s\\\"}\"}",
                       id, (unsigned long long)pub_id, (long long)now_ns(), body);
      send_text(c, m, (size_t)n);
      pub_sent++;
    }
    pub_next += 1000000000LL / pub_rate;
  }
}

static void command(char *line) {
  if (strncmp(line, "go", 2) == 0) {
    if (mode == M_HTTP && !http_started) {
      http_started = 1;
      for (int i = 0; i < next_open && i < nconn; i++)
        if (conns[i].state == S_READY && conns[i].fd >= 0) { conns[i].t0 = now_ns(); send_bytes(&conns[i], req_buf, (size_t)req_len); }
    }
    counting = 1; deliveries = responses = http_errors = 0; max_us = 0; memset(hist, 0, sizeof hist);
    if (idcnt) { memset(idcnt, 0, MAXID * sizeof *idcnt); memset(idlast, 0, MAXID * sizeof *idlast); }
  } else if (strncmp(line, "stop", 4) == 0) counting = 0;
  else if (strncmp(line, "stats", 5) == 0) print_stats();
  else if (strncmp(line, "stuck", 5) == 0) { /* connections still opening: state, local and server address */
    int shown = 0, total = mode == M_PUB ? pubconns : nconn;
    for (int i = 0; i < next_open && i < total && shown < 8; i++) {
      conn_t *c = &conns[i];
      if (c->state == S_READY || c->state == S_DEAD || c->fd < 0) continue;
      struct sockaddr_in a; socklen_t l = sizeof a;
      getsockname(c->fd, (struct sockaddr *)&a, &l);
      char ip[32]; inet_ntop(AF_INET, &a.sin_addr, ip, sizeof ip);
      printf("stuck state=%d local=%s:%d server=%d in=%u out=%u\n", c->state, ip, ntohs(a.sin_port), ports[c->g % (uint32_t)nports], c->in_len, c->out_len - c->out_off);
      shown++;
    }
    fflush(stdout);
  }
  else if (strncmp(line, "pub ", 4) == 0) {
    double secs = 0; int rate = 0;
    sscanf(line + 4, "%d %lf", &rate, &secs);
    if (rate > 0) { pub_rate = rate; pub_t0 = pub_next = now_ns(); pub_until = pub_t0 + (int64_t)(secs * 1e9); pub_sent = 0; }
  } else if (strncmp(line, "quit", 4) == 0) {
    exit(0); /* every socket has SO_LINGER 0: the exit resets them */
  }
}

int main(int argc, char **argv) {
  const char *pp = "44100", *sp = NULL, *lp = NULL;
  for (int i = 1; i + 1 < argc; i += 2) {
    const char *k = argv[i], *v = argv[i + 1];
    if (!strcmp(k, "-mode")) mode = !strcmp(v, "pub") ? M_PUB : !strcmp(v, "http") ? M_HTTP : M_SUB;
    else if (!strcmp(k, "-n")) nconn = atoi(v);
    else if (!strcmp(k, "-offset")) offset_g = atoi(v);
    else if (!strcmp(k, "-ports")) pp = v;
    else if (!strcmp(k, "-src")) sp = v;
    else if (!strcmp(k, "-lports")) lp = v;
    else if (!strcmp(k, "-host")) host = v;
    else if (!strcmp(k, "-path")) path = v;
    else if (!strcmp(k, "-channels")) channels = atoi(v);
    else if (!strcmp(k, "-conc")) conc = atoi(v);
    else if (!strcmp(k, "-size")) body_size = atoi(v);
    else if (!strcmp(k, "-rooms_per_pub")) rooms_per_pub = atoi(v) > 0 ? atoi(v) : 1;
    else { fprintf(stderr, "unknown flag %s\n", k); return 2; }
  }
  parse_ports(pp);
  if (sp) parse_srcs(sp);
  if (lp) sscanf(lp, "%d-%d", &lport_lo, &lport_hi);
  if (mode == M_PUB) { int K = channels > 1 ? channels : 1; pubconns = (K + rooms_per_pub - 1) / rooms_per_pub; }
  if (mode == M_HTTP) req_len = snprintf(req_buf, sizeof req_buf, "GET %s HTTP/1.1\r\nHost: %s\r\n\r\n", path, host);
  struct rlimit rl; getrlimit(RLIMIT_NOFILE, &rl);
  rl.rlim_cur = (rlim_t)(nconn + 1024) > rl.rlim_cur ? (rlim_t)(nconn + 1024) : rl.rlim_cur;
  if (rl.rlim_max != RLIM_INFINITY && rl.rlim_cur > rl.rlim_max) rl.rlim_cur = rl.rlim_max;
  setrlimit(RLIMIT_NOFILE, &rl);
  signal(SIGPIPE, SIG_IGN);
  int total = mode == M_PUB ? pubconns : nconn;
  conns = calloc((size_t)total, sizeof *conns);
  for (int i = 0; i < total; i++) conns[i].fd = -1;
  retry_q = calloc((size_t)total * MAX_ATTEMPTS + 1, sizeof *retry_q);
  retry_at = calloc((size_t)total * MAX_ATTEMPTS + 1, sizeof *retry_at);
  if (mode == M_SUB) { idcnt = calloc(MAXID, sizeof *idcnt); idlast = calloc(MAXID, sizeof *idlast); idt = calloc(MAXID, sizeof *idt); }
  kq = kqueue();
  fcntl(0, F_SETFL, O_NONBLOCK);
  watch(0, EVFILT_READ, EV_ADD, NULL);
  t_start = now_ns();
  open_next();
  struct kevent evs[1024];
  char line[256]; int line_len = 0;
  for (;;) {
    struct timespec ts = { 0, pub_rate ? 1000000 : 100000000 };
    int n = kevent(kq, NULL, 0, evs, 1024, &ts);
    for (int i = 0; i < n; i++) {
      if (evs[i].udata == NULL) {
        char tmp[256]; ssize_t r = read(0, tmp, sizeof tmp);
        if (r == 0) exit(0); /* the harness is gone */
        for (ssize_t j = 0; j < r; j++) {
          if (tmp[j] == '\n') { line[line_len] = 0; command(line); line_len = 0; }
          else if (line_len < 255) line[line_len++] = tmp[j];
        }
        continue;
      }
      conn_t *c = evs[i].udata;
      if (c->fd < 0 || (int)evs[i].ident != c->fd) continue;
      if (evs[i].filter == EVFILT_WRITE) on_writable(c);
      else if (c->state == S_CONNECTING && (evs[i].flags & EV_EOF)) kill_conn(c, 0);
      else on_readable(c);
    }
    if (!done_connecting) {
      int64_t now = now_ns();
      if (now - last_scan > 1000000000LL) {
        last_scan = now;
        int total = mode == M_PUB ? pubconns : nconn;
        for (int i = 0; i < next_open && i < total; i++) {
          conn_t *c = &conns[i];
          if (c->state < S_READY && c->fd >= 0 && now - c->t0 > OPEN_TIMEOUT_NS) { c->attempts = MAX_ATTEMPTS; kill_conn(c, 0); timeouts++; }
        }
      }
      open_next();
    }
    if (pub_rate) publish_some();
  }
}
