/* Room page, hand-written C: the "what would a C programmer do" ceiling for
 * bench/page/SPEC.md.
 *
 *   cc -O2 -o bench/bin/page-c bench/page-c/server.c -lsqlite3 -lpthread
 *   PAGE_DB=bench/page/campfire.sqlite3 PORT=8601 bench/bin/page-c
 *
 * Design:
 * - One event loop (kqueue on macOS/BSD, epoll on Linux) per core, all on
 *   one shared listening socket; each wake-up accepts one connection so
 *   connections spread over the loops. (Per-thread SO_REUSEPORT listeners
 *   do not balance on macOS.)
 * - Each loop owns a read-only SQLite connection (SQLITE_OPEN_NOMUTEX: no
 *   locking, the connection never leaves its thread) and two prepared
 *   statements, re-bound per request. Every request runs both queries; no
 *   results are cached.
 * - The page is rendered straight from sqlite3_column_text() pointers into a
 *   per-loop body buffer (escaping with a 256-entry table, integers with a
 *   hand-rolled itoa), then headers + body are appended to a per-loop output
 *   buffer. All responses produced by one read (pipelining) leave in one
 *   write(); only what the kernel does not take is copied to the socket's
 *   own queue, which then waits for writability. Requests are parsed from a
 *   per-loop read buffer, so idle keep-alive sockets hold no buffers.
 */
#define _GNU_SOURCE
#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <pthread.h>
#include <unistd.h>
#include <fcntl.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <signal.h>
#include <time.h>
#include <sqlite3.h>
#ifdef __linux__
#include <sys/epoll.h>
#else
#include <sys/event.h>
#endif

/* ---- growable byte buffer ------------------------------------------------ */
typedef struct { char *p; size_t len, cap; } buf_t;

static void buf_grow(buf_t *b, size_t need) {
  size_t c = b->cap ? b->cap : 4096;
  while (c < need) c *= 2;
  b->p = realloc(b->p, c);
  if (!b->p) { perror("realloc"); exit(1); }
  b->cap = c;
}
static inline void reserve(buf_t *b, size_t extra) { if (b->len + extra > b->cap) buf_grow(b, b->len + extra); }
static inline void put(buf_t *b, const void *s, size_t n) { reserve(b, n); memcpy(b->p + b->len, s, n); b->len += n; }
#define PUT(b, lit) put((b), lit, sizeof(lit) - 1)

static inline void put_int(buf_t *b, long long v) {
  char tmp[24]; int i = 24; unsigned long long u = v < 0 ? -(unsigned long long)v : (unsigned long long)v;
  do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
  if (v < 0) tmp[--i] = '-';
  put(b, tmp + i, (size_t)(24 - i));
}

/* HTML escape: & < > " ' (SPEC.md). Table lookup; untouched runs are copied whole. */
static unsigned char html_esc[256];
static const char *html_rep[6] = { NULL, "&amp;", "&lt;", "&gt;", "&quot;", "&#39;" };
static const unsigned char html_rep_len[6] = { 0, 5, 4, 4, 6, 5 };

static void put_html(buf_t *b, const unsigned char *s, size_t n) {
  reserve(b, n * 6);
  char *o = b->p + b->len;
  size_t run = 0;
  for (size_t i = 0; i < n; i++) {
    unsigned k = html_esc[s[i]];
    if (__builtin_expect(k, 0)) {
      memcpy(o, s + run, i - run); o += i - run;
      memcpy(o, html_rep[k], html_rep_len[k]); o += html_rep_len[k];
      run = i + 1;
    }
  }
  memcpy(o, s + run, n - run); o += n - run;
  b->len = (size_t)(o - b->p);
}

/* JSON string: quote, escape " \ and control characters; UTF-8 stays raw. */
static void put_json_str(buf_t *b, const unsigned char *s, size_t n) {
  reserve(b, n * 6 + 2);
  char *o = b->p + b->len;
  *o++ = '"';
  size_t run = 0;
  for (size_t i = 0; i < n; i++) {
    unsigned char c = s[i];
    if (__builtin_expect(c < 0x20 || c == '"' || c == '\\', 0)) {
      memcpy(o, s + run, i - run); o += i - run;
      *o++ = '\\';
      switch (c) {
        case '"': *o++ = '"'; break;
        case '\\': *o++ = '\\'; break;
        case '\n': *o++ = 'n'; break;
        case '\r': *o++ = 'r'; break;
        case '\t': *o++ = 't'; break;
        case '\b': *o++ = 'b'; break;
        case '\f': *o++ = 'f'; break;
        default: o += sprintf(o, "u%04x", c);
      }
      run = i + 1;
    }
  }
  memcpy(o, s + run, n - run); o += n - run;
  *o++ = '"';
  b->len = (size_t)(o - b->p);
}

