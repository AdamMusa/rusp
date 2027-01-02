# Rusp::Escape -- HTML and JSON escaping written straight into an output
# buffer.
#
# A template appends every `<%= value %>` to its buffer. Escaping first
# into a new String and then appending that (two copies, one allocation,
# a regexp test) is most of the cost of rendering a page of user content,
# so the escapers here append to the buffer in place: one scan of the
# source (16 bytes at a time while nothing needs escaping), one growth of
# the buffer to the exact size, one copy.
#
# The buffer is a Spinel String passed to C as its bytes; C finds the
# String that owns those bytes (the payload header names it) and grows it
# through the runtime's own growth path. When the bytes are not a live,
# mutable buffer (a frozen or shared String), the C side declines and the
# Ruby fallback appends an escaped copy instead -- same result, slower.
module Rusp
  module Escape
    ffi_source <<-C
      #include <stdint.h>
      #include <string.h>

      /* Extra bytes each byte needs: & -> &amp; (+4), < > -> &lt; &gt; (+3),
         " -> &quot; (+5), ' -> &#39; (+4). */
      static const unsigned char rusp_html_extra[256] = {
        ['&'] = 4, ['<'] = 3, ['>'] = 3, ['"'] = 5, ['\\''] = 4,
      };

      #ifdef SP_RUNTIME_H
      /* The String whose live, mutable bytes `dst` is, or NULL. */
      static sp_String *rusp_out_buffer(const char *dst) {
        sp_String *h = sp_str_fd_owner(dst);
        if (!h || h->data != dst || sp_String_is_immutable(h)) return NULL;
        return h;
      }
      #else
      /* Run by an interpreter (rusp server on Fluxpinel): the fragment is
         compiled without Spinel's runtime, so there is no String to append
         to in place. Every in-place helper declines (-1) and the Ruby
         fallbacks below do the work; compiled builds keep the fast path. */
      typedef struct { char *data; int64_t len, cap; } sp_String;
      static sp_String *rusp_out_buffer(const char *dst) { (void)dst; return NULL; }
      static int sp_fd_grow(sp_String *h, int64_t n) { (void)h; (void)n; return 0; }
      static void sp_fd_publish(sp_String *h) { (void)h; }
      #endif

      /* Bytes a JSON string literal escapes: quote, backslash, controls,
         and -- so JSON is safe inside a <script> element or HTML --
         < > & (as \\u003c \\u003e \\u0026) and the lead
         byte of U+2028/U+2029 (0xE2; other characters it starts are copied). */
      /* (an app can turn the < > & and U+2028/U+2029 escapes off with
         Rusp::JSON.escape_html_entities = false; its JSON then holds those
         characters raw) */
      static int rusp_json_html_safe = 1;
      intptr_t rusp_json_set_html_safe(intptr_t on) { rusp_json_html_safe = on ? 1 : 0; return 0; }
      static inline int rusp_json_special(unsigned char c) {
        return c < 0x20 || c == '"' || c == '\\\\' ||
               (rusp_json_html_safe && (c == '<' || c == '>' || c == '&' || c == 0xE2));
      }

      /* The index of the next byte at or after i that needs an HTML escape,
         or n: 16 bytes at a time with NEON (arm64) or SSE2 (x86-64). */
      #if defined(__aarch64__) || defined(__ARM_NEON)
      #include <arm_neon.h>
      #define RUSP_ESC_SIMD 1
      static inline uint64_t rusp_neon_mask(uint8x16_t m) {
        /* one nibble per byte: the narrowing shift keeps 4 bits of each lane */
        return vget_lane_u64(vreinterpret_u64_u8(vshrn_n_u16(vreinterpretq_u16_u8(m), 4)), 0);
      }
      static inline size_t rusp_html_next(const unsigned char *p, size_t i, size_t n) {
        const uint8x16_t c1 = vdupq_n_u8('&'), c2 = vdupq_n_u8('<'), c3 = vdupq_n_u8('>'),
                         c4 = vdupq_n_u8('"'), c5 = vdupq_n_u8('\\'');
        while (i + 16 <= n) {
          uint8x16_t v = vld1q_u8(p + i);
          uint8x16_t m = vorrq_u8(vorrq_u8(vceqq_u8(v, c1), vceqq_u8(v, c2)),
                                  vorrq_u8(vorrq_u8(vceqq_u8(v, c3), vceqq_u8(v, c4)), vceqq_u8(v, c5)));
          uint64_t bits = rusp_neon_mask(m);
          if (bits) return i + (size_t)(__builtin_ctzll(bits) >> 2);
          i += 16;
        }
        while (i < n && !rusp_html_extra[p[i]]) i++;
        return i;
      }
      static inline size_t rusp_json_next(const unsigned char *p, size_t i, size_t n) {
        const uint8x16_t q = vdupq_n_u8('"'), bs = vdupq_n_u8('\\\\'), sp = vdupq_n_u8(0x20),
                         lt = vdupq_n_u8('<'), gt = vdupq_n_u8('>'), am = vdupq_n_u8('&'), e2 = vdupq_n_u8(0xE2);
        while (i + 16 <= n) {
          uint8x16_t v = vld1q_u8(p + i);
          uint8x16_t m = vorrq_u8(vorrq_u8(vceqq_u8(v, q), vceqq_u8(v, bs)), vcltq_u8(v, sp));
          if (rusp_json_html_safe)
            m = vorrq_u8(m, vorrq_u8(vorrq_u8(vceqq_u8(v, lt), vceqq_u8(v, gt)), vorrq_u8(vceqq_u8(v, am), vceqq_u8(v, e2))));
          uint64_t bits = rusp_neon_mask(m);
          if (bits) return i + (size_t)(__builtin_ctzll(bits) >> 2);
          i += 16;
        }
        while (i < n && !rusp_json_special(p[i])) i++;
        return i;
      }
      #elif defined(__SSE2__)
      #include <emmintrin.h>
      #define RUSP_ESC_SIMD 1
      static inline size_t rusp_html_next(const unsigned char *p, size_t i, size_t n) {
        const __m128i c1 = _mm_set1_epi8('&'), c2 = _mm_set1_epi8('<'), c3 = _mm_set1_epi8('>'),
                      c4 = _mm_set1_epi8('"'), c5 = _mm_set1_epi8('\\'');
        while (i + 16 <= n) {
          __m128i v = _mm_loadu_si128((const __m128i *)(p + i));
          __m128i m = _mm_or_si128(_mm_or_si128(_mm_cmpeq_epi8(v, c1), _mm_cmpeq_epi8(v, c2)),
                                   _mm_or_si128(_mm_or_si128(_mm_cmpeq_epi8(v, c3), _mm_cmpeq_epi8(v, c4)), _mm_cmpeq_epi8(v, c5)));
          int bits = _mm_movemask_epi8(m);
          if (bits) return i + (size_t)__builtin_ctz((unsigned)bits);
          i += 16;
        }
        while (i < n && !rusp_html_extra[p[i]]) i++;
        return i;
      }
      static inline size_t rusp_json_next(const unsigned char *p, size_t i, size_t n) {
        const __m128i q = _mm_set1_epi8('"'), bs = _mm_set1_epi8('\\\\'), lim = _mm_set1_epi8(0x1f), flip = _mm_set1_epi8((char)0x80);
        while (i + 16 <= n) {
          __m128i v = _mm_loadu_si128((const __m128i *)(p + i));
          /* unsigned v <= 0x1f, through a signed compare of flipped bytes */
          __m128i ctl = _mm_cmpgt_epi8(_mm_xor_si128(lim, flip), _mm_xor_si128(v, flip));
          __m128i ctl_eq = _mm_cmpeq_epi8(v, lim);
          __m128i m = _mm_or_si128(_mm_or_si128(_mm_cmpeq_epi8(v, q), _mm_cmpeq_epi8(v, bs)), _mm_or_si128(ctl, ctl_eq));
          if (rusp_json_html_safe)
          m = _mm_or_si128(m, _mm_or_si128(_mm_or_si128(_mm_cmpeq_epi8(v, _mm_set1_epi8('<')), _mm_cmpeq_epi8(v, _mm_set1_epi8('>'))),
                                           _mm_or_si128(_mm_cmpeq_epi8(v, _mm_set1_epi8('&')), _mm_cmpeq_epi8(v, _mm_set1_epi8((char)0xE2)))));
          int bits = _mm_movemask_epi8(m);
          if (bits) return i + (size_t)__builtin_ctz((unsigned)bits);
          i += 16;
        }
        while (i < n && !rusp_json_special(p[i])) i++;
        return i;
      }
      #else
      static inline size_t rusp_html_next(const unsigned char *p, size_t i, size_t n) {
        while (i < n && !rusp_html_extra[p[i]]) i++;
        return i;
      }
      static inline size_t rusp_json_next(const unsigned char *p, size_t i, size_t n) {
        while (i < n && !rusp_json_special(p[i])) i++;
        return i;
      }
      #endif

      static void rusp_out_commit(sp_String *h, int64_t len) {
        h->len = len;
        h->data[len] = 0;
        sp_fd_publish(h);
      }

      /* Room in h for need bytes (and the NUL after them): 1 when the
         capacity h has afterwards is more than need, else 0. The
         runtime's growth doubles (twice what is asked, plus 16); an
         append that is most of what the buffer will hold -- a document
         escaped into a fresh buffer, the JSON of a broadcast -- asks for
         about half of its size and an eighth more instead, so a String
         that is kept (a queued frame, a cached body) carries little
         unused room. Whatever growth gave, the capacity is checked again
         and grown to need itself when short: nothing here counts on a
         growth factor. */
      static int rusp_room(sp_String *h, int64_t need) {
        if (need < h->cap) return 1;
        if (h->len * 2 < need) {
          int64_t want = need + need / 8 + 32;
          int64_t half = (want - 15) / 2; /* the runtime makes 2 * half + 16 */
          if (half >= h->cap && !sp_fd_grow(h, half)) return 0;
          /* checked, not assumed: sp_fd_grow promises only cap > half, and
             a runtime that grows by less than double left a heap overflow
             here (found by test/fuzz/native.rb, whose stand-in grows to
             exactly what is asked) */
          if (need < h->cap) return 1;
        }
        if (need >= h->cap && !sp_fd_grow(h, need)) return 0;
        return need < h->cap;
      }

      /* The bytes the escapes of src[i..len) add (JSON: one for \\" \\\\
         \\n \\r \\t \\b \\f, five for \\u00XX, three for U+2028/U+2029);
         i is the first special byte. */
      static intptr_t rusp_json_extra(const unsigned char *p, size_t i, size_t len) {
        intptr_t extra = 0;
        while (i < len) {
          unsigned char c = p[i];
          if (c == 0xE2) {
            if (i + 2 < len && p[i + 1] == 0x80 && (p[i + 2] == 0xA8 || p[i + 2] == 0xA9)) {
              extra += 3;
              i = rusp_json_next(p, i + 3, len);
            } else {
              i = rusp_json_next(p, i + 1, len);
            }
            continue;
          }
          extra += (c == '"' || c == '\\\\' || c == '\\n' || c == '\\r' || c == '\\t' || c == '\\b' || c == '\\f') ? 1 : 5;
          i = rusp_json_next(p, i + 1, len);
        }
        return extra;
      }

      /* The bytes the HTML escapes of src[i..len) add. */
      static intptr_t rusp_html_extra_of(const unsigned char *p, size_t i, size_t len) {
        intptr_t extra = 0;
        while (i < len) { extra += rusp_html_extra[p[i]]; i = rusp_html_next(p, i + 1, len); }
        return extra;
      }

      /* Appends src (n bytes) to dst, HTML-escaped: the five characters
         & < > " ' and nothing else (ERB::Util.h). The buffer is grown once
         (for the worst case, 6 bytes per byte, when it has that room
         already; else to the exact size, counted first), runs without
         specials are copied whole. Answers the new length, or -1 when dst
         is not a live buffer (the caller falls back). */
      intptr_t rusp_html_append(const char *dst, const char *src, intptr_t n) {
        sp_String *h = rusp_out_buffer(dst);
        if (!h) return -1;
        /* src inside dst's own buffer (`out << h(out)`): growing dst could
           free src under the copy. Decline; the Ruby fallback copies first. */
        if (src >= h->data && src <= h->data + h->cap) return -1;
        const unsigned char *p = (const unsigned char *)src;
        size_t len = (size_t)n;
        size_t i = rusp_html_next(p, 0, len);
        int64_t at = h->len;
        if (i == len) {
          if (!rusp_room(h, at + n)) return -1;
          memcpy(h->data + at, src, len);
          rusp_out_commit(h, at + n);
          return (intptr_t)h->len;
        }
        if (at + (int64_t)len * 6 >= h->cap && !rusp_room(h, at + n + rusp_html_extra_of(p, i, len))) return -1;
        char *w = h->data + at;
        size_t from = 0;
        while (i < len) {
          memcpy(w, src + from, i - from);
          w += i - from;
          switch (p[i]) {
            case '&': memcpy(w, "&amp;", 5); w += 5; break;
            case '<': memcpy(w, "&lt;", 4); w += 4; break;
            case '>': memcpy(w, "&gt;", 4); w += 4; break;
            case '"': memcpy(w, "&quot;", 6); w += 6; break;
            default: memcpy(w, "&#39;", 5); w += 5; break;
          }
          from = i + 1;
          i = rusp_html_next(p, from, len);
        }
        memcpy(w, src + from, len - from);
        w += len - from;
        rusp_out_commit(h, (int64_t)(w - h->data));
        return (intptr_t)h->len;
      }

      /* Index of the first byte that needs an HTML escape, or -1. */
      intptr_t rusp_html_scan(const char *src, intptr_t n) {
        size_t i = rusp_html_next((const unsigned char *)src, 0, (size_t)n);
        return i == (size_t)n ? -1 : (intptr_t)i;
      }

      /* Appends a JSON string literal: quotes, \\" \\\\ and control
         characters escaped (\\n \\r \\t \\b \\f, else \\u00XX); everything else,
         UTF-8 included, raw. -1 when dst is not a live buffer. */
      intptr_t rusp_json_str_append(const char *dst, const char *src, intptr_t n) {
        sp_String *h = rusp_out_buffer(dst);
        if (!h) return -1;
        if (src >= h->data && src <= h->data + h->cap) return -1; /* aliasing: see rusp_html_append */
        const unsigned char *p = (const unsigned char *)src;
        size_t len = (size_t)n;
        size_t i = rusp_json_next(p, 0, len);
        int64_t at = h->len;
        if (i == len || at + (int64_t)len * 6 + 2 >= h->cap) {
          if (!rusp_room(h, at + (int64_t)len + 2 + (i == len ? 0 : rusp_json_extra(p, i, len)))) return -1;
        }
        char *w = h->data + at;
        *w++ = '"';
        size_t from = 0;
        static const char hex[] = "0123456789abcdef";
        while (i < len) {
          memcpy(w, src + from, i - from);
          w += i - from;
          unsigned char c = p[i];
          if (c == 0xE2) {
            /* U+2028 / U+2029 end a line in JavaScript before ES2019 */
            if (i + 2 < len && p[i + 1] == 0x80 && (p[i + 2] == 0xA8 || p[i + 2] == 0xA9)) {
              memcpy(w, p[i + 2] == 0xA8 ? "\\\\u2028" : "\\\\u2029", 6);
              w += 6;
              from = i + 3;
            } else {
              *w++ = (char)c;
              from = i + 1;
            }
            i = rusp_json_next(p, from, len);
            continue;
          }
          *w++ = '\\\\';
          switch (c) {
            case '"': *w++ = '"'; break;
            case '\\\\': *w++ = '\\\\'; break;
            case '\\n': *w++ = 'n'; break;
            case '\\r': *w++ = 'r'; break;
            case '\\t': *w++ = 't'; break;
            case '\\b': *w++ = 'b'; break;
            case '\\f': *w++ = 'f'; break;
            default: *w++ = 'u'; *w++ = '0'; *w++ = '0'; *w++ = hex[c >> 4]; *w++ = hex[c & 15]; break;
          }
          from = i + 1;
          i = rusp_json_next(p, from, len);
        }
        memcpy(w, src + from, len - from);
        w += len - from;
        *w++ = '"';
        rusp_out_commit(h, (int64_t)(w - h->data));
        return (intptr_t)h->len;
      }

      /* Makes room for n more bytes in one growth (a template reserves what
         it wrote last time, so the page is not built by repeated doubling
         and copying; a frame or record of known size reserves it, so it
         holds no unused room). -1 when dst is not a live buffer. */
      intptr_t rusp_reserve(const char *dst, intptr_t n) {
        sp_String *h = rusp_out_buffer(dst);
        if (!h) return -1;
        if (n > 0 && h->len + n >= h->cap) {
          if (!rusp_room(h, h->len + n)) return -1;
          sp_fd_publish(h); /* the new payload's header: length and encoding (a binary frame stays binary) */
        }
        return (intptr_t)h->cap;
      }

      /* Writing several values in one call (a compiled streamed row, see
         rusp_row_cell in the SQLite binding): the buffer's handle, a write
         position, room for more at it (grown, doubling, keeping what was
         written past len), and the end of what was written. Nothing past
         len counts until rusp_out_done, so a row abandoned half way leaves
         the buffer as it was. NULL when dst is not a live buffer or it
         cannot grow. */
      void *rusp_out_handle(const char *dst) { return (void *)rusp_out_buffer(dst); }
      /* A live String's bytes and length (a read-only descriptor handed to C
         through a :ptr slot, as Record.json_cells_into does). */
      const char *rusp_str_bytes(void *hv, intptr_t *len) {
        sp_String *h = (sp_String *)hv;
        *len = (intptr_t)h->len;
        return h->data;
      }
      char *rusp_out_at(void *hv) {
        sp_String *h = (sp_String *)hv;
        return h->data + h->len;
      }
      char *rusp_out_need(void *hv, char *w, intptr_t more) {
        sp_String *h = (sp_String *)hv;
        int64_t used = (int64_t)(w - h->data);
        if (used + more < h->cap) return w;
        if (!sp_fd_grow(h, used + more) || used + more >= h->cap) return NULL;
        return h->data + used;
      }
      void rusp_out_done(void *hv, char *end) {
        sp_String *h = (sp_String *)hv;
        rusp_out_commit(h, (int64_t)(end - h->data));
      }
      /* src (n bytes) as a JSON string literal at w (as
         rusp_json_str_append writes it), room made first; NULL when the
         buffer cannot grow. */
      char *rusp_out_json(void *hv, char *w, const char *src, intptr_t n) {
        sp_String *h = (sp_String *)hv;
        const unsigned char *p = (const unsigned char *)src;
        size_t len = (size_t)n;
        size_t i = rusp_json_next(p, 0, len);
        if (i == len || (w - h->data) + n * 6 + 2 >= h->cap) {
          if (!(w = rusp_out_need(h, w, n + 2 + (i == len ? 0 : rusp_json_extra(p, i, len))))) return NULL;
        }
        *w++ = '"';
        size_t from = 0;
        static const char hex[] = "0123456789abcdef";
        while (i < len) {
          memcpy(w, src + from, i - from);
          w += i - from;
          unsigned char c = p[i];
          if (c == 0xE2) {
            if (i + 2 < len && p[i + 1] == 0x80 && (p[i + 2] == 0xA8 || p[i + 2] == 0xA9)) {
              memcpy(w, p[i + 2] == 0xA8 ? "\\\\u2028" : "\\\\u2029", 6);
              w += 6;
              from = i + 3;
            } else {
              *w++ = (char)c;
              from = i + 1;
            }
            i = rusp_json_next(p, from, len);
            continue;
          }
          *w++ = '\\\\';
          switch (c) {
            case '"': *w++ = '"'; break;
            case '\\\\': *w++ = '\\\\'; break;
            case '\\n': *w++ = 'n'; break;
            case '\\r': *w++ = 'r'; break;
            case '\\t': *w++ = 't'; break;
            case '\\b': *w++ = 'b'; break;
            case '\\f': *w++ = 'f'; break;
            default: *w++ = 'u'; *w++ = '0'; *w++ = '0'; *w++ = hex[c >> 4]; *w++ = hex[c & 15]; break;
          }
          from = i + 1;
          i = rusp_json_next(p, from, len);
        }
        memcpy(w, src + from, len - from);
        w += len - from;
        *w++ = '"';
        return w;
      }
      /* The text of the String s (a live buffer: a compiled streamed row's
         loop invariant, already escaped) at w; NULL when s is not one. */
      char *rusp_out_str(void *hv, char *w, const char *s) {
        sp_String *src = rusp_out_buffer(s);
        if (!src || src == (sp_String *)hv) return NULL;
        if (!(w = rusp_out_need(hv, w, (intptr_t)src->len))) return NULL;
        memcpy(w, src->data, (size_t)src->len);
        return w + src->len;
      }
      /* src (n bytes) HTML-escaped at w; room for the escaped bytes is made
         first (6 per byte when the buffer has it, else exactly). */
      char *rusp_out_html(void *hv, char *w, const char *src, intptr_t n) {
        sp_String *h = (sp_String *)hv;
        const unsigned char *p = (const unsigned char *)src;
        size_t len = (size_t)n;
        size_t i = rusp_html_next(p, 0, len);
        int64_t used = (int64_t)(w - h->data);
        if (i == len) {
          if (!(w = rusp_out_need(h, w, n))) return NULL;
          memcpy(w, src, len);
          return w + len;
        }
        if (used + n * 6 >= h->cap) {
          intptr_t extra = 0;
          size_t k = i;
          while (k < len) { extra += rusp_html_extra[p[k]]; k = rusp_html_next(p, k + 1, len); }
          if (!(w = rusp_out_need(h, w, n + extra))) return NULL;
        }
        size_t from = 0;
        while (i < len) {
          memcpy(w, src + from, i - from);
          w += i - from;
          switch (p[i]) {
            case '&': memcpy(w, "&amp;", 5); w += 5; break;
            case '<': memcpy(w, "&lt;", 4); w += 4; break;
            case '>': memcpy(w, "&gt;", 4); w += 4; break;
            case '"': memcpy(w, "&quot;", 6); w += 6; break;
            default: memcpy(w, "&#39;", 5); w += 5; break;
          }
          from = i + 1;
          i = rusp_html_next(p, from, len);
        }
        memcpy(w, src + from, len - from);
        return w + (len - from);
      }

      /* The unused room of the String whose bytes s are (0 when s is not
         a live, mutable String's). */
      intptr_t rusp_slack(const char *s) {
        sp_String *h = rusp_out_buffer(s);
        return h ? (intptr_t)(h->cap - h->len) : 0;
      }

      /* Appends n bytes as they are; -1 when dst is not a live buffer. */
      intptr_t rusp_raw_append(const char *dst, const char *src, intptr_t n) {
        sp_String *h = rusp_out_buffer(dst);
        if (!h) return -1;
        int64_t at = h->len;
        if (!rusp_room(h, at + n)) return -1;
        memcpy(h->data + at, src, (size_t)n);
        rusp_out_commit(h, at + n);
        return (intptr_t)h->len;
      }

      /* Appends an integer in decimal; -1 when dst is not a live buffer. */
      intptr_t rusp_int_append(const char *dst, intptr_t v) {
        sp_String *h = rusp_out_buffer(dst);
        if (!h) return -1;
        char tmp[24]; int k = 0;
        uintptr_t u = v < 0 ? ((uintptr_t)0) - (uintptr_t)v : (uintptr_t)v;
        do { tmp[k++] = (char)('0' + u % 10); u /= 10; } while (u);
        if (v < 0) tmp[k++] = '-';
        int64_t at = h->len;
        if (!sp_fd_grow(h, at + k) || at + k >= h->cap) return -1;
        char *w = h->data + at;
        while (k) *w++ = tmp[--k];
        rusp_out_commit(h, (int64_t)(w - h->data));
        return (intptr_t)h->len;
      }
    C

    # The Strings go in pointer slots: Spinel hands C the bytes of a
    # String there as they are (a :str argument may be a copy, which for
    # the output buffer would mean copying the whole page on every value).
    ffi_func :rusp_html_append, [:ptr, :ptr, :long], :long
    ffi_func :rusp_html_scan, [:ptr, :long], :long
    ffi_func :rusp_json_str_append, [:ptr, :ptr, :long], :long
    ffi_func :rusp_int_append, [:ptr, :long], :long
    ffi_func :rusp_reserve, [:ptr, :long], :long
    ffi_func :rusp_slack, [:ptr], :long
    ffi_func :rusp_json_set_html_safe, [:long], :long

    # out << h(s), in place.
    #: (String, String) -> String
    def self.html_into(out, s)
      if Native::INTERPRETED # an interpreter passes no String to C
        out << Escape.html_copy(s)
      elsif Escape.rusp_html_append(out, s, s.bytesize) < 0
        out << Escape.html_copy(s)
      end
      out
    end

    # An escaped copy of s (s itself when nothing needs escaping).
    #: (String) -> String
    def self.html(s)
      return Escape.html_copy(s) if Native::INTERPRETED
      i = Escape.rusp_html_scan(s, s.bytesize)
      return s if i < 0
      out = +""
      out << s.byteslice(0, i).to_s
      rest = s.byteslice(i, s.bytesize - i).to_s
      if Escape.rusp_html_append(out, rest, rest.bytesize) < 0
        out << Escape.html_copy(rest)
      end
      out
    end

    # The portable escape (no in-place append).
    #: (String) -> String
    def self.html_copy(s)
      s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;").gsub("'", "&#39;")
    end

    # out << s as a JSON string literal, in place.
    #: (String, String) -> String
    def self.json_str_into(out, s)
      if Native::INTERPRETED || Escape.rusp_json_str_append(out, s, s.bytesize) < 0
        out << JSON.quote(s)
      end
      out
    end

    # s, or a copy of it at its size when s carries more than a quarter of
    # unused room (a String built by appending has up to as much again):
    # for a String that is kept (a cached page).
    #: (String) -> String
    def self.fit(s)
      return s if Native::INTERPRETED
      n = s.bytesize
      return s if n < 1024 || Escape.rusp_slack(s) * 4 <= n
      s.byteslice(0, n).to_s
    end

    # out << n.to_s, in place.
    #: (String, Integer) -> String
    def self.int_into(out, n)
      out << n.to_s if Native::INTERPRETED || Escape.rusp_int_append(out, n) < 0
      out
    end
  end

  # The size each compiled template wrote last (index: its number in
  # tmp/rusp/views.rb), so the next render reserves it up front.
  VIEW_SIZES = [0]
  VIEW_SIZES.clear

  def self.view_slots(n)
    VIEW_SIZES << 0 while VIEW_SIZES.size < n
    nil
  end

  # At the top of a compiled template: room for what it wrote last time;
  # answers where its output starts.
  #: (String, Integer) -> Integer
  def self.view_begin(out, i)
    n = VIEW_SIZES[i]
    Escape.rusp_reserve(out, n + 256) if n > 0 && !Native::INTERPRETED
    out.bytesize
  end

  #: (String, Integer, Integer) -> void
  def self.view_end(out, i, start)
    n = out.bytesize - start
    VIEW_SIZES[i] = n if n > VIEW_SIZES[i] && n < 4_194_304
    nil
  end

  # `<%= value %>` as compiled templates write it: appended to the buffer,
  # HTML-escaped unless it is a SafeString (helpers' output).
  #: (String, untyped) -> String
  def self.out_into(out, v)
    if v.is_a?(String)
      Escape.html_into(out, v)
    elsif v.is_a?(Integer)
      Escape.int_into(out, v)
    elsif v.is_a?(SafeString)
      out << v.to_s
    elsif v.nil?
      out
    else
      Escape.html_into(out, v.to_s)
    end
  end

  # A value as JSON, appended to `out` without building an intermediate
  # String for Strings, Integers, nil and booleans.
  #: (String, untyped) -> String
  def self.json_value_into(out, v)
    if v.is_a?(String)
      Escape.json_str_into(out, v)
    elsif v.is_a?(Integer)
      Escape.int_into(out, v)
    elsif v.nil?
      out << "null"
    elsif v == true
      out << "true"
    elsif v == false
      out << "false"
    elsif v.is_a?(Float)
      out << (v.finite? ? v.to_s : "null")
    else
      # (a column holds nothing else; a Time or Symbol someone assigned
      # goes out as its text)
      Escape.json_str_into(out, v.to_s)
    end
  end
end
