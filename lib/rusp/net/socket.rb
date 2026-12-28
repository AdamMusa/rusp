# Rusp::DBNet -- the client sockets of the PostgreSQL and MySQL adapters.
#
# Like lib/rusp/server/native.rb this is syscall glue only (getaddrinfo, socket,
# connect, poll, read, write): every byte of the wire protocols is built and
# parsed in Ruby (gems/rusp_pg/postgresql.rb, gems/rusp_mysql/mysql.rb). Calls block the
# calling process for at most the timeout they are given, the way a SQLite
# call blocks today: a worker waits for its database.
module Rusp
  module DBNet
    ffi_source <<~C
      #include <sys/types.h>
      #include <inttypes.h>
      #include <sys/socket.h>
      #include <sys/un.h>
      #include <netinet/in.h>
      #include <netinet/tcp.h>
      #include <netdb.h>
      #include <unistd.h>
      #include <fcntl.h>
      #include <errno.h>
      #include <poll.h>
      #include <string.h>
      #include <stdio.h>
      #include <ifaddrs.h>
      #include <arpa/inet.h>

      static void rusp_dbn_opts(int fd) {
        int one = 1;
      #ifdef SO_NOSIGPIPE
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      #endif
        fcntl(fd, F_SETFD, FD_CLOEXEC);
        fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
      }

      /* Waits for fd to be readable (ev = POLLIN) or writable (POLLOUT).
         1 ready, 0 timed out, -1 error. timeout_ms < 0 waits forever. */
      static int rusp_dbn_wait(int fd, short ev, intptr_t timeout_ms) {
        struct pollfd p; p.fd = fd; p.events = ev; p.revents = 0;
        for (;;) {
          int r = poll(&p, 1, (int)timeout_ms);
          if (r < 0 && errno == EINTR) continue;
          if (r < 0) return -1;
          return r > 0 ? 1 : 0;
        }
      }

      /* Is host this machine? 1 for "", localhost, a loopback address or
         one of this machine's interfaces (by getaddrinfo, compared with
         getifaddrs), else 0 (a name that does not resolve counts as
         another machine). */
      intptr_t rusp_dbn_host_local(const char *host) {
        if (!host || !*host || strcmp(host, "localhost") == 0) return 1;
        struct addrinfo hints, *res = NULL, *ai;
        memset(&hints, 0, sizeof hints);
        hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM;
        if (getaddrinfo(host, NULL, &hints, &res) != 0 || !res) return 0;
        struct ifaddrs *ifs = NULL;
        getifaddrs(&ifs);
        intptr_t local = 0;
        for (ai = res; ai && !local; ai = ai->ai_next) {
          if (ai->ai_family == AF_INET) {
            struct in_addr a = ((struct sockaddr_in *)ai->ai_addr)->sin_addr;
            if ((ntohl(a.s_addr) >> 24) == 127) local = 1;
            for (struct ifaddrs *f = ifs; f && !local; f = f->ifa_next)
              if (f->ifa_addr && f->ifa_addr->sa_family == AF_INET &&
                  ((struct sockaddr_in *)f->ifa_addr)->sin_addr.s_addr == a.s_addr) local = 1;
          } else if (ai->ai_family == AF_INET6) {
            struct in6_addr a = ((struct sockaddr_in6 *)ai->ai_addr)->sin6_addr;
            if (IN6_IS_ADDR_LOOPBACK(&a)) local = 1;
            for (struct ifaddrs *f = ifs; f && !local; f = f->ifa_next)
              if (f->ifa_addr && f->ifa_addr->sa_family == AF_INET6 &&
                  memcmp(&((struct sockaddr_in6 *)f->ifa_addr)->sin6_addr, &a, sizeof a) == 0) local = 1;
          }
        }
        if (ifs) freeifaddrs(ifs);
        freeaddrinfo(res);
        return local;
      }

      /* A connected TCP socket to host:port (any address family getaddrinfo
         answers), or -1 unknown host, -2 refused/unreachable, -3 timeout. */
      intptr_t rusp_dbn_tcp(const char *host, intptr_t port, intptr_t timeout_ms) {
        struct addrinfo hints, *res = NULL, *ai;
        char ps[16];
        memset(&hints, 0, sizeof hints);
        hints.ai_family = AF_UNSPEC; hints.ai_socktype = SOCK_STREAM;
        snprintf(ps, sizeof ps, "%" PRIdPTR, port);
        if (getaddrinfo(host, ps, &hints, &res) != 0 || !res) return -1;
        intptr_t rc = -2;
        for (ai = res; ai; ai = ai->ai_next) {
          int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
          if (fd < 0) continue;
          rusp_dbn_opts(fd);
          int one = 1;
          setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
          setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
          int c = connect(fd, ai->ai_addr, ai->ai_addrlen);
          if (c < 0 && errno == EINPROGRESS) {
            int w = rusp_dbn_wait(fd, POLLOUT, timeout_ms);
            if (w <= 0) { close(fd); rc = w == 0 ? -3 : -2; continue; }
            int err = 0; socklen_t el = sizeof err;
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el);
            c = err == 0 ? 0 : -1;
          }
          if (c == 0) { freeaddrinfo(res); return fd; }
          close(fd);
        }
        freeaddrinfo(res);
        return rc;
      }

      /* A connected Unix-domain stream socket, or -2. */
      intptr_t rusp_dbn_unix(const char *path, intptr_t timeout_ms) {
        struct sockaddr_un a;
        if (strlen(path) >= sizeof a.sun_path) return -1;
        memset(&a, 0, sizeof a);
        a.sun_family = AF_UNIX;
        strcpy(a.sun_path, path);
        int fd = socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) return -2;
        rusp_dbn_opts(fd);
        int c = connect(fd, (struct sockaddr *)&a, sizeof a);
        if (c < 0 && (errno == EINPROGRESS || errno == EAGAIN)) {
          if (rusp_dbn_wait(fd, POLLOUT, timeout_ms) <= 0) { close(fd); return -3; }
          int err = 0; socklen_t el = sizeof err;
          getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el);
          c = err == 0 ? 0 : -1;
        }
        if (c != 0) { close(fd); return -2; }
        return fd;
      }

      /* > 0 bytes read, 0 peer closed, -1 timed out, -2 error. */
      intptr_t rusp_dbn_read(intptr_t fd, void *buf, intptr_t cap, intptr_t timeout_ms) {
        for (;;) {
          ssize_t r = read((int)fd, buf, (size_t)cap);
          if (r >= 0) return (intptr_t)r;
          if (errno == EINTR) continue;
          if (errno != EAGAIN && errno != EWOULDBLOCK) return -2;
          int w = rusp_dbn_wait((int)fd, POLLIN, timeout_ms);
          if (w == 0) return -1;
          if (w < 0) return -2;
        }
      }

      /* Writes all of s[off, off + len): len, or -1 timed out, -2 error. */
      intptr_t rusp_dbn_write(intptr_t fd, const char *s, intptr_t off, intptr_t len, intptr_t timeout_ms) {
        intptr_t done = 0;
        while (done < len) {
      #ifdef MSG_NOSIGNAL
          ssize_t w = send((int)fd, s + off + done, (size_t)(len - done), MSG_NOSIGNAL);
      #else
          ssize_t w = write((int)fd, s + off + done, (size_t)(len - done));
      #endif
          if (w >= 0) { done += w; continue; }
          if (errno == EINTR) continue;
          if (errno != EAGAIN && errno != EWOULDBLOCK) return -2;
          int r = rusp_dbn_wait((int)fd, POLLOUT, timeout_ms);
          if (r == 0) return -1;
          if (r < 0) return -2;
        }
        return len;
      }

      /* Is the idle connection still open? 0 when the peer has closed it
         (or sent something unasked, which an idle protocol connection
         never should: a server's goodbye), 1 otherwise. */
      intptr_t rusp_dbn_alive(intptr_t fd) {
        struct pollfd p; p.fd = (int)fd; p.events = POLLIN; p.revents = 0;
        int r = poll(&p, 1, 0);
        if (r <= 0) return 1;
        if (p.revents & (POLLHUP | POLLERR | POLLNVAL)) return 0;
        return 0;
      }

      /* A read into this file's own buffer, the bytes answered as a binary
         String (:binstr): no Ruby buffer crosses into C, so the same call
         works compiled and under an interpreter (Fluxpinel). One buffer per
         process: database calls never overlap (one per worker, under
         Rusp.synchronize with several loops). */
      static char rusp_dbn_buf[65536];
      static intptr_t rusp_dbn_res;
      const char *rusp_dbn_read_bin(intptr_t fd, intptr_t cap, intptr_t timeout_ms) {
        if (cap > (intptr_t)sizeof rusp_dbn_buf) cap = (intptr_t)sizeof rusp_dbn_buf;
        rusp_dbn_res = rusp_dbn_read(fd, rusp_dbn_buf, cap, timeout_ms);
        sp_ffi_bin_len = rusp_dbn_res > 0 ? (int)rusp_dbn_res : 0;
        return rusp_dbn_buf;
      }
      /* The same, waiting for input first: right after a query was sent
         its answer cannot be there yet, and the read that would find
         nothing is a wasted system call. */
      const char *rusp_dbn_read_bin_wait(intptr_t fd, intptr_t cap, intptr_t timeout_ms) {
        int w = rusp_dbn_wait((int)fd, POLLIN, timeout_ms);
        if (w <= 0) {
          rusp_dbn_res = w == 0 ? -1 : -2;
          sp_ffi_bin_len = 0;
          return rusp_dbn_buf;
        }
        return rusp_dbn_read_bin(fd, cap, timeout_ms);
      }
      /* What the last rusp_dbn_read_bin returned (bytes, 0, -1, -2). */
      intptr_t rusp_dbn_read_res(void) { return rusp_dbn_res; }

      intptr_t rusp_dbn_close(intptr_t fd) { return close((int)fd); }

      /* Integers as wire bytes (one String each, :binstr): big-endian
         (PostgreSQL) when big, else little-endian (MySQL); n bytes. */
      static char rusp_dbn_int_buf[8];
      const char *rusp_dbn_int_bytes(intptr_t v, intptr_t n, intptr_t big) {
        uintptr_t u = (uintptr_t)v;
        if (n < 1) n = 1;
        if (n > 8) n = 8;
        for (intptr_t i = 0; i < n; i++) {
          unsigned char c = (unsigned char)((u >> (8 * i)) & 255);
          rusp_dbn_int_buf[big ? n - 1 - i : i] = (char)c;
        }
        sp_ffi_bin_len = (int)n;
        return rusp_dbn_int_buf;
      }
    C

    ffi_func :rusp_dbn_tcp, [:str, :long, :long], :long, blocking: true
    ffi_func :rusp_dbn_unix, [:str, :long], :long, blocking: true
    ffi_func :rusp_dbn_read_bin, [:long, :long, :long], :binstr, blocking: true
    ffi_func :rusp_dbn_read_bin_wait, [:long, :long, :long], :binstr, blocking: true
    ffi_func :rusp_dbn_read_res, [], :long
    ffi_func :rusp_dbn_write, [:long, :str, :long, :long, :long], :long, blocking: true
    ffi_func :rusp_dbn_alive, [:long], :long
    ffi_func :rusp_dbn_close, [:long], :long
    ffi_func :rusp_dbn_host_local, [:str], :long, blocking: true
    ffi_func :rusp_dbn_int_bytes, [:long, :long, :long], :binstr
  end

  # A blocking, buffered client socket: the transport both adapters share.
  # Input is kept in one binary String (@in) with a read position; the
  # protocol parsers take whole messages out of it.
  class DBSocket
    READ_SIZE = 65536

    attr_reader :fd

    # @rbs @in: String

    #: (Integer, Integer) -> void
    def initialize(fd, timeout_ms)
      @fd = fd
      @timeout = timeout_ms
      @in = "".b
      @pos = 0
      @sent = false # a request went out and nothing has come back since
    end

    # host "/path/to/dir-or-socket" (or a path ending in .sock / starting
    # with /) connects over a Unix socket, anything else over TCP.
    #: (String, Integer, String, Integer) -> Rusp::DBSocket
    def self.open_to(host, port, unix_path, timeout_ms)
      fd = 0
      where = ""
      if !unix_path.empty?
        where = unix_path
        fd = DBNet.rusp_dbn_unix(unix_path, timeout_ms)
      else
        where = host + ":" + port.to_s
        fd = DBNet.rusp_dbn_tcp(host, port, timeout_ms)
      end
      if fd < 0
        why = case fd
              when -1 then "unknown host"
              when -3 then "timed out"
              else "connection refused"
              end
        raise ConnectionNotEstablished, "could not connect to the database at #{where}: #{why}"
      end
      DBSocket.new(fd, timeout_ms)
    end

    def timeout_ms=(ms)
      @timeout = ms
    end

    #: () -> bool
    def open?
      @fd >= 0
    end

    # Encrypted (Rusp::TLSDBSocket, rusp/db_tls)?
    #: () -> bool
    def tls?
      false
    end

    # The server has not hung up (checked before reusing an idle connection).
    #: () -> bool
    def alive?
      @fd >= 0 && @pos >= @in.bytesize && DBNet.rusp_dbn_alive(@fd) == 1
    end

    #: () -> void
    def shut
      DBNet.rusp_dbn_close(@fd) if @fd >= 0
      @fd = -1
      @in = "".b
      @pos = 0
      nil
    end

    #: (String) -> void
    def send_bytes(s)
      raise ConnectionNotEstablished, "the database connection is closed" if @fd < 0
      n = s.bytesize
      w = DBNet.rusp_dbn_write(@fd, s, 0, n, @timeout)
      @sent = true
      if w != n
        shut
        raise ConnectionNotEstablished, (w == -1 ? "timed out writing to the database" : "lost the connection to the database (write failed)")
      end
      nil
    end

    # Bytes buffered and not yet consumed.
    #: () -> Integer
    def available
      @in.bytesize - @pos
    end

    # Reads until at least n bytes are buffered.
    #: (Integer) -> void
    def fill_to(n)
      while @in.bytesize - @pos < n
        raise ConnectionNotEstablished, "the database connection is closed" if @fd < 0
        chunk = @sent ? DBNet.rusp_dbn_read_bin_wait(@fd, READ_SIZE, @timeout) : DBNet.rusp_dbn_read_bin(@fd, READ_SIZE, @timeout)
        @sent = false
        r = DBNet.rusp_dbn_read_res
        if r <= 0
          shut
          msg = r == -1 ? "timed out waiting for the database" : "lost the connection to the database"
          raise ConnectionNotEstablished, msg
        end
        append(chunk)
      end
      nil
    end

    # One read without waiting (the event loop said the socket is
    # readable): true when bytes came, false when there were none yet.
    #: () -> bool
    def fill_nb
      raise ConnectionNotEstablished, "the database connection is closed" if @fd < 0
      chunk = DBNet.rusp_dbn_read_bin(@fd, READ_SIZE, 0)
      r = DBNet.rusp_dbn_read_res
      return false if r == -1
      if r <= 0
        shut
        raise ConnectionNotEstablished, "lost the connection to the database"
      end
      @sent = false
      append(chunk)
      true
    end

    #: (String) -> void
    def append(chunk)
      if @pos >= @in.bytesize
        @in = chunk.force_encoding(Encoding::BINARY) # (a fresh String: no copy)
        @pos = 0
      else
        if @pos > 65536
          @in = @in.byteslice(@pos, @in.bytesize - @pos).to_s.b
          @pos = 0
        end
        @in << chunk
      end
      nil
    end

    # The buffer and the read position, for parsers that read in place
    # (call fill_to first).
    #: () -> String
    def inbuf
      @in
    end

    #: () -> Integer
    def rpos
      @pos
    end

    #: (Integer) -> void
    def skip_bytes(n)
      @pos += n
      nil
    end

    #: (Integer) -> String
    def take_bytes(n)
      fill_to(n)
      s = @in.byteslice(@pos, n).to_s
      @pos += n
      s
    end

    #: () -> Integer
    def read_u8
      fill_to(1)
      b = @in.getbyte(@pos).to_i
      @pos += 1
      b
    end
  end

  # Little helpers over binary Strings (both protocols).
  module Wire
    # A decimal integer written in s at i (n bytes: an optional "-", then
    # digits), or nil when it is not one or might not fit 64 bits.
    #: (String, Integer, Integer) -> Integer?
    def self.dec_at(s, i, n)
      return nil if n <= 0 || n > 18
      neg = s.getbyte(i).to_i == 45
      k = neg ? 1 : 0
      return nil if k >= n
      v = 0
      while k < n
        c = s.getbyte(i + k).to_i
        return nil if c < 48 || c > 57
        v = v * 10 + (c - 48)
        k += 1
      end
      neg ? -v : v
    end

    #: (String, Integer) -> Integer
    def self.u32be(s, i)
      (s.getbyte(i).to_i << 24) | (s.getbyte(i + 1).to_i << 16) | (s.getbyte(i + 2).to_i << 8) | s.getbyte(i + 3).to_i
    end

    #: (String, Integer) -> Integer
    def self.i32be(s, i)
      v = Wire.u32be(s, i)
      v >= 0x80000000 ? v - 0x100000000 : v
    end

    #: (String, Integer) -> Integer
    def self.u16be(s, i)
      (s.getbyte(i).to_i << 8) | s.getbyte(i + 1).to_i
    end

    #: (String, Integer) -> Integer
    def self.u16le(s, i)
      s.getbyte(i).to_i | (s.getbyte(i + 1).to_i << 8)
    end

    #: (String, Integer) -> Integer
    def self.u24le(s, i)
      s.getbyte(i).to_i | (s.getbyte(i + 1).to_i << 8) | (s.getbyte(i + 2).to_i << 16)
    end

    #: (String, Integer) -> Integer
    def self.u32le(s, i)
      s.getbyte(i).to_i | (s.getbyte(i + 1).to_i << 8) | (s.getbyte(i + 2).to_i << 16) | (s.getbyte(i + 3).to_i << 24)
    end

    # A signed 64-bit little-endian integer.
    #: (String, Integer) -> Integer
    def self.i64le(s, i)
      lo = Wire.u32le(s, i)
      hi = Wire.u32le(s, i + 4)
      hi -= 0x100000000 if hi >= 0x80000000
      hi * 0x100000000 + lo
    end

    #: (Integer) -> String
    def self.be32(v)
      x = v & 0xffffffff
      out = "".b
      out << ((x >> 24) & 255).chr << ((x >> 16) & 255).chr << ((x >> 8) & 255).chr << (x & 255).chr
      out
    end

    #: (Integer) -> String
    def self.be16(v)
      out = "".b
      out << ((v >> 8) & 255).chr << (v & 255).chr
      out
    end

    # (in C: one String, where the byte loop below made one per byte)
    #: (Integer, Integer) -> String
    def self.le(v, n)
      return DBNet.rusp_dbn_int_bytes(v, n, 0) if n <= 8 && v >= -0x8000000000000000 && v <= 0x7fffffffffffffff
      out = "".b
      x = v
      i = 0
      while i < n
        out << (x & 255).chr
        x >>= 8
        i += 1
      end
      out
    end

    # The C string at s[i..] (up to the NUL).
    #: (String, Integer) -> String
    def self.cstr(s, i)
      e = s.index("\0".b, i)
      e = s.bytesize if e.nil?
      s.byteslice(i, e - i).to_s
    end

    #: (String) -> String
    def self.utf8(s)
      # (a field read past the end of a short message is nil.to_s, the
      # frozen "": a hostile server's message raised FrozenError here)
      (s.frozen? ? s.dup : s).force_encoding(Encoding::UTF_8)
    end

    #: (String, String) -> String
    def self.xor(a, b)
      out = "".b
      i = 0
      n = a.bytesize
      m = b.bytesize
      while i < n
        out << (a.getbyte(i).to_i ^ b.getbyte(i % m).to_i).chr
        i += 1
      end
      out
    end

    #: (String) -> String
    def self.hex(s)
      s.unpack1("H*").to_s
    end
  end

  # TLS to the database (sslmode): rusp/db_tls replaces this in builds
  # that carry it.
  #: (Rusp::DBSocket, String, String, String, Integer) -> Rusp::DBSocket
  def self.db_tls_start(sock, host, mode, rootcert, timeout_ms)
    sock.shut
    raise ConnectionNotEstablished, "sslmode=#{mode}: this build has no TLS client for the database"
  end

  #: (Rusp::DBSocket, String, Integer, String, Integer, String) -> Rusp::DBSocket
  def self.db_tls_wrap(sock, host, verify, rootcert, timeout_ms, alpn)
    sock.shut
    raise ConnectionNotEstablished, "this build has no TLS client for the database"
  end

  #: (String, String) -> Integer
  def self.db_tls_verify(mode, rootcert)
    raise ConnectionNotEstablished, "ssl_mode=#{mode}: this build has no TLS client for the database"
  end
end