/* ---- per-loop state ------------------------------------------------------ */
typedef struct {
  int fd, want_write, closed;
  buf_t in, out;
  size_t out_off;
} conn_t;

typedef struct {
  int ep;                       /* kqueue / epoll fd */
  sqlite3 *db;
  sqlite3_stmt *room, *msgs;
  buf_t body, room_name;        /* scratch: rendered body, escaped room name */
  buf_t wout;                   /* responses rendered for a socket with nothing queued */
  buf_t *dst;                   /* where respond() appends: wout or the socket's own queue */
  char *rbuf;                   /* read buffer shared by the loop's sockets */
  char date[40]; time_t date_at;
  conn_t **dead; int ndead, capdead;
} loop_t;

static int lfd;
static const char *db_path;
static const char SERVER_HDR[] = "Server: C\r\n";

static const char *date_now(loop_t *l) {
  time_t t = time(NULL);
  if (t != l->date_at) {
    struct tm g; gmtime_r(&t, &g);
    strftime(l->date, sizeof l->date, "%a, %d %b %Y %H:%M:%S GMT", &g);
    l->date_at = t;
  }
  return l->date;
}

/* ---- poller abstraction ---------------------------------------------------- */
#ifdef __linux__
static void poll_add(loop_t *l, int fd, void *ud, int exclusive) {
  struct epoll_event e = { .events = EPOLLIN | (exclusive ? EPOLLEXCLUSIVE : 0), .data.ptr = ud };
  epoll_ctl(l->ep, EPOLL_CTL_ADD, fd, &e);
}
static void poll_write(loop_t *l, conn_t *c, int on) {
  struct epoll_event e = { .events = EPOLLIN | (on ? EPOLLOUT : 0), .data.ptr = c };
  epoll_ctl(l->ep, EPOLL_CTL_MOD, c->fd, &e);
}
#else
static void poll_add(loop_t *l, int fd, void *ud, int exclusive) {
  (void)exclusive;
  struct kevent e; EV_SET(&e, fd, EVFILT_READ, EV_ADD, 0, 0, ud);
  kevent(l->ep, &e, 1, NULL, 0, NULL);
}
static void poll_write(loop_t *l, conn_t *c, int on) {
  struct kevent e; EV_SET(&e, c->fd, EVFILT_WRITE, on ? EV_ADD | EV_ENABLE : EV_DELETE, 0, 0, c);
  kevent(l->ep, &e, 1, NULL, 0, NULL);
}
#endif

static void conn_close(loop_t *l, conn_t *c) {
  if (c->closed) return;
  c->closed = 1;
  close(c->fd);                 /* also drops its kqueue/epoll registrations */
  /* Freed after the current batch of events: a later event in the same
   * batch may still point at it. */
  if (l->ndead == l->capdead) { l->capdead = l->capdead ? l->capdead * 2 : 64; l->dead = realloc(l->dead, sizeof *l->dead * (size_t)l->capdead); }
  l->dead[l->ndead++] = c;
}

static void flush(loop_t *l, conn_t *c) {
  while (c->out_off < c->out.len) {
    ssize_t w = write(c->fd, c->out.p + c->out_off, c->out.len - c->out_off);
    if (w < 0) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN) {
        if (!c->want_write) { c->want_write = 1; poll_write(l, c, 1); }
        return;
      }
      conn_close(l, c);
      return;
    }
    c->out_off += (size_t)w;
  }
  free(c->out.p); /* the per-socket queue only ever holds what a write left behind */
  c->out.p = NULL; c->out.len = c->out.cap = c->out_off = 0;
  if (c->want_write) { c->want_write = 0; poll_write(l, c, 0); }
}

