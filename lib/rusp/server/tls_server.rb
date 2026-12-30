# TLS termination in the server, for a binary that faces clients with no
# proxy in front (docs/deploy.md#tls-in-the-binary):
#
#   RUSP_TLS_CERT=/etc/shop/fullchain.pem RUSP_TLS_KEY=/etc/shop/privkey.pem bin/shop
#
# The certificate chain and key are PEM files (Let's Encrypt's
# fullchain.pem and privkey.pem as certbot writes them). TLS 1.2 and 1.3,
# ALPN http/1.1, no renegotiation, no compression. The records are the
# system's OpenSSL (libssl 3 or 1.1.1), loaded with dlopen when the server
# starts with a certificate: the binary still links no library, a build
# that never terminates TLS loads none, and the crypto is the one the
# system patches. RUSP_TLS_LIB names the library when it is not found
# (libssl.so.3 / libssl.so.1.1; Homebrew's openssl@3 on macOS).
#
# The sessions live in each worker's event loop: the master loads the
# certificate once, before it forks, and each worker accepts, reads and
# writes through OpenSSL in C (this file redefines Native's socket calls
# to go through it for a descriptor that has a session). A renewed
# certificate is picked up by a reload (SIGHUP: the new program loads it,
# the old workers drain). A server started without RUSP_TLS_CERT loads
# no library and serves plain HTTP.
#
# Compiled in only when the build is asked for it (RUSP_TLS=1 rusp build,
# or `config.tls_certificate` in config/environments/*.rb); the core
# files are the same in every build, so a build without it is
# byte-identical to one of a Rusp without this file.
$rusp_tls_lib = "" # the OpenSSL library loaded
$rusp_tls_server = false # the server terminates TLS (set by TLSServer.setup)
$rusp_tls_built = true # (Rusp.run refuses RUSP_TLS_CERT in a binary without this file)

