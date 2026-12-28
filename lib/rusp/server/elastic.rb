# Elastic workers: load goes to as few worker processes as it needs.
#
# On a many-core machine an event loop that is kept busy is far cheaper per
# request than several that are each mostly idle: every wake-up from
# kevent/epoll costs a context switch and a syscall that a busy loop
# amortizes over many events, a sleeping core runs at a low clock and loses
# its caches, and concurrent socket syscalls from many cores contend in the
# kernel. Measured on an 8-core M2 with the hello app (64 keep-alive
# connections): one worker answers 133k req/s at 7.1 µs of CPU each, eight
# workers 114k req/s at 14.6 µs; a 1,000-subscriber fan-out delivers 765k
# messages/s from one worker and 220k-490k from eight. But one loop cannot
# use more than one core: pipelined, one worker tops out at 1.15M req/s,
# two reach 1.69M.
#
# So the workers share a small board in memory the master maps before it
# forks (Elastic.setup):
#
# * Each worker publishes, ten times a second, its CPU load, its HTTP and
#   WebSocket connection counts and a work counter (requests, WebSocket
#   messages, deliveries).
# * The first live worker decides how many workers are *active* (K,
#   starting at 1); if it dies the next one takes over.
#   When every active worker has been saturated for 0.3 s it adds one
#   (twice as many as last time when the last step scaled almost linearly)
#   and checks, 0.6 s later, that the work rate rose by 15% (or by 3% with
#   every active worker still saturated); if it did not (the load generator, the
#   network or the kernel is the limit, not the loop) it goes back and
#   waits before trying again (5 s, doubling to 30 s; at once when the rate
#   moves by a third, a different load). When the active
#   workers could carry their load with one fewer for two seconds, it
#   removes one.
# * Only active workers accept connections (the others take their
#   listener out of their poller). A worker whose loop has not turned for
#   half a second (one long request, a blocking call) does not count: the
#   next one accepts until it is back. A worker with 16,384 WebSockets is
#   full: the next one accepts instead, so a crash never takes more than
#   that many sockets down at once, and sockets that connect while idle
#   and get busy later cannot all pile onto one process.
# * HTTP keep-alive connections move between workers while idle (no
#   partial request read, no response pending): the descriptor is passed
#   to the other worker over a Unix socket (SCM_RIGHTS) and closed here;
#   whatever the client sends next waits in the socket for the new owner.
#   An inactive worker hands its HTTP connections to the active ones, and
#   active workers even out their HTTP connections between them. WebSockets
#   (channel state lives in the process) stay where they are.
#
# Fault tolerance is unchanged: every worker is still a supervised
# process; a dead worker's slot is not alive, so the others take over its
# role at once (the master's notice of the death wakes them), and
# descriptors in flight to it wait in its inbox for its successor.
#
#   RUSP_ELASTIC=0         off: every worker accepts, as before
#   RUSP_ELASTIC_ACTIVE=n  n workers always active (no controller)
#   RUSP_WORKER_SOCKETS=n  WebSockets that make a worker full (16384)
#   RUSP_ELASTIC_LOG=1     log every change
module Rusp
  module ElasticNative
    ffi_source <<~C
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <sys/uio.h>
      #include <sys/mman.h>
      #include <sys/time.h>
      #include <sys/resource.h>
      #include <unistd.h>
      #include <fcntl.h>
      #include <errno.h>
      #include <string.h>
      #include <stdint.h>
      #include <time.h>

      /* want: the workers the controller is about to use (on-demand workers
         are forked up to it ahead of the probe that activates them). */
      /* A handed-off upgrade request travels in one datagram; macOS caps a
         local datagram at 2,048 bytes (net.local.dgram.maxdgram). */
      #define RUSP_EL_WS_MAX 2000
      typedef struct { int32_t active, epoch, nworkers, want; uint32_t pad[12]; } rusp_el_hdr;
      /* cpu: the share of the wall clock the worker ran on a core (permille);
         load - cpu is time it was ready to run but had none (starved). */
      /* drained: when the worker last found its inbox empty (rusp_el_now_ns
         taken just before the receive that came back empty). idle: the
         worker holds nothing and blocks until a connection (rusp_el_fresh). */
      typedef struct { int32_t load, ws, http, accepting; int64_t work; int32_t in_r, in_w; int64_t beat; int32_t cpu; int32_t conns, listening; int32_t idle; int64_t drained; } rusp_el_w;

      intptr_t rusp_el_create(intptr_t nworkers, intptr_t active) {
        size_t total = sizeof(rusp_el_hdr) + sizeof(rusp_el_w) * (size_t)nworkers;
        void *p = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) return 0;
        memset(p, 0, total);
        rusp_el_hdr *h = p;
        h->active = (int32_t)(active < 1 ? 1 : active > nworkers ? nworkers : active); h->nworkers = (int32_t)nworkers;
        for (intptr_t i = 0; i < nworkers; i++) {
          rusp_el_w *w = (rusp_el_w *)((char *)p + sizeof(rusp_el_hdr)) + i;
          int sv[2];
          w->in_r = w->in_w = -1;
          if (socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) == 0) {
            for (int k = 0; k < 2; k++) { fcntl(sv[k], F_SETFL, O_NONBLOCK); fcntl(sv[k], F_SETFD, FD_CLOEXEC); }
            int sz = 256 * 1024;
            setsockopt(sv[0], SOL_SOCKET, SO_RCVBUF, &sz, sizeof sz);
            setsockopt(sv[1], SOL_SOCKET, SO_SNDBUF, &sz, sizeof sz);
            w->in_r = sv[0]; w->in_w = sv[1];
          }
        }
        return (intptr_t)(intptr_t)p;
      }
      static rusp_el_hdr *rusp_el_h(intptr_t b) { return (rusp_el_hdr *)(intptr_t)b; }
      static rusp_el_w *rusp_el_wk(intptr_t b, intptr_t i) {
        return (rusp_el_w *)((char *)(intptr_t)b + sizeof(rusp_el_hdr)) + i;
      }
      intptr_t rusp_el_active(intptr_t b) { return __atomic_load_n(&rusp_el_h(b)->active, __ATOMIC_ACQUIRE); }
      intptr_t rusp_el_want(intptr_t b) { return __atomic_load_n(&rusp_el_h(b)->want, __ATOMIC_ACQUIRE); }
      intptr_t rusp_el_set_want(intptr_t b, intptr_t n) { __atomic_store_n(&rusp_el_h(b)->want, (int32_t)n, __ATOMIC_RELEASE); return 0; }
      intptr_t rusp_el_epoch(intptr_t b) { return __atomic_load_n(&rusp_el_h(b)->epoch, __ATOMIC_ACQUIRE); }
      intptr_t rusp_el_set_active(intptr_t b, intptr_t k) {
        __atomic_store_n(&rusp_el_h(b)->active, (int32_t)k, __ATOMIC_RELEASE);
        __atomic_add_fetch(&rusp_el_h(b)->epoch, 1, __ATOMIC_ACQ_REL);
        return 0;
      }
      intptr_t rusp_el_publish(intptr_t b, intptr_t i, intptr_t load, intptr_t ws, intptr_t http, intptr_t work) {
        rusp_el_w *w = rusp_el_wk(b, i);
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        __atomic_store_n(&w->beat, (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000, __ATOMIC_RELEASE);
        __atomic_store_n(&w->load, (int32_t)load, __ATOMIC_RELAXED);
        __atomic_store_n(&w->ws, (int32_t)ws, __ATOMIC_RELAXED);
        __atomic_store_n(&w->http, (int32_t)http, __ATOMIC_RELAXED);
        __atomic_store_n(&w->work, (int64_t)work, __ATOMIC_RELEASE);
        return 0;
      }
      intptr_t rusp_el_add_http(intptr_t b, intptr_t i, intptr_t n) {
        __atomic_add_fetch(&rusp_el_wk(b, i)->http, (int32_t)n, __ATOMIC_RELAXED); return 0;
      }
      intptr_t rusp_el_add_ws(intptr_t b, intptr_t i, intptr_t n) {
        __atomic_add_fetch(&rusp_el_wk(b, i)->ws, (int32_t)n, __ATOMIC_RELAXED); return 0;
      }
      /* A monotonic clock in nanoseconds, the same in every process. */
      intptr_t rusp_el_now_ns(void) {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC_RAW, &t);
        return (intptr_t)t.tv_sec * ((intptr_t)1000000000) + t.tv_nsec;
      }
      /* Descriptors passed to worker i before `ns` have reached it: it has
         since found its inbox empty. */
      intptr_t rusp_el_received(intptr_t b, intptr_t i, intptr_t ns) {
        return __atomic_load_n(&rusp_el_wk(b, i)->drained, __ATOMIC_ACQUIRE) > (int64_t)ns;
      }
      intptr_t rusp_el_load(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->load, __ATOMIC_RELAXED); }
      intptr_t rusp_el_set_cpu(intptr_t b, intptr_t i, intptr_t v) { __atomic_store_n(&rusp_el_wk(b, i)->cpu, (int32_t)v, __ATOMIC_RELAXED); return 0; }
      intptr_t rusp_el_cpu(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->cpu, __ATOMIC_RELAXED); }
      intptr_t rusp_el_ws(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->ws, __ATOMIC_RELAXED); }
      intptr_t rusp_el_http(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->http, __ATOMIC_RELAXED); }
      /* Accept balance: publishes worker me's open connections (HTTP and
         WebSocket) and answers 1 while they are at most the mean over the
         workers in mask (bit j: worker j accepts) plus a slack of
         max(4, mean/32); 0 when this worker should let the others take
         the next connections. A worker alone in mask always may. */
      intptr_t rusp_el_conns(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->conns, __ATOMIC_RELAXED); }
      /* How many more connections worker me may take before it passes the
         mean of the workers in mask plus the slack (publishes its count);
         64 when it is alone in mask. */
      intptr_t rusp_el_set_listening(intptr_t b, intptr_t i, intptr_t v) {
        __atomic_store_n(&rusp_el_wk(b, i)->listening, (int32_t)v, __ATOMIC_RELEASE); return 0;
      }
      /* Workers in mask other than me that are on the listener now. */
      intptr_t rusp_el_others_listening(intptr_t b, intptr_t mask, intptr_t me) {
        intptr_t n = 0;
        for (intptr_t j = 0; j < 62; j++)
          if (j != me && ((mask >> j) & 1) && __atomic_load_n(&rusp_el_wk(b, j)->listening, __ATOMIC_ACQUIRE)) n++;
        return n;
      }
      intptr_t rusp_el_room(intptr_t b, intptr_t me, intptr_t mine, intptr_t mask) {
        __atomic_store_n(&rusp_el_wk(b, me)->conns, (int32_t)mine, __ATOMIC_RELAXED);
        intptr_t n = 0, sum = 0;
        for (intptr_t j = 0; j < 62; j++) {
          if (!((mask >> j) & 1)) continue;
          n++;
          sum += j == me ? mine : __atomic_load_n(&rusp_el_wk(b, j)->conns, __ATOMIC_RELAXED);
        }
        if (n < 2) return 64;
        intptr_t mean = sum / n, slack = mean / 32;
        if (slack < 4) slack = 4;
        return mean + slack - mine;
      }
      intptr_t rusp_el_gate(intptr_t b, intptr_t me, intptr_t mine, intptr_t mask) {
        __atomic_store_n(&rusp_el_wk(b, me)->conns, (int32_t)mine, __ATOMIC_RELAXED);
        intptr_t n = 0, sum = 0;
        for (intptr_t j = 0; j < 62; j++) {
          if (!((mask >> j) & 1)) continue;
          n++;
          sum += j == me ? mine : __atomic_load_n(&rusp_el_wk(b, j)->conns, __ATOMIC_RELAXED);
        }
        if (n < 2) return 1;
        intptr_t mean = sum / n, slack = mean / 32;
        if (slack < 4) slack = 4;
        return mine <= mean + slack ? 1 : 0;
      }
      intptr_t rusp_el_work(intptr_t b, intptr_t i) { return (intptr_t)__atomic_load_n(&rusp_el_wk(b, i)->work, __ATOMIC_ACQUIRE); }
      intptr_t rusp_el_set_accepting(intptr_t b, intptr_t i, intptr_t v) {
        __atomic_store_n(&rusp_el_wk(b, i)->accepting, (int32_t)v, __ATOMIC_RELEASE); return 0;
      }
      intptr_t rusp_el_accepting(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->accepting, __ATOMIC_ACQUIRE); }
      intptr_t rusp_el_inbox(intptr_t b, intptr_t i) { return rusp_el_wk(b, i)->in_r; }
      /* Is worker i's loop turning? (It published within the last `ms`.) A
         worker stuck in a long request or a blocking call is not. */
      intptr_t rusp_el_set_idle(intptr_t b, intptr_t i, intptr_t v) {
        __atomic_store_n(&rusp_el_wk(b, i)->idle, (int32_t)v, __ATOMIC_RELEASE); return 0;
      }
      intptr_t rusp_el_fresh(intptr_t b, intptr_t i, intptr_t ms) {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        int64_t now = (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
        int64_t beat = __atomic_load_n(&rusp_el_wk(b, i)->beat, __ATOMIC_ACQUIRE);
        /* An idle worker (no connection, nothing to do) blocks until one
           comes and stops beating: it is waiting, not stuck. */
        if (beat != 0 && __atomic_load_n(&rusp_el_wk(b, i)->idle, __ATOMIC_ACQUIRE)) return 1;
        return beat != 0 && now - beat <= ms;
      }

      /* Passes up to n descriptors (int32 each, in fds) to worker i's inbox
         in one datagram; answers how many were sent (0: no room, try later). */
      /* Wakes worker i: a datagram without descriptors in its inbox (it
         looks at the board again, EventLoop#el_receive). */
      intptr_t rusp_el_poke(intptr_t b, intptr_t i) {
        int s = rusp_el_wk(b, i)->in_w;
        if (s < 0) return 0;
        char one = 'W';
        return send(s, &one, 1, MSG_DONTWAIT) == 1 ? 1 : 0;
      }
      intptr_t rusp_el_send_fds(intptr_t b, intptr_t i, void *fds, intptr_t n) {
        int s = rusp_el_wk(b, i)->in_w;
        if (s < 0 || n <= 0) return 0;
        if (n > 64) n = 64;
        char ctl[CMSG_SPACE(sizeof(int) * 64)];
        memset(ctl, 0, sizeof ctl);
        char one = 'F';
        struct iovec iov = { &one, 1 };
        struct msghdr m; memset(&m, 0, sizeof m);
        m.msg_iov = &iov; m.msg_iovlen = 1;
        m.msg_control = ctl; m.msg_controllen = CMSG_SPACE(sizeof(int) * n);
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int) * n);
        memcpy(CMSG_DATA(c), fds, sizeof(int) * n);
        return sendmsg(s, &m, 0) < 0 ? 0 : n;
      }

      /* Descriptors waiting in inbox socket s, up to max (into out, int32
         each); 0 when none. */
      /* A WebSocket upgrade handed to worker i (EventLoop#ws_hand_off): one
         datagram, 'W' and the bytes read from the socket so far, with the
         socket attached. 1 sent; 0 not (no room, or more than a datagram
         takes): the caller keeps the connection. */
      intptr_t rusp_el_send_ws(intptr_t b, intptr_t i, intptr_t fd, const char *s, intptr_t len) {
        int sock = rusp_el_wk(b, i)->in_w;
        if (sock < 0 || len <= 0 || len > RUSP_EL_WS_MAX) return 0;
        char ctl[CMSG_SPACE(sizeof(int))];
        memset(ctl, 0, sizeof ctl);
        char tag = 'W';
        struct iovec iov[2] = { { &tag, 1 }, { (void *)s, (size_t)len } };
        struct msghdr m; memset(&m, 0, sizeof m);
        m.msg_iov = iov; m.msg_iovlen = 2;
        m.msg_control = ctl; m.msg_controllen = sizeof ctl;
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int));
        int f = (int)fd;
        memcpy(CMSG_DATA(c), &f, sizeof f);
        return sendmsg(sock, &m, 0) < 0 ? 0 : 1;
      }

      /* The bytes of the last 'W' datagram rusp_el_recv_fds took (-1: the
         last one was not a hand-off), copied into out by rusp_el_ws_take. */
      static char rusp_el_wbytes[RUSP_EL_WS_MAX];
      static intptr_t rusp_el_wlen = -1;
      intptr_t rusp_el_ws_len(void) { return rusp_el_wlen; }
      intptr_t rusp_el_ws_take(void *out) {
        if (rusp_el_wlen > 0) memcpy(out, rusp_el_wbytes, (size_t)rusp_el_wlen);
        return rusp_el_wlen;
      }

      /* When the last receive began (rusp_el_drained publishes it once a
         receive comes back empty). */
      static intptr_t rusp_el_try_ns = 0;
      intptr_t rusp_el_drained(intptr_t b, intptr_t i) {
        __atomic_store_n(&rusp_el_wk(b, i)->drained, (int64_t)rusp_el_try_ns, __ATOMIC_RELEASE);
        return 0;
      }

      intptr_t rusp_el_recv_fds(intptr_t s, void *out, intptr_t max) {
        if (max > 64) max = 64;
        char ctl[CMSG_SPACE(sizeof(int) * 64)];
        char buf[1 + RUSP_EL_WS_MAX];
        struct iovec iov = { buf, sizeof buf };
        struct msghdr m; memset(&m, 0, sizeof m);
        m.msg_iov = &iov; m.msg_iovlen = 1;
        m.msg_control = ctl; m.msg_controllen = sizeof ctl;
        rusp_el_wlen = -1;
        rusp_el_try_ns = rusp_el_now_ns();
        ssize_t got = recvmsg((int)s, &m, 0);
        if (got < 0) return 0;
        if (got >= 1 && buf[0] == 'W') {
          rusp_el_wlen = (intptr_t)got - 1;
          memcpy(rusp_el_wbytes, buf + 1, (size_t)rusp_el_wlen);
        }
        intptr_t n = 0;
        for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
          if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) continue;
          intptr_t k = (intptr_t)((c->cmsg_len - CMSG_LEN(0)) / sizeof(int));
          int *fd = (int *)CMSG_DATA(c);
          for (intptr_t j = 0; j < k; j++) {
            if (n < max) {
              /* (non-blocking already: O_NONBLOCK belongs to the open
                 socket, which every sender set; close-on-exec is the
                 descriptor's own) */
              fcntl(fd[j], F_SETFD, FD_CLOEXEC);
              ((int32_t *)out)[n++] = fd[j];
            } else {
              close(fd[j]);
            }
          }
        }
        return n == 0 ? -1 : n; /* -1: a datagram without descriptors */
      }

      /* The same send and receive for an interpreter (rusp server on
         Fluxpinel), whose FFI passes no buffer to C: the descriptors stay
         in this array, set and read one at a time. The compiled build
         passes its IO::Buffer as before. */
      static int32_t rusp_el_fd_io[64];
      intptr_t rusp_el_fd_at(intptr_t k) { return k >= 0 && k < 64 ? rusp_el_fd_io[k] : -1; }
      intptr_t rusp_el_fd_put(intptr_t k, intptr_t fd) {
        if (k >= 0 && k < 64) rusp_el_fd_io[k] = (int32_t)fd;
        return 0;
      }
      intptr_t rusp_el_send_fds_c(intptr_t b, intptr_t i, intptr_t n) { return rusp_el_send_fds(b, i, rusp_el_fd_io, n); }
      intptr_t rusp_el_recv_fds_c(intptr_t s, intptr_t max) { return rusp_el_recv_fds(s, rusp_el_fd_io, max); }

      /* CPU time this process has used (user + system), in microseconds. */
      intptr_t rusp_cpu_us(void) {
        struct rusage ru;
        if (getrusage(RUSAGE_SELF, &ru) != 0) return 0;
        return (intptr_t)(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) * ((intptr_t)1000000) + ru.ru_utime.tv_usec + ru.ru_stime.tv_usec;
      }
    C

    ffi_func :rusp_el_create, [:long, :long], :long
    ffi_func :rusp_el_active, [:long], :long
    ffi_func :rusp_el_want, [:long], :long
    ffi_func :rusp_el_set_want, [:long, :long], :long
    ffi_func :rusp_el_epoch, [:long], :long
    ffi_func :rusp_el_set_active, [:long, :long], :long
    ffi_func :rusp_el_publish, [:long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_el_add_http, [:long, :long, :long], :long
    ffi_func :rusp_el_add_ws, [:long, :long, :long], :long
    ffi_func :rusp_el_now_ns, [], :long
    ffi_func :rusp_el_received, [:long, :long, :long], :long
    ffi_func :rusp_el_drained, [:long, :long], :long
    ffi_func :rusp_el_load, [:long, :long], :long
    ffi_func :rusp_el_set_cpu, [:long, :long, :long], :long
    ffi_func :rusp_el_gate, [:long, :long, :long, :long], :long
    ffi_func :rusp_el_room, [:long, :long, :long, :long], :long
    ffi_func :rusp_el_poke, [:long, :long], :long
    ffi_func :rusp_el_set_listening, [:long, :long, :long], :long
    ffi_func :rusp_el_others_listening, [:long, :long, :long], :long
    ffi_func :rusp_el_conns, [:long, :long], :long
    ffi_func :rusp_el_cpu, [:long, :long], :long
    ffi_func :rusp_el_ws, [:long, :long], :long
    ffi_func :rusp_el_http, [:long, :long], :long
    ffi_func :rusp_el_work, [:long, :long], :long
    ffi_func :rusp_el_set_accepting, [:long, :long, :long], :long
    ffi_func :rusp_el_accepting, [:long, :long], :long
    ffi_func :rusp_el_inbox, [:long, :long], :long
    ffi_func :rusp_el_fresh, [:long, :long, :long], :long
    ffi_func :rusp_el_set_idle, [:long, :long, :long], :long
    ffi_func :rusp_el_send_fds, [:long, :long, :ptr, :long], :long
    ffi_func :rusp_el_recv_fds, [:long, :ptr, :long], :long
    ffi_func :rusp_el_send_ws, [:long, :long, :long, :str, :long], :long
    ffi_func :rusp_el_ws_len, [], :long
    ffi_func :rusp_el_ws_take, [:ptr], :long
    ffi_func :rusp_el_fd_at, [:long], :long
    ffi_func :rusp_el_fd_put, [:long, :long], :long
    ffi_func :rusp_el_send_fds_c, [:long, :long, :long], :long
    ffi_func :rusp_el_recv_fds_c, [:long, :long], :long
    ffi_func :rusp_cpu_us, [], :long
  end

  $rusp_el_base = 0 # the board (0: elastic workers off)
  $rusp_el_workers = 0
  $rusp_el_pinned = false # RUSP_ELASTIC_ACTIVE: the controller leaves K alone
  $rusp_el_static = false # RUSP_ELASTIC=0: every worker accepts, nothing moves; the board balances accepts

  module Elastic
    SATURATED = 850 # permille of a core: a loop with no headroom left
    # WebSockets per worker before the next one accepts (RUSP_WORKER_SOCKETS).
    WS_FULL = (ENV["RUSP_WORKER_SOCKETS"] || "16384").to_i
    # HTTP connections per worker before the next one accepts
    # (RUSP_WORKER_HTTP). Idle keep-alive connections cost every worker the
    # same, but piled onto the few active ones (50,000 opened while the
    # server was idle all landed on worker 0) they had to be passed to the
    # others by the tens of thousands once the load came, SCM_RIGHTS
    # datagrams and kevent registrations by the thousand per tick; past
    # this many, connections spread as they arrive instead.
    HTTP_FULL = (ENV["RUSP_WORKER_HTTP"] || "2048").to_i
    # Connections one worker passes per tick when evening out (a large
    # imbalance is worked off over a few ticks, not in one burst).
    MOVE_MAX = 256
    # Open connections per active worker past which more workers accept:
    # a few busy loops are cheaper than many idle ones, but thousands of
    # connections keep every loop busy, and they stay where they were
    # accepted (10,000 opened while one worker was active filled workers
    # 0-4 up to HTTP_FULL and left the rest empty).
    SPREAD_AT = (ENV["RUSP_WORKER_SPREAD"] || "512").to_i

    # WebSockets spread over the first this-many workers, kept even at the
    # upgrade (EventLoop#ws_target); they all accept and stay forked while
    # any socket is open (RUSP_WS_WORKERS; 1 = all on the worker that
    # accepted them, as before).
    WS_WORKERS = (ENV["RUSP_WS_WORKERS"] || "4").to_i

    #: () -> Integer
    def self.ws_workers
      k = WS_WORKERS
      n = $rusp_el_workers
      k = n if k > n
      k < 1 ? 1 : k
    end

    # Does any worker hold a WebSocket?
    #: (Integer) -> bool
    def self.ws_open?(base)
      j = 0
      while j < $rusp_el_workers
        return true if ElasticNative.rusp_el_ws(base, j) > 0
        j += 1
      end
      false
    end

    #: (Integer) -> void
    def self.setup(workers)
      return if workers <= 1
      # RUSP_ELASTIC_ACTIVE=n pins the number of active workers.
      pinned = (ENV["RUSP_ELASTIC_ACTIVE"] || "0").to_i
      # RUSP_ELASTIC=0: every worker active (no controller) and no
      # connection hand-off; the board is still there so that accepts
      # stay even (Elastic gate).
      static = ENV["RUSP_ELASTIC"] == "0"
      pinned = workers if static
      $rusp_el_static = static
      base = ElasticNative.rusp_el_create(workers, pinned > 0 ? pinned : 1)
      return if base == 0
      $rusp_el_base = base
      $rusp_el_workers = workers
      $rusp_el_pinned = pinned > 0
    end

    #: () -> bool
    def self.enabled?
      $rusp_el_base != 0
    end

    # Bit j set: worker j is alive.
    #: () -> Integer
    def self.alive_mask
      hub = $rusp_hub_base
      return 0 if hub == 0
      m = 0
      j = 0
      while j < $rusp_el_workers
        m |= (1 << j) if CableNative.rusp_hub_alive(hub, j) == 1
        j += 1
      end
      m
    end

    # The first available worker: it runs ElasticControl.
    #: () -> Integer
    def self.leader
      base = $rusp_el_base
      j = 0
      while j < $rusp_el_workers
        return j if Elastic.available?(base, j)
        j += 1
      end
      -1
    end

    # Worker j is alive and its loop is turning: a worker busy in one long
    # request (or blocked in a call) for STUCK_MS stops counting, so the
    # next one accepts in its place until it is back.
    STUCK_MS = 500

    #: (Integer, Integer) -> bool
    def self.available?(base, j)
      hub = $rusp_hub_base
      return false if hub != 0 && CableNative.rusp_hub_alive(hub, j) != 1
      # (Not draining for shutdown or recycling, and its loop is turning.)
      ElasticNative.rusp_el_accepting(base, j) == 1 && ElasticNative.rusp_el_fresh(base, j, STUCK_MS) == 1
    end

    # The workers that take new connections now: the first `active` live
    # ones that are not full; all live ones when every one is full.
    #
    # With WebSockets spread over the first ws_workers (EventLoop#ws_target)
    # those workers all accept while any socket is open, and only HTTP
    # connections count towards SPREAD_AT: a socket that lands on one of
    # them stays, one accepted by any other worker is passed over. Counting
    # the sockets too had all eight workers accepting at 10,000 sockets,
    # and half of them were passed on.
    #: (Integer) -> Array[Integer]
    def self.acceptors(base)
      k = ElasticNative.rusp_el_active(base)
      n = $rusp_el_workers
      wsk = ws_workers
      if k < n
        total = 0
        j = 0
        while j < n
          total += ElasticNative.rusp_el_conns(base, j)
          total -= ElasticNative.rusp_el_ws(base, j) if wsk > 1
          j += 1
        end
        want = (total + SPREAD_AT - 1) / SPREAD_AT
        k = want > n ? n : want if want > k
      end
      k = wsk if wsk > 1 && k < wsk && ws_open?(base)
      hub = $rusp_hub_base
      list = [0]
      list.pop
      j = 0
      while j < n && list.size < k
        if Elastic.available?(base, j) && ElasticNative.rusp_el_ws(base, j) < WS_FULL &&
           ElasticNative.rusp_el_http(base, j) < HTTP_FULL
          list << j
        end
        j += 1
      end
      if list.empty?
        # Every worker is full or stuck: all live ones accept.
        j = 0
        while j < n
          list << j if hub == 0 || CableNative.rusp_hub_alive(hub, j) == 1
          j += 1
        end
      end
      list
    end
  end

  # How many workers are active: run by the first live worker, ten times a
  # second.
  class ElasticControl
    #: (Integer) -> void
    def initialize(workers)
      @workers = workers
      @next = 0
      @last_ms = 0
      @last_work = [0]
      @last_work.pop
      workers.times { @last_work << 0 }
      @rates = [0.0, 0.0, 0.0]
      @sat_ticks = 0
      @low_ticks = 0
      @probing = false
      @probe_until = 0
      @k_before = 1
      @step = 1
      @rate_before = 0.0
      @backoff_ms = 5000
      @backoff_until = 0
      @fail_rate = 0.0 # the work rate when a probe last failed
      @starved = false # the active workers were short of cores when the probe began
      @verbose = ENV["RUSP_ELASTIC_LOG"] == "1"
    end

    #: (Integer) -> void
    def tick(now)
      base = $rusp_el_base
      return if base == 0 || now < @next || $rusp_el_pinned
      @next = now + 100
      hub = $rusp_hub_base
      # The work rate of all workers over the last tick.
      total = 0
      j = 0
      while j < @workers
        w = ElasticNative.rusp_el_work(base, j)
        d = w - @last_work[j]
        total += d if d > 0
        @last_work[j] = w
        j += 1
      end
      dt = now - @last_ms
      @last_ms = now
      return if dt <= 0 || dt > 1000
      @rates.shift
      @rates << total * 1000.0 / dt
      rate = (@rates[0] + @rates[1] + @rates[2]) / 3.0
      k = ElasticNative.rusp_el_active(base)
      live = 0
      j = 0
      while j < @workers
        live += 1 if hub == 0 || CableNative.rusp_hub_alive(hub, j) == 1
        j += 1
      end
      acc = Elastic.acceptors(base)
      sat = !acc.empty?
      sum = 0
      ws = 0
      http = 0
      cpu = 0
      acc.each do |a|
        l = ElasticNative.rusp_el_load(base, a)
        sum += l
        cpu += ElasticNative.rusp_el_cpu(base, a)
        sat = false if l < Elastic::SATURATED
        ws += ElasticNative.rusp_el_ws(base, a)
        http += ElasticNative.rusp_el_http(base, a)
      end
      if @probing
        return if now < @probe_until
        @probing = false
        # More workers paid off, or the load is WebSockets (they do not
        # move, so only new ones can use the added worker): keep it.
        # (Or the rate rose a little and every active worker is still
        # saturated: the added one is carrying its share.)
        added = k - @k_before
        # Kept when the rate rose by 15% (3% with every active worker still
        # saturated). When the machine's other work was taking the cores
        # the active workers needed (starved, below), the added worker is
        # kept unless the rate fell: a rate measured on a crowded machine
        # moves by more than the gain, and taking the connections back
        # stalls them twice (the tail latency).
        # So is a probe that moved many connections (128 or more): taking
        # them back stalls each of them until its old worker reads it, at
        # every back-off period (the p99 of the 256- and 1,000-connection
        # cells); the active workers' low load retires it later if it was
        # not needed.
        if rate >= @rate_before * 1.15 || (rate >= @rate_before * 1.03 && sat) || ws > http ||
           ((@starved || http >= 128) && rate >= @rate_before * 0.95)
          @backoff_ms = 5000
          # Close to linear (a CPU-bound app): next time add twice as many,
          # so eight cores are reached in three steps, not seven.
          linear = @k_before > 0 && rate >= @rate_before * (1.0 + 0.7 * added / @k_before)
          @step = linear ? @step * 2 : 1
          @sat_ticks = sat ? 2 : 0 # still saturated: the next step comes at once
        else
          set(@k_before)
          @backoff_until = now + @backoff_ms
          @backoff_ms = [@backoff_ms * 2, 30_000].min
          @fail_rate = @rate_before
          @step = 1
          @sat_ticks = 0
        end
        @low_ticks = 0
        return
      end
      @sat_ticks = sat ? @sat_ticks + 1 : 0
      # A different load (the rate moved by a third since the failed probe:
      # say pipelined requests after single ones) deserves a fresh look.
      if @backoff_until > now && @fail_rate > 0 && (rate > @fail_rate * 1.33 || rate < @fail_rate * 0.67)
        @backoff_until = 0
        @backoff_ms = 5000
      end
      if @sat_ticks >= 3 && k < live && now >= @backoff_until
        # Starved: the active loops were ready to run for a fifth of the
        # wall clock longer than they ran (another process had the core).
        @starved = !acc.empty? && sum - cpu > 200 * acc.size
        @rate_before = rate
        @k_before = k
        @probing = true
        @probe_until = now + 400
        @sat_ticks = 0
        # A loop saturated by heavy requests (20 us or more of loop time
        # per unit of work: a page, a query), or by 512 connections or more,
        # is far from what the cores can do: the first step goes to every
        # worker, not two (the probe still takes them back if the rate
        # does not follow).
        cost = rate > 0 ? sum * 1000.0 / rate : 0.0
        @step = @workers - 1 if k == 1 && @step == 1 && (cost >= 20.0 || http >= 512)
        n = k + @step
        n = @workers if n > @workers
        target = n
        n = live if n > live
        set(n)
        # On-demand workers not running yet are forked up to the target
        # now (Supervisor#on_demand_tick), not after the probe.
        ElasticNative.rusp_el_set_want(base, target)
        return
      end
      @low_ticks = k > 1 && sum < (k - 1) * 500 ? @low_ticks + 1 : 0
      if @low_ticks >= 20
        @low_ticks = 0
        set(k - 1)
      end
    end

    #: (Integer) -> void
    def set(k)
      k = 1 if k < 1
      k = @workers if k > @workers
      base = $rusp_el_base
      Rusp.log("elastic: #{k} active worker(s) (rate #{@rates.sum.to_i / 3}/s)") if @verbose
      ElasticNative.rusp_el_set_active(base, k)
      ElasticNative.rusp_el_set_want(base, k)
      # Wake every worker so it takes its new role now, not at its next tick.
      hub = $rusp_hub_base
      return if hub == 0
      j = 0
      while j < @workers
        CableNative.rusp_hub_wake(hub, j) if CableNative.rusp_hub_alive(hub, j) == 1
        j += 1
      end
    end
  end
end
