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
      static int (*rt_SSL_set_fd)(RUSP_SSL *, int);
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

      static void rt_drop(intptr_t fd) {
        if (fd < 0 || fd >= rusp_tls_cap || !rusp_tls_tab[fd]) return;
        RUSP_SSL *s = rusp_tls_tab[fd];
        rusp_tls_tab[fd] = 0;
        rt_SSL_shutdown(s); /* (one non-blocking close_notify; the answer is not waited for) */
        rt_SSL_free(s);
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
        RUSP_SSL *s = rt_SSL_new(rt_ctx);
        if (!s) return;
        rt_SSL_set_fd(s, (int)fd);
        rt_SSL_set_accept_state(s);
        rusp_tls_tab[fd] = s;
      }

      /* Like rusp_read: > 0 bytes, 0 the peer closed, -1 try again later,
         -2 error. The handshake runs inside the first reads. SSL_read is
         called only with room for a whole record (16 KB), so OpenSSL never
         keeps decrypted bytes back: anything not read yet is still in the
         socket, and the poller says so. */
      static intptr_t rt_read(intptr_t fd, void *buf, intptr_t cap) {
        RUSP_SSL *s = rusp_tls_tab[fd];
        char *b = buf;
        intptr_t got = 0;
        rt_ERR_clear_error();
        while (got == 0 || cap - got >= 16384) {
          intptr_t room = cap - got;
          int n = rt_SSL_read(s, b + got, room > INT_MAX ? INT_MAX : (int)room);
          if (n > 0) { got += n; continue; }
          int e = rt_SSL_get_error(s, n);
          if (e == RT_WANT_READ || e == RT_WANT_WRITE) break;
          if (got > 0) break; /* (the close or the error comes with the next read) */
          if (e == RT_ZERO_RETURN || (e == RT_SYSCALL && n == 0)) return 0;
          return -2;
        }
        return got > 0 ? got : -1;
      }

      /* Like rusp_write: >= 0 bytes taken, -1 try again later (with the same
         bytes: OpenSSL may hold an encrypted record of them), -2 error. */
      static intptr_t rt_write(intptr_t fd, const char *p, intptr_t len) {
        RUSP_SSL *s = rusp_tls_tab[fd];
        if (len <= 0) return 0;
        rt_ERR_clear_error();
        int n = rt_SSL_write(s, p, len > INT_MAX ? INT_MAX : (int)len);
        if (n > 0) return n;
        int e = rt_SSL_get_error(s, n);
        if (e == RT_WANT_WRITE || e == RT_WANT_READ) return -1;
        return -2;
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
        RT_SYM(SSL_CTX_set_options) RT_SYM(SSL_CTX_set_alpn_select_cb) RT_SYM(SSL_new) RT_SYM(SSL_set_fd)
        RT_SYM(SSL_set_accept_state) RT_SYM(SSL_read) RT_SYM(SSL_write) RT_SYM(SSL_get_error) RT_SYM(SSL_shutdown)
        RT_SYM(SSL_free) RT_SYM(ERR_get_error) RT_SYM(ERR_error_string_n) RT_SYM(ERR_clear_error)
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
         for a TLS connection the two runs go through OpenSSL one after the
         other, answering as rusp_writev2 does (bytes taken, or -1 / -2 when
         nothing was). A run OpenSSL could not take whole is offered again
         from the same byte (the caller's next write starts there). */
      intptr_t rusp_tls_wv2(intptr_t fd, const char *a, intptr_t aoff, intptr_t alen, const char *b, intptr_t boff, intptr_t blen) {
        if (!RUSP_TLS_FD(fd)) return rusp_writev2(fd, a, aoff, alen, b, boff, blen);
        if (aoff < 0 || alen < 0 || boff < 0 || blen < 0) return -2;
        intptr_t w = 0;
        if (alen > 0) {
          intptr_t r = rt_write(fd, a + aoff, alen);
          if (r < 0) return r;
          if (r < alen) return r;
          w = r;
        }
        if (blen > 0) {
          intptr_t r = rt_write(fd, b + boff, blen);
          if (r < 0) return w > 0 ? w : r;
          w += r;
        }
        return w;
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
