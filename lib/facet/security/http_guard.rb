# Facet::HttpGuard -- the strict syntax check of an HTTP/1.1 request head
# (RFC 9112 2.2, 3, 5), in one pass of C over its bytes.
#
# Facet::Parser reads only the fields it needs and leaves the rest raw
# for Request#headers, which splits lines on CRLF. Without this check a
# head could carry what another HTTP implementation in front of Facet (a
# proxy, a load balancer) reads differently -- the root of request
# smuggling and response splitting:
#   * a bare LF or bare CR (a proxy that ends lines at LF sees a field
#     Facet does not, e.g. a Transfer-Encoding hidden in another value);
#   * obs-fold (a field line starting with SP or HTAB continues the last);
#   * NUL and other control bytes (HTAB is allowed inside field values);
#   * a field line that is not `token ":" value` (no colon, whitespace or
#     separators in the name, an empty name);
#   * more than MAX_FIELDS field lines (each is a Hash entry later, and
#     Spinel's String hash is not seeded: see docs/security.md, hash
#     flooding).
# Any of these answers 400, as Puma, nginx and Node's llhttp do.
module Facet
  module HttpGuard
    ffi_source <<~C
      #include <stdint.h>
      #include <string.h>

      /* RFC 9110 5.6.2 tchar: the bytes a field name may hold. */
      static const unsigned char facet_tchar[256] = {
        ['!'] = 1, ['#'] = 1, ['$'] = 1, ['%'] = 1, ['&'] = 1, ['\\''] = 1, ['*'] = 1, ['+'] = 1,
        ['-'] = 1, ['.'] = 1, ['^'] = 1, ['_'] = 1, ['`'] = 1, ['|'] = 1, ['~'] = 1,
        ['0'] = 1, ['1'] = 1, ['2'] = 1, ['3'] = 1, ['4'] = 1, ['5'] = 1, ['6'] = 1, ['7'] = 1, ['8'] = 1, ['9'] = 1,
        ['A'] = 1, ['B'] = 1, ['C'] = 1, ['D'] = 1, ['E'] = 1, ['F'] = 1, ['G'] = 1, ['H'] = 1, ['I'] = 1,
        ['J'] = 1, ['K'] = 1, ['L'] = 1, ['M'] = 1, ['N'] = 1, ['O'] = 1, ['P'] = 1, ['Q'] = 1, ['R'] = 1,
        ['S'] = 1, ['T'] = 1, ['U'] = 1, ['V'] = 1, ['W'] = 1, ['X'] = 1, ['Y'] = 1, ['Z'] = 1,
        ['a'] = 1, ['b'] = 1, ['c'] = 1, ['d'] = 1, ['e'] = 1, ['f'] = 1, ['g'] = 1, ['h'] = 1, ['i'] = 1,
        ['j'] = 1, ['k'] = 1, ['l'] = 1, ['m'] = 1, ['n'] = 1, ['o'] = 1, ['p'] = 1, ['q'] = 1, ['r'] = 1,
        ['s'] = 1, ['t'] = 1, ['u'] = 1, ['v'] = 1, ['w'] = 1, ['x'] = 1, ['y'] = 1, ['z'] = 1,
      };

      /* The first byte at or after p (below end) that is a control byte
         (< 0x20) or DEL, or end. Eight bytes at a time: the lowest flagged
         byte of the classic "has less than" word test is exact. */
      static inline const unsigned char *facet_ctl(const unsigned char *p, const unsigned char *end) {
      #if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        while (p + 8 <= end) {
          uint64_t x; memcpy(&x, p, 8);
          uint64_t lo = (x - 0x2020202020202020ULL) & ~x & 0x8080808080808080ULL;
          uint64_t y = x ^ 0x7f7f7f7f7f7f7f7fULL;
          uint64_t del = (y - 0x0101010101010101ULL) & ~y & 0x8080808080808080ULL;
          uint64_t m = lo | del;
          if (m) return p + (__builtin_ctzll(m) >> 3);
          p += 8;
        }
      #endif
        while (p < end && *p >= 32 && *p != 127) p++;
        return p;
      }

      /* Is the head s[off, e + 2) well formed? e is the offset of the CRLF
         CRLF that ends it (Native.facet_head_end), so s[e .. e + 3] are in
         bounds and every read below stays below s + e + 2.
         1 yes, 0 malformed, -1 more than max_fields field lines. */
      long facet_head_valid(const char *s, long off, long e, long max_fields) {
        const unsigned char *p = (const unsigned char *)s + off;
        const unsigned char *end = (const unsigned char *)s + e + 2;
        /* the request line: no control bytes (SP separates its parts) */
        p = facet_ctl(p, end);
        if (p >= end || *p != 13 || p[1] != 10) return 0;
        p += 2;
        long fields = 0;
        while (p < end) {
          if (++fields > max_fields) return -1;
          const unsigned char *name = p;
          while (p < end && facet_tchar[*p]) p++;
          if (p == name || p >= end || *p != ':') return 0; /* obs-fold, bad name, no colon */
          p++;
          for (;;) {
            p = facet_ctl(p, end);
            if (p < end && *p == 9) { p++; continue; } /* HTAB is allowed in a value */
            break;
          }
          /* bare LF, NUL, other controls, DEL, or a bare CR */
          if (p >= end || *p != 13 || p[1] != 10) return 0;
          p += 2;
        }
        return 1;
      }

      /* Response fields (Response#write_to): a value may not hold CR, LF or
         NUL (it would end the line or the head: header injection, response
         splitting); a name is also non-empty with no colon or space. One
         pass over the bytes, instead of a String#index call per byte value. */
      long facet_resp_value_ok(const char *v, long n) {
        const unsigned char *p = (const unsigned char *)v;
        for (long i = 0; i < n; i++) {
          unsigned char c = p[i];
          if (c <= 13 && (c == 13 || c == 10 || c == 0)) return 0;
        }
        return 1;
      }
      long facet_resp_name_ok(const char *k, long n) {
        const unsigned char *p = (const unsigned char *)k;
        if (n <= 0) return 0;
        for (long i = 0; i < n; i++) {
          unsigned char c = p[i];
          if (c <= 58 && (c == 58 || c == 32 || c == 13 || c == 10 || c == 0)) return 0;
        }
        return 1;
      }
    C

    ffi_func :facet_head_valid, [:str, :long, :long, :long], :long
    ffi_func :facet_resp_value_ok, [:str, :long], :long
    ffi_func :facet_resp_name_ok, [:str, :long], :long

    # Field lines a request head may have (Apache's LimitRequestFields).
    MAX_FIELDS = (ENV["FACET_MAX_HEADER_FIELDS"] || "100").to_i
  end
end
