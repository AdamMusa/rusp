/* CRUD JSON API, hand-written C: the "what would a C programmer do" ceiling
 * for bench/crud/SPEC.md.
 *
 *   cc -O2 -o bench/bin/crud-c bench/crud-c/server.c -lsqlite3 -lpthread
 *   CRUD_DB=bench/crud/work.sqlite3 PORT=8701 bench/bin/crud-c
 *
 * Design (the event-loop and output side is bench/page-c's):
 * - One event loop (kqueue on macOS/BSD, epoll on Linux) per core, all on
 *   one shared listening socket; each wake-up accepts one connection so
 *   connections spread over the loops.
 * - Each loop owns one read-write SQLite connection (SQLITE_OPEN_NOMUTEX:
 *   it never leaves its thread; WAL, synchronous=NORMAL, foreign_keys=ON,
 *   busy_timeout 5000 ms) and its statements, prepared once with
 *   SQLITE_PREPARE_PERSISTENT and re-bound per request: the index page and
 *   show (articles JOIN authors), the author's name, INSERT, UPDATE (all
 *   columns), DELETE. Every write is one autocommit statement: a create is
 *   the author lookup (validation, and the name for the response) plus the
 *   INSERT (id from sqlite3_last_insert_rowid); an update loads the row,
 *   applies the keys present, looks the author up and UPDATEs; responses
 *   are rendered from the values in hand. SQLite has one writer at a time:
 *   a loop that finds the write lock taken waits in the busy handler (up
 *   to 5 s), blocking its own sockets meanwhile, as a single-threaded
 *   worker process (Facet's) does.
 * - Requests (with Content-Length bodies) are parsed from a per-loop read
 *   buffer; JSON bodies by a small validating parser (all escapes, \uXXXX
 *   surrogate pairs to UTF-8; unknown keys skipped). Responses go into a
 *   per-loop output buffer; all responses produced by one read leave in one
 *   write(); what the kernel does not take waits for writability.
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
#include <strings.h>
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
static inline void put(buf_t *b, const void *s, size_t n) { reserve(b, n); if (n) memcpy(b->p + b->len, s, n); b->len += n; }
static inline void putc1(buf_t *b, char ch) { reserve(b, 1); b->p[b->len++] = ch; }
#define PUT(b, lit) put((b), lit, sizeof(lit) - 1)

static inline void put_int(buf_t *b, long long v) {
  char tmp[24]; int i = 24; unsigned long long u = v < 0 ? -(unsigned long long)v : (unsigned long long)v;
  do { tmp[--i] = (char)('0' + u % 10); u /= 10; } while (u);
  if (v < 0) tmp[--i] = '-';
  put(b, tmp + i, (size_t)(24 - i));
}

/* JSON string per SPEC.md: quote, escape " \ and control characters; UTF-8 stays raw. */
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
        default: {
          static const char hex[] = "0123456789abcdef";
          *o++ = 'u'; *o++ = '0'; *o++ = '0'; *o++ = hex[c >> 4]; *o++ = hex[c & 15];
        }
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

/* An article as parsed from a request or loaded from a row. Strings live in
 * the loop's own buffers. */
typedef struct {
  int has_title, has_body, has_author, has_published;
  int title_null, body_null, author_null;
  buf_t title, body;
  buf_t key, tmp;              /* parser scratch */
  long long author_id;
  int author_ok;               /* author_id was an integer (or integer string) */
  int published;
} art_t;

typedef struct {
  int ep;                       /* kqueue / epoll fd */
  sqlite3 *db;
  sqlite3_stmt *index, *show, *author, *insert, *update, *del;
  buf_t body;                   /* scratch: rendered body */
  buf_t author_name;            /* scratch: the author's name */
  buf_t created_at;             /* scratch: an updated row's created_at */
  art_t art;                    /* scratch: the request's / the row's article */
  buf_t wout;                   /* responses rendered for a socket with nothing queued */
  buf_t *dst;                   /* where respond() appends: wout or the socket's own queue */
  char *rbuf;                   /* read buffer shared by the loop's sockets */
  char date[40]; char stamp[24]; time_t date_at;
  conn_t **dead; int ndead, capdead;
} loop_t;

static int lfd;
static const char *db_path;
static const char SERVER_HDR[] = "Server: C\r\n";

