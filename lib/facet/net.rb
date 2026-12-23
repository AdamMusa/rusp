# Facet::Net -- outbound TCP for the HTTP client and the SMTP mailer,
# straight on the OS socket API (no socket package):
#
#   c = Facet::TCPClient.connect("example.com", 443, 10.0)  # getaddrinfo + non-blocking connect
#   c.write(bytes)                                         # all of it, or raises
#   c.read_some(16_384)                                    # bytes, or nil once the peer closed
#   c.close
#
# Every wait is a poll(2) against the client's deadline (`timeout` seconds
# from connect, reset with #deadline_in); a wait that runs out raises
# Facet::Net::TimeoutError, a failed call Facet::Net::Error. The C below is
# syscall glue only: resolving, connecting with a timeout, waiting.
module Facet
  module Net
    class Error < StandardError; end
    class TimeoutError < Error; end

    ffi_source <<~C
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <netinet/in.h>
      #include <netinet/tcp.h>
      #include <netdb.h>
      #include <poll.h>
      #include <fcntl.h>
      #include <errno.h>
      #include <stdio.h>
      #include <string.h>
      #include <time.h>
      #include <unistd.h>

      /* Waits until fd is readable (events 1), writable (2) or either (3).
         1 ready, 0 timed out, -1 error. */
      long facet_net_wait(long fd, long events, long timeout_ms) {
        struct pollfd p; p.fd = (int)fd; p.events = 0; p.revents = 0;
        if (events & 1) p.events |= POLLIN;
        if (events & 2) p.events |= POLLOUT;
        for (;;) {
          int r = poll(&p, 1, timeout_ms < 0 ? -1 : (int)timeout_ms);
          if (r < 0 && errno == EINTR) continue;
          if (r < 0) return -1;
          return r > 0 ? 1 : 0;
        }
      }

      static long facet_net_errno_v = 0;

      /* A connected, non-blocking TCP socket to host:port, trying each
         address getaddrinfo answers until one connects within timeout_ms
         (each). Negative: -1 the name did not resolve, -2 no address
         connected, -3 timed out; facet_net_errno says why. */
      long facet_tcp_connect(const char *host, long port, long timeout_ms) {
        struct addrinfo hints, *res = NULL, *ai;
        char ps[16];
        memset(&hints, 0, sizeof hints);
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_STREAM;
        hints.ai_flags = AI_ADDRCONFIG;
        snprintf(ps, sizeof ps, "%ld", port);
        int g = getaddrinfo(host, ps, &hints, &res);
        if (g != 0) { facet_net_errno_v = g; return -1; }
        long result = -2;
        facet_net_errno_v = ECONNREFUSED;
        for (ai = res; ai; ai = ai->ai_next) {
          int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
          if (fd < 0) { facet_net_errno_v = errno; continue; }
          fcntl(fd, F_SETFD, FD_CLOEXEC);
          fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK);
          int one = 1;
      #ifdef SO_NOSIGPIPE
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
      #endif
          setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
          int c = connect(fd, ai->ai_addr, ai->ai_addrlen);
          if (c < 0 && errno == EINPROGRESS) {
            long w = facet_net_wait(fd, 2, timeout_ms);
            if (w == 0) { close(fd); facet_net_errno_v = ETIMEDOUT; result = -3; continue; }
            int err = 0; socklen_t el = sizeof err;
            if (w < 0 || getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &el) < 0) err = errno;
            if (err != 0) { close(fd); facet_net_errno_v = err; continue; }
            c = 0;
          }
          if (c < 0) { facet_net_errno_v = errno; close(fd); continue; }
          freeaddrinfo(res);
          return fd;
        }
        freeaddrinfo(res);
        return result;
      }

      long facet_net_errno(void) { return facet_net_errno_v; }

      /* The message for the last failure: kind 1 a resolver code, else errno. */
      const char *facet_net_strerror(long kind, long code) {
        return kind == 1 ? gai_strerror((int)code) : strerror((int)code);
      }

      /* bytes read (0: the peer closed), -1 try again, -2 error */
      long facet_net_read(long fd, void *buf, long cap) {
        ssize_t r = read((int)fd, buf, (size_t)cap);
        if (r >= 0) return (long)r;
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return -1;
        facet_net_errno_v = errno;
        return -2;
      }

      /* bytes written from offset off, -1 try again, -2 error */
      long facet_net_write(long fd, const char *s, long off, long len) {
      #ifdef MSG_NOSIGNAL
        ssize_t w = send((int)fd, s + off, (size_t)len, MSG_NOSIGNAL);
      #else
        ssize_t w = write((int)fd, s + off, (size_t)len);
      #endif
        if (w >= 0) return (long)w;
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) return -1;
        facet_net_errno_v = errno;
        return -2;
      }

      /* A read whose bytes come back as a binary String (:binstr), so no
         buffer crosses the FFI (compiled or interpreted alike);
         facet_net_read_res says what read returned. */
      static char facet_net_rd[16384];
      static long facet_net_rd_res;
      const char *facet_net_read_bin(long fd, long cap) {
        if (cap > (long)sizeof facet_net_rd) cap = (long)sizeof facet_net_rd;
        facet_net_rd_res = facet_net_read(fd, facet_net_rd, cap);
        sp_ffi_bin_len = facet_net_rd_res > 0 ? (int)facet_net_rd_res : 0;
        return facet_net_rd;
      }
      long facet_net_read_res(void) { return facet_net_rd_res; }

      long facet_net_close(long fd) { return close((int)fd); }

      long facet_net_now_ms(void) {
        struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
        return (long)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }
    C

    ffi_func :facet_net_wait, [:long, :long, :long], :long, blocking: true
    ffi_func :facet_tcp_connect, [:str, :long, :long], :long, blocking: true
    ffi_func :facet_net_errno, [], :long
    ffi_func :facet_net_strerror, [:long, :long], :str
    ffi_func :facet_net_read_bin, [:long, :long], :binstr
    ffi_func :facet_net_read_res, [], :long
    ffi_func :facet_net_write, [:long, :str, :long, :long], :long
    ffi_func :facet_net_close, [:long], :long
    ffi_func :facet_net_now_ms, [], :long

    #: () -> Integer
    def self.now_ms
      Net.facet_net_now_ms
    end
  end

  # A blocking-style TCP client over a non-blocking socket: every wait is
  # bounded by the deadline.
  class TCPClient
    attr_reader :fd #: Integer

    # @rbs @deadline: Integer
    # @rbs @timeout_ms: Integer
    # @rbs @closed: bool

    #: (String, Integer, Float) -> Facet::TCPClient
    def self.connect(host, port, timeout)
      ms = (timeout * 1000).to_i
      ms = 1 if ms < 1
      fd = Net.facet_tcp_connect(host, port, ms)
      if fd < 0
        code = Net.facet_net_errno
        why = Net.facet_net_strerror(fd == -1 ? 1 : 0, code).to_s
        raise Net::TimeoutError, "connecting to #{host}:#{port} timed out" if fd == -3
        raise Net::Error, "cannot connect to #{host}:#{port}: #{why}"
      end
      TCPClient.new(fd, ms)
    end

    #: (Integer, Integer) -> void
    def initialize(fd, timeout_ms)
      @fd = fd
      @timeout_ms = timeout_ms
      @deadline = Net.now_ms + timeout_ms
      @closed = false
    end

    # Each wait from now on ends at most `seconds` from now.
    #: (Float) -> void
    def deadline_in(seconds)
      @deadline = Net.now_ms + (seconds * 1000).to_i
      nil
    end

    #: () -> Integer
    def deadline_ms
      @deadline
    end

    #: (Integer) -> void
    def wait_for(events)
      left = @deadline - Net.now_ms
      raise Net::TimeoutError, "timed out waiting for the peer" if left <= 0
      r = Net.facet_net_wait(@fd, events, left)
      raise Net::TimeoutError, "timed out waiting for the peer" if r == 0
      raise Net::Error, "poll failed" if r < 0
      nil
    end

    # Writes all of `data`.
    #: (String) -> void
    def write(data)
      off = 0
      n = data.bytesize
      while off < n
        w = Net.facet_net_write(@fd, data, off, n - off)
        if w >= 0
          off += w
        elsif w == -1
          wait_for(2)
        else
          raise Net::Error, "write failed: #{Net.facet_net_strerror(0, Net.facet_net_errno)}"
        end
      end
      nil
    end

    # Up to `max` bytes (binary), waiting for some; nil once the peer closed.
    #: (?Integer) -> String?
    def read_some(max = 16_384)
      max = 16_384 if max > 16_384
      while true
        data = Net.facet_net_read_bin(@fd, max)
        r = Net.facet_net_read_res
        return nil if r == 0
        return data.b if r > 0
        raise Net::Error, "read failed: #{Net.facet_net_strerror(0, Net.facet_net_errno)}" if r < -1
        wait_for(1)
      end
    end

    # Exactly n bytes, or nil if the peer closed first.
    #: (Integer) -> String?
    def read_exactly(n)
      out = "".b
      while out.bytesize < n
        chunk = read_some(n - out.bytesize)
        return nil if chunk.nil?
        out << chunk
      end
      out
    end

    #: () -> bool
    def closed?
      @closed
    end

    #: () -> void
    def close
      return nil if @closed
      @closed = true
      Net.facet_net_close(@fd)
      nil
    end
  end
end
