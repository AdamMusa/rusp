# Rusp::WsNative -- WebSockets on the C side (lib/rusp/server/server.rb
# drives it): every socket's state after its upgrade, its frames in and
# out, its subscriptions and the streams they listen to, the fan-out of a
# broadcast and the heartbeat. Ruby keeps only what an app writes or
# subclasses -- its CableConnection and Channel objects -- and only while
# they hold something of their own (see EventLoop#cable_obj).
module Rusp
  module WsNative
    ffi_source <<-'C'
      #include <stdint.h>
      #include <stdlib.h>
      #include <string.h>
      #include <errno.h>
      #include <time.h>
      #include <unistd.h>
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <sys/uio.h>
      #include <sys/ioctl.h>
      #if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
      #define WSK_KQ 1
      #include <sys/event.h>
      #else
      #include <sys/epoll.h>
      #endif

      /* WebSockets in C. One context per event loop (rusp_ws_loop) holds its
         sockets, found by descriptor; the identifiers and streams its
         subscriptions use; and the frames on their way out. An idle socket is
         one 48-byte struct here (and an 8-byte entry per stream it listens
         to): no Ruby object. Ruby is called for what an app wrote -- its
         connection and channel callbacks -- with the message bytes in place.

         Ownership: the context owns every socket, queue, frame, identifier and
         stream it allocates; Ruby holds plain integers (descriptors, ids) and,
         for the frames it builds once (rusp_ws_frame), one reference each that
         it never gives back. Strings passed in are copied before the call
         returns; nothing here keeps a pointer into Ruby memory. A socket is
         freed (and its descriptor closed) only by rusp_ws_free, after Ruby ran
         its callbacks: a socket that must close is marked dead and listed
         (rusp_ws_dead_pop) instead, so its descriptor is never reused while
         Ruby may still name it. */

      #define WSK_MAX_MSG (((intptr_t)1024) * ((intptr_t)1024))
      #define WSK_MAX_FRAME (WSK_MAX_MSG + 14)
      #define WSK_CLOSING 1u
      #define WSK_WWAIT 2u
      #define WSK_PING_NEXT 4u
      #define WSK_CORKED 8u
      #define WSK_DEAD 16u
      #define WSK_WAITING 32u
      #define WSK_NOBUFS 64u
      #define WSK_SEEN 128u
      #define WSK_FRAG 256u
      #define WSK_FRESH 512u /* opened since its slot's last heartbeat round */
      #define WSK_PROBED 1024u /* sent the idle probe since it was last heard from */

      /* A frame (or a socket's own bytes). Shared frames (own 0) are never
         written to once built; own 1 is a socket's buffer still being added to,
         own 2 one sealed by a shared frame queued after it. */
      typedef struct wsk_f { uint32_t refs, len, cap, own; unsigned char d[]; } wsk_f;
      /* What is queued for a socket, oldest first; off bytes of the first are written. */
      typedef struct wsk_q { wsk_f **e; uint32_t head, n, cap, off; uint64_t bytes; } wsk_q;
      /* A subscription: its identifier, the Ruby object index (0: none), and its
         first stream with the slot it holds in that stream's list. */
      typedef struct { uint32_t ident, obj, stream, pos; } wsk_sub;
      typedef struct { uint32_t ident, stream, pos, pad; } wsk_xs; /* a subscription's later streams */
      /* What a socket holds only some of the time, allocated on first use. */
      typedef struct wsk_x {
        wsk_sub *subs; uint32_t nsubs, csubs;
        wsk_xs *xs; uint32_t nxs, cxs;
        unsigned char *in; uint32_t inlen, incap;   /* a frame split across reads */
        unsigned char *frag; uint32_t fraglen, fragcap, frag_op, pad;
      } wsk_x;
      typedef struct wsk { int32_t fd; uint32_t flags; int64_t last_ms; wsk_q *q; wsk_x *x; wsk_sub sub; } wsk;
      typedef struct { unsigned char *raw, *prefix; uint32_t rawlen, plen; uint64_t stamp, hash; wsk_f *frame, *confirm; } wsk_id;
      typedef struct { int32_t fd; uint32_t ident; } wsk_se;
      typedef struct { wsk_se *e; uint32_t n, cap, used, pad; } wsk_st;
      typedef struct { int32_t *a; uint32_t n, cap; } wsk_list;
      /* An open-addressing index of ids (0: an empty slot), by a hash of their
         bytes: linear probing, backward-shift deletion. cap is a power of two
         (what was allocated), kept at least twice used. */
      typedef struct { uint32_t *a; uint32_t cap, used; } wsk_ix;
      /* A kept request head (the upgrade's target and the header lines an app
         may read later), shared by every socket that sent the same one. */
      typedef struct { uint64_t hash; uint32_t refs, len; unsigned char d[]; } wsk_hd;
      #define WSK_PATHS 8

      typedef struct wsk_l {
        int pfd;
        wsk **fds; uint32_t nfds, count;
        wsk_id *ids; uint32_t nids, cids; wsk_list idfree;
        wsk_st *st; uint32_t nst, cst; wsk_list stfree;
        wsk_list cork, cork2, dead, waiting, nobufs, built;
        int32_t *rfd; int64_t *rms; uint32_t rhead, rn, rcap; /* heartbeats waiting to ride */
        wsk_f *fpool[64]; uint32_t nfpool;
        wsk_q *qpool[256]; uint32_t nqpool;
        wsk_f *ping, *probe;
        uint64_t stamp, max_queue;
        int64_t now;
        uint32_t ping_cursor;
        intptr_t io[4]; /* writes, partial, ENOBUFS, retries */
        /* the input being read: one socket at a time (rusp_ws_begin .. rusp_ws_end) */
        wsk *cur; unsigned char *pb; intptr_t pn, po; int pk; /* 1 caller's read buffer, 2 caller's merge buffer, 3 the socket's own */
        intptr_t moff, mlen; unsigned char *mp; int mfrag;
        /* identifiers by their escaped bytes (rusp_ws_known_sub) */
        wsk_ix idix;
        /* kept request heads by id, the index of them by bytes, and the head
           id of each descriptor's socket (hof[fd], 0: none; nhof allocated) */
        wsk_hd **hds; uint32_t nhds, chds; wsk_list hdfree;
        wsk_ix hdix;
        uint32_t *hof; uint32_t nhof;
        /* the handshake (rusp_ws_hs): the cable paths, their lengths, flags
           (WSK_HS_ANY_ORIGIN), and where a head is assembled (hsb, hscap bytes) */
        unsigned char *paths[WSK_PATHS]; uint32_t plens[WSK_PATHS], npaths, hsflags;
        unsigned char *hsb; uint32_t hscap;
        unsigned char *gb; /* WSK_GATHER bytes: a socket's small frames joined for one write */
      } wsk_l;

      #define WSK_L(h) ((wsk_l *)(intptr_t)(h))

      static int wsk_push(wsk_list *L, int32_t v) {
        if (L->n == L->cap) {
          uint32_t c = L->cap ? L->cap * 2 : 64;
          int32_t *a = realloc(L->a, (size_t)c * sizeof *a);
          if (!a) return -1;
          L->a = a; L->cap = c;
        }
        L->a[L->n++] = v;
        return 0;
      }

      static wsk *wsk_get(wsk_l *l, intptr_t fd) { return fd >= 0 && (uintptr_t)fd < l->nfds ? l->fds[fd] : NULL; }
      static wsk_id *wsk_ident(wsk_l *l, intptr_t cid) { return cid > 0 && (uintptr_t)cid < l->nids && l->ids[cid].prefix ? &l->ids[cid] : NULL; }
      static wsk_st *wsk_stream(wsk_l *l, intptr_t sid) { return sid > 0 && (uintptr_t)sid < l->nst && l->st[sid].used ? &l->st[sid] : NULL; }

      static int64_t wsk_mono_ms(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }

      static int wsk_watch(wsk_l *l, int fd, int add) {
      #ifdef WSK_KQ
        struct kevent ev;
        EV_SET(&ev, fd, EVFILT_WRITE, add ? EV_ADD : EV_DELETE, 0, 0, NULL);
        return kevent(l->pfd, &ev, 1, NULL, 0, NULL);
      #else
        struct epoll_event ev; memset(&ev, 0, sizeof ev); ev.data.fd = fd;
        ev.events = EPOLLIN | EPOLLRDHUP | (add ? EPOLLOUT : 0);
        return epoll_ctl(l->pfd, EPOLL_CTL_MOD, fd, &ev);
      #endif
      }

      /* Bytes the kernel still holds in fd's send queue; -1 if unknown. */
      static intptr_t wsk_unsent(int fd) {
      #if defined(SO_NWRITE)
        int n = 0; socklen_t len = sizeof n;
        return getsockopt(fd, SOL_SOCKET, SO_NWRITE, &n, &len) == 0 ? (intptr_t)n : -1;
      #elif defined(__linux__)
        int n = 0;
        return ioctl(fd, TIOCOUTQ, &n) == 0 ? (intptr_t)n : -1;
      #else
        (void)fd; return -1;
      #endif
      }

      /* ---- frames ---------------------------------------------------------- */

      static uint32_t wsk_hdr_len(uint64_t n) { return n < 126 ? 2 : n < 65536 ? 4 : 10; }
      static uint32_t wsk_hdr(unsigned char *o, int op, uint64_t n) {
        o[0] = (unsigned char)(0x80 | op);
        if (n < 126) { o[1] = (unsigned char)n; return 2; }
        if (n < 65536) { o[1] = 126; o[2] = (unsigned char)(n >> 8); o[3] = (unsigned char)n; return 4; }
        o[1] = 127;
        for (int i = 0; i < 8; i++) o[2 + i] = (unsigned char)(n >> (56 - 8 * i));
        return 10;
      }

      static wsk_f *wsk_f_new(uint64_t cap) {
        if (cap > 0x7fffffffu) return NULL;
        wsk_f *f = malloc(sizeof *f + (size_t)cap);
        if (!f) return NULL;
        f->refs = 1; f->len = 0; f->cap = (uint32_t)cap; f->own = 0;
        return f;
      }

      static void wsk_unref(wsk_l *l, wsk_f *f) {
        if (--f->refs) return;
        if (f->own && f->cap <= 16384 && l->nfpool < 64) { f->len = 0; f->refs = 1; f->own = 1; l->fpool[l->nfpool++] = f; return; }
        free(f);
      }

      /* ---- output queues ------------------------------------------------------ */

      static wsk_q *wsk_q_get(wsk_l *l) {
        if (l->nqpool) return l->qpool[--l->nqpool];
        wsk_q *q = calloc(1, sizeof *q);
        if (!q) return NULL;
        q->e = malloc(4 * sizeof *q->e);
        if (!q->e) { free(q); return NULL; }
        q->cap = 4;
        return q;
      }

      static void wsk_q_put(wsk_l *l, wsk_q *q) {
        while (q->n) { wsk_unref(l, q->e[q->head & (q->cap - 1)]); q->head++; q->n--; }
        q->head = 0; q->off = 0; q->bytes = 0;
        if (q->cap <= 16 && l->nqpool < 256) { l->qpool[l->nqpool++] = q; return; }
        free(q->e); free(q);
      }

      static wsk_f *wsk_q_tail(wsk_q *q) { return q->n ? q->e[(q->head + q->n - 1) & (q->cap - 1)] : NULL; }

      static int wsk_q_push(wsk_q *q, wsk_f *f) {
        if (q->n == q->cap) {
          uint32_t c = q->cap * 2;
          wsk_f **e = malloc((size_t)c * sizeof *e);
          if (!e) return -1;
          for (uint32_t i = 0; i < q->n; i++) e[i] = q->e[(q->head + i) & (q->cap - 1)];
          free(q->e); q->e = e; q->cap = c; q->head = 0;
        }
        q->e[(q->head + q->n) & (q->cap - 1)] = f;
        q->n++;
        q->bytes += f->len;
        return 0;
      }

      static uint64_t wsk_queued(wsk *s) { return s->q ? s->q->bytes - s->q->off : 0; }

      static void wsk_kill(wsk_l *l, wsk *s) {
        if (s->flags & WSK_DEAD) return;
        s->flags |= WSK_DEAD;
        wsk_push(&l->dead, s->fd);
      }

      static void wsk_cork(wsk_l *l, wsk *s) {
        if (s->flags & WSK_CORKED) return;
        s->flags |= WSK_CORKED;
        wsk_push(&l->cork, s->fd);
      }

      /* Queues a shared frame behind whatever the socket has. */
      static void wsk_q_share(wsk_l *l, wsk_q *q, wsk_f *f) {
        wsk_f *t = wsk_q_tail(q);
        if (t && t->own == 1) t->own = 2;
        if (wsk_q_push(q, f) == 0) f->refs++;
      }

      /* A frame other sockets share, for socket s (a broadcast, a heartbeat). */
      static void wsk_share(wsk_l *l, wsk *s, wsk_f *f) {
        if (s->flags & WSK_DEAD) return;
        if (wsk_queued(s) > l->max_queue) { s->flags |= WSK_CLOSING; return; } /* a slow consumer: cut off at its flush */
        wsk_q *q = s->q;
        if (!q) { q = wsk_q_get(l); if (!q) return; s->q = q; }
        wsk_cork(l, s);
        wsk_q_share(l, q, f);
      }

      /* Room for n more bytes of the socket's own at the end of its queue (a
         heartbeat waiting to ride goes in first). NULL: the socket is cut off
         or there is no memory; the bytes are dropped. */
      static unsigned char *wsk_room(wsk_l *l, wsk *s, uint64_t n) {
        if (s->flags & WSK_DEAD) return NULL;
        if (wsk_queued(s) > l->max_queue || n > 0x7fff0000u) { s->flags |= WSK_CLOSING; return NULL; }
        wsk_q *q = s->q;
        if (!q) { q = wsk_q_get(l); if (!q) return NULL; s->q = q; }
        if (s->flags & WSK_PING_NEXT) {
          s->flags &= ~WSK_PING_NEXT;
          if (!(s->flags & WSK_CLOSING) && l->ping) wsk_q_share(l, q, l->ping);
        }
        wsk_cork(l, s);
        wsk_f *t = wsk_q_tail(q);
        if (t && t->own == 1) {
          if ((uint64_t)t->len + n > t->cap) {
            uint64_t c = (uint64_t)t->cap * 2;
            while (c < (uint64_t)t->len + n) c *= 2;
            if (c > 0x7fffffffu) return NULL;
            wsk_f *g = realloc(t, sizeof *g + (size_t)c);
            if (!g) return NULL;
            g->cap = (uint32_t)c;
            q->e[(q->head + q->n - 1) & (q->cap - 1)] = g;
            t = g;
          }
          unsigned char *p = t->d + t->len;
          t->len += (uint32_t)n;
          q->bytes += n;
          return p;
        }
        wsk_f *f = NULL;
        if (n <= 16384 && l->nfpool) f = l->fpool[--l->nfpool];
        else f = wsk_f_new(n < 1024 ? 1024 : n);
        if (!f) return NULL;
        if (f->cap < n) { /* (a pooled buffer is at least 1 KB; n <= 16 KB here) */
          wsk_f *g = realloc(f, sizeof *g + (size_t)n);
          if (!g) { free(f); return NULL; }
          f = g; f->cap = (uint32_t)n;
        }
        f->own = 1; f->len = 0;
        if (wsk_q_push(q, f) != 0) { free(f); return NULL; }
        f->len = (uint32_t)n;
        q->bytes += n;
        return f->d;
      }

      static void wsk_frame_own(wsk_l *l, wsk *s, int op, const unsigned char *p, uint64_t n) {
        unsigned char *o = wsk_room(l, s, wsk_hdr_len(n) + n);
        if (!o) return;
        o += wsk_hdr(o, op, n);
        if (n) memcpy(o, p, (size_t)n);
      }

      static void wsk_fail(wsk_l *l, wsk *s, int code) {
        unsigned char b[2] = { (unsigned char)(code >> 8), (unsigned char)code };
        wsk_frame_own(l, s, 8, b, 2);
        s->flags |= WSK_CLOSING;
      }

      /* ---- writing -------------------------------------------------------------- */

      static void wsk_drained(wsk_l *l, wsk *s) {
        wsk_q *q = s->q;
        if (q) { s->q = NULL; wsk_q_put(l, q); }
        if (s->flags & WSK_WWAIT) { s->flags &= ~WSK_WWAIT; wsk_watch(l, s->fd, 0); }
        if (s->flags & WSK_CLOSING) wsk_kill(l, s);
      }

      /* The socket takes no more for now: wait for the poller to say it
         drained, or (ENOBUFS, which no readiness event announces) retry from
         the next tick. */
      static void wsk_blocked(wsk_l *l, wsk *s, int nobufs) {
        if (s->flags & WSK_WWAIT) return;
        s->flags |= WSK_WWAIT;
        s->last_ms = l->now; /* the write timeout counts from here */
        if (!(s->flags & WSK_WAITING)) { s->flags |= WSK_WAITING; wsk_push(&l->waiting, s->fd); }
        if ((nobufs || wsk_watch(l, s->fd, 1) < 0) && !(s->flags & WSK_NOBUFS)) {
          s->flags |= WSK_NOBUFS;
          wsk_push(&l->nobufs, s->fd);
        }
      }

      #define WSK_GATHER 16384

      /* TLS terminated by the server (lib/rusp/server/tls_server.rb sets
         these through rusp_ws_set_io): the sockets' output goes through its
         write, which answers as rusp_write does (bytes taken, -1 try again
         with the same bytes, -3 out of network buffers, -2 error), and a
         socket is closed by its close (the session goes with it). Unset,
         the plain calls below. */
      static intptr_t (*wsk_io_write)(intptr_t fd, const char *p, intptr_t len) = 0;
      static intptr_t (*wsk_io_close)(intptr_t fd) = 0;
      intptr_t rusp_ws_set_io(intptr_t w, intptr_t c) {
        wsk_io_write = (intptr_t (*)(intptr_t, const char *, intptr_t))(intptr_t)w;
        wsk_io_close = (intptr_t (*)(intptr_t))(intptr_t)c;
        return 0;
      }

      /* Writes what is queued, up to 64 frames and 256 KB a call. */
      static void wsk_flush(wsk_l *l, wsk *s) {
        if (s->flags & WSK_DEAD) return;
        wsk_q *q = s->q;
        if (!q || q->n == 0) { wsk_drained(l, s); return; }
        if (q->bytes - q->off > l->max_queue) { wsk_kill(l, s); return; }
        if (wsk_io_write) {
          /* One frame at a time, each offered again from the same byte
             until it is taken (an encrypted record of it may be held). */
          for (;;) {
            wsk_f *f = q->e[q->head & (q->cap - 1)];
            intptr_t len = (intptr_t)f->len - (intptr_t)q->off;
            intptr_t w = len > 0 ? wsk_io_write(s->fd, (const char *)f->d + q->off, len) : 0;
            if (w == -1) { l->io[1]++; wsk_blocked(l, s, 0); return; }
            if (w == -3) { l->io[2]++; wsk_blocked(l, s, 1); return; }
            if (w < 0) { wsk_kill(l, s); return; }
            l->io[0]++;
            if (s->flags & WSK_WWAIT) s->last_ms = l->now;
            if (w < len) { q->off += (uint32_t)w; l->io[1]++; wsk_blocked(l, s, 0); return; }
            q->bytes -= f->len;
            q->off = 0;
            q->head++; q->n--;
            wsk_unref(l, f);
            if (q->n == 0) { wsk_drained(l, s); return; }
          }
        }
        for (;;) {
          struct iovec iov[64];
          int k = 0;
          size_t tot = 0;
          for (uint32_t i = 0; i < q->n && k < 64 && tot < 262144; i++) {
            wsk_f *f = q->e[(q->head + i) & (q->cap - 1)];
            uint32_t o = i == 0 ? q->off : 0;
            if (f->len <= o) continue;
            iov[k].iov_base = f->d + o; iov[k].iov_len = f->len - o;
            tot += f->len - o; k++;
          }
          ssize_t w = 0;
          if (k == 1) {
      #ifdef MSG_NOSIGNAL
            w = send(s->fd, iov[0].iov_base, iov[0].iov_len, MSG_NOSIGNAL);
      #else
            w = write(s->fd, iov[0].iov_base, iov[0].iov_len);
      #endif
          } else if (k > 1 && tot <= WSK_GATHER && (l->gb || (l->gb = malloc(WSK_GATHER)))) {
            /* Small frames (a burst of broadcasts, a heartbeat riding on a
               reply) are joined into one buffer: the kernel takes a plain
               write of it for less than a gather of the pieces (eight
               150-byte frames: ~2,000 instructions less a send). */
            size_t o = 0;
            for (int j = 0; j < k; j++) { memcpy(l->gb + o, iov[j].iov_base, iov[j].iov_len); o += iov[j].iov_len; }
      #ifdef MSG_NOSIGNAL
            w = send(s->fd, l->gb, o, MSG_NOSIGNAL);
      #else
            w = write(s->fd, l->gb, o);
      #endif
          } else if (k > 1) {
            struct msghdr m; memset(&m, 0, sizeof m);
            m.msg_iov = iov; m.msg_iovlen = k;
      #ifdef MSG_NOSIGNAL
            w = sendmsg(s->fd, &m, MSG_NOSIGNAL);
      #else
            w = sendmsg(s->fd, &m, 0);
      #endif
          }
          if (w < 0) {
            int e = errno;
            if (e == EAGAIN || e == EWOULDBLOCK || e == EINTR) { l->io[1]++; wsk_blocked(l, s, 0); }
            else if (e == ENOBUFS || e == ENOMEM) { l->io[2]++; wsk_blocked(l, s, 1); }
            else wsk_kill(l, s);
            return;
          }
          l->io[0]++;
          if (s->flags & WSK_WWAIT) s->last_ms = l->now; /* draining: not stalled */
          size_t left = (size_t)w;
          while (q->n) {
            wsk_f *f = q->e[q->head & (q->cap - 1)];
            size_t avail = f->len - q->off;
            if (left < avail) { q->off += (uint32_t)left; break; }
            left -= avail;
            q->bytes -= f->len;
            q->off = 0;
            q->head++; q->n--;
            wsk_unref(l, f);
          }
          if (q->n == 0) { wsk_drained(l, s); return; }
          if ((size_t)w < tot) { l->io[1]++; wsk_blocked(l, s, 0); return; } /* the kernel took part: full */
        }
      }

      /* ---- the context ------------------------------------------------------------ */

      intptr_t rusp_ws_loop(intptr_t pfd, intptr_t max_queue) {
        wsk_l *l = calloc(1, sizeof *l);
        if (!l) return 0;
        l->pfd = (int)pfd;
        l->max_queue = (uint64_t)max_queue;
        l->nids = 1; l->nst = 1; /* ids start at 1 */
        l->probe = wsk_f_new(2);
        if (l->probe) { l->probe->d[0] = 0x89; l->probe->d[1] = 0; l->probe->len = 2; }
        return (intptr_t)(intptr_t)l;
      }

      intptr_t rusp_ws_set_poller(intptr_t h, intptr_t pfd) { WSK_L(h)->pfd = (int)pfd; return 0; }
      intptr_t rusp_ws_pass(intptr_t h, intptr_t now) { WSK_L(h)->now = now; return 0; }
      intptr_t rusp_ws_count(intptr_t h) { return WSK_L(h)->count; }
      intptr_t rusp_ws_slots(intptr_t h) { return WSK_L(h)->nfds; }
      intptr_t rusp_ws_corked(intptr_t h) { return WSK_L(h)->cork.n; }
      intptr_t rusp_ws_stat(intptr_t h, intptr_t k) { return k >= 0 && k < 4 ? WSK_L(h)->io[k] : k == 4 ? (intptr_t)WSK_L(h)->waiting.n : (intptr_t)WSK_L(h)->nobufs.n; }
      intptr_t rusp_ws_stat_reset(intptr_t h) { memset(WSK_L(h)->io, 0, sizeof WSK_L(h)->io); return 0; }

      /* A socket after its upgrade: `len` bytes of output already made for it
         (the 101 and the welcome) and, when `closing`, nothing more after them. */
      static wsk *wsk_open(wsk_l *l, intptr_t fd, intptr_t now) {
        if (fd < 0 || fd > 0x7ffffff) return NULL;
        if ((uintptr_t)fd >= l->nfds) {
          uint32_t c = l->nfds ? l->nfds : 64;
          while (c <= (uint32_t)fd) c *= 2;
          wsk **a = realloc(l->fds, (size_t)c * sizeof *a);
          if (!a) return NULL;
          memset(a + l->nfds, 0, (size_t)(c - l->nfds) * sizeof *a);
          l->fds = a; l->nfds = c;
        }
        if (l->fds[fd]) return NULL;
        wsk *k = calloc(1, sizeof *k);
        if (!k) return NULL;
        k->fd = (int32_t)fd;
        k->flags = WSK_FRESH;
        k->last_ms = now;
        l->fds[fd] = k;
        l->count++;
        return k;
      }

      static void wsk_head_drop(wsk_l *l, intptr_t fd);

      intptr_t rusp_ws_open(intptr_t h, intptr_t fd, intptr_t now, const char *s, intptr_t len, intptr_t closing) {
        wsk_l *l = WSK_L(h);
        if (len < 0) return -1;
        wsk *k = wsk_open(l, fd, now);
        if (!k) return -1;
        if (len > 0) {
          unsigned char *o = wsk_room(l, k, (uint64_t)len);
          if (o) memcpy(o, s, (size_t)len);
        }
        if (closing) k->flags |= WSK_CLOSING;
        return 0;
      }

      /* 1: an open socket of this context; 2: one marked dead; 0: none. */
      intptr_t rusp_ws_has(intptr_t h, intptr_t fd) {
        wsk *s = wsk_get(WSK_L(h), fd);
        return s ? ((s->flags & WSK_DEAD) ? 2 : 1) : 0;
      }

      intptr_t rusp_ws_closing(intptr_t h, intptr_t fd) {
        wsk *s = wsk_get(WSK_L(h), fd);
        return !s || (s->flags & (WSK_CLOSING | WSK_DEAD)) ? 1 : 0;
      }

      intptr_t rusp_ws_close_after(intptr_t h, intptr_t fd) {
        wsk *s = wsk_get(WSK_L(h), fd);
        if (s) s->flags |= WSK_CLOSING;
        return 0;
      }

      intptr_t rusp_ws_kill(intptr_t h, intptr_t fd) {
        wsk_l *l = WSK_L(h);
        wsk *s = wsk_get(l, fd);
        if (s) wsk_kill(l, s);
        return 0;
      }

      intptr_t rusp_ws_dead_pop(intptr_t h) {
        wsk_l *l = WSK_L(h);
        while (l->dead.n) {
          int32_t fd = l->dead.a[--l->dead.n];
          wsk *s = wsk_get(l, fd);
          if (s && (s->flags & WSK_DEAD)) return fd;
        }
        return -1;
      }

      static void wsk_unstream(wsk_l *l, uint32_t sid, uint32_t pos, int32_t fd, uint32_t cid);

      /* Frees socket fd and closes its descriptor (after Ruby's callbacks). */
      intptr_t rusp_ws_free(intptr_t h, intptr_t fd) {
        wsk_l *l = WSK_L(h);
        wsk *s = wsk_get(l, fd);
        if (!s) return -1;
        /* stream entries left behind (Ruby removes them first) */
        if (s->sub.ident && s->sub.stream) wsk_unstream(l, s->sub.stream, s->sub.pos, s->fd, s->sub.ident);
        wsk_x *x = s->x;
        if (x) {
          for (uint32_t i = 0; i < x->nsubs; i++)
            if (x->subs[i].stream) wsk_unstream(l, x->subs[i].stream, x->subs[i].pos, s->fd, x->subs[i].ident);
          for (uint32_t i = 0; i < x->nxs; i++) wsk_unstream(l, x->xs[i].stream, x->xs[i].pos, s->fd, x->xs[i].ident);
        }
        if (s->q) wsk_q_put(l, s->q);
        if (x) { free(x->subs); free(x->xs); free(x->in); free(x->frag); free(x); }
        l->fds[fd] = NULL;
        l->count--;
        free(s);
        wsk_head_drop(l, fd);
        if (wsk_io_close) wsk_io_close(fd); else close((int)fd);
        return 0;
      }

      /* The loop is ending: every socket closed, no callbacks. */
      intptr_t rusp_ws_close_all(intptr_t h) {
        wsk_l *l = WSK_L(h);
        for (uint32_t fd = 0; fd < l->nfds; fd++) if (l->fds[fd]) rusp_ws_free(h, fd);
        l->cork.n = l->cork2.n = l->dead.n = l->waiting.n = l->nobufs.n = 0;
        l->rhead = l->rn = 0;
        return 0;
      }

      /* ---- input ------------------------------------------------------------------ */

      static wsk_x *wsk_x_get(wsk *s) {
        if (!s->x) s->x = calloc(1, sizeof *s->x);
        return s->x;
      }

      static void wsk_x_trim(wsk *s) {
        wsk_x *x = s->x;
        if (!x || x->nsubs || x->nxs || x->inlen || x->fraglen || x->frag_op) return;
        free(x->subs); free(x->xs); free(x->in); free(x->frag); free(x);
        s->x = NULL;
      }

      /* Appends n bytes to buffer *b (length *len, capacity *cap), at most max in all. */
      static int wsk_grow_put(unsigned char **b, uint32_t *len, uint32_t *cap, const unsigned char *p, uint64_t n, uint64_t max) {
        uint64_t need = (uint64_t)*len + n;
        if (need > max) return -1;
        if (need > *cap) {
          uint64_t c = *cap ? *cap : 256;
          while (c < need) c *= 2;
          if (c > max) c = max;
          unsigned char *nb = realloc(*b, (size_t)c);
          if (!nb) return -1;
          *b = nb; *cap = (uint32_t)c;
        }
        if (n) memcpy(*b + *len, p, (size_t)n);
        *len = (uint32_t)need;
        return 0;
      }

      static void wsk_unmask(unsigned char *b, intptr_t m, intptr_t p, intptr_t n) {
        unsigned char key[4] = { b[m], b[m + 1], b[m + 2], b[m + 3] };
        uint32_t k32; memcpy(&k32, key, 4);
        uint64_t k64 = ((uint64_t)k32 << 32) | k32;
        intptr_t i = 0;
        for (; i + 8 <= n; i += 8) { uint64_t v; memcpy(&v, b + p + i, 8); v ^= k64; memcpy(b + p + i, &v, 8); }
        for (; i < n; i++) b[p + i] ^= key[i & 3];
      }

      #define WSK_CARRY_MAX (WSK_MAX_FRAME + 2 * 65536)

      /* A close code an endpoint may send (RFC 6455 7.4.1-2, IANA): 1000-1003,
         1007-1014, 3000-4999. 1004-1006 and 1015 are never sent, the rest of
         0-2999 is reserved. */
      static int wsk_close_code_ok(int c) {
        return (c >= 1000 && c <= 1003) || (c >= 1007 && c <= 1014) || (c >= 3000 && c <= 4999);
      }

      /* Is s[0, n) UTF-8 (no overlong form, surrogate, or code point past U+10FFFF)? */
      static int wsk_utf8(const unsigned char *s, intptr_t n) {
        intptr_t i = 0;
        while (i < n) {
          unsigned char c = s[i];
          if (c < 0x80) { i++; continue; }
          intptr_t k;
          unsigned int cp, min;
          if (c >= 0xC2 && c <= 0xDF) { k = 1; cp = c & 0x1F; min = 0x80; }
          else if (c >= 0xE0 && c <= 0xEF) { k = 2; cp = c & 0x0F; min = 0x800; }
          else if (c >= 0xF0 && c <= 0xF4) { k = 3; cp = c & 0x07; min = 0x10000; }
          else return 0;
          if (n - i <= k) return 0;
          for (intptr_t j = 1; j <= k; j++) {
            unsigned char d = s[i + j];
            if ((d & 0xC0) != 0x80) return 0;
            cp = (cp << 6) | (d & 0x3F);
          }
          if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return 0;
          i += k + 1;
        }
        return 1;
      }

      /* Bytes read from socket fd: r in rb (the loop's read buffer), or, with
         rb NULL, r in s. They follow what the socket carried from earlier
         reads; parsing starts in rb itself when nothing was carried, in wb
         (wcap bytes) when what was carried and the new bytes fit there, else
         in the socket's own buffer. Then rusp_ws_next for each message and
         rusp_ws_end. Answers -1 when the socket is not being read (closing). */
      static intptr_t wsk_begin(wsk_l *l, intptr_t fd, unsigned char *rb, const unsigned char *s, intptr_t r, unsigned char *wb, intptr_t wcap, intptr_t now) {
        l->cur = NULL; l->mfrag = 0;
        wsk *k = wsk_get(l, fd);
        if (!k || r < 0) return -1;
        if (!(k->flags & WSK_WWAIT)) k->last_ms = now; /* a socket waiting to write is timed from its last progress */
        k->flags &= ~WSK_PROBED;
        if (k->flags & (WSK_CLOSING | WSK_DEAD)) { /* closing: what it sends is not read */
          if (k->x && k->x->inlen) { k->x->inlen = 0; wsk_x_trim(k); }
          return -1;
        }
        const unsigned char *src = rb ? rb : s;
        wsk_x *x = k->x;
        intptr_t c = x ? (intptr_t)x->inlen : 0;
        if (c == 0 && rb) {
          l->pb = rb; l->pn = r; l->pk = 1;
        } else if (wb && c + r <= wcap) {
          memcpy(wb, x->in, (size_t)c);
          if (r) memcpy(wb + c, src, (size_t)r);
          x->inlen = 0;
          l->pb = wb; l->pn = c + r; l->pk = 2;
        } else {
          x = wsk_x_get(k);
          if (!x || wsk_grow_put(&x->in, &x->inlen, &x->incap, src, (uint64_t)r, WSK_CARRY_MAX) != 0) {
            wsk_fail(l, k, 1009);
            return -1;
          }
          l->pb = x->in; l->pn = x->inlen; l->pk = 3;
        }
        l->po = 0;
        l->cur = k;
        return 0;
      }

      intptr_t rusp_ws_begin(intptr_t h, intptr_t fd, void *rb, intptr_t r, void *wb, intptr_t wcap, intptr_t now) {
        return wsk_begin(WSK_L(h), fd, rb, NULL, r, wb, wcap, now);
      }
      intptr_t rusp_ws_begin_s(intptr_t h, intptr_t fd, const char *s, intptr_t r, intptr_t now) {
        return wsk_begin(WSK_L(h), fd, NULL, (const unsigned char *)s, r, NULL, 0, now);
      }

      /* The next complete message of the input begun: 1 at [moff, moff + mlen)
         of the read buffer, 2 of the merge buffer, 3 elsewhere (rusp_ws_take
         copies it out); 0 when the rest is an incomplete frame (carried to the
         next read); -1 when the socket stopped being read (a close, a protocol
         error: its close frame is queued). Control frames are answered here. */
      intptr_t rusp_ws_next(intptr_t h) {
        wsk_l *l = WSK_L(h);
        wsk *k = l->cur;
        if (!k) return -1;
        if (l->mfrag) { /* the fragmented message handed out last time */
          l->mfrag = 0;
          wsk_x *x = k->x;
          if (x) {
            x->fraglen = 0; x->frag_op = 0;
            if (x->fragcap > 65536) { free(x->frag); x->frag = NULL; x->fragcap = 0; }
          }
        }
        unsigned char *b = l->pb;
        intptr_t len = l->pn;
        while (len - l->po >= 2) {
          if (k->flags & (WSK_CLOSING | WSK_DEAD)) return -1;
          intptr_t off = l->po;
          int b0 = b[off], b1 = b[off + 1];
          int fin = (b0 & 0x80) != 0, op = b0 & 0x0f;
          if ((b1 & 0x80) == 0 || (b0 & 0x70) != 0) { wsk_fail(l, k, 1002); return -1; } /* clients mask; no extension */
          intptr_t plen = b1 & 0x7f, hdr = 2;
          if (plen == 126) {
            if (len - off < 4) break;
            plen = ((intptr_t)b[off + 2] << 8) | b[off + 3];
            hdr = 4;
          } else if (plen == 127) {
            if (len - off < 10) break;
            if (b[off + 2] || b[off + 3] || b[off + 4] || b[off + 5] || b[off + 6]) { wsk_fail(l, k, 1009); return -1; }
            plen = ((intptr_t)b[off + 7] << 16) | ((intptr_t)b[off + 8] << 8) | b[off + 9];
            hdr = 10;
          }
          if (plen > WSK_MAX_MSG) { wsk_fail(l, k, 1009); return -1; }
          if (op >= 8 && (plen > 125 || !fin)) { wsk_fail(l, k, 1002); return -1; } /* control frames: short, whole */
          intptr_t need = hdr + 4 + plen;
          if (len - off < need) break;
          intptr_t m = off + hdr, p = m + 4;
          if (plen > 0) wsk_unmask(b, m, p, plen);
          l->po = off + need;
          if (op == 1 || op == 2) {
            if (k->flags & WSK_FRAG) { wsk_fail(l, k, 1002); return -1; } /* a new message inside a fragmented one */
            if (fin) {
              if (l->pk == 3) { l->mp = b + p; l->mlen = plen; return 3; }
              l->moff = p; l->mlen = plen;
              return l->pk;
            }
            wsk_x *x = wsk_x_get(k);
            if (!x) { wsk_fail(l, k, 1011); return -1; }
            x->fraglen = 0;
            if (wsk_grow_put(&x->frag, &x->fraglen, &x->fragcap, b + p, (uint64_t)plen, WSK_MAX_MSG) != 0) { wsk_fail(l, k, 1009); return -1; }
            x->frag_op = (uint32_t)op;
            k->flags |= WSK_FRAG;
          } else if (op == 0) {
            wsk_x *x = k->x;
            if (!(k->flags & WSK_FRAG) || !x) { wsk_fail(l, k, 1002); return -1; } /* a continuation of nothing */
            if (wsk_grow_put(&x->frag, &x->fraglen, &x->fragcap, b + p, (uint64_t)plen, WSK_MAX_MSG) != 0) { wsk_fail(l, k, 1009); return -1; }
            if (fin) {
              k->flags &= ~WSK_FRAG;
              l->mfrag = 1;
              l->mp = x->frag; l->mlen = x->fraglen;
              return 3;
            }
          } else if (op == 8) {
            /* RFC 6455 5.5.1, 7.4: a close carries nothing, or a code an
               endpoint may send and a UTF-8 reason. That is answered with
               the same code; anything else is a protocol error (1002; 1007
               for a reason that is not UTF-8), not echoed. */
            if (plen == 0) {
              wsk_frame_own(l, k, 8, b + p, 0);
            } else if (plen == 1 || !wsk_close_code_ok(((int)b[p] << 8) | b[p + 1])) {
              wsk_fail(l, k, 1002);
              return -1;
            } else if (!wsk_utf8(b + p + 2, plen - 2)) {
              wsk_fail(l, k, 1007);
              return -1;
            } else {
              wsk_frame_own(l, k, 8, b + p, 2);
            }
            k->flags |= WSK_CLOSING;
            return -1;
          } else if (op == 9) {
            wsk_frame_own(l, k, 0xA, b + p, (uint64_t)plen);
          } else if (op != 0xA) {
            wsk_fail(l, k, 1002);
            return -1;
          }
        }
        return 0;
      }

      intptr_t rusp_ws_moff(intptr_t h) { return WSK_L(h)->moff; }
      intptr_t rusp_ws_mlen(intptr_t h) { return WSK_L(h)->mlen; }

      /* Copies a message answered with 3 into big (at least mlen bytes). */
      intptr_t rusp_ws_take(intptr_t h, void *big) {
        wsk_l *l = WSK_L(h);
        if (!l->cur) return -1;
        if (l->mlen == 0) return 0; /* (an empty message from empty fragments: nothing was buffered) */
        if (!l->mp) return -1;
        memcpy(big, l->mp, (size_t)l->mlen);
        return l->mlen;
      }

      /* The same, as a String (an interpreter). */
      const char *rusp_ws_take_bin(intptr_t h) {
        wsk_l *l = WSK_L(h);
        sp_ffi_bin_len = l->cur && l->mp ? (int)l->mlen : 0;
        return l->mp ? (const char *)l->mp : "";
      }

      /* The input's unparsed rest is carried to the next read. */
      intptr_t rusp_ws_end(intptr_t h) {
        wsk_l *l = WSK_L(h);
        wsk *k = l->cur;
        l->cur = NULL; l->mp = NULL;
        if (!k) return 0;
        if (l->mfrag) {
          l->mfrag = 0;
          wsk_x *x = k->x;
          if (x) { x->fraglen = 0; x->frag_op = 0; if (x->fragcap > 65536) { free(x->frag); x->frag = NULL; x->fragcap = 0; } }
        }
        intptr_t rest = l->pn - l->po;
        if (k->flags & (WSK_CLOSING | WSK_DEAD)) rest = 0;
        if (l->pk == 3) {
          wsk_x *x = k->x;
          if (x) {
            if (rest > 0 && l->po > 0) memmove(x->in, x->in + l->po, (size_t)rest);
            x->inlen = (uint32_t)rest;
            if (rest == 0 && x->incap > 65536) { free(x->in); x->in = NULL; x->incap = 0; }
          }
        } else if (rest > 0) {
          wsk_x *x = wsk_x_get(k);
          if (x) x->inlen = 0;
          if (!x || wsk_grow_put(&x->in, &x->inlen, &x->incap, l->pb + l->po, (uint64_t)rest, WSK_CARRY_MAX) != 0) wsk_fail(l, k, 1009);
        }
        wsk_x_trim(k);
        return 0;
      }

      /* ---- output --------------------------------------------------------------- */

      /* A message to one subscriber: {"identifier":...,"message":<payload>}. */
      intptr_t rusp_ws_send(intptr_t h, intptr_t fd, intptr_t cid, const char *s, intptr_t len) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        wsk_id *id = wsk_ident(l, cid);
        if (!k || !id || len < 0 || (k->flags & WSK_DEAD)) return 0;
        uint64_t n = (uint64_t)id->plen + (uint64_t)len + 1;
        unsigned char *o = wsk_room(l, k, wsk_hdr_len(n) + n);
        if (!o) return 0;
        o += wsk_hdr(o, 1, n);
        memcpy(o, id->prefix, id->plen); o += id->plen;
        if (len) memcpy(o, s, (size_t)len);
        o[len] = '}';
        return 1;
      }

      /* A live view's reply in the short form its client asked for at its
         join, [n,payload] (Rusp::LiveChannel#rusp_out): no cable envelope. */
      intptr_t rusp_ws_send_live(intptr_t h, intptr_t fd, intptr_t n, const char *s, intptr_t len) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || len < 0 || n < 0 || (k->flags & WSK_DEAD)) return 0;
        char num[24];
        int nl = 0;
        do { num[nl++] = (char)('0' + n % 10); n /= 10; } while (n > 0 && nl < 20);
        uint64_t tot = (uint64_t)nl + (uint64_t)len + 3;
        unsigned char *o = wsk_room(l, k, wsk_hdr_len(tot) + tot);
        if (!o) return 0;
        o += wsk_hdr(o, 1, tot);
        *o++ = '[';
        while (nl > 0) *o++ = (unsigned char)num[--nl];
        *o++ = ',';
        if (len) memcpy(o, s, (size_t)len);
        o[len] = ']';
        return 1;
      }

      /* A frame of opcode op around len bytes. */
      intptr_t rusp_ws_send_frame(intptr_t h, intptr_t fd, intptr_t op, const char *s, intptr_t len) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || len < 0 || (k->flags & WSK_DEAD)) return 0;
        wsk_frame_own(l, k, (int)(op & 15), (const unsigned char *)s, (uint64_t)len);
        return 1;
      }

      /* Bytes already framed. */
      intptr_t rusp_ws_send_raw(intptr_t h, intptr_t fd, const char *s, intptr_t len) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || len <= 0 || (k->flags & WSK_DEAD)) return 0;
        unsigned char *o = wsk_room(l, k, (uint64_t)len);
        if (o) memcpy(o, s, (size_t)len);
        return 1;
      }

      /* A frame built once and shared (the caller keeps its reference). */
      intptr_t rusp_ws_frame(intptr_t h, const char *s, intptr_t len) {
        (void)h;
        if (len < 0) return 0;
        wsk_f *f = wsk_f_new((uint64_t)len);
        if (!f) return 0;
        if (len) memcpy(f->d, s, (size_t)len);
        f->len = (uint32_t)len;
        return (intptr_t)(intptr_t)f;
      }

      intptr_t rusp_ws_share(intptr_t h, intptr_t fd, intptr_t fh) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || !fh) return 0;
        wsk_share(l, k, (wsk_f *)(intptr_t)fh);
        return 1;
      }

      /* Its own replies leave now, not at the end of the pass. */
      intptr_t rusp_ws_flush_now(intptr_t h, intptr_t fd) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || !(k->flags & WSK_CORKED) || (k->flags & (WSK_WWAIT | WSK_DEAD))) return 0;
        k->flags &= ~WSK_CORKED;
        wsk_flush(l, k);
        return 1;
      }

      /* The poller says fd takes bytes again. */
      intptr_t rusp_ws_writable(intptr_t h, intptr_t fd) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || !(k->flags & WSK_WWAIT)) return 0;
        wsk_flush(l, k);
        return 1;
      }

      /* Writes every corked socket. Fan-out pacing: at most `budget` (> 0)
         sockets whose next frame is a shared one are written per call; the
         rest stay corked for the next. Answers how many stay. */
      intptr_t rusp_ws_uncork(intptr_t h, intptr_t budget) {
        wsk_l *l = WSK_L(h);
        wsk_list list = l->cork;
        l->cork = l->cork2;
        l->cork.n = 0;
        intptr_t left = budget;
        for (uint32_t i = 0; i < list.n; i++) {
          wsk *k = wsk_get(l, list.a[i]);
          if (!k || !(k->flags & WSK_CORKED)) continue;
          if (k->flags & WSK_DEAD) { k->flags &= ~WSK_CORKED; continue; }
          int shared = k->q && k->q->n && k->q->e[k->q->head & (k->q->cap - 1)]->own == 0;
          if (shared && budget > 0) {
            if (left <= 0) { wsk_push(&l->cork, k->fd); continue; }
            left--;
          }
          k->flags &= ~WSK_CORKED;
          if (!(k->flags & WSK_WWAIT)) wsk_flush(l, k);
        }
        list.n = 0;
        l->cork2 = list;
        return l->cork.n;
      }

      /* ---- fan-out ------------------------------------------------------------------ */

      /* A broadcast to a stream's subscribers here: its frame is built once per
         identifier and shared by every socket (never copied per socket). */
      intptr_t rusp_ws_deliver(intptr_t h, intptr_t sid, const char *s, intptr_t len) {
        wsk_l *l = WSK_L(h);
        wsk_st *st = wsk_stream(l, sid);
        if (!st || !st->n || len < 0) return 0;
        l->stamp++;
        l->built.n = 0;
        intptr_t n = 0;
        for (uint32_t i = 0; i < st->n; i++) {
          wsk_se e = st->e[i];
          wsk *k = wsk_get(l, e.fd);
          if (!k || (k->flags & WSK_DEAD)) continue;
          wsk_id *id = wsk_ident(l, e.ident);
          if (!id) continue;
          if (id->stamp != l->stamp) {
            id->stamp = l->stamp;
            uint64_t pl = (uint64_t)id->plen + (uint64_t)len + 1;
            wsk_f *f = wsk_f_new(wsk_hdr_len(pl) + pl);
            id->frame = f;
            if (f) {
              unsigned char *o = f->d;
              o += wsk_hdr(o, 1, pl);
              memcpy(o, id->prefix, id->plen); o += id->plen;
              if (len) memcpy(o, s, (size_t)len);
              o[len] = '}';
              f->len = (uint32_t)(wsk_hdr_len(pl) + pl);
              wsk_push(&l->built, (int32_t)e.ident);
            }
          }
          if (id->frame) { wsk_share(l, k, id->frame); n++; }
        }
        for (uint32_t i = 0; i < l->built.n; i++) {
          wsk_id *id = &l->ids[l->built.a[i]];
          if (id->frame) { wsk_unref(l, id->frame); id->frame = NULL; }
        }
        l->built.n = 0;
        return n;
      }

      /* ---- indexes by bytes ---------------------------------------------------------- */

      static uint64_t wsk_hash(const unsigned char *s, intptr_t n) {
        uint64_t h = 1469598103934665603ULL; /* FNV-1a */
        for (intptr_t i = 0; i < n; i++) { h ^= s[i]; h *= 1099511628211ULL; }
        return h ? h : 1;
      }

      /* The bytes and hash of id in its table. */
      typedef const unsigned char *(*wsk_keyf)(wsk_l *l, uint32_t id, uint32_t *n, uint64_t *h);

      static uint32_t wsk_ix_find(const wsk_ix *ix, wsk_keyf kf, wsk_l *l, const unsigned char *s, intptr_t n, uint64_t h) {
        if (!ix->cap) return 0;
        uint32_t mask = ix->cap - 1;
        for (uint32_t i = (uint32_t)h & mask, probes = 0; probes < ix->cap; i = (i + 1) & mask, probes++) {
          uint32_t id = ix->a[i];
          if (!id) return 0;
          uint32_t kn; uint64_t kh;
          const unsigned char *k = kf(l, id, &kn, &kh);
          if (k && kh == h && (intptr_t)kn == n && memcmp(k, s, (size_t)n) == 0) return id;
        }
        return 0;
      }

      /* 0 added, -1 no room (no memory, or the index at its limit). */
      static int wsk_ix_add(wsk_ix *ix, wsk_keyf kf, wsk_l *l, uint32_t id, uint64_t h) {
        if ((uint64_t)(ix->used + 1) * 2 > ix->cap) {
          uint64_t c = ix->cap ? (uint64_t)ix->cap * 2 : 64;
          if (c > (1u << 24)) return -1;
          uint32_t *a = calloc((size_t)c, sizeof *a);
          if (!a) return -1;
          uint32_t mask = (uint32_t)c - 1;
          for (uint32_t i = 0; i < ix->cap; i++) {
            uint32_t e = ix->a[i];
            if (!e) continue;
            uint32_t kn; uint64_t kh;
            if (!kf(l, e, &kn, &kh)) continue;
            uint32_t j = (uint32_t)kh & mask;
            while (a[j]) j = (j + 1) & mask;
            a[j] = e;
          }
          free(ix->a);
          ix->a = a; ix->cap = (uint32_t)c;
        }
        uint32_t mask = ix->cap - 1, j = (uint32_t)h & mask;
        while (ix->a[j]) j = (j + 1) & mask;
        ix->a[j] = id;
        ix->used++;
        return 0;
      }

      static void wsk_ix_del(wsk_ix *ix, wsk_keyf kf, wsk_l *l, uint32_t id, uint64_t h) {
        if (!ix->cap) return;
        uint32_t mask = ix->cap - 1, i = (uint32_t)h & mask, probes = 0;
        while (ix->a[i] != id) {
          if (!ix->a[i] || ++probes >= ix->cap) return; /* not indexed */
          i = (i + 1) & mask;
        }
        ix->a[i] = 0;
        ix->used--;
        /* backward shift: entries after the hole that may sit at it move up */
        for (uint32_t j = (i + 1) & mask; ix->a[j]; j = (j + 1) & mask) {
          uint32_t kn; uint64_t kh;
          if (!kf(l, ix->a[j], &kn, &kh)) continue;
          uint32_t home = (uint32_t)kh & mask;
          int stays = i <= j ? (home > i && home <= j) : (home > i || home <= j);
          if (stays) continue;
          ix->a[i] = ix->a[j];
          ix->a[j] = 0;
          i = j;
        }
      }

      static const unsigned char *wsk_id_key(wsk_l *l, uint32_t id, uint32_t *n, uint64_t *h) {
        if (id >= l->nids || !l->ids[id].raw) return NULL;
        *n = l->ids[id].rawlen; *h = l->ids[id].hash;
        return l->ids[id].raw;
      }

      /* ---- identifiers and streams -------------------------------------------------- */

      static unsigned char *wsk_dup(const char *s, intptr_t n) {
        unsigned char *d = malloc(n > 0 ? (size_t)n : 1);
        if (d && n > 0) memcpy(d, s, (size_t)n);
        return d;
      }

      /* An identifier subscriptions use: as the client escapes it (raw) and the
         prefix of its messages ({"identifier":...,"message":). */
      intptr_t rusp_ws_ident_new(intptr_t h, const char *raw, intptr_t rawlen, const char *prefix, intptr_t plen) {
        wsk_l *l = WSK_L(h);
        if (rawlen < 0 || plen < 0 || rawlen > 65536 || plen > 65536) return 0;
        uint32_t cid;
        if (l->idfree.n) cid = (uint32_t)l->idfree.a[--l->idfree.n];
        else {
          if (l->nids >= l->cids) {
            uint32_t c = l->cids ? l->cids * 2 : 64;
            wsk_id *a = realloc(l->ids, (size_t)c * sizeof *a);
            if (!a) return 0;
            memset(a + l->cids, 0, (size_t)(c - l->cids) * sizeof *a);
            l->ids = a; l->cids = c;
          }
          cid = l->nids++;
        }
        wsk_id *id = &l->ids[cid];
        memset(id, 0, sizeof *id);
        id->raw = wsk_dup(raw, rawlen);
        id->prefix = wsk_dup(prefix, plen);
        if (!id->raw || !id->prefix) { free(id->raw); free(id->prefix); memset(id, 0, sizeof *id); wsk_push(&l->idfree, (int32_t)cid); return 0; }
        id->rawlen = (uint32_t)rawlen; id->plen = (uint32_t)plen;
        id->hash = wsk_hash(id->raw, rawlen);
        /* (unindexed when the index has no room: found the slow way, by Ruby) */
        if (!wsk_ix_find(&l->idix, wsk_id_key, l, id->raw, rawlen, id->hash)) wsk_ix_add(&l->idix, wsk_id_key, l, cid, id->hash);
        return cid;
      }

      intptr_t rusp_ws_ident_free(intptr_t h, intptr_t cid) {
        wsk_l *l = WSK_L(h);
        wsk_id *id = wsk_ident(l, cid);
        if (!id) return -1;
        wsk_ix_del(&l->idix, wsk_id_key, l, (uint32_t)cid, id->hash);
        free(id->raw); free(id->prefix);
        if (id->confirm) wsk_unref(l, id->confirm);
        memset(id, 0, sizeof *id);
        wsk_push(&l->idfree, (int32_t)cid);
        return 0;
      }

      /* The identifier's confirm_subscription frame (s: built once, on first
         use) to socket fd. */
      intptr_t rusp_ws_confirm(intptr_t h, intptr_t fd, intptr_t cid, const char *s, intptr_t len) {
        wsk_l *l = WSK_L(h);
        wsk_id *id = wsk_ident(l, cid);
        wsk *k = wsk_get(l, fd);
        if (!id || !k) return 0;
        if (!id->confirm) id->confirm = (wsk_f *)(intptr_t)rusp_ws_frame(h, s, len);
        if (id->confirm) wsk_share(l, k, id->confirm);
        return 1;
      }

      intptr_t rusp_ws_stream_new(intptr_t h) {
        wsk_l *l = WSK_L(h);
        uint32_t sid;
        if (l->stfree.n) sid = (uint32_t)l->stfree.a[--l->stfree.n];
        else {
          if (l->nst >= l->cst) {
            uint32_t c = l->cst ? l->cst * 2 : 64;
            wsk_st *a = realloc(l->st, (size_t)c * sizeof *a);
            if (!a) return 0;
            memset(a + l->cst, 0, (size_t)(c - l->cst) * sizeof *a);
            l->st = a; l->cst = c;
          }
          sid = l->nst++;
        }
        l->st[sid].used = 1;
        l->st[sid].n = 0;
        return sid;
      }

      intptr_t rusp_ws_stream_free(intptr_t h, intptr_t sid) {
        wsk_l *l = WSK_L(h);
        wsk_st *st = wsk_stream(l, sid);
        if (!st || st->n) return -1;
        free(st->e);
        memset(st, 0, sizeof *st);
        wsk_push(&l->stfree, (int32_t)sid);
        return 0;
      }

      intptr_t rusp_ws_stream_size(intptr_t h, intptr_t sid) {
        wsk_st *st = wsk_stream(WSK_L(h), sid);
        return st ? (intptr_t)st->n : -1;
      }

      static wsk_sub *wsk_sub_get(wsk *s, uint32_t cid) {
        if (!cid) return NULL;
        if (s->sub.ident == cid) return &s->sub;
        wsk_x *x = s->x;
        if (!x) return NULL;
        for (uint32_t i = 0; i < x->nsubs; i++) if (x->subs[i].ident == cid) return &x->subs[i];
        return NULL;
      }

      /* Swap-remove slot pos of stream sid; the entry moved into it learns its new slot. */
      static void wsk_st_remove(wsk_l *l, wsk_st *st, uint32_t sid, uint32_t pos) {
        if (pos >= st->n) return;
        uint32_t last = st->n - 1;
        if (pos != last) {
          wsk_se m = st->e[last];
          st->e[pos] = m;
          wsk *ms = wsk_get(l, m.fd);
          wsk_sub *sb = ms ? wsk_sub_get(ms, m.ident) : NULL;
          if (sb && sb->stream == sid && sb->pos == last) sb->pos = pos;
          else if (ms && ms->x) {
            wsk_x *x = ms->x;
            for (uint32_t i = 0; i < x->nxs; i++)
              if (x->xs[i].ident == m.ident && x->xs[i].stream == sid) { x->xs[i].pos = pos; break; }
          }
        }
        st->n--;
      }

      /* Slot of (fd, cid) in stream st: `pos` when it is right, else found. */
      static uint32_t wsk_st_find(wsk_st *st, uint32_t pos, int32_t fd, uint32_t cid) {
        if (pos < st->n && st->e[pos].fd == fd && st->e[pos].ident == cid) return pos;
        for (uint32_t i = 0; i < st->n; i++) if (st->e[i].fd == fd && st->e[i].ident == cid) return i;
        return UINT32_MAX;
      }

      static void wsk_unstream(wsk_l *l, uint32_t sid, uint32_t pos, int32_t fd, uint32_t cid) {
        wsk_st *st = wsk_stream(l, sid);
        if (!st) return;
        uint32_t p = wsk_st_find(st, pos, fd, cid);
        if (p != UINT32_MAX) wsk_st_remove(l, st, sid, p);
      }

      /* Subscription cid on socket fd (obj: the Ruby object index, 0 none).
         1 added, 0 there already, -1 at the cap of `max`, -2 no socket. */
      intptr_t rusp_ws_sub_add(intptr_t h, intptr_t fd, intptr_t cid, intptr_t obj, intptr_t max) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || (k->flags & WSK_DEAD) || !wsk_ident(l, cid)) return -2;
        if (wsk_sub_get(k, (uint32_t)cid)) return 0;
        intptr_t count = (k->sub.ident ? 1 : 0) + (k->x ? (intptr_t)k->x->nsubs : 0);
        if (count >= max) return -1;
        wsk_sub nsub = { (uint32_t)cid, (uint32_t)obj, 0, 0 };
        if (!k->sub.ident) { k->sub = nsub; return 1; }
        wsk_x *x = wsk_x_get(k);
        if (!x) return -2;
        if (x->nsubs == x->csubs) {
          uint32_t c = x->csubs ? x->csubs * 2 : 4;
          wsk_sub *a = realloc(x->subs, (size_t)c * sizeof *a);
          if (!a) return -2;
          x->subs = a; x->csubs = c;
        }
        x->subs[x->nsubs++] = nsub;
        return 1;
      }

      /* The object index of subscription cid on fd; -1: no such subscription. */
      intptr_t rusp_ws_sub_find(intptr_t h, intptr_t fd, intptr_t cid) {
        wsk *k = wsk_get(WSK_L(h), fd);
        wsk_sub *sb = k ? wsk_sub_get(k, (uint32_t)cid) : NULL;
        return sb ? (intptr_t)sb->obj : -1;
      }

      intptr_t rusp_ws_sub_set_obj(intptr_t h, intptr_t fd, intptr_t cid, intptr_t obj) {
        wsk *k = wsk_get(WSK_L(h), fd);
        wsk_sub *sb = k ? wsk_sub_get(k, (uint32_t)cid) : NULL;
        if (!sb) return -1;
        sb->obj = (uint32_t)obj;
        return 0;
      }

      static intptr_t wsk_sub_raw(wsk_l *l, wsk *k, const unsigned char *b, intptr_t n) {
        for (intptr_t i = -1; ; i++) {
          wsk_sub *sb;
          if (i < 0) sb = &k->sub;
          else if (k->x && i < (intptr_t)k->x->nsubs) sb = &k->x->subs[i];
          else break;
          if (!sb->ident) continue;
          wsk_id *id = wsk_ident(l, sb->ident);
          if (id && (intptr_t)id->rawlen == n && memcmp(id->raw, b, (size_t)n) == 0) return ((intptr_t)sb->obj << 32) | sb->ident;
        }
        return -1;
      }

      /* The subscription whose identifier, as the client escaped it, is
         buf[off, off + n): (object index << 32) | identifier id, or -1. */
      intptr_t rusp_ws_sub_raw(intptr_t h, intptr_t fd, const void *buf, intptr_t off, intptr_t n) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || off < 0 || n < 0) return -1;
        return wsk_sub_raw(l, k, (const unsigned char *)buf + off, n);
      }
      intptr_t rusp_ws_sub_raw_s(intptr_t h, intptr_t fd, const char *s, intptr_t n) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        if (!k || n < 0) return -1;
        return wsk_sub_raw(l, k, (const unsigned char *)s, n);
      }

      intptr_t rusp_ws_sub_count(intptr_t h, intptr_t fd) {
        wsk *k = wsk_get(WSK_L(h), fd);
        if (!k || !k->sub.ident) return 0;
        return 1 + (k->x ? (intptr_t)k->x->nsubs : 0);
      }

      /* Subscription i of fd: (object index << 32) | identifier id, or -1. */
      intptr_t rusp_ws_sub_at(intptr_t h, intptr_t fd, intptr_t i) {
        wsk *k = wsk_get(WSK_L(h), fd);
        if (!k || !k->sub.ident || i < 0) return -1;
        if (i == 0) return ((intptr_t)k->sub.obj << 32) | k->sub.ident;
        if (!k->x || i - 1 >= (intptr_t)k->x->nsubs) return -1;
        wsk_sub *sb = &k->x->subs[i - 1];
        return ((intptr_t)sb->obj << 32) | sb->ident;
      }

      /* Ends subscription cid (its streams were left first). */
      intptr_t rusp_ws_sub_del(intptr_t h, intptr_t fd, intptr_t cid) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        wsk_sub *sb = k ? wsk_sub_get(k, (uint32_t)cid) : NULL;
        if (!sb) return -1;
        wsk_x *x = k->x;
        if (sb->stream) wsk_unstream(l, sb->stream, sb->pos, k->fd, sb->ident);
        if (x) {
          uint32_t j = 0;
          for (uint32_t i = 0; i < x->nxs; i++) {
            if (x->xs[i].ident == (uint32_t)cid) {
              wsk_unstream(l, x->xs[i].stream, x->xs[i].pos, k->fd, x->xs[i].ident);
            } else x->xs[j++] = x->xs[i];
          }
          x->nxs = j;
        }
        if (sb == &k->sub) {
          if (x && x->nsubs) { k->sub = x->subs[0]; x->subs[0] = x->subs[--x->nsubs]; }
          else memset(&k->sub, 0, sizeof k->sub);
        } else {
          *sb = x->subs[--x->nsubs];
        }
        wsk_x_trim(k);
        return 0;
      }

      /* Socket fd's subscription cid streams from sid too: 1 added, 0 already, -1 no such subscription. */
      intptr_t rusp_ws_stream_add(intptr_t h, intptr_t fd, intptr_t cid, intptr_t sid) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        wsk_sub *sb = k ? wsk_sub_get(k, (uint32_t)cid) : NULL;
        wsk_st *st = wsk_stream(l, sid);
        if (!sb || !st) return -1;
        if (sb->stream == (uint32_t)sid) return 0;
        wsk_x *x = k->x;
        if (x) for (uint32_t i = 0; i < x->nxs; i++) if (x->xs[i].ident == (uint32_t)cid && x->xs[i].stream == (uint32_t)sid) return 0;
        if (st->n == st->cap) {
          uint32_t c = st->cap ? st->cap * 2 : 8;
          wsk_se *a = realloc(st->e, (size_t)c * sizeof *a);
          if (!a) return -1;
          st->e = a; st->cap = c;
        }
        if (sb->stream) {
          x = wsk_x_get(k);
          if (!x) return -1;
          if (x->nxs == x->cxs) {
            uint32_t c = x->cxs ? x->cxs * 2 : 4;
            wsk_xs *a = realloc(x->xs, (size_t)c * sizeof *a);
            if (!a) return -1;
            x->xs = a; x->cxs = c;
          }
          /* (k->x may be new: sb still points into k or into x->subs, both stable) */
          wsk_xs e = { (uint32_t)cid, (uint32_t)sid, st->n, 0 };
          x->xs[x->nxs++] = e;
        } else {
          sb->stream = (uint32_t)sid;
          sb->pos = st->n;
        }
        wsk_se e = { k->fd, (uint32_t)cid };
        st->e[st->n++] = e;
        return 1;
      }

      /* Socket fd's subscription cid leaves stream sid: the subscribers left
         on it, or -1 when it was not there. */
      intptr_t rusp_ws_stream_del(intptr_t h, intptr_t fd, intptr_t cid, intptr_t sid) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        wsk_sub *sb = k ? wsk_sub_get(k, (uint32_t)cid) : NULL;
        wsk_st *st = wsk_stream(l, sid);
        if (!sb || !st) return -1;
        wsk_x *x = k->x;
        if (sb->stream == (uint32_t)sid) {
          uint32_t p = wsk_st_find(st, sb->pos, k->fd, (uint32_t)cid);
          if (p != UINT32_MAX) wsk_st_remove(l, st, (uint32_t)sid, p);
          sb->stream = 0; sb->pos = 0;
          if (x) /* its next stream becomes the first */
            for (uint32_t i = 0; i < x->nxs; i++)
              if (x->xs[i].ident == (uint32_t)cid) { sb->stream = x->xs[i].stream; sb->pos = x->xs[i].pos; x->xs[i] = x->xs[--x->nxs]; break; }
          wsk_x_trim(k);
          return st->n;
        }
        if (x)
          for (uint32_t i = 0; i < x->nxs; i++)
            if (x->xs[i].ident == (uint32_t)cid && x->xs[i].stream == (uint32_t)sid) {
              uint32_t p = wsk_st_find(st, x->xs[i].pos, k->fd, (uint32_t)cid);
              if (p != UINT32_MAX) wsk_st_remove(l, st, (uint32_t)sid, p);
              x->xs[i] = x->xs[--x->nxs];
              wsk_x_trim(k);
              return st->n;
            }
        return -1;
      }

      /* Stream i of fd's subscription cid (0 the first), or -1. */
      intptr_t rusp_ws_sub_stream_at(intptr_t h, intptr_t fd, intptr_t cid, intptr_t i) {
        wsk *k = wsk_get(WSK_L(h), fd);
        wsk_sub *sb = k ? wsk_sub_get(k, (uint32_t)cid) : NULL;
        if (!sb || !sb->stream || i < 0) return -1;
        if (i == 0) return sb->stream;
        wsk_x *x = k->x;
        if (!x) return -1;
        intptr_t j = 0;
        for (uint32_t m = 0; m < x->nxs; m++)
          if (x->xs[m].ident == (uint32_t)cid && ++j == i) return x->xs[m].stream;
        return -1;
      }

      /* ---- housekeeping ----------------------------------------------------------- */

      /* The cable heartbeat of this second: {"type":"ping","message":sec}. */
      intptr_t rusp_ws_ping_frame(intptr_t h, intptr_t sec) {
        wsk_l *l = WSK_L(h);
        char p[64];
        int n = 0;
        const char *a = "{\"type\":\"ping\",\"message\":";
        size_t al = strlen(a);
        memcpy(p, a, al); n = (int)al;
        char d[24]; int dn = 0;
        uintptr_t v = sec < 0 ? 0 : (uintptr_t)sec;
        do { d[dn++] = (char)('0' + v % 10); v /= 10; } while (v && dn < 20);
        while (dn) p[n++] = d[--dn];
        p[n++] = '}';
        wsk_f *f = wsk_f_new(2 + (uint64_t)n);
        if (!f) return -1;
        f->len = wsk_hdr(f->d, 1, (uint64_t)n);
        memcpy(f->d + f->len, p, (size_t)n);
        f->len += (uint32_t)n;
        if (l->ping) wsk_unref(l, l->ping);
        l->ping = f;
        return 0;
      }

      static int wsk_ping_due(wsk *k) {
        if (k->flags & (WSK_CLOSING | WSK_WWAIT | WSK_DEAD)) return 0;
        if (k->q && k->q->n) return 0;
        return wsk_unsent(k->fd) <= 0; /* nothing in flight, the 101 included (-1: cannot tell) */
      }

      /* The heartbeat for `owed` slots of the table from where the last round
         stopped: a socket that sent anything within ping_ms gets it with its
         next frame (or alone after ride_ms: rusp_ws_riders), an idle one now
         if nothing is on its way to it. Out every 16 pings; stops once
         budget_ms went to it. Answers the slots still owed. */
      intptr_t rusp_ws_ping_round(intptr_t h, intptr_t owed, intptr_t ping_ms, intptr_t budget_ms) {
        wsk_l *l = WSK_L(h);
        if (!l->ping || l->nfds == 0) return 0;
        int64_t t0 = wsk_mono_ms(), now = l->now;
        uint32_t i = l->ping_cursor;
        if (i >= l->nfds) i = 0;
        int queued = 0, seen = 0;
        while (owed > 0) {
          wsk *k = l->fds[i];
          if (++i >= l->nfds) i = 0;
          owed--; seen++;
          if (k && (k->flags & WSK_FRESH) && now - k->last_ms < ping_ms / 2) {
            /* Opened (its welcome sent) and heard from within half an
               interval: the client counts from its welcome, and the next
               round, one interval on, brings its first heartbeat -- as a
               server that pings every socket on one timer sends it. */
            k->flags &= ~WSK_FRESH;
          } else if (k && !(k->flags & (WSK_PING_NEXT | WSK_CLOSING | WSK_DEAD))) {
            k->flags &= ~WSK_FRESH;
            if (now - k->last_ms < ping_ms) {
              k->flags |= WSK_PING_NEXT;
              if (l->rn == l->rcap) {
                uint32_t c = l->rcap ? l->rcap * 2 : 256;
                int32_t *a = realloc(l->rfd, (size_t)c * sizeof *a);
                int64_t *b = a ? realloc(l->rms, (size_t)c * sizeof *b) : NULL;
                if (a) l->rfd = a;
                if (!a || !b) { k->flags &= ~WSK_PING_NEXT; continue; }
                l->rms = b; l->rcap = c;
              }
              l->rfd[l->rn] = k->fd; l->rms[l->rn] = now; l->rn++;
            } else if (wsk_ping_due(k)) {
              wsk_share(l, k, l->ping);
              queued++;
            }
          }
          if (queued == 16 || seen == 64) {
            seen = 0;
            if (queued) { queued = 0; rusp_ws_uncork(h, 0); }
            if (wsk_mono_ms() - t0 >= budget_ms) break;
          }
        }
        l->ping_cursor = i;
        return owed;
      }

      /* Heartbeats that waited ride_ms for a frame to ride on go alone. */
      intptr_t rusp_ws_riders(intptr_t h, intptr_t ride_ms) {
        wsk_l *l = WSK_L(h);
        uint32_t i = l->rhead, n = l->rn;
        while (i < n && l->now - l->rms[i] >= ride_ms) {
          wsk *k = wsk_get(l, l->rfd[i]);
          i++;
          if (!k || !(k->flags & WSK_PING_NEXT)) continue;
          k->flags &= ~WSK_PING_NEXT;
          if (wsk_ping_due(k)) wsk_share(l, k, l->ping);
        }
        if (i >= n) { l->rn = 0; i = 0; }
        else if (i >= 1024 && i * 2 >= n) {
          memmove(l->rfd, l->rfd + i, (size_t)(n - i) * sizeof *l->rfd);
          memmove(l->rms, l->rms + i, (size_t)(n - i) * sizeof *l->rms);
          l->rn = n - i; i = 0;
        }
        l->rhead = i;
        return l->rn - l->rhead;
      }

      /* Slots [from, to) of the table: a socket stuck writing past
         write_ms, or holding more than the queue cap, is cut loose; one that
         sent nothing for idle_ms (> 0) is closed, and half way there sent a
         protocol ping (which a client answers by itself). Answers how many
         were cut. */
      intptr_t rusp_ws_sweep(intptr_t h, intptr_t from, intptr_t to, intptr_t write_ms, intptr_t idle_ms) {
        wsk_l *l = WSK_L(h);
        intptr_t cut = 0;
        if (to > (intptr_t)l->nfds) to = l->nfds;
        for (intptr_t fd = from < 0 ? 0 : from; fd < to; fd++) {
          wsk *k = l->fds[fd];
          if (!k || (k->flags & WSK_DEAD)) continue;
          int64_t idle = l->now - k->last_ms;
          if ((k->flags & WSK_WWAIT) && (idle > write_ms || wsk_queued(k) > l->max_queue)) { wsk_kill(l, k); cut++; continue; }
          if (idle_ms <= 0 || idle <= idle_ms / 2) continue;
          /* Closed only once it was probed and still said nothing: a visit
             that came late (a loop that slept through a busy second) found
             a socket already past the limit and closed it unasked. */
          if (idle > idle_ms && (k->flags & WSK_PROBED)) { wsk_kill(l, k); cut++; }
          else if (!(k->flags & WSK_CLOSING) && l->probe) { wsk_share(l, k, l->probe); k->flags |= WSK_PROBED; }
        }
        return cut;
      }

      /* The sockets waiting to write: dropped from the list once drained; the
         ones stuck past write_ms (or over the cap) cut loose when cut is set;
         answers their backlog -- each counted up to per_cap, and only while it
         moved within stalled_ms. */
      intptr_t rusp_ws_backlog(intptr_t h, intptr_t stalled_ms, intptr_t per_cap, intptr_t write_ms, intptr_t cut) {
        wsk_l *l = WSK_L(h);
        intptr_t total = 0;
        uint32_t kept = 0;
        for (uint32_t i = 0; i < l->waiting.n; i++) {
          wsk *k = wsk_get(l, l->waiting.a[i]);
          if (!k || !(k->flags & WSK_WAITING) || (k->flags & WSK_SEEN)) continue;
          if (!(k->flags & WSK_WWAIT) || (k->flags & WSK_DEAD)) { k->flags &= ~WSK_WAITING; continue; }
          k->flags |= WSK_SEEN;
          l->waiting.a[kept++] = k->fd;
          int64_t idle = l->now - k->last_ms;
          uint64_t q = wsk_queued(k);
          if (cut && (idle > write_ms || q > l->max_queue)) { wsk_kill(l, k); continue; }
          if (idle < stalled_ms) total += (intptr_t)(q > (uint64_t)per_cap ? (uint64_t)per_cap : q);
        }
        l->waiting.n = kept;
        for (uint32_t i = 0; i < kept; i++) { wsk *k = wsk_get(l, l->waiting.a[i]); if (k) k->flags &= ~WSK_SEEN; }
        return total;
      }

      intptr_t rusp_ws_waiting(intptr_t h) { return WSK_L(h)->waiting.n; }

      /* Writes that met ENOBUFS go again (from the tick). */
      intptr_t rusp_ws_retry(intptr_t h) {
        wsk_l *l = WSK_L(h);
        wsk_list list = l->nobufs;
        memset(&l->nobufs, 0, sizeof l->nobufs);
        for (uint32_t i = 0; i < list.n; i++) {
          wsk *k = wsk_get(l, list.a[i]);
          if (!k || !(k->flags & WSK_NOBUFS)) continue;
          k->flags &= ~WSK_NOBUFS;
          if (!(k->flags & WSK_WWAIT) || (k->flags & WSK_DEAD)) continue;
          k->flags &= ~WSK_WWAIT;
          l->io[3]++;
          wsk_flush(l, k);
        }
        free(list.a);
        return l->nobufs.n;
      }

      /* Shutdown: every socket is told to reconnect elsewhere (frames s), then closed. */
      intptr_t rusp_ws_drain_all(intptr_t h, const char *s, intptr_t len) {
        wsk_l *l = WSK_L(h);
        for (uint32_t fd = 0; fd < l->nfds; fd++) {
          wsk *k = l->fds[fd];
          if (!k || (k->flags & WSK_DEAD)) continue;
          unsigned char *o = len > 0 ? wsk_room(l, k, (uint64_t)len) : NULL;
          if (o) memcpy(o, s, (size_t)len);
          k->flags |= WSK_CLOSING;
          wsk_cork(l, k);
        }
        return 0;
      }

      /* ---- kept request heads ---------------------------------------------------------- */

      static const unsigned char *wsk_hd_key(wsk_l *l, uint32_t id, uint32_t *n, uint64_t *h) {
        if (id >= l->nhds || !l->hds[id]) return NULL;
        *n = l->hds[id]->len; *h = l->hds[id]->hash;
        return l->hds[id]->d;
      }

      /* The id of a head with bytes s[0, n), one more reference to it; 0 when
         there is no memory for it. */
      static uint32_t wsk_head_ref(wsk_l *l, const unsigned char *s, intptr_t n) {
        if (n < 0 || n > ((intptr_t)0x7fffffff)) return 0;
        uint64_t h = wsk_hash(s, n);
        uint32_t id = wsk_ix_find(&l->hdix, wsk_hd_key, l, s, n, h);
        if (id) {
          if (l->hds[id]->refs == UINT32_MAX) return 0;
          l->hds[id]->refs++;
          return id;
        }
        if (l->hdfree.n) id = (uint32_t)l->hdfree.a[--l->hdfree.n];
        else {
          if (!l->nhds) l->nhds = 1; /* ids start at 1 */
          if (l->nhds >= l->chds) {
            uint64_t c = l->chds ? (uint64_t)l->chds * 2 : 64;
            if (c > (1u << 26)) return 0;
            wsk_hd **a = realloc(l->hds, (size_t)c * sizeof *a);
            if (!a) return 0;
            memset(a + l->chds, 0, (size_t)(c - l->chds) * sizeof *a);
            l->hds = a; l->chds = (uint32_t)c;
          }
          id = l->nhds++;
        }
        wsk_hd *d = malloc(sizeof *d + (size_t)n);
        if (!d) { wsk_push(&l->hdfree, (int32_t)id); return 0; }
        d->hash = h; d->refs = 1; d->len = (uint32_t)n;
        if (n) memcpy(d->d, s, (size_t)n);
        l->hds[id] = d;
        wsk_ix_add(&l->hdix, wsk_hd_key, l, id, h); /* (not indexed when there is no room: then not shared) */
        return id;
      }

      static void wsk_head_unref(wsk_l *l, uint32_t id) {
        if (!id || id >= l->nhds || !l->hds[id]) return;
        wsk_hd *d = l->hds[id];
        if (--d->refs) return;
        wsk_ix_del(&l->hdix, wsk_hd_key, l, id, d->hash);
        l->hds[id] = NULL;
        free(d);
        wsk_push(&l->hdfree, (int32_t)id);
      }

      /* Descriptor fd's head is now id (whose reference it takes); -1: no memory. */
      static int wsk_head_put(wsk_l *l, intptr_t fd, uint32_t id) {
        if (fd < 0 || fd > 0x7ffffff) return -1;
        if ((uintptr_t)fd >= l->nhof) {
          uint32_t c = l->nhof ? l->nhof : 64;
          while (c <= (uint32_t)fd) c *= 2;
          uint32_t *a = realloc(l->hof, (size_t)c * sizeof *a);
          if (!a) return -1;
          memset(a + l->nhof, 0, (size_t)(c - l->nhof) * sizeof *a);
          l->hof = a; l->nhof = c;
        }
        uint32_t old = l->hof[fd];
        l->hof[fd] = id;
        wsk_head_unref(l, old);
        return 0;
      }

      static void wsk_head_drop(wsk_l *l, intptr_t fd) {
        if (fd < 0 || (uintptr_t)fd >= l->nhof) return;
        uint32_t id = l->hof[fd];
        l->hof[fd] = 0;
        wsk_head_unref(l, id);
      }

      /* Socket fd keeps the head s[0, n) (copied; shared with the sockets that
         keep the same bytes). 0, or -1: no such socket, no memory. */
      intptr_t rusp_ws_head_set(intptr_t h, intptr_t fd, const char *s, intptr_t n) {
        wsk_l *l = WSK_L(h);
        if (!wsk_get(l, fd) || n < 0) return -1;
        uint32_t id = wsk_head_ref(l, (const unsigned char *)s, n);
        if (!id) return -1;
        if (wsk_head_put(l, fd, id) != 0) { wsk_head_unref(l, id); return -1; }
        return 0;
      }

      /* Socket fd's kept head ("" when none). */
      const char *rusp_ws_head_bin(intptr_t h, intptr_t fd) {
        wsk_l *l = WSK_L(h);
        uint32_t id = fd >= 0 && (uintptr_t)fd < l->nhof ? l->hof[fd] : 0;
        if (!id || id >= l->nhds || !l->hds[id]) { sp_ffi_bin_len = 0; return ""; }
        sp_ffi_bin_len = (int)l->hds[id]->len;
        return (const char *)l->hds[id]->d;
      }

      /* ---- the upgrade handshake --------------------------------------------------------- */

      #define WSK_HS_ANY_ORIGIN 1u
      #define WSK_HS_HTTPS 2u /* TLS is terminated in front of the app (RUSP_FORCE_SSL) */
      #define WSK_HS_MAX 16384 /* a longer upgrade request goes the general way */
      #define WSK_HS_LINES 128

      /* A path the handshake answers (the app's `cable` routes, normalized). */
      intptr_t rusp_ws_cable_path(intptr_t h, const char *p, intptr_t n) {
        wsk_l *l = WSK_L(h);
        if (n <= 0 || n > 1024) return -1;
        for (uint32_t i = 0; i < l->npaths; i++)
          if ((intptr_t)l->plens[i] == n && memcmp(l->paths[i], p, (size_t)n) == 0) return 0;
        if (l->npaths >= WSK_PATHS) return -1;
        unsigned char *d = malloc((size_t)n);
        if (!d) return -1;
        memcpy(d, p, (size_t)n);
        l->paths[l->npaths] = d; l->plens[l->npaths] = (uint32_t)n; l->npaths++;
        return 0;
      }

      intptr_t rusp_ws_hs_flags(intptr_t h, intptr_t flags) { WSK_L(h)->hsflags = (uint32_t)flags; return 0; }

      static unsigned char wsk_lc(unsigned char c) { return c >= 'A' && c <= 'Z' ? (unsigned char)(c + 32) : c; }

      /* RFC 9110 5.6.2 tchar */
      static int wsk_tchar(unsigned char c) {
        return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
               (c && c < 128 && strchr("!#$%&'*+-.^_`|~", c) != NULL);
      }

      /* a[0, n) equals the lower-case ASCII s, ignoring ASCII case. */
      static int wsk_ieq(const unsigned char *a, intptr_t n, const char *s) {
        intptr_t sn = (intptr_t)strlen(s);
        if (n != sn) return 0;
        for (intptr_t i = 0; i < n; i++) if (wsk_lc(a[i]) != (unsigned char)s[i]) return 0;
        return 1;
      }

      /* a[0, n) contains s (lower-case ASCII), ignoring ASCII case when icase. */
      static int wsk_has(const unsigned char *a, intptr_t n, const char *s, int icase) {
        intptr_t sn = (intptr_t)strlen(s);
        for (intptr_t i = 0; i + sn <= n; i++) {
          intptr_t k = 0;
          while (k < sn && (icase ? wsk_lc(a[i + k]) : a[i + k]) == (unsigned char)s[k]) k++;
          if (k == sn) return 1;
        }
        return 0;
      }

      intptr_t rusp_digest(intptr_t alg, const char *data, intptr_t n, void *out); /* lib/rusp/crypto/digest.rb */

      /* Socket fd's first bytes, b[0, n) of the loop's read buffer: when they
         are one whole WebSocket upgrade request for a cable path and nothing
         more, the handshake is answered here -- the 101 and the welcome queued
         as the socket's first output (the caller flushes it), the head kept --
         and the socket is this context's from now on: 1. Anything else, or
         anything unusual about it, answers 0 and changes nothing; the caller
         then parses the bytes the general way, which answers its errors. The
         field lines are taken as HttpGuard.rusp_head_valid takes them, and a
         request this path does not answer is never one that path refuses.
         Only for an app with no connection callback (EventLoop#ws_fast).
         With check set, only whether it would answer (1) or not (0): nothing
         is opened or kept (a request another worker is to answer). */
      intptr_t rusp_ws_hs(intptr_t h, intptr_t fd, const void *buf, intptr_t n, intptr_t now, intptr_t max_head, intptr_t max_fields, intptr_t check) {
        wsk_l *l = WSK_L(h);
        const unsigned char *b = buf;
        if (!l->npaths || n < 18 || n > WSK_HS_MAX || n - 4 > max_head || wsk_get(l, fd)) return 0;
        if (memcmp(b, "GET /", 5) != 0 || memcmp(b + n - 4, "\r\n\r\n", 4) != 0) return 0;
        /* the request line: GET target HTTP/1.1 */
        intptr_t i = 4;
        while (i < n && b[i] > 32 && b[i] < 127) i++;
        intptr_t te = i;
        if (n - i < 13 || memcmp(b + i, " HTTP/1.1\r\n", 11) != 0) return 0;
        intptr_t pe = 4;
        while (pe < te && b[pe] != '?') pe++;
        int pathok = 0;
        for (uint32_t k = 0; k < l->npaths && !pathok; k++)
          pathok = (intptr_t)l->plens[k] == pe - 4 && memcmp(l->paths[k], b + 4, (size_t)(pe - 4)) == 0;
        if (!pathok) return 0;
        i += 11;
        /* the field lines: name ":" value CRLF, up to the blank line at n - 2 */
        intptr_t hv[8][2] = {{0}};  /* host, origin, upgrade, connection, key, version, protocol, x-forwarded-proto */
        intptr_t ks[WSK_HS_LINES], kl[WSK_HS_LINES]; /* the lines kept with the head */
        int seen = 0, nf = 0, nk = 0;
        while (i < n - 2) {
          intptr_t ls = i;
          while (i < n && wsk_tchar(b[i])) i++;
          if (i == ls || i >= n || b[i] != ':') return 0;
          intptr_t nl = i - ls;
          i++;
          intptr_t vs = i;
          while (i < n && (b[i] == 9 || (b[i] >= 32 && b[i] != 127))) i++;
          if (i + 1 >= n || b[i] != 13 || b[i + 1] != 10) return 0;
          intptr_t ve = i;
          i += 2;
          if (++nf > max_fields || nf > WSK_HS_LINES) return 0;
          while (vs < ve && (b[vs] == 32 || b[vs] == 9)) vs++;
          while (ve > vs && (b[ve - 1] == 32 || b[ve - 1] == 9)) ve--;
          const unsigned char *nm = b + ls;
          int which = -1, skip = 0;
          if (wsk_ieq(nm, nl, "host")) which = 0;
          else if (wsk_ieq(nm, nl, "origin")) which = 1;
          else if (wsk_ieq(nm, nl, "upgrade")) { which = 2; skip = 1; }
          else if (wsk_ieq(nm, nl, "connection")) { which = 3; skip = 1; }
          else if (nl >= 14 && wsk_ieq(nm, 14, "sec-websocket-")) {
            skip = 1;
            if (wsk_ieq(nm, nl, "sec-websocket-key")) which = 4;
            else if (wsk_ieq(nm, nl, "sec-websocket-version")) which = 5;
            else if (wsk_ieq(nm, nl, "sec-websocket-protocol")) which = 6;
          } else if (wsk_ieq(nm, nl, "x-forwarded-proto")) {
            which = 7;
          } else if (wsk_ieq(nm, nl, "content-length") || wsk_ieq(nm, nl, "transfer-encoding")) {
            return 0; /* a body on an upgrade: the general way */
          }
          if (which >= 0) {
            if (seen & (1 << which)) return 0; /* twice: the general way decides which counts */
            seen |= 1 << which;
            hv[which][0] = vs; hv[which][1] = ve - vs;
          }
          if (!skip) { ks[nk] = ls; kl[nk] = i - ls; nk++; }
        }
        if (i != n - 2) return 0;
        /* what EventLoop#upgrade requires */
        if ((seen & 0x3c) != 0x3c) return 0;
        if (!wsk_ieq(b + hv[2][0], hv[2][1], "websocket")) return 0;
        if (!wsk_has(b + hv[3][0], hv[3][1], "upgrade", 1)) return 0;
        if (hv[5][1] != 2 || b[hv[5][0]] != '1' || b[hv[5][0] + 1] != '3') return 0;
        intptr_t kn = hv[4][1];
        if (kn < 1 || kn > 256) return 0;
        int proto = (seen & 0x40) && wsk_has(b + hv[6][0], hv[6][1], "actioncable-v1-json", 0);
        /* the Origin (Rusp.cable_origin_allowed?): none, empty, or the
           request's own scheme and Host; any other the general way decides.
           The scheme is https when TLS is terminated in front of the app or
           X-Forwarded-Proto's first value says so (Rusp.cable_https?). */
        if ((seen & 2) && hv[1][1] > 0 && !(l->hsflags & WSK_HS_ANY_ORIGIN)) {
          int https = (l->hsflags & WSK_HS_HTTPS) != 0;
          if (!https && (seen & 0x80)) {
            intptr_t ps = hv[7][0], pe = ps;
            for (intptr_t q = ps; q < ps + hv[7][1]; q++) if (b[q] >= 128) return 0; /* (only ASCII is read the same on both paths) */
            while (pe < hv[7][0] + hv[7][1] && b[pe] != ',') pe++;
            while (pe > ps && (b[pe - 1] == 32 || b[pe - 1] == 9)) pe--;
            https = wsk_ieq(b + ps, pe - ps, "https");
          }
          const unsigned char *o = b + hv[1][0];
          intptr_t on = hv[1][1];
          if (o[on - 1] == '/') on--;
          intptr_t sk = https ? (on >= 8 && wsk_ieq(o, 8, "https://") ? 8 : 0) : (on >= 7 && wsk_ieq(o, 7, "http://") ? 7 : 0);
          intptr_t hn = hv[0][1];
          if (!sk || !(seen & 1) || hn == 0 || on - sk != hn) return 0;
          const unsigned char *hs = b + hv[0][0];
          for (intptr_t k = 0; k < hn; k++)
            if (hs[k] >= 128 || o[sk + k] >= 128 || wsk_lc(hs[k]) != wsk_lc(o[sk + k])) return 0;
        }
        if (check) return 1;
        /* the head kept: the target, a newline, the lines but Upgrade,
           Connection and Sec-WebSocket-* with their CRLF (Request#rusp_ws_head) */
        if (l->hscap < WSK_HS_MAX) {
          unsigned char *nb = realloc(l->hsb, WSK_HS_MAX);
          if (!nb) return 0;
          l->hsb = nb; l->hscap = WSK_HS_MAX;
        }
        intptr_t hl = te - 4;
        if (hl + 1 > (intptr_t)l->hscap) return 0;
        memcpy(l->hsb, b + 4, (size_t)hl);
        l->hsb[hl++] = '\n';
        for (int k = 0; k < nk; k++) {
          if (hl + kl[k] > (intptr_t)l->hscap) return 0;
          memcpy(l->hsb + hl, b + ks[k], (size_t)kl[k]);
          hl += kl[k];
        }
        /* Sec-WebSocket-Accept: base64 of SHA-1(key + the GUID) */
        unsigned char m[256 + 36], d[64];
        memcpy(m, b + hv[4][0], (size_t)kn);
        memcpy(m + kn, "258EAFA5-E914-47DA-95CA-C5AB0DC85B11", 36);
        rusp_digest(1, (const char *)m, kn + 36, d);
        static const char b64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        char acc[28];
        char *a = acc;
        for (int q = 0; q < 18; q += 3) {
          uint32_t v = (uint32_t)d[q] << 16 | (uint32_t)d[q + 1] << 8 | d[q + 2];
          *a++ = b64[v >> 18]; *a++ = b64[(v >> 12) & 63]; *a++ = b64[(v >> 6) & 63]; *a++ = b64[v & 63];
        }
        uint32_t v = (uint32_t)d[18] << 16 | (uint32_t)d[19] << 8;
        *a++ = b64[v >> 18]; *a++ = b64[(v >> 12) & 63]; *a++ = b64[(v >> 6) & 63]; *a++ = '=';
        /* the socket, its head, its first output */
        uint32_t hid = wsk_head_ref(l, l->hsb, hl);
        if (!hid) return 0;
        if (wsk_head_put(l, fd, hid) != 0) { wsk_head_unref(l, hid); return 0; }
        wsk *k = wsk_open(l, fd, now);
        if (!k) { wsk_head_drop(l, fd); return 0; }
        static const char r1[] = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ";
        static const char r2[] = "Sec-WebSocket-Protocol: actioncable-v1-json\r\n";
        static const char welcome[] = "\x81\x12{\"type\":\"welcome\"}";
        uint64_t total = (sizeof r1 - 1) + 28 + 2 + (proto ? sizeof r2 - 1 : 0) + 2 + (sizeof welcome - 1);
        unsigned char *o = wsk_room(l, k, total);
        if (!o) { wsk_kill(l, k); return 1; } /* (no memory: closed as a failed socket, through Ruby) */
        memcpy(o, r1, sizeof r1 - 1); o += sizeof r1 - 1;
        memcpy(o, acc, 28); o += 28;
        *o++ = 13; *o++ = 10;
        if (proto) { memcpy(o, r2, sizeof r2 - 1); o += sizeof r2 - 1; }
        *o++ = 13; *o++ = 10;
        memcpy(o, welcome, sizeof welcome - 1);
        return 1;
      }

      /* ---- subscribe commands -------------------------------------------------------------- */

      intptr_t rusp_cable_scan_sub(const void *buf, intptr_t p, intptr_t e, void *tokp); /* lib/rusp/cable/cable.rb */

      /* A subscribe command in buf[p, e): the id of its identifier when this
         context knows it (by its bytes as the client escaped them), 0 when it
         does not, -1 when the bytes are not a plain subscribe command. */
      intptr_t rusp_ws_known_sub(intptr_t h, const void *buf, intptr_t p, intptr_t e) {
        wsk_l *l = WSK_L(h);
        int64_t tok[2] = { -1, 0 };
        if (rusp_cable_scan_sub(buf, p, e, tok) != 1 || tok[0] < p || tok[1] < 0 || tok[0] + tok[1] > e) return -1;
        const unsigned char *s = (const unsigned char *)buf + tok[0];
        return (intptr_t)wsk_ix_find(&l->idix, wsk_id_key, l, s, tok[1], wsk_hash(s, tok[1]));
      }

      /* ---- a message's data, as JSON ----------------------------------------------------------- */
      /* The data object CableNative.rusp_cable_scan found in a message: its
         tok (int64 slots: [2] the field count, then from slot 8, 6 per field:
         key index, key offset, key length, type -- 0 string, 1 integer, 2 true,
         3 false, 4 null --, the integer or the string's offset, the string's
         length), over the bytes of buf (lim of them). Written as JSON.generate
         writes the Hash it stands for: keys in the order first seen, a key
         given twice once with its last value, strings with JSON's escapes
         (the scanner takes only ASCII strings without quotes, backslashes or
         control bytes, so only < > & can need one: \u00XX when html). */

      #define WSK_DV_MAXF 64

      static int wsk_dv_ok(const unsigned char *b, intptr_t lim, const int64_t *tok) {
        (void)b;
        intptr_t nf = tok[2];
        if (nf < 0 || nf > WSK_DV_MAXF) return 0;
        for (intptr_t j = 0; j < nf; j++) {
          const int64_t *f = tok + 8 + 6 * j;
          if (f[1] < 0 || f[2] < 0 || f[2] > lim || f[1] > lim - f[2]) return 0;
          if (f[3] < 0 || f[3] > 4) return 0;
          if (f[3] == 0 && (f[4] < 0 || f[5] < 0 || f[5] > lim || f[4] > lim - f[5])) return 0;
        }
        return 1;
      }

      /* Where in s[0, n) the first byte JSON escapes (html: < > & too) is; n: none. */
      static intptr_t wsk_dv_plain(const unsigned char *s, intptr_t n, int html) {
        intptr_t i = 0;
      #if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        /* eight bytes at a time (the lowest flagged byte of each test is exact) */
        while (i + 8 <= n) {
          uint64_t x; memcpy(&x, s + i, 8);
          uint64_t q = x ^ 0x2222222222222222ULL, b = x ^ 0x5c5c5c5c5c5c5c5cULL;
          uint64_t m = ((x - 0x2020202020202020ULL) & ~x & 0x8080808080808080ULL) |
                       ((q - 0x0101010101010101ULL) & ~q & 0x8080808080808080ULL) |
                       ((b - 0x0101010101010101ULL) & ~b & 0x8080808080808080ULL);
          if (html) {
            uint64_t lt = x ^ 0x3c3c3c3c3c3c3c3cULL, gt = x ^ 0x3e3e3e3e3e3e3e3eULL, am = x ^ 0x2626262626262626ULL;
            m |= ((lt - 0x0101010101010101ULL) & ~lt & 0x8080808080808080ULL) |
                 ((gt - 0x0101010101010101ULL) & ~gt & 0x8080808080808080ULL) |
                 ((am - 0x0101010101010101ULL) & ~am & 0x8080808080808080ULL);
          }
          m &= ~(x & 0x8080808080808080ULL); /* (bytes past 127 need none: not flagged) */
          if (m) return i + (__builtin_ctzll(m) >> 3);
          i += 8;
        }
      #endif
        for (; i < n; i++) {
          unsigned char c = s[i];
          if (c < 32 || c == '"' || c == '\\' || (html && (c == '<' || c == '>' || c == '&'))) return i;
        }
        return n;
      }

      static intptr_t wsk_dv_str(unsigned char *o, const unsigned char *s, intptr_t n, int html) {
        intptr_t p = wsk_dv_plain(s, n, html);
        if (p == n) { /* nothing to escape: the bytes as they are */
          if (o) { o[0] = '"'; memcpy(o + 1, s, (size_t)n); o[n + 1] = '"'; }
          return n + 2;
        }
        intptr_t w = 0;
        if (o) o[w] = '"';
        w++;
        for (intptr_t i = 0; i < n; i++) {
          unsigned char c = s[i];
          if (html && (c == '<' || c == '>' || c == '&')) {
            if (o) { memcpy(o + w, "\\u00", 4); o[w + 4] = c == '&' ? '2' : '3'; o[w + 5] = c == '<' ? 'c' : c == '>' ? 'e' : '6'; }
            w += 6;
          } else if (c < 32 || c == '"' || c == '\\') { /* (never from the scanner; escaped all the same) */
            if (o) { memcpy(o + w, "\\u00", 4); o[w + 4] = "0123456789abcdef"[c >> 4]; o[w + 5] = "0123456789abcdef"[c & 15]; }
            w += 6;
          } else {
            if (o) o[w] = c;
            w++;
          }
        }
        if (o) o[w] = '"';
        return w + 1;
      }

      static intptr_t wsk_dv_int(unsigned char *o, int64_t v) {
        char t[24];
        int k = 0;
        uint64_t u = v < 0 ? (uint64_t)0 - (uint64_t)v : (uint64_t)v;
        do { t[k++] = (char)('0' + u % 10); u /= 10; } while (u);
        if (v < 0) t[k++] = '-';
        if (o) for (int q = 0; q < k; q++) o[q] = (unsigned char)t[k - 1 - q];
        return k;
      }

      static int wsk_dv_same(const unsigned char *b, const int64_t *f, const int64_t *g) {
        return f[2] == g[2] && memcmp(b + f[1], b + g[1], (size_t)f[2]) == 0;
      }

      /* Writes the JSON to o (NULL: only counts); answers its length, -1 when
         tok does not describe bytes of buf. */
      static intptr_t wsk_dv_json(unsigned char *o, const unsigned char *b, intptr_t lim, const int64_t *tok, int html) {
        if (!wsk_dv_ok(b, lim, tok)) return -1;
        intptr_t nf = tok[2], w = 0;
        if (o) o[w] = '{';
        w++;
        int first = 1;
        for (intptr_t j = 0; j < nf; j++) {
          const int64_t *f = tok + 8 + 6 * j;
          int dup = 0;
          for (intptr_t q = 0; q < j && !dup; q++) dup = wsk_dv_same(b, f, tok + 8 + 6 * q);
          if (dup) continue;
          const int64_t *v = f;
          for (intptr_t q = j + 1; q < nf; q++) if (wsk_dv_same(b, f, tok + 8 + 6 * q)) v = tok + 8 + 6 * q;
          if (!first) { if (o) o[w] = ','; w++; }
          first = 0;
          w += wsk_dv_str(o ? o + w : NULL, b + f[1], f[2], html);
          if (o) o[w] = ':';
          w++;
          static const char *lits[3] = { "true", "false", "null" };
          switch (v[3]) {
            case 0: w += wsk_dv_str(o ? o + w : NULL, b + v[4], v[5], html); break;
            case 1: w += wsk_dv_int(o ? o + w : NULL, v[4]); break;
            default: {
              const char *t = lits[v[3] - 2];
              intptr_t tn = (intptr_t)strlen(t);
              if (o) memcpy(o + w, t, (size_t)tn);
              w += tn;
            }
          }
        }
        if (o) o[w] = '}';
        return w + 1;
      }

      /* Transmit of a message's data to one subscriber, framed straight from it. */
      intptr_t rusp_ws_send_view(intptr_t h, intptr_t fd, intptr_t cid, const void *buf, intptr_t lim, const void *tokp, intptr_t html) {
        wsk_l *l = WSK_L(h);
        wsk *k = wsk_get(l, fd);
        wsk_id *id = wsk_ident(l, cid);
        if (!k || !id || (k->flags & WSK_DEAD)) return 0;
        intptr_t jl = wsk_dv_json(NULL, buf, lim, tokp, (int)html);
        if (jl < 0) return -1;
        uint64_t n = (uint64_t)id->plen + (uint64_t)jl + 1;
        unsigned char *o = wsk_room(l, k, wsk_hdr_len(n) + n);
        if (!o) return 0;
        o += wsk_hdr(o, 1, n);
        memcpy(o, id->prefix, id->plen); o += id->plen;
        wsk_dv_json(o, buf, lim, tokp, (int)html);
        o[jl] = '}';
        return 1;
      }

      /* A broadcast of a message's data to stream sid here (rusp_ws_deliver). */
      intptr_t rusp_ws_deliver_view(intptr_t h, intptr_t sid, const void *buf, intptr_t lim, const void *tokp, intptr_t html) {
        intptr_t jl = wsk_dv_json(NULL, buf, lim, tokp, (int)html);
        if (jl < 0) return -1;
        unsigned char sb[1024];
        unsigned char *t = jl <= (intptr_t)sizeof sb ? sb : malloc((size_t)jl);
        if (!t) return -1;
        wsk_dv_json(t, buf, lim, tokp, (int)html);
        intptr_t r = rusp_ws_deliver(h, sid, (const char *)t, jl);
        if (t != sb) free(t);
        return r;
      }

      /* The JSON as a String (a broadcast that other workers or servers hear). */
      const char *rusp_ws_view_json(intptr_t h, const void *buf, intptr_t lim, const void *tokp, intptr_t html) {
        wsk_l *l = WSK_L(h);
        sp_ffi_bin_len = 0;
        intptr_t jl = wsk_dv_json(NULL, buf, lim, tokp, (int)html);
        if (jl < 0 || jl > ((intptr_t)0x7fffffff)) return "";
        if ((uint64_t)jl > l->hscap) {
          unsigned char *nb = realloc(l->hsb, (size_t)jl);
          if (!nb) return "";
          l->hsb = nb; l->hscap = (uint32_t)jl;
        }
        wsk_dv_json(l->hsb, buf, lim, tokp, (int)html);
        sp_ffi_bin_len = (int)jl;
        return (const char *)l->hsb;
      }

      /* The last field of tok whose key is k[0, kn): its first slot (8 + 6j), or -1. */
      intptr_t rusp_ws_dv_find(const void *buf, intptr_t lim, const void *tokp, const char *k, intptr_t kn) {
        const int64_t *tok = tokp;
        const unsigned char *b = buf;
        if (kn < 0 || !wsk_dv_ok(b, lim, tok)) return -1;
        for (intptr_t j = tok[2] - 1; j >= 0; j--) {
          const int64_t *f = tok + 8 + 6 * j;
          if (f[2] == kn && memcmp(b + f[1], k, (size_t)kn) == 0) return 8 + 6 * j;
        }
        return -1;
      }
    C

    ffi_func :rusp_ws_loop, [:long, :long], :long
    ffi_func :rusp_ws_set_poller, [:long, :long], :long
    ffi_func :rusp_ws_set_io, [:long, :long], :long
    ffi_func :rusp_ws_pass, [:long, :long], :long
    ffi_func :rusp_ws_count, [:long], :long
    ffi_func :rusp_ws_slots, [:long], :long
    ffi_func :rusp_ws_corked, [:long], :long
    ffi_func :rusp_ws_stat, [:long, :long], :long
    ffi_func :rusp_ws_stat_reset, [:long], :long
    ffi_func :rusp_ws_open, [:long, :long, :long, :str, :long, :long], :long
    ffi_func :rusp_ws_has, [:long, :long], :long
    ffi_func :rusp_ws_closing, [:long, :long], :long
    ffi_func :rusp_ws_close_after, [:long, :long], :long
    ffi_func :rusp_ws_kill, [:long, :long], :long
    ffi_func :rusp_ws_dead_pop, [:long], :long
    ffi_func :rusp_ws_free, [:long, :long], :long
    ffi_func :rusp_ws_close_all, [:long], :long
    ffi_func :rusp_ws_begin, [:long, :long, :ptr, :long, :ptr, :long, :long], :long
    ffi_func :rusp_ws_begin_s, [:long, :long, :str, :long, :long], :long
    ffi_func :rusp_ws_next, [:long], :long
    ffi_func :rusp_ws_moff, [:long], :long
    ffi_func :rusp_ws_mlen, [:long], :long
    ffi_func :rusp_ws_take, [:long, :ptr], :long
    ffi_func :rusp_ws_take_bin, [:long], :binstr
    ffi_func :rusp_ws_end, [:long], :long
    ffi_func :rusp_ws_send, [:long, :long, :long, :str, :long], :long
    ffi_func :rusp_ws_send_live, [:long, :long, :long, :str, :long], :long
    ffi_func :rusp_ws_send_frame, [:long, :long, :long, :str, :long], :long
    ffi_func :rusp_ws_send_raw, [:long, :long, :str, :long], :long
    ffi_func :rusp_ws_frame, [:long, :str, :long], :long
    ffi_func :rusp_ws_share, [:long, :long, :long], :long
    ffi_func :rusp_ws_flush_now, [:long, :long], :long
    ffi_func :rusp_ws_writable, [:long, :long], :long
    ffi_func :rusp_ws_uncork, [:long, :long], :long
    ffi_func :rusp_ws_deliver, [:long, :long, :str, :long], :long
    ffi_func :rusp_ws_ident_new, [:long, :str, :long, :str, :long], :long
    ffi_func :rusp_ws_ident_free, [:long, :long], :long
    ffi_func :rusp_ws_confirm, [:long, :long, :long, :str, :long], :long
    ffi_func :rusp_ws_stream_new, [:long], :long
    ffi_func :rusp_ws_stream_free, [:long, :long], :long
    ffi_func :rusp_ws_stream_size, [:long, :long], :long
    ffi_func :rusp_ws_sub_add, [:long, :long, :long, :long, :long], :long
    ffi_func :rusp_ws_sub_find, [:long, :long, :long], :long
    ffi_func :rusp_ws_sub_set_obj, [:long, :long, :long, :long], :long
    ffi_func :rusp_ws_sub_raw, [:long, :long, :ptr, :long, :long], :long
    ffi_func :rusp_ws_sub_raw_s, [:long, :long, :str, :long], :long
    ffi_func :rusp_ws_sub_count, [:long, :long], :long
    ffi_func :rusp_ws_sub_at, [:long, :long, :long], :long
    ffi_func :rusp_ws_sub_del, [:long, :long, :long], :long
    ffi_func :rusp_ws_stream_add, [:long, :long, :long, :long], :long
    ffi_func :rusp_ws_stream_del, [:long, :long, :long, :long], :long
    ffi_func :rusp_ws_sub_stream_at, [:long, :long, :long, :long], :long
    ffi_func :rusp_ws_ping_frame, [:long, :long], :long
    ffi_func :rusp_ws_ping_round, [:long, :long, :long, :long], :long
    ffi_func :rusp_ws_riders, [:long, :long], :long
    ffi_func :rusp_ws_sweep, [:long, :long, :long, :long, :long], :long
    ffi_func :rusp_ws_backlog, [:long, :long, :long, :long, :long], :long
    ffi_func :rusp_ws_waiting, [:long], :long
    ffi_func :rusp_ws_retry, [:long], :long
    ffi_func :rusp_ws_drain_all, [:long, :str, :long], :long
    ffi_func :rusp_ws_head_set, [:long, :long, :str, :long], :long
    ffi_func :rusp_ws_head_bin, [:long, :long], :binstr
    ffi_func :rusp_ws_cable_path, [:long, :str, :long], :long
    ffi_func :rusp_ws_hs_flags, [:long, :long], :long
    ffi_func :rusp_ws_hs, [:long, :long, :ptr, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_ws_known_sub, [:long, :ptr, :long, :long], :long
    ffi_func :rusp_ws_send_view, [:long, :long, :long, :ptr, :long, :ptr, :long], :long
    ffi_func :rusp_ws_deliver_view, [:long, :long, :ptr, :long, :ptr, :long], :long
    ffi_func :rusp_ws_view_json, [:long, :ptr, :long, :ptr, :long], :binstr
    ffi_func :rusp_ws_dv_find, [:ptr, :long, :ptr, :str, :long], :long
  end
end