/* The HTTP Date and the UTC "YYYY-MM-DD HH:MM:SS" timestamp, once per second. */
static void clock_tick(loop_t *l) {
  time_t t = time(NULL);
  if (t != l->date_at) {
    struct tm g; gmtime_r(&t, &g);
    strftime(l->date, sizeof l->date, "%a, %d %b %Y %H:%M:%S GMT", &g);
    strftime(l->stamp, sizeof l->stamp, "%Y-%m-%d %H:%M:%S", &g);
    l->date_at = t;
  }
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
  close(c->fd);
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
  free(c->out.p);
  c->out.p = NULL; c->out.len = c->out.cap = c->out_off = 0;
  if (c->want_write) { c->want_write = 0; poll_write(l, c, 0); }
}

/* ---- responses ------------------------------------------------------------ */
static void respond(loop_t *l, int status, const buf_t *body) {
  buf_t *o = l->dst;
  switch (status) {
    case 200: PUT(o, "HTTP/1.1 200 OK\r\n"); break;
    case 201: PUT(o, "HTTP/1.1 201 Created\r\n"); break;
    case 204: PUT(o, "HTTP/1.1 204 No Content\r\n"); break;
    case 400: PUT(o, "HTTP/1.1 400 Bad Request\r\n"); break;
    case 404: PUT(o, "HTTP/1.1 404 Not Found\r\n"); break;
    case 413: PUT(o, "HTTP/1.1 413 Content Too Large\r\n"); break;
    case 422: PUT(o, "HTTP/1.1 422 Unprocessable Content\r\n"); break;
    default: PUT(o, "HTTP/1.1 500 Internal Server Error\r\n"); break;
  }
  clock_tick(l);
  PUT(o, SERVER_HDR);
  PUT(o, "Date: "); put(o, l->date, 29); PUT(o, "\r\n");
  if (!body) { PUT(o, "\r\n"); return; } /* 204: no body, no Content-Length */
  PUT(o, "Content-Type: application/json; charset=utf-8\r\nContent-Length: ");
  put_int(o, (long long)body->len); PUT(o, "\r\n\r\n");
  put(o, body->p, body->len);
}

static void simple(loop_t *l, int status, const char *json) {
  l->body.len = 0; put(&l->body, json, strlen(json));
  respond(l, status, &l->body);
}
static void not_found(loop_t *l) { simple(l, 404, "{\"error\":\"not found\"}"); }
static void db_error(loop_t *l) {
  fprintf(stderr, "crud-c: sqlite: %s\n", sqlite3_errmsg(l->db));
  simple(l, 500, "{\"error\":\"database error\"}");
}

/* Columns 0..7 of the index/show statements: id, title, body, author_id,
 * published, created_at, updated_at, author name. */
static void put_row(buf_t *b, sqlite3_stmt *s) {
  long long aid = sqlite3_column_int64(s, 3);
  PUT(b, "{\"id\":"); put_int(b, sqlite3_column_int64(s, 0));
  PUT(b, ",\"title\":"); put_json_str(b, sqlite3_column_text(s, 1), (size_t)sqlite3_column_bytes(s, 1));
  PUT(b, ",\"body\":");
  if (sqlite3_column_type(s, 2) == SQLITE_NULL) PUT(b, "null");
  else put_json_str(b, sqlite3_column_text(s, 2), (size_t)sqlite3_column_bytes(s, 2));
  PUT(b, ",\"author_id\":"); put_int(b, aid);
  if (sqlite3_column_int(s, 4)) PUT(b, ",\"published\":true"); else PUT(b, ",\"published\":false");
  PUT(b, ",\"created_at\":"); put_json_str(b, sqlite3_column_text(s, 5), (size_t)sqlite3_column_bytes(s, 5));
  PUT(b, ",\"updated_at\":"); put_json_str(b, sqlite3_column_text(s, 6), (size_t)sqlite3_column_bytes(s, 6));
  PUT(b, ",\"author\":{\"id\":"); put_int(b, aid);
  PUT(b, ",\"name\":"); put_json_str(b, sqlite3_column_text(s, 7), (size_t)sqlite3_column_bytes(s, 7));
  PUT(b, "}}");
}

