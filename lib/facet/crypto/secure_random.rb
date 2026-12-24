# Facet::SecureRandom -- random bytes from the OS (arc4random_buf on macOS
# and the BSDs, getrandom(2) on Linux; both are the kernel's CSPRNG and
# never block once the system has booted), with the securerandom gem's
# helpers on top:
#
#   SecureRandom.random_bytes(16)     # 16 binary bytes
#   SecureRandom.hex(12)              # 24 hex characters
#   SecureRandom.urlsafe_base64(32)   # URL-safe Base64 of 32 bytes, no padding
#   SecureRandom.base64(16)
#   SecureRandom.uuid                 # RFC 9562 version 4
#   SecureRandom.alphanumeric(20)
#   SecureRandom.random_number(100)   # 0...100, uniform
require_relative "base64"

module Facet
  module SecureRandom
    ffi_source <<~C
      #include <stdint.h>
      #include <stddef.h>
      #include <errno.h>
      #if defined(__APPLE__) || defined(__FreeBSD__) || defined(__OpenBSD__) || defined(__NetBSD__)
      #include <stdlib.h>
      #define FACET_ARC4RANDOM 1
      #else
      #include <sys/random.h>
      #endif

      /* Fills buf with n random bytes; 0, or -1 if the OS refused. */
      long facet_random_fill(void *buf, long n) {
      #ifdef FACET_ARC4RANDOM
        arc4random_buf(buf, (size_t)n);
        return 0;
      #else
        uint8_t *p = (uint8_t *)buf;
        size_t left = (size_t)n;
        while (left > 0) {
          ssize_t r = getrandom(p, left, 0);
          if (r < 0) { if (errno == EINTR) continue; return -1; }
          p += r; left -= (size_t)r;
        }
        return 0;
      #endif
      }

      /* n random bytes as a binary String (:binstr; nothing is passed to C
         to fill, so it works compiled and under an interpreter). */
      #include <stdlib.h>
      static _Thread_local char *facet_rand_buf; /* per thread: threaded workers */
      static _Thread_local long facet_rand_cap, facet_rand_res;
      const char *facet_random_bin(long n) {
        if (n > facet_rand_cap) {
          free(facet_rand_buf);
          facet_rand_buf = malloc((size_t)n);
          facet_rand_cap = facet_rand_buf ? n : 0;
        }
        facet_rand_res = facet_rand_buf ? facet_random_fill(facet_rand_buf, n) : -1;
        sp_ffi_bin_len = facet_rand_res == 0 ? (int)n : 0;
        return facet_rand_buf ? facet_rand_buf : "";
      }
      long facet_random_res(void) { return facet_rand_res; }
    C

    ffi_func :facet_random_bin, [:long], :binstr
    ffi_func :facet_random_res, [], :long

    ALNUM = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"

    #: (?Integer) -> String
    def self.random_bytes(n = 16)
      return "".b if n <= 0
      out = SecureRandom.facet_random_bin(n)
      raise RuntimeError, "the OS random source failed" if SecureRandom.facet_random_res != 0 || out.bytesize != n
      out.b
    end

    #: (?Integer) -> String
    def self.hex(n = 16)
      SecureRandom.random_bytes(n).unpack1("H*").to_s
    end

    #: (?Integer, ?bool) -> String
    def self.urlsafe_base64(n = 16, padding = false)
      Base64.urlsafe_encode64(SecureRandom.random_bytes(n), padding: padding)
    end

    #: (?Integer) -> String
    def self.base64(n = 16)
      Base64.strict_encode64(SecureRandom.random_bytes(n))
    end

    # A version 4 UUID: 122 random bits.
    #: () -> String
    def self.uuid
      b = SecureRandom.random_bytes(16)
      h = b.unpack1("H*").to_s
      v = (b.getbyte(8).to_i & 0x3f) | 0x80
      h[0, 8].to_s + "-" + h[8, 4].to_s + "-4" + h[13, 3].to_s + "-" + v.to_s(16) + h[18, 2].to_s + "-" + h[20, 12].to_s
    end

    # A uniform Integer in 0...n (n > 0), by rejection sampling.
    #: (Integer) -> Integer
    def self.random_int(n)
      raise ArgumentError, "invalid argument - #{n}" if n <= 0
      return 0 if n == 1
      bits = (n - 1).bit_length
      bytes = (bits + 7) / 8
      mask = (1 << bits) - 1
      while true
        b = SecureRandom.random_bytes(bytes)
        v = 0
        k = 0
        while k < 8
          break if k >= bytes
          v = (v << 8) | b.getbyte(k).to_i
          k += 1
        end
        v &= mask
        return v if v < n
      end
    end

    # random_number(n): an Integer in 0...n; random_number (or 0): a
    # Float in [0, 1).
    #: (?Integer) -> untyped
    def self.random_number(n = 0)
      return SecureRandom.random_int(n) if n > 0
      SecureRandom.random_int(1 << 53).to_f / (1 << 53).to_f
    end

    #: (?Integer) -> String
    def self.alphanumeric(n = 16)
      out = +""
      i = 0
      while i < n
        out << ALNUM.getbyte(SecureRandom.random_int(62)).to_i
        i += 1
      end
      out
    end
  end
end
