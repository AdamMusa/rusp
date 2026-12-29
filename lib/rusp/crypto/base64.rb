# Rusp::Base64 -- RFC 4648 Base64 (C via ffi_source, no package): the standard and
# the URL-safe alphabets, with or without padding, strict and lenient
# decoding. The API is the base64 gem's, so framework code reads the same:
#
#   Base64.strict_encode64(bytes)                     # "AAEC..." (no newlines)
#   Base64.strict_decode64(text)                      # ArgumentError if malformed
#   Base64.urlsafe_encode64(bytes, padding: false)    # "-_" alphabet
#   Base64.urlsafe_decode64(text)                     # padding optional
#   Base64.decode64(text)                             # lenient: skips what is not Base64
#
# Encoding and decoding walk the bytes once, in C; the result is binary
# (ASCII-8BIT), as the Ruby version answered.
module Rusp
  module Base64
    STD = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

    # The byte loops are C (below): a session cookie, a CSRF token or a
    # signed URL is encoded or decoded on most requests. Each call writes
    # into a per-thread buffer that the :binstr return copies out, so the
    # same code runs compiled and under an interpreter.
    ffi_source <<-C
      #include <stdint.h>
      #include <stdlib.h>
      #include <string.h>

      static const char rusp_b64_std[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
      static const char rusp_b64_url[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
      /* byte -> 6-bit value, -1 outside the alphabet (url: '-' '_'; std: '+' '/') */
      #define FB64_ROW(x) x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x
      static const signed char rusp_b64_dec_std[256] = {
        FB64_ROW(-1), FB64_ROW(-1),
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,62,-1,-1,-1,63,
        52,53,54,55,56,57,58,59,60,61,-1,-1,-1,-1,-1,-1,
        -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9,10,11,12,13,14,
        15,16,17,18,19,20,21,22,23,24,25,-1,-1,-1,-1,-1,
        -1,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,
        41,42,43,44,45,46,47,48,49,50,51,-1,-1,-1,-1,-1,
        FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1),
        FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1)
      };
      static const signed char rusp_b64_dec_url[256] = {
        FB64_ROW(-1), FB64_ROW(-1),
        -1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,62,-1,-1,
        52,53,54,55,56,57,58,59,60,61,-1,-1,-1,-1,-1,-1,
        -1, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9,10,11,12,13,14,
        15,16,17,18,19,20,21,22,23,24,25,-1,-1,-1,-1,63,
        -1,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,
        41,42,43,44,45,46,47,48,49,50,51,-1,-1,-1,-1,-1,
        FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1),
        FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1), FB64_ROW(-1)
      };

      /* One growable output buffer per thread (threaded workers), given
         back when a large result is followed by a small one. */
      static _Thread_local char *rusp_b64_buf;
      static _Thread_local size_t rusp_b64_cap;
      static _Thread_local intptr_t rusp_b64_status;
      static char *rusp_b64_room(size_t n) {
        n += 1;
        if (rusp_b64_cap > (1u << 20) && n <= 4096) {
          free(rusp_b64_buf);
          rusp_b64_buf = NULL;
          rusp_b64_cap = 0;
        }
        if (n > rusp_b64_cap) {
          size_t c = rusp_b64_cap ? rusp_b64_cap : 512;
          while (c < n) c *= 2;
          char *p = (char *)realloc(rusp_b64_buf, c);
          if (!p) return NULL;
          rusp_b64_buf = p;
          rusp_b64_cap = c;
        }
        return rusp_b64_buf;
      }
      static const char *rusp_b64_fail(intptr_t st) {
        rusp_b64_status = st;
        sp_ffi_bin_len = 0;
        return "";
      }

      /* 0: the last call succeeded; -1: malformed input; -2: out of memory. */
      intptr_t rusp_b64_res(void) { return rusp_b64_status; }

      /* n bytes of src in Base64 (url: the -_ alphabet; pad: '=' padding). */
      const char *rusp_b64_encode(const char *src, intptr_t n, intptr_t url, intptr_t pad) {
        const unsigned char *s = (const unsigned char *)src;
        const char *a = url ? rusp_b64_url : rusp_b64_std;
        if (n < 0) n = 0;
        char *o = rusp_b64_room((size_t)(n + 2) / 3 * 4);
        if (!o) return rusp_b64_fail(-2);
        intptr_t i = 0, k = 0, full = n - n % 3;
        for (; i < full; i += 3) {
          uint32_t v = (uint32_t)s[i] << 16 | (uint32_t)s[i + 1] << 8 | s[i + 2];
          o[k++] = a[v >> 18 & 63]; o[k++] = a[v >> 12 & 63];
          o[k++] = a[v >> 6 & 63];  o[k++] = a[v & 63];
        }
        intptr_t rest = n - full;
        if (rest == 1) {
          uint32_t v = (uint32_t)s[i] << 16;
          o[k++] = a[v >> 18 & 63]; o[k++] = a[v >> 12 & 63];
          if (pad) { o[k++] = '='; o[k++] = '='; }
        } else if (rest == 2) {
          uint32_t v = (uint32_t)s[i] << 16 | (uint32_t)s[i + 1] << 8;
          o[k++] = a[v >> 18 & 63]; o[k++] = a[v >> 12 & 63]; o[k++] = a[v >> 6 & 63];
          if (pad) o[k++] = '=';
        }
        o[k] = 0;
        rusp_b64_status = 0;
        sp_ffi_bin_len = (int)k;
        return o;
      }

      /* Strict decoding: every byte in the alphabet, padding (at most two
         '=') only at the end and only where it belongs (need_pad: the
         length must then be a multiple of 4), unused trailing bits zero.
         url 1: the -_ alphabet, 2: -_ and +/ both (urlsafe_decode64's
         second try). rusp_b64_res() is -1 when malformed. */
      const char *rusp_b64_decode(const char *src, intptr_t n, intptr_t url, intptr_t need_pad) {
        const unsigned char *s = (const unsigned char *)src;
        if (n < 0) n = 0;
        intptr_t e = n, pads = 0;
        while (e > 0 && s[e - 1] == '=' && pads < 2) { e--; pads++; }
        if (need_pad && n % 4 != 0) return rusp_b64_fail(-1);
        if (pads > 0 && n % 4 != 0) return rusp_b64_fail(-1);
        intptr_t rem = e % 4;
        if (rem == 1) return rusp_b64_fail(-1);
        if (pads > 0 && (4 - rem) % 4 != pads) return rusp_b64_fail(-1);
        const signed char *d = url ? rusp_b64_dec_url : rusp_b64_dec_std;
        signed char both[256];
        if (url == 2) {
          memcpy(both, rusp_b64_dec_url, 256);
          both['+'] = 62;
          both['/'] = 63;
          d = both;
        }
        char *o = rusp_b64_room((size_t)e / 4 * 3 + 3);
        if (!o) return rusp_b64_fail(-2);
        intptr_t i = 0, k = 0, full = e - rem;
        for (; i < full; i += 4) {
          int a = d[s[i]], b = d[s[i + 1]], c = d[s[i + 2]], x = d[s[i + 3]];
          if ((a | b | c | x) < 0) return rusp_b64_fail(-1);
          uint32_t v = (uint32_t)a << 18 | (uint32_t)b << 12 | (uint32_t)c << 6 | (uint32_t)x;
          o[k++] = (char)(v >> 16); o[k++] = (char)(v >> 8); o[k++] = (char)v;
        }
        if (rem == 2) {
          int a = d[s[i]], b = d[s[i + 1]];
          if ((a | b) < 0 || (b & 15) != 0) return rusp_b64_fail(-1);
          o[k++] = (char)((a << 2 | b >> 4) & 255);
        } else if (rem == 3) {
          int a = d[s[i]], b = d[s[i + 1]], c = d[s[i + 2]];
          if ((a | b | c) < 0 || (c & 3) != 0) return rusp_b64_fail(-1);
          uint32_t v = (uint32_t)a << 18 | (uint32_t)b << 12 | (uint32_t)c << 6;
          o[k++] = (char)(v >> 16); o[k++] = (char)(v >> 8);
        }
        o[k] = 0;
        rusp_b64_status = 0;
        sp_ffi_bin_len = (int)k;
        return o;
      }

      /* Lenient (the gem's decode64, i.e. unpack("m")): bytes outside the
         standard alphabet are skipped, decoding stops at the first '='. */
      const char *rusp_b64_decode_lenient(const char *src, intptr_t n) {
        const unsigned char *s = (const unsigned char *)src;
        if (n < 0) n = 0;
        char *o = rusp_b64_room((size_t)n / 4 * 3 + 3);
        if (!o) return rusp_b64_fail(-2);
        uint32_t v = 0;
        intptr_t k = 0, q = 0;
        for (intptr_t i = 0; i < n; i++) {
          int c = s[i];
          if (c == '=') break;
          int x = rusp_b64_dec_std[c];
          if (x < 0) continue;
          v = (v << 6 | (uint32_t)x) & 0xffffff;
          if (++q == 4) {
            o[k++] = (char)(v >> 16); o[k++] = (char)(v >> 8); o[k++] = (char)v;
            v = 0;
            q = 0;
          }
        }
        if (q == 2) o[k++] = (char)(v >> 4);
        else if (q == 3) { o[k++] = (char)(v >> 10); o[k++] = (char)(v >> 2); }
        o[k] = 0;
        rusp_b64_status = 0;
        sp_ffi_bin_len = (int)k;
        return o;
      }
    C

    ffi_func :rusp_b64_encode, [:str, :long, :long, :long], :binstr
    ffi_func :rusp_b64_decode, [:str, :long, :long, :long], :binstr
    ffi_func :rusp_b64_decode_lenient, [:str, :long], :binstr
    ffi_func :rusp_b64_res, [], :long

    # Base64 of `bin` (url: the -_ alphabet; pad: "=" padding).
    #: (String, bool, bool) -> String
    def self.encode(bin, url, pad)
      out = Base64.rusp_b64_encode(bin, bin.bytesize, url ? 1 : 0, pad ? 1 : 0)
      raise NoMemoryError, "Base64: out of memory" if Base64.rusp_b64_res == -2
      out.b
    end

    # Strict decoding (see rusp_b64_decode); nil when malformed. url: 0
    # the standard alphabet, 1 the URL-safe one, 2 both.
    #: (String, Integer, bool) -> String?
    def self.decode(s, url, need_pad)
      out = Base64.rusp_b64_decode(s, s.bytesize, url, need_pad ? 1 : 0)
      st = Base64.rusp_b64_res
      raise NoMemoryError, "Base64: out of memory" if st == -2
      st < 0 ? nil : out.b
    end

    #: (String) -> String
    def self.strict_encode64(bin)
      Base64.encode(bin, false, true)
    end

    # The base64 gem's encode64: lines of 60 characters, each ending "\n".
    #: (String) -> String
    def self.encode64(bin)
      s = Base64.encode(bin, false, true)
      out = +""
      i = 0
      while i < s.bytesize
        out << s.byteslice(i, 60).to_s << "\n"
        i += 60
      end
      out
    end

    #: (String) -> String
    def self.strict_decode64(s)
      r = Base64.decode(s, 0, true)
      raise ArgumentError, "invalid base64" if r.nil?
      r
    end

    #: (String, ?padding: bool) -> String
    def self.urlsafe_encode64(bin, padding: true)
      Base64.encode(bin, true, padding)
    end

    # As the gem: the padding may be left out; "+/" are taken too.
    #: (String) -> String
    def self.urlsafe_decode64(s)
      r = Base64.decode(s, 1, false)
      r = Base64.decode(s, 2, false) if r.nil? && (s.include?("+") || s.include?("/"))
      raise ArgumentError, "invalid base64" if r.nil?
      r
    end

    # Lenient (the gem's decode64, i.e. unpack("m")): bytes outside the
    # alphabet are skipped, decoding stops at the first '='.
    #: (String) -> String
    def self.decode64(s)
      out = Base64.rusp_b64_decode_lenient(s, s.bytesize)
      raise NoMemoryError, "Base64: out of memory" if Base64.rusp_b64_res == -2
      out.b
    end
  end
end