/* The same shape from values in hand (after a create or update). */
static void put_art(loop_t *l, buf_t *b, long long id, const art_t *a, const char *created, size_t clen, const char *updated) {
  PUT(b, "{\"id\":"); put_int(b, id);
  PUT(b, ",\"title\":"); put_json_str(b, (const unsigned char *)a->title.p, a->title.len);
  PUT(b, ",\"body\":");
  if (a->body_null) PUT(b, "null"); else put_json_str(b, (const unsigned char *)a->body.p, a->body.len);
  PUT(b, ",\"author_id\":"); put_int(b, a->author_id);
  if (a->published) PUT(b, ",\"published\":true"); else PUT(b, ",\"published\":false");
  PUT(b, ",\"created_at\":"); put_json_str(b, (const unsigned char *)created, clen);
  PUT(b, ",\"updated_at\":"); put_json_str(b, (const unsigned char *)updated, strlen(updated));
  PUT(b, ",\"author\":{\"id\":"); put_int(b, a->author_id);
  PUT(b, ",\"name\":"); put_json_str(b, (const unsigned char *)l->author_name.p, l->author_name.len);
  PUT(b, "}}");
}

/* ---- JSON request parsing --------------------------------------------------- */
typedef struct { const char *p, *e; } js_t;

static void ws(js_t *j) { while (j->p < j->e && (*j->p == ' ' || *j->p == '\t' || *j->p == '\n' || *j->p == '\r')) j->p++; }

static int hex4(const char *p, unsigned *out) {
  unsigned v = 0;
  for (int i = 0; i < 4; i++) {
    char c = p[i]; v <<= 4;
    if (c >= '0' && c <= '9') v |= (unsigned)(c - '0');
    else if (c >= 'a' && c <= 'f') v |= (unsigned)(c - 'a' + 10);
    else if (c >= 'A' && c <= 'F') v |= (unsigned)(c - 'A' + 10);
    else return 0;
  }
  *out = v;
  return 1;
}

static void put_utf8(buf_t *b, unsigned cp) {
  char t[4]; size_t n;
  if (cp < 0x80) { t[0] = (char)cp; n = 1; }
  else if (cp < 0x800) { t[0] = (char)(0xC0 | (cp >> 6)); t[1] = (char)(0x80 | (cp & 0x3F)); n = 2; }
  else if (cp < 0x10000) { t[0] = (char)(0xE0 | (cp >> 12)); t[1] = (char)(0x80 | ((cp >> 6) & 0x3F)); t[2] = (char)(0x80 | (cp & 0x3F)); n = 3; }
  else { t[0] = (char)(0xF0 | (cp >> 18)); t[1] = (char)(0x80 | ((cp >> 12) & 0x3F)); t[2] = (char)(0x80 | ((cp >> 6) & 0x3F)); t[3] = (char)(0x80 | (cp & 0x3F)); n = 4; }
  put(b, t, n);
}

/* A string at j->p (on the opening quote), unescaped into out (if not NULL). */
static int js_string(js_t *j, buf_t *out) {
  if (j->p >= j->e || *j->p != '"') return 0;
  j->p++;
  const char *run = j->p;
  while (j->p < j->e) {
    unsigned char c = (unsigned char)*j->p;
    if (c == '"') {
      if (out) put(out, run, (size_t)(j->p - run));
      j->p++;
      return 1;
    }
    if (c < 0x20) return 0;
    if (c != '\\') { j->p++; continue; }
    if (out) put(out, run, (size_t)(j->p - run));
    if (j->e - j->p < 2) return 0;
    char k = j->p[1];
    j->p += 2;
    char r = 0;
    switch (k) {
      case '"': r = '"'; break;
      case '\\': r = '\\'; break;
      case '/': r = '/'; break;
      case 'b': r = '\b'; break;
      case 'f': r = '\f'; break;
      case 'n': r = '\n'; break;
      case 'r': r = '\r'; break;
      case 't': r = '\t'; break;
      case 'u': {
        unsigned cp, lo;
        if (j->e - j->p < 4 || !hex4(j->p, &cp)) return 0;
        j->p += 4;
        if (cp >= 0xD800 && cp <= 0xDBFF) {
          if (j->e - j->p < 6 || j->p[0] != '\\' || j->p[1] != 'u' || !hex4(j->p + 2, &lo) || lo < 0xDC00 || lo > 0xDFFF) return 0;
          j->p += 6;
          cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
        } else if (cp >= 0xDC00 && cp <= 0xDFFF) return 0;
        if (out) put_utf8(out, cp);
        break;
      }
      default: return 0;
    }
    if (r && out) putc1(out, r);
    run = j->p;
  }
  return 0;
}

