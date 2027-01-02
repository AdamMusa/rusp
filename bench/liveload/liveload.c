/* liveload: many live views over WebSockets, for bench/live_run.rb.
 *
 * Reads a spec on stdin (written by live_run.rb, one item per line):
 *   port <n>
 *   path <request path of the WebSocket>
 *   header <a request header line>        (any number)
 *   join <text payload sent after the upgrade>   (any number, in order)
 *   rejoin <the same, for the reconnect phase>   (none: the join's)
 *   event <text payload of one event>
 *   end
 * A view has joined when it has read a text frame that holds no "type": key
 * (a cable's welcome, confirmation and pings do; a join's reply does not);
 * an event's reply is the next frame that does not start with {"type".
 *
 * Then, with N views (-n) on T threads (-t), each thread its own kqueue:
 *   join       every view connects, upgrades and joins at once: each view's
 *              time from connect() to its join's reply, and the wall time
 *              until all have joined
 *   events     every view sends an event, waits for its reply and sends the
 *              next (one in flight per view) for -d seconds: each round
 *              trip, and events per second
 *   reconnect  every view closes its socket, and connects and joins again
 *              at once (as after a network drop): as join
 * After each phase it prints one line and waits for a line on stdin before
 * the next (live_run.rb reads the server's instructions in between):
 *   join n=<views> wall_ms=<> p50_us=<> p99_us=<>
 *   events n=<events> secs=<> p50_us=<> p99_us=<> per_sec=<>
 *   reconnect n=<views> wall_ms=<> p50_us=<> p99_us=<>
 */
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define MAXJOIN 8
static int port;
static char path[4096];
static char headers[16384];
static char *joins[MAXJOIN], *rejoins[MAXJOIN];
static int njoins, nrejoins, rejoining;
static char *event_payload;
static int nviews = 1, nthreads = 1;
static double secs = 5;

enum { S_CONNECT, S_UPGRADE, S_JOIN, S_IDLE, S_EVENT, S_DONE };

typedef struct {
  int fd;
  int state;
  uint64_t t0;      /* connect() or the event's send, ns */
  char *in;         /* bytes read, not yet a whole frame */
  size_t len, cap;
} View;

typedef struct {
  int id;
  View *views;
  int n;
  int kq;
  uint64_t *lat;    /* round trips of the current phase, ns */
  size_t nlat, caplat;
  int pending;      /* views not yet joined */
  pthread_t th;
} Worker;

static Worker *workers;
static volatile uint64_t deadline;   /* end of the events phase, ns */
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
static int arrived, generation;

static void barrier(void) {
  pthread_mutex_lock(&mu);
  int g = generation;
  if (++arrived == nthreads + 1) {
    arrived = 0;
    generation++;
    pthread_cond_broadcast(&cv);
  } else {
    while (g == generation) pthread_cond_wait(&cv, &mu);
  }
  pthread_mutex_unlock(&mu);
}

static uint64_t now_ns(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static void die(const char *m) {
  perror(m);
  exit(1);
}

static void record(Worker *w, uint64_t ns) {
  if (w->nlat == w->caplat) {
    w->caplat = w->caplat ? w->caplat * 2 : 4096;
    w->lat = realloc(w->lat, w->caplat * sizeof(uint64_t));
  }
  w->lat[w->nlat++] = ns;
}

static void write_all(int fd, const char *b, size_t n) {
  while (n > 0) {
    ssize_t k = write(fd, b, n);
    if (k < 0) {
      if (errno == EAGAIN || errno == EINTR) continue; /* (small frames: the buffer drains) */
      return;
    }
    b += k;
    n -= (size_t)k;
  }
}

/* One masked text frame. */
static void send_text(int fd, const char *p) {
  size_t n = strlen(p);
  unsigned char hdr[14];
  size_t h = 0;
  hdr[h++] = 0x81;
  if (n < 126) hdr[h++] = 0x80 | (unsigned char)n;
  else if (n < 65536) { hdr[h++] = 0x80 | 126; hdr[h++] = n >> 8; hdr[h++] = n & 0xff; }
  else { hdr[h++] = 0x80 | 127; for (int i = 7; i >= 0; i--) hdr[h++] = (n >> (8 * i)) & 0xff; }
  unsigned char mask[4] = {0x12, 0x34, 0x56, 0x78};
  memcpy(hdr + h, mask, 4);
  h += 4;
  char stackbuf[4096];
  char *buf = h + n <= sizeof stackbuf ? stackbuf : malloc(h + n);
  memcpy(buf, hdr, h);
  for (size_t i = 0; i < n; i++) buf[h + i] = p[i] ^ mask[i & 3];
  write_all(fd, buf, h + n);
  if (buf != stackbuf) free(buf);
}

static void start_connect(Worker *w, View *v) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) die("socket");
  int one = 1;
  setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  fcntl(fd, F_SETFL, O_NONBLOCK);
  struct sockaddr_in a = {0};
  a.sin_family = AF_INET;
  a.sin_port = htons(port);
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  v->fd = fd;
  v->len = 0;
  v->t0 = now_ns();
  v->state = S_CONNECT;
  if (connect(fd, (struct sockaddr *)&a, sizeof a) < 0 && errno != EINPROGRESS) die("connect");
  struct kevent ev[2];
  EV_SET(&ev[0], fd, EVFILT_READ, EV_ADD, 0, 0, v);
  EV_SET(&ev[1], fd, EVFILT_WRITE, EV_ADD | EV_ONESHOT, 0, 0, v);
  if (kevent(w->kq, ev, 2, NULL, 0, NULL) < 0) die("kevent");
}

