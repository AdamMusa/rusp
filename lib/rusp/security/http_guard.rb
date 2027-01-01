# Rusp::HttpGuard -- the strict syntax check of an HTTP/1.1 request head
# (RFC 9112 2.2, 3, 5), in one pass of C over its bytes.
#
# Rusp::Parser reads only the fields it needs and leaves the rest raw
# for Request#headers, which splits lines on CRLF. Without this check a
# head could carry what another HTTP implementation in front of Rusp (a
# proxy, a load balancer) reads differently -- the root of request
# smuggling and response splitting:
#   * a bare LF or bare CR (a proxy that ends lines at LF sees a field
#     Rusp does not, e.g. a Transfer-Encoding hidden in another value);
#   * obs-fold (a field line starting with SP or HTAB continues the last);
#   * NUL and other control bytes (HTAB is allowed inside field values);
#   * a field line that is not `token ":" value` (no colon, whitespace or
#     separators in the name, an empty name);
#   * more than MAX_FIELDS field lines (each is a Hash entry later, and
#     Spinel's String hash is not seeded: see docs/security.md, hash
#     flooding);
#   * a second Host field (RFC 9112 3.2): a proxy routes by the first,
#     Request#host read the last, so absolute URLs the app built from it
#     (a password-reset link) could name a host the client chose.
# Any of these answers 400.
module Rusp
  module HttpGuard
    ffi_source <<-C
      #include <stdint.h>
      #include <string.h>

      /* RFC 9110 5.6.2 tchar: the bytes a field name may hold. */
      static const unsigned char rusp_tchar[256] = {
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
      static inline const unsigned char *rusp_ctl(const unsigned char *p, const unsigned char *end) {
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

      /* Is the field name p[0, n) "host", in any case? */
      static inline int rusp_is_host(const unsigned char *p, intptr_t n) {
        return n == 4 && (p[0] | 32) == 'h' && (p[1] | 32) == 'o' && (p[2] | 32) == 's' && (p[3] | 32) == 't';
      }

      /* Is the head s[off, e + 2) well formed? e is the offset of the CRLF
         CRLF that ends it (Native.rusp_head_end), so s[e .. e + 3] are in
         bounds and every read below stays below s + e + 2.
         1 yes, 0 malformed, -1 more than max_fields field lines. */
      intptr_t rusp_head_valid(const char *s, intptr_t off, intptr_t e, intptr_t max_fields) {
        const unsigned char *p = (const unsigned char *)s + off;
        const unsigned char *end = (const unsigned char *)s + e + 2;
        /* the request line: no control bytes (SP separates its parts) */
        p = rusp_ctl(p, end);
        if (p >= end || *p != 13 || p[1] != 10) return 0;
        p += 2;
        intptr_t fields = 0, hosts = 0;
        while (p < end) {
          if (++fields > max_fields) return -1;
          const unsigned char *name = p;
          while (p < end && rusp_tchar[*p]) p++;
          if (p == name || p >= end || *p != ':') return 0; /* obs-fold, bad name, no colon */
          if (rusp_is_host(name, (intptr_t)(p - name)) && ++hosts > 1) return 0; /* a second Host */
          p++;
          for (;;) {
            p = rusp_ctl(p, end);
            if (p < end && *p == 9) { p++; continue; } /* HTAB is allowed in a value */
            break;
          }
          /* bare LF, NUL, other controls, DEL, or a bare CR */
          if (p >= end || *p != 13 || p[1] != 10) return 0;
          p += 2;
        }
        return 1;
      }

      /* The whole request-head pass of the parser, in one walk over its
         bytes: finds the CRLF CRLF that ends the head starting at off (as
         rusp_head_end did), checks it as rusp_head_valid does, and notes
         the request line's CRLF and spaces, whether a field line may be
         a framing field (as rusp_head_scan did) and how many Host fields
         there are (rusp_head_info answers them). A malformed line is refused as soon as it is complete, even
         before the head's end has arrived.
         Answers the offset of the ending CRLF CRLF, or -1 more bytes are
         needed, -2 malformed (400), -3 more than max_fields lines (431). */
      static _Thread_local intptr_t rusp_hp_info = -1; /* per event loop: RUSP_THREADS */
      intptr_t rusp_head_parse(const char *s, intptr_t off, intptr_t len, intptr_t max_fields) {
        const unsigned char *b = (const unsigned char *)s + off;
        const unsigned char *end = (const unsigned char *)s + len;
        /* the request line: no control bytes (SP separates its parts) */
        const unsigned char *p = rusp_ctl(b, end);
        if (p + 1 >= end) return -1;
        if (*p != 13 || p[1] != 10) return 0 - 2;
        intptr_t none = 0xFFFFF, le = (intptr_t)(p - b), sp1 = none, sp2 = none;
        const unsigned char *a = memchr(b, ' ', (size_t)le);
        if (a) {
          sp1 = (intptr_t)(a - b);
          const unsigned char *c = memchr(a + 1, ' ', (size_t)(p - a - 1));
          if (c) sp2 = (intptr_t)(c - b);
        }
        p += 2;
        intptr_t fields = 0, framing = 0, hosts = 0;
        for (;;) {
          if (p + 1 >= end) return -1;
          if (*p == 13) {
            if (p[1] != 10) return 0 - 2;
            intptr_t e = (intptr_t)(p - 2 - (const unsigned char *)s);
            intptr_t hb = hosts == 1 ? 1 : hosts > 1 ? 2 : 0;
            rusp_hp_info = e - off >= 0xFFFFF ? -1 : (le | (sp1 << 20) | (sp2 << 40) | (framing << 60) | (hb << 61));
            return e;
          }
          if (++fields > max_fields) return 0 - 3;
          unsigned char c0 = *p;
          if (c0 == 'C' || c0 == 'c' || c0 == 'T' || c0 == 't') framing = 1;
          const unsigned char *name = p;
          while (p < end && rusp_tchar[*p]) p++;
          if (p >= end) return -1;
          if (p == name || *p != ':') return 0 - 2; /* obs-fold, bad name, no colon */
          if (rusp_is_host(name, (intptr_t)(p - name)) && ++hosts > 1) return 0 - 2; /* a second Host */
          p++;
          for (;;) {
            p = rusp_ctl(p, end);
            if (p < end && *p == 9) { p++; continue; } /* HTAB is allowed in a value */
            break;
          }
          if (p >= end) return -1;
          /* bare LF, NUL, other controls, DEL, or a bare CR */
          if (*p != 13) return 0 - 2;
          if (p + 1 >= end) return -1;
          if (p[1] != 10) return 0 - 2;
          p += 2;
        }
      }
      /* The last head rusp_head_parse took (relative to its off): bits 0-19
         the request line's CRLF, 20-39 its first space, 40-59 the next one
         (0xFFFFF: none), bit 60 a field line starting with C, c, T or t,
         bits 61-62 the Host fields (0 none, 1 one, 2 more than one);
         -1 when the head is too large to encode. */
      intptr_t rusp_head_info(void) { return rusp_hp_info; }

      /* Response fields (Response#write_to): a value may not hold CR, LF or
         NUL (it would end the line or the head: header injection, response
         splitting); a name is also non-empty with no colon or space. One
         pass over the bytes, instead of a String#index call per byte value. */
      intptr_t rusp_resp_value_ok(const char *v, intptr_t n) {
        const unsigned char *p = (const unsigned char *)v;
        for (intptr_t i = 0; i < n; i++) {
          unsigned char c = p[i];
          if (c <= 13 && (c == 13 || c == 10 || c == 0)) return 0;
        }
        return 1;
      }
      intptr_t rusp_resp_name_ok(const char *k, intptr_t n) {
        const unsigned char *p = (const unsigned char *)k;
        if (n <= 0) return 0;
        for (intptr_t i = 0; i < n; i++) {
          unsigned char c = p[i];
          if (c <= 58 && (c == 58 || c == 32 || c == 13 || c == 10 || c == 0)) return 0;
        }
        return 1;
      }
    C

    ffi_func :rusp_head_valid, [:str, :long, :long, :long], :long
    ffi_func :rusp_head_parse, [:str, :long, :long, :long], :long
    ffi_func :rusp_head_info, [], :long
    ffi_func :rusp_resp_value_ok, [:str, :long], :long
    ffi_func :rusp_resp_name_ok, [:str, :long], :long

    # Field lines a request head may have (Apache's LimitRequestFields).
    MAX_FIELDS = (ENV["RUSP_MAX_HEADER_FIELDS"] || "100").to_i
  end
end