/* A number; *is_int and *val set when it is a plain integer. */
static int js_number(js_t *j, int *is_int, long long *val) {
  const char *s = j->p;
  if (j->p < j->e && *j->p == '-') j->p++;
  if (j->p >= j->e || *j->p < '0' || *j->p > '9') return 0;
  if (*j->p == '0') j->p++; else while (j->p < j->e && *j->p >= '0' && *j->p <= '9') j->p++;
  int frac = 0;
  if (j->p < j->e && *j->p == '.') {
    frac = 1; j->p++;
    if (j->p >= j->e || *j->p < '0' || *j->p > '9') return 0;
    while (j->p < j->e && *j->p >= '0' && *j->p <= '9') j->p++;
  }
  if (j->p < j->e && (*j->p == 'e' || *j->p == 'E')) {
    frac = 1; j->p++;
    if (j->p < j->e && (*j->p == '+' || *j->p == '-')) j->p++;
    if (j->p >= j->e || *j->p < '0' || *j->p > '9') return 0;
    while (j->p < j->e && *j->p >= '0' && *j->p <= '9') j->p++;
  }
  *is_int = !frac && j->p - s <= 18;
  if (*is_int) {
    long long v = 0; const char *q = s; int neg = *q == '-'; if (neg) q++;
    while (q < j->p) v = v * 10 + (*q++ - '0');
    *val = neg ? -v : v;
  }
  return 1;
}

static int js_lit(js_t *j, const char *lit, size_t n) {
  if ((size_t)(j->e - j->p) < n || memcmp(j->p, lit, n) != 0) return 0;
  j->p += n;
  return 1;
}

static int js_skip(js_t *j, int depth);

static int js_skip_container(js_t *j, int depth, char close, int obj) {
  j->p++;
  ws(j);
  if (j->p < j->e && *j->p == close) { j->p++; return 1; }
  for (;;) {
    if (obj) {
      ws(j);
      if (!js_string(j, NULL)) return 0;
      ws(j);
      if (j->p >= j->e || *j->p != ':') return 0;
      j->p++;
    }
    ws(j);
    if (!js_skip(j, depth + 1)) return 0;
    ws(j);
    if (j->p >= j->e) return 0;
    if (*j->p == ',') { j->p++; continue; }
    if (*j->p == close) { j->p++; return 1; }
    return 0;
  }
}

/* Any value, validated and discarded. */
static int js_skip(js_t *j, int depth) {
  if (depth > 64 || j->p >= j->e) return 0;
  int is_int; long long v;
  switch (*j->p) {
    case '"': return js_string(j, NULL);
    case '{': return js_skip_container(j, depth, '}', 1);
    case '[': return js_skip_container(j, depth, ']', 0);
    case 't': return js_lit(j, "true", 4);
    case 'f': return js_lit(j, "false", 5);
    case 'n': return js_lit(j, "null", 4);
    default: return js_number(j, &is_int, &v);
  }
}

/* Integer from a string value ("42"), as Rails casts params. */
static int str_int(const buf_t *b, long long *v) {
  if (b->len == 0 || b->len > 18) return 0;
  long long x = 0;
  for (size_t i = 0; i < b->len; i++) { if (b->p[i] < '0' || b->p[i] > '9') return 0; x = x * 10 + (b->p[i] - '0'); }
  *v = x;
  return 1;
}