/* ---- the two endpoints ---------------------------------------------------- */
static void respond(loop_t *l, conn_t *c, int status, const char *ctype, const buf_t *body) {
  (void)c;
  buf_t *o = l->dst;
  if (status == 200) PUT(o, "HTTP/1.1 200 OK\r\n"); else PUT(o, "HTTP/1.1 404 Not Found\r\n");
  PUT(o, SERVER_HDR);
  PUT(o, "Date: "); put(o, date_now(l), 29); PUT(o, "\r\nContent-Type: ");
  put(o, ctype, strlen(ctype));
  PUT(o, "\r\nContent-Length: "); put_int(o, (long long)body->len); PUT(o, "\r\n\r\n");
  put(o, body->p, body->len);
}

static void not_found(loop_t *l, conn_t *c) {
  l->body.len = 0; PUT(&l->body, "Not Found");
  respond(l, c, 404, "text/plain; charset=utf-8", &l->body);
}

/* Looks the room up; leaves its escaped name in l->room_name. */
static int load_room(loop_t *l, long long room_id) {
  sqlite3_stmt *s = l->room;
  sqlite3_bind_int64(s, 1, room_id);
  int ok = sqlite3_step(s) == SQLITE_ROW;
  if (ok) {
    l->room_name.len = 0;
    put_html(&l->room_name, sqlite3_column_text(s, 1), (size_t)sqlite3_column_bytes(s, 1));
  }
  sqlite3_reset(s);
  return ok;
}

static void room_page(loop_t *l, conn_t *c, long long rid) {
  if (!load_room(l, rid)) { not_found(l, c); return; }
  buf_t *b = &l->body; b->len = 0;
  const buf_t *r = &l->room_name;
  PUT(b, "<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
         "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n<title>");
  put(b, r->p, r->len);
  PUT(b, " | Campfire</title>\n<link rel=\"stylesheet\" href=\"/assets/campfire.css\">\n"
         "<script src=\"/assets/campfire.js\" defer></script>\n</head>\n<body>\n<header class=\"room-header\">\n<h1>");
  put(b, r->p, r->len);
  PUT(b, "</h1>\n<nav><a href=\"/rooms\">All rooms</a> <a href=\"/rooms/"); put_int(b, rid);
  PUT(b, "/settings\">Settings</a></nav>\n</header>\n<main id=\"messages\" class=\"messages\" data-room-id=\""); put_int(b, rid);
  PUT(b, "\">\n");
  sqlite3_stmt *s = l->msgs;
  sqlite3_bind_int64(s, 1, rid);
  while (sqlite3_step(s) == SQLITE_ROW) {
    long long id = sqlite3_column_int64(s, 0), uid = sqlite3_column_int64(s, 1);
    const unsigned char *at = sqlite3_column_text(s, 4); int atn = sqlite3_column_bytes(s, 4);
    PUT(b, "<article class=\"message\" id=\"message_"); put_int(b, id);
    PUT(b, "\" data-user-id=\""); put_int(b, uid);
    PUT(b, "\">\n<div class=\"message__meta\"><strong class=\"message__author\">");
    put_html(b, sqlite3_column_text(s, 2), (size_t)sqlite3_column_bytes(s, 2));
    PUT(b, "</strong> <a class=\"message__time\" href=\"/rooms/"); put_int(b, rid);
    PUT(b, "/messages/"); put_int(b, id);
    PUT(b, "\"><time datetime=\""); put(b, at, (size_t)atn);
    PUT(b, "\">"); if (atn >= 16) put(b, at + 11, 5);
    PUT(b, "</time></a></div>\n<div class=\"message__body\">");
    put_html(b, sqlite3_column_text(s, 3), (size_t)sqlite3_column_bytes(s, 3));
    PUT(b, "</div>\n</article>\n");
  }
  sqlite3_reset(s);
  PUT(b, "</main>\n<form class=\"composer\" action=\"/rooms/"); put_int(b, rid);
  PUT(b, "/messages\" method=\"post\">\n<textarea name=\"message[body]\" placeholder=\"Message ");
  put(b, r->p, r->len);
  PUT(b, "\" rows=\"1\"></textarea>\n<button type=\"submit\">Send</button>\n</form>\n</body>\n</html>\n");
  respond(l, c, 200, "text/html; charset=utf-8", b);
}

