module Rusp
  # The request-parameter decoder: one pass of C over a JSON or
  # application/x-www-form-urlencoded body and the query string, into a
  # flat table of key paths and values (the "arena", a binary String that
  # the Params object owns). Params reads a value out of it only when the
  # app asks for that key, so an action that reads four fields of a JSON
  # body makes four Strings, not a Hash tree, its flattened copy and the
  # copies `require` and `permit` made of that.
  #
  # The arena is a run of entries, each
  #   u32 key length | u32 value length | u8 type | key bytes | value bytes
  # (little-endian), in the order the Ruby decoder (Params.flatten_json,
  # Params.parse_query) assigns them to its table: a later entry with the
  # same key is a later assignment. Types: 0 a String (decoded), 1 JSON
  # null (Params::NULL), 2 a JSON number with a fraction or exponent (the
  # literal; Ruby makes it the String of its Float), 3 a JSON array (its
  # text; Ruby makes it what JSON.generate writes for it).
  #
  # The C side only decodes what it decodes exactly as the Ruby decoder
  # does. Anything else -- malformed input, an object member repeated with
  # an object value, more entries than RUSP_MAX_PARAMS allows, a top-level
  # value that is not an object, invalid UTF-8 in a form field -- makes it
  # decline (rusp_pa_res() -1), and Params decodes in Ruby as before, which
  # raises the same errors it always did.
  module ParamsNative
    ffi_source <<-'C'
      #include <stdint.h>
      #include <stdlib.h>
      #include <string.h>
      #include <math.h>

      #define PA_STR 0
      #define PA_NULL 1
      #define PA_FLOAT 2
      #define PA_ARRAY 3
      #define PA_HDR 9
      #define PA_CAP ((size_t)1 << 26)  /* 64 MB of arena: beyond, the Ruby decoder */
      #define PA_MAX_NESTING 100        /* JSON::MAX_NESTING */
      #define PA_MAX_NUMBER 4300        /* JSON::MAX_NUMBER_LENGTH */

      typedef struct { char *p; size_t len, cap; } pa_buf;
      typedef struct { uint64_t h; size_t off, len; int obj; } pa_mem;

      /* Per thread (threaded workers): the arena being built, the key path
         of the value being read, and the member keys of the objects open
         on the way to it (the repeated-key check). Kept between calls;
         given back when a large request is followed by a small one. */
      static _Thread_local pa_buf pa_out, pa_path, pa_keys;
      static _Thread_local pa_mem *pa_mems;
      static _Thread_local size_t pa_nmem, pa_memcap;
      static _Thread_local intptr_t pa_status;

      typedef struct {
        const unsigned char *s; intptr_t n;
        intptr_t entries, max_entries, max_obj, keys_left;
      } pa_st;

      static int pa_room(pa_buf *b, size_t more) {
        if (more > PA_CAP || b->len > PA_CAP - more) return 0;
        size_t need = b->len + more;
        if (need <= b->cap) return 1;
        size_t c = b->cap ? b->cap : 1024;
        while (c < need) c *= 2;
        char *p = (char *)realloc(b->p, c);
        if (!p) return 0;
        b->p = p; b->cap = c;
        return 1;
      }
      static void pa_shrink(pa_buf *b) {
        if (b->cap > ((size_t)1 << 20)) { free(b->p); b->p = NULL; b->cap = 0; }
        b->len = 0;
      }
      static void pa_put32(char *p, uint32_t v) {
        p[0] = (char)(v & 255); p[1] = (char)((v >> 8) & 255); p[2] = (char)((v >> 16) & 255); p[3] = (char)(v >> 24);
      }
      static uint32_t pa_get32(const unsigned char *p) {
        return (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
      }

      /* A new entry with the current key path: answers the offset of its
         header (the value is appended after it), or -1. */
      static intptr_t pa_entry(pa_st *st, int type) {
        if (++st->entries > st->max_entries) return -1;
        if (!pa_room(&pa_out, PA_HDR + pa_path.len)) return -1;
        intptr_t at = (intptr_t)pa_out.len;
        char *h = pa_out.p + at;
        pa_put32(h, (uint32_t)pa_path.len);
        pa_put32(h + 4, 0);
        h[8] = (char)type;
        memcpy(h + PA_HDR, pa_path.p, pa_path.len);
        pa_out.len += PA_HDR + pa_path.len;
        return at;
      }
      static int pa_value_bytes(intptr_t at, const char *v, size_t n) {
        if (!pa_room(&pa_out, n)) return 0;
        memcpy(pa_out.p + pa_out.len, v, n);
        pa_out.len += n;
        pa_put32(pa_out.p + at + 4, (uint32_t)n);
        return 1;
      }

      /* ---- JSON, as JSON::Parser reads it (comments included) ---------- */

      static intptr_t pa_ws(pa_st *st, intptr_t i) {
        const unsigned char *s = st->s; intptr_t n = st->n;
        while (i < n) {
          unsigned char c = s[i];
          if (c == 32 || c == 10 || c == 13 || c == 9) { i++; continue; }
          if (c != '/') break;
          if (i + 1 >= n) return -1;
          if (s[i + 1] == '*') {
            intptr_t k = i + 2;
            for (;;) {
              if (k + 1 >= n) return -1; /* unterminated comment */
              if (s[k] == '*' && s[k + 1] == '/') break;
              k++;
            }
            i = k + 2;
          } else if (s[i + 1] == '/') {
            intptr_t k = i + 2;
            while (k < n && s[k] != 10) k++;
            i = k;
          } else {
            return -1;
          }
        }
        return i;
      }

      static int pa_hex4(pa_st *st, intptr_t i, intptr_t *v) {
        if (i < 0 || i + 4 > st->n) return 0;
        intptr_t x = 0;
        for (int k = 0; k < 4; k++) {
          unsigned char c = st->s[i + k];
          int d = c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 87 : c >= 'A' && c <= 'F' ? c - 55 : -1;
          if (d < 0) return 0;
          x = (x << 4) | d;
        }
        *v = x;
        return 1;
      }

      static int pa_utf8(const unsigned char *s, size_t n);

      /* The string literal whose quote is at i, decoded onto the end of out.
         Bytes that are not UTF-8 pass as they are, as in JSON::Parser. With
         out NULL (a string inside an array) it is only checked, and must
         decode to UTF-8 as well: Params keeps an array as what
         JSON.generate writes for it, and JSON.generate refuses anything
         else. Answers the index past its closing quote, or -1. */
      static intptr_t pa_string(pa_st *st, intptr_t i, pa_buf *out) {
        const unsigned char *s = st->s; intptr_t n = st->n;
        intptr_t j = i + 1;
        while (j < n) { /* the end: a decoded string is never longer than its literal */
          unsigned char c = s[j];
          if (c == '"') break;
          if (c < 32) return -1;
          j += c == '\\' ? 2 : 1;
        }
        if (j >= n) return -1;
        if (out && !pa_room(out, (size_t)(j - i - 1))) return -1;
        char *o = out ? out->p + out->len : NULL;
        size_t w = 0;
        intptr_t k = i + 1, run = k;
        while (k < j) {
          unsigned char c = s[k];
          if (c != '\\') { if (o) o[w] = (char)c; w++; k++; continue; }
          if (!out && !pa_utf8(s + run, (size_t)(k - run))) return -1;
          if (k + 1 >= n) return -1;
          unsigned char e = s[k + 1];
          char r = 0;
          switch (e) {
            case '"': r = '"'; break;
            case '\\': r = '\\'; break;
            case '/': r = '/'; break;
            case 'n': r = 10; break;
            case 't': r = 9; break;
            case 'r': r = 13; break;
            case 'b': r = 8; break;
            case 'f': r = 12; break;
            case 'u': {
              intptr_t cp, lo;
              if (!pa_hex4(st, k + 2, &cp)) return -1;
              k += 6;
              if (cp >= 0xD800 && cp <= 0xDBFF) {
                if (k + 1 >= n || s[k] != '\\' || s[k + 1] != 'u') return -1;
                if (!pa_hex4(st, k + 2, &lo) || lo < 0xDC00 || lo > 0xDFFF) return -1;
                cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                k += 6;
              } else if (!out && cp >= 0xDC00 && cp <= 0xDFFF) {
                return -1; /* a lone low surrogate: not UTF-8 */
              }
              if (k > j) return -1; /* (an escape cannot run past the closing quote) */
              unsigned char u[4]; int m;
              if (cp < 0x80) { u[0] = (unsigned char)cp; m = 1; }
              else if (cp < 0x800) { u[0] = (unsigned char)(0xC0 | (cp >> 6)); u[1] = (unsigned char)(0x80 | (cp & 0x3F)); m = 2; }
              else if (cp < 0x10000) { u[0] = (unsigned char)(0xE0 | (cp >> 12)); u[1] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F)); u[2] = (unsigned char)(0x80 | (cp & 0x3F)); m = 3; }
              else { u[0] = (unsigned char)(0xF0 | (cp >> 18)); u[1] = (unsigned char)(0x80 | ((cp >> 12) & 0x3F)); u[2] = (unsigned char)(0x80 | ((cp >> 6) & 0x3F)); u[3] = (unsigned char)(0x80 | (cp & 0x3F)); m = 4; }
              if (o) memcpy(o + w, u, (size_t)m);
              w += (size_t)m;
              run = k;
              continue;
            }
            default: return -1;
          }
          if (o) o[w] = r;
          w++;
          k += 2;
          run = k;
        }
        if (k != j) return -1;
        if (!out && !pa_utf8(s + run, (size_t)(j - run))) return -1;
        if (out) out->len += w;
        return j + 1;
      }

      /* -?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)? at i: the index past it, -1;
         *flt says whether it has a fraction or an exponent. */
      static intptr_t pa_number(pa_st *st, intptr_t i, int *flt) {
        const unsigned char *s = st->s; intptr_t n = st->n;
        intptr_t start = i;
        if (i < n && s[i] == '-') i++;
        intptr_t ds = i;
        while (i < n && s[i] >= '0' && s[i] <= '9') i++;
        intptr_t nd = i - ds;
        if (nd == 0 || (nd > 1 && s[ds] == '0') || nd > PA_MAX_NUMBER) return -1;
        *flt = 0;
        if (i < n && (s[i] == '.' || s[i] == 'e' || s[i] == 'E')) {
          *flt = 1;
          if (s[i] == '.') {
            i++;
            intptr_t fs = i;
            while (i < n && s[i] >= '0' && s[i] <= '9') i++;
            if (i == fs) return -1;
          }
          if (i < n && (s[i] == 'e' || s[i] == 'E')) {
            i++;
            if (i < n && (s[i] == '+' || s[i] == '-')) i++;
            intptr_t es = i;
            while (i < n && s[i] >= '0' && s[i] <= '9') i++;
            if (i == es) return -1;
          }
          if (i - start > PA_MAX_NUMBER) return -1;
        }
        return i;
      }

      static int pa_word(pa_st *st, intptr_t i, const char *w, intptr_t k) {
        return i + k <= st->n && memcmp(st->s + i, w, (size_t)k) == 0;
      }

      static intptr_t pa_object(pa_st *st, intptr_t i, intptr_t depth, int emit);
      static intptr_t pa_array(pa_st *st, intptr_t i, intptr_t depth);

      /* Any value at i, checked and skipped (inside arrays). */
      static intptr_t pa_skip(pa_st *st, intptr_t i, intptr_t depth) {
        if (i >= st->n) return -1;
        unsigned char c = st->s[i];
        int flt;
        if (c == '"') return pa_string(st, i, NULL);
        if (c == '{') return pa_object(st, i, depth + 1, 0);
        if (c == '[') return pa_array(st, i, depth + 1);
        if (c == '-' || (c >= '0' && c <= '9')) {
          intptr_t e = pa_number(st, i, &flt);
          if (e < 0 || !flt) return e;
          /* JSON.generate refuses a Float that is not finite (1e999), so an
             array holding one is left to Ruby, which refuses it too */
          char num[PA_MAX_NUMBER + 1];
          memcpy(num, st->s + i, (size_t)(e - i));
          num[e - i] = 0;
          return isfinite(strtod(num, NULL)) ? e : -1;
        }
        if (c == 't') return pa_word(st, i, "true", 4) ? i + 4 : -1;
        if (c == 'f') return pa_word(st, i, "false", 5) ? i + 5 : -1;
        if (c == 'n') return pa_word(st, i, "null", 4) ? i + 4 : -1;
        return -1;
      }

      static intptr_t pa_array(pa_st *st, intptr_t i, intptr_t depth) {
        if (depth > PA_MAX_NESTING) return -1;
        i = pa_ws(st, i + 1);
        if (i < 0) return -1;
        if (i < st->n && st->s[i] == ']') return i + 1;
        for (;;) {
          i = pa_skip(st, i, depth);
          if (i < 0) return -1;
          i = pa_ws(st, i);
          if (i < 0 || i >= st->n) return -1;
          if (st->s[i] == ',') {
            i = pa_ws(st, i + 1);
            if (i < 0 || i >= st->n || st->s[i] == ']') return -1; /* a trailing comma */
            continue;
          }
          if (st->s[i] != ']') return -1;
          return i + 1;
        }
      }

      static uint64_t pa_hash(const char *p, size_t n) {
        uint64_t h = 1469598103934665603ULL;
        for (size_t k = 0; k < n; k++) { h ^= (unsigned char)p[k]; h *= 1099511628211ULL; }
        return h;
      }

      /* A member value of an object being flattened (the key path is set):
         an entry, or the members of a nested object under the path. */
      static intptr_t pa_member(pa_st *st, intptr_t i, intptr_t depth) {
        const unsigned char *s = st->s;
        unsigned char c = s[i];
        intptr_t at, e;
        int flt;
        if (c == '"') {
          if ((at = pa_entry(st, PA_STR)) < 0) return -1;
          size_t v0 = pa_out.len;
          e = pa_string(st, i, &pa_out);
          if (e < 0) return -1;
          size_t vn = pa_out.len - v0;
          if (vn == 5 && memcmp(pa_out.p + v0, "\0null", 5) == 0) { /* Params::NULL: reads as nil */
            pa_out.p[at + 8] = PA_NULL;
            pa_out.len = v0;
            vn = 0;
          }
          pa_put32(pa_out.p + at + 4, (uint32_t)vn);
          return e;
        }
        if (c == '{') return pa_object(st, i, depth + 1, 1);
        if (c == '[') {
          e = pa_array(st, i, depth + 1);
          if (e < 0 || (at = pa_entry(st, PA_ARRAY)) < 0) return -1;
          return pa_value_bytes(at, (const char *)s + i, (size_t)(e - i)) ? e : -1;
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
          e = pa_number(st, i, &flt);
          if (e < 0 || (at = pa_entry(st, flt ? PA_FLOAT : PA_STR)) < 0) return -1;
          if (!flt && e - i == 2 && s[i] == '-' && s[i + 1] == '0') return pa_value_bytes(at, "0", 1) ? e : -1; /* -0 is 0 */
          return pa_value_bytes(at, (const char *)s + i, (size_t)(e - i)) ? e : -1;
        }
        if (c == 't' && pa_word(st, i, "true", 4)) {
          if ((at = pa_entry(st, PA_STR)) < 0) return -1;
          return pa_value_bytes(at, "true", 4) ? i + 4 : -1;
        }
        if (c == 'f' && pa_word(st, i, "false", 5)) {
          if ((at = pa_entry(st, PA_STR)) < 0) return -1;
          return pa_value_bytes(at, "false", 5) ? i + 5 : -1;
        }
        if (c == 'n' && pa_word(st, i, "null", 4)) {
          if ((at = pa_entry(st, PA_NULL)) < 0) return -1;
          return i + 4;
        }
        return -1;
      }

      /* The object at i: checked (emit 0), or flattened into entries under
         the current key path as Params.flatten_json does ("a[b][c]"). */
      static intptr_t pa_object(pa_st *st, intptr_t i, intptr_t depth, int emit) {
        if (depth > PA_MAX_NESTING) return -1;
        const unsigned char *s = st->s; intptr_t n = st->n;
        i = pa_ws(st, i + 1);
        if (i < 0) return -1;
        if (i < n && s[i] == '}') return i + 1;
        intptr_t members = 0;
        size_t mem0 = pa_nmem, keys0 = pa_keys.len, path0 = pa_path.len;
        for (;;) {
          if (i >= n || s[i] != '"') return -1;
          if (st->max_obj > 0) {
            if (++members > st->max_obj) return -1;
            if (--st->keys_left == 0) return -1;
          }
          intptr_t e;
          if (emit) {
            /* the path: "key" at the top (an empty path), else "path[key]" */
            int top = path0 == 0;
            if (!top) { if (!pa_room(&pa_path, 1)) return -1; pa_path.p[pa_path.len++] = '['; }
            size_t k0 = pa_path.len;
            e = pa_string(st, i, &pa_path);
            if (e < 0) return -1;
            size_t kn = pa_path.len - k0;
            /* (a key that is not UTF-8: Params#require cuts keys by
               character, so such a body is left to Ruby) */
            if (!pa_utf8((const unsigned char *)pa_path.p + k0, kn)) return -1;
            if (!top) { if (!pa_room(&pa_path, 1)) return -1; pa_path.p[pa_path.len++] = ']'; }
            i = pa_ws(st, e);
            if (i < 0 || i >= n || s[i] != ':') return -1;
            i = pa_ws(st, i + 1);
            if (i < 0 || i >= n) return -1;
            /* A key repeated in one object: the Ruby Hash keeps the last
               value at the first one's place. Scalars and arrays come out
               the same here (a later entry for the same key wins); when
               either value is an object, they do not, so decline. */
            int obj = s[i] == '{';
            uint64_t h = pa_hash(pa_path.p + k0, kn);
            for (size_t m = mem0; m < pa_nmem; m++) {
              pa_mem *q = &pa_mems[m];
              if (q->h == h && q->len == kn && memcmp(pa_keys.p + q->off, pa_path.p + k0, kn) == 0 && (q->obj || obj)) return -1;
            }
            if (pa_nmem == pa_memcap) {
              size_t c = pa_memcap ? pa_memcap * 2 : 64;
              pa_mem *p = (pa_mem *)realloc(pa_mems, c * sizeof *p);
              if (!p) return -1;
              pa_mems = p; pa_memcap = c;
            }
            if (!pa_room(&pa_keys, kn)) return -1;
            memcpy(pa_keys.p + pa_keys.len, pa_path.p + k0, kn);
            pa_mems[pa_nmem].h = h; pa_mems[pa_nmem].off = pa_keys.len; pa_mems[pa_nmem].len = kn; pa_mems[pa_nmem].obj = obj;
            pa_nmem++;
            pa_keys.len += kn;
            e = pa_member(st, i, depth);
            pa_path.len = path0;
          } else {
            e = pa_string(st, i, NULL);
            if (e < 0) return -1;
            i = pa_ws(st, e);
            if (i < 0 || i >= n || s[i] != ':') return -1;
            i = pa_ws(st, i + 1);
            if (i < 0 || i >= n) return -1;
            e = pa_skip(st, i, depth);
          }
          if (e < 0) return -1;
          i = pa_ws(st, e);
          if (i < 0 || i >= n) return -1;
          if (s[i] == ',') {
            i = pa_ws(st, i + 1);
            if (i < 0) return -1;
            continue;
          }
          if (s[i] != '}') return -1;
          pa_nmem = mem0; pa_keys.len = keys0;
          return i + 1;
        }
      }

      /* ---- application/x-www-form-urlencoded, as Params.parse_query ---- */

      static int pa_hexd(unsigned char c) {
        return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 87 : c >= 'A' && c <= 'F' ? c - 55 : -1;
      }
      /* Params.unescape of s[0, n), onto the end of out. */
      static int pa_unescape(const unsigned char *s, intptr_t n, pa_buf *out) {
        if (!pa_room(out, (size_t)n)) return 0;
        char *o = out->p + out->len;
        intptr_t i = 0; size_t w = 0;
        while (i < n) {
          unsigned char c = s[i];
          if (c == '+') { o[w++] = ' '; i++; }
          else if (c == '%' && i + 2 < n && pa_hexd(s[i + 1]) >= 0 && pa_hexd(s[i + 2]) >= 0) {
            o[w++] = (char)(pa_hexd(s[i + 1]) * 16 + pa_hexd(s[i + 2]));
            i += 3;
          } else { o[w++] = (char)c; i++; }
        }
        out->len += w;
        return 1;
      }
      /* Strict UTF-8: no overlong forms, no surrogates, nothing past U+10FFFF. */
      static int pa_utf8(const unsigned char *s, size_t n) {
        size_t i = 0;
        while (i < n) {
          unsigned char c = s[i];
          if (c < 0x80) { i++; continue; }
          size_t m; uint32_t cp;
          if (c >= 0xC2 && c <= 0xDF) { m = 1; cp = c & 0x1F; }
          else if (c >= 0xE0 && c <= 0xEF) { m = 2; cp = c & 0x0F; }
          else if (c >= 0xF0 && c <= 0xF4) { m = 3; cp = c & 0x07; }
          else return 0;
          if (n - i <= m) return 0;
          for (size_t k = 1; k <= m; k++) {
            if ((s[i + k] & 0xC0) != 0x80) return 0;
            cp = (cp << 6) | (s[i + k] & 0x3F);
          }
          if ((m == 2 && (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF))) || (m == 3 && (cp < 0x10000 || cp > 0x10FFFF))) return 0;
          i += m + 1;
        }
        return 1;
      }
      static int pa_form(pa_st *st, const unsigned char *q, intptr_t n) {
        intptr_t i = 0;
        while (i < n) {
          const unsigned char *amp = memchr(q + i, '&', (size_t)(n - i));
          intptr_t j = amp ? (intptr_t)(amp - q) : n;
          if (j > i) {
            const unsigned char *eq = memchr(q + i, '=', (size_t)(j - i));
            intptr_t ke = eq ? (intptr_t)(eq - q) : j;
            pa_path.len = 0;
            if (!pa_unescape(q + i, ke - i, &pa_path)) return 0;
            if (!pa_utf8((const unsigned char *)pa_path.p, pa_path.len)) return 0; /* (Ruby answers 400) */
            intptr_t at = pa_entry(st, PA_STR);
            if (at < 0) return 0;
            if (eq) {
              size_t v0 = pa_out.len;
              if (!pa_unescape(q + ke + 1, j - ke - 1, &pa_out)) return 0;
              size_t vn = pa_out.len - v0;
              if (vn == 5 && memcmp(pa_out.p + v0, "\0null", 5) == 0) {
                /* Params::NULL_TEXT: a URL never gives nil */
                pa_out.len = v0;
                if (!pa_value_bytes(at, "\xEF\xBF\xBDnull", 7)) return 0;
              } else {
                if (!pa_utf8((const unsigned char *)pa_out.p + v0, vn)) return 0;
                pa_put32(pa_out.p + at + 4, (uint32_t)vn);
              }
            }
          }
          i = j + 1;
        }
        return 1;
      }

      static const char *pa_fail(void) {
        pa_status = -1;
        pa_out.len = 0;
        sp_ffi_bin_len = 0;
        return "";
      }

      /* 0: the last rusp_pa_build gave the arena; -1: it declined (decode
         in Ruby). */
      intptr_t rusp_pa_res(void) { return pa_status; }

      /* The arena for a request: the body (kind 1 urlencoded, 2 JSON, 0
         none) and then the query string, as Params#table merges them.
         max_obj and max_keys are JSON.parse_untrusted's member limits;
         max_entries the most entries Params takes without asking Ruby
         (Params::MAX_PARAMS - 1). */
      const char *rusp_pa_build(const char *body, intptr_t blen, intptr_t kind, const char *qs, intptr_t qlen,
                                intptr_t max_obj, intptr_t max_keys, intptr_t max_entries) {
        pa_shrink(&pa_out); pa_shrink(&pa_path); pa_shrink(&pa_keys);
        pa_nmem = 0;
        if (blen < 0 || qlen < 0 || max_entries < 0) return pa_fail();
        pa_st st;
        st.entries = 0; st.max_entries = max_entries;
        st.max_obj = max_obj; st.keys_left = max_keys > 0 ? max_keys : -1;
        if (kind == 2 && blen > 0) {
          if (max_obj <= 0) return pa_fail(); /* (no member limit: the Ruby decoder) */
          st.s = (const unsigned char *)body; st.n = blen;
          intptr_t i = pa_ws(&st, 0);
          if (i < 0 || i >= blen || st.s[i] != '{') return pa_fail();
          i = pa_object(&st, i, 1, 1);
          if (i < 0) return pa_fail();
          i = pa_ws(&st, i);
          if (i != blen) return pa_fail();
        } else if (kind == 1 && blen > 0) {
          if (!pa_form(&st, (const unsigned char *)body, blen)) return pa_fail();
        }
        if (qlen > 0 && !pa_form(&st, (const unsigned char *)qs, qlen)) return pa_fail();
        if (pa_out.len > 0x3FFFFFFF) return pa_fail();
        pa_status = 0;
        sp_ffi_bin_len = (int)pa_out.len;
        return pa_out.len ? pa_out.p : "";
      }

      /* ---- reading the arena -------------------------------------------- */

      /* The entry at off: its key and value spans, checked against alen.
         Answers the next entry's offset, or -1. */
      static intptr_t pa_at(const unsigned char *a, intptr_t alen, intptr_t off, intptr_t *ko, intptr_t *kn, intptr_t *vo, intptr_t *vn, int *ty) {
        if (off < 0 || off > alen - PA_HDR) return -1;
        int64_t k = pa_get32(a + off), v = pa_get32(a + off + 4);
        if (k > (int64_t)alen - off - PA_HDR || v > (int64_t)alen - off - PA_HDR - k || a[off + 8] > PA_ARRAY) return -1;
        *ko = off + PA_HDR; *kn = (intptr_t)k; *vo = off + PA_HDR + (intptr_t)k; *vn = (intptr_t)v; *ty = a[off + 8];
        return off + PA_HDR + (intptr_t)(k + v);
      }
      static intptr_t pa_pack(intptr_t vo, intptr_t vn, int ty) { return vo | (vn << 30) | ((intptr_t)ty << 60); }

      /* The value of key k (the last entry with that key): its offset, bits
         0-29, its length, bits 30-59, and its type, bits 60-61; -1 none. */
      intptr_t rusp_pa_find(const char *arena, intptr_t alen, const char *k, intptr_t klen) {
        const unsigned char *a = (const unsigned char *)arena;
        intptr_t off = 0, found = -1, ko, kn, vo, vn; int ty;
        if (alen < 0 || alen > 0x3FFFFFFF || klen < 0) return -1;
        while (off < alen) {
          intptr_t next = pa_at(a, alen, off, &ko, &kn, &vo, &vn, &ty);
          if (next < 0) return -1;
          if (kn == klen && memcmp(a + ko, k, (size_t)klen) == 0) found = pa_pack(vo, vn, ty);
          off = next;
        }
        return found;
      }

      /* Params.sub_key: does key a[ko, kn) lie under "p[" (the key ends
         with "]", and the first "]" after the prefix is not right after
         it)? *cut is then the index of that "]" (the sub-key is the key
         after the prefix without it). */
      static int pa_under(const unsigned char *a, intptr_t ko, intptr_t kn, const char *p, intptr_t plen, intptr_t *cut) {
        if (kn < plen + 2 || memcmp(a + ko, p, (size_t)plen) != 0 || a[ko + plen] != '[' || a[ko + kn - 1] != ']') return 0;
        const unsigned char *r = a + ko + plen + 1;
        const unsigned char *c = memchr(r, ']', (size_t)(kn - plen - 1));
        if (!c || c == r) return 0;
        *cut = (intptr_t)(c - r);
        return 1;
      }
      static int pa_sub_is(const unsigned char *a, intptr_t ko, intptr_t kn, intptr_t plen, intptr_t cut, const char *r, intptr_t rlen) {
        const unsigned char *rest = a + ko + plen + 1;
        intptr_t restn = kn - plen - 1;
        if (restn - 1 != rlen) return 0;
        return memcmp(rest, r, (size_t)cut) == 0 && memcmp(rest + cut + 1, r + cut, (size_t)(rlen - cut)) == 0;
      }

      /* The value of sub-key r under prefix p, as params.require(p)[r]
         reads it: the table require builds is keyed by sub-key in the
         order the full keys were first assigned, so among the full keys
         that give r, the one first assigned last wins, with its last value.
         Packed as rusp_pa_find; -1 none. */
      intptr_t rusp_pa_sub_find(const char *arena, intptr_t alen, const char *p, intptr_t plen, const char *r, intptr_t rlen) {
        const unsigned char *a = (const unsigned char *)arena;
        intptr_t off = 0, found = -1, best = -1, ko, kn, vo, vn, cut; int ty;
        if (alen < 0 || alen > 0x3FFFFFFF || plen < 0 || rlen < 0) return -1;
        while (off < alen) {
          intptr_t next = pa_at(a, alen, off, &ko, &kn, &vo, &vn, &ty);
          if (next < 0) return -1;
          if (pa_under(a, ko, kn, p, plen, &cut) && pa_sub_is(a, ko, kn, plen, cut, r, rlen)) {
            /* where this full key was first assigned */
            intptr_t f = 0, o2 = 0, ko2, kn2, vo2, vn2; int ty2;
            while (o2 <= off) {
              intptr_t nx = pa_at(a, alen, o2, &ko2, &kn2, &vo2, &vn2, &ty2);
              if (nx < 0) return -1;
              if (kn2 == kn && memcmp(a + ko2, a + ko, (size_t)kn) == 0) { f = o2; break; }
              o2 = nx;
            }
            if (f >= best) { best = f; found = pa_pack(vo, vn, ty); }
          }
          off = next;
        }
        return found;
      }

      /* 1 when some key lies under prefix p (params.require(p) is not
         empty), else 0. */
      intptr_t rusp_pa_sub_any(const char *arena, intptr_t alen, const char *p, intptr_t plen) {
        const unsigned char *a = (const unsigned char *)arena;
        intptr_t off = 0, ko, kn, vo, vn, cut; int ty;
        if (alen < 0 || alen > 0x3FFFFFFF || plen < 0) return 0;
        while (off < alen) {
          intptr_t next = pa_at(a, alen, off, &ko, &kn, &vo, &vn, &ty);
          if (next < 0) return 0;
          if (pa_under(a, ko, kn, p, plen, &cut)) return 1;
          off = next;
        }
        return 0;
      }

      /* The kind of body a Content-Type value s[off, off + len) names, as
         Request#content_type reads it (the part before ";", stripped): 1
         application/x-www-form-urlencoded, 2 application/json, 3
         multipart/form-data, 0 another; -1 bytes this does not judge
         (non-ASCII, control bytes other than HTAB): ask Ruby. */
      intptr_t rusp_pa_ctype(const char *s, intptr_t off, intptr_t len) {
        if (off < 0 || len < 0) return -1;
        const unsigned char *p = (const unsigned char *)s + off, *e = p + len;
        for (const unsigned char *q = p; q < e; q++) if (*q >= 0x80 || (*q < 32 && *q != 9) || *q == 127) return -1;
        while (p < e && (*p == ' ' || *p == 9)) p++;
        const unsigned char *semi = memchr(p, ';', (size_t)(e - p));
        if (semi) e = semi;
        while (e > p && (e[-1] == ' ' || e[-1] == 9)) e--;
        size_t n = (size_t)(e - p);
        if (n == 33 && memcmp(p, "application/x-www-form-urlencoded", 33) == 0) return 1;
        if (n == 16 && memcmp(p, "application/json", 16) == 0) return 2;
        if (n == 19 && memcmp(p, "multipart/form-data", 19) == 0) return 3;
        return 0;
      }
    C

    ffi_func :rusp_pa_build, [:str, :long, :long, :str, :long, :long, :long, :long], :binstr
    ffi_func :rusp_pa_res, [], :long
    ffi_func :rusp_pa_find, [:str, :long, :str, :long], :long
    ffi_func :rusp_pa_sub_find, [:str, :long, :str, :long, :str, :long], :long
    ffi_func :rusp_pa_sub_any, [:str, :long, :str, :long], :long
    ffi_func :rusp_pa_ctype, [:str, :long, :long], :long
  end

  # Request parameters: path params, query string and form/JSON body merged
  # into one flat String => String table. Keys may be given as Symbols or
  # Strings. Bracketed keys (`post[title]`) are reached with
  # `params.require(:post)`.
  #
  # A JSON or urlencoded body and the query string are decoded by C
  # (ParamsNative) into an arena on first read, and `[]`, `key?`, `fetch`,
  # `require` and `permit` read single values out of it. Anything that
  # needs the whole table (`each`, `to_h`, `[]=`, ...) builds it in Ruby,
  # as it always did; both give the same values.
  class Params
    # @rbs @table: Hash[String, String]?
    # @rbs @request: Rusp::Request?
    # @rbs @route_params: Hash[String, String]
    # @rbs @file_keys: Array[String]?
    # @rbs @file_vals: Array[Rusp::UploadedFile]?
    # @rbs @permitted: bool
    # @rbs @arena: String?
    # @rbs @arena_state: Integer
    # @rbs @prefix: String?
    # @rbs @parent: Rusp::Params?

    #: () -> Hash[String, String]
    def self.typed_empty
      t = { "" => "" }
      t.delete("")
      t
    end

    # Never written to: Params.table copies it.
    EMPTY_TABLE = Params.typed_empty

    # A fresh, typed String => String table. (A copy of an empty typed
    # table: building one from a literal and deleting its key hashed and
    # stored a String twice, for every table.)
    #: () -> Hash[String, String]
    def self.table
      EMPTY_TABLE.dup
    end

    # The route params of a route without dynamic segments. Shared and
    # never written to: Params#table copies it before anything can.
    NONE = Params.table

    # Built lazily: an action that never reads params never pays for
    # parsing the query string or body.
    # (nil route params mean none; the framework passes NONE, which keeps
    # the table typed.)
    #: (Rusp::Request?, Hash[String, String]?) -> void
    def initialize(request, route_params)
      @request = request
      @route_params = route_params.nil? ? NONE : route_params
      @table = nil
      @file_keys = nil
      @file_vals = nil
      @permitted = false
      @arena = nil
      @arena_state = 0 # 0 not built yet, 1 built, -1 none (decoded in Ruby)
      @prefix = nil
      @parent = nil
    end

    # The uploads of params that have none (a JSON or urlencoded body).
    # Shared and never written to.
    #: () -> Array[String]
    def self.typed_no_keys
      a = [""]
      a.pop
      a
    end

    #: () -> Array[Rusp::UploadedFile]
    def self.typed_no_files
      a = [UploadedFile.new("", "", "", nil, nil, 0)]
      a.pop
      a
    end

    NO_FILE_KEYS = Params.typed_no_keys
    @@no_file_vals = nil # (made on first use: UploadedFile is defined after this file)

    #: () -> Array[Rusp::UploadedFile]
    def self.no_file_vals
      v = @@no_file_vals
      return v if v
      v = Params.typed_no_files
      @@no_file_vals = v
      v
    end

    # The C-decoded body and query string (see ParamsNative), built on
    # first read; nil when C declined or there is nothing to decode (the
    # Ruby table answers then).
    #: () -> String?
    def arena
      return @arena if @arena_state == 1
      return nil if @arena_state < 0
      @arena_state = -1
      r = @request
      return nil if r.nil? || Native::INTERPRETED || !@parent.nil?
      body = r.body
      qs = r.query_string
      kind = 0
      unless body.empty?
        kind = r.rusp_body_kind
        return nil if kind == 3 # multipart: fields and files, in Ruby
        kind = 0 if kind != 1 && kind != 2 # another type: its body is not params
      end
      if kind == 0 && qs.empty?
        @arena_state = -2 # nothing but path params
        return nil
      end
      bl = body.bytesize
      ql = qs.bytesize
      mo = JSON::UNTRUSTED_MAX_OBJECT_KEYS
      mk = JSON::UNTRUSTED_MAX_KEYS
      me = MAX_PARAMS - 1
      a = ParamsNative.rusp_pa_build(body, bl, kind, qs, ql, mo, mk, me)
      return nil if ParamsNative.rusp_pa_res != 0
      @arena = a
      @arena_state = 1
      a
    end

    # One field of an urlencoded body (`_method`), as
    # parse_query(body, table)[key] answers it, without the table.
    #: (String, String) -> String?
    def self.form_value(body, key)
      unless Native::INTERPRETED
        bl = body.bytesize
        me = MAX_PARAMS - 1
        a = ParamsNative.rusp_pa_build(body, bl, 1, "", 0, 0, 0, me)
        if ParamsNative.rusp_pa_res == 0
          al = a.bytesize
          kl = key.bytesize
          p = ParamsNative.rusp_pa_find(a, al, key, kl)
          return p < 0 ? nil : Params.arena_value(a, p)
        end
      end
      Params.parse_query(body, Params.table)[key]
    end

    # A value the arena packs (rusp_pa_find): the String the Ruby decoder
    # stores for it.
    #: (String, Integer) -> String
    def self.arena_value(a, packed)
      ty = packed >> 60
      return NULL if ty == 1
      v = a.byteslice(packed & 0x3FFFFFFF, (packed >> 30) & 0x3FFFFFFF).to_s
      v.force_encoding(Encoding::UTF_8)
      return v if ty == 0
      return "#{v.to_f}" if ty == 2 # a JSON number with a fraction: the String of its Float
      JSON.generate(JSON.parse(v)).to_s # a JSON array: its text, as flatten_json writes it
    end

    # The table's value for k (the JSON-null marker included), or nil:
    # read from the arena when there is one, without building the table.
    #: (String) -> String?
    def lookup(k)
      t = @table
      return t[k] if t
      a = arena
      if a.nil?
        return route_value(k) if @arena_state == -2
        return table[k]
      end
      al = a.bytesize
      kl = k.bytesize
      pre = @prefix
      if pre
        pl = pre.bytesize
        p = ParamsNative.rusp_pa_sub_find(a, al, pre, pl, k, kl)
        return p < 0 ? nil : Params.arena_value(a, p)
      end
      rv = route_value(k) # (path params win: merged last)
      return rv if rv
      p = ParamsNative.rusp_pa_find(a, al, k, kl)
      p < 0 ? nil : Params.arena_value(a, p)
    end

    # The path params: the router's Hash, or the request's (made from the
    # matched offsets, Request#path_params) when the router left them there.
    #: () -> Hash[String, String]
    def route_table
      rp = @route_params
      return rp unless rp.equal?(NONE)
      r = @request
      return rp if r.nil?
      h = r.path_params
      h.nil? ? rp : h
    end

    # One path param, without making their Hash.
    #: (String) -> String?
    def route_value(k)
      rp = @route_params
      return rp[k] unless rp.equal?(NONE)
      r = @request
      r.nil? ? nil : r.rusp_path_param(k)
    end

    #: () -> bool
    def route_keys_plain?
      rp = @route_params
      return Params.plain_keys?(rp) unless rp.equal?(NONE)
      r = @request
      r.nil? || r.rusp_path_keys_plain?
    end

    # params.require(:post) over the arena: the parent's arena under a
    # prefix, nothing copied.
    #: (Rusp::Params, String, String) -> void
    def adopt_view(parent, a, prefix)
      @parent = parent
      @arena = a
      @arena_state = 1
      @prefix = prefix
      @file_keys = NO_FILE_KEYS
      @file_vals = Params.no_file_vals
    end

    # Could a path param lie under a require prefix? (Route segment names
    # hold no "[": then the arena alone answers a view.)
    #: (Hash[String, String]) -> bool
    def self.plain_keys?(rp)
      return true if rp.empty?
      rp.each_key { |k| return false if k.include?("[") }
      true
    end

    # Strong parameters: only the result of `permit` (or a
    # table marked with `permit!`) may be mass-assigned to a record
    # (`Model.new(params.require(:user))` raises ForbiddenAttributesError,
    # so a client cannot write `admin`, `id` or `type` by adding fields).
    #: () -> bool
    def permitted?
      @permitted
    end

    # Every key may be assigned (only for tables the app built itself).
    def permit!
      @permitted = true
      self
    end

    # Params over a table from elsewhere (a WebSocket message, a live
    # view event). The entries are copied into a typed String => String
    # table: an untyped Hash reaching @table would make every request's
    # params a boxed, dynamically dispatched Hash.
    def self.wrap(table)
      t = Params.table
      ks = table.keys
      i = 0
      while i < ks.size
        k = ks[i]
        t["#{k}"] = "#{table[k]}" # interpolation: always a String
        i += 1
      end
      p = Params.new(nil, NONE)
      p.replace_table(t)
      p
    end

    #: (Hash[String, String]) -> void
    def replace_table(t)
      @table = t
    end

    #: () -> Hash[String, String]
    def table
      t = @table
      return t if t
      pa = @parent
      if pa
        t = Params.sub_table(pa.table, @prefix.to_s + "[")
        @table = t
        return t
      end
      r = @request
      rp = route_table
      # Only path params: use their table as is, no copy.
      if !rp.equal?(NONE) && (r.nil? || (r.body.empty? && r.query_string.empty?))
        @table = rp
        return rp
      end
      t = Params.table
      if r
        body = r.body
        unless body.empty?
          ct = r.content_type
          if ct == "application/x-www-form-urlencoded"
            Params.parse_query(body, t)
          elsif ct == "application/json"
            Params.merge_json(body, t)
          elsif ct == "multipart/form-data"
            t.merge!(r.multipart.fields)
          end
        end
        Params.parse_query(r.query_string, t) unless r.query_string.empty?
      end
      t.merge!(rp) unless rp.empty?
      @table = t
      t
    end

    # Parameters one request may carry (query + body), capped: Spinel's
    # String hash is not
    # seeded, so a request of colliding keys (easy to make) would cost a
    # walk of the whole cluster per key -- quadratic (hash flooding).
    MAX_PARAMS = (ENV["RUSP_MAX_PARAMS"] || "1000").to_i

    # A form or query value that decodes to exactly NULL (the JSON-null
    # marker) is kept as this instead: only a JSON body may produce nil,
    # never a URL (find_by(token: params[:t]) with ?t=%00null would match
    # the rows whose token IS NULL).
    NULL_TEXT = "\uFFFDnull"

    #: (String, Hash[String, String]) -> void
    def self.merge_json(body, table)
      data = JSON.parse_untrusted(body)
      Params.flatten_json(data, "", table) if data.is_a?(Hash)
    rescue JSON::ParserError
      raise BadRequest, "malformed JSON body"
    end

    # JSON `null` in a request body. The table holds Strings only (a typed
    # String => String table drops anything else), so null is kept as this
    # marker: `params[:x]` answers nil for it and mass assignment writes nil.
    # (A form field cannot be null; a NUL byte followed by
    # "null" sent by hand also reads as nil.)
    NULL = "\u0000null"

    #: (untyped) -> bool
    def self.null?(v)
      return false unless v.is_a?(String)
      t = v.to_s # (a String now: the byte tests below, not a comparison of two untyped values)
      t.bytesize == 5 && t.getbyte(0) == 0 && t == NULL
    end

    #: (untyped) -> String?
    def [](key)
      v = lookup(Params.key_s(key))
      v.nil? || v == NULL ? nil : v
    end

    # Symbol#name is the Symbol's own frozen String: no allocation.
    #: (untyped) -> String
    def self.key_s(key)
      return key if key.is_a?(String) # a tag test; `to_s` dispatched on the class
      key.is_a?(Symbol) ? key.name : key.to_s
    end

    #: (untyped, String) -> String
    def []=(key, value)
      table[Params.key_s(key)] = value
    end

    # params.fetch(:contact, {}) : the nested params when
    # the request has contact[...] (a value for a plain key), else the
    # default, a Hash default as Params (so .permit works on it).
    def fetch(key, default = nil)
      k = Params.key_s(key)
      v = lookup(k)
      return (v == NULL ? nil : v) if v
      begin
        return require_key(key)
      rescue ParameterMissing
        nil
      end
      raise ParameterMissing, "param is missing or the value is empty: #{k}" if default.nil?
      default.is_a?(Hash) ? Params.wrap(default) : default
    end

    #: (untyped) -> bool
    def key?(key)
      !lookup(Params.key_s(key)).nil?
    end
    alias has_key? key?
    alias include? key?

    def empty?
      table.empty?
    end

    def size
      table.size
    end

    def each(&block)
      table.each(&block)
    end

    def keys
      table.keys
    end

    # params.expect(:id) -> params[:id], refused (400) when missing;
    # params.expect(post: [:title, :body]) -> params.require(:post).permit(:title, :body).
    def expect(*keys, **nested)
      unless nested.empty?
        k = nested.keys.first
        return require_key(k).permit(*nested[k].to_a)
      end
      v = self[keys.first]
      raise ParameterMissing, "param is missing or the value is empty: #{keys.first}" if v.nil? || v.to_s.empty?
      v
    end

    # params.require(:post) -> the `post[...]` keys, unwrapped
    # ("post[title]" -> "title", "post[photos][]" -> "photos[]"), files included.
    def require(key)
      require_key(key)
    end

    # (expect calls this one: a bare `require(k)` reads as loading a file.)
    def require_key(key)
      name = Params.key_s(key)
      if @table.nil? && @prefix.nil? && route_keys_plain?
        a = arena
        if a
          al = a.bytesize
          nl = name.bytesize
          raise ParameterMissing, "param is missing or the value is empty: #{key}" if ParamsNative.rusp_pa_sub_any(a, al, name, nl) != 1
          v = Params.new(nil, NONE)
          v.adopt_view(self, a, name)
          return v
        end
      end
      prefix = name + "["
      sub = Params.sub_table(table, prefix)
      fk = file_keys
      fv = file_vals
      skeys = [""]
      skeys.pop
      svals = fv.first(0)
      fk.each_with_index do |k, i|
        rel = Params.sub_key(k, prefix)
        next if rel.nil?
        skeys << rel
        svals << fv[i]
      end
      raise ParameterMissing, "param is missing or the value is empty: #{key}" if sub.empty? && skeys.empty?
      p = Params.new(nil, NONE)
      p.replace_table(sub) # (a fresh table of Strings: no copy needed)
      p.replace_files(skeys, svals)
      p
    end

    # The entries of t under prefix ("post["), keyed by sub-key.
    #: (Hash[String, String], String) -> Hash[String, String]
    def self.sub_table(t, prefix)
      sub = Params.table
      t.each do |k, v|
        rel = Params.sub_key(k, prefix)
        sub[rel] = v if rel
      end
      sub
    end

    #: (String, String) -> String?
    def self.sub_key(k, prefix)
      return nil unless k.start_with?(prefix) && k.end_with?("]")
      rest = k[prefix.length..].to_s
      close = rest.index("]")
      return nil if close.nil? || close == 0
      rest[0, close].to_s + rest[(close + 1)..].to_s
    end

    # params.permit(:title, :body) -> only those keys (and files).
    def permit(*keys)
      out = Params.table
      if @table.nil? && !arena.nil?
        # One value per name, read out of the arena; the names are the
        # Symbols' own Strings.
        keys.each do |key|
          s = Params.key_s(key)
          v = lookup(s)
          out[s] = v unless v.nil?
        end
        p = Params.new(nil, NONE)
        p.replace_table(out)
        p.replace_files(NO_FILE_KEYS, Params.no_file_vals)
        p.permit!
        return p
      end
      names = keys.map(&:to_s)
      names.each do |s|
        out[s] = table[s] if table.key?(s)
      end
      okeys = [""]
      okeys.pop
      ovals = file_vals.first(0)
      file_keys.each_with_index do |k, i|
        base = k.delete_suffix("[]")
        next unless names.include?(base)
        okeys << k
        ovals << file_vals[i]
      end
      p = Params.new(nil, NONE)
      p.replace_table(out) # (a fresh table of Strings: no copy needed)
      p.replace_files(okeys, ovals)
      p.permit!
      p
    end

    # ---- uploaded files (multipart/form-data) ------------------------------------

    #: () -> Array[String]
    def file_keys
      k = @file_keys
      return k if k
      load_files
      @file_keys.to_a
    end

    #: () -> Array[Rusp::UploadedFile]
    def file_vals
      v = @file_vals
      return v if v
      load_files
      @file_vals.to_a
    end

    #: () -> void
    def load_files
      keys = [""]
      keys.pop
      vals = [UploadedFile.new("", "", "", nil, nil, 0)]
      vals.pop
      r = @request
      if r && !r.body.empty? && r.multipart?
        r.multipart.files.each do |f|
          keys << f.field_name
          vals << f
        end
      end
      @file_keys = keys
      @file_vals = vals
    end

    #: (Array[String], Array[Rusp::UploadedFile]) -> void
    def replace_files(keys, vals)
      @file_keys = keys
      @file_vals = vals
    end

    # params.file(:avatar) / params.require(:user).file(:avatar): the
    # upload for that field (the first one, for multiple inputs), or nil.
    #: (untyped) -> Rusp::UploadedFile?
    def file(key)
      k = Params.key_s(key)
      fk = file_keys
      fv = file_vals
      fk.each_with_index do |name, i|
        return fv[i] if name == k || name == k + "[]"
      end
      nil
    end

    # Every upload for a field: params.require(:post).files(:photos)
    # (the form names the input "post[photos][]" with `multiple`).
    #: (untyped) -> Array[Rusp::UploadedFile]
    def files(key)
      k = Params.key_s(key)
      fk = file_keys
      fv = file_vals
      out = fv.first(0)
      fk.each_with_index { |name, i| out << fv[i] if name == k || name == k + "[]" }
      out
    end

    #: () -> bool
    def files?
      !file_keys.empty?
    end

    def slice(*keys)
      permit(*keys)
    end

    # The permitted entries as a Hash. Unpermitted params refuse
    # (ForbiddenAttributesError, a 400): `Model.new(params.require(:user).to_h)`
    # used to hand every field the client sent -- admin, id, type -- to
    # mass assignment, which checks only Params. to_unsafe_h says it is meant.
    #: () -> Hash[String, String]
    def to_h
      raise ForbiddenAttributesError, "unable to convert unpermitted parameters to a Hash: use permit(...) or to_unsafe_h" unless @permitted
      table
    end

    #: () -> Hash[String, String]
    def to_unsafe_h
      table
    end

    def merge!(other)
      t = table
      other.each { |k, v| t[k.to_s] = v.to_s }
      self
    end

    def inspect
      table.inspect
    end
    alias to_s inspect

    # (A byte test, not a regexp: a method that matches one saves and
    # restores the match registers on every call.)
    #: (Integer) -> bool
    def self.hex?(c)
      (c >= 48 && c <= 57) || (c >= 97 && c <= 102) || (c >= 65 && c <= 70)
    end

    def self.unescape(s0)
      s = s0.b # bytes: the input need not be valid UTF-8
      return s.force_encoding(Encoding::UTF_8) unless s.include?("%") || s.include?("+")
      out = "".b
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i)
        if c == 43 # '+'
          out << " "
          i += 1
        elsif c == 37 && i + 2 < n # '%'
          if Params.hex?(s.getbyte(i + 1)) && Params.hex?(s.getbyte(i + 2))
            out << s.byteslice(i + 1, 2).to_i(16).chr
            i += 3
          else
            out << "%"
            i += 1
          end
        else
          out << c.chr
          i += 1
        end
      end
      out.force_encoding(Encoding::UTF_8)
    end

    # {"post": {"title": "x"}} -> "post[title]" = "x", so params.require
    # works the same for JSON bodies as for forms. Scalars become Strings;
    # arrays stay JSON text.
    #: (untyped, String, Hash[String, String]) -> void
    def self.flatten_json(h, prefix, table)
      # (narrowed here: `each` on a value of no known class has every
      # program `each` as a candidate)
      return nil unless h.is_a?(Hash)
      h.each do |k, v|
        key = prefix.empty? ? "#{k}" : "#{prefix}[#{k}]"
        raise BadRequest, "too many parameters (limit #{MAX_PARAMS}; RUSP_MAX_PARAMS)" if table.size >= MAX_PARAMS
        if v.is_a?(Hash)
          Params.flatten_json(v, key, table)
        elsif v.nil?
          table[key] = NULL
        elsif v.is_a?(Array)
          table[key] = JSON.generate(v).to_s
        else
          table[key] = "#{v}" # interpolation: a String whatever v is
        end
      end
    end

    # Percent-encoding for path segments and query values.
    #: (String) -> String
    def self.escape(s)
      s.gsub(/[^A-Za-z0-9\-._~]/) { |c| c.bytes.map { |b| "%%%02X" % b }.join }
    end

    # Every value of a repeated field, in order (`user_ids[]=1&user_ids[]=2`
    # -> ["1", "2"]): params[:user_ids] as an Array. The
    # table keeps one value per name, so the form body (urlencoded) and the
    # query string are read again for the whole list.
    #: (untyped) -> Array[String]
    def values(key)
      k = Params.key_s(key)
      out = [""]
      out.clear
      r = @request
      if r.nil?
        Params.push_strings(out, self[k + "[]"] || self[k])
        return out
      end
      Params.collect_values(r.body, k, out) if r.content_type == "application/x-www-form-urlencoded" && !r.body.empty?
      Params.push_strings(out, self[k + "[]"] || self[k]) if r.content_type == "multipart/form-data" && out.empty?
      Params.collect_values(r.query_string, k, out) unless r.query_string.empty?
      out
    end

    # The String values of a param (one, or a list's) onto out: out stays an
    # Array[String] whatever else the table holds.
    #: (Array[String], untyped) -> void
    def self.push_strings(out, v)
      if v.is_a?(String)
        out << v
      elsif v.is_a?(Array)
        v.each { |x| out << x if x.is_a?(String) }
      end
    end

    #: (String, String, Array[String]) -> void
    def self.collect_values(qs, k, out)
      a = k + "[]"
      qs.b.split("&").each do |pair|
        eq = pair.index("=")
        next if eq.nil?
        name = unescape(pair[0, eq].to_s)
        next unless name == a || name == k
        v = unescape(pair[(eq + 1)..] || "")
        out << v if v.valid_encoding?
      end
    end

    #: (String, Hash[String, String]) -> Hash[String, String]
    def self.parse_query(qs, into)
      return into if qs.nil? || qs.empty?
      # Walked as bytes by offset (String methods raise on invalid UTF-8,
      # which a client may send raw): one slice per name and value and no
      # copy of a part with nothing escaped. Names or values that do not
      # decode to UTF-8 are refused: a 400, not a 500 later on.
      b = qs.b
      n = b.bytesize
      i = 0
      while i < n
        j = b.byteindex("&", i) || n
        if j > i
          raise BadRequest, "too many parameters (limit #{MAX_PARAMS}; RUSP_MAX_PARAMS)" if into.size >= MAX_PARAMS
          eq = b.byteindex("=", i)
          eq = nil if eq && eq >= j
          k = ""
          v = ""
          if eq
            k = Params.unescape_part(b, i, eq - i)
            v = Params.unescape_part(b, eq + 1, j - eq - 1)
            v = NULL_TEXT if v == NULL
          else
            k = Params.unescape_part(b, i, j - i)
          end
          raise BadRequest, "invalid UTF-8 in parameters" unless k.valid_encoding? && v.valid_encoding?
          into[k.freeze] = v # (a frozen key: the table does not copy it)
        end
        i = j + 1
      end
      into
    end

    # b[off, n] unescaped (as unescape), as a String of its own.
    #: (String, Integer, Integer) -> String
    def self.unescape_part(b, off, n)
      part = b.byteslice(off, n).to_s
      return unescape(part) if part.include?("%") || part.include?("+")
      part.force_encoding(Encoding::UTF_8)
    end
  end
end