/* The "article" object's members. */
static int js_article(js_t *j, art_t *a) {
  buf_t *key = &a->key, *tmp = &a->tmp;
  if (j->p >= j->e || *j->p != '{') return 0;
  j->p++;
  ws(j);
  if (j->p < j->e && *j->p == '}') { j->p++; return 1; }
  for (;;) {
    ws(j);
    key->len = 0;
    if (!js_string(j, key)) return 0;
    ws(j);
    if (j->p >= j->e || *j->p != ':') return 0;
    j->p++;
    ws(j);
    if (j->p >= j->e) return 0;
#define KEY(s) (key->len == sizeof(s) - 1 && memcmp(key->p, s, sizeof(s) - 1) == 0)
    if (KEY("title") || KEY("body")) {
      int t = KEY("title");
      buf_t *dst = t ? &a->title : &a->body;
      int null = 0;
      dst->len = 0;
      if (*j->p == 'n') { if (!js_lit(j, "null", 4)) return 0; null = 1; }
      else if (*j->p == '"') { if (!js_string(j, dst)) return 0; }
      else { if (!js_skip(j, 1)) return 0; goto next; } /* not a string: ignored */
      if (t) { a->has_title = 1; a->title_null = null; } else { a->has_body = 1; a->body_null = null; }
    } else if (KEY("author_id")) {
      a->has_author = 1; a->author_null = 0; a->author_ok = 0;
      if (*j->p == 'n') { if (!js_lit(j, "null", 4)) return 0; a->author_null = 1; }
      else if (*j->p == '"') { tmp->len = 0; if (!js_string(j, tmp)) return 0; a->author_ok = str_int(tmp, &a->author_id); }
      else if (*j->p == '-' || (*j->p >= '0' && *j->p <= '9')) {
        int is_int; long long v;
        if (!js_number(j, &is_int, &v)) return 0;
        if (is_int) { a->author_ok = 1; a->author_id = v; }
      } else if (!js_skip(j, 1)) return 0;
    } else if (KEY("published")) {
      if (js_lit(j, "true", 4)) { a->has_published = 1; a->published = 1; }
      else if (js_lit(j, "false", 5)) { a->has_published = 1; a->published = 0; }
      else if (!js_skip(j, 1)) return 0;
    } else if (!js_skip(j, 1)) return 0;
#undef KEY
  next:
    ws(j);
    if (j->p >= j->e) return 0;
    if (*j->p == ',') { j->p++; continue; }
    if (*j->p == '}') { j->p++; return 1; }
    return 0;
  }
}

/* {"article":{...}} -> a. Returns 0 on malformed JSON or no article object. */
static int parse_body(const char *p, size_t n, art_t *a) {
  buf_t *key = &a->key;
  a->has_title = a->has_body = a->has_author = a->has_published = 0;
  a->title_null = a->body_null = a->author_null = 0;
  a->author_ok = 0;
  int found = 0;
  js_t j = { p, p + n };
  ws(&j);
  if (j.p >= j.e || *j.p != '{') return 0;
  j.p++;
  ws(&j);
  if (j.p < j.e && *j.p == '}') { j.p++; goto end; }
  for (;;) {
    ws(&j);
    key->len = 0;
    if (!js_string(&j, key)) return 0;
    ws(&j);
    if (j.p >= j.e || *j.p != ':') return 0;
    j.p++;
    ws(&j);
    if (key->len == 7 && memcmp(key->p, "article", 7) == 0 && j.p < j.e && *j.p == '{') {
      if (!js_article(&j, a)) return 0;
      found = 1;
    } else if (!js_skip(&j, 1)) return 0;
    ws(&j);
    if (j.p >= j.e) return 0;
    if (*j.p == ',') { j.p++; continue; }
    if (*j.p == '}') { j.p++; break; }
    return 0;
  }
end:
  ws(&j);
  return found && j.p == j.e;
}

/* ---- validation (SPEC.md) --------------------------------------------------- */
/* Looks the author up; leaves the name in l->author_name. */
static int load_author(loop_t *l, long long id) {
  sqlite3_stmt *s = l->author;
  sqlite3_bind_int64(s, 1, id);
  int ok = sqlite3_step(s) == SQLITE_ROW;
  if (ok) { l->author_name.len = 0; put(&l->author_name, sqlite3_column_text(s, 0), (size_t)sqlite3_column_bytes(s, 0)); }
  sqlite3_reset(s);
  return ok;
}

static size_t codepoints(const buf_t *b) {
  size_t n = 0;
  for (size_t i = 0; i < b->len; i++) n += ((unsigned char)b->p[i] & 0xC0) != 0x80;
  return n;
}

static int blank(const art_t *a) {
  if (a->title_null) return 1;
  for (size_t i = 0; i < a->title.len; i++) {
    char c = a->title.p[i];
    if (c != ' ' && c != '\t' && c != '\n' && c != '\r' && c != '\f' && c != '\v') return 0;
  }
  return 1;
}

