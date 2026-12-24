/* Hand-written C baseline: one kqueue event loop per core, all sharing one
 * listening socket, HTTP/1.1 keep-alive + pipelining. No framework: the
 * "raw C" ceiling.
 *
 * The listener is shared (bound once, registered in every loop's kqueue)
 * and each wake-up accepts a single connection, so connections spread over
 * the loops. Per-thread SO_REUSEPORT listeners do NOT balance on macOS:
 * the kernel hands every connection to one socket, which left this server
 * running on a single core. */
#include <sys/event.h>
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
#include <time.h>

/* Same headers as the other servers send: Server, Date, Content-Type, Content-Length. */
static __thread char date_hdr[64]; static __thread time_t date_at;
static const char *date_now(void) {
  time_t t = time(NULL);
  if (t != date_at) { struct tm g; gmtime_r(&t, &g); strftime(date_hdr, sizeof date_hdr, "%a, %d %b %Y %H:%M:%S GMT", &g); date_at = t; }
  return date_hdr;
}

#define BUF 65536
typedef struct { int fd; size_t len; char in[BUF]; } conn_t;

static int listener(int port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
  setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
  struct sockaddr_in a = {0};
  a.sin_family = AF_INET; a.sin_port = htons(port); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  if (bind(fd, (void *)&a, sizeof a) < 0) { perror("bind"); exit(1); }
  listen(fd, 4096); fcntl(fd, F_SETFL, O_NONBLOCK);
  return fd;
}

static size_t respond(const char *path, size_t plen, char *out) {
  if (plen == 1 && path[0] == '/')
    return (size_t)sprintf(out, "HTTP/1.1 200 OK\r\nServer: C\r\nDate: %s\r\nContent-Type: text/plain\r\nContent-Length: 13\r\n\r\nHello, World!", date_now());
  if (plen == 5 && !memcmp(path, "/json", 5))
    return (size_t)sprintf(out, "HTTP/1.1 200 OK\r\nServer: C\r\nDate: %s\r\nContent-Type: application/json\r\nContent-Length: 27\r\n\r\n{\"message\":\"Hello, World!\"}", date_now());
  if (plen > 7 && !memcmp(path, "/users/", 7)) {
    char body[256]; int il = (int)(plen - 7);
    int bl = snprintf(body, sizeof body, "{\"id\":\"%.*s\",\"name\":\"User %.*s\"}", il, path + 7, il, path + 7);
    return (size_t)sprintf(out, "HTTP/1.1 200 OK\r\nServer: C\r\nDate: %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s", date_now(), bl, body);
  }
  return (size_t)sprintf(out, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n");
}

/* PORTS=a-b (bench/scale_run.rb): one shared listener per port. */
static int lfds[64], nlfds;

static void *loop(void *arg) {
  (void)arg;
  int kq = kqueue();
  struct kevent ev;
  for (int k = 0; k < nlfds; k++) { EV_SET(&ev, lfds[k], EVFILT_READ, EV_ADD, 0, 0, NULL); kevent(kq, &ev, 1, NULL, 0, NULL); }
  struct kevent evs[256]; char *out = malloc(BUF * 4);
  for (;;) {
    int n = kevent(kq, NULL, 0, evs, 256, NULL);
    for (int i = 0; i < n; i++) {
      if (evs[i].udata == NULL) { /* a listener */
        int lfd = (int)evs[i].ident, c;
        if ((c = accept(lfd, NULL, NULL)) >= 0) { /* one per wake-up: lets the other loops take the next */
          int one = 1; setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
          fcntl(c, F_SETFL, O_NONBLOCK);
          conn_t *cn = malloc(sizeof *cn); cn->fd = c; cn->len = 0;
          EV_SET(&ev, c, EVFILT_READ, EV_ADD, 0, 0, cn); kevent(kq, &ev, 1, NULL, 0, NULL);
        }
        continue;
      }
      conn_t *cn = evs[i].udata;
      ssize_t r = read(cn->fd, cn->in + cn->len, BUF - cn->len);
      if (r <= 0) { if (r < 0 && errno == EAGAIN) continue; close(cn->fd); free(cn); continue; }
      cn->len += (size_t)r;
      size_t off = 0, olen = 0;
      for (;;) {
        char *end = memmem(cn->in + off, cn->len - off, "\r\n\r\n", 4);
        if (!end) break;
        char *p = memchr(cn->in + off, ' ', (size_t)(end - (cn->in + off)));
        char *q = p ? memchr(p + 1, ' ', (size_t)(end - p - 1)) : NULL;
        if (!q) { close(cn->fd); free(cn); goto next; }
        olen += respond(p + 1, (size_t)(q - p - 1), out + olen);
        off = (size_t)(end - cn->in) + 4;
      }
      if (olen) write(cn->fd, out, olen);
      memmove(cn->in, cn->in + off, cn->len - off); cn->len -= off;
    next:;
    }
  }
  return NULL;
}

int main(void) {
  int lo = 3001, hi = 3001;
  if (getenv("PORTS") && sscanf(getenv("PORTS"), "%d-%d", &lo, &hi) < 2) hi = lo;
  for (int p = lo; p <= hi && nlfds < 64; p++) lfds[nlfds++] = listener(p);
  long n = sysconf(_SC_NPROCESSORS_ONLN);
  if (n > 64) n = 64;
  pthread_t t[64];
  for (long i = 0; i < n; i++) pthread_create(&t[i], NULL, loop, NULL);
  for (long i = 0; i < n; i++) pthread_join(t[i], NULL);
}
