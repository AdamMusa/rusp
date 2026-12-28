/* Windows: no epoll. The calls Rusp's event loop makes (rusp_poller,
   rusp_watch, rusp_wait in lib/rusp/server/native.rb) over poll(), which
   Spinel's Windows layer answers for its socket descriptors with WSAPoll.
   Level-triggered, as the loop uses epoll; EPOLLEXCLUSIVE is accepted and
   means nothing (one process: no herd to keep apart). As epoll forgets a
   descriptor once it is closed, a set drops one that poll() reports
   invalid (POLLNVAL), and an add of a number it still holds (closed and
   handed out again) replaces it. Each wait walks
   every watched descriptor: right for development and a small site
   (docs/windows.md: wepoll, for thousands of connections).

   Only a Windows build reaches this file: `rusp build` there puts
   lib/rusp/win32 first on the include path. */
#ifndef RUSP_WIN32_SYS_EPOLL_H
#define RUSP_WIN32_SYS_EPOLL_H
#include <poll.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <time.h>

#define EPOLLIN        0x001u
#define EPOLLPRI       0x002u
#define EPOLLOUT       0x004u
#define EPOLLERR       0x008u
#define EPOLLHUP       0x010u
#define EPOLLRDHUP     0x2000u
#define EPOLLEXCLUSIVE (1u << 28)
#define EPOLLONESHOT   (1u << 30)
#define EPOLL_CLOEXEC  0x80000
#define EPOLL_CTL_ADD  1
#define EPOLL_CTL_DEL  2
#define EPOLL_CTL_MOD  3

typedef union epoll_data { void *ptr; int fd; uint32_t u32; uint64_t u64; } epoll_data_t;
struct epoll_event { uint32_t events; epoll_data_t data; };

/* An epoll set: the pollfds poll() takes, each one's data, and where the
   next wait starts reporting (so a full batch does not starve the rest). */
typedef struct { struct pollfd *pfd; epoll_data_t *data; int n, cap, next; } rusp_ep_set;
#define RUSP_EP_MAX 4096
static rusp_ep_set *rusp_ep_sets[RUSP_EP_MAX];
#ifndef RUSP_EP_NULL_DEVICE
#define RUSP_EP_NULL_DEVICE "NUL"
#endif

static inline rusp_ep_set *rusp_ep_get(int epfd) {
  if (epfd < 0 || epfd >= RUSP_EP_MAX || !rusp_ep_sets[epfd]) { errno = EBADF; return NULL; }
  return rusp_ep_sets[epfd];
}

/* The set's descriptor is a real one (the null device's), so a close()
   of it is a close like any other and its number is not handed out to a
   socket while the set lives; a later set given the same number starts
   empty. */
static inline int epoll_create1(int flags) {
  (void)flags;
  int fd = open(RUSP_EP_NULL_DEVICE, O_RDONLY);
  if (fd < 0) return -1;
  if (fd >= RUSP_EP_MAX) { close(fd); errno = EMFILE; return -1; }
  rusp_ep_set *s = rusp_ep_sets[fd];
  if (!s) {
    s = (rusp_ep_set *)calloc(1, sizeof *s);
    if (!s) { close(fd); errno = ENOMEM; return -1; }
    rusp_ep_sets[fd] = s;
  }
  s->n = 0; s->next = 0;
  return fd;
}

static inline short rusp_ep_poll_events(uint32_t ev) {
  short p = 0;
  if (ev & (EPOLLIN | EPOLLRDHUP | EPOLLPRI)) p |= POLLIN;
  if (ev & EPOLLOUT) p |= POLLOUT;
  return p;
}

static inline int epoll_ctl(int epfd, int op, int fd, struct epoll_event *ev) {
  rusp_ep_set *s = rusp_ep_get(epfd);
  if (!s) return -1;
  int i = 0;
  while (i < s->n && s->pfd[i].fd != fd) i++;
  if (op == EPOLL_CTL_ADD && i < s->n) op = EPOLL_CTL_MOD; /* the number of a closed descriptor, handed out again */
  if (op == EPOLL_CTL_ADD) {
    if (s->n == s->cap) {
      int cap = s->cap ? s->cap * 2 : 64;
      struct pollfd *p = (struct pollfd *)realloc(s->pfd, sizeof *p * (size_t)cap);
      if (!p) { errno = ENOMEM; return -1; }
      s->pfd = p;
      epoll_data_t *d = (epoll_data_t *)realloc(s->data, sizeof *d * (size_t)cap);
      if (!d) { errno = ENOMEM; return -1; }
      s->data = d;
      s->cap = cap;
    }
    s->pfd[s->n].fd = fd; s->pfd[s->n].events = rusp_ep_poll_events(ev->events); s->pfd[s->n].revents = 0;
    s->data[s->n] = ev->data;
    s->n++;
    return 0;
  }
  if (i == s->n) { errno = ENOENT; return -1; }
  if (op == EPOLL_CTL_MOD) {
    s->pfd[i].events = rusp_ep_poll_events(ev->events);
    s->data[i] = ev->data;
    return 0;
  }
  if (op == EPOLL_CTL_DEL) {
    s->n--;
    s->pfd[i] = s->pfd[s->n];
    s->data[i] = s->data[s->n];
    return 0;
  }
  errno = EINVAL;
  return -1;
}

static inline int epoll_wait(int epfd, struct epoll_event *out, int max, int timeout_ms) {
  rusp_ep_set *s = rusp_ep_get(epfd);
  if (!s) return -1;
  if (max <= 0) { errno = EINVAL; return -1; }
  if (s->n == 0) {
    if (timeout_ms > 0) {
      struct timespec ts = { timeout_ms / 1000, (long)(timeout_ms % 1000) * 1000000L };
      nanosleep(&ts, NULL);
    }
    return 0;
  }
  int r = poll(s->pfd, (nfds_t)s->n, timeout_ms);
  if (r <= 0) return r;
  /* closed descriptors leave the set (epoll forgets them at their close) */
  for (int i = s->n - 1; i >= 0; i--) {
    if (!(s->pfd[i].revents & POLLNVAL)) continue;
    s->n--;
    s->pfd[i] = s->pfd[s->n];
    s->data[i] = s->data[s->n];
  }
  if (s->n == 0) return 0;
  int got = 0, n = s->n, start = s->next % n;
  for (int k = 0; k < n && got < max; k++) {
    int i = (start + k) % n;
    short re = s->pfd[i].revents;
    if (!re) continue;
    uint32_t e = 0;
    if (re & POLLIN) e |= EPOLLIN;
    if (re & POLLOUT) e |= EPOLLOUT;
    if (re & POLLHUP) e |= EPOLLHUP | EPOLLIN;
    if (re & (POLLERR | POLLNVAL)) e |= EPOLLERR;
    out[got].events = e;
    out[got].data = s->data[i];
    got++;
    s->next = i + 1;
  }
  return got;
}
#endif
