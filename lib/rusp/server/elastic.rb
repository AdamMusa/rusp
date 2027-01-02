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
#   moves by a third, a different load). A loop that waited for a core
#   for 30% of the wall clock with work to do (the machine's other
#   processes have the cores) counts as saturated, and a single such loop
#   steps straight to every worker: each process is one more share of
#   the cores. When the active workers could carry their load with one
#   fewer for two seconds (and are not starved), it removes one.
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
    ffi_source <<-C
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
      #ifdef __APPLE__
      #include <sys/event.h>
      #elif defined(__linux__)
      #include <sys/epoll.h>
      #endif

      /* want: the workers the controller is about to use (on-demand workers
         are forked up to it ahead of the probe that activates them). */
      /* A handed-off upgrade request travels in one datagram; macOS caps a
         local datagram at 2,048 bytes (net.local.dgram.maxdgram). */
      #define RUSP_EL_WS_MAX 2000
      typedef struct { int32_t active, epoch, nworkers, want; uint32_t pad[12]; } rusp_el_hdr;
      /* cpu: the share of the wall clock the worker ran on a core (permille);
         run: the share it was ready to run and had no core (the kernel's
         runnable time, waking from kevent/epoll included). */
      /* drained: when the worker last found its inbox empty (rusp_el_now_ns
         taken just before the receive that came back empty). idle: the
         worker holds nothing and blocks until a connection (rusp_el_fresh). */
      typedef struct { int32_t load, ws, http, accepting; int64_t work; int32_t in_r, in_w; int64_t beat; int32_t cpu; int32_t conns, listening, run; int32_t idle; int64_t drained;
        /* pass: the loop's own clock word, stored by rusp_wait (native.rb)
           around every wait for events: (monotonic microseconds << 1) | 1
           while it waits, | 0 from the moment the wait returns. prog: its
           reads and writes of sockets so far (rusp_read, rusp_write). pid:
           the process in this slot now (a successor has another). room:
           the descriptors it can still take from others, plus one (0: not
           published yet), rusp_el_set_room. parked: its requests parked
           right now (waiting on the database or a timer), rusp_el_set_parked.
           slow: until when (monotonic microseconds) its loop counts as one
           that has had a pass of SH_LONG_US or more (one long request),
           rusp_el_set_slow: the others take its waiting requests as they
           would in RUSP_SHARED_CONNECTIONS=eager (rusp_sh_stuck). */
        int64_t pass, prog; int32_t pid; int32_t room; int32_t parked; int32_t inflight; int64_t slow;
        /* ph: the loop's pass times, RUSP_EL_PH buckets (native.rb's
           rusp_pass_count), counted only for a database app that grows
           past one worker per core (ElasticControl). */
        uint32_t ph[48];
        /* Connections passed from worker to worker go in numbered datagrams.
           res[j]: the last datagram from worker j settled here -- taken by
           this worker, or taken back by j (rusp_el_reclaim): whoever moves
           it first, with a compare-and-swap. seq_out[r]: the last one this
           worker sent to worker r. */
        uint32_t res[62]; uint32_t seq_out[62]; } rusp_el_w;
      /* Shared keep-alive connections (EventLoop "Connections another
         worker can serve"): RUSP_SH_PER slots per worker, after the
         workers. word: gen << 32 | owner << 16 | holder << 8 | state;
         state 0 free, 1 idle (nobody is reading or writing it, nothing of
         it is buffered in any process), 2 busy (holder reads, answers or
         writes it). opid: the owner's pid. A holder is told dead by its
         live bit alone: a pid stored beside the word would be written after
         the compare-and-swap that takes the slot, and a reaper reading the
         previous holder's pid in between took the live holder for dead. */
      #define RUSP_SH_PER 256
      #define RUSP_SH_NONE 0xff
      typedef struct { uint64_t word; int64_t last_ms; int32_t opid, pad1; int64_t pad; } rusp_sh_slot;
      static size_t rusp_el_sh_off(intptr_t nworkers) {
        return (sizeof(rusp_el_hdr) + sizeof(rusp_el_w) * (size_t)nworkers + 63) & ~(size_t)63;
      }


      void *rusp_shared_map(const char *tag, size_t n, int *fresh); /* native.rb */
      intptr_t rusp_el_create(intptr_t nworkers, intptr_t active) {
        size_t total = rusp_el_sh_off(nworkers) + sizeof(rusp_sh_slot) * RUSP_SH_PER * (size_t)nworkers;
        int fresh = 1;
        void *p = rusp_shared_map("el", total, &fresh);
        if (!p) return 0;
        if (!fresh) return (intptr_t)(intptr_t)p; /* (the lean master's processes: set up by the first) */
        /* (a new anonymous mapping reads as zeros) */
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
      intptr_t rusp_el_set_run(intptr_t b, intptr_t i, intptr_t v) { __atomic_store_n(&rusp_el_wk(b, i)->run, (int32_t)v, __ATOMIC_RELAXED); return 0; }
      intptr_t rusp_el_run(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->run, __ATOMIC_RELAXED); }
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

      intptr_t rusp_el_set_pid(intptr_t b, intptr_t i, intptr_t pid) { __atomic_store_n(&rusp_el_wk(b, i)->pid, (int32_t)pid, __ATOMIC_RELEASE); return 0; }
      /* Where rusp_wait stores worker i's pass word (Native.rusp_wait_beat). */
      intptr_t rusp_el_pass_addr(intptr_t b, intptr_t i) { return (intptr_t)(intptr_t)&rusp_el_wk(b, i)->pass; }
      intptr_t rusp_el_ph_addr(intptr_t b, intptr_t i) { return (intptr_t)(intptr_t)rusp_el_wk(b, i)->ph; }
      /* The p99 bucket of every worker's passes since the last call (two
         buckets per power of two of microseconds: bucket k >= 1 starts at
         2^((k-1)/2) us, times 1.5 for even k); -1 with fewer than 200. */
      static uint64_t rusp_el_ph_prev[48];
      intptr_t rusp_el_ph_window(intptr_t b) {
        uint64_t d[48], tot = 0;
        intptr_t n = rusp_el_h(b)->nworkers;
        for (int k = 0; k < 48; k++) {
          uint64_t c = 0;
          for (intptr_t j = 0; j < n; j++) c += __atomic_load_n(&rusp_el_wk(b, j)->ph[k], __ATOMIC_RELAXED);
          d[k] = c >= rusp_el_ph_prev[k] ? c - rusp_el_ph_prev[k] : 0;
          rusp_el_ph_prev[k] = c;
          tot += d[k];
        }
        if (tot < 200) return -1;
        uint64_t want = tot - tot / 100, run = 0;
        for (int k = 0; k < 48; k++) { run += d[k]; if (run >= want) return k; }
        return 47;
      }
      intptr_t rusp_el_set_parked(intptr_t b, intptr_t i, intptr_t n) {
        if (b == 0) return 0;
        __atomic_store_n(&rusp_el_wk(b, i)->parked, (int32_t)(n < 0 ? 0 : n), __ATOMIC_RELAXED); return 0;
      }
      intptr_t rusp_el_parked(intptr_t b, intptr_t i) { return __atomic_load_n(&rusp_el_wk(b, i)->parked, __ATOMIC_RELAXED); }
      intptr_t rusp_el_set_room(intptr_t b, intptr_t i, intptr_t v) {
        if (v < 0) v = 0;
        if (v > 0x3fffffff) v = 0x3fffffff;
        __atomic_store_n(&rusp_el_wk(b, i)->room, (int32_t)(v + 1), __ATOMIC_RELAXED); return 0;
      }
      intptr_t rusp_el_fd_room(intptr_t b, intptr_t i) {
        int32_t v = __atomic_load_n(&rusp_el_wk(b, i)->room, __ATOMIC_RELAXED);
        return v == 0 ? 0x3fffffff : (intptr_t)v - 1;
      }
      /* Takes up to want descriptors of worker i's room before sending it
         that many (a compare-and-swap: two senders never promise the same
         room); answers how many it may send. Its own accepts take from it
         too, so the room stays true between the ticks that publish it. */
      intptr_t rusp_el_fd_take(intptr_t b, intptr_t i, intptr_t want) {
        int32_t *p = &rusp_el_wk(b, i)->room;
        int32_t v = __atomic_load_n(p, __ATOMIC_ACQUIRE);
        for (;;) {
          if (v == 0) return want; /* not published yet */
          intptr_t have = (intptr_t)v - 1, got = want < have ? want : have;
          if (got <= 0) return 0;
          if (__atomic_compare_exchange_n(p, &v, (int32_t)(have - got + 1), 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return got;
        }
      }
      /* Room taken and not used (fewer sent than taken). */
      intptr_t rusp_el_fd_give(intptr_t b, intptr_t i, intptr_t n) {
        int32_t *p = &rusp_el_wk(b, i)->room;
        int32_t v = __atomic_load_n(p, __ATOMIC_ACQUIRE);
        while (v != 0 && n > 0 && !__atomic_compare_exchange_n(p, &v, v + (int32_t)n, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {}
        return 0;
      }
      /* Descriptors sent to worker i and not yet received there (n < 0:
         received): what its next published room leaves out. */
      intptr_t rusp_el_inflight_add(intptr_t b, intptr_t i, intptr_t n) {
        int32_t *p = &rusp_el_wk(b, i)->inflight;
        int32_t v = __atomic_add_fetch(p, (int32_t)n, __ATOMIC_ACQ_REL);
        if (v < 0) { __atomic_store_n(p, 0, __ATOMIC_RELAXED); v = 0; }
        return v;
      }

      /* ---- shared connections ---- */
      static rusp_sh_slot *rusp_sh(intptr_t b, intptr_t s) {
        return (rusp_sh_slot *)((char *)(intptr_t)b + rusp_el_sh_off(rusp_el_h(b)->nworkers)) + s;
      }
      #define RUSP_SH_GEN(w) ((uint32_t)((w) >> 32))
      #define RUSP_SH_OWNER(w) ((intptr_t)(((w) >> 16) & 0xff))
      #define RUSP_SH_HOLDER(w) ((intptr_t)(((w) >> 8) & 0xff))
      #define RUSP_SH_STATE(w) ((intptr_t)((w) & 0xff))
      #define RUSP_SH_WORD(g, o, h, st) (((uint64_t)(uint32_t)(g) << 32) | ((uint64_t)(o) << 16) | ((uint64_t)(h) << 8) | (uint64_t)(st))
      static int64_t rusp_sh_now_ms(void) {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        return (int64_t)t.tv_sec * 1000 + t.tv_nsec / 1000000;
      }
      static uint64_t rusp_sh_now_us(void) {
        struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t);
        return (uint64_t)t.tv_sec * 1000000ull + (uint64_t)t.tv_nsec / 1000;
      }
      intptr_t rusp_el_set_slow(intptr_t b, intptr_t i, intptr_t ms) {
        if (b == 0) return 0;
        __atomic_store_n(&rusp_el_wk(b, i)->slow, (int64_t)rusp_sh_now_us() + (int64_t)ms * 1000, __ATOMIC_RELAXED); return 0;
      }
      /* A free slot in worker me's range, taken busy by me as its owner
         (-1: all in use). Only worker me allocates in its range. */
      static intptr_t rusp_sh_cursor = 0;
      intptr_t rusp_sh_alloc(intptr_t b, intptr_t me, intptr_t pid) {
        for (intptr_t k = 0; k < RUSP_SH_PER; k++) {
          intptr_t s = me * RUSP_SH_PER + (rusp_sh_cursor + k) % RUSP_SH_PER;
          rusp_sh_slot *x = rusp_sh(b, s);
          uint64_t w = __atomic_load_n(&x->word, __ATOMIC_ACQUIRE);
          if (RUSP_SH_STATE(w) != 0) continue;
          uint64_t nw = RUSP_SH_WORD(RUSP_SH_GEN(w) + 1, me, me, 2);
          x->opid = (int32_t)pid;
          x->last_ms = rusp_sh_now_ms();
          if (!__atomic_compare_exchange_n(&x->word, &w, nw, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) continue;
          rusp_sh_cursor = (rusp_sh_cursor + k + 1) % RUSP_SH_PER;
          return s;
        }
        return -1;
      }
      intptr_t rusp_sh_gen(intptr_t b, intptr_t s) { return (intptr_t)RUSP_SH_GEN(__atomic_load_n(&rusp_sh(b, s)->word, __ATOMIC_ACQUIRE)); }
      intptr_t rusp_sh_owner(intptr_t b, intptr_t s) { return RUSP_SH_OWNER(__atomic_load_n(&rusp_sh(b, s)->word, __ATOMIC_ACQUIRE)); }
      /* Slots in use on the whole board (the elastic log). */
      intptr_t rusp_sh_used(intptr_t b) {
        intptr_t n = (intptr_t)rusp_el_h(b)->nworkers * RUSP_SH_PER, used = 0;
        for (intptr_t s = 0; s < n; s++) if (RUSP_SH_STATE(__atomic_load_n(&rusp_sh(b, s)->word, __ATOMIC_RELAXED)) != 0) used++;
        return used;
      }
      /* Before anything reads or writes the connection: 1 it is ours (it
         was idle, or we hold it already), 0 another worker holds it, -1 it
         is gone (closed, or handed on unshared). */
      intptr_t rusp_sh_take(intptr_t b, intptr_t s, intptr_t gen, intptr_t me, intptr_t pid) {
        rusp_sh_slot *x = rusp_sh(b, s);
        uint64_t w = __atomic_load_n(&x->word, __ATOMIC_ACQUIRE);
        for (;;) {
          if (RUSP_SH_GEN(w) != (uint32_t)gen || RUSP_SH_STATE(w) == 0) return -1;
          if (RUSP_SH_STATE(w) == 2) return RUSP_SH_HOLDER(w) == me ? 1 : 0;
          uint64_t nw = RUSP_SH_WORD(gen, RUSP_SH_OWNER(w), me, 2);
          if (__atomic_compare_exchange_n(&x->word, &w, nw, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 1;
        }
      }
      /* Nothing of it is left in this process (no partial request, no
         pending output): idle again, with the time of its last request
         for the owner's keep-alive timeout. 0 done, -1 not held by me. */
      intptr_t rusp_sh_release(intptr_t b, intptr_t s, intptr_t gen, intptr_t me, intptr_t now) {
        rusp_sh_slot *x = rusp_sh(b, s);
        uint64_t w = __atomic_load_n(&x->word, __ATOMIC_ACQUIRE);
        if (RUSP_SH_GEN(w) != (uint32_t)gen || RUSP_SH_STATE(w) != 2 || RUSP_SH_HOLDER(w) != me) return -1;
        __atomic_store_n(&x->last_ms, (int64_t)now, __ATOMIC_RELAXED);
        uint64_t nw = RUSP_SH_WORD(gen, RUSP_SH_OWNER(w), RUSP_SH_NONE, 1);
        return __atomic_compare_exchange_n(&x->word, &w, nw, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) ? 0 : -1;
      }
      /* The connection is closed (or handed on unshared) by its holder:
         every other descriptor of it is stale from now on. */
      intptr_t rusp_sh_free(intptr_t b, intptr_t s, intptr_t gen, intptr_t me) {
        rusp_sh_slot *x = rusp_sh(b, s);
        uint64_t w = __atomic_load_n(&x->word, __ATOMIC_ACQUIRE);
        if (RUSP_SH_GEN(w) != (uint32_t)gen || RUSP_SH_STATE(w) != 2 || RUSP_SH_HOLDER(w) != me) return -1;
        uint64_t nw = RUSP_SH_WORD(gen, RUSP_SH_OWNER(w), RUSP_SH_NONE, 0);
        return __atomic_compare_exchange_n(&x->word, &w, nw, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) ? 0 : -1;
      }
      /* -1 gone, 1 idle, 2 busy (holder << 8 added). */
      intptr_t rusp_sh_state(intptr_t b, intptr_t s, intptr_t gen) {
        uint64_t w = __atomic_load_n(&rusp_sh(b, s)->word, __ATOMIC_ACQUIRE);
        if (RUSP_SH_GEN(w) != (uint32_t)gen || RUSP_SH_STATE(w) == 0) return -1;
        return RUSP_SH_STATE(w) | (RUSP_SH_HOLDER(w) << 8);
      }
      intptr_t rusp_sh_last(intptr_t b, intptr_t s) { return (intptr_t)__atomic_load_n(&rusp_sh(b, s)->last_ms, __ATOMIC_RELAXED); }
      /* Worker i's process is not the one with pid (it died; alive: bit i
         of the live workers). */
      static int rusp_sh_gone(intptr_t b, intptr_t i, int32_t pid, intptr_t alive) {
        if (i < 0 || i >= 62 || i >= rusp_el_h(b)->nworkers) return 1;
        return !((alive >> i) & 1) || __atomic_load_n(&rusp_el_wk(b, i)->pid, __ATOMIC_ACQUIRE) != pid;
      }
      /* Worker i, holding a slot, is dead (or the slot's holder was
         cleared by its successor: RUSP_SH_NONE). */
      static int rusp_sh_holder_gone(intptr_t b, intptr_t i, intptr_t alive) {
        return i < 0 || i >= 62 || i >= rusp_el_h(b)->nworkers || !((alive >> i) & 1);
      }
      intptr_t rusp_sh_owner_gone(intptr_t b, intptr_t s, intptr_t alive) {
        rusp_sh_slot *x = rusp_sh(b, s);
        uint64_t w = __atomic_load_n(&x->word, __ATOMIC_ACQUIRE);
        return rusp_sh_gone(b, RUSP_SH_OWNER(w), x->opid, alive);
      }
      /* A worker died holding the connection (mid-request: the answer is
         lost), or its owner died and nobody holds it: takes it, busy, for
         the caller to shut down and free (1). 0 nothing to do, -1 gone. */
      intptr_t rusp_sh_reap(intptr_t b, intptr_t s, intptr_t gen, intptr_t me, intptr_t pid, intptr_t alive) {
        rusp_sh_slot *x = rusp_sh(b, s);
        uint64_t w = __atomic_load_n(&x->word, __ATOMIC_ACQUIRE);
        if (RUSP_SH_GEN(w) != (uint32_t)gen || RUSP_SH_STATE(w) == 0) return -1;
        if (RUSP_SH_STATE(w) == 2) {
          if (RUSP_SH_HOLDER(w) == me || !rusp_sh_holder_gone(b, RUSP_SH_HOLDER(w), alive)) return 0;
        } else if (!rusp_sh_gone(b, RUSP_SH_OWNER(w), x->opid, alive)) {
          return 0;
        }
        uint64_t nw = RUSP_SH_WORD(gen, RUSP_SH_OWNER(w), me, 2);
        return __atomic_compare_exchange_n(&x->word, &w, nw, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) ? 1 : 0;
      }
      /* At a worker's start, before it takes any slot: slots of its range
         that a predecessor in its place left (another pid) and no live
         worker holds are freed; slots anywhere still held by that
         predecessor (it died mid-request: the answer is lost) lose their
         holder, and a worker with a descriptor of the connection shuts it
         down (rusp_sh_reap). */
      intptr_t rusp_sh_reclaim(intptr_t b, intptr_t me, intptr_t pid, intptr_t alive) {
        intptr_t n = (intptr_t)rusp_el_h(b)->nworkers * RUSP_SH_PER;
        for (intptr_t s = 0; s < n; s++) {
          rusp_sh_slot *x = rusp_sh(b, s);
          uint64_t w = __atomic_load_n(&x->word, __ATOMIC_ACQUIRE);
          if (RUSP_SH_STATE(w) == 0) continue;
          uint64_t nw;
          if (RUSP_SH_STATE(w) == 2 && RUSP_SH_HOLDER(w) == me) {
            nw = RUSP_SH_WORD(RUSP_SH_GEN(w), RUSP_SH_OWNER(w), RUSP_SH_NONE, 2);
          } else {
            if (s / RUSP_SH_PER != me || x->opid == (int32_t)pid) continue;
            if (RUSP_SH_STATE(w) == 2 && !rusp_sh_holder_gone(b, RUSP_SH_HOLDER(w), alive)) continue;
            nw = RUSP_SH_WORD(RUSP_SH_GEN(w), RUSP_SH_OWNER(w), RUSP_SH_NONE, 0);
          }
          __atomic_compare_exchange_n(&x->word, &w, nw, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
        }
        return 0;
      }
      /* Workers among mask (bit j) whose loop has been inside one pass,
         reading and writing nothing, for stuck_us or more (preempted, or
         in one long request: a pass that serves many requests is not
         stuck), or inside its wait for events for idle_us or more while
         the kernel has been keeping it from a core (run, the share of the
         last tick it was runnable with no core, at least run_min permille:
         idle, or woken with work and still waiting for a core), or for
         silent_us or more after a tick with work (load at least load_min
         permille): a loop with work comes back from its wait every few
         milliseconds (EventLoop#sh_wait_ms), so one that has not is not
         running (stopped, or starved of a core). waiting: those of the
         last two kinds. Progress is seen across this worker's looks: the
         last value of each one's counter, and since when. -1: the last
         look was less than look_us ago. */
      static intptr_t rusp_sh_waiting_mask = 0;
      static int64_t rusp_sh_prog[62], rusp_sh_prog_us[62], rusp_sh_last_look_us = 0;
      /* RUSP_SHARED_CONNECTIONS=eager (rusp_sh_set_busy): a worker inside one
         pass this long counts as held up even while it reads and writes --
         on a slow core, or in a long request, its other connections' ready
         requests wait behind it -- on a quiet machine too. 0: off. A worker
         whose slow word is ahead of the clock (rusp_el_set_slow) counts so
         after rusp_sh_slow_us whatever the setting. slow_peer: one did at
         the last look (EventLoop#sh_wait_ms). */
      static intptr_t rusp_sh_busy_us = 0, rusp_sh_slow_us = 1000, rusp_sh_slow_peer = 0;
      intptr_t rusp_sh_slow(void) { return rusp_sh_slow_peer; }
      #define RUSP_SH_PARKED 2
      intptr_t rusp_sh_set_busy(intptr_t us) { rusp_sh_busy_us = us; return 0; }
      intptr_t rusp_sh_stuck(intptr_t b, intptr_t me, intptr_t stuck_us, intptr_t idle_us, intptr_t run_min, intptr_t silent_us, intptr_t load_min, intptr_t mask,
                         intptr_t look_us) {
        rusp_el_hdr *h = rusp_el_h(b);
        intptr_t n = h->nworkers, m = 0, wm = 0;
        if (n > 62) n = 62;
        int64_t now = (int64_t)rusp_sh_now_us();
        if (now - rusp_sh_last_look_us < look_us) return -1;
        rusp_sh_last_look_us = now;
        int32_t mine = __atomic_load_n(&rusp_el_wk(b, me)->parked, __ATOMIC_RELAXED);
        intptr_t slow_peer = 0;
        for (intptr_t j = 0; j < n; j++) {
          if (j == me || !((mask >> j) & 1)) continue;
          rusp_el_w *w = rusp_el_wk(b, j);
          /* Requests parked behind its one database connection (RUSP_SH_PARKED
             or more, and as many more than this worker has): its ready
             connections go to workers whose connection is less busy, with no
             second look (its pass word moves with every result). */
          int32_t pk = __atomic_load_n(&w->parked, __ATOMIC_RELAXED);
          if (pk >= RUSP_SH_PARKED && pk >= mine + RUSP_SH_PARKED) { m |= ((intptr_t)1) << j; continue; }
          int64_t p = __atomic_load_n(&w->pass, __ATOMIC_RELAXED);
          int64_t g = __atomic_load_n(&w->prog, __ATOMIC_RELAXED);
          if (g != rusp_sh_prog[j]) { rusp_sh_prog[j] = g; rusp_sh_prog_us[j] = now; }
          if (p == 0) continue;
          int64_t age = now - (p >> 1);
          if (p & 1) {
            if (age >= idle_us && (__atomic_load_n(&w->run, __ATOMIC_RELAXED) >= run_min ||
                                   (age >= silent_us && __atomic_load_n(&w->load, __ATOMIC_RELAXED) >= load_min))) {
              m |= ((intptr_t)1) << j;
              wm |= ((intptr_t)1) << j;
            }
          } else {
            intptr_t busy = rusp_sh_busy_us;
            if (__atomic_load_n(&w->slow, __ATOMIC_RELAXED) > now) {
              slow_peer = 1;
              if (busy == 0 || busy > rusp_sh_slow_us) busy = rusp_sh_slow_us;
            }
            if ((age >= stuck_us && now - rusp_sh_prog_us[j] >= stuck_us) || (busy > 0 && age >= busy)) m |= ((intptr_t)1) << j;
          }
        }
        rusp_sh_slow_peer = slow_peer;
        rusp_sh_waiting_mask = wm;
        return m;
      }
      intptr_t rusp_sh_waiting(void) { return rusp_sh_waiting_mask; }
      /* Worker j's pass word now (two looks at a waiting worker: it has not
         run in between if the word did not change). */
      intptr_t rusp_sh_pass(intptr_t b, intptr_t j) { return (intptr_t)__atomic_load_n(&rusp_el_wk(b, j)->pass, __ATOMIC_RELAXED); }

      /* Duplicates of n shared connections to worker i, in one datagram:
         'S', then the n slots and the n generations (int32 each, after the
         n descriptors in buf); answers how many were sent (0: no room). */
      intptr_t rusp_el_send_shared(intptr_t b, intptr_t i, void *buf, intptr_t n) {
        int s = rusp_el_wk(b, i)->in_w;
        if (s < 0 || n <= 0) return 0;
        if (n > 64) n = 64;
        int32_t *v = buf;
        char ctl[CMSG_SPACE(sizeof(int) * 64)];
        memset(ctl, 0, sizeof ctl);
        char tag = 'S';
        int32_t meta[128];
        for (intptr_t k = 0; k < n; k++) { meta[k] = v[64 + k]; meta[n + k] = v[128 + k]; }
        struct iovec iov[2] = { { &tag, 1 }, { meta, sizeof(int32_t) * 2 * (size_t)n } };
        struct msghdr m; memset(&m, 0, sizeof m);
        m.msg_iov = iov; m.msg_iovlen = 2;
        m.msg_control = ctl; m.msg_controllen = CMSG_SPACE(sizeof(int) * n);
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int) * n);
        memcpy(CMSG_DATA(c), v, sizeof(int) * n);
        return sendmsg(s, &m, 0) < 0 ? 0 : n;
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
      /* This worker's place (rusp_el_set_me), the sender of its datagrams;
         and the number of the last one it sent. */
      static intptr_t rusp_el_me = -1;
      static intptr_t rusp_el_b = 0; /* the board this worker receives on */
      static uint32_t rusp_el_seq_sent = 0;
      intptr_t rusp_el_set_me(intptr_t b, intptr_t me) { rusp_el_b = b; rusp_el_me = me; return 0; }
      intptr_t rusp_el_last_seq(void) { return (intptr_t)rusp_el_seq_sent; }
      /* The header of a numbered datagram: tag, sender, number. */
      static void rusp_el_seq_head(intptr_t b, intptr_t i, char tag, char *h) {
        uint32_t seq = rusp_el_me >= 0 && rusp_el_me < 62 ? __atomic_load_n(&rusp_el_wk(b, rusp_el_me)->seq_out[i], __ATOMIC_RELAXED) + 1 : 0;
        h[0] = tag; h[1] = (char)(rusp_el_me < 0 ? 255 : rusp_el_me);
        memcpy(h + 2, &seq, 4);
        rusp_el_seq_sent = seq;
      }
      static void rusp_el_seq_sent_ok(intptr_t b, intptr_t i) {
        if (rusp_el_me >= 0 && rusp_el_me < 62) __atomic_store_n(&rusp_el_wk(b, rusp_el_me)->seq_out[i], rusp_el_seq_sent, __ATOMIC_RELEASE);
      }
      /* Worker r settled the datagram numbered seq from worker me (took it,
         or me took it back)? */
      intptr_t rusp_el_resolved(intptr_t b, intptr_t r, intptr_t me, intptr_t seq) {
        return (intptr_t)__atomic_load_n(&rusp_el_wk(b, r)->res[me], __ATOMIC_ACQUIRE) >= seq ? 1 : 0;
      }
      /* Worker me takes back its datagram seq to worker r, which has not
         read it: 1 taken back (r will drop it unread), 0 r took it first. */
      intptr_t rusp_el_reclaim(intptr_t b, intptr_t r, intptr_t me, intptr_t seq) {
        uint32_t *p = &rusp_el_wk(b, r)->res[me];
        uint32_t v = __atomic_load_n(p, __ATOMIC_ACQUIRE);
        for (;;) {
          if (v >= (uint32_t)seq) return 0;
          if (__atomic_compare_exchange_n(p, &v, (uint32_t)seq, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 1;
        }
      }
      intptr_t rusp_el_send_fds(intptr_t b, intptr_t i, void *fds, intptr_t n) {
        int s = rusp_el_wk(b, i)->in_w;
        if (s < 0 || n <= 0) return 0;
        if (n > 64) n = 64;
        char ctl[CMSG_SPACE(sizeof(int) * 64)];
        memset(ctl, 0, sizeof ctl);
        char head[6];
        rusp_el_seq_head(b, i, 'F', head);
        struct iovec iov = { head, 6 };
        struct msghdr m; memset(&m, 0, sizeof m);
        m.msg_iov = &iov; m.msg_iovlen = 1;
        m.msg_control = ctl; m.msg_controllen = CMSG_SPACE(sizeof(int) * n);
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int) * n);
        memcpy(CMSG_DATA(c), fds, sizeof(int) * n);
        if (sendmsg(s, &m, 0) < 0) return 0;
        rusp_el_seq_sent_ok(b, i);
        return n;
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
        char head[6];
        rusp_el_seq_head(b, i, 'W', head);
        struct iovec iov[2] = { { head, 6 }, { (void *)s, (size_t)len } };
        struct msghdr m; memset(&m, 0, sizeof m);
        m.msg_iov = iov; m.msg_iovlen = 2;
        m.msg_control = ctl; m.msg_controllen = sizeof ctl;
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int));
        int f = (int)fd;
        memcpy(CMSG_DATA(c), &f, sizeof f);
        if (sendmsg(sock, &m, 0) < 0) return 0;
        rusp_el_seq_sent_ok(b, i);
        return 1;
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
      /* The last datagram was shared connections ('S'): their slots and
         generations, int32 each (n slots, then n generations); -1 if not. */
      static intptr_t rusp_el_slen = -1;
      intptr_t rusp_el_shared_meta(intptr_t k) {
        if (rusp_el_slen <= 0 || k < 0 || (k + 1) * (intptr_t)sizeof(int32_t) > rusp_el_slen) return -1;
        return (intptr_t)((int32_t *)rusp_el_wbytes)[k];
      }
      intptr_t rusp_el_shared_len(void) { return rusp_el_slen; }

      /* When the last receive began (rusp_el_drained publishes it once a
         receive comes back empty). */
      static intptr_t rusp_el_try_ns = 0;
      intptr_t rusp_el_drained(intptr_t b, intptr_t i) {
        __atomic_store_n(&rusp_el_wk(b, i)->drained, (int64_t)rusp_el_try_ns, __ATOMIC_RELEASE);
        return 0;
      }

      /* Receives that lost descriptors (out of descriptors, or a truncated
         control message): rusp_el_lost answers and clears the count. */
      static intptr_t rusp_el_lost_n = 0;
      /* Datagrams dropped unread because their sender took them back. */
      static intptr_t rusp_el_dropped_n = 0;
      intptr_t rusp_el_dropped(void) { intptr_t n = rusp_el_dropped_n; rusp_el_dropped_n = 0; return n; }
      intptr_t rusp_el_lost(void) { intptr_t n = rusp_el_lost_n; rusp_el_lost_n = 0; return n; }
      intptr_t rusp_el_recv_fds(intptr_t s, void *out, intptr_t max) {
        if (max > 64) max = 64;
        char ctl[CMSG_SPACE(sizeof(int) * 64)];
        char buf[6 + RUSP_EL_WS_MAX];
        struct iovec iov = { buf, sizeof buf };
        struct msghdr m; memset(&m, 0, sizeof m);
        m.msg_iov = &iov; m.msg_iovlen = 1;
        m.msg_control = ctl; m.msg_controllen = sizeof ctl;
        rusp_el_wlen = -1;
        rusp_el_try_ns = rusp_el_now_ns();
        rusp_el_slen = -1;
        ssize_t got = recvmsg((int)s, &m, 0);
        if (got < 0) {
          /* Out of descriptors: the kernel dropped the datagram's. */
          if (errno == EMFILE || errno == ENFILE || errno == EMSGSIZE) { rusp_el_lost_n++; return -1; }
          return 0;
        }
        if (m.msg_flags & MSG_CTRUNC) rusp_el_lost_n++; /* some descriptors did not fit (or were refused) */
        /* A numbered datagram (a move 'F' or a hand-off 'W'): taken here
           unless its sender took it back first (it served or refused those
           connections itself): then its descriptors are closed unread. */
        int drop = 0;
        if (got >= 6 && (buf[0] == 'F' || buf[0] == 'W') && rusp_el_b != 0 && rusp_el_me >= 0) {
          intptr_t j = (unsigned char)buf[1];
          uint32_t seq; memcpy(&seq, buf + 2, 4);
          if (j < 62 && seq != 0) {
            uint32_t *p = &rusp_el_wk(rusp_el_b, rusp_el_me)->res[j];
            uint32_t v = __atomic_load_n(p, __ATOMIC_ACQUIRE);
            for (;;) {
              if (v >= seq) { drop = 1; break; }
              if (__atomic_compare_exchange_n(p, &v, seq, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) break;
            }
          }
        }
        if (drop) {
          rusp_el_dropped_n++;
          for (struct cmsghdr *c = CMSG_FIRSTHDR(&m); c; c = CMSG_NXTHDR(&m, c)) {
            if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) continue;
            intptr_t k = (intptr_t)((c->cmsg_len - CMSG_LEN(0)) / sizeof(int));
            int *fd = (int *)CMSG_DATA(c);
            for (intptr_t q = 0; q < k; q++) close(fd[q]);
          }
          return -1;
        }
        if (got >= 6 && buf[0] == 'W') {
          rusp_el_wlen = (intptr_t)got - 6;
          memcpy(rusp_el_wbytes, buf + 6, (size_t)rusp_el_wlen);
        } else if (got >= 1 && buf[0] == 'S') {
          rusp_el_slen = (intptr_t)got - 1;
          memcpy(rusp_el_wbytes, buf + 1, (size_t)rusp_el_slen);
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

      /* ---- this worker's duplicates of other workers' connections ----
         Indexed by descriptor (below RUSP_SH_FDS; a higher one is not
         kept). slot + 1 (0: none), its generation, and -- for an owner
         seen waiting -- its pass word when the duplicate was first seen
         readable, and when. busy: served here right now (borrowed). They
         sit in a standby poller of this process that nothing waits on. */
      #define RUSP_SH_FDS 65536
      #define RUSP_SH_LOOK_MAX 256
      static int32_t rusp_dup_slot[RUSP_SH_FDS], rusp_dup_gen[RUSP_SH_FDS];
      static int64_t rusp_dup_seen[RUSP_SH_FDS], rusp_dup_seen_ms[RUSP_SH_FDS];
      static uint8_t rusp_dup_busy[RUSP_SH_FDS];
      static intptr_t rusp_dup_n = 0, rusp_dup_top = 0, rusp_dup_mask = 0, rusp_sh_soon_v = 0;
      static int32_t rusp_dup_owner_n[62];
      static int rusp_sh_spfd = -1;
      /* look parameters (rusp_sh_config) */
      static intptr_t rusp_sh_stuck_us = 2000, rusp_sh_idle_us = 2000, rusp_sh_run_min = 50, rusp_sh_run_hi = 300, rusp_sh_silent_us = 20000,
                  rusp_sh_load_min = 5, rusp_sh_look_us = 250, rusp_sh_dups_max = 4096;
      intptr_t rusp_sh_config(intptr_t stuck_us, intptr_t idle_us, intptr_t run_min, intptr_t run_hi, intptr_t silent_us, intptr_t load_min, intptr_t look_us,
                          intptr_t dups_max) {
        rusp_sh_stuck_us = stuck_us; rusp_sh_idle_us = idle_us; rusp_sh_run_min = run_min; rusp_sh_run_hi = run_hi;
        rusp_sh_silent_us = silent_us;
        rusp_sh_load_min = load_min; rusp_sh_look_us = look_us; rusp_sh_dups_max = dups_max;
        return 0;
      }
      intptr_t rusp_sh_dups(void) { return rusp_dup_n; }
      intptr_t rusp_sh_soon(void) { return rusp_sh_soon_v; }
      static int rusp_sh_standby(void) {
      #ifdef __APPLE__
        if (rusp_sh_spfd < 0) rusp_sh_spfd = kqueue();
      #elif defined(__linux__)
        if (rusp_sh_spfd < 0) rusp_sh_spfd = epoll_create1(EPOLL_CLOEXEC);
      #endif
        return rusp_sh_spfd;
      }
      static int rusp_sh_watch(int fd, int add) {
        int pfd = rusp_sh_standby();
        if (pfd < 0) return -1;
      #ifdef __APPLE__
        struct kevent ev;
        EV_SET(&ev, fd, EVFILT_READ, add ? EV_ADD : EV_DELETE, 0, 0, NULL);
        return kevent(pfd, &ev, 1, NULL, 0, NULL);
      #elif defined(__linux__)
        struct epoll_event ev; memset(&ev, 0, sizeof ev); ev.events = EPOLLIN | EPOLLRDHUP; ev.data.fd = fd;
        return epoll_ctl(pfd, add ? EPOLL_CTL_ADD : EPOLL_CTL_DEL, fd, &ev);
      #else
        return -1;
      #endif
      }
      /* Forgets duplicate fd (its descriptor is closed elsewhere, or now). */
      static void rusp_dup_forget(intptr_t fd) {
        if (fd < 0 || fd >= RUSP_SH_FDS || rusp_dup_slot[fd] == 0) return;
        intptr_t o = (rusp_dup_slot[fd] - 1) / RUSP_SH_PER;
        rusp_dup_slot[fd] = 0; rusp_dup_busy[fd] = 0;
        rusp_dup_n--;
        if (o >= 0 && o < 62 && --rusp_dup_owner_n[o] <= 0) { rusp_dup_owner_n[o] = 0; rusp_dup_mask &= ~(((intptr_t)1) << o); }
      }
      intptr_t rusp_sh_forget(intptr_t fd) { rusp_dup_forget(fd); return rusp_dup_n; }
      /* Duplicate fd stays open here but is no longer one (a borrowed
         connection this worker upgraded): out of the table and of the
         standby poller. */
      intptr_t rusp_sh_keep(intptr_t fd) { rusp_dup_forget(fd); rusp_sh_watch((int)fd, 0); return rusp_dup_n; }
      static void rusp_dup_drop(intptr_t fd) { rusp_dup_forget(fd); close((int)fd); }
      /* The duplicates of the last 'S' datagram (n descriptors in fds):
         kept when ok, else (or when they cannot be) closed. Answers how
         many this worker holds. */
      intptr_t rusp_sh_add(intptr_t b, void *fds, intptr_t n, intptr_t ok) {
        int32_t *f = fds;
        intptr_t nslots = (intptr_t)rusp_el_h(b)->nworkers * RUSP_SH_PER;
        if (n > 64) n = 64;
        for (intptr_t k = 0; k < n; k++) {
          intptr_t fd = f[k], s = rusp_el_shared_meta(k), g = rusp_el_shared_meta(n + k);
          if (!ok || fd < 0 || fd >= RUSP_SH_FDS || rusp_dup_slot[fd] != 0 || s < 0 || s >= nslots || rusp_dup_n >= rusp_sh_dups_max ||
              rusp_sh_state(b, s, g) < 0 || rusp_sh_watch((int)fd, 1) < 0) {
            if (fd >= 0) close((int)fd);
            continue;
          }
          intptr_t o = s / RUSP_SH_PER;
          rusp_dup_slot[fd] = (int32_t)(s + 1); rusp_dup_gen[fd] = (int32_t)g; rusp_dup_seen[fd] = 0; rusp_dup_busy[fd] = 0;
          rusp_dup_n++;
          if (fd >= rusp_dup_top) rusp_dup_top = fd + 1;
          if (o < 62) { rusp_dup_owner_n[o]++; rusp_dup_mask |= ((intptr_t)1) << o; }
        }
        return rusp_dup_n;
      }
      /* Every duplicate not being served here closed. */
      intptr_t rusp_sh_drop_all(void) {
        for (intptr_t fd = 0; fd < rusp_dup_top; fd++) if (rusp_dup_slot[fd] != 0 && !rusp_dup_busy[fd]) rusp_dup_drop(fd);
        return rusp_dup_n;
      }
      /* A borrowed connection is idle again: back to being a duplicate. */
      intptr_t rusp_sh_done(intptr_t fd) { if (fd >= 0 && fd < RUSP_SH_FDS) rusp_dup_busy[fd] = 0; return 0; }
      /* Looks at the other workers (at most every look_us) and offers the
         readable duplicates of held-up ones whose slot is idle (see
         rusp_sh_stuck; a waiting owner's only if it has not run since the
         last look, a millisecond or more ago, unless it was runnable with
         no core for run_hi permille of its last tick: then the second look
         would only cost this worker another wait for a core): up to max of
         them, as (fd, slot, generation) int32 triples in out. None is taken
         here: the caller takes each just before serving it
         (rusp_sh_borrow), so the ones it has not reached when it loses its
         own core stay free for their owner or another worker. Answers how
         many; -1 when it was too soon to look. */
      intptr_t rusp_sh_look(intptr_t b, intptr_t me, intptr_t pid, intptr_t now_ms, void *out, intptr_t max) {
        int32_t *o = out;
        if (rusp_dup_n == 0) return 0;
        intptr_t m = rusp_sh_stuck(b, me, rusp_sh_stuck_us, rusp_sh_idle_us, rusp_sh_run_min, rusp_sh_silent_us, rusp_sh_load_min,
                               rusp_dup_mask, rusp_sh_look_us);
        if (m < 0) return -1;
        rusp_sh_soon_v = 0;
        if (m == 0) return 0;
        intptr_t wm = rusp_sh_waiting_mask, taken = 0;
        if (max > RUSP_SH_LOOK_MAX) max = RUSP_SH_LOOK_MAX;
        int fds[RUSP_SH_LOOK_MAX], n = 0, pfd = rusp_sh_standby();
        if (pfd < 0) return 0;
      #ifdef __APPLE__
        struct kevent evs[RUSP_SH_LOOK_MAX]; struct timespec z = { 0, 0 };
        n = kevent(pfd, NULL, 0, evs, RUSP_SH_LOOK_MAX, &z);
        for (int i = 0; i < n; i++) fds[i] = (int)evs[i].ident;
      #elif defined(__linux__)
        struct epoll_event evs[RUSP_SH_LOOK_MAX];
        n = epoll_wait(pfd, evs, RUSP_SH_LOOK_MAX, 0);
        for (int i = 0; i < n; i++) fds[i] = evs[i].data.fd;
      #endif
        for (int i = 0; i < n && taken < max; i++) {
          intptr_t fd = fds[i];
          if (fd < 0 || fd >= RUSP_SH_FDS || rusp_dup_slot[fd] == 0 || rusp_dup_busy[fd]) continue;
          intptr_t s = rusp_dup_slot[fd] - 1, g = rusp_dup_gen[fd], ow = s / RUSP_SH_PER;
          if (ow >= 62 || !((m >> ow) & 1)) continue;
          if (((wm >> ow) & 1) && __atomic_load_n(&rusp_el_wk(b, ow)->run, __ATOMIC_RELAXED) < rusp_sh_run_hi) {
            int64_t p = __atomic_load_n(&rusp_el_wk(b, ow)->pass, __ATOMIC_RELAXED);
            if (rusp_dup_seen[fd] != p) { rusp_dup_seen[fd] = p; rusp_dup_seen_ms[fd] = now_ms; rusp_sh_soon_v = 1; continue; }
            if (now_ms - rusp_dup_seen_ms[fd] < 2) { rusp_sh_soon_v = 1; continue; }
          }
          intptr_t st = rusp_sh_state(b, s, g);
          if (st < 0) { rusp_dup_drop(fd); continue; }
          if ((st & 0xff) != 1) continue;
          o[3 * taken] = (int32_t)fd; o[3 * taken + 1] = (int32_t)s; o[3 * taken + 2] = (int32_t)g;
          taken++;
        }
        return taken;
      }
      /* Takes duplicate fd (one rusp_sh_look offered) to serve it now: 1
         taken (busy here until rusp_sh_done), 0 another worker holds it
         (or it is no longer a duplicate here), -1 gone (closed here). */
      intptr_t rusp_sh_borrow(intptr_t b, intptr_t fd, intptr_t me, intptr_t pid) {
        if (fd < 0 || fd >= RUSP_SH_FDS || rusp_dup_slot[fd] == 0 || rusp_dup_busy[fd]) return 0;
        intptr_t r = rusp_sh_take(b, rusp_dup_slot[fd] - 1, rusp_dup_gen[fd], me, pid);
        if (r < 0) { rusp_dup_drop(fd); return -1; }
        if (r == 1) rusp_dup_busy[fd] = 1;
        return r;
      }
      /* Ten times a second: duplicates of connections closed or handed on
         elsewhere are closed; a connection whose holder died mid-request,
         or whose owner died while nobody held it, is shut down. */
      intptr_t rusp_sh_reap_dups(intptr_t b, intptr_t me, intptr_t pid, intptr_t alive) {
        for (intptr_t fd = 0; fd < rusp_dup_top; fd++) {
          if (rusp_dup_slot[fd] == 0 || rusp_dup_busy[fd]) continue;
          intptr_t s = rusp_dup_slot[fd] - 1, g = rusp_dup_gen[fd];
          intptr_t r = rusp_sh_reap(b, s, g, me, pid, alive);
          if (r == 0) continue;
          if (r == 1) { shutdown((int)fd, SHUT_RDWR); rusp_sh_free(b, s, g, me); }
          rusp_dup_drop(fd);
        }
        while (rusp_dup_top > 0 && rusp_dup_slot[rusp_dup_top - 1] == 0) rusp_dup_top--;
        return rusp_dup_n;
      }

      /* This process's descriptor limit (RLIMIT_NOFILE) and how many it has
         open (on macOS proc_pidinfo, which may answer a little more; on
         Linux /proc/self/fd; -1: not known). */
      #include <sys/resource.h>
      #include <dirent.h>
      #ifdef __APPLE__
      #include <libproc.h>
      #endif
      intptr_t rusp_fd_limit(void) {
        struct rlimit r;
        if (getrlimit(RLIMIT_NOFILE, &r) != 0 || r.rlim_cur == RLIM_INFINITY || r.rlim_cur > 0x3fffffff) return 0x3fffffff;
        return (intptr_t)r.rlim_cur;
      }
      intptr_t rusp_fd_open(void) {
      #ifdef __APPLE__
        int n = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, NULL, 0);
        return n > 0 ? (intptr_t)(n / PROC_PIDLISTFD_SIZE) : -1;
      #else
        DIR *d = opendir("/proc/self/fd");
        if (!d) return -1;
        intptr_t n = 0;
        while (readdir(d)) n++;
        closedir(d);
        return n > 3 ? n - 3 : 0; /* ., .. and the directory's own */
      #endif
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
      /* Time this process has been ready to run with no core to run on, in
         microseconds (-1: not known here). Unlike the time outside
         kevent/epoll it includes the wait for a core after a wake-up, which
         on a crowded machine is most of it. */
      #ifdef __APPLE__
      #include <libproc.h>
      #include <mach/mach_time.h>
      intptr_t rusp_runnable_us(void) {
        static mach_timebase_info_data_t tb;
        struct rusage_info_v4 ri;
        if (tb.denom == 0) mach_timebase_info(&tb);
        if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ri) != 0) return -1;
        return (intptr_t)(ri.ri_runnable_time * tb.numer / tb.denom / 1000);
      }
      #elif defined(__linux__)
      #include <stdio.h>
      intptr_t rusp_runnable_us(void) {
        /* (cpu ns, run-queue wait ns, timeslices) of the main thread */
        FILE *f = fopen("/proc/self/schedstat", "r");
        unsigned long long on = 0, wait = 0;
        if (!f) return -1;
        int got = fscanf(f, "%llu %llu", &on, &wait);
        fclose(f);
        return got == 2 ? (intptr_t)(wait / 1000) : -1;
      }
      #else
      intptr_t rusp_runnable_us(void) { return -1; }
      #endif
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
    ffi_func :rusp_el_set_run, [:long, :long, :long], :long
    ffi_func :rusp_el_run, [:long, :long], :long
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
    ffi_func :rusp_el_set_pid, [:long, :long, :long], :long
    ffi_func :rusp_el_set_room, [:long, :long, :long], :long
    ffi_func :rusp_el_set_parked, [:long, :long, :long], :long
    ffi_func :rusp_el_set_slow, [:long, :long, :long], :long
    ffi_func :rusp_el_ph_addr, [:long, :long], :long
    ffi_func :rusp_el_ph_window, [:long], :long
    ffi_func :rusp_el_parked, [:long, :long], :long
    ffi_func :rusp_el_fd_room, [:long, :long], :long
    ffi_func :rusp_el_fd_take, [:long, :long, :long], :long
    ffi_func :rusp_el_set_me, [:long, :long], :long
    ffi_func :rusp_el_last_seq, [], :long
    ffi_func :rusp_el_resolved, [:long, :long, :long, :long], :long
    ffi_func :rusp_el_reclaim, [:long, :long, :long, :long], :long
    ffi_func :rusp_el_dropped, [], :long
    ffi_func :rusp_el_fd_give, [:long, :long, :long], :long
    ffi_func :rusp_el_inflight_add, [:long, :long, :long], :long
    ffi_func :rusp_el_lost, [], :long
    ffi_func :rusp_fd_limit, [], :long
    ffi_func :rusp_fd_open, [], :long
    ffi_func :rusp_el_pass_addr, [:long, :long], :long
    ffi_func :rusp_sh_alloc, [:long, :long, :long], :long
    ffi_func :rusp_sh_gen, [:long, :long], :long
    ffi_func :rusp_sh_owner, [:long, :long], :long
    ffi_func :rusp_sh_used, [:long], :long
    ffi_func :rusp_sh_take, [:long, :long, :long, :long, :long], :long
    ffi_func :rusp_sh_release, [:long, :long, :long, :long, :long], :long
    ffi_func :rusp_sh_free, [:long, :long, :long, :long], :long
    ffi_func :rusp_sh_state, [:long, :long, :long], :long
    ffi_func :rusp_sh_last, [:long, :long], :long
    ffi_func :rusp_sh_owner_gone, [:long, :long, :long], :long
    ffi_func :rusp_sh_reap, [:long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_sh_reclaim, [:long, :long, :long, :long], :long
    ffi_func :rusp_sh_stuck, [:long, :long, :long, :long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_sh_waiting, [], :long
    ffi_func :rusp_sh_set_busy, [:long], :long
    ffi_func :rusp_sh_pass, [:long, :long], :long
    ffi_func :rusp_el_send_shared, [:long, :long, :ptr, :long], :long
    ffi_func :rusp_el_shared_meta, [:long], :long
    ffi_func :rusp_el_shared_len, [], :long
    ffi_func :rusp_sh_config, [:long, :long, :long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_sh_dups, [], :long
    ffi_func :rusp_sh_soon, [], :long
    ffi_func :rusp_sh_slow, [], :long
    ffi_func :rusp_sh_forget, [:long], :long
    ffi_func :rusp_sh_keep, [:long], :long
    ffi_func :rusp_sh_add, [:long, :ptr, :long, :long], :long
    ffi_func :rusp_sh_drop_all, [], :long
    ffi_func :rusp_sh_done, [:long], :long
    ffi_func :rusp_sh_look, [:long, :long, :long, :long, :ptr, :long], :long
    ffi_func :rusp_sh_borrow, [:long, :long, :long, :long], :long
    ffi_func :rusp_sh_reap_dups, [:long, :long, :long, :long], :long
    ffi_func :rusp_el_fd_at, [:long], :long
    ffi_func :rusp_el_fd_put, [:long, :long], :long
    ffi_func :rusp_el_send_fds_c, [:long, :long, :long], :long
    ffi_func :rusp_el_recv_fds_c, [:long, :long], :long
    ffi_func :rusp_cpu_us, [], :long
    ffi_func :rusp_runnable_us, [], :long
  end

  $rusp_el_base = 0 # the board (0: elastic workers off)
  $rusp_el_workers = 0
  $rusp_el_pinned = false # RUSP_ELASTIC_ACTIVE: the controller leaves K alone
  $rusp_el_static = false # RUSP_ELASTIC=0: every worker accepts, nothing moves; the board balances accepts

  module Elastic
    SATURATED = 850 # permille of a core: a loop with no headroom left
    # Permille of the wall clock a loop waited for a core while it had
    # work: the machine's other processes are taking the cores, and one
    # loop is one share of them (a runtime with a thread per core takes
    # one share per core). More workers then, when its load and that wait
    # together reach SATURATED (ElasticControl#tick).
    STARVED = 300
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

    # Slot j of an on-demand pool is not running: stopped after a quiet
    # spell, or forked and not on the board yet. What is passed to its
    # inbox waits there, and starts it (the master forks a stopped slot
    # whose inbox holds something).
    #: (Integer) -> bool
    def self.starting?(j)
      hub = $rusp_hub_base
      $rusp_on_demand && hub != 0 && CableNative.rusp_hub_alive(hub, j) != 1
    end

    # May an upgrade go to slot j though it is not running (EventLoop#ws_target)?
    #: (Integer, Integer) -> bool
    def self.startable?(base, j)
      starting?(j) && ElasticNative.rusp_el_inbox(base, j) >= 0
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
      # Until when the work rate still shows the last change of the active
      # workers (connections it moved wait for their new owner), and how
      # many ticks in a row it has looked like a different load since.
      @settle_until = 0
      @odd_ticks = 0
      @starved = false # the active workers were short of cores when the probe began
      # The workers the last step meant to activate when some of them were not
      # running yet (forked on demand, still booting): 0 when none are owed.
      @short = 0
      # A database app on another machine (Rusp.db_grow, rusp/record):
      # up to one worker per core as any app, then one more per core at a
      # time, each step kept only if the rate rose by DB_STEP_GAIN and the
      # p99 of the loops' passes did not get worse (@db_probe).
      @db_grow = $rusp_db_grow
      @ncpu = Native.rusp_ncpu
      @db_probe = false
      @p99_before = -1
      @verbose = ENV["RUSP_ELASTIC_LOG"] == "1"
      # WebSockets over every worker at the last tick, and the ticks since
      # that number last grew (ws_settled in tick).
      @ws_all = 0
      @ws_still = 0
      @ws_added_before = 0 # (what the slots a probe adds held when it began)
    end

    DB_STEP_GAIN = 1.10
    # A probe is judged on the work rate of its last three ticks (the
    # rate's window): the ticks before them hold the connections its step
    # moved, which wait for their new owner. Judged at 400 ms, a probe's
    # window began 100 ms after the move, and its stall was a reason to
    # undo it: under load the first probe after a start fell from 81.6k
    # to 69.7k/s that way and was undone, at 64 connections.
    PROBE_MS = 600
    # Ticks without a new WebSocket after which a load of them counts as
    # settled (ElasticControl#tick: no worker is added for it).
    WS_STILL_TICKS = 2
    # After a change of the active workers, the work rate (a mean over the
    # last three ticks) shows the connections it moved for this long.
    SETTLE_MS = 1000
    # Ticks in a row the rate must look like a different load.
    SETTLE_TICKS = 3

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
      run = 0
      acc.each do |a|
        l = ElasticNative.rusp_el_load(base, a)
        sum += l
        cpu += ElasticNative.rusp_el_cpu(base, a)
        run += ElasticNative.rusp_el_run(base, a)
        sat = false if l < Elastic::SATURATED
        ws += ElasticNative.rusp_el_ws(base, a)
        http += ElasticNative.rusp_el_http(base, a)
      end
      # Starved: the active loops, with work to do, spent a good part of the
      # wall clock waiting for a core. Their load (time outside the wait for
      # events) does not show it -- a loop woken with work ready and no core
      # to run on is still inside the wait -- so it counts as saturated, when
      # the two together fill the wall clock: what the loops did and what
      # they waited a core for. A light load on a crowded machine waits for
      # a core after every wake-up as well (1,000 req/s over 64 connections
      # at load 90-200: loop load 14-112 permille, runnable 330-540), and
      # more workers would only wait the same: it stepped to every worker,
      # 6-8 processes and 22-26 MB for 1,000 requests a second.
      starving = !acc.empty? && rate > 0 && run >= Elastic::STARVED * acc.size && sum + run >= Elastic::SATURATED * acc.size
      sat = true if starving
      ws_all = 0
      j = 0
      while j < @workers
        ws_all += ElasticNative.rusp_el_ws(base, j)
        j += 1
      end
      @ws_still = ws_all > @ws_all ? 0 : @ws_still + 1
      @ws_all = ws_all
      # A load of WebSockets that are all open already: they stay on the
      # worker that holds them (a socket is never moved), so a worker added
      # now would take none of them and sit idle at a process's footprint
      # (1,000 echoing sockets: four more workers forked, kept and idle,
      # 2.4 MB each). More workers are tried only while sockets arrive.
      # Nor past the workers WebSockets are placed on (Elastic.ws_workers:
      # an upgrade accepted by any other worker is passed to one of them,
      # EventLoop#ws_target), which every one accepts while sockets are open.
      ws_settled = ws > http && (@ws_still >= WS_STILL_TICKS || k >= Elastic.ws_workers)
      if @probing
        return if now < @probe_until
        @probing = false
        if @db_probe
          @db_probe = false
          p99 = ElasticNative.rusp_el_ph_window(base)
          keep = rate >= @rate_before * DB_STEP_GAIN && (p99 < 0 || @p99_before < 0 || p99 <= @p99_before)
          Rusp.log("elastic: database step to #{k} worker(s) #{keep ? "kept" : "undone"} (rate #{@rate_before.to_i} -> #{rate.to_i}/s, " \
                   "pass p99 bucket #{@p99_before} -> #{p99})") if @verbose
          if keep
            @backoff_ms = 5000
            @sat_ticks = sat ? 2 : 0
          else
            set(@k_before)
            @short = 0
            @backoff_until = now + @backoff_ms
            @backoff_ms = [@backoff_ms * 2, 30_000].min
            @fail_rate = @rate_before
            @sat_ticks = 0
          end
          @low_ticks = 0
          return
        end
        # More workers paid off, or the load is WebSockets and the added
        # workers took some of the new ones (sockets do not move, so only
        # new ones can use an added worker): keep it.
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
        if rate >= @rate_before * 1.15 || (rate >= @rate_before * 1.03 && sat) || (ws > http && ws_placed?(base)) ||
           ((@starved || http >= 128) && rate >= @rate_before * 0.95)
          @backoff_ms = 5000
          # Close to linear (a CPU-bound app): next time add twice as many,
          # so eight cores are reached in three steps, not seven.
          linear = @k_before > 0 && rate >= @rate_before * (1.0 + 0.7 * added / @k_before)
          @step = linear ? @step * 2 : 1
          @sat_ticks = sat ? 2 : 0 # still saturated: the next step comes at once
        else
          set(@k_before)
          @short = 0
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
      # say pipelined requests after single ones) deserves a fresh look:
      # one that lasts SETTLE_TICKS, and not while the rate still shows the
      # last change of the active workers. An undone probe takes its
      # connections back, and they wait for their old owner: the rate fell
      # below two thirds of the failed probe's for a tick or two, which
      # read as a new load, cleared the back-off and probed again at once
      # (64 connections: 8 -> 1 -> 8 -> 1 -> 8 active workers in two
      # seconds, every connection moved each time).
      odd = @backoff_until > now && @fail_rate > 0 && now >= @settle_until && (rate > @fail_rate * 1.33 || rate < @fail_rate * 0.67)
      @odd_ticks = odd ? @odd_ticks + 1 : 0
      if @odd_ticks >= SETTLE_TICKS
        @odd_ticks = 0
        @backoff_until = 0
        @backoff_ms = 5000
      end
      @short = 0 if ws_settled
      if @short > k && live > k
        # The last step stopped at the workers that were running: the
        # others it meant to add were forked with it and have booted since
        # (24 database workers under load: 13 of them in time). They join
        # now, as a probe of their own, without waiting for the active ones
        # to look saturated again -- loops that wait on a database or for a
        # core seldom do.
        n = @short < live ? @short : live
        @short = 0 if n >= @short
        @starved = !acc.empty? && (sum - cpu > 200 * acc.size || run > 200 * acc.size)
        @rate_before = rate
        @k_before = k
        @ws_added_before = ws_from(base, k > Elastic.ws_workers ? k : Elastic.ws_workers)
        @probing = true
        @probe_until = now + PROBE_MS
        @sat_ticks = 0
        set(n)
        return
      end
      # (k < @workers, not k < live: with on-demand workers the ones a step
      # adds may not run yet, and the supervisor forks them for the step.)
      if @sat_ticks >= 3 && k < @workers && now >= @backoff_until && !ws_settled
        # Starved: the active loops were ready to run for a fifth of the
        # wall clock longer than they ran (another process had the core),
        # or waited that long for one after a wake-up.
        @starved = !acc.empty? && (sum - cpu > 200 * acc.size || run > 200 * acc.size)
        @rate_before = rate
        @k_before = k
        @ws_added_before = ws_from(base, k > Elastic.ws_workers ? k : Elastic.ws_workers)
        @probing = true
        @probe_until = now + PROBE_MS
        @sat_ticks = 0
        # A loop saturated by heavy requests (20 us or more of loop time
        # per unit of work: a page, a query), or by 512 connections or more,
        # is far from what the cores can do: the first step goes to every
        # worker, not two (the probe still takes them back if the rate
        # does not follow).
        cost = rate > 0 ? sum * 1000.0 / rate : 0.0
        # So is a loop starved of a core: each worker is one more share of
        # the cores the machine's other processes are taking.
        @step = @workers - 1 if k == 1 && @step == 1 && (cost >= 20.0 || http >= 512 || starving)
        n = k + @step
        # (a WebSocket load: no further than the workers its sockets go to)
        n = Elastic.ws_workers if ws > http && n > Elastic.ws_workers
        if @db_grow
          # Up to one worker per core as any app (the first step goes
          # straight there); past it one more per core, kept only if it
          # pays (@db_probe, above), over a longer probe.
          if k < @ncpu
            n = @ncpu if n > @ncpu || k == 1
          else
            n = k + @ncpu
            @db_probe = true
            @p99_before = ElasticNative.rusp_el_ph_window(base)
            @probe_until = now + 1000
          end
        end
        n = @workers if n > @workers
        target = n
        n = live if n > live
        @short = target > n ? target : 0
        # On-demand workers not running yet are forked up to the target
        # now (Supervisor#on_demand_tick), not after the probe.
        if n <= k
          # None of them runs yet: no probe until they have booted (the
          # @short step above starts it then).
          @probing = false
          @db_probe = false
          ElasticNative.rusp_el_set_want(base, target)
          return
        end
        set(n)
        ElasticNative.rusp_el_set_want(base, target)
        return
      end
      # (Not while starved: a loop waiting for a core inside its wait for
      # events looks idle.)
      @low_ticks = k > 1 && sum < (k - 1) * 500 && !starving ? @low_ticks + 1 : 0
      if @low_ticks >= 20
        @low_ticks = 0
        @short = 0
        set(k - 1)
      end
    end

    # The WebSockets the workers from slot `from` on hold.
    #: (Integer, Integer) -> Integer
    def ws_from(base, from)
      n = 0
      j = from
      while j < @workers
        n += ElasticNative.rusp_el_ws(base, j)
        j += 1
      end
      n
    end

    # Did the workers the probe added take WebSockets during it? (Past the
    # ones sockets are placed on, which took them whatever the probe did.)
    #: (Integer) -> bool
    def ws_placed?(base)
      from = Elastic.ws_workers
      from = @k_before if @k_before > from
      ws_from(base, from) > @ws_added_before
    end

    #: (Integer) -> void
    def set(k)
      k = 1 if k < 1
      k = @workers if k > @workers
      base = $rusp_el_base
      Rusp.log("elastic: #{k} active worker(s) (rate #{@rates.sum.to_i / 3}/s)") if @verbose
      @settle_until = @last_ms + SETTLE_MS
      @odd_ticks = 0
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