/* Writes a 422 and returns 0 if a (the resulting record) is invalid. */
static int validate(loop_t *l, const art_t *a) {
  int author_bad = a->author_null || !a->author_ok || !load_author(l, a->author_id);
  const char *title_err = blank(a) ? "can't be blank"
                        : codepoints(&a->title) > 200 ? "is too long (maximum is 200 characters)" : NULL;
  if (!author_bad && !title_err) return 1;
  buf_t *b = &l->body; b->len = 0;
  PUT(b, "{\"errors\":{");
  if (author_bad) PUT(b, "\"author\":[\"must exist\"]");
  if (title_err) {
    if (author_bad) PUT(b, ",");
    PUT(b, "\"title\":[\""); put(b, title_err, strlen(title_err)); PUT(b, "\"]");
  }
  PUT(b, "}}");
  respond(l, 422, b);
  return 0;
}

/* ---- endpoints ------------------------------------------------------------ */
static void index_page(loop_t *l, long long page) {
  if (page < 1) page = 1;
  sqlite3_stmt *s = l->index;
  sqlite3_bind_int64(s, 1, (page - 1) * 20);
  buf_t *b = &l->body; b->len = 0;
  PUT(b, "[");
  int first = 1, rc;
  while ((rc = sqlite3_step(s)) == SQLITE_ROW) {
    if (!first) PUT(b, ",");
    first = 0;
    put_row(b, s);
  }
  sqlite3_reset(s);
  if (rc != SQLITE_DONE) { db_error(l); return; }
  PUT(b, "]");
  respond(l, 200, b);
}

static void show(loop_t *l, long long id) {
  sqlite3_stmt *s = l->show;
  sqlite3_bind_int64(s, 1, id);
  int rc = sqlite3_step(s);
  if (rc == SQLITE_ROW) {
    buf_t *b = &l->body; b->len = 0;
    put_row(b, s);
    sqlite3_reset(s);
    respond(l, 200, b);
    return;
  }
  sqlite3_reset(s);
  if (rc == SQLITE_DONE) not_found(l); else db_error(l);
}

static void create(loop_t *l, const char *body, size_t n) {
  art_t *a = &l->art;
  a->title.len = a->body.len = 0;
  if (!parse_body(body, n, a)) { simple(l, 400, "{\"error\":\"bad request\"}"); return; }
  if (!a->has_title) a->title_null = 1;
  if (!a->has_body) a->body_null = 1;
  if (!a->has_author) a->author_null = 1;
  if (!a->has_published) a->published = 0;
  if (!validate(l, a)) return;
  clock_tick(l);
  sqlite3_stmt *s = l->insert;
  sqlite3_bind_text(s, 1, a->title.p, (int)a->title.len, SQLITE_STATIC);
  if (a->body_null) sqlite3_bind_null(s, 2); else sqlite3_bind_text(s, 2, a->body.p ? a->body.p : "", (int)a->body.len, SQLITE_STATIC);
  sqlite3_bind_int64(s, 3, a->author_id);
  sqlite3_bind_int(s, 4, a->published);
  sqlite3_bind_text(s, 5, l->stamp, 19, SQLITE_STATIC);
  sqlite3_bind_text(s, 6, l->stamp, 19, SQLITE_STATIC);
  int rc = sqlite3_step(s);
  sqlite3_reset(s);
  if (rc != SQLITE_DONE) { db_error(l); return; }
  long long id = sqlite3_last_insert_rowid(l->db);
  buf_t *b = &l->body; b->len = 0;
  put_art(l, b, id, a, l->stamp, 19, l->stamp);
  respond(l, 201, b);
}

