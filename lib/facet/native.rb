# Facet::Native -- the only place Facet touches the OS.
#
# Spinel compiles Ruby straight to C, and its FFI lets Ruby call C with no
# extension layer: each `ffi_func` below becomes a direct C call in the
# generated program. The `ffi_source` block is syscall glue only -- socket
# setup and a portable readiness API over kqueue (macOS/BSD) and epoll
# (Linux), the same job Go's runtime netpoller does. Every decision (HTTP
# parsing, routing, buffering, timeouts, supervision) is made in Ruby.
module Facet
  module Native
    ffi_source <<~C
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <netinet/in.h>
      #include <netinet/tcp.h>
      #include <arpa/inet.h>
      #include <unistd.h>
      #include <fcntl.h>
      #include <errno.h>
      #include <stdint.h>
      #include <string.h>
      #include <time.h>
      #if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
      #define FACET_KQUEUE 1
      #include <sys/event.h>
      #else
      #include <sys/epoll.h>
      #endif

      /* Listening socket: non-blocking, SO_REUSEADDR, optional SO_REUSEPORT.
         Negative return codes name the failing step. */
      long facet_listen(const char *host, long port, long backlog) {
        int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
        if (fd < 0) return -1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        struct sockaddr_in a; memset(&a, 0, sizeof a);
        a.sin_family = AF_INET; a.sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, host, &a.sin_addr) != 1) { close(fd); return -2; }
        if (bind(fd, (struct sockaddr *)&a, sizeof a) < 0) { close(fd); return -3; }
        if (listen(fd, (int)backlog) < 0) { close(fd); return -4; }
        fcntl(fd, F_SETFL, O_NONBLOCK);
        return fd;
      }

      long facet_poller(void) {
      #ifdef FACET_KQUEUE
        return kqueue();
      #else
        return epoll_create1(EPOLL_CLOEXEC);
      #endif
      }

      /* mode: 0 watch reads, 1 also watch writes, 2 stop watching writes,
               3 watch a shared listener, 4 forget the fd entirely. */
      long facet_watch(long pfd, long fd, long mode) {
      #ifdef FACET_KQUEUE
        struct kevent ev;
        switch (mode) {
          case 0: case 3: EV_SET(&ev, fd, EVFILT_READ, EV_ADD, 0, 0, NULL); break;
          case 1: EV_SET(&ev, fd, EVFILT_WRITE, EV_ADD, 0, 0, NULL); break;
          case 2: EV_SET(&ev, fd, EVFILT_WRITE, EV_DELETE, 0, 0, NULL); break;
          default: EV_SET(&ev, fd, EVFILT_READ, EV_DELETE, 0, 0, NULL); break;
        }
        return kevent((int)pfd, &ev, 1, NULL, 0, NULL);
      #else
        struct epoll_event ev; memset(&ev, 0, sizeof ev); ev.data.fd = (int)fd;
        switch (mode) {
          case 0: ev.events = EPOLLIN | EPOLLRDHUP; return epoll_ctl((int)pfd, EPOLL_CTL_ADD, (int)fd, &ev);
          case 1: ev.events = EPOLLIN | EPOLLOUT | EPOLLRDHUP; return epoll_ctl((int)pfd, EPOLL_CTL_MOD, (int)fd, &ev);
          case 2: ev.events = EPOLLIN | EPOLLRDHUP; return epoll_ctl((int)pfd, EPOLL_CTL_MOD, (int)fd, &ev);
          case 3:
            ev.events = EPOLLIN;
      #ifdef EPOLLEXCLUSIVE
            ev.events |= EPOLLEXCLUSIVE;  /* no thundering herd across loops */
      #endif
            return epoll_ctl((int)pfd, EPOLL_CTL_ADD, (int)fd, &ev);
          default: return epoll_ctl((int)pfd, EPOLL_CTL_DEL, (int)fd, &ev);
        }
      #endif
      }

      /* Waits for readiness and writes (fd, kind) int32 pairs into `out`.
         kind bits: 1 readable, 2 writable, 4 hangup/error. */
      long facet_wait(long pfd, void *out, long max, long timeout_ms) {
        int32_t *o = out; int n;
        if (max > 1024) max = 1024;
      #ifdef FACET_KQUEUE
        struct kevent evs[1024];
        struct timespec ts = { timeout_ms / 1000, (timeout_ms % 1000) * 1000000 };
        n = kevent((int)pfd, NULL, 0, evs, (int)max, timeout_ms < 0 ? NULL : &ts);
        for (int i = 0; i < n; i++) {
          int k = evs[i].filter == EVFILT_WRITE ? 2 : 1;
          if (evs[i].flags & EV_ERROR) k |= 4;
          o[2 * i] = (int32_t)evs[i].ident; o[2 * i + 1] = k;
        }
      #else
        struct epoll_event evs[1024];
        n = epoll_wait((int)pfd, evs, (int)max, (int)timeout_ms);
        for (int i = 0; i < n; i++) {
          int k = 0; uint32_t e = evs[i].events;
          if (e & (EPOLLIN | EPOLLRDHUP)) k |= 1;
          if (e & EPOLLOUT) k |= 2;
          if (e & (EPOLLERR | EPOLLHUP)) k |= 5;
          o[2 * i] = evs[i].data.fd; o[2 * i + 1] = k;
        }
      #endif
        return n < 0 ? 0 : n;
      }

      long facet_accept(long lfd) {
        int c = accept((int)lfd, NULL, NULL);
        if (c < 0) return (errno == EAGAIN || errno == EWOULDBLOCK || errno == ECONNABORTED || errno == EINTR) ? -1 : -2;
        int one = 1;
        setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      #ifdef SO_NOSIGPIPE
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      #endif
        fcntl(c, F_SETFL, O_NONBLOCK);
        fcntl(c, F_SETFD, FD_CLOEXEC);
        return c;
      }

      /* > 0 bytes read, 0 peer closed, -1 try again later, -2 error. */
      long facet_read(long fd, void *buf, long cap) {
        ssize_t r = read((int)fd, buf, (size_t)cap);
        if (r >= 0) return (long)r;
        return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
      }

      /* >= 0 bytes written from offset `off`, -1 try again later, -2 error. */
      long facet_write(long fd, const char *s, long off, long len) {
      #ifdef MSG_NOSIGNAL
        ssize_t w = send((int)fd, s + off, (size_t)len, MSG_NOSIGNAL);
      #else
        ssize_t w = write((int)fd, s + off, (size_t)len);
      #endif
        if (w >= 0) return (long)w;
        return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
      }

      long facet_close(long fd) { return close((int)fd); }

      /* getpid() here rather than Process.pid: Spinel splices its
         Process.detach support (which starts a Thread, and so links the
         threaded runtime) into any program that calls a method named pid. */
      long facet_getpid(void) { return (long)getpid(); }

      long facet_ncpu(void) {
        long n = sysconf(_SC_NPROCESSORS_ONLN);
        return n > 0 ? n : 1;
      }

      long facet_now_ms(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }
    C

    ffi_func :facet_listen, [:str, :long, :long], :long
    ffi_func :facet_poller, [], :long
    ffi_func :facet_watch, [:long, :long, :long], :long
    ffi_func :facet_wait, [:long, :ptr, :long, :long], :long, blocking: true
    ffi_func :facet_accept, [:long], :long
    ffi_func :facet_read, [:long, :ptr, :long], :long
    ffi_func :facet_write, [:long, :str, :long, :long], :long
    ffi_func :facet_close, [:long], :long
    ffi_func :facet_getpid, [], :long
    ffi_func :facet_ncpu, [], :long
    ffi_func :facet_now_ms, [], :long
  end
end