static void send_upgrade(View *v) {
  char req[24576];
  int n = snprintf(req, sizeof req,
                   "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n"
                   "Origin: http://127.0.0.1:%d\r\n%s\r\n",
                   path, port, port, headers);
  write_all(v->fd, req, (size_t)n);
  v->state = S_UPGRADE;
}

static void send_event(View *v) {
  v->t0 = now_ns();
  v->state = S_EVENT;
  send_text(v->fd, event_payload);
}

/* A view's frame arrived (its reply when it is not a cable control frame). */
static void on_text(Worker *w, View *v, const char *p, size_t n) {
  if (n >= 7 && memcmp(p, "{\"type\"", 7) == 0) return;
  if (v->state == S_JOIN && memmem(p, n, "\"type\":\"", 8)) return; /* (a cable's confirmation names its identifier first) */
  uint64_t t = now_ns();
  if (v->state == S_JOIN) {
    record(w, t - v->t0);
    v->state = S_IDLE;
    w->pending--;
  } else if (v->state == S_EVENT) {
    record(w, t - v->t0);
    if (t < deadline) send_event(v);
    else {
      v->state = S_IDLE;
      w->pending--;
    }
  }
}

static void on_readable(Worker *w, View *v) {
  for (;;) {
    if (v->cap - v->len < 65536) {
      v->cap = v->cap ? v->cap * 2 : 131072;
      v->in = realloc(v->in, v->cap);
    }
    ssize_t k = read(v->fd, v->in + v->len, v->cap - v->len);
    if (k == 0) {
      fprintf(stderr, "liveload: the server closed a view (state %d)\n", v->state);
      exit(1);
    }
    if (k < 0) {
      if (errno == EAGAIN) break;
      if (errno == EINTR) continue;
      die("read");
    }
    v->len += (size_t)k;
  }
  size_t off = 0;
  if (v->state == S_UPGRADE) {
    char *end = memmem(v->in, v->len, "\r\n\r\n", 4);
    if (!end) return;
    if (v->len < 12 || memcmp(v->in + 9, "101", 3) != 0) {
      fprintf(stderr, "liveload: upgrade refused: %.*s\n", (int)(v->len < 200 ? v->len : 200), v->in);
      exit(1);
    }
    off = (size_t)(end - v->in) + 4;
    v->state = S_JOIN;
    if (rejoining && nrejoins > 0)
      for (int i = 0; i < nrejoins; i++) send_text(v->fd, rejoins[i]);
    else
      for (int i = 0; i < njoins; i++) send_text(v->fd, joins[i]);
  }
  for (;;) {
    size_t avail = v->len - off;
    if (avail < 2) break;
    unsigned char *b = (unsigned char *)v->in + off;
    size_t plen = b[1] & 0x7f, h = 2;
    if (plen == 126) {
      if (avail < 4) break;
      plen = ((size_t)b[2] << 8) | b[3];
      h = 4;
    } else if (plen == 127) {
      if (avail < 10) break;
      plen = 0;
      for (int i = 0; i < 8; i++) plen = (plen << 8) | b[2 + i];
      h = 10;
    }
    if (avail < h + plen) break;
    int op = b[0] & 0x0f;
    if (op == 1) on_text(w, v, (char *)b + h, plen);
    else if (op == 8) {
      fprintf(stderr, "liveload: the server closed a view with a close frame\n");
      exit(1);
    }
    off += h + plen;
  }
  memmove(v->in, v->in + off, v->len - off);
  v->len -= off;
}

static void run_loop(Worker *w) {
  struct kevent evs[256];
  while (w->pending > 0) {
    struct timespec ts = {0, 50000000};
    int k = kevent(w->kq, NULL, 0, evs, 256, &ts);
    if (k < 0) {
      if (errno == EINTR) continue;
      die("kevent wait");
    }
    for (int i = 0; i < k; i++) {
      View *v = evs[i].udata;
      if (evs[i].filter == EVFILT_WRITE) {
        if (v->state == S_CONNECT) send_upgrade(v);
      } else {
        on_readable(w, v);
      }
    }
  }
}