static void update(loop_t *l, long long id, const char *body, size_t n) {
  art_t *a = &l->art;
  a->title.len = a->body.len = 0;
  if (!parse_body(body, n, a)) { simple(l, 400, "{\"error\":\"bad request\"}"); return; }
  /* The stored row, for the attributes the request does not change. */
  sqlite3_stmt *s = l->show;
  sqlite3_bind_int64(s, 1, id);
  int rc = sqlite3_step(s);
  if (rc != SQLITE_ROW) { sqlite3_reset(s); if (rc == SQLITE_DONE) not_found(l); else db_error(l); return; }
  if (!a->has_title) { a->title_null = 0; a->title.len = 0; put(&a->title, sqlite3_column_text(s, 1), (size_t)sqlite3_column_bytes(s, 1)); }
  if (!a->has_body) {
    a->body.len = 0;
    a->body_null = sqlite3_column_type(s, 2) == SQLITE_NULL;
    if (!a->body_null) put(&a->body, sqlite3_column_text(s, 2), (size_t)sqlite3_column_bytes(s, 2));
  }
  if (!a->has_author) { a->author_null = 0; a->author_ok = 1; a->author_id = sqlite3_column_int64(s, 3); }
  if (!a->has_published) a->published = sqlite3_column_int(s, 4);
  l->created_at.len = 0;
  put(&l->created_at, sqlite3_column_text(s, 5), (size_t)sqlite3_column_bytes(s, 5));
  sqlite3_reset(s);
  if (!validate(l, a)) return;
  clock_tick(l);
  s = l->update;
  sqlite3_bind_text(s, 1, a->title.p, (int)a->title.len, SQLITE_STATIC);
  if (a->body_null) sqlite3_bind_null(s, 2); else sqlite3_bind_text(s, 2, a->body.p ? a->body.p : "", (int)a->body.len, SQLITE_STATIC);
  sqlite3_bind_int64(s, 3, a->author_id);
  sqlite3_bind_int(s, 4, a->published);
  sqlite3_bind_text(s, 5, l->stamp, 19, SQLITE_STATIC);
  sqlite3_bind_int64(s, 6, id);
  rc = sqlite3_step(s);
  sqlite3_reset(s);
  if (rc != SQLITE_DONE) { db_error(l); return; }
  if (sqlite3_changes(l->db) == 0) { not_found(l); return; } /* deleted meanwhile */
  buf_t *b = &l->body; b->len = 0;
  put_art(l, b, id, a, l->created_at.p, l->created_at.len, l->stamp);
  respond(l, 200, b);
}

static void destroy(loop_t *l, long long id) {
  sqlite3_stmt *s = l->del;
  sqlite3_bind_int64(s, 1, id);
  int rc = sqlite3_step(s);
  sqlite3_reset(s);
  if (rc != SQLITE_DONE) { db_error(l); return; }
  if (sqlite3_changes(l->db) == 0) not_found(l); else respond(l, 204, NULL);
}

/* page=N from a query string (missing/non-numeric -> 1). */
static long long page_param(const char *q, size_t n) {
  size_t i = 0;
  while (i < n) {
    size_t e = i;
    while (e < n && q[e] != '&') e++;
    if (e - i > 5 && memcmp(q + i, "page=", 5) == 0) {
      long long v = 0; size_t k = i + 5;
      while (k < e && q[k] >= '0' && q[k] <= '9' && v < 100000000000LL) v = v * 10 + (q[k++] - '0');
      return v < 1 ? 1 : v;
    }
    i = e + 1;
  }
  return 1;
}

static void route(loop_t *l, const char *m, size_t mlen, const char *p, size_t n, const char *q, size_t qn,
                  const char *body, size_t blen) {
#define IS(s) (mlen == sizeof(s) - 1 && memcmp(m, s, sizeof(s) - 1) == 0)
  if (n < 9 || memcmp(p, "/articles", 9) != 0) { not_found(l); return; }
  if (n == 9) {
    if (IS("GET")) index_page(l, page_param(q, qn));
    else if (IS("POST")) create(l, body, blen);
    else not_found(l);
    return;
  }
  if (p[9] != '/' || n == 10 || n > 28) { not_found(l); return; }
  long long id = 0;
  for (size_t i = 10; i < n; i++) {
    if (p[i] < '0' || p[i] > '9') { not_found(l); return; }
    id = id * 10 + (p[i] - '0');
  }
  if (IS("GET")) show(l, id);
  else if (IS("PATCH") || IS("PUT")) update(l, id, body, blen);
  else if (IS("DELETE")) destroy(l, id);
  else not_found(l);
#undef IS
}

#define RBUF (64 * 1024)
#define MAX_BODY (1 << 20)