static void room_json(loop_t *l, conn_t *c, long long rid) {
  if (!load_room(l, rid)) { not_found(l, c); return; }
  buf_t *b = &l->body; b->len = 0;
  sqlite3_stmt *s = l->msgs;
  sqlite3_bind_int64(s, 1, rid);
  PUT(b, "[");
  int first = 1;
  while (sqlite3_step(s) == SQLITE_ROW) {
    if (!first) PUT(b, ",");
    first = 0;
    PUT(b, "{\"id\":"); put_int(b, sqlite3_column_int64(s, 0));
    PUT(b, ",\"body\":"); put_json_str(b, sqlite3_column_text(s, 3), (size_t)sqlite3_column_bytes(s, 3));
    PUT(b, ",\"created_at\":"); put_json_str(b, sqlite3_column_text(s, 4), (size_t)sqlite3_column_bytes(s, 4));
    PUT(b, ",\"user\":{\"id\":"); put_int(b, sqlite3_column_int64(s, 1));
    PUT(b, ",\"name\":"); put_json_str(b, sqlite3_column_text(s, 2), (size_t)sqlite3_column_bytes(s, 2));
    PUT(b, "}}");
  }
  sqlite3_reset(s);
  PUT(b, "]");
  respond(l, c, 200, "application/json; charset=utf-8", b);
}

/* Routes GET /rooms/:id and GET /rooms/:id/messages.json. */
static void route(loop_t *l, conn_t *c, const char *m, size_t mlen, const char *p, size_t n) {
  if (mlen != 3 || memcmp(m, "GET", 3) != 0 || n < 8 || memcmp(p, "/rooms/", 7) != 0) { not_found(l, c); return; }
  size_t i = 7; long long id = 0;
  if (i >= n || p[i] < '0' || p[i] > '9') { not_found(l, c); return; }
  while (i < n && p[i] >= '0' && p[i] <= '9' && i < 25) id = id * 10 + (p[i++] - '0');
  if (i == n) room_page(l, c, id);
  else if (n - i == 14 && memcmp(p + i, "/messages.json", 14) == 0) room_json(l, c, id);
  else not_found(l, c);
}

#define RBUF (64 * 1024)

/* Requests are parsed straight from the loop's read buffer; only an
 * incomplete tail is kept per socket. Responses for a socket with nothing
 * queued are rendered into the loop's buffer and written from there; only
 * what the kernel does not take is copied to the socket's own queue. So an
 * idle keep-alive connection holds no buffers at all. */
static void on_read(loop_t *l, conn_t *c) {
  ssize_t r = read(c->fd, l->rbuf, RBUF);
  if (r <= 0) {
    if (r < 0 && (errno == EAGAIN || errno == EINTR)) return;
    conn_close(l, c);
    return;
  }
  char *data; size_t len;
  int in_scratch = c->in.len == 0;
  if (in_scratch) { data = l->rbuf; len = (size_t)r; }
  else { put(&c->in, l->rbuf, (size_t)r); data = c->in.p; len = c->in.len; }
  int direct = c->out.len == 0;
  l->dst = direct ? &l->wout : &c->out;
  l->wout.len = 0;
  size_t off = 0;
  for (;;) {
    char *start = data + off;
    char *end = memmem(start, len - off, "\r\n\r\n", 4);
    if (!end) break;
    char *sp1 = memchr(start, ' ', (size_t)(end - start));
    char *sp2 = sp1 ? memchr(sp1 + 1, ' ', (size_t)(end - sp1 - 1)) : NULL;
    if (!sp2) { conn_close(l, c); return; }
    char *q = memchr(sp1 + 1, '?', (size_t)(sp2 - sp1 - 1)); /* ignore a query string */
    route(l, c, start, (size_t)(sp1 - start), sp1 + 1, (size_t)((q ? q : sp2) - sp1 - 1));
    off = (size_t)(end - data) + 4;
  }
  size_t rest = len - off;
  if (in_scratch) { if (rest) put(&c->in, data + off, rest); }
  else if (rest) { memmove(c->in.p, c->in.p + off, rest); c->in.len = rest; }
  else { free(c->in.p); c->in.p = NULL; c->in.len = c->in.cap = 0; }
  if (c->in.len > (1u << 20)) { conn_close(l, c); return; } /* header too large */
  if (!direct) { if (!c->want_write) flush(l, c); return; }
  size_t done = 0;
  while (done < l->wout.len) {
    ssize_t w = write(c->fd, l->wout.p + done, l->wout.len - done);
    if (w < 0) {
      if (errno == EINTR) continue;
      if (errno == EAGAIN) break;
      conn_close(l, c);
      return;
    }
    done += (size_t)w;
  }
  if (done < l->wout.len) { /* the kernel took part of it: queue the rest, wait for writability */
    put(&c->out, l->wout.p + done, l->wout.len - done);
    c->out_off = 0;
    c->want_write = 1;
    poll_write(l, c, 1);
  }
}

