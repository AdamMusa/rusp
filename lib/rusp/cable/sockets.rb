# Rusp::WsNative -- WebSockets on the C side (lib/rusp/server/server.rb
# drives it): every socket's state after its upgrade, its frames in and
# out, its subscriptions and the streams they listen to, the fan-out of a
# broadcast and the heartbeat. Ruby keeps only what an app writes or
# subclasses -- its CableConnection and Channel objects -- and only while
# they hold something of their own (see EventLoop#cable_obj).
module Rusp
  module WsNative
    ffi_source <<~'C'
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
      typedef struct { unsigned char *raw, *prefix; uint32_t rawlen, plen; uint64_t stamp; wsk_f *frame, *confirm; } wsk_id;
      typedef struct { int32_t fd; uint32_t ident; } wsk_se;
      typedef struct { wsk_se *e; uint32_t n, cap, used, pad; } wsk_st;
      typedef struct { int32_t *a; uint32_t n, cap; } wsk_list;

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

      /* Writes what is queued, up to 64 frames and 256 KB a call. */
      static void wsk_flush(wsk_l *l, wsk *s) {
        if (s->flags & WSK_DEAD) return;
        wsk_q *q = s->q;
        if (!q || q->n == 0) { wsk_drained(l, s); return; }
        if (q->bytes - q->off > l->max_queue) { wsk_kill(l, s); return; }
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
      intptr_t rusp_ws_open(intptr_t h, intptr_t fd, intptr_t now, const char *s, intptr_t len, intptr_t closing) {
        wsk_l *l = WSK_L(h);
        if (fd < 0 || fd > 0x7ffffff || len < 0) return -1;
        if ((uintptr_t)fd >= l->nfds) {
          uint32_t c = l->nfds ? l->nfds : 64;
          while (c <= (uint32_t)fd) c *= 2;
          wsk **a = realloc(l->fds, (size_t)c * sizeof *a);
          if (!a) return -1;
          memset(a + l->nfds, 0, (size_t)(c - l->nfds) * sizeof *a);
          l->fds = a; l->nfds = c;
        }
        if (l->fds[fd]) return -1;
        wsk *k = calloc(1, sizeof *k);
        if (!k) return -1;
        k->fd = (int32_t)fd;
        k->last_ms = now;
        l->fds[fd] = k;
        l->count++;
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
        close((int)fd);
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
            wsk_frame_own(l, k, 8, b + p, plen >= 2 ? 2 : 0);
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
        return cid;
      }

      intptr_t rusp_ws_ident_free(intptr_t h, intptr_t cid) {
        wsk_l *l = WSK_L(h);
        wsk_id *id = wsk_ident(l, cid);
        if (!id) return -1;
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
          if (k && !(k->flags & (WSK_PING_NEXT | WSK_CLOSING | WSK_DEAD))) {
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
          if (idle > idle_ms) { wsk_kill(l, k); cut++; }
          else if (!(k->flags & WSK_CLOSING) && l->probe) wsk_share(l, k, l->probe);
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
    C

    ffi_func :rusp_ws_loop, [:long, :long], :long
    ffi_func :rusp_ws_set_poller, [:long, :long], :long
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
  end
end
