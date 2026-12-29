# Rusp::Image -- the image work behind attachment variants, in C inside
# the binary: decode PNG (every colour type and bit depth, interlaced),
# JPEG (baseline and progressive; EXIF orientation applied), GIF (first
# frame) and lossless WebP; fit within a box (area averaging, never
# enlarged); encode PNG, JPEG, GIF or lossless WebP. No external tool, no
# system image library: libc only.
#
#   Rusp::Image.resize(bytes, 400, 400, "webp")  # => encoded bytes, or nil
#   Rusp::Image.size(bytes)                      # => [width, height], or nil
#
# Uploads are untrusted: every read is bounds-checked, images are limited
# to 16384 pixels a side and 50 megapixels, and anything malformed or
# unsupported (lossy WebP, arithmetic-coded or 12-bit JPEG) answers nil.
# A JPEG is decoded at 1/2, 1/4 or 1/8 of its size when the target box
# allows (the DCT does the first shrink), so a phone photo becomes a
# thumbnail in tens of milliseconds.
module Rusp
  module Image
    ffi_source <<-C
      /* Rusp::Image -- decode PNG, JPEG, GIF and WebP (lossless), resize, and
         encode PNG, JPEG, GIF or WebP (lossless). Pure C over libc: no zlib, no
         system image framework, no external tool.

         Every input is hostile (an upload): every read is bounds-checked, an
         image may have at most FI_MAX_PIXELS pixels and FI_MAX_DIM per side,
         and a truncated or malformed file decodes to failure, never past a
         buffer. */
      #include <stdint.h>
      #include <stdlib.h>
      #include <string.h>

      #define FI_MAX_DIM 16384
      #define FI_MAX_PIXELS ((intptr_t)50000000)

      typedef struct { int w, h; uint8_t *px; } fi_img; /* RGBA, 8 bits per channel */

      #if defined(__GNUC__)
      #define FI_TLS __thread
      #else
      #define FI_TLS
      #endif

      /* Memory budget of one call (decode + resize + encode): a small file
         can describe a huge image -- a 389 KB PNG asked for 577 MB, 1.3 GB
         with a large target box -- so the large buffers are charged against
         a per-call allowance (Image.max_memory, RUSP_IMAGE_MAX_MB, default
         512 MB) and a call that would pass it fails (no image). */
      static intptr_t fi_budget_max = ((intptr_t)512) * 1024 * 1024;
      static FI_TLS intptr_t fi_budget_used = 0;
      static int fi_charge(size_t a, size_t b) {
        if (a > ((size_t)-1) / b) return 0;
        size_t bytes = a * b;
        if (bytes > (size_t)(fi_budget_max - fi_budget_used)) return 0;
        fi_budget_used += (intptr_t)bytes;
        return 1;
      }

      static void *fi_alloc(size_t a, size_t b) {
        if (a == 0 || b == 0) return calloc(1, 1);
        if (a > ((size_t)-1) / b || !fi_charge(a, b)) return NULL;
        return malloc(a * b);
      }

      static void *fi_zalloc(size_t a, size_t b) {
        if (a == 0 || b == 0) return calloc(1, 1);
        if (a > ((size_t)-1) / b || !fi_charge(a, b)) return NULL;
        return calloc(a, b);
      }

      static int fi_dims_ok(intptr_t w, intptr_t h) {
        return w > 0 && h > 0 && w <= FI_MAX_DIM && h <= FI_MAX_DIM && w * h <= FI_MAX_PIXELS;
      }

      static int fi_img_new(fi_img *im, int w, int h) {
        im->w = w; im->h = h; im->px = NULL;
        if (!fi_dims_ok(w, h)) return 0;
        im->px = (uint8_t *)fi_zalloc((size_t)w * (size_t)h, 4);
        return im->px != NULL;
      }

      static uint32_t fi_be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
      static uint32_t fi_be16(const uint8_t *p) { return (uint32_t)p[0] << 8 | p[1]; }
      static uint32_t fi_le16(const uint8_t *p) { return (uint32_t)p[1] << 8 | p[0]; }
      static uint32_t fi_le32(const uint8_t *p) { return (uint32_t)p[3] << 24 | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 | p[0]; }

      /* ---- growable output buffer ------------------------------------------------ */

      typedef struct { uint8_t *p; size_t n, cap; int err; } fi_buf;

      static int fi_reserve(fi_buf *b, size_t more) {
        if (b->err) return 0;
        if (b->n + more <= b->cap) return 1;
        size_t c = b->cap ? b->cap : 4096;
        while (c < b->n + more) {
          if (c > ((size_t)1 << 40)) { b->err = 1; return 0; }
          c *= 2;
        }
        uint8_t *q = (uint8_t *)realloc(b->p, c);
        if (!q) { b->err = 1; return 0; }
        b->p = q; b->cap = c;
        return 1;
      }
      static void fi_put(fi_buf *b, int c) { if (fi_reserve(b, 1)) b->p[b->n++] = (uint8_t)c; }
      static void fi_putn(fi_buf *b, const void *s, size_t n) { if (fi_reserve(b, n)) { memcpy(b->p + b->n, s, n); b->n += n; } }
      static void fi_put_be32(fi_buf *b, uint32_t v) { fi_put(b, v >> 24); fi_put(b, v >> 16); fi_put(b, v >> 8); fi_put(b, v); }
      static void fi_put_le16(fi_buf *b, uint32_t v) { fi_put(b, v); fi_put(b, v >> 8); }
      static void fi_put_le32(fi_buf *b, uint32_t v) { fi_put(b, v); fi_put(b, v >> 8); fi_put(b, v >> 16); fi_put(b, v >> 24); }
      static void fi_put_be16(fi_buf *b, uint32_t v) { fi_put(b, v >> 8); fi_put(b, v); }

      /* LSB-first bit writer (deflate, VP8L, GIF LZW). */
      typedef struct { fi_buf *b; uint64_t acc; int n; } fi_lsbw;
      static void fi_lsb_put(fi_lsbw *w, uint32_t bits, int n) {
        if (n <= 0) return;
        w->acc |= (uint64_t)(bits & ((n >= 32) ? 0xffffffffu : ((1u << n) - 1))) << w->n;
        w->n += n;
        while (w->n >= 8) { fi_put(w->b, (int)(w->acc & 255)); w->acc >>= 8; w->n -= 8; }
      }
      static void fi_lsb_flush(fi_lsbw *w) { if (w->n > 0) { fi_put(w->b, (int)(w->acc & 255)); } w->acc = 0; w->n = 0; }

      static uint32_t fi_rev(uint32_t code, int len) {
        uint32_t r = 0;
        for (int i = 0; i < len; i++) { r = (r << 1) | (code & 1); code >>= 1; }
        return r;
      }

      /* ---- Huffman code lengths (encoders) ---------------------------------------
         Lengths for symbols with nonzero frequency, at most maxlen bits (a
         Huffman tree, then over-long codes shortened the way miniz does). */
      static void fi_huff_lengths(const uint32_t *freq, int n, int maxlen, uint8_t *lens) {
        int sym[320], m = 0;
        uint32_t w[640]; int parent[640];
        memset(lens, 0, (size_t)n);
        for (int i = 0; i < n; i++) if (freq[i]) sym[m++] = i;
        if (m == 0) return;
        if (m == 1) { lens[sym[0]] = 1; return; }
        /* sort ascending by frequency (insertion sort; n <= 320) */
        for (int i = 1; i < m; i++) {
          int s = sym[i], j = i - 1;
          while (j >= 0 && freq[sym[j]] > freq[s]) { sym[j + 1] = sym[j]; j--; }
          sym[j + 1] = s;
        }
        for (int i = 0; i < m; i++) w[i] = freq[sym[i]];
        /* two-queue merge: leaves 0..m-1, internal nodes m.. in creation order */
        int li = 0, ni = m, nn = m;
        for (int k = 0; k < m - 1; k++) {
          int a, b;
          if (li < m && (ni >= nn || w[li] <= w[ni])) a = li++; else a = ni++;
          if (li < m && (ni >= nn || w[li] <= w[ni])) b = li++; else b = ni++;
          w[nn] = w[a] + w[b];
          parent[a] = nn; parent[b] = nn;
          nn++;
        }
        int depth[640];
        depth[nn - 1] = 0;
        for (int i = nn - 2; i >= 0; i--) depth[i] = depth[parent[i]] + 1;
        int num[64]; memset(num, 0, sizeof num);
        for (int i = 0; i < m; i++) { int d = depth[i]; if (d > 63) d = 63; num[d]++; }
        for (int i = maxlen + 1; i < 64; i++) { num[maxlen] += num[i]; num[i] = 0; }
        uint32_t total = 0;
        for (int i = 1; i <= maxlen; i++) total += (uint32_t)num[i] << (maxlen - i);
        while (total != (1u << maxlen)) {
          num[maxlen]--;
          for (int i = maxlen - 1; i > 0; i--) if (num[i]) { num[i]--; num[i + 1] += 2; break; }
          total--;
        }
        /* most frequent symbols (end of the sorted list) get the shortest codes */
        int k = m - 1;
        for (int len = 1; len <= maxlen; len++)
          for (int c = 0; c < num[len]; c++) lens[sym[k--]] = (uint8_t)len;
      }

      /* Canonical codes (bit-reversed for LSB-first writers when rev). */
      static void fi_huff_codes(const uint8_t *lens, int n, uint16_t *codes, int rev) {
        int cnt[17] = {0}; uint32_t next[17];
        for (int i = 0; i < n; i++) cnt[lens[i]]++;
        cnt[0] = 0;
        uint32_t code = 0;
        for (int l = 1; l <= 16; l++) { code = (code + (uint32_t)cnt[l - 1]) << 1; next[l] = code; }
        for (int i = 0; i < n; i++) {
          int l = lens[i];
          codes[i] = 0;
          if (l) { uint32_t c = next[l]++; codes[i] = (uint16_t)(rev ? fi_rev(c, l) : c); }
        }
      }

      /* ============================================================================
         Inflate (RFC 1950/1951)
         ========================================================================== */

      typedef struct { uint16_t fast[1024]; uint16_t count[16]; uint16_t sym[2400]; } fi_zh; /* sym: up to VP8L's 280 + 2048 */

      typedef struct {
        const uint8_t *p; size_t n, pos; uint64_t buf; int cnt; int over;
      } fi_zr;

      static void fi_zfill(fi_zr *z) {
        while (z->cnt <= 56) {
          uint64_t b = 0;
          if (z->pos < z->n) b = z->p[z->pos]; else z->over++;
          z->pos++;
          z->buf |= b << z->cnt;
          z->cnt += 8;
        }
      }
      static uint32_t fi_zbits(fi_zr *z, int n) {
        if (z->cnt < n) fi_zfill(z);
        uint32_t v = (uint32_t)(z->buf & ((1ull << n) - 1));
        z->buf >>= n; z->cnt -= n;
        return v;
      }

      static int fi_zbuild(fi_zh *h, const uint8_t *lens, int n) {
        uint16_t offs[16];
        memset(h->count, 0, sizeof h->count);
        memset(h->fast, 0, sizeof h->fast);
        for (int i = 0; i < n; i++) h->count[lens[i]]++;
        h->count[0] = 0;
        int left = 1;
        for (int l = 1; l < 16; l++) { left <<= 1; left -= h->count[l]; if (left < 0) return 0; }
        offs[1] = 0;
        for (int l = 1; l < 15; l++) offs[l + 1] = (uint16_t)(offs[l] + h->count[l]);
        for (int i = 0; i < n; i++) if (lens[i]) h->sym[offs[lens[i]]++] = (uint16_t)i;
        uint32_t code = 0; int k = 0;
        for (int l = 1; l < 16; l++) {
          for (int c = 0; c < h->count[l]; c++) {
            int s = h->sym[k++];
            if (l <= 10) {
              uint32_t r = fi_rev(code, l);
              for (uint32_t j = r; j < 1024; j += 1u << l) h->fast[j] = (uint16_t)(s | (l << 12));
            }
            code++;
          }
          code <<= 1;
        }
        return 1;
      }

      static int fi_zdecode(fi_zr *z, const fi_zh *h) {
        if (z->cnt < 16) fi_zfill(z);
        uint16_t e = h->fast[z->buf & 1023];
        if (e) { int l = e >> 12; z->buf >>= l; z->cnt -= l; return e & 4095; }
        int code = 0, first = 0, index = 0;
        for (int l = 1; l < 16; l++) {
          code |= (int)(z->buf & 1); z->buf >>= 1; z->cnt--;
          int count = h->count[l];
          if (code - count < first) return h->sym[index + (code - first)];
          index += count; first += count; first <<= 1; code <<= 1;
        }
        return -1;
      }

      static const uint16_t fi_lbase[29] = {3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258};
      static const uint8_t fi_lext[29] = {0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0};
      static const uint16_t fi_dbase[30] = {1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577};
      static const uint8_t fi_dext[30] = {0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13};
      static const uint8_t fi_clorder[19] = {16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15};

      /* Inflates a zlib stream into out[0..outn); answers 1 when exactly outn
         bytes came out (trailing data after that is ignored). */
      static int fi_inflate(const uint8_t *p, size_t n, uint8_t *out, size_t outn) {
        if (n < 2) return 0;
        if ((p[0] & 15) != 8 || ((p[0] << 8) | p[1]) % 31 != 0 || (p[1] & 32)) return 0;
        fi_zr z; memset(&z, 0, sizeof z);
        z.p = p + 2; z.n = n - 2;
        size_t o = 0;
        fi_zh *lt = (fi_zh *)malloc(sizeof(fi_zh) * 2);
        if (!lt) return 0;
        fi_zh *dt = lt + 1;
        int ok = 0, final = 0;
        while (!final) {
          if (z.over > 8) goto done;
          final = (int)fi_zbits(&z, 1);
          int type = (int)fi_zbits(&z, 2);
          if (type == 0) {
            int drop = z.cnt & 7; z.buf >>= drop; z.cnt -= drop;
            uint32_t len = fi_zbits(&z, 16), nlen = fi_zbits(&z, 16);
            if ((len ^ 0xffff) != nlen) goto done;
            for (uint32_t i = 0; i < len; i++) {
              uint32_t b = fi_zbits(&z, 8);
              if (z.over > 8) goto done;
              if (o >= outn) { ok = 1; goto done; }
              out[o++] = (uint8_t)b;
            }
            continue;
          }
          uint8_t lens[320];
          if (type == 1) {
            int i = 0;
            for (; i < 144; i++) lens[i] = 8;
            for (; i < 256; i++) lens[i] = 9;
            for (; i < 280; i++) lens[i] = 7;
            for (; i < 288; i++) lens[i] = 8;
            fi_zbuild(lt, lens, 288);
            for (i = 0; i < 30; i++) lens[i] = 5;
            fi_zbuild(dt, lens, 30);
          } else if (type == 2) {
            int hlit = (int)fi_zbits(&z, 5) + 257, hdist = (int)fi_zbits(&z, 5) + 1, hclen = (int)fi_zbits(&z, 4) + 4;
            if (hlit > 286 || hdist > 30) goto done;
            uint8_t cl[19]; memset(cl, 0, sizeof cl);
            for (int i = 0; i < hclen; i++) cl[fi_clorder[i]] = (uint8_t)fi_zbits(&z, 3);
            fi_zh ch;
            if (!fi_zbuild(&ch, cl, 19)) goto done;
            int i = 0;
            while (i < hlit + hdist) {
              int s = fi_zdecode(&z, &ch);
              if (s < 0 || z.over > 8) goto done;
              if (s < 16) { lens[i++] = (uint8_t)s; continue; }
              int rep = 0, val = 0;
              if (s == 16) { if (i == 0) goto done; val = lens[i - 1]; rep = 3 + (int)fi_zbits(&z, 2); }
              else if (s == 17) rep = 3 + (int)fi_zbits(&z, 3);
              else rep = 11 + (int)fi_zbits(&z, 7);
              if (i + rep > hlit + hdist) goto done;
              while (rep--) lens[i++] = (uint8_t)val;
            }
            if (lens[256] == 0) goto done;
            if (!fi_zbuild(lt, lens, hlit)) goto done;
            if (!fi_zbuild(dt, lens + hlit, hdist)) goto done;
          } else goto done;
          for (;;) {
            int s = fi_zdecode(&z, lt);
            if (s < 0 || z.over > 8) goto done;
            if (s < 256) {
              if (o >= outn) { ok = 1; goto done; }
              out[o++] = (uint8_t)s;
              continue;
            }
            if (s == 256) break;
            s -= 257;
            if (s >= 29) goto done;
            uint32_t len = fi_lbase[s] + fi_zbits(&z, fi_lext[s]);
            int d = fi_zdecode(&z, dt);
            if (d < 0 || d >= 30) goto done;
            uint32_t dist = fi_dbase[d] + fi_zbits(&z, fi_dext[d]);
            if (dist > o) goto done;
            for (uint32_t i = 0; i < len; i++) {
              if (o >= outn) { ok = 1; goto done; }
              out[o] = out[o - dist]; o++;
            }
          }
        }
        ok = (o == outn);
      done:
        free(lt);
        return ok && o == outn;
      }

      /* ============================================================================
         Deflate (zlib stream): LZ77 over hash chains, dynamic Huffman blocks
         ========================================================================== */

      #define FI_WBITS 15
      #define FI_WSIZE (1 << FI_WBITS)
      #define FI_HBITS 15

      static void fi_write_dyn_tree(fi_lsbw *w, const uint8_t *ll, int nl, const uint8_t *dl, int nd) {
        uint8_t all[320]; int na = 0;
        for (int i = 0; i < nl; i++) all[na++] = ll[i];
        for (int i = 0; i < nd; i++) all[na++] = dl[i];
        /* RLE into code-length symbols */
        uint16_t rs[320]; uint8_t rx[320]; int nr = 0;
        for (int i = 0; i < na;) {
          int v = all[i], run = 1;
          while (i + run < na && all[i + run] == v) run++;
          if (v == 0) {
            int r = run;
            while (r >= 11) { int t = r > 138 ? 138 : r; rs[nr] = 18; rx[nr++] = (uint8_t)(t - 11); r -= t; }
            if (r >= 3) { rs[nr] = 17; rx[nr++] = (uint8_t)(r - 3); r = 0; }
            while (r-- > 0) { rs[nr] = 0; rx[nr++] = 0; }
          } else {
            rs[nr] = (uint16_t)v; rx[nr++] = 0;
            int r = run - 1;
            while (r >= 3) { int t = r > 6 ? 6 : r; rs[nr] = 16; rx[nr++] = (uint8_t)(t - 3); r -= t; }
            while (r-- > 0) { rs[nr] = (uint16_t)v; rx[nr++] = 0; }
          }
          i += run;
        }
        uint32_t cf[19] = {0};
        for (int i = 0; i < nr; i++) cf[rs[i]]++;
        uint8_t cl[19]; uint16_t cc[19];
        fi_huff_lengths(cf, 19, 7, cl);
        fi_huff_codes(cl, 19, cc, 1);
        int hclen = 19;
        while (hclen > 4 && cl[fi_clorder[hclen - 1]] == 0) hclen--;
        fi_lsb_put(w, (uint32_t)(nl - 257), 5);
        fi_lsb_put(w, (uint32_t)(nd - 1), 5);
        fi_lsb_put(w, (uint32_t)(hclen - 4), 4);
        for (int i = 0; i < hclen; i++) fi_lsb_put(w, cl[fi_clorder[i]], 3);
        for (int i = 0; i < nr; i++) {
          fi_lsb_put(w, cc[rs[i]], cl[rs[i]]);
          if (rs[i] == 16) fi_lsb_put(w, rx[i], 2);
          else if (rs[i] == 17) fi_lsb_put(w, rx[i], 3);
          else if (rs[i] == 18) fi_lsb_put(w, rx[i], 7);
        }
      }

      static int fi_len_code(int len) { int c = 0; while (c < 28 && fi_lbase[c + 1] <= len) c++; return c; }
      static int fi_dist_code(int d) { int c = 0; while (c < 29 && fi_dbase[c + 1] <= d) c++; return c; }

      /* One block of symbols: lit/len value (0..285) with extra, distance code with extra. */
      typedef struct { uint16_t sym; uint16_t lx; uint8_t dsym; uint16_t dx; } fi_dsym;

      static void fi_flush_block(fi_lsbw *w, const fi_dsym *s, int ns, int final) {
        uint32_t lf[286] = {0}, df[30] = {0};
        for (int i = 0; i < ns; i++) { lf[s[i].sym]++; if (s[i].sym > 256) df[s[i].dsym]++; }
        lf[256]++;
        int anyd = 0;
        for (int i = 0; i < 30; i++) if (df[i]) anyd = 1;
        if (!anyd) df[0] = 1;
        uint8_t ll[286], dl[30]; uint16_t lc[286], dc[30];
        fi_huff_lengths(lf, 286, 15, ll);
        fi_huff_lengths(df, 30, 15, dl);
        fi_huff_codes(ll, 286, lc, 1);
        fi_huff_codes(dl, 30, dc, 1);
        int nl = 286; while (nl > 257 && ll[nl - 1] == 0) nl--;
        int nd = 30; while (nd > 1 && dl[nd - 1] == 0) nd--;
        fi_lsb_put(w, (uint32_t)final, 1);
        fi_lsb_put(w, 2, 2);
        fi_write_dyn_tree(w, ll, nl, dl, nd);
        for (int i = 0; i < ns; i++) {
          int sy = s[i].sym;
          fi_lsb_put(w, lc[sy], ll[sy]);
          if (sy > 256) {
            int c = sy - 257;
            fi_lsb_put(w, s[i].lx, fi_lext[c]);
            fi_lsb_put(w, dc[s[i].dsym], dl[s[i].dsym]);
            fi_lsb_put(w, s[i].dx, fi_dext[s[i].dsym]);
          }
        }
        fi_lsb_put(w, lc[256], ll[256]);
      }

      static void fi_deflate_zlib(fi_buf *out, const uint8_t *d, size_t n) {
        fi_put(out, 0x78); fi_put(out, 0x9c);
        fi_lsbw w = { out, 0, 0 };
        int32_t *head = (int32_t *)fi_alloc((size_t)1 << FI_HBITS, sizeof(int32_t));
        int32_t *prev = (int32_t *)fi_alloc(FI_WSIZE, sizeof(int32_t));
        const int BLK = 1 << 16;
        fi_dsym *syms = (fi_dsym *)fi_alloc((size_t)BLK, sizeof(fi_dsym));
        if (!head || !prev || !syms) { out->err = 1; free(head); free(prev); free(syms); return; }
        for (int i = 0; i < (1 << FI_HBITS); i++) head[i] = -1;
        int ns = 0;
        size_t i = 0;
        while (i < n) {
          int best = 0, bdist = 0;
          if (i + 3 <= n) {
            uint32_t h = ((uint32_t)d[i] << 16 | (uint32_t)d[i + 1] << 8 | d[i + 2]) * 2654435761u >> (32 - FI_HBITS);
            int32_t c = head[h];
            int chain = 16;
            size_t maxl = n - i < 258 ? n - i : 258;
            while (c >= 0 && chain-- > 0 && i - (size_t)c <= FI_WSIZE - 1) {
              if (d[c + best] == d[i + best]) {
                size_t l = 0;
                while (l < maxl && d[c + l] == d[i + l]) l++;
                if ((int)l > best) { best = (int)l; bdist = (int)(i - (size_t)c); if (l == maxl || l >= 64) break; }
              }
              int32_t pc = prev[c & (FI_WSIZE - 1)];
              if (pc >= c) break;
              c = pc;
            }
            prev[i & (FI_WSIZE - 1)] = head[h];
            head[h] = (int32_t)i;
          }
          if (best >= 3) {
            int lc = fi_len_code(best), dcode = fi_dist_code(bdist);
            syms[ns].sym = (uint16_t)(257 + lc); syms[ns].lx = (uint16_t)(best - fi_lbase[lc]);
            syms[ns].dsym = (uint8_t)dcode; syms[ns].dx = (uint16_t)(bdist - fi_dbase[dcode]);
            ns++;
            /* insert the skipped positions into the chains */
            size_t end = i + (size_t)best;
            for (size_t j = i + 1; j < end && j + 3 <= n; j++) {
              uint32_t h = ((uint32_t)d[j] << 16 | (uint32_t)d[j + 1] << 8 | d[j + 2]) * 2654435761u >> (32 - FI_HBITS);
              prev[j & (FI_WSIZE - 1)] = head[h];
              head[h] = (int32_t)j;
            }
            i = end;
          } else {
            syms[ns].sym = d[i]; ns++;
            i++;
          }
          if (ns == BLK) { fi_flush_block(&w, syms, ns, 0); ns = 0; }
        }
        fi_flush_block(&w, syms, ns, 1);
        fi_lsb_flush(&w);
        uint32_t a = 1, b = 0;
        for (size_t k = 0; k < n;) {
          size_t end = k + 5552 < n ? k + 5552 : n;
          for (; k < end; k++) { a += d[k]; b += a; }
          a %= 65521; b %= 65521;
        }
        fi_put_be32(out, (b << 16) | a);
        free(head); free(prev); free(syms);
      }

      /* ============================================================================
         PNG
         ========================================================================== */

      static uint32_t fi_crc_table[256];
      static int fi_crc_ready = 0;
      static uint32_t fi_crc(uint32_t c, const uint8_t *p, size_t n) {
        if (!fi_crc_ready) {
          for (uint32_t i = 0; i < 256; i++) {
            uint32_t v = i;
            for (int k = 0; k < 8; k++) v = (v & 1) ? 0xedb88320u ^ (v >> 1) : v >> 1;
            fi_crc_table[i] = v;
          }
          fi_crc_ready = 1;
        }
        c = ~c;
        for (size_t i = 0; i < n; i++) c = fi_crc_table[(c ^ p[i]) & 255] ^ (c >> 8);
        return ~c;
      }

      static int fi_paeth(int a, int b, int c) {
        int p = a + b - c, pa = abs(p - a), pb = abs(p - b), pc = abs(p - c);
        if (pa <= pb && pa <= pc) return a;
        return pb <= pc ? b : c;
      }

      static int fi_unfilter(uint8_t *row, const uint8_t *prior, size_t rb, int bpp, int ft) {
        switch (ft) {
        case 0: break;
        case 1: for (size_t i = (size_t)bpp; i < rb; i++) row[i] = (uint8_t)(row[i] + row[i - bpp]); break;
        case 2: if (prior) for (size_t i = 0; i < rb; i++) row[i] = (uint8_t)(row[i] + prior[i]); break;
        case 3:
          for (size_t i = 0; i < rb; i++) {
            int a = i >= (size_t)bpp ? row[i - bpp] : 0, b = prior ? prior[i] : 0;
            row[i] = (uint8_t)(row[i] + ((a + b) >> 1));
          }
          break;
        case 4:
          for (size_t i = 0; i < rb; i++) {
            int a = i >= (size_t)bpp ? row[i - bpp] : 0, b = prior ? prior[i] : 0, c = (prior && i >= (size_t)bpp) ? prior[i - bpp] : 0;
            row[i] = (uint8_t)(row[i] + fi_paeth(a, b, c));
          }
          break;
        default: return 0;
        }
        return 1;
      }

      typedef struct {
        int w, h, depth, ctype, channels;
        uint8_t pal[256][4]; int npal;
        int has_trns; uint16_t trns[3];
      } fi_png;

      static uint32_t fi_png_sample(const uint8_t *row, int idx, int depth) {
        if (depth == 8) return row[idx];
        if (depth == 16) return fi_be16(row + 2 * idx);
        int bit = idx * depth;
        return (uint32_t)(row[bit >> 3] >> (8 - depth - (bit & 7))) & ((1u << depth) - 1);
      }

      static uint8_t fi_png_to8(uint32_t v, int depth) {
        switch (depth) {
        case 1: return v ? 255 : 0;
        case 2: return (uint8_t)(v * 85);
        case 4: return (uint8_t)(v * 17);
        case 8: return (uint8_t)v;
        default: return (uint8_t)(v >> 8);
        }
      }

      static void fi_png_row(const fi_png *g, const uint8_t *row, int pw, fi_img *im, int y, int x0, int dx) {
        int ch = g->channels, d = g->depth;
        if (d == 8 && (g->ctype == 6 || (g->ctype == 2 && !g->has_trns))) {
          uint8_t *o = im->px + ((size_t)y * (size_t)im->w + (size_t)x0) * 4;
          if (g->ctype == 6 && dx == 1) { memcpy(o, row, (size_t)pw * 4); return; }
          for (int i = 0; i < pw; i++, o += 4 * dx, row += ch) { o[0] = row[0]; o[1] = row[1]; o[2] = row[2]; o[3] = ch == 4 ? row[3] : 255; }
          return;
        }
        for (int i = 0; i < pw; i++) {
          uint8_t *o = im->px + ((size_t)y * (size_t)im->w + (size_t)(x0 + i * dx)) * 4;
          uint32_t s0 = fi_png_sample(row, i * ch, d);
          switch (g->ctype) {
          case 0: {
            uint8_t v = fi_png_to8(s0, d);
            o[0] = o[1] = o[2] = v;
            o[3] = (g->has_trns && s0 == g->trns[0]) ? 0 : 255;
            break;
          }
          case 2: {
            uint32_t s1 = fi_png_sample(row, i * 3 + 1, d), s2 = fi_png_sample(row, i * 3 + 2, d);
            o[0] = fi_png_to8(s0, d); o[1] = fi_png_to8(s1, d); o[2] = fi_png_to8(s2, d);
            o[3] = (g->has_trns && s0 == g->trns[0] && s1 == g->trns[1] && s2 == g->trns[2]) ? 0 : 255;
            break;
          }
          case 3:
            if ((int)s0 < g->npal) memcpy(o, g->pal[s0], 4);
            else { o[0] = o[1] = o[2] = 0; o[3] = 255; }
            break;
          case 4: {
            uint8_t v = fi_png_to8(s0, d);
            o[0] = o[1] = o[2] = v; o[3] = fi_png_to8(fi_png_sample(row, i * 2 + 1, d), d);
            break;
          }
          default:
            o[0] = fi_png_to8(s0, d);
            o[1] = fi_png_to8(fi_png_sample(row, i * 4 + 1, d), d);
            o[2] = fi_png_to8(fi_png_sample(row, i * 4 + 2, d), d);
            o[3] = fi_png_to8(fi_png_sample(row, i * 4 + 3, d), d);
          }
        }
      }

      static int fi_png_decode(const uint8_t *p, size_t n, fi_img *im) {
        static const uint8_t sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
        if (n < 8 || memcmp(p, sig, 8)) return 0;
        fi_png g; memset(&g, 0, sizeof g);
        size_t pos = 8, idat_n = 0;
        uint8_t *idat = NULL;
        int interlace = 0, seen_hdr = 0, ok = 0;
        while (pos + 8 <= n) {
          uint32_t len = fi_be32(p + pos);
          const uint8_t *type = p + pos + 4;
          if (len > n - pos - 8) break; /* truncated chunk: decode what we have */
          const uint8_t *dat = p + pos + 8;
          if (!memcmp(type, "IHDR", 4)) {
            if (len < 13) goto out;
            g.w = (int)fi_be32(dat) > 0 ? (int)fi_be32(dat) : 0; g.h = (int)fi_be32(dat + 4) > 0 ? (int)fi_be32(dat + 4) : 0;
            if (fi_be32(dat) > FI_MAX_DIM || fi_be32(dat + 4) > FI_MAX_DIM) goto out;
            g.depth = dat[8]; g.ctype = dat[9]; interlace = dat[12];
            if (dat[10] != 0 || dat[11] != 0 || interlace > 1) goto out;
            switch (g.ctype) {
            case 0: g.channels = 1; if (g.depth != 1 && g.depth != 2 && g.depth != 4 && g.depth != 8 && g.depth != 16) goto out; break;
            case 3: g.channels = 1; if (g.depth != 1 && g.depth != 2 && g.depth != 4 && g.depth != 8) goto out; break;
            case 2: g.channels = 3; goto deep;
            case 4: g.channels = 2; goto deep;
            case 6: g.channels = 4;
            deep: if (g.depth != 8 && g.depth != 16) goto out; break;
            default: goto out;
            }
            if (!fi_dims_ok(g.w, g.h)) goto out;
            seen_hdr = 1;
          } else if (!memcmp(type, "PLTE", 4)) {
            g.npal = (int)(len / 3) > 256 ? 256 : (int)(len / 3);
            for (int i = 0; i < g.npal; i++) { g.pal[i][0] = dat[3 * i]; g.pal[i][1] = dat[3 * i + 1]; g.pal[i][2] = dat[3 * i + 2]; g.pal[i][3] = 255; }
          } else if (!memcmp(type, "tRNS", 4)) {
            if (g.ctype == 3) { for (uint32_t i = 0; i < len && i < 256; i++) g.pal[i][3] = dat[i]; }
            else if (g.ctype == 0 && len >= 2) { g.has_trns = 1; g.trns[0] = (uint16_t)fi_be16(dat); }
            else if (g.ctype == 2 && len >= 6) { g.has_trns = 1; for (int i = 0; i < 3; i++) g.trns[i] = (uint16_t)fi_be16(dat + 2 * i); }
          } else if (!memcmp(type, "IDAT", 4)) {
            uint8_t *q = (uint8_t *)realloc(idat, idat_n + len + 1);
            if (!q) goto out;
            idat = q; memcpy(idat + idat_n, dat, len); idat_n += len;
          } else if (!memcmp(type, "IEND", 4)) break;
          pos += 12 + (size_t)len;
        }
        if (!seen_hdr || !idat_n || (g.ctype == 3 && g.npal == 0)) goto out;
        {
          int bitspp = g.channels * g.depth, bpp = bitspp >= 8 ? bitspp / 8 : 1;
          static const int xs[7] = {0, 4, 0, 2, 0, 1, 0}, ys[7] = {0, 0, 4, 0, 2, 0, 1};
          static const int xd[7] = {8, 8, 4, 4, 2, 2, 1}, yd[7] = {8, 8, 8, 4, 4, 2, 2};
          int passes = interlace ? 7 : 1;
          size_t total = 0;
          for (int ps = 0; ps < passes; ps++) {
            intptr_t pw = interlace ? (g.w > xs[ps] ? (g.w - xs[ps] + xd[ps] - 1) / xd[ps] : 0) : g.w;
            intptr_t ph = interlace ? (g.h > ys[ps] ? (g.h - ys[ps] + yd[ps] - 1) / yd[ps] : 0) : g.h;
            if (pw && ph) total += (size_t)ph * (1 + ((size_t)pw * (size_t)bitspp + 7) / 8);
          }
          uint8_t *raw = (uint8_t *)fi_alloc(total ? total : 1, 1);
          if (!raw) goto out;
          /* the image first: its budget check fails a bomb before the inflate runs */
          if (!fi_img_new(im, g.w, g.h) || !fi_inflate(idat, idat_n, raw, total)) { free(raw); goto out; }
          uint8_t *r = raw;
          for (int ps = 0; ps < passes; ps++) {
            int pw = interlace ? (g.w > xs[ps] ? (g.w - xs[ps] + xd[ps] - 1) / xd[ps] : 0) : g.w;
            int ph = interlace ? (g.h > ys[ps] ? (g.h - ys[ps] + yd[ps] - 1) / yd[ps] : 0) : g.h;
            if (!pw || !ph) continue;
            size_t rb = ((size_t)pw * (size_t)bitspp + 7) / 8;
            uint8_t *prior = NULL;
            for (int y = 0; y < ph; y++) {
              uint8_t *row = r + 1;
              if (!fi_unfilter(row, prior, rb, bpp, r[0])) { free(raw); free(im->px); im->px = NULL; goto out; }
              fi_png_row(&g, row, pw, im, interlace ? ys[ps] + y * yd[ps] : y, interlace ? xs[ps] : 0, interlace ? xd[ps] : 1);
              prior = row;
              r += 1 + rb;
            }
          }
          free(raw);
          ok = 1;
        }
      out:
        free(idat);
        return ok;
      }

      static void fi_png_chunk(fi_buf *b, const char *type, const uint8_t *d, size_t n) {
        fi_put_be32(b, (uint32_t)n);
        size_t at = b->n;
        fi_putn(b, type, 4);
        if (n) fi_putn(b, d, n);
        if (b->err) return;
        fi_put_be32(b, fi_crc(0, b->p + at, n + 4));
      }

      static int fi_png_encode(const fi_img *im, fi_buf *out) {
        int alpha = 0;
        size_t np = (size_t)im->w * (size_t)im->h;
        for (size_t i = 0; i < np; i++) if (im->px[i * 4 + 3] != 255) { alpha = 1; break; }
        int ch = alpha ? 4 : 3;
        size_t rb = (size_t)im->w * (size_t)ch;
        uint8_t *filt = (uint8_t *)fi_alloc((size_t)im->h, rb + 1);
        uint8_t *cur = (uint8_t *)malloc(rb), *prv = (uint8_t *)calloc(rb, 1), *tmp = (uint8_t *)malloc(rb);
        if (!filt || !cur || !prv || !tmp) { free(filt); free(cur); free(prv); free(tmp); return 0; }
        for (int y = 0; y < im->h; y++) {
          const uint8_t *s = im->px + (size_t)y * (size_t)im->w * 4;
          for (int x = 0; x < im->w; x++) memcpy(cur + (size_t)x * ch, s + (size_t)x * 4, (size_t)ch);
          uint8_t *dst = filt + (size_t)y * (rb + 1);
          intptr_t bestsum = -1; int bestf = 0;
          for (int f = 0; f < 5; f++) {
            intptr_t sum = 0;
            for (size_t i = 0; i < rb; i++) {
              int a = i >= (size_t)ch ? cur[i - ch] : 0, b = y ? prv[i] : 0, c = (y && i >= (size_t)ch) ? prv[i - ch] : 0, v;
              switch (f) {
              case 0: v = cur[i]; break;
              case 1: v = cur[i] - a; break;
              case 2: v = cur[i] - b; break;
              case 3: v = cur[i] - ((a + b) >> 1); break;
              default: v = cur[i] - fi_paeth(a, b, c);
              }
              tmp[i] = (uint8_t)v;
              sum += (int8_t)tmp[i] < 0 ? -(int8_t)tmp[i] : (int8_t)tmp[i];
            }
            if (bestsum < 0 || sum < bestsum) { bestsum = sum; bestf = f; memcpy(dst + 1, tmp, rb); }
          }
          dst[0] = (uint8_t)bestf;
          uint8_t *sw = prv; prv = cur; cur = sw;
        }
        static const uint8_t sig[8] = {137, 80, 78, 71, 13, 10, 26, 10};
        fi_putn(out, sig, 8);
        uint8_t ihdr[13];
        ihdr[0] = (uint8_t)(im->w >> 24); ihdr[1] = (uint8_t)(im->w >> 16); ihdr[2] = (uint8_t)(im->w >> 8); ihdr[3] = (uint8_t)im->w;
        ihdr[4] = (uint8_t)(im->h >> 24); ihdr[5] = (uint8_t)(im->h >> 16); ihdr[6] = (uint8_t)(im->h >> 8); ihdr[7] = (uint8_t)im->h;
        ihdr[8] = 8; ihdr[9] = alpha ? 6 : 2; ihdr[10] = ihdr[11] = ihdr[12] = 0;
        fi_png_chunk(out, "IHDR", ihdr, 13);
        fi_buf z; memset(&z, 0, sizeof z);
        fi_deflate_zlib(&z, filt, (size_t)im->h * (rb + 1));
        int ok = !z.err;
        if (ok) fi_png_chunk(out, "IDAT", z.p, z.n);
        fi_png_chunk(out, "IEND", NULL, 0);
        free(z.p); free(filt); free(cur); free(prv); free(tmp);
        return ok && !out->err;
      }

      /* ============================================================================
         JPEG decoder: baseline and progressive Huffman, 1, 3 or 4 components
         ========================================================================== */

      static const uint8_t fi_zz[64] = {
        0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28,
        35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63};

      static const float fi_aan[8] = {1.0f, 1.387039845f, 1.306562965f, 1.175875602f, 1.0f, 0.785694958f, 0.541196100f, 0.275899379f};

      typedef struct {
        uint8_t vals[256]; uint16_t fast[512];
        int32_t maxcode[18], valptr[17], mincode[17]; int present;
      } fi_jh;

      typedef struct {
        int id, h, v, tq;
        int bw, bh;      /* allocated blocks (whole MCUs) */
        int cbw, cbh;    /* blocks covering the component's own samples */
        int16_t *coef;   /* progressive only: bw*bh*64, natural order, not yet dequantized */
        uint8_t *plane;  /* samples, (bw*8/scale) x (bh*8/scale) */
        size_t pstride;
        float qt[64];    /* dequantization with the AAN scale factors folded in */
        int dc_pred, td, ta;
      } fi_jc;

      typedef struct {
        const uint8_t *p; size_t n, pos;
        uint32_t buf; int cnt; int marker;
        int pad; /* zero bytes fed past the scan's data (a marker or the end) */
      } fi_jb;

      typedef struct {
        fi_jh dc[4], ac[4];
        uint16_t q[4][64]; int qset[4];
        fi_jc c[4]; int nc;
        int w, h, hmax, vmax, mcux, mcuy, progressive, ri;
        int adobe, adobe_transform, jfif, orient, eobrun;
        int scale, boxw, boxh; /* decode at 1/scale (1, 2, 4, 8) when the target box allows */
        fi_jb b;
      } fi_jpg;

      static int fi_jh_build(fi_jh *h, const uint8_t *bits, const uint8_t *vals, int nv) {
        memset(h, 0, sizeof *h);
        memcpy(h->vals, vals, (size_t)nv);
        int code = 0, k = 0;
        for (int l = 1; l <= 16; l++) {
          h->valptr[l] = k; h->mincode[l] = code;
          code += bits[l - 1]; k += bits[l - 1];
          if (code > (1 << l)) return 0;
          h->maxcode[l] = bits[l - 1] ? code - 1 : -1;
          code <<= 1;
        }
        h->maxcode[17] = 0x7fffffff;
        k = 0; code = 0;
        for (int l = 1; l <= 9; l++) {
          for (int i = 0; i < bits[l - 1]; i++, k++, code++) {
            int shift = 9 - l;
            for (int j = 0; j < (1 << shift); j++) h->fast[(code << shift) + j] = (uint16_t)((l << 8) | vals[k]);
          }
          code <<= 1;
        }
        h->present = 1;
        return 1;
      }

      static void fi_jfill(fi_jb *b) {
        while (b->cnt <= 24) {
          uint32_t c = 0;
          if (b->marker || b->pos >= b->n) b->pad++;
          if (!b->marker && b->pos < b->n) {
            c = b->p[b->pos];
            if (c == 0xff) {
              uint32_t nx = b->pos + 1 < b->n ? b->p[b->pos + 1] : 0xd9;
              if (nx == 0) b->pos += 2;
              else { b->marker = 1; c = 0; }
            } else b->pos++;
          }
          b->buf |= c << (24 - b->cnt);
          b->cnt += 8;
        }
      }
      static int fi_jbits(fi_jb *b, int n) {
        if (n == 0) return 0;
        if (b->cnt < n) fi_jfill(b);
        int v = (int)(b->buf >> (32 - n));
        b->buf <<= n; b->cnt -= n;
        return v;
      }
      static int fi_jbit(fi_jb *b) { return fi_jbits(b, 1); }
      static int fi_jext(int v, int s) { return s == 0 ? 0 : (v < (1 << (s - 1)) ? v - (1 << s) + 1 : v); }

      static int fi_jdecode(fi_jb *b, const fi_jh *h) {
        if (b->cnt < 16) fi_jfill(b);
        uint16_t e = h->fast[b->buf >> 23];
        if (e) { int l = e >> 8; b->buf <<= l; b->cnt -= l; return e & 255; }
        for (int l = 10; l <= 16; l++) {
          int code = (int)(b->buf >> (32 - l));
          if (code <= h->maxcode[l]) {
            int idx = h->valptr[l] + code - h->mincode[l];
            if (idx < 0 || idx > 255) return -1;
            b->buf <<= l; b->cnt -= l;
            return h->vals[idx];
          }
        }
        return -1;
      }

      static int fi_jblock(fi_jpg *j, fi_jc *c, int16_t *blk, int ss, int se, int ah, int al) {
        fi_jb *b = &j->b;
        if (!j->progressive) {
          int t = fi_jdecode(b, &j->dc[c->td]);
          if (t < 0 || t > 16) return 0;
          c->dc_pred += fi_jext(fi_jbits(b, t), t);
          blk[0] = (int16_t)c->dc_pred;
          for (int k = 1; k < 64;) {
            int rs = fi_jdecode(b, &j->ac[c->ta]);
            if (rs < 0) return 0;
            int r = rs >> 4, s = rs & 15;
            if (s == 0) { if (r != 15) break; k += 16; continue; }
            k += r;
            if (k > 63) return 0;
            blk[fi_zz[k++]] = (int16_t)fi_jext(fi_jbits(b, s), s);
          }
          return 1;
        }
        if (ss == 0) { /* DC scans */
          if (ah == 0) {
            int t = fi_jdecode(b, &j->dc[c->td]);
            if (t < 0 || t > 16) return 0;
            c->dc_pred += fi_jext(fi_jbits(b, t), t);
            blk[0] = (int16_t)(c->dc_pred * (1 << al));
          } else if (fi_jbit(b)) blk[0] = (int16_t)(blk[0] | (1 << al));
          return 1;
        }
        if (ah == 0) { /* AC first */
          if (j->eobrun > 0) { j->eobrun--; return 1; }
          for (int k = ss; k <= se;) {
            int rs = fi_jdecode(b, &j->ac[c->ta]);
            if (rs < 0) return 0;
            int r = rs >> 4, s = rs & 15;
            if (s == 0) {
              if (r < 15) { j->eobrun = (1 << r) - 1; if (r) j->eobrun += fi_jbits(b, r); break; }
              k += 16; continue;
            }
            k += r;
            if (k > 63) return 0;
            blk[fi_zz[k++]] = (int16_t)(fi_jext(fi_jbits(b, s), s) * (1 << al));
          }
          return 1;
        }
        /* AC refinement */
        int p1 = 1 << al, m1 = -(1 << al), k = ss;
        if (j->eobrun == 0) {
          for (; k <= se; k++) {
            int rs = fi_jdecode(b, &j->ac[c->ta]);
            if (rs < 0) return 0;
            int r = rs >> 4, s = rs & 15;
            if (s) { s = fi_jbit(b) ? p1 : m1; }
            else if (r != 15) { j->eobrun = 1 << r; if (r) j->eobrun += fi_jbits(b, r); break; }
            do {
              int16_t *cf = &blk[fi_zz[k]];
              if (*cf != 0) {
                if (fi_jbit(b) && (*cf & p1) == 0) *cf = (int16_t)(*cf >= 0 ? *cf + p1 : *cf + m1);
              } else {
                if (--r < 0) break;
              }
              k++;
            } while (k <= se);
            if (s && k <= se) blk[fi_zz[k]] = (int16_t)s;
          }
        }
        if (j->eobrun > 0) {
          for (; k <= se; k++) {
            int16_t *cf = &blk[fi_zz[k]];
            if (*cf != 0 && fi_jbit(b) && (*cf & p1) == 0) *cf = (int16_t)(*cf >= 0 ? *cf + p1 : *cf + m1);
          }
          j->eobrun--;
        }
        return 1;
      }

      static void fi_idct(const int16_t *in, const float *qt, uint8_t *out, int stride);

      /* Inverse DCT of one block into its component plane, shrunk by the scale
         (8: the DC term alone is the block's mean). */
      static void fi_jput(fi_jpg *j, fi_jc *c, const int16_t *blk, size_t bx, size_t by) {
        int k = j->scale, cells = 8 / k;
        uint8_t *dst = c->plane + by * (size_t)cells * c->pstride + bx * (size_t)cells;
        if (k == 1) { fi_idct(blk, c->qt, dst, (int)c->pstride); return; }
        if (k == 8) {
          float v = blk[0] * c->qt[0] * 0.125f + 128.5f;
          *dst = v <= 0 ? 0 : v >= 255 ? 255 : (uint8_t)v;
          return;
        }
        uint8_t t[64];
        fi_idct(blk, c->qt, t, 8);
        for (int cy = 0; cy < cells; cy++)
          for (int cx = 0; cx < cells; cx++) {
            int sum = 0;
            for (int y = 0; y < k; y++) for (int x = 0; x < k; x++) sum += t[(cy * k + y) * 8 + cx * k + x];
            dst[(size_t)cy * c->pstride + (size_t)cx] = (uint8_t)((sum + k * k / 2) / (k * k));
          }
      }

      static int fi_jqt(fi_jpg *j, fi_jc *c) {
        if (!j->qset[c->tq]) return 0;
        for (int u = 0; u < 8; u++) for (int v = 0; v < 8; v++) c->qt[u * 8 + v] = j->q[c->tq][u * 8 + v] * fi_aan[u] * fi_aan[v];
        return 1;
      }

      static void fi_jrestart(fi_jpg *j) {
        fi_jb *b = &j->b;
        b->buf = 0; b->cnt = 0; b->marker = 0; b->pad = 0;
        while (b->pos + 1 < b->n && !(b->p[b->pos] == 0xff && b->p[b->pos + 1] >= 0xd0 && b->p[b->pos + 1] <= 0xd7)) {
          if (b->p[b->pos] == 0xff && b->p[b->pos + 1] != 0 && b->p[b->pos + 1] != 0xff) return; /* another marker: stop */
          b->pos++;
        }
        if (b->pos + 1 < b->n) b->pos += 2;
        for (int i = 0; i < j->nc; i++) j->c[i].dc_pred = 0;
        j->eobrun = 0;
      }

      /* Decodes one scan's entropy-coded data starting at pos; answers the
         position after it (at the next marker), or 0 on error. */
      static size_t fi_jscan(fi_jpg *j, const uint8_t *p, size_t n, size_t pos, int ns, int *ci, int ss, int se, int ah, int al) {
        fi_jb *b = &j->b;
        b->p = p; b->n = n; b->pos = pos; b->buf = 0; b->cnt = 0; b->marker = 0; b->pad = 0;
        for (int i = 0; i < j->nc; i++) j->c[i].dc_pred = 0;
        j->eobrun = 0;
        intptr_t mcus = 0;
        int16_t local[64];
        if (!j->progressive) for (int s = 0; s < ns; s++) if (!fi_jqt(j, &j->c[ci[s]])) return 0;
        if (ns == 1) {
          fi_jc *c = &j->c[ci[0]];
          for (int by = 0; by < c->cbh; by++)
            for (int bx = 0; bx < c->cbw; bx++) {
              if (j->ri && mcus && mcus % j->ri == 0) fi_jrestart(j);
              /* the scan's data is used up (a reader looks at most 4 bytes
                 ahead): the rest would decode from padding -- a few-KB file
                 of empty scans over a 50 MP frame took 15 s. Stop here. */
              if (b->pad > 8) goto scan_end;
              if (j->progressive) {
                if (!fi_jblock(j, c, c->coef + ((size_t)by * (size_t)c->bw + (size_t)bx) * 64, ss, se, ah, al)) return 0;
              } else {
                memset(local, 0, sizeof local);
                if (!fi_jblock(j, c, local, ss, se, ah, al)) return 0;
                fi_jput(j, c, local, (size_t)bx, (size_t)by);
              }
              mcus++;
            }
        } else {
          for (int my = 0; my < j->mcuy; my++)
            for (int mx = 0; mx < j->mcux; mx++) {
              if (j->ri && mcus && mcus % j->ri == 0) fi_jrestart(j);
              if (b->pad > 8) goto scan_end; /* data used up: see above */
              for (int s = 0; s < ns; s++) {
                fi_jc *c = &j->c[ci[s]];
                for (int v = 0; v < c->v; v++)
                  for (int h = 0; h < c->h; h++) {
                    size_t bx = (size_t)mx * c->h + h, by = (size_t)my * c->v + v;
                    if (j->progressive) {
                      if (!fi_jblock(j, c, c->coef + (by * (size_t)c->bw + bx) * 64, ss, se, ah, al)) return 0;
                    } else {
                      memset(local, 0, sizeof local);
                      if (!fi_jblock(j, c, local, ss, se, ah, al)) return 0;
                      fi_jput(j, c, local, bx, by);
                    }
                  }
              }
              mcus++;
            }
        }
      scan_end:;
        /* skip to the next marker that is not a restart marker */
        size_t q = b->pos;
        while (q + 1 < n) {
          if (p[q] == 0xff && p[q + 1] != 0 && p[q + 1] != 0xff && !(p[q + 1] >= 0xd0 && p[q + 1] <= 0xd7)) return q;
          q++;
        }
        return n;
      }

      static void fi_idct(const int16_t *in, const float *qt, uint8_t *out, int stride) {
        float ws[64];
        for (int x = 0; x < 8; x++) {
          const int16_t *c = in + x; const float *q = qt + x; float *w = ws + x;
          if (!c[8] && !c[16] && !c[24] && !c[32] && !c[40] && !c[48] && !c[56]) {
            float dc = c[0] * q[0];
            for (int i = 0; i < 8; i++) w[8 * i] = dc;
            continue;
          }
          float t0 = c[0] * q[0], t1 = c[16] * q[16], t2 = c[32] * q[32], t3 = c[48] * q[48];
          float t10 = t0 + t2, t11 = t0 - t2, t13 = t1 + t3, t12 = (t1 - t3) * 1.414213562f - t13;
          t0 = t10 + t13; t3 = t10 - t13; t1 = t11 + t12; t2 = t11 - t12;
          float t4 = c[8] * q[8], t5 = c[24] * q[24], t6 = c[40] * q[40], t7 = c[56] * q[56];
          float z13 = t6 + t5, z10 = t6 - t5, z11 = t4 + t7, z12 = t4 - t7;
          t7 = z11 + z13;
          t11 = (z11 - z13) * 1.414213562f;
          float z5 = (z10 + z12) * 1.847759065f;
          t10 = 1.082392200f * z12 - z5;
          t12 = -2.613125930f * z10 + z5;
          t6 = t12 - t7; t5 = t11 - t6; t4 = t10 + t5;
          w[0] = t0 + t7; w[56] = t0 - t7; w[8] = t1 + t6; w[48] = t1 - t6;
          w[16] = t2 + t5; w[40] = t2 - t5; w[32] = t3 + t4; w[24] = t3 - t4;
        }
        for (int y = 0; y < 8; y++) {
          float *w = ws + 8 * y;
          float t10 = w[0] + w[4], t11 = w[0] - w[4], t13 = w[2] + w[6], t12 = (w[2] - w[6]) * 1.414213562f - t13;
          float t0 = t10 + t13, t3 = t10 - t13, t1 = t11 + t12, t2 = t11 - t12;
          float z13 = w[5] + w[3], z10 = w[5] - w[3], z11 = w[1] + w[7], z12 = w[1] - w[7];
          float t7 = z11 + z13, t11b = (z11 - z13) * 1.414213562f, z5 = (z10 + z12) * 1.847759065f;
          float t10b = 1.082392200f * z12 - z5, t12b = -2.613125930f * z10 + z5;
          float t6 = t12b - t7, t5 = t11b - t6, t4 = t10b + t5;
          float o[8] = {t0 + t7, t1 + t6, t2 + t5, t3 - t4, t3 + t4, t2 - t5, t1 - t6, t0 - t7};
          uint8_t *d = out + (size_t)y * (size_t)stride;
          for (int i = 0; i < 8; i++) {
            float v = o[i] * 0.125f + 128.5f;
            d[i] = v <= 0 ? 0 : v >= 255 ? 255 : (uint8_t)v;
          }
        }
      }

      static int fi_exif_orientation(const uint8_t *d, size_t n) {
        if (n < 14 || !(d[0] == 0x45 && d[1] == 0x78 && d[2] == 0x69 && d[3] == 0x66 && d[4] == 0 && d[5] == 0)) return 1;
        const uint8_t *t = d + 6; size_t tn = n - 6;
        int le;
        if (t[0] == 'I' && t[1] == 'I') le = 1; else if (t[0] == 'M' && t[1] == 'M') le = 0; else return 1;
      #define FI_U16(p) (le ? fi_le16(p) : fi_be16(p))
      #define FI_U32(p) (le ? fi_le32(p) : fi_be32(p))
        if (FI_U16(t + 2) != 42) return 1;
        uint32_t ifd = FI_U32(t + 4);
        if (ifd > tn || tn - ifd < 2) return 1;
        uint32_t cnt = FI_U16(t + ifd);
        for (uint32_t i = 0; i < cnt; i++) {
          size_t e = ifd + 2 + (size_t)i * 12;
          if (e + 12 > tn) return 1;
          if (FI_U16(t + e) == 0x0112 && FI_U16(t + e + 2) == 3) {
            uint32_t v = FI_U16(t + e + 8);
            return (v >= 1 && v <= 8) ? (int)v : 1;
          }
        }
      #undef FI_U16
      #undef FI_U32
        return 1;
      }

      static int fi_jpeg_decode(const uint8_t *p, size_t n, fi_img *im, int *orient, int boxw, int boxh, int *fullw, int *fullh) {
        if (n < 4 || p[0] != 0xff || p[1] != 0xd8) return 0;
        fi_jpg *j = (fi_jpg *)calloc(1, sizeof(fi_jpg));
        if (!j) return 0;
        j->orient = 1; j->scale = 1; j->boxw = boxw; j->boxh = boxh;
        int ok = 0, frame = 0, scans = 0;
        size_t pos = 2;
        while (pos + 4 <= n) {
          if (p[pos] != 0xff) { pos++; continue; }
          int m = p[pos + 1];
          if (m == 0xff) { pos++; continue; }
          if (m == 0xd9) break;
          if (m == 0xd8 || (m >= 0xd0 && m <= 0xd7) || m == 0x01) { pos += 2; continue; }
          size_t len = fi_be16(p + pos + 2);
          if (len < 2 || len > n - pos - 2) break;
          const uint8_t *s = p + pos + 4; size_t sl = len - 2;
          if (m == 0xc4) {
            size_t q = 0;
            while (q + 17 <= sl) {
              int tc = s[q] >> 4, th = s[q] & 15, nv = 0;
              for (int i = 0; i < 16; i++) nv += s[q + 1 + i];
              if (tc > 1 || th > 3 || nv > 256 || q + 17 + (size_t)nv > sl) goto out;
              if (!fi_jh_build(tc ? &j->ac[th] : &j->dc[th], s + q + 1, s + q + 17, nv)) goto out;
              q += 17 + (size_t)nv;
            }
          } else if (m == 0xdb) {
            size_t q = 0;
            while (q < sl) {
              int pq = s[q] >> 4, tq = s[q] & 15;
              if (tq > 3 || pq > 1 || q + 1 + (pq ? 128 : 64) > sl) goto out;
              for (int i = 0; i < 64; i++) j->q[tq][fi_zz[i]] = (uint16_t)(pq ? fi_be16(s + q + 1 + 2 * i) : s[q + 1 + i]);
              j->qset[tq] = 1;
              q += 1 + (pq ? 128 : 64);
            }
          } else if (m == 0xdd) {
            if (sl < 2) goto out;
            j->ri = (int)fi_be16(s);
          } else if (m == 0xe0) {
            if (sl >= 5 && !memcmp(s, "JFIF", 5)) j->jfif = 1;
          } else if (m == 0xe1) {
            if (j->orient == 1) j->orient = fi_exif_orientation(s, sl);
          } else if (m == 0xee) {
            if (sl >= 12 && !memcmp(s, "Adobe", 5)) { j->adobe = 1; j->adobe_transform = s[11]; }
          } else if (m == 0xc0 || m == 0xc1 || m == 0xc2) {
            if (frame || sl < 6 || s[0] != 8) goto out;
            j->progressive = (m == 0xc2);
            j->h = (int)fi_be16(s + 1); j->w = (int)fi_be16(s + 3); j->nc = s[5];
            if (j->nc != 1 && j->nc != 3 && j->nc != 4) goto out;
            if (sl < 6 + (size_t)j->nc * 3 || !fi_dims_ok(j->w, j->h)) goto out;
            j->hmax = j->vmax = 1;
            for (int i = 0; i < j->nc; i++) {
              fi_jc *c = &j->c[i];
              c->id = s[6 + 3 * i]; c->h = s[7 + 3 * i] >> 4; c->v = s[7 + 3 * i] & 15; c->tq = s[8 + 3 * i];
              if (c->h < 1 || c->h > 4 || c->v < 1 || c->v > 4 || c->tq > 3) goto out;
              if (c->h > j->hmax) j->hmax = c->h;
              if (c->v > j->vmax) j->vmax = c->v;
            }
            if (j->boxw > 0 && j->boxh > 0) {
              /* shrink on load: the largest 1/k whose image still covers the target */
              int dw = j->orient >= 5 ? j->h : j->w, dh = j->orient >= 5 ? j->w : j->h;
              double sw = (double)j->boxw / dw, sh = (double)j->boxh / dh, sc = sw < sh ? sw : sh;
              if (sc > 1.0) sc = 1.0;
              intptr_t ow = (intptr_t)(dw * sc + 0.5), oh = (intptr_t)(dh * sc + 0.5);
              if (ow < 1) ow = 1;
              if (oh < 1) oh = 1;
              intptr_t rw = j->orient >= 5 ? oh : ow, rh = j->orient >= 5 ? ow : oh;
              j->scale = 8;
              while (j->scale > 1 && ((j->w + j->scale - 1) / j->scale < rw || (j->h + j->scale - 1) / j->scale < rh)) j->scale >>= 1;
            }
            j->mcux = (j->w + 8 * j->hmax - 1) / (8 * j->hmax);
            j->mcuy = (j->h + 8 * j->vmax - 1) / (8 * j->vmax);
            for (int i = 0; i < j->nc; i++) {
              fi_jc *c = &j->c[i];
              c->bw = j->mcux * c->h; c->bh = j->mcuy * c->v;
              int cw = (j->w * c->h + j->hmax - 1) / j->hmax, chh = (j->h * c->v + j->vmax - 1) / j->vmax;
              c->cbw = (cw + 7) / 8; c->cbh = (chh + 7) / 8;
              if (j->progressive) {
                c->coef = (int16_t *)fi_zalloc((size_t)c->bw * (size_t)c->bh * 64, sizeof(int16_t));
                if (!c->coef) goto out;
              }
              c->pstride = (size_t)c->bw * 8 / (size_t)j->scale;
              c->plane = (uint8_t *)fi_zalloc(c->pstride, (size_t)c->bh * 8 / (size_t)j->scale);
              if (!c->plane) goto out;
            }
            frame = 1;
          } else if ((m >= 0xc3 && m <= 0xcf) && m != 0xc4 && m != 0xc8 && m != 0xcc) {
            goto out; /* lossless, hierarchical or arithmetic-coded: not supported */
          } else if (m == 0xda) {
            if (!frame || sl < 1) goto out;
            int ns = s[0], ci[4];
            if (ns < 1 || ns > 4 || sl < 4 + (size_t)ns * 2) goto out;
            for (int i = 0; i < ns; i++) {
              int id = s[1 + 2 * i], found = -1;
              for (int k = 0; k < j->nc; k++) if (j->c[k].id == id) found = k;
              if (found < 0) goto out;
              ci[i] = found;
              j->c[found].td = s[2 + 2 * i] >> 4; j->c[found].ta = s[2 + 2 * i] & 15;
              if (j->c[found].td > 3 || j->c[found].ta > 3) goto out;
            }
            int ss = s[1 + 2 * ns], se = s[2 + 2 * ns], ah = s[3 + 2 * ns] >> 4, al = s[3 + 2 * ns] & 15;
            if (j->progressive) {
              if (ss > se || se > 63 || al > 13 || (ss == 0 && se != 0) || (ss > 0 && ns != 1)) goto out;
            } else { ss = 0; se = 63; ah = al = 0; }
            for (int i = 0; i < ns; i++) {
              fi_jc *c = &j->c[ci[i]];
              if ((ss == 0 && ah == 0 && !j->dc[c->td].present) || (se > 0 && !j->ac[c->ta].present)) goto out;
            }
            if (scans >= 300) goto out; /* a crafted file could repeat scans to burn CPU */
            size_t next = fi_jscan(j, p, n, pos + 2 + len, ns, ci, ss, se, ah, al);
            if (next == 0) goto out;
            scans++;
            pos = next;
            continue;
          }
          pos += 2 + len;
        }
        if (!frame || !scans) goto out;
        for (int i = 0; i < j->nc; i++) if (!j->qset[j->c[i].tq]) goto out;
        if (j->progressive)
          for (int i = 0; i < j->nc; i++) {
            fi_jc *c = &j->c[i];
            if (!fi_jqt(j, c)) goto out;
            for (int by = 0; by < c->bh; by++)
              for (int bx = 0; bx < c->bw; bx++) fi_jput(j, c, c->coef + ((size_t)by * (size_t)c->bw + (size_t)bx) * 64, (size_t)bx, (size_t)by);
            free(c->coef); c->coef = NULL;
          }
        int W = (j->w + j->scale - 1) / j->scale, H = (j->h + j->scale - 1) / j->scale;
        if (!fi_img_new(im, W, H)) goto out;
        {
          int rgb = 0;
          if (j->nc == 3) {
            if (j->adobe && j->adobe_transform == 0 && !j->jfif) rgb = 1;
            if (j->c[0].id == 'R' && j->c[1].id == 'G' && j->c[2].id == 'B') rgb = 1;
          }
          for (int y = 0; y < H; y++) {
            const uint8_t *rows[4];
            for (int i = 0; i < j->nc; i++) rows[i] = j->c[i].plane + (size_t)y * j->c[i].pstride;
            uint8_t *o = im->px + (size_t)y * (size_t)W * 4;
            for (int x = 0; x < W; x++, o += 4) {
              int s[4];
              for (int i = 0; i < j->nc; i++) {
                fi_jc *c = &j->c[i];
                if (c->h == j->hmax && c->v == j->vmax) { s[i] = rows[i][x]; continue; }
                /* subsampled: bilinear between sample centres (libjpeg's "fancy" upsampling) */
                int cw = (W * c->h + j->hmax - 1) / j->hmax, chh = (H * c->v + j->vmax - 1) / j->vmax;
                int fx = ((2 * x + 1) * c->h * 128) / j->hmax - 128, fy = ((2 * y + 1) * c->v * 128) / j->vmax - 128;
                int x0 = fx >> 8, y0 = fy >> 8, ax = fx & 255, ay = fy & 255;
                if (fx < 0) { x0 = 0; ax = 0; }
                if (fy < 0) { y0 = 0; ay = 0; }
                int x1 = x0 + 1 < cw ? x0 + 1 : cw - 1, y1 = y0 + 1 < chh ? y0 + 1 : chh - 1;
                if (x0 > cw - 1) x0 = cw - 1;
                if (y0 > chh - 1) y0 = chh - 1;
                size_t st = c->pstride;
                const uint8_t *r0 = c->plane + (size_t)y0 * st, *r1 = c->plane + (size_t)y1 * st;
                int top = r0[x0] * (256 - ax) + r0[x1] * ax, bot = r1[x0] * (256 - ax) + r1[x1] * ax;
                s[i] = (top * (256 - ay) + bot * ay + 32768) >> 16;
              }
              if (j->nc == 1) { o[0] = o[1] = o[2] = (uint8_t)s[0]; o[3] = 255; continue; }
              int r, g, bl;
              if (rgb) { r = s[0]; g = s[1]; bl = s[2]; }
              else if (j->nc == 4 && !(j->adobe && j->adobe_transform == 2)) { r = s[0]; g = s[1]; bl = s[2]; }
              else {
                int yy = s[0] << 16, cb = s[1] - 128, cr = s[2] - 128;
                r = (yy + 91881 * cr + 32768) >> 16;
                g = (yy - 22554 * cb - 46802 * cr + 32768) >> 16;
                bl = (yy + 116130 * cb + 32768) >> 16;
                r = r < 0 ? 0 : r > 255 ? 255 : r; g = g < 0 ? 0 : g > 255 ? 255 : g; bl = bl < 0 ? 0 : bl > 255 ? 255 : bl;
              }
              if (j->nc == 4) {
                int k = s[3];
                if (j->adobe && j->adobe_transform == 2) { r = 255 - r; g = 255 - g; bl = 255 - bl; }
                r = (r * k + 127) / 255; g = (g * k + 127) / 255; bl = (bl * k + 127) / 255;
              }
              o[0] = (uint8_t)r; o[1] = (uint8_t)g; o[2] = (uint8_t)bl; o[3] = 255;
            }
          }
        }
        *orient = j->orient;
        *fullw = j->w; *fullh = j->h;
        ok = 1;
      out:
        for (int i = 0; i < 4; i++) { free(j->c[i].plane); free(j->c[i].coef); }
        free(j);
        return ok;
      }

      /* ============================================================================
         JPEG encoder: baseline, 4:2:0, standard Huffman tables
         ========================================================================== */

      static const uint8_t fi_std_yq[64] = {16,11,10,16,24,40,51,61,12,12,14,19,26,58,60,55,14,13,16,24,40,57,69,56,14,17,22,29,51,87,80,62,
        18,22,37,56,68,109,103,77,24,35,55,64,81,104,113,92,49,64,78,87,103,121,120,101,72,92,95,98,112,100,103,99};
      static const uint8_t fi_std_cq[64] = {17,18,24,47,99,99,99,99,18,21,26,66,99,99,99,99,24,26,56,99,99,99,99,99,47,66,99,99,99,99,99,99,
        99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99,99};
      static const uint8_t fi_dc_lum_bits[16] = {0,1,5,1,1,1,1,1,1,0,0,0,0,0,0,0};
      static const uint8_t fi_dc_chr_bits[16] = {0,3,1,1,1,1,1,1,1,1,1,0,0,0,0,0};
      static const uint8_t fi_dc_vals[12] = {0,1,2,3,4,5,6,7,8,9,10,11};
      static const uint8_t fi_ac_lum_bits[16] = {0,2,1,3,3,2,4,3,5,5,4,4,0,0,1,0x7d};
      static const uint8_t fi_ac_lum_vals[162] = {
        0x01,0x02,0x03,0x00,0x04,0x11,0x05,0x12,0x21,0x31,0x41,0x06,0x13,0x51,0x61,0x07,0x22,0x71,0x14,0x32,0x81,0x91,0xa1,0x08,
        0x23,0x42,0xb1,0xc1,0x15,0x52,0xd1,0xf0,0x24,0x33,0x62,0x72,0x82,0x09,0x0a,0x16,0x17,0x18,0x19,0x1a,0x25,0x26,0x27,0x28,
        0x29,0x2a,0x34,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,0x4a,0x53,0x54,0x55,0x56,0x57,0x58,0x59,
        0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x83,0x84,0x85,0x86,0x87,0x88,0x89,
        0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,0xb5,0xb6,
        0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,0xe1,0xe2,
        0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf1,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,0xf9,0xfa};
      static const uint8_t fi_ac_chr_bits[16] = {0,2,1,2,4,4,3,4,7,5,4,4,0,1,2,0x77};
      static const uint8_t fi_ac_chr_vals[162] = {
        0x00,0x01,0x02,0x03,0x11,0x04,0x05,0x21,0x31,0x06,0x12,0x41,0x51,0x07,0x61,0x71,0x13,0x22,0x32,0x81,0x08,0x14,0x42,0x91,
        0xa1,0xb1,0xc1,0x09,0x23,0x33,0x52,0xf0,0x15,0x62,0x72,0xd1,0x0a,0x16,0x24,0x34,0xe1,0x25,0xf1,0x17,0x18,0x19,0x1a,0x26,
        0x27,0x28,0x29,0x2a,0x35,0x36,0x37,0x38,0x39,0x3a,0x43,0x44,0x45,0x46,0x47,0x48,0x49,0x4a,0x53,0x54,0x55,0x56,0x57,0x58,
        0x59,0x5a,0x63,0x64,0x65,0x66,0x67,0x68,0x69,0x6a,0x73,0x74,0x75,0x76,0x77,0x78,0x79,0x7a,0x82,0x83,0x84,0x85,0x86,0x87,
        0x88,0x89,0x8a,0x92,0x93,0x94,0x95,0x96,0x97,0x98,0x99,0x9a,0xa2,0xa3,0xa4,0xa5,0xa6,0xa7,0xa8,0xa9,0xaa,0xb2,0xb3,0xb4,
        0xb5,0xb6,0xb7,0xb8,0xb9,0xba,0xc2,0xc3,0xc4,0xc5,0xc6,0xc7,0xc8,0xc9,0xca,0xd2,0xd3,0xd4,0xd5,0xd6,0xd7,0xd8,0xd9,0xda,
        0xe2,0xe3,0xe4,0xe5,0xe6,0xe7,0xe8,0xe9,0xea,0xf2,0xf3,0xf4,0xf5,0xf6,0xf7,0xf8,0xf9,0xfa};

      typedef struct { uint16_t code[256]; uint8_t len[256]; } fi_jeh;

      static void fi_jeh_build(fi_jeh *e, const uint8_t *bits, const uint8_t *vals) {
        memset(e, 0, sizeof *e);
        int code = 0, k = 0;
        for (int l = 1; l <= 16; l++) {
          for (int i = 0; i < bits[l - 1]; i++) { e->code[vals[k]] = (uint16_t)code++; e->len[vals[k]] = (uint8_t)l; k++; }
          code <<= 1;
        }
      }

      typedef struct { fi_buf *b; uint32_t acc; int n; } fi_msbw;
      static void fi_msb_put(fi_msbw *w, uint32_t bits, int n) {
        for (int i = n - 1; i >= 0; i--) {
          w->acc = (w->acc << 1) | ((bits >> i) & 1);
          if (++w->n == 8) {
            fi_put(w->b, (int)w->acc);
            if (w->acc == 0xff) fi_put(w->b, 0);
            w->acc = 0; w->n = 0;
          }
        }
      }

      static void fi_fdct(float *d) {
        for (int pass = 0; pass < 2; pass++) {
          for (int i = 0; i < 8; i++) {
            float *p = pass == 0 ? d + 8 * i : d + i;
            int s = pass == 0 ? 1 : 8;
            float t0 = p[0] + p[7 * s], t7 = p[0] - p[7 * s], t1 = p[s] + p[6 * s], t6 = p[s] - p[6 * s];
            float t2 = p[2 * s] + p[5 * s], t5 = p[2 * s] - p[5 * s], t3 = p[3 * s] + p[4 * s], t4 = p[3 * s] - p[4 * s];
            float t10 = t0 + t3, t13 = t0 - t3, t11 = t1 + t2, t12 = t1 - t2;
            p[0] = t10 + t11; p[4 * s] = t10 - t11;
            float z1 = (t12 + t13) * 0.707106781f;
            p[2 * s] = t13 + z1; p[6 * s] = t13 - z1;
            t10 = t4 + t5; t11 = t5 + t6; t12 = t6 + t7;
            float z5 = (t10 - t12) * 0.382683433f, z2 = 0.541196100f * t10 + z5, z4 = 1.306562965f * t12 + z5, z3 = t11 * 0.707106781f;
            float z11 = t7 + z3, z13 = t7 - z3;
            p[5 * s] = z13 + z2; p[3 * s] = z13 - z2; p[s] = z11 + z4; p[7 * s] = z11 - z4;
          }
        }
      }

      static int fi_jenc_block(fi_msbw *w, float *blk, const float *fq, int dc_prev, const fi_jeh *dc, const fi_jeh *ac) {
        fi_fdct(blk);
        int q[64];
        for (int i = 0; i < 64; i++) {
          float v = blk[fi_zz[i]] * fq[fi_zz[i]];
          q[i] = (int)(v < 0 ? v - 0.5f : v + 0.5f);
        }
        if (q[0] > 2047) q[0] = 2047;
        if (q[0] < -2047) q[0] = -2047;
        int diff = q[0] - dc_prev;
        if (diff > 2047) { diff = 2047; q[0] = dc_prev + diff; }
        if (diff < -2047) { diff = -2047; q[0] = dc_prev + diff; }
        int a = diff < 0 ? -diff : diff, nb = 0;
        while (a) { nb++; a >>= 1; }
        fi_msb_put(w, dc->code[nb], dc->len[nb]);
        if (nb) fi_msb_put(w, (uint32_t)(diff < 0 ? diff - 1 : diff) & ((1u << nb) - 1), nb);
        int last = 63;
        while (last > 0 && q[last] == 0) last--;
        int run = 0;
        for (int i = 1; i <= last; i++) {
          if (q[i] == 0) { run++; continue; }
          while (run >= 16) { fi_msb_put(w, ac->code[0xf0], ac->len[0xf0]); run -= 16; }
          int v = q[i]; a = v < 0 ? -v : v; nb = 0;
          while (a) { nb++; a >>= 1; }
          if (nb > 10) nb = 10, v = v < 0 ? -1023 : 1023;
          int sym = (run << 4) | nb;
          fi_msb_put(w, ac->code[sym], ac->len[sym]);
          fi_msb_put(w, (uint32_t)(v < 0 ? v - 1 : v) & ((1u << nb) - 1), nb);
          run = 0;
        }
        if (last < 63) fi_msb_put(w, ac->code[0], ac->len[0]);
        return q[0];
      }

      static int fi_jpeg_encode(const fi_img *im, fi_buf *out, int quality) {
        int scale = quality < 50 ? 5000 / quality : 200 - quality * 2;
        uint8_t yq[64], cq[64]; float fyq[64], fcq[64];
        for (int i = 0; i < 64; i++) {
          int a = (fi_std_yq[i] * scale + 50) / 100, b = (fi_std_cq[i] * scale + 50) / 100;
          yq[i] = (uint8_t)(a < 1 ? 1 : a > 255 ? 255 : a); cq[i] = (uint8_t)(b < 1 ? 1 : b > 255 ? 255 : b);
        }
        for (int u = 0; u < 8; u++)
          for (int v = 0; v < 8; v++) {
            fyq[u * 8 + v] = 1.0f / (yq[u * 8 + v] * fi_aan[u] * fi_aan[v] * 8.0f);
            fcq[u * 8 + v] = 1.0f / (cq[u * 8 + v] * fi_aan[u] * fi_aan[v] * 8.0f);
          }
        fi_jeh ydc, yac, cdc, cac;
        fi_jeh_build(&ydc, fi_dc_lum_bits, fi_dc_vals); fi_jeh_build(&yac, fi_ac_lum_bits, fi_ac_lum_vals);
        fi_jeh_build(&cdc, fi_dc_chr_bits, fi_dc_vals); fi_jeh_build(&cac, fi_ac_chr_bits, fi_ac_chr_vals);
        static const uint8_t app0[18] = {0xff,0xe0,0,16,'J','F','I','F',0,1,1,0,0,1,0,1,0,0};
        fi_put(out, 0xff); fi_put(out, 0xd8);
        fi_putn(out, app0, 18);
        fi_put(out, 0xff); fi_put(out, 0xdb); fi_put_be16(out, 132);
        fi_put(out, 0); for (int i = 0; i < 64; i++) fi_put(out, yq[fi_zz[i]]);
        fi_put(out, 1); for (int i = 0; i < 64; i++) fi_put(out, cq[fi_zz[i]]);
        fi_put(out, 0xff); fi_put(out, 0xc0); fi_put_be16(out, 17); fi_put(out, 8);
        fi_put_be16(out, (uint32_t)im->h); fi_put_be16(out, (uint32_t)im->w); fi_put(out, 3);
        fi_put(out, 1); fi_put(out, 0x22); fi_put(out, 0);
        fi_put(out, 2); fi_put(out, 0x11); fi_put(out, 1);
        fi_put(out, 3); fi_put(out, 0x11); fi_put(out, 1);
        fi_put(out, 0xff); fi_put(out, 0xc4); fi_put_be16(out, 2 + 4 * 17 + 12 + 12 + 162 + 162);
        fi_put(out, 0x00); fi_putn(out, fi_dc_lum_bits, 16); fi_putn(out, fi_dc_vals, 12);
        fi_put(out, 0x10); fi_putn(out, fi_ac_lum_bits, 16); fi_putn(out, fi_ac_lum_vals, 162);
        fi_put(out, 0x01); fi_putn(out, fi_dc_chr_bits, 16); fi_putn(out, fi_dc_vals, 12);
        fi_put(out, 0x11); fi_putn(out, fi_ac_chr_bits, 16); fi_putn(out, fi_ac_chr_vals, 162);
        static const uint8_t sos[14] = {0xff,0xda,0,12,3,1,0x00,2,0x11,3,0x11,0,63,0};
        fi_putn(out, sos, 14);
        fi_msbw w = { out, 0, 0 };
        int py = 0, pcb = 0, pcr = 0;
        for (int my = 0; my < im->h; my += 16)
          for (int mx = 0; mx < im->w; mx += 16) {
            float Y[4][64], CB[64], CR[64];
            memset(CB, 0, sizeof CB); memset(CR, 0, sizeof CR);
            for (int y = 0; y < 16; y++)
              for (int x = 0; x < 16; x++) {
                int sx = mx + x < im->w ? mx + x : im->w - 1, sy = my + y < im->h ? my + y : im->h - 1;
                const uint8_t *s = im->px + ((size_t)sy * (size_t)im->w + (size_t)sx) * 4;
                /* alpha flattened onto white */
                float a = s[3] / 255.0f, r = s[0] * a + 255 * (1 - a), g = s[1] * a + 255 * (1 - a), b = s[2] * a + 255 * (1 - a);
                Y[(y >> 3) * 2 + (x >> 3)][(y & 7) * 8 + (x & 7)] = 0.299f * r + 0.587f * g + 0.114f * b - 128;
                CB[(y >> 1) * 8 + (x >> 1)] += (-0.168736f * r - 0.331264f * g + 0.5f * b) * 0.25f;
                CR[(y >> 1) * 8 + (x >> 1)] += (0.5f * r - 0.418688f * g - 0.081312f * b) * 0.25f;
              }
            for (int k = 0; k < 4; k++) py = fi_jenc_block(&w, Y[k], fyq, py, &ydc, &yac);
            pcb = fi_jenc_block(&w, CB, fcq, pcb, &cdc, &cac);
            pcr = fi_jenc_block(&w, CR, fcq, pcr, &cdc, &cac);
          }
        if (w.n) fi_msb_put(&w, 0x7f, 8 - w.n);
        fi_put(out, 0xff); fi_put(out, 0xd9);
        return !out->err;
      }

      /* ============================================================================
         GIF
         ========================================================================== */

      static int fi_gif_decode(const uint8_t *p, size_t n, fi_img *im) {
        if (n < 13 || (memcmp(p, "GIF87a", 6) && memcmp(p, "GIF89a", 6))) return 0;
        int sw = (int)fi_le16(p + 6), sh = (int)fi_le16(p + 8), flags = p[10];
        uint8_t pal[256][3], gpal[256][3]; int gn = 0;
        memset(gpal, 0, sizeof gpal);
        size_t pos = 13;
        if (flags & 0x80) {
          gn = 2 << (flags & 7);
          if (pos + (size_t)gn * 3 > n) return 0;
          memcpy(gpal, p + pos, (size_t)gn * 3);
          pos += (size_t)gn * 3;
        }
        int trans = -1;
        while (pos < n) {
          int b = p[pos++];
          if (b == 0x3b) break;
          if (b == 0x21) {
            if (pos >= n) return 0;
            int label = p[pos++];
            if (label == 0xf9 && pos + 5 <= n && p[pos] == 4) { if (p[pos + 1] & 1) trans = p[pos + 4]; }
            while (pos < n && p[pos]) { pos += 1 + (size_t)p[pos]; }
            pos++;
            continue;
          }
          if (b != 0x2c || pos + 9 > n) return 0;
          int left = (int)fi_le16(p + pos), top = (int)fi_le16(p + pos + 2), iw = (int)fi_le16(p + pos + 4), ih = (int)fi_le16(p + pos + 6), f = p[pos + 8];
          pos += 9;
          int npal = gn;
          memcpy(pal, gpal, sizeof pal);
          if (f & 0x80) {
            npal = 2 << (f & 7);
            if (pos + (size_t)npal * 3 > n) return 0;
            memset(pal, 0, sizeof pal);
            memcpy(pal, p + pos, (size_t)npal * 3);
            pos += (size_t)npal * 3;
          }
          if (iw == 0 || ih == 0 || pos >= n) return 0;
          int cw = sw > left + iw ? sw : left + iw, chh = sh > top + ih ? sh : top + ih;
          if (sw > 0 && sh > 0 && left + iw <= sw && top + ih <= sh) { cw = sw; chh = sh; }
          if (!fi_dims_ok(cw, chh) || !fi_dims_ok(iw, ih)) return 0;
          int minc = p[pos++];
          if (minc < 2 || minc > 11) return 0;
          /* gather the sub-blocks */
          size_t dl = 0, q = pos;
          while (q < n && p[q]) { dl += p[q]; q += 1 + (size_t)p[q]; }
          uint8_t *data = (uint8_t *)malloc(dl + 1), *idx = (uint8_t *)fi_zalloc((size_t)iw * (size_t)ih, 1);
          uint16_t *prefix = (uint16_t *)malloc(4096 * sizeof(uint16_t));
          uint8_t *suffix = (uint8_t *)malloc(4096), *stack = (uint8_t *)malloc(4097);
          if (!data || !idx || !prefix || !suffix || !stack) { free(data); free(idx); free(prefix); free(suffix); free(stack); return 0; }
          dl = 0; q = pos;
          while (q < n && p[q]) {
            size_t l = p[q];
            if (q + 1 + l > n) l = n - q - 1;
            memcpy(data + dl, p + q + 1, l); dl += l; q += 1 + (size_t)p[q];
          }
          int clear = 1 << minc, eoi = clear + 1, size = minc + 1, avail = clear + 2, old = -1, first = 0;
          for (int i = 0; i < clear; i++) { prefix[i] = 0xffff; suffix[i] = (uint8_t)i; }
          size_t bitpos = 0, outi = 0, total = (size_t)iw * (size_t)ih;
          while (outi < total) {
            if (bitpos + (size_t)size > dl * 8) break;
            int code = 0;
            for (int i = 0; i < size; i++, bitpos++) code |= ((data[bitpos >> 3] >> (bitpos & 7)) & 1) << i;
            if (code == clear) { size = minc + 1; avail = clear + 2; old = -1; continue; }
            if (code == eoi) break;
            if (old < 0) {
              if (code >= clear) break;
              idx[outi++] = (uint8_t)code; old = code; first = code;
              continue;
            }
            int in = code, sp = 0;
            if (code > avail || (code == avail && avail >= 4096)) break;
            if (code == avail) { stack[sp++] = (uint8_t)first; code = old; }
            while (code >= clear) {
              if (sp >= 4096 || code >= 4096) { sp = -1; break; }
              stack[sp++] = suffix[code]; code = prefix[code];
            }
            if (sp < 0) break;
            first = code;
            stack[sp++] = (uint8_t)code;
            while (sp > 0 && outi < total) idx[outi++] = stack[--sp];
            if (avail < 4096) { prefix[avail] = (uint16_t)old; suffix[avail] = (uint8_t)first; avail++; }
            if (avail >= (1 << size) && size < 12) size++;
            old = in;
          }
          free(data); free(prefix); free(suffix); free(stack);
          if (!fi_img_new(im, cw, chh)) { free(idx); return 0; }
          int interlaced = (f & 0x40) != 0;
          static const int ist[4] = {0, 4, 2, 1}, istep[4] = {8, 8, 4, 2};
          int pass = 0, row = 0;
          for (int r = 0; r < ih; r++) {
            int y = r;
            if (interlaced) {
              while (pass < 4 && ist[pass] + row * istep[pass] >= ih) { pass++; row = 0; }
              if (pass >= 4) break;
              y = ist[pass] + row * istep[pass];
              row++;
            }
            for (int x = 0; x < iw; x++) {
              int c = idx[(size_t)r * (size_t)iw + (size_t)x];
              uint8_t *o = im->px + ((size_t)(top + y) * (size_t)cw + (size_t)(left + x)) * 4;
              if (c == trans) continue; /* stays transparent */
              o[0] = pal[c][0]; o[1] = pal[c][1]; o[2] = pal[c][2]; o[3] = 255;
            }
          }
          free(idx);
          return 1;
        }
        return 0;
      }

      /* Palette for GIF: exact when the image has at most 255 opaque colours,
         else median cut over a 5-5-5 histogram. Answers the palette size;
         map555[] (or the exact table) gives each pixel's index. */
      typedef struct { int lo[3], hi[3]; intptr_t count; } fi_box;

      static int fi_gif_encode(const fi_img *im, fi_buf *out) {
        size_t np = (size_t)im->w * (size_t)im->h;
        int trans = 0;
        for (size_t i = 0; i < np; i++) if (im->px[i * 4 + 3] < 128) { trans = 1; break; }
        int maxc = trans ? 255 : 256;
        uint8_t pal[256][3]; int npal = 0;
        uint8_t *ind = (uint8_t *)malloc(np ? np : 1);
        if (!ind) return 0;
        /* exact palette via a small open-addressing hash */
        uint32_t keys[1024]; int16_t vals[1024];
        for (int i = 0; i < 1024; i++) vals[i] = -1;
        int exact = 1;
        for (size_t i = 0; i < np && exact; i++) {
          const uint8_t *s = im->px + i * 4;
          if (s[3] < 128) continue;
          uint32_t k = (uint32_t)s[0] << 16 | (uint32_t)s[1] << 8 | s[2], h = (k * 2654435761u) >> 22;
          while (vals[h] >= 0 && keys[h] != k) h = (h + 1) & 1023;
          if (vals[h] < 0) {
            if (npal >= maxc) { exact = 0; break; }
            keys[h] = k; vals[h] = (int16_t)npal;
            pal[npal][0] = s[0]; pal[npal][1] = s[1]; pal[npal][2] = s[2]; npal++;
          }
        }
        int tidx = 0;
        if (exact) {
          if (trans) tidx = npal++;
          for (size_t i = 0; i < np; i++) {
            const uint8_t *s = im->px + i * 4;
            if (s[3] < 128) { ind[i] = (uint8_t)tidx; continue; }
            uint32_t k = (uint32_t)s[0] << 16 | (uint32_t)s[1] << 8 | s[2], h = (k * 2654435761u) >> 22;
            while (keys[h] != k) h = (h + 1) & 1023;
            ind[i] = (uint8_t)vals[h];
          }
        } else {
          npal = 0; /* the exact attempt overflowed: start the palette again */
          intptr_t *hist = (intptr_t *)calloc(32768, sizeof(intptr_t));
          int16_t *map = (int16_t *)malloc(32768 * sizeof(int16_t));
          if (!hist || !map) { free(hist); free(map); free(ind); return 0; }
          for (size_t i = 0; i < np; i++) {
            const uint8_t *s = im->px + i * 4;
            if (s[3] >= 128) hist[(s[0] >> 3) << 10 | (s[1] >> 3) << 5 | (s[2] >> 3)]++;
          }
          fi_box boxes[256]; int nb = 1;
          int dirty[256]; intptr_t score[256]; int baxis[256];
          boxes[0].lo[0] = boxes[0].lo[1] = boxes[0].lo[2] = 0; boxes[0].hi[0] = boxes[0].hi[1] = boxes[0].hi[2] = 31;
          dirty[0] = 1;
          while (nb < maxc) {
            int best = -1; intptr_t bestv = 0; int axis = 0;
            for (int i = 0; i < nb; i++) {
              if (!dirty[i]) {
                if (score[i] > bestv) { bestv = score[i]; best = i; axis = baxis[i]; }
                continue;
              }
              dirty[i] = 0; score[i] = 0;
              intptr_t cnt = 0;
              int lo[3] = {31, 31, 31}, hi[3] = {0, 0, 0};
              for (int r = boxes[i].lo[0]; r <= boxes[i].hi[0]; r++)
                for (int g = boxes[i].lo[1]; g <= boxes[i].hi[1]; g++)
                  for (int b = boxes[i].lo[2]; b <= boxes[i].hi[2]; b++) {
                    intptr_t c = hist[r << 10 | g << 5 | b];
                    if (!c) continue;
                    cnt += c;
                    if (r < lo[0]) lo[0] = r; if (r > hi[0]) hi[0] = r;
                    if (g < lo[1]) lo[1] = g; if (g > hi[1]) hi[1] = g;
                    if (b < lo[2]) lo[2] = b; if (b > hi[2]) hi[2] = b;
                  }
              boxes[i].count = cnt;
              if (!cnt) continue;
              for (int a = 0; a < 3; a++) { boxes[i].lo[a] = lo[a]; boxes[i].hi[a] = hi[a]; }
              int ax = 0, span = hi[0] - lo[0];
              if (hi[1] - lo[1] > span) { ax = 1; span = hi[1] - lo[1]; }
              if (hi[2] - lo[2] > span) { ax = 2; span = hi[2] - lo[2]; }
              if (span == 0) continue;
              intptr_t v = cnt * (intptr_t)span;
              score[i] = v; baxis[i] = ax;
              if (v > bestv) { bestv = v; best = i; axis = ax; }
            }
            if (best < 0) break;
            fi_box *bx = &boxes[best];
            intptr_t acc = 0, half = bx->count / 2; int cut = bx->lo[axis];
            for (int t = bx->lo[axis]; t < bx->hi[axis]; t++) {
              for (int r = (axis == 0 ? t : bx->lo[0]); r <= (axis == 0 ? t : bx->hi[0]); r++)
                for (int g = (axis == 1 ? t : bx->lo[1]); g <= (axis == 1 ? t : bx->hi[1]); g++)
                  for (int b = (axis == 2 ? t : bx->lo[2]); b <= (axis == 2 ? t : bx->hi[2]); b++) acc += hist[r << 10 | g << 5 | b];
              cut = t;
              if (acc >= half) break;
            }
            boxes[nb] = *bx;
            bx->hi[axis] = cut;
            boxes[nb].lo[axis] = cut + 1;
            dirty[best] = 1; dirty[nb] = 1;
            nb++;
          }
          for (int i = 0; i < nb; i++) {
            double sr = 0, sg = 0, sb = 0, c = 0;
            for (int r = boxes[i].lo[0]; r <= boxes[i].hi[0]; r++)
              for (int g = boxes[i].lo[1]; g <= boxes[i].hi[1]; g++)
                for (int b = boxes[i].lo[2]; b <= boxes[i].hi[2]; b++) {
                  intptr_t h = hist[r << 10 | g << 5 | b];
                  sr += (double)h * (r * 8 + 4); sg += (double)h * (g * 8 + 4); sb += (double)h * (b * 8 + 4); c += (double)h;
                }
            if (c <= 0) c = 1;
            pal[npal][0] = (uint8_t)(sr / c + 0.5); pal[npal][1] = (uint8_t)(sg / c + 0.5); pal[npal][2] = (uint8_t)(sb / c + 0.5);
            npal++;
          }
          for (int k = 0; k < 32768; k++) {
            map[k] = 0;
            if (!hist[k]) continue;
            int r = (k >> 10) * 8 + 4, g = ((k >> 5) & 31) * 8 + 4, b = (k & 31) * 8 + 4;
            intptr_t bd = -1;
            for (int i = 0; i < npal; i++) {
              intptr_t dr = r - pal[i][0], dg = g - pal[i][1], db = b - pal[i][2], d = dr * dr * 2 + dg * dg * 4 + db * db * 3;
              if (bd < 0 || d < bd) { bd = d; map[k] = (int16_t)i; }
            }
          }
          if (trans) tidx = npal++;
          for (size_t i = 0; i < np; i++) {
            const uint8_t *s = im->px + i * 4;
            ind[i] = s[3] < 128 ? (uint8_t)tidx : (uint8_t)map[(s[0] >> 3) << 10 | (s[1] >> 3) << 5 | (s[2] >> 3)];
          }
          free(hist); free(map);
        }
        if (trans) { pal[tidx][0] = pal[tidx][1] = pal[tidx][2] = 0; }
        int bits = 1;
        while ((1 << bits) < npal) bits++;
        fi_putn(out, "GIF89a", 6);
        fi_put_le16(out, (uint32_t)im->w); fi_put_le16(out, (uint32_t)im->h);
        fi_put(out, 0x80 | 0x70 | (bits - 1)); fi_put(out, 0); fi_put(out, 0);
        for (int i = 0; i < (1 << bits); i++) {
          if (i < npal) { fi_put(out, pal[i][0]); fi_put(out, pal[i][1]); fi_put(out, pal[i][2]); }
          else { fi_put(out, 0); fi_put(out, 0); fi_put(out, 0); }
        }
        if (trans) { static const uint8_t g0[3] = {0x21, 0xf9, 4}; fi_putn(out, g0, 3); fi_put(out, 1); fi_put_le16(out, 0); fi_put(out, tidx); fi_put(out, 0); }
        fi_put(out, 0x2c); fi_put_le16(out, 0); fi_put_le16(out, 0); fi_put_le16(out, (uint32_t)im->w); fi_put_le16(out, (uint32_t)im->h); fi_put(out, 0);
        int minc = bits < 2 ? 2 : bits;
        fi_put(out, minc);
        /* LZW (the compress/lzw writer's code-width rules) into a buffer, then sub-blocks */
        fi_buf lz; memset(&lz, 0, sizeof lz);
        fi_lsbw w = { &lz, 0, 0 };
        int32_t *table = (int32_t *)malloc(sizeof(int32_t) * 8192);
        int32_t *tkey = (int32_t *)malloc(sizeof(int32_t) * 8192);
        if (!table || !tkey) { free(table); free(tkey); free(ind); return 0; }
        int clear = 1 << minc, eoi = clear + 1, width = minc + 1, hi = eoi, overflow = clear << 1;
        for (int i = 0; i < 8192; i++) table[i] = -1;
        fi_lsb_put(&w, (uint32_t)clear, width);
        int code = np ? ind[0] : 0;
        for (size_t i = 1; i < np; i++) {
          int lit = ind[i];
          int32_t key = code << 8 | lit;
          uint32_t h = ((uint32_t)key * 2654435761u) >> 19;
          int hit = -1;
          while (table[h] >= 0) { if (tkey[h] == key) { hit = table[h]; break; } h = (h + 1) & 8191; }
          if (hit >= 0) { code = hit; continue; }
          fi_lsb_put(&w, (uint32_t)code, width);
          code = lit;
          hi++;
          if (hi == overflow) { width++; overflow <<= 1; }
          if (hi == 4095) {
            fi_lsb_put(&w, (uint32_t)clear, width);
            width = minc + 1; hi = eoi; overflow = clear << 1;
            for (int k = 0; k < 8192; k++) table[k] = -1;
            continue;
          }
          table[h] = hi; tkey[h] = key;
        }
        if (np) {
          fi_lsb_put(&w, (uint32_t)code, width);
          hi++;
          if (hi == overflow) { width++; overflow <<= 1; }
          if (hi == 4095) { fi_lsb_put(&w, (uint32_t)clear, width); width = minc + 1; }
        }
        fi_lsb_put(&w, (uint32_t)eoi, width);
        fi_lsb_flush(&w);
        for (size_t i = 0; i < lz.n; i += 255) {
          size_t l = lz.n - i < 255 ? lz.n - i : 255;
          fi_put(out, (int)l); fi_putn(out, lz.p + i, l);
        }
        fi_put(out, 0); fi_put(out, 0x3b);
        int ok = !lz.err && !out->err;
        free(lz.p); free(table); free(tkey); free(ind);
        return ok;
      }

      /* ============================================================================
         WebP lossless (VP8L)
         ========================================================================== */

      static const uint8_t fi_vp8l_clorder[19] = {17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15};

      /* value >= 1 -> (prefix symbol, extra bit count, extra bits) */
      static void fi_vp8l_prefix(int v, int *sym, int *nbits, int *extra) {
        int d = v - 1;
        if (d < 4) { *sym = d; *nbits = 0; *extra = 0; return; }
        int hb = 31 - __builtin_clz((unsigned)d), second = (d >> (hb - 1)) & 1;
        *sym = 2 * hb + second; *nbits = hb - 1; *extra = d & ((1 << (hb - 1)) - 1);
      }

      static void fi_vp8l_write_code(fi_lsbw *w, const uint32_t *freq, int n, uint8_t *lens, uint16_t *codes) {
        int used[2], nu = 0;
        for (int i = 0; i < n; i++) if (freq[i]) { if (nu < 2) used[nu] = i; nu++; }
        memset(lens, 0, (size_t)n); memset(codes, 0, (size_t)n * 2);
        if (nu == 0) { used[0] = 0; nu = 1; }
        if (nu <= 2 && used[0] < 256 && (nu == 1 || used[1] < 256)) {
          fi_lsb_put(w, 1, 1);
          fi_lsb_put(w, (uint32_t)(nu - 1), 1);
          if (used[0] < 2) { fi_lsb_put(w, 0, 1); fi_lsb_put(w, (uint32_t)used[0], 1); }
          else { fi_lsb_put(w, 1, 1); fi_lsb_put(w, (uint32_t)used[0], 8); }
          if (nu == 2) { fi_lsb_put(w, (uint32_t)used[1], 8); lens[used[0]] = 1; lens[used[1]] = 1; codes[used[0]] = 0; codes[used[1]] = 1; }
          return;
        }
        fi_huff_lengths(freq, n, 15, lens);
        fi_huff_codes(lens, n, codes, 1);
        /* code-length RLE (16 only right after the same nonzero literal) */
        uint16_t rs[2400]; uint8_t rx[2400]; int nr = 0;
        for (int i = 0; i < n;) {
          int v = lens[i], run = 1;
          while (i + run < n && lens[i + run] == v) run++;
          if (v == 0) {
            int r = run;
            while (r >= 11) { int t = r > 138 ? 138 : r; rs[nr] = 18; rx[nr++] = (uint8_t)(t - 11); r -= t; }
            if (r >= 3) { rs[nr] = 17; rx[nr++] = (uint8_t)(r - 3); r = 0; }
            while (r-- > 0) { rs[nr] = 0; rx[nr++] = 0; }
          } else {
            rs[nr] = (uint16_t)v; rx[nr++] = 0;
            int r = run - 1;
            while (r >= 3) { int t = r > 6 ? 6 : r; rs[nr] = 16; rx[nr++] = (uint8_t)(t - 3); r -= t; }
            while (r-- > 0) { rs[nr] = (uint16_t)v; rx[nr++] = 0; }
          }
          i += run;
        }
        uint32_t cf[19] = {0};
        for (int i = 0; i < nr; i++) cf[rs[i]]++;
        uint8_t cl[19]; uint16_t cc[19];
        int ncl = 0;
        for (int i = 0; i < 19; i++) if (cf[i]) ncl++;
        if (ncl == 1) { memset(cl, 0, sizeof cl); for (int i = 0; i < 19; i++) if (cf[i]) cl[i] = 1; /* plus a dummy */ for (int i = 0; i < 19; i++) if (!cf[i]) { cl[i] = 1; break; } }
        else fi_huff_lengths(cf, 19, 7, cl);
        fi_huff_codes(cl, 19, cc, 1);
        int k = 19;
        while (k > 4 && cl[fi_vp8l_clorder[k - 1]] == 0) k--;
        fi_lsb_put(w, 0, 1);
        fi_lsb_put(w, (uint32_t)(k - 4), 4);
        for (int i = 0; i < k; i++) fi_lsb_put(w, cl[fi_vp8l_clorder[i]], 3);
        fi_lsb_put(w, 0, 1); /* max_symbol: all */
        for (int i = 0; i < nr; i++) {
          fi_lsb_put(w, cc[rs[i]], cl[rs[i]]);
          if (rs[i] == 16) fi_lsb_put(w, rx[i], 2);
          else if (rs[i] == 17) fi_lsb_put(w, rx[i], 3);
          else if (rs[i] == 18) fi_lsb_put(w, rx[i], 7);
        }
      }

      /* Writes an entropy-coded image (no colour cache; LZ77 back-references
         over hash chains), as the main image (with its meta-prefix bit) or a
         transform's sub-image. */
      static int fi_vp8l_entropy_image(fi_lsbw *w, const uint32_t *px, size_t np, int is_main) {
        uint32_t *tok = (uint32_t *)fi_alloc(np, 8);
        int32_t *head = (int32_t *)malloc(sizeof(int32_t) << 16), *prev = (int32_t *)fi_alloc(np, 4);
        if (!tok || !head || !prev) { free(tok); free(head); free(prev); return 0; }
        for (int i = 0; i < 65536; i++) head[i] = -1;
        size_t nt = 0;
        uint32_t fg[280] = {0}, fr[256] = {0}, fb[256] = {0}, fa[256] = {0}, fd[40] = {0};
        for (size_t i = 0; i < np;) {
          int best = 0; size_t bd = 0;
          if (i + 2 < np) {
            uint32_t h = ((px[i] * 2654435761u) ^ (px[i + 1] * 40503u)) >> 16;
            int32_t c = head[h]; int chain = 16;
            size_t maxl = np - i < 4096 ? np - i : 4096;
            while (c >= 0 && chain-- > 0 && i - (size_t)c <= (1u << 20) - 120) {
              size_t l = 0;
              while (l < maxl && px[c + l] == px[i + l]) l++;
              if ((int)l > best) { best = (int)l; bd = i - (size_t)c; if (l == maxl || l >= 256) break; }
              c = prev[c];
            }
            prev[i] = head[h]; head[h] = (int32_t)i;
          }
          if (best >= 3) {
            tok[2 * nt] = (uint32_t)best | 0x80000000u; tok[2 * nt + 1] = (uint32_t)(bd + 120); nt++;
            int s, nb, ex;
            fi_vp8l_prefix(best, &s, &nb, &ex); fg[256 + s]++;
            fi_vp8l_prefix((int)(bd + 120), &s, &nb, &ex); fd[s]++;
            for (size_t j = i + 1; j < i + (size_t)best && j + 2 < np; j++) {
              uint32_t h = ((px[j] * 2654435761u) ^ (px[j + 1] * 40503u)) >> 16;
              prev[j] = head[h]; head[h] = (int32_t)j;
            }
            i += (size_t)best;
          } else {
            uint32_t v = px[i];
            tok[2 * nt] = v & 0x7fffffffu; tok[2 * nt + 1] = v >> 31; nt++;
            fg[(v >> 8) & 255]++; fr[(v >> 16) & 255]++; fb[v & 255]++; fa[v >> 24]++;
            i++;
          }
        }
        fi_lsb_put(w, 0, 1); /* no colour cache */
        if (is_main) fi_lsb_put(w, 0, 1); /* no meta prefix codes */
        uint8_t lg[280], lr[256], lb[256], la[256], ld[40];
        uint16_t cg[280], cr[256], cb[256], ca[256], cd[40];
        fi_vp8l_write_code(w, fg, 280, lg, cg);
        fi_vp8l_write_code(w, fr, 256, lr, cr);
        fi_vp8l_write_code(w, fb, 256, lb, cb);
        fi_vp8l_write_code(w, fa, 256, la, ca);
        fi_vp8l_write_code(w, fd, 40, ld, cd);
        for (size_t t = 0; t < nt; t++) {
          uint32_t a = tok[2 * t], b = tok[2 * t + 1];
          if (a & 0x80000000u) {
            int s, nb, ex, len = (int)(a & 0x7fffffffu);
            fi_vp8l_prefix(len, &s, &nb, &ex);
            fi_lsb_put(w, cg[256 + s], lg[256 + s]); fi_lsb_put(w, (uint32_t)ex, nb);
            fi_vp8l_prefix((int)b, &s, &nb, &ex);
            fi_lsb_put(w, cd[s], ld[s]); fi_lsb_put(w, (uint32_t)ex, nb);
          } else {
            uint32_t v = a | (b << 31);
            uint32_t g = (v >> 8) & 255, r = (v >> 16) & 255, bl = v & 255, al = v >> 24;
            fi_lsb_put(w, cg[g], lg[g]); fi_lsb_put(w, cr[r], lr[r]); fi_lsb_put(w, cb[bl], lb[bl]); fi_lsb_put(w, ca[al], la[al]);
          }
        }
        free(tok); free(head); free(prev);
        return 1;
      }

      static uint32_t fi_sub_px(uint32_t a, uint32_t b) {
        uint32_t ag = 0x00ff00ffu + (a & 0xff00ff00u) - (b & 0xff00ff00u);
        uint32_t rb = 0xff00ff00u + (a & 0x00ff00ffu) - (b & 0x00ff00ffu);
        return (ag & 0xff00ff00u) | (rb & 0x00ff00ffu);
      }

      static uint32_t fi_vp8l_predict(int mode, uint32_t L, uint32_t T, uint32_t TL, uint32_t TR);

      /* The prediction the decoder makes for pixel (x, y) under `mode`. */
      static uint32_t fi_vp8l_pred_at(const uint32_t *px, int w, int x, int y, int mode) {
        size_t i = (size_t)y * (size_t)w + (size_t)x;
        if (y == 0) return x == 0 ? 0xff000000u : px[i - 1];
        if (x == 0) return px[i - (size_t)w];
        return fi_vp8l_predict(mode, px[i - 1], px[i - (size_t)w], px[i - (size_t)w - 1], px[i - (size_t)w + 1]);
      }

      static int fi_webp_encode(const fi_img *im, fi_buf *out) {
        int w = im->w, h = im->h;
        size_t np = (size_t)w * (size_t)h;
        uint32_t *px = (uint32_t *)fi_alloc(np, 4), *res = (uint32_t *)fi_alloc(np, 4);
        const int tb = 5;
        int tw = (w + (1 << tb) - 1) >> tb, th = (h + (1 << tb) - 1) >> tb;
        uint32_t *modes = (uint32_t *)fi_alloc((size_t)tw * (size_t)th, 4);
        if (!px || !res || !modes) { free(px); free(res); free(modes); return 0; }
        int alpha = 0;
        for (size_t i = 0; i < np; i++) {
          const uint8_t *s = im->px + i * 4;
          uint32_t a = s[3], r = (uint32_t)(s[0] - s[1]) & 255, g = s[1], b = (uint32_t)(s[2] - s[1]) & 255;
          if (a != 255) alpha = 1;
          px[i] = a << 24 | r << 16 | g << 8 | b; /* subtract-green applied */
        }
        /* predictor: per 32x32 tile, the mode with the smallest residuals */
        static const int cand[6] = {1, 2, 11, 12, 13, 7};
        for (int ty = 0; ty < th; ty++)
          for (int tx = 0; tx < tw; tx++) {
            int bestm = 1; intptr_t bestc = -1;
            for (int k = 0; k < 6; k++) {
              intptr_t cost = 0;
              for (int y = ty << tb; y < h && y < (ty + 1) << tb; y++)
                for (int x = tx << tb; x < w && x < (tx + 1) << tb; x++) {
                  uint32_t r = fi_sub_px(px[(size_t)y * (size_t)w + (size_t)x], fi_vp8l_pred_at(px, w, x, y, cand[k]));
                  for (int sh = 0; sh < 32; sh += 8) { int8_t v = (int8_t)((r >> sh) & 255); cost += v < 0 ? -v : v; }
                }
              if (bestc < 0 || cost < bestc) { bestc = cost; bestm = cand[k]; }
            }
            modes[(size_t)ty * (size_t)tw + (size_t)tx] = 0xff000000u | (uint32_t)bestm << 8;
          }
        for (int y = 0; y < h; y++)
          for (int x = 0; x < w; x++) {
            int m = (int)((modes[(size_t)(y >> tb) * (size_t)tw + (size_t)(x >> tb)] >> 8) & 15);
            res[(size_t)y * (size_t)w + (size_t)x] = fi_sub_px(px[(size_t)y * (size_t)w + (size_t)x], fi_vp8l_pred_at(px, w, x, y, m));
          }
        fi_buf body; memset(&body, 0, sizeof body);
        fi_lsbw bw = { &body, 0, 0 };
        fi_lsb_put(&bw, 0x2f, 8);
        fi_lsb_put(&bw, (uint32_t)(w - 1), 14);
        fi_lsb_put(&bw, (uint32_t)(h - 1), 14);
        fi_lsb_put(&bw, (uint32_t)alpha, 1);
        fi_lsb_put(&bw, 0, 3);
        fi_lsb_put(&bw, 1, 1); fi_lsb_put(&bw, 2, 2);                          /* subtract green */
        fi_lsb_put(&bw, 1, 1); fi_lsb_put(&bw, 0, 2); fi_lsb_put(&bw, tb - 2, 3); /* predictor */
        int ok = fi_vp8l_entropy_image(&bw, modes, (size_t)tw * (size_t)th, 0);
        fi_lsb_put(&bw, 0, 1); /* no more transforms */
        ok = ok && fi_vp8l_entropy_image(&bw, res, np, 1);
        fi_lsb_flush(&bw);
        ok = ok && !body.err;
        if (ok) {
          size_t pad = body.n & 1;
          fi_putn(out, "RIFF", 4); fi_put_le32(out, (uint32_t)(4 + 8 + body.n + pad));
          fi_putn(out, "WEBPVP8L", 8); fi_put_le32(out, (uint32_t)body.n);
          fi_putn(out, body.p, body.n);
          if (pad) fi_put(out, 0);
        }
        free(body.p); free(px); free(res); free(modes);
        return ok && !out->err;
      }

      /* ---- VP8L decoder ----------------------------------------------------------- */

      typedef fi_zr fi_vr;
      #define fi_vbits fi_zbits

      /* A VP8L prefix code: a single symbol (zero bits) or a canonical table. */
      typedef struct { int single; int sym1; fi_zh *t; } fi_vh;

      static int fi_vh_decode(fi_vr *r, const fi_vh *h) {
        if (h->single) return h->sym1;
        return fi_zdecode(r, h->t);
      }

      static int fi_vh_read(fi_vr *r, int n, fi_vh *h, fi_zh *store) {
        memset(h, 0, sizeof *h);
        h->t = store;
        if (fi_vbits(r, 1)) { /* simple */
          int ns = (int)fi_vbits(r, 1) + 1, first8 = (int)fi_vbits(r, 1);
          int s0 = (int)fi_vbits(r, first8 ? 8 : 1);
          if (s0 >= n) return 0;
          if (ns == 1) { h->single = 1; h->sym1 = s0; return 1; }
          int s1 = (int)fi_vbits(r, 8);
          if (s1 >= n) return 0;
          if (s0 == s1) { h->single = 1; h->sym1 = s0; return 1; }
          /* two one-bit codes: the lower symbol is 0 */
          int a = s0 < s1 ? s0 : s1, b = s0 < s1 ? s1 : s0;
          memset(store->count, 0, sizeof store->count);
          store->count[1] = 2; store->sym[0] = (uint16_t)a; store->sym[1] = (uint16_t)b;
          for (int j = 0; j < 1024; j += 2) { store->fast[j] = (uint16_t)(a | (1 << 12)); store->fast[j + 1] = (uint16_t)(b | (1 << 12)); }
          return 1;
        }
        int nclc = (int)fi_vbits(r, 4) + 4;
        if (nclc > 19) return 0;
        uint8_t cl[19]; memset(cl, 0, sizeof cl);
        for (int i = 0; i < nclc; i++) cl[fi_vp8l_clorder[i]] = (uint8_t)fi_vbits(r, 3);
        fi_zh ch;
        if (!fi_zbuild(&ch, cl, 19)) return 0;
        int nz = 0, only = 0;
        for (int i = 0; i < 19; i++) if (cl[i]) { nz++; only = i; }
        int maxsym = n;
        if (fi_vbits(r, 1)) {
          int lb = 2 + 2 * (int)fi_vbits(r, 3);
          maxsym = 2 + (int)fi_vbits(r, lb);
          if (maxsym > n) return 0;
        }
        uint8_t lens[2400]; memset(lens, 0, (size_t)n);
        int prevlen = 8, i = 0;
        while (i < n && maxsym-- > 0) {
          int s;
          if (nz == 1) s = only;
          else {
            fi_vh tmp; tmp.single = 0; tmp.t = &ch;
            s = fi_vh_decode(r, &tmp);
          }
          if (s < 0 || r->over > 8) return 0;
          if (s < 16) { lens[i++] = (uint8_t)s; if (s) prevlen = s; continue; }
          int rep, val = 0;
          if (s == 16) { rep = 3 + (int)fi_vbits(r, 2); val = prevlen; }
          else if (s == 17) rep = 3 + (int)fi_vbits(r, 3);
          else rep = 11 + (int)fi_vbits(r, 7);
          if (i + rep > n) return 0;
          while (rep--) lens[i++] = (uint8_t)val;
        }
        int used = 0, last = 0;
        for (int k = 0; k < n; k++) if (lens[k]) { used++; last = k; }
        if (used == 0) return 0;
        if (used == 1) { h->single = 1; h->sym1 = last; return 1; }
        if (!fi_zbuild(store, lens, n)) return 0;
        int left = 1;
        for (int l = 1; l < 16; l++) { left <<= 1; left -= store->count[l]; }
        return left == 0; /* VP8L codes are complete */
      }

      static int fi_vp8l_value(fi_vr *r, int sym) {
        if (sym < 4) return sym + 1;
        int eb = (sym - 2) >> 1;
        int off = (2 + (sym & 1)) << eb;
        return off + (int)fi_vbits(r, eb) + 1;
      }

      static const int8_t fi_vp8l_dxy[120][2] = {
        {0,1},{1,0},{1,1},{-1,1},{0,2},{2,0},{1,2},{-1,2},{2,1},{-2,1},{2,2},{-2,2},{0,3},{3,0},{1,3},{-1,3},{3,1},{-3,1},{2,3},{-2,3},
        {3,2},{-3,2},{0,4},{4,0},{1,4},{-1,4},{4,1},{-4,1},{3,3},{-3,3},{2,4},{-2,4},{4,2},{-4,2},{0,5},{3,4},{-3,4},{4,3},{-4,3},{5,0},
        {1,5},{-1,5},{5,1},{-5,1},{2,5},{-2,5},{5,2},{-5,2},{4,4},{-4,4},{3,5},{-3,5},{5,3},{-5,3},{0,6},{6,0},{1,6},{-1,6},{6,1},{-6,1},
        {2,6},{-2,6},{6,2},{-6,2},{4,5},{-4,5},{5,4},{-5,4},{3,6},{-3,6},{6,3},{-6,3},{0,7},{7,0},{1,7},{-1,7},{5,5},{-5,5},{7,1},{-7,1},
        {4,6},{-4,6},{6,4},{-6,4},{2,7},{-2,7},{7,2},{-7,2},{3,7},{-3,7},{7,3},{-7,3},{5,6},{-5,6},{6,5},{-6,5},{8,0},{4,7},{-4,7},{7,4},
        {-7,4},{8,1},{8,2},{6,6},{-6,6},{8,3},{5,7},{-5,7},{7,5},{-7,5},{8,4},{6,7},{-6,7},{7,6},{-7,6},{8,5},{7,7},{-7,7},{8,6},{8,7}};

      typedef struct { fi_vh h[5]; } fi_vgroup;

      /* Decodes an entropy-coded image of w x h ARGB pixels into out. */
      static int fi_vp8l_image(fi_vr *r, int w, int h, uint32_t *out, int is_main, int depth) {
        int ccbits = 0;
        if (fi_vbits(r, 1)) { ccbits = (int)fi_vbits(r, 4); if (ccbits < 1 || ccbits > 11) return 0; }
        int pbits = 0, ngroups = 1, mw = 0;
        uint32_t *meta = NULL;
        if (is_main && fi_vbits(r, 1)) {
          pbits = (int)fi_vbits(r, 3) + 2;
          mw = (w + (1 << pbits) - 1) >> pbits;
          int mh = (h + (1 << pbits) - 1) >> pbits;
          meta = (uint32_t *)fi_alloc((size_t)mw * (size_t)mh, 4);
          if (!meta || depth > 2 || !fi_vp8l_image(r, mw, mh, meta, 0, depth + 1)) { free(meta); return 0; }
          for (intptr_t k = 0; k < (intptr_t)mw * mh; k++) { int g = (int)((meta[k] >> 8) & 0xffff); if (g + 1 > ngroups) ngroups = g + 1; }
          if (ngroups > 4096) { free(meta); return 0; }
        }
        int ccsize = ccbits ? 1 << ccbits : 0;
        int nsz[5] = {256 + 24 + ccsize, 256, 256, 256, 40};
        fi_vgroup *gr = (fi_vgroup *)fi_zalloc((size_t)ngroups, sizeof(fi_vgroup));
        fi_zh *store = (fi_zh *)fi_alloc((size_t)ngroups * 5, sizeof(fi_zh));
        uint32_t *cache = ccsize ? (uint32_t *)calloc((size_t)ccsize, 4) : NULL;
        int ok = 0;
        if (!gr || !store || (ccsize && !cache)) goto done;
        for (int g = 0; g < ngroups; g++)
          for (int k = 0; k < 5; k++)
            if (!fi_vh_read(r, nsz[k], &gr[g].h[k], store + (size_t)g * 5 + k) || r->over > 8) goto done;
        {
          size_t np = (size_t)w * (size_t)h, i = 0;
          while (i < np) {
            if (r->over > 8) goto done;
            int x = (int)(i % (size_t)w), y = (int)(i / (size_t)w);
            fi_vgroup *G = gr;
            if (meta) G = gr + ((meta[(size_t)(y >> pbits) * (size_t)mw + (size_t)(x >> pbits)] >> 8) & 0xffff);
            int s = fi_vh_decode(r, &G->h[0]);
            if (s < 0) goto done;
            if (s < 256) {
              int rr = fi_vh_decode(r, &G->h[1]), bb = fi_vh_decode(r, &G->h[2]), aa = fi_vh_decode(r, &G->h[3]);
              if (rr < 0 || bb < 0 || aa < 0) goto done;
              uint32_t v = (uint32_t)aa << 24 | (uint32_t)rr << 16 | (uint32_t)s << 8 | (uint32_t)bb;
              out[i++] = v;
              if (ccsize) cache[(0x1e35a7bdu * v) >> (32 - ccbits)] = v;
            } else if (s < 256 + 24) {
              int len = fi_vp8l_value(r, s - 256);
              int ds = fi_vh_decode(r, &G->h[4]);
              if (ds < 0 || ds >= 40) goto done;
              int dc = fi_vp8l_value(r, ds);
              intptr_t dist;
              if (dc > 120) dist = dc - 120;
              else { dist = fi_vp8l_dxy[dc - 1][0] + (intptr_t)fi_vp8l_dxy[dc - 1][1] * w; if (dist < 1) dist = 1; }
              if ((size_t)dist > i || (size_t)len > np - i) goto done;
              for (int k = 0; k < len; k++, i++) {
                out[i] = out[i - (size_t)dist];
                if (ccsize) cache[(0x1e35a7bdu * out[i]) >> (32 - ccbits)] = out[i];
              }
            } else {
              int ci = s - 280;
              if (ci >= ccsize) goto done;
              out[i++] = cache[ci];
            }
          }
        }
        ok = 1;
      done:
        free(meta); free(gr); free(store); free(cache);
        return ok;
      }

      static uint32_t fi_add_px(uint32_t a, uint32_t b) {
        return (((a & 0xff00ff00u) + (b & 0xff00ff00u)) & 0xff00ff00u) | (((a & 0x00ff00ffu) + (b & 0x00ff00ffu)) & 0x00ff00ffu);
      }
      static uint32_t fi_avg2(uint32_t a, uint32_t b) { return (((a ^ b) & 0xfefefefeu) >> 1) + (a & b); }
      static int fi_clip255(int v) { return v < 0 ? 0 : v > 255 ? 255 : v; }

      static uint32_t fi_vp8l_predict(int mode, uint32_t L, uint32_t T, uint32_t TL, uint32_t TR) {
        switch (mode) {
        case 0: return 0xff000000u;
        case 1: return L;
        case 2: return T;
        case 3: return TR;
        case 4: return TL;
        case 5: return fi_avg2(fi_avg2(L, TR), T);
        case 6: return fi_avg2(L, TL);
        case 7: return fi_avg2(L, T);
        case 8: return fi_avg2(TL, T);
        case 9: return fi_avg2(T, TR);
        case 10: return fi_avg2(fi_avg2(L, TL), fi_avg2(T, TR));
        case 11: {
          int pa = 0, pl = 0;
          for (int s = 0; s < 32; s += 8) {
            int a = (int)((L >> s) & 255), t = (int)((T >> s) & 255), tl = (int)((TL >> s) & 255);
            int p = a + t - tl;
            pl += abs(p - a); pa += abs(p - t);
          }
          return pl < pa ? L : T;
        }
        case 12: {
          uint32_t o = 0;
          for (int s = 0; s < 32; s += 8) o |= (uint32_t)fi_clip255((int)((L >> s) & 255) + (int)((T >> s) & 255) - (int)((TL >> s) & 255)) << s;
          return o;
        }
        default: {
          uint32_t avg = fi_avg2(L, T), o = 0;
          for (int s = 0; s < 32; s += 8) { int a = (int)((avg >> s) & 255), tl = (int)((TL >> s) & 255); o |= (uint32_t)fi_clip255(a + (a - tl) / 2) << s; }
          return o;
        }
        }
      }

      static int8_t fi_s8(uint32_t v) { return (int8_t)(v & 255); }

      static int fi_webp_decode(const uint8_t *p, size_t n, fi_img *im) {
        if (n < 20 || memcmp(p, "RIFF", 4) || memcmp(p + 8, "WEBP", 4)) return 0;
        size_t pos = 12;
        const uint8_t *vp = NULL; size_t vn = 0;
        while (pos + 8 <= n) {
          uint32_t cl = fi_le32(p + pos + 4);
          if (cl > n - pos - 8) cl = (uint32_t)(n - pos - 8);
          if (!memcmp(p + pos, "VP8L", 4)) { vp = p + pos + 8; vn = cl; break; }
          if (!memcmp(p + pos, "VP8 ", 4)) return 0; /* lossy: not supported */
          pos += 8 + (size_t)cl + (cl & 1);
        }
        if (!vp || vn < 5 || vp[0] != 0x2f) return 0;
        fi_vr r; memset(&r, 0, sizeof r); r.p = vp + 1; r.n = vn - 1;
        int w = (int)fi_vbits(&r, 14) + 1, h = (int)fi_vbits(&r, 14) + 1;
        fi_vbits(&r, 1);
        if (fi_vbits(&r, 3) != 0 || !fi_dims_ok(w, h)) return 0;
        /* transforms */
        int ttype[4], tbits[4], tn = 0, xsize = w, seen = 0;
        uint32_t *tdata[4] = {0};
        int twidth[4];
        int ok = 0;
        uint32_t *px = NULL;
        while (fi_vbits(&r, 1)) {
          if (tn >= 4) goto out;
          int t = (int)fi_vbits(&r, 2);
          if (seen & (1 << t)) goto out;
          seen |= 1 << t;
          ttype[tn] = t; tbits[tn] = 0; twidth[tn] = xsize;
          if (t == 0 || t == 1) {
            int b = (int)fi_vbits(&r, 3) + 2;
            int bw = (xsize + (1 << b) - 1) >> b, bh = (h + (1 << b) - 1) >> b;
            tbits[tn] = b;
            tdata[tn] = (uint32_t *)fi_alloc((size_t)bw * (size_t)bh, 4);
            if (!tdata[tn] || !fi_vp8l_image(&r, bw, bh, tdata[tn], 0, 1)) { tn++; goto out; }
          } else if (t == 3) {
            int nc = (int)fi_vbits(&r, 8) + 1;
            tbits[tn] = nc;
            tdata[tn] = (uint32_t *)calloc(256, 4);
            uint32_t *pal = (uint32_t *)fi_alloc((size_t)nc, 4);
            if (!tdata[tn] || !pal || !fi_vp8l_image(&r, nc, 1, pal, 0, 1)) { free(pal); tn++; goto out; }
            tdata[tn][0] = pal[0];
            for (int k = 1; k < nc; k++) tdata[tn][k] = fi_add_px(pal[k], tdata[tn][k - 1]);
            free(pal);
            int wb = nc > 16 ? 0 : nc > 4 ? 1 : nc > 2 ? 2 : 3;
            xsize = (xsize + (1 << wb) - 1) >> wb;
          }
          tn++;
        }
        px = (uint32_t *)fi_alloc((size_t)w * (size_t)h, 4);
        if (!px || !fi_vp8l_image(&r, xsize, h, px, 1, 0)) goto out;
        for (int k = tn - 1; k >= 0; k--) {
          int W = twidth[k];
          if (ttype[k] == 2) {
            for (size_t i = 0; i < (size_t)W * (size_t)h; i++) {
              uint32_t v = px[i], g = (v >> 8) & 255;
              px[i] = (v & 0xff00ff00u) | ((((v >> 16) + g) & 255) << 16) | ((v + g) & 255);
            }
          } else if (ttype[k] == 0) {
            int b = tbits[k], bw = (W + (1 << b) - 1) >> b;
            for (int y = 0; y < h; y++)
              for (int x = 0; x < W; x++) {
                size_t i = (size_t)y * (size_t)W + (size_t)x;
                uint32_t pred;
                if (y == 0) pred = x == 0 ? 0xff000000u : px[i - 1];
                else if (x == 0) pred = px[i - (size_t)W];
                else {
                  int mode = (int)((tdata[k][(size_t)(y >> b) * (size_t)bw + (size_t)(x >> b)] >> 8) & 15);
                  /* the rightmost column's top-right is the current row's leftmost pixel */
                  uint32_t TR = px[i - (size_t)W + 1];
                  pred = fi_vp8l_predict(mode, px[i - 1], px[i - (size_t)W], px[i - (size_t)W - 1], TR);
                }
                px[i] = fi_add_px(px[i], pred);
              }
          } else if (ttype[k] == 1) {
            int b = tbits[k], bw = (W + (1 << b) - 1) >> b;
            for (int y = 0; y < h; y++)
              for (int x = 0; x < W; x++) {
                size_t i = (size_t)y * (size_t)W + (size_t)x;
                uint32_t m = tdata[k][(size_t)(y >> b) * (size_t)bw + (size_t)(x >> b)];
                int8_t g2r = fi_s8(m), g2b = fi_s8(m >> 8), r2b = fi_s8(m >> 16);
                uint32_t v = px[i];
                int8_t g = fi_s8(v >> 8);
                int rr = (int)((v >> 16) & 255), bb = (int)(v & 255);
                rr = (rr + ((g2r * g) >> 5)) & 255;
                bb = (bb + ((g2b * g) >> 5)) & 255;
                bb = (bb + ((r2b * (int8_t)rr) >> 5)) & 255;
                px[i] = (v & 0xff00ff00u) | ((uint32_t)rr << 16) | (uint32_t)bb;
              }
          } else {
            int nc = tbits[k], wb = nc > 16 ? 0 : nc > 4 ? 1 : nc > 2 ? 2 : 3;
            int pw = (W + (1 << wb) - 1) >> wb;
            uint32_t *np2 = (uint32_t *)fi_alloc((size_t)W * (size_t)h, 4);
            if (!np2) goto out;
            int bpp = 8 >> wb, mask = (1 << bpp) - 1;
            for (int y = 0; y < h; y++)
              for (int x = 0; x < W; x++) {
                uint32_t pk = (px[(size_t)y * (size_t)pw + (size_t)(x >> wb)] >> 8) & 255;
                int idx = wb ? (int)((pk >> ((x & ((1 << wb) - 1)) * bpp)) & (uint32_t)mask) : (int)pk;
                np2[(size_t)y * (size_t)W + (size_t)x] = tdata[k][idx];
              }
            free(px); px = np2;
          }
        }
        if (!fi_img_new(im, w, h)) goto out;
        for (size_t i = 0; i < (size_t)w * (size_t)h; i++) {
          uint32_t v = px[i];
          im->px[i * 4] = (uint8_t)(v >> 16); im->px[i * 4 + 1] = (uint8_t)(v >> 8); im->px[i * 4 + 2] = (uint8_t)v; im->px[i * 4 + 3] = (uint8_t)(v >> 24);
        }
        ok = 1;
      out:
        for (int k = 0; k < 4; k++) free(tdata[k]);
        free(px);
        return ok;
      }

      /* ============================================================================
         Resize (area average, premultiplied alpha) and orientation
         ========================================================================== */

      static int fi_resize(const fi_img *src, fi_img *dst, int nw, int nh) {
        if (!fi_img_new(dst, nw, nh)) return 0;
        int w = src->w, h = src->h;
        float *tmp = (float *)fi_alloc((size_t)nw * (size_t)h, 4 * sizeof(float));
        float *acc = (float *)fi_alloc((size_t)nw, 4 * sizeof(float));
        if (!tmp || !acc) { free(tmp); free(acc); free(dst->px); dst->px = NULL; return 0; }
        double sx = (double)w / nw, sy = (double)h / nh;
        /* horizontal: each output column averages its span of source columns */
        for (int y = 0; y < h; y++) {
          const uint8_t *row = src->px + (size_t)y * (size_t)w * 4;
          float *o = tmp + (size_t)y * (size_t)nw * 4;
          for (int x = 0; x < nw; x++) {
            double a = x * sx, b = (x + 1) * sx;
            int i0 = (int)a, i1 = (int)b; if (i1 >= w) i1 = w - 1;
            float r = 0, g = 0, bl = 0, al = 0, wt = 0;
            for (int i = i0; i <= i1; i++) {
              double lo = i > a ? i : a, hi = i + 1 < b ? i + 1 : b;
              float f = (float)(hi - lo);
              if (f <= 0) continue;
              const uint8_t *s = row + (size_t)i * 4;
              float pa = s[3] * f;
              r += s[0] * pa; g += s[1] * pa; bl += s[2] * pa; al += pa; wt += f;
            }
            if (wt > 0) { o[4 * x] = r / wt; o[4 * x + 1] = g / wt; o[4 * x + 2] = bl / wt; o[4 * x + 3] = al / wt; }
          }
        }
        /* vertical */
        for (int y = 0; y < nh; y++) {
          double a = y * sy, b = (y + 1) * sy;
          int j0 = (int)a, j1 = (int)b; if (j1 >= h) j1 = h - 1;
          memset(acc, 0, (size_t)nw * 4 * sizeof(float));
          float wt = 0;
          for (int j = j0; j <= j1; j++) {
            double lo = j > a ? j : a, hi = j + 1 < b ? j + 1 : b;
            float f = (float)(hi - lo);
            if (f <= 0) continue;
            const float *t = tmp + (size_t)j * (size_t)nw * 4;
            for (int k = 0; k < nw * 4; k++) acc[k] += t[k] * f;
            wt += f;
          }
          uint8_t *o = dst->px + (size_t)y * (size_t)nw * 4;
          for (int x = 0; x < nw; x++) {
            float al = wt > 0 ? acc[4 * x + 3] / wt : 0;
            if (al <= 0.0f) { o[4 * x] = o[4 * x + 1] = o[4 * x + 2] = 0; o[4 * x + 3] = 0; continue; }
            for (int c = 0; c < 3; c++) {
              float v = acc[4 * x + c] / wt / al + 0.5f;
              o[4 * x + c] = v >= 255 ? 255 : v <= 0 ? 0 : (uint8_t)v;
            }
            float va = al + 0.5f;
            o[4 * x + 3] = va >= 255 ? 255 : (uint8_t)va;
          }
        }
        free(tmp); free(acc);
        return 1;
      }

      static int fi_orient(fi_img *im, int o) {
        if (o <= 1 || o > 8) return 1;
        int w = im->w, h = im->h, ow = o >= 5 ? h : w, oh = o >= 5 ? w : h;
        fi_img d;
        if (!fi_img_new(&d, ow, oh)) return 0;
        for (int y = 0; y < oh; y++)
          for (int x = 0; x < ow; x++) {
            int sx, sy;
            switch (o) {
            case 2: sx = w - 1 - x; sy = y; break;
            case 3: sx = w - 1 - x; sy = h - 1 - y; break;
            case 4: sx = x; sy = h - 1 - y; break;
            case 5: sx = y; sy = x; break;
            case 6: sx = y; sy = h - 1 - x; break;
            case 7: sx = w - 1 - y; sy = h - 1 - x; break;
            default: sx = w - 1 - y; sy = x; break;
            }
            memcpy(d.px + ((size_t)y * (size_t)ow + (size_t)x) * 4, im->px + ((size_t)sy * (size_t)w + (size_t)sx) * 4, 4);
          }
        free(im->px);
        *im = d;
        return 1;
      }

      /* ============================================================================
         Entry points
         ========================================================================== */

      /* Decodes any supported format; orient gets the EXIF orientation (1 if
         none), fullw x fullh the stored size. With a target box (boxw, boxh > 0)
         a JPEG may come out shrunk by 2, 4 or 8, never below what the box needs. */
      static int fi_decode(const uint8_t *p, size_t n, fi_img *im, int *orient, int boxw, int boxh, int *fullw, int *fullh) {
        int ok = 0;
        *orient = 1;
        im->px = NULL; im->w = im->h = 0;
        if (n >= 8 && p[0] == 137 && p[1] == 'P') ok = fi_png_decode(p, n, im);
        else if (n >= 3 && p[0] == 0xff && p[1] == 0xd8) return fi_jpeg_decode(p, n, im, orient, boxw, boxh, fullw, fullh);
        else if (n >= 6 && p[0] == 'G' && p[1] == 'I' && p[2] == 'F') ok = fi_gif_decode(p, n, im);
        else if (n >= 12 && !memcmp(p, "RIFF", 4) && !memcmp(p + 8, "WEBP", 4)) ok = fi_webp_decode(p, n, im);
        *fullw = im->w; *fullh = im->h;
        return ok;
      }

      static int fi_encode(const fi_img *im, int fmt, fi_buf *out) {
        switch (fmt) {
        case 1: return fi_png_encode(im, out);
        case 2: return fi_jpeg_encode(im, out, 85);
        case 3: return fi_gif_encode(im, out);
        case 4: return fi_webp_encode(im, out);
        default: return 0;
        }
      }

      static FI_TLS uint8_t *fi_result = NULL;

      /* The image `data` (n bytes) fitted within maxw x maxh (aspect kept, never
         enlarged; EXIF orientation applied) and encoded as fmt: 1 PNG, 2 JPEG,
         3 GIF, 4 WebP (lossless). Answers the encoded bytes (:binstr), or
         no bytes when the input is not a supported, well-formed image. */
      const char *rusp_image_resize(const char *data, intptr_t n, intptr_t maxw, intptr_t maxh, intptr_t fmt) {
        free(fi_result); fi_result = NULL;
        sp_ffi_bin_len = 0;
        fi_budget_used = 0;
        if (!data || n <= 0 || maxw <= 0 || maxh <= 0 || maxw > FI_MAX_DIM || maxh > FI_MAX_DIM) return "";
        fi_img src, dst; int orient, fw = 0, fh = 0;
        if (!fi_decode((const uint8_t *)data, (size_t)n, &src, &orient, (int)maxw, (int)maxh, &fw, &fh)) { free(src.px); return ""; }
        int dw = orient >= 5 ? fh : fw, dh = orient >= 5 ? fw : fh;
        double sw = (double)maxw / dw, sh = (double)maxh / dh, s = sw < sh ? sw : sh;
        if (s > 1.0) s = 1.0;
        intptr_t ow = (intptr_t)(dw * s + 0.5), oh = (intptr_t)(dh * s + 0.5);
        if (ow < 1) ow = 1;
        if (oh < 1) oh = 1;
        int rw = orient >= 5 ? (int)oh : (int)ow, rh = orient >= 5 ? (int)ow : (int)oh;
        int ok;
        if (rw == src.w && rh == src.h) { dst = src; src.px = NULL; ok = 1; }
        else ok = fi_resize(&src, &dst, rw, rh);
        free(src.px);
        if (!ok) return "";
        if (!fi_orient(&dst, orient)) { free(dst.px); return ""; }
        fi_buf out; memset(&out, 0, sizeof out);
        ok = fi_encode(&dst, (int)fmt, &out);
        free(dst.px);
        if (!ok || out.err) { free(out.p); return ""; }
        fi_result = out.p;
        sp_ffi_bin_len = (int)out.n;
        return (const char *)out.p;
      }

      /* Width * 65536 + height of a decodable image (after EXIF orientation),
         or -1. */
      intptr_t rusp_image_size(const char *data, intptr_t n) {
        fi_img im = {0, 0, NULL}; int orient, fw, fh; /* (initialized: freed below even when n <= 0) */
        fi_budget_used = 0;
        if (!data || n <= 0 || !fi_decode((const uint8_t *)data, (size_t)n, &im, &orient, 0, 0, &fw, &fh)) { free(im.px); return -1; }
        intptr_t r = orient >= 5 ? (intptr_t)im.h * 65536 + im.w : (intptr_t)im.w * 65536 + im.h;
        free(im.px);
        return r;
      }

      /* The RGBA pixel at (x, y) of a decodable image as 0xRRGGBBAA, or -1. */
      /* Image.max_memory= : the per-call memory budget in bytes. */
      intptr_t rusp_image_budget(intptr_t bytes) {
        if (bytes > 0) fi_budget_max = bytes;
        return fi_budget_max;
      }

      intptr_t rusp_image_pixel(const char *data, intptr_t n, intptr_t x, intptr_t y) {
        fi_img im = {0, 0, NULL}; int orient, fw, fh;
        fi_budget_used = 0;
        if (!data || n <= 0 || !fi_decode((const uint8_t *)data, (size_t)n, &im, &orient, 0, 0, &fw, &fh)) { free(im.px); return -1; }
        intptr_t r = -1;
        if (fi_orient(&im, orient) && x >= 0 && y >= 0 && x < im.w && y < im.h) {
          const uint8_t *p = im.px + ((size_t)y * (size_t)im.w + (size_t)x) * 4;
          r = (intptr_t)p[0] << 24 | (intptr_t)p[1] << 16 | (intptr_t)p[2] << 8 | p[3];
        }
        free(im.px);
        return r;
      }
    C

    ffi_func :rusp_image_resize, [:str, :long, :long, :long, :long], :binstr, blocking: true
    ffi_func :rusp_image_budget, [:long], :long
    ffi_func :rusp_image_size, [:str, :long], :long, blocking: true
    ffi_func :rusp_image_pixel, [:str, :long, :long, :long], :long, blocking: true

    MAX_SIDE = 16_384

    # The memory one variant may use (decode + resize + encode), bytes.
    def self.max_memory=(bytes)
      Image.rusp_image_budget(bytes)
    end

    def self.max_memory
      Image.rusp_image_budget(0)
    end

    Image.rusp_image_budget((ENV["RUSP_IMAGE_MAX_MB"] || "512").to_i * 1024 * 1024) if ENV["RUSP_IMAGE_MAX_MB"]

    # The C format code for a file extension (0: not one Rusp writes).
    #: (String) -> Integer
    def self.format_code(ext)
      case ext
      when "png" then 1
      when "jpg", "jpeg" then 2
      when "gif" then 3
      when "webp" then 4
      else 0
      end
    end

    # `bytes` (an image file) fitted within width x height, keeping its
    # aspect and never enlarging it, encoded as `format` (png, jpg, jpeg,
    # gif, webp); nil if it is not an image Rusp can read.
    #: (String, Integer, Integer, String) -> String?
    def self.resize(bytes, width, height, format)
      f = Image.format_code(format)
      return nil if f == 0 || width <= 0 || height <= 0 || bytes.empty?
      # No image is wider than MAX_SIDE, and none is enlarged: a bigger box changes nothing.
      w = width > MAX_SIDE ? MAX_SIDE : width
      h = height > MAX_SIDE ? MAX_SIDE : height
      out = Image.rusp_image_resize(bytes, bytes.bytesize, w, h, f)
      out.empty? ? nil : out.b
    end

    # [width, height] as displayed (EXIF orientation applied), or nil.
    #: (String) -> Array[Integer]?
    def self.size(bytes)
      return nil if bytes.empty?
      v = Image.rusp_image_size(bytes, bytes.bytesize)
      v < 0 ? nil : [v >> 16, v & 0xffff]
    end

    # The pixel at (x, y) as 0xRRGGBBAA, or -1 (tests and diagnostics).
    #: (String, Integer, Integer) -> Integer
    def self.pixel(bytes, x, y)
      return -1 if bytes.empty?
      Image.rusp_image_pixel(bytes, bytes.bytesize, x, y)
    end
  end
end