/* The Content-Length of a header block (0 if none, -1 if malformed). */
static long content_length(const char *h, const char *end) {
  const char *p = h;
  while (p < end) {
    const char *eol = memmem(p, (size_t)(end - p), "\r\n", 2);
    if (!eol) eol = end;
    if (eol - p > 15 && strncasecmp(p, "content-length:", 15) == 0) {
      const char *v = p + 15;
      while (v < eol && (*v == ' ' || *v == '\t')) v++;
      if (v == eol) return -1;
      long n = 0;
      while (v < eol && *v >= '0' && *v <= '9') { n = n * 10 + (*v++ - '0'); if (n > (1L << 30)) return -1; }
      while (v < eol && (*v == ' ' || *v == '\t')) v++;
      return v == eol ? n : -1;
    }
    if (eol - p > 18 && strncasecmp(p, "transfer-encoding:", 18) == 0) return -1;
    p = eol + 2;
  }
  return 0;
}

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
  int fatal = 0;
  for (;;) {
    char *start = data + off;
    char *end = memmem(start, len - off, "\r\n\r\n", 4);
    if (!end) break;
    char *eol = memmem(start, (size_t)(end - start + 2), "\r\n", 2);
    char *sp1 = memchr(start, ' ', (size_t)(eol - start));
    char *sp2 = sp1 ? memchr(sp1 + 1, ' ', (size_t)(eol - sp1 - 1)) : NULL;
    if (!sp2) { fatal = 1; break; }
    long cl = content_length(eol + 2, end + 2);
    if (cl < 0) { simple(l, 400, "{\"error\":\"bad request\"}"); fatal = 1; break; }
    if (cl > MAX_BODY) { simple(l, 413, "{\"error\":\"body too large\"}"); fatal = 1; break; }
    char *body = end + 4;
    if ((size_t)(data + len - body) < (size_t)cl) break; /* body not complete yet */
    char *path = sp1 + 1;
    char *q = memchr(path, '?', (size_t)(sp2 - path));
    route(l, start, (size_t)(sp1 - start), path, (size_t)((q ? q : sp2) - path),
          q ? q + 1 : NULL, q ? (size_t)(sp2 - q - 1) : 0, body, (size_t)cl);
    off = (size_t)(body - data) + (size_t)cl;
  }
  size_t rest = len - off;
  if (in_scratch) { if (rest) put(&c->in, data + off, rest); }
  else if (rest) { memmove(c->in.p, c->in.p + off, rest); c->in.len = rest; }
  else { free(c->in.p); c->in.p = NULL; c->in.len = c->in.cap = 0; }
  if (c->in.len > MAX_BODY + 65536) fatal = 1; /* header too large */
  if (!direct) { if (!c->want_write) flush(l, c); if (fatal) conn_close(l, c); return; }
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
  if (fatal) { conn_close(l, c); return; }
  if (done < l->wout.len) {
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

#define COLS "a.id, a.title, a.body, a.author_id, a.published, a.created_at, a.updated_at, u.name"
static const char INDEX_SQL[] = "SELECT " COLS " FROM articles a JOIN authors u ON u.id = a.author_id ORDER BY a.id DESC LIMIT 20 OFFSET ?";
static const char SHOW_SQL[] = "SELECT " COLS " FROM articles a JOIN authors u ON u.id = a.author_id WHERE a.id = ?";
static const char AUTHOR_SQL[] = "SELECT name FROM authors WHERE id = ?";
static const char INSERT_SQL[] = "INSERT INTO articles (title, body, author_id, published, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?)";
static const char UPDATE_SQL[] = "UPDATE articles SET title = ?, body = ?, author_id = ?, published = ?, updated_at = ? WHERE id = ?";
static const char DELETE_SQL[] = "DELETE FROM articles WHERE id = ?";

static void *loop_main(void *arg) {
  loop_t *l = arg;
  l->rbuf = malloc(RBUF);
  int ok = sqlite3_open_v2(db_path, &l->db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, NULL) == SQLITE_OK &&
           /* a writer waits for the lock (blocking this loop) instead of failing */
           sqlite3_busy_timeout(l->db, 5000) == SQLITE_OK &&
           sqlite3_exec(l->db, "PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA foreign_keys = ON",
                        NULL, NULL, NULL) == SQLITE_OK;
  const char *sql[] = { INDEX_SQL, SHOW_SQL, AUTHOR_SQL, INSERT_SQL, UPDATE_SQL, DELETE_SQL };
  sqlite3_stmt **st[] = { &l->index, &l->show, &l->author, &l->insert, &l->update, &l->del };
  for (int i = 0; ok && i < 6; i++)
    ok = sqlite3_prepare_v3(l->db, sql[i], -1, SQLITE_PREPARE_PERSISTENT, st[i], NULL) == SQLITE_OK;
  if (!ok) { fprintf(stderr, "sqlite %s: %s\n", db_path, sqlite3_errmsg(l->db)); exit(1); }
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
  db_path = getenv("CRUD_DB") ? getenv("CRUD_DB") : "bench/crud/crud.sqlite3";
  int port = getenv("PORT") ? atoi(getenv("PORT")) : 8701;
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