static void on_accept(loop_t *l) {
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
  poll_add(l, fd, c, 0);
}

static const char ROOM_SQL[] = "SELECT id, name FROM rooms WHERE id = ?";
static const char MSGS_SQL[] =
  "SELECT m.id, m.user_id, u.name, m.body, m.created_at FROM messages m JOIN users u ON u.id = m.user_id "
  "WHERE m.room_id = ? ORDER BY m.created_at DESC, m.id DESC LIMIT 40";

static void *loop_main(void *arg) {
  loop_t *l = arg;
  l->rbuf = malloc(RBUF);
  if (sqlite3_open_v2(db_path, &l->db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, NULL) != SQLITE_OK ||
      /* wait out another thread's wal-index recovery at startup instead of
         failing with "database is locked" (Facet opens with 5000 ms too) */
      sqlite3_busy_timeout(l->db, 5000) != SQLITE_OK ||
      sqlite3_prepare_v3(l->db, ROOM_SQL, -1, SQLITE_PREPARE_PERSISTENT, &l->room, NULL) != SQLITE_OK ||
      sqlite3_prepare_v3(l->db, MSGS_SQL, -1, SQLITE_PREPARE_PERSISTENT, &l->msgs, NULL) != SQLITE_OK) {
    fprintf(stderr, "sqlite %s: %s\n", db_path, sqlite3_errmsg(l->db));
    exit(1);
  }
#ifdef __linux__
  l->ep = epoll_create1(0);
  poll_add(l, lfd, NULL, 1);
  struct epoll_event evs[256];
  for (;;) {
    int n = epoll_wait(l->ep, evs, 256, -1);
    for (int i = 0; i < n; i++) {
      conn_t *c = evs[i].data.ptr;
      if (!c) { on_accept(l); continue; }
      if (c->closed) continue;
      if (evs[i].events & (EPOLLIN | EPOLLERR | EPOLLHUP)) on_read(l, c);
      if (!c->closed && (evs[i].events & EPOLLOUT)) flush(l, c);
    }
#else
  l->ep = kqueue();
  poll_add(l, lfd, NULL, 0);
  struct kevent evs[256];
  for (;;) {
    int n = kevent(l->ep, NULL, 0, evs, 256, NULL);
    for (int i = 0; i < n; i++) {
      conn_t *c = evs[i].udata;
      if (!c) { on_accept(l); continue; }
      if (c->closed) continue;
      if (evs[i].filter == EVFILT_READ) on_read(l, c);
      else if (evs[i].filter == EVFILT_WRITE) flush(l, c);
    }
#endif
    for (int i = 0; i < l->ndead; i++) { free(l->dead[i]->in.p); free(l->dead[i]->out.p); free(l->dead[i]); }
    l->ndead = 0;
  }
  return NULL;
}

int main(void) {
  signal(SIGPIPE, SIG_IGN);
  html_esc['&'] = 1; html_esc['<'] = 2; html_esc['>'] = 3; html_esc['"'] = 4; html_esc['\''] = 5;
  db_path = getenv("PAGE_DB") ? getenv("PAGE_DB") : "bench/page/campfire.sqlite3";
  int port = getenv("PORT") ? atoi(getenv("PORT")) : 8601;
  long n = getenv("THREADS") ? atol(getenv("THREADS")) : sysconf(_SC_NPROCESSORS_ONLN);
  if (n < 1) n = 1;
  if (n > 256) n = 256;

  lfd = socket(AF_INET, SOCK_STREAM, 0);
  int one = 1;
  setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in a = { 0 };
  a.sin_family = AF_INET; a.sin_port = htons((unsigned short)port); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(lfd, (void *)&a, sizeof a) < 0) { perror("bind"); return 1; }
  listen(lfd, 4096);
  fcntl(lfd, F_SETFL, O_NONBLOCK);

  pthread_t t[256];
  loop_t *loops = calloc((size_t)n, sizeof *loops);
  for (long i = 0; i < n; i++) pthread_create(&t[i], NULL, loop_main, &loops[i]);
  for (long i = 0; i < n; i++) pthread_join(t[i], NULL);
  return 0;
}