static void *worker_main(void *arg) {
  Worker *w = arg;
  w->kq = kqueue();
  /* join */
  barrier();
  w->pending = w->n;
  for (int i = 0; i < w->n; i++) start_connect(w, &w->views[i]);
  run_loop(w);
  barrier();
  /* events */
  barrier();
  w->pending = w->n;
  for (int i = 0; i < w->n; i++) send_event(&w->views[i]);
  run_loop(w);
  barrier();
  /* reconnect */
  barrier();
  for (int i = 0; i < w->n; i++) {
    close(w->views[i].fd); /* (closing removes its kevents) */
  }
  w->pending = w->n;
  for (int i = 0; i < w->n; i++) start_connect(w, &w->views[i]);
  run_loop(w);
  barrier();
  return NULL;
}

static int cmp64(const void *a, const void *b) {
  uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
  return x < y ? -1 : x > y;
}

/* The phase's round trips of every thread, then clears them. */
static void report(const char *name, uint64_t wall_ns, int events) {
  size_t n = 0;
  for (int i = 0; i < nthreads; i++) n += workers[i].nlat;
  uint64_t *all = malloc((n ? n : 1) * sizeof(uint64_t));
  size_t k = 0;
  for (int i = 0; i < nthreads; i++) {
    memcpy(all + k, workers[i].lat, workers[i].nlat * sizeof(uint64_t));
    k += workers[i].nlat;
    workers[i].nlat = 0;
  }
  qsort(all, n, sizeof(uint64_t), cmp64);
  double p50 = n ? all[(n - 1) / 2] / 1000.0 : 0;
  size_t i99 = n ? (size_t)((double)n * 0.99 + 0.999999) : 1;
  double p99 = n ? all[(i99 > 0 ? i99 : 1) - 1] / 1000.0 : 0;
  double wall = wall_ns / 1e6;
  if (events)
    printf("%s n=%zu secs=%.3f p50_us=%.1f p99_us=%.1f per_sec=%.0f\n", name, n, wall / 1000, p50, p99,
           n / (wall / 1000));
  else
    printf("%s n=%zu wall_ms=%.2f p50_us=%.1f p99_us=%.1f\n", name, n, wall, p50, p99);
  fflush(stdout);
  free(all);
}

static void wait_line(void) {
  char buf[64];
  if (!fgets(buf, sizeof buf, stdin)) exit(0);
}

static char *dup_line(const char *s) {
  size_t n = strlen(s);
  char *d = malloc(n + 1);
  memcpy(d, s, n + 1);
  return d;
}

int main(int argc, char **argv) {
  int c;
  while ((c = getopt(argc, argv, "n:t:d:")) != -1) {
    if (c == 'n') nviews = atoi(optarg);
    else if (c == 't') nthreads = atoi(optarg);
    else if (c == 'd') secs = atof(optarg);
  }
  if (nthreads > nviews) nthreads = nviews;
  static char line[65536];
  while (fgets(line, sizeof line, stdin)) {
    line[strcspn(line, "\n")] = 0;
    if (strncmp(line, "port ", 5) == 0) port = atoi(line + 5);
    else if (strncmp(line, "path ", 5) == 0) snprintf(path, sizeof path, "%s", line + 5);
    else if (strncmp(line, "header ", 7) == 0) {
      strncat(headers, line + 7, sizeof headers - strlen(headers) - 3);
      strcat(headers, "\r\n");
    } else if (strncmp(line, "join ", 5) == 0 && njoins < MAXJOIN) joins[njoins++] = dup_line(line + 5);
    else if (strncmp(line, "rejoin ", 7) == 0 && nrejoins < MAXJOIN) rejoins[nrejoins++] = dup_line(line + 7);
    else if (strncmp(line, "event ", 6) == 0) event_payload = dup_line(line + 6);
    else if (strcmp(line, "end") == 0) break;
  }
  if (!port || !event_payload) {
    fprintf(stderr, "liveload: the spec needs port and event\n");
    return 2;
  }
  workers = calloc((size_t)nthreads, sizeof(Worker));
  View *views = calloc((size_t)nviews, sizeof(View));
  for (int i = 0, at = 0; i < nthreads; i++) {
    int n = nviews / nthreads + (i < nviews % nthreads);
    workers[i].id = i;
    workers[i].views = views + at;
    workers[i].n = n;
    at += n;
    pthread_create(&workers[i].th, NULL, worker_main, &workers[i]);
  }
  uint64_t t0 = now_ns();
  barrier();
  barrier();
  report("join", now_ns() - t0, 0);
  wait_line();
  t0 = now_ns();
  deadline = t0 + (uint64_t)(secs * 1e9);
  barrier();
  barrier();
  report("events", now_ns() - t0, 1);
  wait_line();
  rejoining = 1;
  t0 = now_ns();
  barrier();
  barrier();
  report("reconnect", now_ns() - t0, 0);
  for (int i = 0; i < nthreads; i++) pthread_join(workers[i].th, NULL);
  return 0;
}
