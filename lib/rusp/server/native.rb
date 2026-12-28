# Rusp::Native -- the only place Rusp touches the OS.
#
# Spinel compiles Ruby straight to C, and its FFI lets Ruby call C with no
# extension layer: each `ffi_func` below becomes a direct C call in the
# generated program. The `ffi_source` block is syscall glue only -- socket
# setup and a portable readiness API over kqueue (macOS/BSD) and epoll
# (Linux). Every decision (HTTP
# parsing, routing, buffering, timeouts, supervision) is made in Ruby.
require "io/buffer" # built into compiled Spinel; an interpreter loads it
module Rusp
  module Native
    ffi_source <<~C
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <sys/ioctl.h>
      #include <sys/uio.h>
      #include <netinet/in.h>
      #include <netinet/tcp.h>
      #include <arpa/inet.h>
      #include <unistd.h>
      #include <fcntl.h>
      #include <poll.h>
      #include <errno.h>
      #include <stdint.h>
      #include <string.h>
      #include <strings.h>
      #include <sys/resource.h>
      #ifdef __APPLE__
      #include <mach/mach.h>
      #include <mach/thread_policy.h>
      #endif
      #include <time.h>
      #if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
      #define RUSP_KQUEUE 1
      #include <sys/event.h>
      #else
      #include <sys/epoll.h>
      #endif

      /* 1 when a socket already listens where this one would take
         connections. SO_REUSEADDR (kept: a restart rebinds over the last
         run's TIME_WAIT connections) also lets a specific address and the
         wildcard of one port bind side by side, each taking part of the
         traffic: 127.0.0.1:P beside another program's 0.0.0.0:P (or a
         dual-stack [::]:P), or 0.0.0.0:P beside its 127.0.0.1:P, which then
         takes every loopback connection while this server never sees one.
         A connect to the address finds such a listener (for the wildcard,
         on loopback): on the same machine it is refused or accepted at
         once (no answer within 200 ms: taken as free). The probe ends with
         a reset, so it leaves no TIME_WAIT behind. */
      static int rusp_port_taken(const char *host, long port) {
        struct sockaddr_in a; memset(&a, 0, sizeof a);
        a.sin_family = AF_INET; a.sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, strcmp(host, "0.0.0.0") == 0 ? "127.0.0.1" : host, &a.sin_addr) != 1) return 0;
        int fd = socket(AF_INET, SOCK_STREAM, 0), taken = 0;
        if (fd < 0) return 0;
        fcntl(fd, F_SETFL, O_NONBLOCK);
        if (connect(fd, (struct sockaddr *)&a, sizeof a) == 0) {
          taken = 1;
        } else if (errno == EINPROGRESS) {
          struct pollfd p = { fd, POLLOUT, 0 };
          if (poll(&p, 1, 200) == 1) {
            int err = 0; socklen_t len = sizeof err;
            taken = getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0;
          }
        }
        struct linger lg = { 1, 0 };
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &lg, sizeof lg);
        close(fd);
        return taken;
      }

      /* Listening socket: non-blocking, SO_REUSEADDR (never SO_REUSEPORT:
         a second server on a port this one holds fails to bind instead of
         taking a share of its connections). Negative return codes name the
         failing step; -5: another program already listens there. */
      long rusp_listen(const char *host, long port, long backlog) {
        if (port > 0 && rusp_port_taken(host, port)) return -5;
        int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1;
        if (fd < 0) return -1;
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
        struct sockaddr_in a; memset(&a, 0, sizeof a);
        a.sin_family = AF_INET; a.sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, host, &a.sin_addr) != 1) { close(fd); return -2; }
        if (bind(fd, (struct sockaddr *)&a, sizeof a) < 0) { close(fd); return -3; }
        if (listen(fd, (int)backlog) < 0) { close(fd); return -4; }
        fcntl(fd, F_SETFL, O_NONBLOCK);
        /* (accepted sockets inherit these on macOS: rusp_accept) */
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      #ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      #endif
        return fd;
      }

      long rusp_poller(void) {
      #ifdef RUSP_KQUEUE
        return kqueue();
      #else
        return epoll_create1(EPOLL_CLOEXEC);
      #endif
      }

      /* mode: 0 watch reads, 1 also watch writes, 2 stop watching writes,
               3 watch a shared listener, 4 forget the fd entirely. */
      long rusp_watch(long pfd, long fd, long mode) {
      #ifdef RUSP_KQUEUE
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

      /* Nanoseconds this thread has spent waiting in rusp_wait: a loop's
         load is the rest of the wall clock (Rusp::Elastic). */
      static _Thread_local uint64_t rusp_waited_ns = 0;
      static uint64_t rusp_mono_ns(void) {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
      }
      long rusp_waited_us(void) { return (long)(rusp_waited_ns / 1000); }

      /* Waits for readiness and writes (fd, kind) int32 pairs into `out`.
         kind bits: 1 readable, 2 writable, 4 hangup/error. */
      long rusp_wait(long pfd, void *out, long max, long timeout_ms) {
        int32_t *o = out; int n;
        if (max > 1024) max = 1024;
        uint64_t t0 = rusp_mono_ns();
      #ifdef RUSP_KQUEUE
        struct kevent evs[1024];
        struct timespec ts = { timeout_ms / 1000, (timeout_ms % 1000) * 1000000 };
        n = kevent((int)pfd, NULL, 0, evs, (int)max, timeout_ms < 0 ? NULL : &ts);
        rusp_waited_ns += rusp_mono_ns() - t0;
        for (int i = 0; i < n; i++) {
          int k = evs[i].filter == EVFILT_WRITE ? 2 : 1;
          if (evs[i].flags & EV_ERROR) k |= 4;
          o[2 * i] = (int32_t)evs[i].ident; o[2 * i + 1] = k;
        }
      #else
        struct epoll_event evs[1024];
        n = epoll_wait((int)pfd, evs, (int)max, (int)timeout_ms);
        rusp_waited_ns += rusp_mono_ns() - t0;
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

      /* Per listener: do the sockets it accepts carry TCP_NODELAY,
         SO_NOSIGPIPE and O_NONBLOCK already? macOS copies them from the
         listener (rusp_listen sets them there; Linux does not copy
         O_NONBLOCK), which saves three syscalls per connection. Looked
         at once, on its first connection: 0 not yet, 1 yes, 2 no (set
         them on each). */
      /* A buffer allocated on first use, for the C blocks' large buffers:
         as static arrays they sit between the small written globals and
         spread them over more pages, each of which a process is charged
         for once it writes there (most are untouched in a given process). */
      #include <stdlib.h>
      void *rusp_lazy_buf(void **slot, size_t n) {
        if (!*slot) {
          *slot = calloc(1, n);
          if (!*slot) abort();
        }
        return *slot;
      }
      static unsigned char *rusp_acc_inherits_p;
      long rusp_accept(long lfd) {
        int c = accept((int)lfd, NULL, NULL);
        if (c < 0) return (errno == EAGAIN || errno == EWOULDBLOCK || errno == ECONNABORTED || errno == EINTR) ? -1 : -2;
        int one = 1;
        unsigned char *inh = lfd >= 0 && lfd < 4096 ? (unsigned char *)rusp_lazy_buf((void **)&rusp_acc_inherits_p, 4096) + lfd : NULL;
        if (inh && *inh == 0) {
          int nd = 0, np = 0; socklen_t l = sizeof nd;
          getsockopt(c, IPPROTO_TCP, TCP_NODELAY, &nd, &l);
      #ifdef SO_NOSIGPIPE
          l = sizeof np;
          getsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &np, &l);
      #else
          np = 1;
      #endif
          *inh = nd && np && (fcntl(c, F_GETFL) & O_NONBLOCK) ? 1 : 2;
        }
        if (!inh || *inh != 1) {
          setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
      #ifdef SO_NOSIGPIPE
          setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      #endif
          fcntl(c, F_SETFL, O_NONBLOCK);
        }
        fcntl(c, F_SETFD, FD_CLOEXEC);
        return c;
      }

      /* Up to max (<= 64) connections accepted from lfd and registered for
         reads in pfd with one kevent call (EV_RECEIPT: a result per fd);
         their fds go to out (int32 each), a fd whose registration the
         kernel refused as -(fd + 1) (the caller closes it). Answers the
         count. One FFI call and one registration syscall per batch, not
         per connection. */
      long rusp_accept_batch(long lfd, long pfd, void *out, long max) {
        int32_t *o = out; long n = 0;
        if (max > 64) max = 64;
      #ifdef RUSP_KQUEUE
        struct kevent ch[64], res[64];
      #endif
        while (n < max) {
          long c = rusp_accept(lfd);
          if (c < 0) break;
          o[n] = (int32_t)c;
      #ifdef RUSP_KQUEUE
          EV_SET(&ch[n], (uintptr_t)c, EVFILT_READ, EV_ADD | EV_RECEIPT, 0, 0, NULL);
      #else
          if (rusp_watch(pfd, c, 0) < 0) o[n] = (int32_t)(-c - 1);
      #endif
          n++;
        }
      #ifdef RUSP_KQUEUE
        if (n > 0) {
          /* (a zero timeout: never wait here; EV_RECEIPT answers every change) */
          struct timespec zero = { 0, 0 };
          int got = kevent((int)pfd, ch, (int)n, res, (int)n, &zero);
          if (got < 0) {
            /* The call failed as a whole (EINTR from a signal, say): register
               one by one, and close only a connection the kernel refuses --
               closing the batch answered good connections with EOF. */
            for (long i = 0; i < n; i++)
              if (rusp_watch(pfd, o[i], 0) < 0) o[i] = -o[i] - 1;
          } else {
            for (int i = 0; i < got; i++)
              if ((res[i].flags & EV_ERROR) && res[i].data != 0)
                for (long k = 0; k < n; k++) if (o[k] == (int32_t)res[i].ident) o[k] = -o[k] - 1;
          }
        }
      #endif
        return n;
      }

      /* > 0 bytes read, 0 peer closed, -1 try again later, -2 error. */
      long rusp_read(long fd, void *buf, long cap) {
        ssize_t r = read((int)fd, buf, (size_t)cap);
        if (r >= 0) return (long)r;
        return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
      }

      /* The same calls for an interpreter (rusp server on Fluxpinel), whose
         FFI passes no buffer to C: the bytes stay in C's own buffers and
         come back as a binary String (:binstr) or packed integers. The
         compiled build reads into IO::Buffers as before (no extra copy). */
      static int32_t *rusp_ev_out_p;
      #define RUSP_EV_OUT ((int32_t *)rusp_lazy_buf((void **)&rusp_ev_out_p, sizeof(int32_t) * 2 * 1024))
      long rusp_wait_ev(long pfd, long max, long timeout_ms) {
        return rusp_wait(pfd, RUSP_EV_OUT, max, timeout_ms);
      }
      /* Event i of the last rusp_wait_ev: fd in the low 32 bits, kind above. */
      long rusp_ev(long i) {
        int32_t *ev = RUSP_EV_OUT;
        return (long)(((uint64_t)(uint32_t)ev[2 * i + 1] << 32) | (uint32_t)ev[2 * i]);
      }
      #define RUSP_RD_CAP 65536
      static char *rusp_rd_buf_p;
      static long rusp_rd_res;
      const char *rusp_read_bin(long fd, long cap) {
        char *b = (char *)rusp_lazy_buf((void **)&rusp_rd_buf_p, RUSP_RD_CAP);
        if (cap > RUSP_RD_CAP) cap = RUSP_RD_CAP;
        rusp_rd_res = rusp_read(fd, b, cap);
        sp_ffi_bin_len = rusp_rd_res > 0 ? (int)rusp_rd_res : 0;
        return b;
      }
      /* What the last rusp_read_bin's read returned (bytes, -1 again, -2 error). */
      long rusp_read_res(void) { return rusp_rd_res; }
      /* 1 when this code runs under an interpreter rather than compiled by
         Spinel (whose runtime header defines SP_RUNTIME_H before it). */
      long rusp_interpreted(void) {
      #ifdef SP_RUNTIME_H
        return 0;
      #else
        return 1;
      #endif
      }

      /* >= 0 bytes written from offset `off`, -1 try again later, -2 error. */
      long rusp_write(long fd, const char *s, long off, long len) {
      #ifdef MSG_NOSIGNAL
        ssize_t w = send((int)fd, s + off, (size_t)len, MSG_NOSIGNAL);
      #else
        ssize_t w = write((int)fd, s + off, (size_t)len);
      #endif
        if (w >= 0) return (long)w;
        /* -3: the kernel is out of network buffers (mbufs) -- with 100,000+
           sockets busy on one machine it is; transient, so not an error. */
        if (errno == ENOBUFS || errno == ENOMEM) return -3;
        return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
      }

      /* Two byte runs with one call: a[aoff, alen) then b[boff, blen) (a
         response's head in the output buffer, then its body from its own
         String). Answers as rusp_write: bytes written, -1 try again later,
         -3 out of network buffers, -2 error. */
      long rusp_writev2(long fd, const char *a, long aoff, long alen, const char *b, long boff, long blen) {
        if (aoff < 0 || alen < 0 || boff < 0 || blen < 0) return -2;
        struct iovec v[2];
        int n = 0;
        if (alen > 0) { v[n].iov_base = (void *)(a + aoff); v[n].iov_len = (size_t)alen; n++; }
        if (blen > 0) { v[n].iov_base = (void *)(b + boff); v[n].iov_len = (size_t)blen; n++; }
        if (n == 0) return 0;
      #ifdef MSG_NOSIGNAL
        struct msghdr m;
        memset(&m, 0, sizeof m);
        m.msg_iov = v;
        m.msg_iovlen = n;
        ssize_t w = sendmsg((int)fd, &m, MSG_NOSIGNAL);
      #else
        ssize_t w = writev((int)fd, v, n);
      #endif
        if (w >= 0) return (long)w;
        if (errno == ENOBUFS || errno == ENOMEM) return -3;
        return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
      }

      /* One frame to many sockets (a broadcast's subscribers): n descriptors
         (int32) in fds; what rusp_write would answer for each goes into
         res (int64): bytes written, -1 try later, -2 broken. */
      long rusp_write_all(const void *fds, long n, const char *s, long len, void *res) {
        const int32_t *fd = fds;
        int64_t *out = res;
        for (long i = 0; i < n; i++) out[i] = rusp_write((long)fd[i], s, 0, len);
        return 0;
      }

      long rusp_close(long fd) { return close((int)fd); }
      /* Bytes the kernel holds for a socket, not yet read (-1: unknown). */
      long rusp_pending(long fd) { int n = 0; return ioctl((int)fd, FIONREAD, &n) == 0 ? (long)n : -1; }

      /* Bytes the kernel still holds in fd's send queue (not yet sent or
         acknowledged); -1 if unknown. */
      long rusp_unsent(long fd) {
      #if defined(SO_NWRITE)
        int n = 0; socklen_t l = sizeof n;
        return getsockopt((int)fd, SOL_SOCKET, SO_NWRITE, &n, &l) == 0 ? (long)n : -1;
      #elif defined(__linux__)
        int n = 0;
        return ioctl((int)fd, TIOCOUTQ, &n) == 0 ? (long)n : -1;
      #else
        return -1;
      #endif
      }

      /* getpid() here rather than Process.pid: Spinel splices its
         Process.detach support (which starts a Thread, and so links the
         threaded runtime) into any program that calls a method named pid. */
      long rusp_getpid(void) { return (long)getpid(); }
      long rusp_getppid(void) { return (long)getppid(); }

      /* A worker forked by the master (no exec) under a niced parent: on
         macOS the forked main thread's priority takes the nice value off
         (31 - 5 = 26 under zsh's background nice) while the master's own
         thread, every exec'd server's threads (C, Rust, Go, Bun) and any
         thread created later stay at 31, so on a busy machine the event
         loops are preempted first. Raising this thread's precedence by the
         nice value gives it back the priority of the process it was forked
         from, never more (THREAD_PRECEDENCE_POLICY, no privilege needed).
         Answers the importance set, 0 when nothing was to do. */
      long rusp_restore_priority(void) {
      #ifdef __APPLE__
        int n = getpriority(PRIO_PROCESS, 0);
        if (n <= 0 || n > 20) return 0;
        thread_precedence_policy_data_t pol = { n };
        return thread_policy_set(mach_thread_self(), THREAD_PRECEDENCE_POLICY, (thread_policy_t)&pol,
                                 THREAD_PRECEDENCE_POLICY_COUNT) == KERN_SUCCESS ? n : -1;
      #else
        return 0; /* Linux: a fork keeps the parent's priority */
      #endif
      }

      /* A connected pair of non-blocking Unix stream sockets: the
         supervisor's broadcast hub talks to each worker through one. */
      long rusp_socketpair(void *out) {
        int sv[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) < 0) return -1;
        fcntl(sv[0], F_SETFL, O_NONBLOCK); fcntl(sv[1], F_SETFL, O_NONBLOCK);
        fcntl(sv[0], F_SETFD, FD_CLOEXEC); fcntl(sv[1], F_SETFD, FD_CLOEXEC);
      #ifdef SO_NOSIGPIPE
        int one = 1;
        setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      #endif
        ((int32_t *)out)[0] = sv[0]; ((int32_t *)out)[1] = sv[1];
        return 0;
      }

      /* The peer's IPv4 address as a host-order integer (0 if unknown). */
      long rusp_peer_ip(long fd) {
        struct sockaddr_in a; socklen_t n = sizeof a;
        if (getpeername((int)fd, (struct sockaddr *)&a, &n) < 0 || a.sin_family != AF_INET) return 0;
        return (long)ntohl(a.sin_addr.s_addr);
      }

      /* ---- memory every process of the server shares ----
         The broadcast hub, the elastic board, the supervision board, rate
         limits, cache generations and telemetry live in shared mappings
         made before the processes that use them start. Under the lean
         master (lean_master.rb) every process boots the program afresh,
         so they come from one region the master maps before the program
         starts: each mapping has a tag there, and a process asking for a
         tag that exists gets the same memory, not a new copy (*fresh = 0:
         already set up, leave its contents alone). The region also carries
         what the first process hands the master (rusp_lm_iv ...). Without
         the lean master each is a mapping of its own, as before. */
      #include <sys/mman.h>
      #include <sched.h>
      #include <signal.h>
      #include <stdio.h>
      #include <stdlib.h>
      #if defined(__APPLE__)
      #include <libproc.h>
      #else
      #include <dirent.h>
      #endif
      #define RUSP_SHM_TAGS 64
      #define RUSP_SHM_IV 128
      #define RUSP_SHM_SV 4
      #define RUSP_SHM_SMALL 8192
      #define RUSP_SHM_FDS 512
      #define RUSP_SHM_ENV 65536
      #define RUSP_SHM_PAGE ((int64_t)16384)
      typedef struct { char tag[24]; int64_t off, size; } rusp_shm_tag;
      /* The region's first page: what every process reads (the hand-off's
         numbers and strings, the tags), and the small mappings themselves
         (the elastic board), so a process that reads them touches one page. */
      typedef struct {
        uint64_t magic;
        volatile int64_t lock; /* the holder's pid */
        int64_t brk, ntags, small_used, pad[3];
        int64_t iv[RUSP_SHM_IV];
        char sv[RUSP_SHM_SV][1024];
        rusp_shm_tag tags[RUSP_SHM_TAGS];
        char small[RUSP_SHM_SMALL] __attribute__((aligned(64)));
      } rusp_shm_head;
      typedef char rusp_shm_head_fits[sizeof(rusp_shm_head) <= RUSP_SHM_PAGE ? 1 : -1];
      /* Pages of their own after it: what only the master reads, once, at
         the hand-off (it unmaps them then: rusp_lm_handoff_drop). */
      typedef struct {
        int64_t nfds;
        int32_t fds[RUSP_SHM_FDS], fdfl[RUSP_SHM_FDS];
        int64_t env_len;
        char env[RUSP_SHM_ENV];
      } rusp_shm_handoff;
      char *rusp_lm_arena = NULL;      /* set before the program starts (lean_master.rb) */
      size_t rusp_lm_arena_size = 0;
      static int64_t rusp_shm_round(int64_t n) { return (n + RUSP_SHM_PAGE - 1) / RUSP_SHM_PAGE * RUSP_SHM_PAGE; }
      static rusp_shm_handoff *rusp_shm_ho(void) { return (rusp_shm_handoff *)(rusp_lm_arena + RUSP_SHM_PAGE); }
      static void rusp_shm_lock(rusp_shm_head *h) {
        int64_t me = (int64_t)getpid();
        for (int spins = 0;; spins++) {
          int64_t z = 0;
          if (__atomic_compare_exchange_n(&h->lock, &z, me, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
          if (spins >= 1000) { /* a holder that died is taken over */
            spins = 0;
            if (z > 0 && kill((pid_t)z, 0) != 0 && errno == ESRCH)
              __atomic_compare_exchange_n(&h->lock, &z, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
            sched_yield();
          }
        }
      }
      static void rusp_shm_unlock(rusp_shm_head *h) { __atomic_store_n(&h->lock, 0, __ATOMIC_RELEASE); }
      /* The region (before the program starts, in the lean master). */
      long rusp_shm_init(void *at, long size) {
        rusp_shm_head *h = (rusp_shm_head *)at;
        h->magic = 0x527573705348ULL;
        h->brk = RUSP_SHM_PAGE + rusp_shm_round((int64_t)sizeof(rusp_shm_handoff));
        rusp_lm_arena = (char *)at;
        rusp_lm_arena_size = (size_t)size;
        return 0;
      }
      void *rusp_shared_map(const char *tag, size_t n, int *fresh) {
        if (fresh) *fresh = 1;
        if (rusp_lm_arena) {
          rusp_shm_head *h = (rusp_shm_head *)rusp_lm_arena;
          void *p = NULL;
          rusp_shm_lock(h);
          for (int64_t i = 0; i < h->ntags; i++) {
            if (strcmp(h->tags[i].tag, tag) == 0 && h->tags[i].size >= (int64_t)n) {
              p = rusp_lm_arena + h->tags[i].off;
              if (fresh) *fresh = 0;
              break;
            }
          }
          int64_t small = ((int64_t)n + 63) / 64 * 64;
          if (!p && h->ntags < RUSP_SHM_TAGS && h->small_used + small <= RUSP_SHM_SMALL) {
            /* a small one: on the first page, beside what every process reads */
            rusp_shm_tag *t = &h->tags[h->ntags++];
            snprintf(t->tag, sizeof t->tag, "%s", tag);
            t->off = (int64_t)(h->small - rusp_lm_arena) + h->small_used;
            t->size = (int64_t)n;
            h->small_used += small;
            p = rusp_lm_arena + t->off;
          } else if (!p && h->ntags < RUSP_SHM_TAGS && h->brk + rusp_shm_round((int64_t)n) <= (int64_t)rusp_lm_arena_size) {
            rusp_shm_tag *t = &h->tags[h->ntags++];
            snprintf(t->tag, sizeof t->tag, "%s", tag);
            t->off = h->brk;
            t->size = (int64_t)n;
            h->brk += rusp_shm_round((int64_t)n);
            p = rusp_lm_arena + t->off;
          }
          rusp_shm_unlock(h);
          if (p) return p;
        }
        void *m = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
        return m == MAP_FAILED ? NULL : m;
      }
      /* The first process's hand-off to the lean master: numbers, strings
         and the descriptors every process inherits (lean_master.rb). */
      long rusp_lm_iv(long k) {
        return rusp_lm_arena && k >= 0 && k < RUSP_SHM_IV ? (long)((rusp_shm_head *)rusp_lm_arena)->iv[k] : 0;
      }
      long rusp_lm_iv_set(long k, long v) {
        if (rusp_lm_arena && k >= 0 && k < RUSP_SHM_IV) ((rusp_shm_head *)rusp_lm_arena)->iv[k] = v;
        return 0;
      }
      const char *rusp_lm_sv(long k) {
        return rusp_lm_arena && k >= 0 && k < RUSP_SHM_SV ? ((rusp_shm_head *)rusp_lm_arena)->sv[k] : "";
      }
      long rusp_lm_sv_set(long k, const char *s) {
        if (rusp_lm_arena && k >= 0 && k < RUSP_SHM_SV) snprintf(((rusp_shm_head *)rusp_lm_arena)->sv[k], 1024, "%s", s);
        return 0;
      }
      /* Every descriptor this process holds (but `skip`), with its flags:
         what a fork of it would inherit. */
      static void rusp_lm_fd_note(rusp_shm_handoff *h, int fd, int skip) {
        if (fd < 3 || fd == skip || h->nfds >= RUSP_SHM_FDS) return;
        int fl = fcntl(fd, F_GETFD);
        if (fl < 0) return;
        h->fds[h->nfds] = fd;
        h->fdfl[h->nfds++] = fl;
      }
      long rusp_lm_fds_note(int skip) {
        if (!rusp_lm_arena) return 0;
        rusp_shm_handoff *h = rusp_shm_ho();
        h->nfds = 0;
        /* The open descriptors as the kernel lists them: a loop up to the
           descriptor limit (65,536 under a load generator) took a syscall
           for each number. */
      #if defined(__APPLE__)
        int bytes = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, NULL, 0);
        if (bytes > 0) {
          struct proc_fdinfo *list = malloc((size_t)bytes + sizeof(struct proc_fdinfo) * 16);
          if (list) {
            int got = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, list, bytes + (int)sizeof(struct proc_fdinfo) * 16);
            for (int i = 0; got > 0 && i < got / (int)sizeof(struct proc_fdinfo); i++) rusp_lm_fd_note(h, list[i].proc_fd, skip);
            free(list);
            if (got > 0) return (long)h->nfds;
          }
        }
      #else
        DIR *d = opendir("/proc/self/fd");
        if (d) {
          int own = dirfd(d);
          struct dirent *e;
          while ((e = readdir(d)) != NULL) {
            if (e->d_name[0] < '0' || e->d_name[0] > '9') continue;
            int fd = atoi(e->d_name);
            if (fd != own) rusp_lm_fd_note(h, fd, skip);
          }
          closedir(d);
          return (long)h->nfds;
        }
      #endif
        int top = getdtablesize();
        if (top > 4096) top = 4096;
        for (int fd = 3; fd < top; fd++) rusp_lm_fd_note(h, fd, skip);
        return (long)h->nfds;
      }
      long rusp_lm_nfds(void) { return rusp_lm_arena ? (long)rusp_shm_ho()->nfds : 0; }
      long rusp_lm_fd_at(long i) { return rusp_lm_arena ? (long)rusp_shm_ho()->fds[i] : -1; }
      long rusp_lm_fd_flags(long i) { return rusp_lm_arena ? (long)rusp_shm_ho()->fdfl[i] : 0; }
      /* The environment as the first process left it (.env, config/app.rb),
         which the master and every later process take. */
      extern char **environ;
      long rusp_lm_env_save(void) {
        if (!rusp_lm_arena) return 0;
        rusp_shm_handoff *h = rusp_shm_ho();
        size_t k = 0;
        for (char **e = environ; *e; e++) {
          size_t l = strlen(*e) + 1;
          if (k + l >= RUSP_SHM_ENV) break;
          memcpy(h->env + k, *e, l);
          k += l;
        }
        h->env_len = (int64_t)k;
        return (long)k;
      }
      /* Names hashed into a table of entry numbers + 1 (0: empty): the
         master compares ~100 variables against ~100 once, and pairwise
         that was ~0.5 M instructions of every start. */
      #define RUSP_ENV_SLOTS 1024
      static uint64_t rusp_env_hash(const char *s, size_t n) {
        uint64_t h = 1469598103934665603ULL;
        for (size_t i = 0; i < n; i++) { h ^= (unsigned char)s[i]; h *= 1099511628211ULL; }
        return h;
      }
      static size_t rusp_env_name_len(const char *e) { const char *eq = strchr(e, '='); return eq ? (size_t)(eq - e) : strlen(e); }
      /* the entry of `tab` (entries ents) named name[0, n), or -1 */
      static long rusp_env_find(const int *tab, const char *const *ents, const char *name, size_t n) {
        for (uint64_t i = rusp_env_hash(name, n) & (RUSP_ENV_SLOTS - 1); tab[i]; i = (i + 1) & (RUSP_ENV_SLOTS - 1)) {
          const char *e = ents[tab[i] - 1];
          if (strncmp(e, name, n) == 0 && e[n] == '=') return tab[i] - 1;
        }
        return -1;
      }
      static void rusp_env_add(int *tab, const char *const *ents, long k) {
        uint64_t i = rusp_env_hash(ents[k], rusp_env_name_len(ents[k])) & (RUSP_ENV_SLOTS - 1);
        while (tab[i]) i = (i + 1) & (RUSP_ENV_SLOTS - 1);
        tab[i] = (int)k + 1;
      }
      long rusp_lm_env_apply(void) {
        if (!rusp_lm_arena) return 0;
        rusp_shm_handoff *h = rusp_shm_ho();
        if (h->env_len <= 0) return 0;
        static const char *saved[RUSP_ENV_SLOTS / 2], *mine[RUSP_ENV_SLOTS / 2];
        static int stab[RUSP_ENV_SLOTS], mtab[RUSP_ENV_SLOTS];
        long ns = 0, nm = 0;
        for (int64_t k = 0; k < h->env_len && ns < RUSP_ENV_SLOTS / 2; k += (int64_t)strlen(h->env + k) + 1) saved[ns++] = h->env + k;
        for (char **e = environ; *e && nm < RUSP_ENV_SLOTS / 2; e++) mine[nm++] = *e;
        memset(stab, 0, sizeof stab); memset(mtab, 0, sizeof mtab);
        for (long k = 0; k < ns; k++) rusp_env_add(stab, saved, k);
        for (long k = 0; k < nm; k++) rusp_env_add(mtab, mine, k);
        /* names not in the saved block are removed (RUSP_LISTEN_FD, ...);
           collected first, as unsetenv moves environ's entries */
        static long gone[RUSP_ENV_SLOTS / 2];
        long ng = 0;
        for (long k = 0; k < nm; k++) {
          size_t n = rusp_env_name_len(mine[k]);
          if (n < 256 && rusp_env_find(stab, saved, mine[k], n) < 0) gone[ng++] = k;
        }
        /* new or changed values: setenv (it may replace entries of mine, so after the comparisons) */
        static long chg[RUSP_ENV_SLOTS / 2];
        long nc = 0;
        for (long k = 0; k < ns; k++) {
          const char *eq = strchr(saved[k], '=');
          if (!eq || (size_t)(eq - saved[k]) >= 256) continue;
          long m = rusp_env_find(mtab, mine, saved[k], (size_t)(eq - saved[k]));
          if (m < 0 || strcmp(mine[m] + (eq - saved[k]) + 1, eq + 1) != 0) chg[nc++] = k;
        }
        for (long i = 0; i < ng; i++) { /* (unsetenv frees only the entry it removes) */
          char name[256];
          size_t n = rusp_env_name_len(mine[gone[i]]);
          memcpy(name, mine[gone[i]], n); name[n] = 0;
          unsetenv(name);
        }
        for (long i = 0; i < nc; i++) {
          const char *v = saved[chg[i]], *eq = strchr(v, '=');
          char name[256];
          memcpy(name, v, (size_t)(eq - v)); name[eq - v] = 0;
          setenv(name, eq + 1, 1);
        }
        return 1;
      }

      /* The master, once it has read the hand-off: its pages leave its
         address space, so it is not charged for them (no later process
         reads them: each takes the master's environment and descriptors). */
      long rusp_lm_handoff_drop(void) {
        if (!rusp_lm_arena) return 0;
        return munmap(rusp_lm_arena + RUSP_SHM_PAGE, (size_t)rusp_shm_round((int64_t)sizeof(rusp_shm_handoff))) == 0 ? 1 : 0;
      }

      /* Rate-limit counters in memory shared by every worker process
         (mapped before fork): a direct-mapped table of fixed windows,
         updated with atomics, so limits hold across the whole server. */
      typedef struct { uint64_t key; uint64_t window_count; } rusp_rl_slot;
      #define RUSP_RL_SLOTS 65536
      long rusp_rl_create(void) {
        void *p = rusp_shared_map("rl", sizeof(rusp_rl_slot) * RUSP_RL_SLOTS, NULL);
        return (long)(intptr_t)p;
      }
      /* Counts one hit for `key` in window `win`; answers the count so far. */
      long rusp_rl_hit(long base, long key, long win) {
        if (!base) return 0;
        rusp_rl_slot *s = (rusp_rl_slot *)(intptr_t)base + ((uint64_t)key % RUSP_RL_SLOTS);
        uint64_t want = ((uint64_t)(uint32_t)win << 32);
        for (;;) {
          uint64_t cur = __atomic_load_n(&s->window_count, __ATOMIC_ACQUIRE);
          uint64_t k = __atomic_load_n(&s->key, __ATOMIC_ACQUIRE);
          if ((cur >> 32) == (uint64_t)(uint32_t)win && k == (uint64_t)key) {
            return (long)((__atomic_add_fetch(&s->window_count, 1, __ATOMIC_ACQ_REL)) & 0xffffffffu);
          }
          if (__atomic_compare_exchange_n(&s->window_count, &cur, want | 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            __atomic_store_n(&s->key, (uint64_t)key, __ATOMIC_RELEASE);
            return 1;
          }
        }
      }

      /* Are a[off, n] and b[0, n] the same bytes? (Route matching compares
         path segments in place.) */
      long rusp_bytes_eq(const char *a, long off, const char *b, long n) {
        return memcmp(a + off, b, (size_t)n) == 0;
      }

      /* HTTP head framing, the byte scanning half of Rusp::Parser (which
         makes every decision): one pass in C instead of a String#byteindex
         call per line. */

      /* Offset of the first CRLF at or after p, below end; NULL if none. */
      static const char *rusp_crlf(const char *p, const char *end) {
        while (p < end) {
          const char *r = memchr(p, 13, (size_t)(end - p));
          if (!r || r + 1 >= end) return NULL;
          if (r[1] == 10) return r;
          p = r + 1;
        }
        return NULL;
      }

      /* Offset of the CRLF CRLF ending the head that starts at off, or -1. */
      long rusp_head_end(const char *s, long off, long len) {
        const char *p = s + off, *end = s + len;
        while (p < end) {
          const char *r = rusp_crlf(p, end);
          if (!r || r + 3 >= end) return -1;
          if (r[2] == 13 && r[3] == 10) return (long)(r - s);
          p = r + 2;
        }
        return -1;
      }

      /* The request line of the head s[off, e) (e from rusp_head_end):
         bits 0-19 the first CRLF, 20-39 the first space, 40-59 the next
         space (each relative to off; 0xFFFFF: none before the CRLF), bit
         60 set when a header line starts with C, c, T or t (the framing
         fields: Content-Length, Connection, Transfer-Encoding). -1 when the
         head is too large to encode (the parser then scans it itself). */
      long rusp_head_scan(const char *s, long off, long e) {
        if (e - off >= 0xFFFFF) return -1;
        const char *b = s + off, *end = s + e + 2;
        const char *le = rusp_crlf(b, end);
        if (!le) return -1;
        long none = 0xFFFFF, sp1 = none, sp2 = none;
        const char *a = memchr(b, ' ', (size_t)(le - b));
        if (a) {
          sp1 = (long)(a - b);
          const char *c = memchr(a + 1, ' ', (size_t)(le - a - 1));
          if (c) sp2 = (long)(c - b);
        }
        long framing = 0;
        const char *p = le + 2, *he = s + e;
        while (p < he) {
          char c0 = *p;
          if (c0 == 'C' || c0 == 'c' || c0 == 'T' || c0 == 't') { framing = 1; break; }
          const char *n = rusp_crlf(p, he + 2);
          if (!n) break;
          p = n + 2;
        }
        return (long)(le - b) | (sp1 << 20) | (sp2 << 40) | (framing << 60);
      }

      /* One header of the block s[off, off + len) (lines split at CRLF, the
         name before a line's first colon, matched ASCII-case-insensitively
         against the lower-case `name`): the last matching line wins, as
         when the block is read into a Hash. Answers the raw value's offset
         (from s) << 24 | its length (up to the line's end, not stripped),
         or -1. Request#header copies out only that value. */
      /* The header lines of s[off, off + len) a WebSocket keeps after its
         handshake (CableConnection.compact_head): every "name: value"
         line but Upgrade, Connection and Sec-WebSocket-*, copied with its
         CRLF into out from out_off on. Answers the end offset, -1 when
         they do not fit in cap. */
      long rusp_head_keep(const char *s, long off, long len, void *out, long out_off, long cap) {
        const char *p = s + off, *end = s + off + len;
        char *o = (char *)out;
        long n = out_off;
        while (p < end) {
          const char *le = p;
          while (le < end && !(le[0] == 13 && le + 1 < end && le[1] == 10)) le++;
          const char *colon = memchr(p, ':', (size_t)(le - p));
          long nl = colon ? (long)(colon - p) : -1;
          int skip = nl < 0 ||
                     (nl == 7 && strncasecmp(p, "upgrade", 7) == 0) ||
                     (nl == 10 && strncasecmp(p, "connection", 10) == 0) ||
                     (nl >= 14 && strncasecmp(p, "sec-websocket-", 14) == 0);
          if (!skip) {
            long l = (long)(le - p);
            if (n + l + 2 > cap) return -1;
            memcpy(o + n, p, (size_t)l);
            o[n + l] = 13; o[n + l + 1] = 10;
            n += l + 2;
          }
          p = le + 2;
        }
        return n;
      }

      long rusp_header_find(const char *s, long off, long len, const char *name, long nlen) {
        const char *p = s + off, *end = s + off + len;
        long found = -1;
        while (p < end) {
          const char *le = p;
          while (le < end && !(le[0] == 13 && le + 1 < end && le[1] == 10)) le++;
          const char *colon = memchr(p, ':', (size_t)(le - p));
          if (colon && colon - p == nlen) {
            long k = 0;
            for (; k < nlen; k++) {
              char c = p[k];
              if (c >= 'A' && c <= 'Z') c = (char)(c + 32);
              if (c != name[k]) break;
            }
            if (k == nlen && le - colon - 1 < 0xFFFFFF)
              found = ((long)(colon + 1 - s) << 24) | (long)(le - colon - 1);
          }
          p = le + 2;
        }
        return found;
      }

      /* Garbage collection between requests: is the next collection at
         least pct% due (bytes allocated since the last against the
         threshold that triggers it)? And have it run now, while no request
         is waiting, rather than in the middle of one: the collection is
         made due and asked of the program's next safe point (a loop's
         back-edge), the way Spinel asks for one an allocation could not run
         -- never from inside this C call, where the caller's values are not
         all rooted.
         sp_gc_bytes counts the whole heap, survivors included, and the
         threshold is the survivors plus the room after them: "due" is the
         share of that room used since the last collection
         (rusp_gc_base: the heap right after it, kept by rusp_gc_retune).
         Read against the whole heap, any worker whose survivors outweigh
         the room was always half due, and collected at every idle moment
         (with 20,000 parked requests, a 38 MB mark per request). */
      #ifdef SP_RUNTIME_H
      extern size_t sp_gc_bytes, sp_gc_threshold;
      extern volatile int sp_gc_poll_due, sp_sig_pending_flag;
      #endif
      static size_t rusp_gc_base;
      long rusp_gc_due(long pct) {
      #ifdef SP_RUNTIME_H
        size_t base = rusp_gc_base < sp_gc_threshold ? rusp_gc_base : 0;
        size_t used = sp_gc_bytes > base ? sp_gc_bytes - base : 0;
        return sp_gc_threshold > 0 && used * 100 >= (sp_gc_threshold - base) * (size_t)pct;
      #else
        return 0;
      #endif
      }
      long rusp_gc_request(void) {
      #ifdef SP_RUNTIME_H
        sp_gc_threshold = 0;  /* due now; the collection sets the next threshold */
        sp_gc_poll_due = 1;
        __atomic_store_n(&sp_sig_pending_flag, 1, __ATOMIC_RELEASE);
      #endif
        return 0;
      }

      /* The collector's floor (SPINEL_GC_THRESHOLD_KB, 256 KB by default):
         the fewest bytes allocated between two collections. Answers the
         previous floor in KB; kb <= 0 only reads it. Raised while the loop
         is busy, lowered again when it is idle (EventLoop#gc_floor_tick). */
      #ifdef SP_RUNTIME_H
      extern size_t sp_gc_threshold_init;
      #endif
      long rusp_gc_floor_kb(long kb) {
      #ifdef SP_RUNTIME_H
        long was = (long)(sp_gc_threshold_init / 1024);
        if (kb > 0) {
          sp_gc_threshold_init = (size_t)kb * 1024;
          if (sp_gc_threshold != 0 && sp_gc_threshold < sp_gc_threshold_init) sp_gc_threshold = sp_gc_threshold_init;
        }
        return was;
      #else
        return 0;
      #endif
      }

      /* The collector's next trigger after a collection. The runtime's
         rule is twice what survived (twice what was there before, when a
         cycle freed little): on a server whose live set is a few MB, up to
         that much again of garbage per process before the next cycle, all
         of it malloc'd blocks the allocator keeps resident afterwards.
         Rusp's rule caps it at what survived plus pct% of it, and never
         below kb KB of headroom: as often a collection as before for a
         small heap, more often for a large one, which costs little (a
         cycle is ~1-4 ms here) and lowers the high-water mark by the
         garbage it does not let pile up. Installed per worker
         (rusp_gc_policy); pct <= 0 leaves the runtime's rule. */
      #ifdef SP_RUNTIME_H
      extern void (*sp_gc_obj_retune_hook)(size_t before);
      static void (*rusp_gc_prev_retune)(size_t before);
      static size_t rusp_gc_head_bytes, rusp_gc_pct;
      static void rusp_gc_retune(size_t before) {
        if (rusp_gc_prev_retune) rusp_gc_prev_retune(before);
        size_t live = sp_gc_bytes;
        rusp_gc_base = live;
        size_t room = live / 100 * rusp_gc_pct;
        if (room < rusp_gc_head_bytes) room = rusp_gc_head_bytes;
        size_t cap = live + room;
        if (cap < sp_gc_threshold_init) cap = sp_gc_threshold_init;
        if (sp_gc_threshold > cap) sp_gc_threshold = cap;
      }
      #endif
      long rusp_gc_policy(long kb, long pct) {
      #ifdef SP_RUNTIME_H
        if (pct <= 0) return 0;
        rusp_gc_head_bytes = (size_t)(kb > 0 ? kb : 0) * 1024;
        rusp_gc_pct = (size_t)pct;
        if (sp_gc_obj_retune_hook != rusp_gc_retune) {
          rusp_gc_prev_retune = sp_gc_obj_retune_hook;
          sp_gc_obj_retune_hook = rusp_gc_retune;
        }
        return 1;
      #else
        return 0;
      #endif
      }

      long rusp_ncpu(void) {
        long n = sysconf(_SC_NPROCESSORS_ONLN);
        return n > 0 ? n : 1;
      }

      /* Hand pages the allocator holds for freed blocks back to the OS.
         glibc: malloc_trim returns them. macOS: malloc_zone_pressure_relief
         is the call, but on macOS 27 (xzone malloc) it returns 0 and frees
         nothing, even in a plain C program -- freed small blocks stay
         resident ("Malloc Small (empty)" in vmmap) and are reused by the
         next burst. Kept so a later macOS that honours it benefits. */
      #if defined(__APPLE__)
      #include <malloc/malloc.h>
      #elif defined(__GLIBC__)
      #include <malloc.h>
      #endif
      long rusp_malloc_release(void) {
      #if defined(__APPLE__)
        return (long)malloc_zone_pressure_relief(NULL, 0);
      #elif defined(__GLIBC__)
        return (long)malloc_trim(0);
      #else
        return 0;
      #endif
      }

      /* The program's text pages a process has touched stay in its
         resident set (and in RSS, once per process) until it exits, used
         again or not: the master's boot, a worker's first requests to
         every route. Mapping the text segment again from the program's
         file, over itself, empties that set; the pages stay in the page
         cache, and the next call into a function faults its page back in
         (no I/O). The file is opened at boot and must be this program --
         the same Mach-O header and load commands, its UUID included -- so
         a binary deployed over the path later (a reload, SIGHUP) is never
         mapped into a process running the old one. macOS only (on Linux
         the text could be dropped with madvise; not done). Opt-in
         (RUSP_TEXT_RELEASE=1): it lowers RSS only (clean text is not in
         the footprint), and remapping a running program's own code leans
         on macOS validating the code signature of the pages it faults
         back in -- a binary signed or loaded differently could crash
         there. */
      #if defined(__APPLE__) && defined(__LP64__)
      #include <mach-o/dyld.h>
      #include <mach-o/loader.h>
      #include <limits.h>
      #include <stdlib.h>
      #endif
      static int rusp_text_fd = -1;
      static uintptr_t rusp_text_at = 0;
      static size_t rusp_text_len = 0;
      long rusp_text_open(void) {
      #if defined(__APPLE__) && defined(__LP64__)
        if (rusp_text_fd >= 0) return 1;
        const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
        if (!mh || mh->magic != MH_MAGIC_64) return 0;
        const struct load_command *lc = (const struct load_command *)(mh + 1);
        const struct segment_command_64 *text = NULL;
        int has_uuid = 0;
        for (uint32_t i = 0; i < mh->ncmds; i++) {
          if (lc->cmd == LC_SEGMENT_64 && strcmp(((const struct segment_command_64 *)lc)->segname, "__TEXT") == 0)
            text = (const struct segment_command_64 *)lc;
          else if (lc->cmd == LC_UUID)
            has_uuid = 1;
          lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
        }
        if (!text || !has_uuid || text->fileoff != 0 || text->filesize != text->vmsize) return 0;
        char path[PATH_MAX];
        uint32_t n = sizeof path;
        if (_NSGetExecutablePath(path, &n) != 0) return 0;
        int fd = open(path, O_RDONLY | O_CLOEXEC);
        if (fd < 0) return 0;
        size_t hl = sizeof(*mh) + mh->sizeofcmds;
        char *buf = (char *)malloc(hl);
        int same = buf && pread(fd, buf, hl, 0) == (ssize_t)hl && memcmp(buf, mh, hl) == 0;
        free(buf);
        if (!same) { close(fd); return 0; }
        rusp_text_fd = fd;
        rusp_text_at = (uintptr_t)mh;
        rusp_text_len = (size_t)text->vmsize;
        return 1;
      #else
        return 0;
      #endif
      }
      /* Only from a single-threaded process (the master, a worker with one
         loop, the job runner): another thread may be running that text. */
      long rusp_text_release(void) {
      #if defined(__APPLE__) && defined(__LP64__)
        if (rusp_text_fd < 0) return 0;
        void *m = mmap((void *)rusp_text_at, rusp_text_len, PROT_READ | PROT_EXEC, MAP_FIXED | MAP_PRIVATE, rusp_text_fd, 0);
        if (m == MAP_FAILED || (uintptr_t)m != rusp_text_at) {
          close(rusp_text_fd);
          rusp_text_fd = -1;
          return -1;
        }
        return 1;
      #else
        return 0;
      #endif
      }

      /* UTC calendar fields of a second, by arithmetic: the first gmtime_r
         (or localtime_r) of a process loads a zone file (~0.85 M
         instructions, a sixth of the master's whole start). Days to a
         civil date as in the proleptic Gregorian calendar; tm_isdst 0. */
      void rusp_gmtime(long t, struct tm *g) {
        long days = t / 86400, rem = t % 86400;
        if (rem < 0) { rem += 86400; days--; }
        memset(g, 0, sizeof *g);
        g->tm_hour = (int)(rem / 3600); g->tm_min = (int)(rem % 3600 / 60); g->tm_sec = (int)(rem % 60);
        g->tm_wday = (int)((days % 7 + 11) % 7); /* (1970-01-01 was a Thursday) */
        long z = days + 719468, era = (z >= 0 ? z : z - 146096) / 146097, doe = z - era * 146097;
        long yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365, doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        long mp = (5 * doy + 2) / 153, d = doy - (153 * mp + 2) / 5 + 1, m = mp < 10 ? mp + 3 : mp - 9, y = yoe + era * 400 + (m <= 2);
        g->tm_year = (int)(y - 1900); g->tm_mon = (int)(m - 1); g->tm_mday = (int)d;
        g->tm_yday = (int)(doy >= 306 ? doy - 306 : doy + 59 + ((y % 4 == 0 && y % 100 != 0) || y % 400 == 0));
      }

      /* The HTTP Date (RFC 1123, GMT) of this second, without libc's zone
         set-up (rusp_gmtime): Time#httpdate paid it on each worker's first
         answer. */
      static const char *const rusp_wday[] = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
      static const char *const rusp_mon[] = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
      const char *rusp_http_date(void) {
        static char out[40];
        time_t t = time(NULL);
        struct tm g;
        rusp_gmtime((long)t, &g);
        snprintf(out, sizeof out, "%s, %02d %s %04d %02d:%02d:%02d GMT", rusp_wday[g.tm_wday], g.tm_mday, rusp_mon[g.tm_mon],
                 g.tm_year + 1900, g.tm_hour, g.tm_min, g.tm_sec);
        return out;
      }

      long rusp_now_ms(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }

      /* Microseconds of the monotonic clock: statement timings (DB.sql_ran)
         without a Time object per statement. */
      long rusp_now_us(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (long)ts.tv_sec * 1000000 + ts.tv_nsec / 1000;
      }

      /* Signals, handled in C: TERM/INT ask for a graceful stop, HUP for a
         zero-downtime reload, PIPE is ignored. The handlers only set a
         flag the loops read. (A Ruby `trap` anywhere in the program makes
         Spinel assume Ruby may run during any C call, so it copies every
         String it hands to C -- the whole output buffer on every write.) */
      #include <signal.h>
      static volatile sig_atomic_t rusp_sig_stop_v = 0, rusp_sig_reload_v = 0;
      static void rusp_on_stop(int s) { (void)s; rusp_sig_stop_v = 1; }
      static void rusp_on_reload(int s) { (void)s; rusp_sig_reload_v = 1; }
      long rusp_signals_install(void) {
        struct sigaction sa; memset(&sa, 0, sizeof sa); sigemptyset(&sa.sa_mask);
        sa.sa_handler = rusp_on_stop;
        sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL);
        sa.sa_handler = rusp_on_reload; sigaction(SIGHUP, &sa, NULL);
        sa.sa_handler = SIG_IGN; sigaction(SIGPIPE, &sa, NULL);
        return 0;
      }
      long rusp_sig_stop(void) { return rusp_sig_stop_v; }
      long rusp_sig_reload(void) { return rusp_sig_reload_v; }
      long rusp_sig_reload_clear(void) { rusp_sig_reload_v = 0; return 0; }
    C

    ffi_func :rusp_listen, [:str, :long, :long], :long
    ffi_func :rusp_poller, [], :long
    ffi_func :rusp_watch, [:long, :long, :long], :long
    ffi_func :rusp_wait, [:long, :ptr, :long, :long], :long, blocking: true
    ffi_func :rusp_accept, [:long], :long
    ffi_func :rusp_accept_batch, [:long, :long, :ptr, :long], :long
    ffi_func :rusp_read, [:long, :ptr, :long], :long
    ffi_func :rusp_write, [:long, :str, :long, :long], :long
    ffi_func :rusp_writev2, [:long, :str, :long, :long, :str, :long, :long], :long
    ffi_func :rusp_write_all, [:ptr, :long, :str, :long, :ptr], :long
    ffi_func :rusp_close, [:long], :long
    ffi_func :rusp_pending, [:long], :long
    ffi_func :rusp_unsent, [:long], :long
    ffi_func :rusp_getpid, [], :long
    ffi_func :rusp_getppid, [], :long
    ffi_func :rusp_restore_priority, [], :long
    ffi_func :rusp_socketpair, [:ptr], :long
    ffi_func :rusp_peer_ip, [:long], :long
    ffi_func :rusp_rl_create, [], :long
    ffi_func :rusp_lm_iv, [:long], :long
    ffi_func :rusp_lm_iv_set, [:long, :long], :long
    ffi_func :rusp_lm_sv, [:long], :str
    ffi_func :rusp_lm_sv_set, [:long, :str], :long
    ffi_func :rusp_rl_hit, [:long, :long, :long], :long
    ffi_func :rusp_bytes_eq, [:str, :long, :str, :long], :long
    ffi_func :rusp_head_end, [:str, :long, :long], :long
    ffi_func :rusp_head_scan, [:str, :long, :long], :long
    ffi_func :rusp_header_find, [:str, :long, :long, :str, :long], :long
    ffi_func :rusp_head_keep, [:str, :long, :long, :ptr, :long, :long], :long
    ffi_func :rusp_ncpu, [], :long
    ffi_func :rusp_gc_due, [:long], :long
    ffi_func :rusp_gc_request, [], :long
    ffi_func :rusp_gc_floor_kb, [:long], :long
    ffi_func :rusp_gc_policy, [:long, :long], :long
    ffi_func :rusp_text_open, [], :long
    ffi_func :rusp_text_release, [], :long
    ffi_func :rusp_now_ms, [], :long
    ffi_func :rusp_http_date, [], :str
    ffi_func :rusp_now_us, [], :long
    ffi_func :rusp_waited_us, [], :long
    ffi_func :rusp_malloc_release, [], :long
    ffi_func :rusp_signals_install, [], :long
    ffi_func :rusp_sig_stop, [], :long
    ffi_func :rusp_sig_reload, [], :long
    ffi_func :rusp_sig_reload_clear, [], :long
    ffi_func :rusp_wait_ev, [:long, :long, :long], :long, blocking: true
    ffi_func :rusp_ev, [:long], :long
    ffi_func :rusp_read_bin, [:long, :long], :binstr
    ffi_func :rusp_read_res, [], :long
    ffi_func :rusp_interpreted, [], :long

    # True under an interpreter (`rusp server` on Fluxpinel): buffers then
    # stay on the C side (rusp_wait_ev, rusp_read_bin). Compiled: false.
    INTERPRETED = Native.rusp_interpreted == 1
    # RUSP_TEXT_RELEASE=1 (off by default): drop the text pages a process
    # touched once (rusp_text_release) -- a worker when its loop starts and
    # when it goes quiet, the master once its workers run, the job runner
    # when it starts.
    TEXT_RELEASE = ENV["RUSP_TEXT_RELEASE"] == "1" && !INTERPRETED
  end
end