module Rusp
  module TLSServer
    ffi_source <<~C
      #include <dlfcn.h>
      #include <stdlib.h>
      #include <string.h>
      #include <stdint.h>
      #include <limits.h>
      #include <stdio.h>
      #include <unistd.h>
      #include <errno.h>
      /* the plain socket calls of lib/rusp/server/native.rb */
      intptr_t rusp_read(intptr_t fd, void *buf, intptr_t cap);
      intptr_t rusp_write(intptr_t fd, const char *s, intptr_t off, intptr_t len);
      intptr_t rusp_writev2(intptr_t fd, const char *a, intptr_t aoff, intptr_t alen, const char *b, intptr_t boff, intptr_t blen);
      intptr_t rusp_close(intptr_t fd);
      intptr_t rusp_accept(intptr_t lfd);
      intptr_t rusp_accept_batch(intptr_t lfd, intptr_t pfd, void *out, intptr_t max);
      /* the WebSocket sockets' output and close (lib/rusp/cable/sockets.rb) */
      intptr_t rusp_ws_set_io(intptr_t w, intptr_t c);
      /* the session of each descriptor (0: plain) */
      static void **rusp_tls_tab = 0;
      static intptr_t rusp_tls_cap = 0;
      static int rusp_tls_ready = 0;
      #define RUSP_TLS_FD(fd) (rusp_tls_tab && (fd) >= 0 && (fd) < rusp_tls_cap && rusp_tls_tab[(fd)])

      typedef struct rusp_ssl_ctx RUSP_SSL_CTX;
      typedef struct rusp_ssl RUSP_SSL;
      static void *(*rt_TLS_server_method)(void);
      static RUSP_SSL_CTX *(*rt_SSL_CTX_new)(void *);
      static int (*rt_SSL_CTX_use_certificate_chain_file)(RUSP_SSL_CTX *, const char *);
      static int (*rt_SSL_CTX_use_PrivateKey_file)(RUSP_SSL_CTX *, const char *, int);
      static int (*rt_SSL_CTX_check_private_key)(const RUSP_SSL_CTX *);
      static intptr_t (*rt_SSL_CTX_ctrl)(RUSP_SSL_CTX *, int, intptr_t, void *);
      static uint64_t (*rt_SSL_CTX_set_options)(RUSP_SSL_CTX *, uint64_t);
      static void (*rt_SSL_CTX_set_alpn_select_cb)(RUSP_SSL_CTX *,
          int (*)(RUSP_SSL *, const unsigned char **, unsigned char *, const unsigned char *, unsigned int, void *), void *);
      static RUSP_SSL *(*rt_SSL_new)(RUSP_SSL_CTX *);
      static void (*rt_SSL_set_bio)(RUSP_SSL *, void *, void *);
      static void *(*rt_BIO_meth_new)(int, const char *);
      static int (*rt_BIO_meth_set_write)(void *, int (*)(void *, const char *, int));
      static int (*rt_BIO_meth_set_read)(void *, int (*)(void *, char *, int));
      static int (*rt_BIO_meth_set_ctrl)(void *, long (*)(void *, int, long, void *));
      static void *(*rt_BIO_new)(void *);
      static void (*rt_BIO_set_init)(void *, int);
      static void (*rt_BIO_set_flags)(void *, int);
      static void (*rt_BIO_clear_flags)(void *, int);
      static void (*rt_SSL_set_accept_state)(RUSP_SSL *);
      static int (*rt_SSL_read)(RUSP_SSL *, void *, int);
      static int (*rt_SSL_write)(RUSP_SSL *, const void *, int);
      static int (*rt_SSL_get_error)(const RUSP_SSL *, int);
      static int (*rt_SSL_shutdown)(RUSP_SSL *);
      static void (*rt_SSL_free)(RUSP_SSL *);
      static uintptr_t (*rt_ERR_get_error)(void);
      static void (*rt_ERR_error_string_n)(uintptr_t, char *, size_t);
      static void (*rt_ERR_clear_error)(void);
      static RUSP_SSL_CTX *rt_ctx = 0;
      static char rt_err[512];

      /* OpenSSL's constants (stable across 1.1.1 and 3.x). */
      #define RT_FILETYPE_PEM 1
      #define RT_CTRL_MODE 33
      #define RT_CTRL_SET_MIN_PROTO 123
      #define RT_TLS1_2 0x0303
      #define RT_MODE_PARTIAL_WRITE 1
      #define RT_MODE_MOVING_BUFFER 2
      #define RT_MODE_RELEASE_BUFFERS 16
      #define RT_OP_NO_COMPRESSION (((uintptr_t)1) << 17)
      #define RT_OP_SERVER_PREFERENCE (((uintptr_t)1) << 22)
      #define RT_OP_NO_RENEGOTIATION (((uintptr_t)1) << 30)
      #define RT_WANT_READ 2
      #define RT_WANT_WRITE 3
      #define RT_SYSCALL 5
      #define RT_ZERO_RETURN 6
      #define RT_ALPN_OK 0
      #define RT_ALPN_NOACK 3
      #define RT_BIO_TYPE (0x0400 | 127) /* a source/sink BIO of ours */
      #define RT_BIO_RETRY_READ (0x01 | 0x08) /* BIO_FLAGS_READ | BIO_FLAGS_SHOULD_RETRY */
      #define RT_BIO_RETRY_FLAGS (0x07 | 0x08) /* BIO_FLAGS_RWS | BIO_FLAGS_SHOULD_RETRY */
      #define RT_BIO_CTRL_FLUSH 11

      static void rt_openssl_error(const char *what) {
        uintptr_t e = rt_ERR_get_error ? rt_ERR_get_error() : 0;
        char buf[256] = "";
        if (e && rt_ERR_error_string_n) rt_ERR_error_string_n(e, buf, sizeof buf);
        snprintf(rt_err, sizeof rt_err, "%s%s%s", what, buf[0] ? ": " : "", buf);
      }

      /* ALPN: http/1.1 when the client offers it; otherwise no protocol is
         agreed (an HTTP/1.1 client that sends none still works). */
      static int rt_alpn(RUSP_SSL *s, const unsigned char **out, unsigned char *outlen, const unsigned char *in,
                         unsigned int inlen, void *arg) {
        (void)s; (void)arg;
        unsigned int i = 0;
        while (i < inlen) {
          unsigned int n = in[i];
          if (i + 1 + n > inlen) break;
          if (n == 8 && memcmp(in + i + 1, "http/1.1", 8) == 0) { *out = in + i + 1; *outlen = 8; return RT_ALPN_OK; }
          i += 1 + n;
        }
        return RT_ALPN_NOACK;
      }

      /* A connection's session and the records it could not send yet.
         OpenSSL reads and writes through a BIO of ours, never the socket:
         rt_read reads the socket once and hands OpenSSL those bytes;
         rt_write has OpenSSL put every record of the bytes it is given
         into one buffer and writes them with one write(2). Through a
         socket BIO each record cost a write, and each read two (a record's
         header, then its body) plus one that found nothing: five system
         calls for a request and its answer instead of two. */
      typedef struct {
        RUSP_SSL *s;
        char *pend;          /* records made but not taken by the socket */
        intptr_t pend_len, pend_off;
        intptr_t pend_plain; /* the caller's bytes they carry */
      } rt_conn;

      /* The bytes OpenSSL reads (one socket read) and the records it
         writes, for the call in progress (one per thread). */
      static __thread const char *rt_in_p;
      static __thread intptr_t rt_in_len;
      static __thread char *rt_out;
      static __thread intptr_t rt_out_len, rt_out_cap;
      static __thread char *rt_stage;
      #define RT_REC 16384           /* plaintext of one record at most */
      #define RT_REC_MAX (RT_REC + 512) /* ... and the record (header, tag, padding) */
      #define RT_WR_MAX (4 * RT_REC)   /* plaintext one rt_write takes at most */
      #define RT_STAGE 65536

      static int rt_bio_write(void *b, const char *p, int n) {
        (void)b;
        if (n <= 0) return 0;
        if (rt_out_len + n > rt_out_cap) {
          intptr_t cap = rt_out_cap ? rt_out_cap : RT_WR_MAX + 8 * RT_REC_MAX;
          while (cap < rt_out_len + n) cap *= 2;
          char *o = realloc(rt_out, (size_t)cap);
          if (!o) return -1;
          rt_out = o; rt_out_cap = cap;
        }
        memcpy(rt_out + rt_out_len, p, (size_t)n);
        rt_out_len += n;
        return n;
      }
      static int rt_bio_read(void *b, char *p, int n) {
        rt_BIO_clear_flags(b, RT_BIO_RETRY_FLAGS);
        if (rt_in_len <= 0) { rt_BIO_set_flags(b, RT_BIO_RETRY_READ); return -1; }
        if (n > rt_in_len) n = (int)rt_in_len;
        memcpy(p, rt_in_p, (size_t)n);
        rt_in_p += n; rt_in_len -= n;
        return n;
      }
      static long rt_bio_ctrl(void *b, int cmd, long num, void *ptr) {
        (void)b; (void)num; (void)ptr;
        return cmd == RT_BIO_CTRL_FLUSH ? 1 : 0;
      }
      static void *rt_bio_meth = 0;

      /* What the records made by the call in progress (rt_out) leave
         unsent after one write: kept on the connection. */
      static void rt_send(intptr_t fd, rt_conn *c) {
        intptr_t n = rt_out_len, w = 0;
        rt_out_len = 0;
        if (n <= 0) return;
        if (c->pend_len == 0) {
          w = write((int)fd, rt_out, (size_t)n);
          if (w < 0) w = 0;
          if (w == n) return;
        }
        intptr_t keep = c->pend_len - c->pend_off + (n - w);
        char *q = malloc((size_t)keep);
        if (!q) return;
        if (c->pend_len > c->pend_off) memcpy(q, c->pend + c->pend_off, (size_t)(c->pend_len - c->pend_off));
        memcpy(q + (c->pend_len - c->pend_off), rt_out + w, (size_t)(n - w));
        free(c->pend);
        c->pend = q; c->pend_len = keep; c->pend_off = 0;
      }
      /* Records kept from before, offered to the socket: 1 all sent. */
      static int rt_flush(intptr_t fd, rt_conn *c) {
        while (c->pend_off < c->pend_len) {
          ssize_t w = write((int)fd, c->pend + c->pend_off, (size_t)(c->pend_len - c->pend_off));
          if (w <= 0) return 0;
          c->pend_off += w;
        }
        free(c->pend);
        c->pend = 0; c->pend_len = c->pend_off = 0;
        return 1;
      }

      static void rt_drop(intptr_t fd) {
        if (fd < 0 || fd >= rusp_tls_cap || !rusp_tls_tab[fd]) return;
        rt_conn *c = rusp_tls_tab[fd];
        rusp_tls_tab[fd] = 0;
        rt_out_len = 0;
        rt_SSL_shutdown(c->s); /* (one non-blocking close_notify; the answer is not waited for) */
        if (c->pend_len == 0) rt_send(fd, c);
        rt_out_len = 0;
        rt_SSL_free(c->s);
        free(c->pend);
        free(c);
      }

      static void rt_accept(intptr_t fd) {
        if (fd < 0) return;
        if (fd >= rusp_tls_cap) {
          intptr_t cap = rusp_tls_cap ? rusp_tls_cap : 1024;
          while (cap <= fd) cap *= 2;
          void **t = realloc(rusp_tls_tab, (size_t)cap * sizeof(void *));
          if (!t) return;
          memset(t + rusp_tls_cap, 0, (size_t)(cap - rusp_tls_cap) * sizeof(void *));
          rusp_tls_tab = t; rusp_tls_cap = cap;
        }
        rt_drop(fd); /* a session left by a descriptor closed some other way */
        rt_conn *c = calloc(1, sizeof *c);
        if (!c) return;
        c->s = rt_SSL_new(rt_ctx);
        void *b = c->s ? rt_BIO_new(rt_bio_meth) : 0;
        if (!b) { if (c->s) rt_SSL_free(c->s); free(c); return; }
        rt_BIO_set_init(b, 1);
        rt_SSL_set_bio(c->s, b, b);
        rt_SSL_set_accept_state(c->s);
        rusp_tls_tab[fd] = c;
      }

      /* Like rusp_read: > 0 bytes, 0 the peer closed, -1 try again later,
         -2 error. The handshake runs inside the first reads (its answer
         goes out at the end of the read). One socket read takes at most
         cap - RT_REC_MAX - 1024 bytes: with a partial record OpenSSL kept
         from before, the plaintext of every whole record among them fits
         in cap, so OpenSSL never keeps decrypted bytes back and anything
         not read yet is still in the socket, where the poller sees it. */
      static intptr_t rt_read(intptr_t fd, void *buf, intptr_t cap) {
        rt_conn *c = rusp_tls_tab[fd];
        if (c->pend_len > 0) rt_flush(fd, c);
        if (!rt_stage && !(rt_stage = malloc(RT_STAGE))) return -2;
        intptr_t want = cap - RT_REC_MAX - 1024;
        if (want > RT_STAGE) want = RT_STAGE;
        if (want < 1024) want = 1024;
        ssize_t r = read((int)fd, rt_stage, (size_t)want);
        if (r == 0) return 0;
        if (r < 0) return (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) ? -1 : -2;
        rt_in_p = rt_stage; rt_in_len = r;
        char *b = buf;
        intptr_t got = 0, res = -1; /* -1: wants more bytes; 0: closed; -2: error */
        rt_ERR_clear_error();
        rt_out_len = 0;
        while (got < cap) {
          int n = rt_SSL_read(c->s, b + got, cap - got > INT_MAX ? INT_MAX : (int)(cap - got));
          if (n > 0) { got += n; continue; }
          int e = rt_SSL_get_error(c->s, n);
          if (e == RT_WANT_READ || e == RT_WANT_WRITE) break;
          res = e == RT_ZERO_RETURN ? 0 : -2;
          break;
        }
        rt_send(fd, c); /* the handshake's records, a session ticket, an alert */
        rt_in_p = 0; rt_in_len = 0;
        if (got > 0) return got; /* (a close or an error comes with the next read) */
        return res;
      }

      /* Like rusp_write, for the bytes of a then those of b (a response's
         head and its body): >= 0 bytes taken, -1 try again later (with the
         same bytes, from the same place), -2 error. Records of RT_REC
         bytes run across the two (a head is not a record of its own), and
         every record of one call goes out in one write. Records the socket
         could not take whole are kept on the connection; the bytes they
         carry count as taken once they have gone (the call that finds
         them all sent answers that many). */
      static __thread char *rt_join;
      static intptr_t rt_write2(intptr_t fd, const char *a, intptr_t alen, const char *b, intptr_t blen) {
        rt_conn *c = rusp_tls_tab[fd];
        intptr_t len = alen + blen;
        if (len <= 0) return 0;
        if (c->pend_len > 0 || c->pend_plain > 0) {
          if (!rt_flush(fd, c)) return -1;
          intptr_t done = c->pend_plain;
          c->pend_plain = 0;
          if (done > 0) return done < len ? done : len;
        }
        intptr_t take = len > RT_WR_MAX ? RT_WR_MAX : len;
        intptr_t ends[RT_WR_MAX / RT_REC + 1]; /* each record's end in rt_out */
        int nrec = 0;
        rt_ERR_clear_error();
        rt_out_len = 0;
        for (intptr_t off = 0; off < take;) {
          intptr_t k = take - off > RT_REC ? RT_REC : take - off;
          const char *q;
          if (off + k <= alen) q = a + off;
          else if (off >= alen) q = b + (off - alen);
          else { /* the end of a and the start of b, in one record */
            if (!rt_join && !(rt_join = malloc(RT_REC))) return -2;
            memcpy(rt_join, a + off, (size_t)(alen - off));
            memcpy(rt_join + (alen - off), b, (size_t)(k - (alen - off)));
            q = rt_join;
          }
          int n = rt_SSL_write(c->s, q, (int)k);
          if (n != k) { rt_out_len = 0; return -2; } /* (our BIO takes everything) */
          off += n;
          ends[nrec++] = rt_out_len;
        }
        intptr_t total = rt_out_len;
        rt_out_len = 0;
        ssize_t w = write((int)fd, rt_out, (size_t)total);
        if (w < 0) {
          if (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) return -2;
          w = 0;
        }
        if (w == total) return take;
        /* What the socket left: the records not sent whole, kept; the
           bytes of the records before them, taken. */
        int i = 0;
        while (i < nrec && ends[i] <= w) i++;
        intptr_t sent = (intptr_t)i * RT_REC; /* (i < nrec: the last record was not sent whole) */
        intptr_t keep = total - w;
        char *q = malloc((size_t)keep);
        if (!q) return -2;
        memcpy(q, rt_out + w, (size_t)keep);
        c->pend = q; c->pend_len = keep; c->pend_off = 0;
        c->pend_plain = take - sent;
        return sent > 0 ? sent : -1;
      }
      static intptr_t rt_write(intptr_t fd, const char *p, intptr_t len) {
        return rt_write2(fd, p, len, 0, 0);
      }

      #define RT_SYM(name) if (!(*(void **)&rt_##name = dlsym(lib, #name))) { \\
          snprintf(rt_err, sizeof rt_err, "%s has no %s (OpenSSL 1.1.1 or 3 is needed)", path, #name); return -1; }

      /* Loads libssl and the certificate; installs the hooks. 0 ok, -1
         error (rusp_tls_error says what), -2 no libssl could be loaded
         (rusp_tls_error names what was tried). */
      intptr_t rusp_tls_setup(const char *libpath, const char *cert, const char *key) {
        void *lib = 0;
        const char *path = libpath;
        if (libpath && libpath[0]) {
          lib = dlopen(libpath, RTLD_NOW | RTLD_GLOBAL);
          if (!lib) { snprintf(rt_err, sizeof rt_err, "%s", libpath); return -2; }
        } else {
          /* (never a bare libssl.dylib on macOS: the system's aborts the process) */
          static const char *tries[] = { "libssl.so.3", "libssl.so.1.1", "/opt/homebrew/opt/openssl@3/lib/libssl.3.dylib",
                                         "/usr/local/opt/openssl@3/lib/libssl.3.dylib", "/opt/local/lib/libssl.3.dylib", 0 };
          for (int i = 0; tries[i] && !lib; i++) {
            lib = dlopen(tries[i], RTLD_NOW | RTLD_GLOBAL);
            path = tries[i];
          }
          if (!lib) {
            snprintf(rt_err, sizeof rt_err, "libssl.so.3, libssl.so.1.1, openssl@3's libssl.3.dylib");
            return -2;
          }
        }
        RT_SYM(TLS_server_method) RT_SYM(SSL_CTX_new) RT_SYM(SSL_CTX_use_certificate_chain_file)
        RT_SYM(SSL_CTX_use_PrivateKey_file) RT_SYM(SSL_CTX_check_private_key) RT_SYM(SSL_CTX_ctrl)
        RT_SYM(SSL_CTX_set_options) RT_SYM(SSL_CTX_set_alpn_select_cb) RT_SYM(SSL_new) RT_SYM(SSL_set_bio)
        RT_SYM(SSL_set_accept_state) RT_SYM(SSL_read) RT_SYM(SSL_write) RT_SYM(SSL_get_error) RT_SYM(SSL_shutdown)
        RT_SYM(SSL_free) RT_SYM(ERR_get_error) RT_SYM(ERR_error_string_n) RT_SYM(ERR_clear_error)
        RT_SYM(BIO_meth_new) RT_SYM(BIO_meth_set_write) RT_SYM(BIO_meth_set_read) RT_SYM(BIO_meth_set_ctrl)
        RT_SYM(BIO_new) RT_SYM(BIO_set_init) RT_SYM(BIO_set_flags) RT_SYM(BIO_clear_flags)
        rt_bio_meth = rt_BIO_meth_new(RT_BIO_TYPE, "rusp");
        if (!rt_bio_meth) { rt_openssl_error("BIO_meth_new failed"); return -1; }
        rt_BIO_meth_set_write(rt_bio_meth, rt_bio_write);
        rt_BIO_meth_set_read(rt_bio_meth, rt_bio_read);
        rt_BIO_meth_set_ctrl(rt_bio_meth, rt_bio_ctrl);
        rt_ctx = rt_SSL_CTX_new(rt_TLS_server_method());
        if (!rt_ctx) { rt_openssl_error("SSL_CTX_new failed"); return -1; }
        rt_SSL_CTX_ctrl(rt_ctx, RT_CTRL_SET_MIN_PROTO, RT_TLS1_2, 0);
        rt_SSL_CTX_ctrl(rt_ctx, RT_CTRL_MODE, RT_MODE_PARTIAL_WRITE | RT_MODE_MOVING_BUFFER | RT_MODE_RELEASE_BUFFERS, 0);
        rt_SSL_CTX_set_options(rt_ctx, RT_OP_NO_COMPRESSION | RT_OP_SERVER_PREFERENCE | RT_OP_NO_RENEGOTIATION);
        rt_SSL_CTX_set_alpn_select_cb(rt_ctx, rt_alpn, 0);
        if (rt_SSL_CTX_use_certificate_chain_file(rt_ctx, cert) != 1) { rt_openssl_error("cannot use the certificate chain in RUSP_TLS_CERT"); return -1; }
        if (rt_SSL_CTX_use_PrivateKey_file(rt_ctx, key, RT_FILETYPE_PEM) != 1) { rt_openssl_error("cannot use the private key in RUSP_TLS_KEY"); return -1; }
        if (rt_SSL_CTX_check_private_key(rt_ctx) != 1) { rt_openssl_error("RUSP_TLS_KEY is not the certificate's key"); return -1; }
        snprintf(rt_err, sizeof rt_err, "%s", path);
        rusp_tls_ready = 1;
        return 0;
      }

      /* The server's socket calls once TLS is set up (Native's methods of
         the same names call these, below): a descriptor with a session
         goes through OpenSSL, any other to the plain call. */
      intptr_t rusp_tls_rd(intptr_t fd, void *buf, intptr_t cap) {
        return RUSP_TLS_FD(fd) ? rt_read(fd, buf, cap) : rusp_read(fd, buf, cap);
      }
      intptr_t rusp_tls_wr(intptr_t fd, const char *p, intptr_t off, intptr_t len) {
        return RUSP_TLS_FD(fd) ? rt_write(fd, p + off, len) : rusp_write(fd, p, off, len);
      }
      /* rusp_writev2 (a response's head, then its body from its own bytes):
         for a TLS connection the two runs go through OpenSSL together, in
         records that run across them, answering as rusp_writev2 does (bytes
         taken, or -1 / -2 when nothing was). */
      intptr_t rusp_tls_wv2(intptr_t fd, const char *a, intptr_t aoff, intptr_t alen, const char *b, intptr_t boff, intptr_t blen) {
        if (!RUSP_TLS_FD(fd)) return rusp_writev2(fd, a, aoff, alen, b, boff, blen);
        if (aoff < 0 || alen < 0 || boff < 0 || blen < 0) return -2;
        return rt_write2(fd, a + aoff, alen, b + boff, blen);
      }
      intptr_t rusp_tls_wr_all(const void *fds, intptr_t n, const char *p, intptr_t len, void *res) {
        const int32_t *fd = fds;
        int64_t *out = res;
        for (intptr_t i = 0; i < n; i++) out[i] = rusp_tls_wr((intptr_t)fd[i], p, 0, len);
        return 0;
      }
      intptr_t rusp_tls_cl(intptr_t fd) {
        if (RUSP_TLS_FD(fd)) rt_drop(fd);
        return rusp_close(fd);
      }
      intptr_t rusp_tls_acc(intptr_t lfd) {
        intptr_t c = rusp_accept(lfd);
        if (c >= 0 && rusp_tls_ready) rt_accept(c);
        return c;
      }
      intptr_t rusp_tls_acc_batch(intptr_t lfd, intptr_t pfd, void *out, intptr_t max) {
        intptr_t n = rusp_accept_batch(lfd, pfd, out, max);
        const int32_t *o = out;
        if (rusp_tls_ready) for (intptr_t i = 0; i < n; i++) if (o[i] >= 0) rt_accept(o[i]);
        return n;
      }
      /* The WebSocket sockets' writes and closes (the C side writes their
         frames itself) go through OpenSSL as well. */
      static intptr_t rt_ws_write(intptr_t fd, const char *p, intptr_t len) {
        return RUSP_TLS_FD(fd) ? rt_write(fd, p, len) : rusp_write(fd, p, 0, len);
      }
      static intptr_t rt_ws_close(intptr_t fd) { return rusp_tls_cl(fd); }
      intptr_t rusp_tls_ws_hooks(void) {
        return rusp_ws_set_io((intptr_t)&rt_ws_write, (intptr_t)&rt_ws_close);
      }
      /* The last error, or the library loaded. */
      const char *rusp_tls_error(void) { return rt_err; }
    C

    ffi_func :rusp_tls_setup, [:str, :str, :str], :long
    ffi_func :rusp_tls_error, [], :str
    ffi_func :rusp_tls_rd, [:long, :ptr, :long], :long
    ffi_func :rusp_tls_wr, [:long, :str, :long, :long], :long
    ffi_func :rusp_tls_wv2, [:long, :str, :long, :long, :str, :long, :long], :long
    ffi_func :rusp_tls_wr_all, [:ptr, :long, :str, :long, :ptr], :long
    ffi_func :rusp_tls_ws_hooks, [], :long
    ffi_func :rusp_tls_cl, [:long], :long
    ffi_func :rusp_tls_acc, [:long], :long
    ffi_func :rusp_tls_acc_batch, [:long, :long, :ptr, :long], :long

    # Called at boot (Rusp.run) when RUSP_TLS_CERT is set: loads OpenSSL
    # and the certificate, or stops the boot with the reason.
    #: () -> void
    def self.setup
      cert = ENV["RUSP_TLS_CERT"].to_s
      key = ENV["RUSP_TLS_KEY"].to_s
      key = cert if key.empty? # (one PEM file holding both)
      [cert, key].uniq.each do |f|
        raise BootError, "RUSP_TLS_CERT/RUSP_TLS_KEY: #{f} is not a readable file" unless File.file?(f) && File.readable?(f)
      end
      r = TLSServer.rusp_tls_setup(ENV["RUSP_TLS_LIB"].to_s, cert, key)
      if r == -2
        raise BootError, "TLS: RUSP_TLS_CERT is set, and TLS needs OpenSSL's libssl and libcrypto (3.x or 1.1.1), " \
                         "which could not be loaded (tried #{TLSServer.rusp_tls_error}). Install #{TLSServer.package_hint}, " \
                         "or set RUSP_TLS_LIB to the library's path"
      end
      raise BootError, "TLS: #{TLSServer.rusp_tls_error}" if r != 0
      $rusp_tls_lib = TLSServer.rusp_tls_error.to_s
      $rusp_tls_server = true
      TLSServer.rusp_tls_ws_hooks # (WebSocket frames, written on the C side)
      Rusp.log("TLS: connections are encrypted with #{cert} (OpenSSL from #{$rusp_tls_lib}); the address below is served as https")
      nil
    end
  end

  module TLSServer
    # The package that holds libssl on this system.
    #: () -> String
    def self.package_hint
      return "OpenSSL 3 with Homebrew (brew install openssl@3)" if File.directory?("/System/Library") # macOS
      os = File.file?("/etc/os-release") ? File.read("/etc/os-release").downcase : ""
      ids = os.split("\n").select { |l| l.start_with?("id=") || l.start_with?("id_like=") }.join(" ")
      return "libssl3 (apk add libssl3)" if ids.include?("alpine")
      return "libssl3 (apt install libssl3)" if ids.include?("debian") || ids.include?("ubuntu")
      if ids.include?("rhel") || ids.include?("fedora") || ids.include?("centos") || ids.include?("amzn") || ids.include?("suse")
        return "openssl-libs (dnf install openssl-libs)"
      end
      return "openssl (pacman -S openssl)" if ids.include?("arch")
      "your system's OpenSSL library package (libssl3 on Debian/Ubuntu, openssl-libs on Fedora/RHEL)"
    end
  end

  # The event loop's socket calls, through OpenSSL for TLS connections
  # (and as before for everything else: the hub, the inbox, database
  # sockets). Redefined here so the core files stay as they are in a
  # build without TLS.
  module Native
    def self.rusp_read(fd, buf, cap)
      TLSServer.rusp_tls_rd(fd, buf, cap)
    end

    def self.rusp_write(fd, s, off, len)
      TLSServer.rusp_tls_wr(fd, s, off, len)
    end

    def self.rusp_writev2(fd, a, aoff, alen, b, boff, blen)
      TLSServer.rusp_tls_wv2(fd, a, aoff, alen, b, boff, blen)
    end

    def self.rusp_write_all(fds, n, s, len, res)
      TLSServer.rusp_tls_wr_all(fds, n, s, len, res)
    end

    def self.rusp_close(fd)
      TLSServer.rusp_tls_cl(fd)
    end

    def self.rusp_accept(lfd)
      TLSServer.rusp_tls_acc(lfd)
    end

    def self.rusp_accept_batch(lfd, pfd, out, max)
      TLSServer.rusp_tls_acc_batch(lfd, pfd, out, max)
    end
  end

  class << self
    alias_method :rusp_run_without_tls, :run
  end

  # Loads the certificate before the server starts (and in a reload's
  # --check, so a broken certificate leaves the running version serving).
  def self.run(port: nil, host: nil)
    commands = ARGV.any? { |a| a.to_s.start_with?("db:") } || ARGV.include?("routes") || ARGV[0] == "config" ||
               ARGV[0] == "down" || ARGV[0] == "up" || ARGV[0] == "supervisor"
    if !ENV["RUSP_TLS_CERT"].to_s.empty? && !commands
      begin
        TLSServer.setup
        # A TLS session cannot move to another worker, so the elastic
        # controller's way of evening out connections (moving idle ones)
        # is off; instead every worker accepts and the board keeps the
        # accepts even. (Left to one worker, 64 connections shared its one
        # database connection: a sixth of the throughput.)
        ENV["RUSP_ELASTIC"] = "0" if ENV["RUSP_ELASTIC"].to_s.empty?
      rescue BootError => e
        log("cannot start: #{e.message}")
        exit(CONFIG_ERROR_STATUS)
      end
    end
    rusp_run_without_tls(port: port, host: host)
  end

  class Request
    # TLS ends here (when the server was started with a certificate).
    def ssl?
      return true if $rusp_tls_server
      ENV["RUSP_TRUST_PROXY"] == "1" && header("x-forwarded-proto").to_s.downcase == "https"
    end
  end

  class EventLoop
    alias_method :rusp_el_move_plain, :el_move
    alias_method :rusp_ws_hand_off_plain, :ws_hand_off

    # A TLS session lives in the worker that accepted the connection: no
    # idle HTTP connection or new WebSocket moves to another worker.
    def el_move(acc, count, below, now)
      return nil if $rusp_tls_server
      rusp_el_move_plain(acc, count, below, now)
    end

    def ws_hand_off(c, data)
      return false if $rusp_tls_server
      rusp_ws_hand_off_plain(c, data)
    end

    # Nor is a TLS connection shared ("Shared connections" in server.rb):
    # another worker holding a duplicate of its descriptor has no session
    # for it, so it would read the records as plain bytes, answer them as a
    # bad request and close the connection (on a crowded machine, where
    # connections are shared by default, a client saw some of its requests
    # fail this way).
    alias_method :rusp_sh_join_plain, :sh_join
    def sh_join
      if $rusp_tls_server
        @sh = false
        @db_share = false
        return
      end
      rusp_sh_join_plain
    end
    private :el_move, :ws_hand_off, :sh_join
  end
end
