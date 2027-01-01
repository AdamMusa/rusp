# Rusp::Gzip -- gzip (RFC 1952) of Rusp's own: DEFLATE (RFC 1951) with
# LZ77 over hash chains and lazy matching (zlib's deflate_slow, with its
# per-level good/lazy/nice/chain settings), dynamic Huffman blocks (fixed
# or stored when smaller), and CRC-32. For responses compressed once and
# served many times (Rusp::PageCache keeps both forms of a cached page).
# No C library is linked (the framework's one library is vendor/sqlite).
#
#   Rusp::Gzip.compress(html)          # level 6
#   Rusp::Gzip.compress(html, 1)       # fastest
#   Rusp::Gzip.accepts?(request)       # Accept-Encoding allows gzip?
module Rusp
  module Gzip
    ffi_source <<-C
      #include <stdlib.h>
      #include <string.h>
      #include <stdint.h>
      #include <pthread.h>

      /* ---- CRC-32 (IEEE, reflected), slicing by 8 ---- */
      static uint32_t rusp_crc_t[8][256];
      static int rusp_crc_ready = 0;
      /* (tables built once per process, pthread_once: threaded event loops) */
      static void rusp_crc_init_once(void) {
        for (uint32_t i = 0; i < 256; i++) {
          uint32_t c = i;
          for (int k = 0; k < 8; k++) c = (c & 1) ? 0xedb88320u ^ (c >> 1) : c >> 1;
          rusp_crc_t[0][i] = c;
        }
        for (uint32_t i = 0; i < 256; i++)
          for (int t = 1; t < 8; t++)
            rusp_crc_t[t][i] = (rusp_crc_t[t - 1][i] >> 8) ^ rusp_crc_t[0][rusp_crc_t[t - 1][i] & 0xff];
        rusp_crc_ready = 1;
      }
      static pthread_once_t rusp_crc_once = PTHREAD_ONCE_INIT;
      static void rusp_crc_init(void) { pthread_once(&rusp_crc_once, rusp_crc_init_once); }
      static uint32_t rusp_crc_update(uint32_t crc, const unsigned char *p, size_t n) {
        rusp_crc_init();
        uint32_t c = ~crc;
        while (n >= 8) {
          uint32_t a = c ^ ((uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24);
          uint32_t b = (uint32_t)p[4] | (uint32_t)p[5] << 8 | (uint32_t)p[6] << 16 | (uint32_t)p[7] << 24;
          c = rusp_crc_t[7][a & 0xff] ^ rusp_crc_t[6][(a >> 8) & 0xff] ^ rusp_crc_t[5][(a >> 16) & 0xff] ^ rusp_crc_t[4][a >> 24] ^
              rusp_crc_t[3][b & 0xff] ^ rusp_crc_t[2][(b >> 8) & 0xff] ^ rusp_crc_t[1][(b >> 16) & 0xff] ^ rusp_crc_t[0][b >> 24];
          p += 8; n -= 8;
        }
        while (n--) c = rusp_crc_t[0][(c ^ *p++) & 0xff] ^ (c >> 8);
        return ~c;
      }

      /* ---- DEFLATE tables ---- */
      static const uint16_t rusp_len_base[29] = {3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258};
      static const uint8_t rusp_len_extra[29] = {0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0};
      static const uint16_t rusp_dist_base[30] = {1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577};
      static const uint8_t rusp_dist_extra[30] = {0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13};
      static const uint8_t rusp_cl_order[19] = {16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15};
      static uint8_t rusp_len_sym[259];   /* match length -> code - 257 */
      static uint8_t rusp_dist_sym[512];  /* (d-1) < 256: [d-1]; else [256 + ((d-1) >> 7)] */
      static uint8_t rusp_fix_ll[288], rusp_fix_d[30];
      static uint16_t rusp_fix_ll_code[288], rusp_fix_d_code[30];
      static int rusp_defl_ready = 0;

      static uint16_t rusp_rev(uint32_t c, int n) {
        uint32_t r = 0;
        for (int i = 0; i < n; i++) { r = (r << 1) | (c & 1); c >>= 1; }
        return (uint16_t)r;
      }
      /* canonical Huffman codes (bit-reversed for an LSB-first writer) from lengths */
      static void rusp_codes(const uint8_t *len, int n, uint16_t *code) {
        int count[16] = {0};
        uint32_t next[16];
        for (int i = 0; i < n; i++) count[len[i]]++;
        count[0] = 0;
        uint32_t c = 0;
        for (int b = 1; b < 16; b++) { c = (c + count[b - 1]) << 1; next[b] = c; }
        for (int i = 0; i < n; i++) code[i] = len[i] ? rusp_rev(next[len[i]]++, len[i]) : 0;
      }
      static void rusp_defl_init_once(void) {
        for (int s = 0; s < 29; s++) {
          int hi = s == 28 ? 258 : rusp_len_base[s + 1] - 1;
          if (s == 27) hi = 257;
          for (int l = rusp_len_base[s]; l <= hi && l <= 258; l++) rusp_len_sym[l] = (uint8_t)s;
        }
        rusp_len_sym[258] = 28;
        for (int s = 0; s < 30; s++) {
          int hi = s == 29 ? 32768 : rusp_dist_base[s + 1] - 1;
          for (int d = rusp_dist_base[s]; d <= hi; d++) {
            if (d - 1 < 256) rusp_dist_sym[d - 1] = (uint8_t)s;
            else rusp_dist_sym[256 + ((d - 1) >> 7)] = (uint8_t)s;
          }
        }
        for (int i = 0; i < 288; i++) rusp_fix_ll[i] = i < 144 ? 8 : i < 256 ? 9 : i < 280 ? 7 : 8;
        for (int i = 0; i < 30; i++) rusp_fix_d[i] = 5;
        rusp_codes(rusp_fix_ll, 288, rusp_fix_ll_code);
        rusp_codes(rusp_fix_d, 30, rusp_fix_d_code);
        rusp_defl_ready = 1;
      }
      static pthread_once_t rusp_defl_once = PTHREAD_ONCE_INIT;
      static void rusp_defl_init(void) { pthread_once(&rusp_defl_once, rusp_defl_init_once); }
      static int rusp_dsym(int d) { return d <= 256 ? rusp_dist_sym[d - 1] : rusp_dist_sym[256 + ((d - 1) >> 7)]; }

      /* Huffman code lengths for freq[0..n), none longer than maxbits
         (frequencies are flattened until the tree fits). */
      static void rusp_huff(const uint32_t *freq_in, int n, int maxbits, uint8_t *len) {
        uint32_t freq[320], w[640];
        int syms[320], parent[640], depth[640];
        for (int i = 0; i < n; i++) freq[i] = freq_in[i];
        for (;;) {
          int m = 0;
          for (int i = 0; i < n; i++) { len[i] = 0; if (freq[i]) syms[m++] = i; }
          if (m == 0) return;
          if (m == 1) { len[syms[0]] = 1; return; }
          for (int i = 1; i < m; i++) { /* insertion sort by frequency */
            int s = syms[i], j = i - 1;
            while (j >= 0 && freq[syms[j]] > freq[s]) { syms[j + 1] = syms[j]; j--; }
            syms[j + 1] = s;
          }
          for (int k = 0; k < m; k++) w[k] = freq[syms[k]];
          int li = 0, ii = m;
          for (int nx = m; nx < 2 * m - 1; nx++) {
            int a, b;
            if (li < m && (ii >= nx || w[li] <= w[ii])) a = li++; else a = ii++;
            if (li < m && (ii >= nx || w[li] <= w[ii])) b = li++; else b = ii++;
            w[nx] = w[a] + w[b];
            parent[a] = nx; parent[b] = nx;
          }
          depth[2 * m - 2] = 0;
          for (int k = 2 * m - 3; k >= 0; k--) depth[k] = depth[parent[k]] + 1;
          int maxd = 0;
          for (int k = 0; k < m; k++) { len[syms[k]] = (uint8_t)depth[k]; if (depth[k] > maxd) maxd = depth[k]; }
          if (maxd <= maxbits) return;
          for (int i = 0; i < n; i++) if (freq[i]) freq[i] = (freq[i] >> 1) | 1;
        }
      }
      /* a code needs two symbols at least (one of length 1 is incomplete) */
      static void rusp_two(uint8_t *len, int n) {
        int used = 0, first = -1;
        for (int i = 0; i < n; i++) if (len[i]) { used++; if (first < 0) first = i; }
        if (used >= 2) return;
        if (used == 0) { len[0] = 1; len[1] = 1; return; }
        len[first] = 1;
        len[first == 0 ? 1 : 0] = 1;
      }

      typedef struct { unsigned char *out; size_t pos; uint64_t bits; int nbits; } rusp_bw;
      static void rusp_put(rusp_bw *b, uint32_t v, int n) {
        b->bits |= (uint64_t)v << b->nbits;
        b->nbits += n;
        while (b->nbits >= 8) { b->out[b->pos++] = (unsigned char)b->bits; b->bits >>= 8; b->nbits -= 8; }
      }
      static void rusp_align(rusp_bw *b) {
        if (b->nbits > 0) { b->out[b->pos++] = (unsigned char)b->bits; b->bits = 0; b->nbits = 0; }
      }

      /* A block's symbols: lit (dist 0) or (length, distance). */
      typedef struct { uint16_t lit; uint16_t dist; } rusp_sym;

      static void rusp_emit_syms(rusp_bw *b, const rusp_sym *s, int ns, const uint8_t *ll, const uint16_t *llc,
                                  const uint8_t *dl, const uint16_t *dc) {
        for (int i = 0; i < ns; i++) {
          if (s[i].dist == 0) { rusp_put(b, llc[s[i].lit], ll[s[i].lit]); continue; }
          int l = s[i].lit, d = s[i].dist;
          int ls = rusp_len_sym[l];
          rusp_put(b, llc[257 + ls], ll[257 + ls]);
          if (rusp_len_extra[ls]) rusp_put(b, (uint32_t)(l - rusp_len_base[ls]), rusp_len_extra[ls]);
          int ds = rusp_dsym(d);
          rusp_put(b, dc[ds], dl[ds]);
          if (rusp_dist_extra[ds]) rusp_put(b, (uint32_t)(d - rusp_dist_base[ds]), rusp_dist_extra[ds]);
        }
        rusp_put(b, llc[256], ll[256]);
      }

      /* raw as stored blocks (65,535 bytes at most each) */
      static void rusp_stored(rusp_bw *b, const unsigned char *raw, size_t rawlen, int last) {
        uint64_t chunks = rawlen == 0 ? 1 : (rawlen + 65534) / 65535;
        size_t off = 0;
        for (uint64_t c = 0; c < chunks; c++) {
          size_t take = rawlen - off > 65535 ? 65535 : rawlen - off;
          rusp_put(b, (last && c == chunks - 1) ? 1 : 0, 1);
          rusp_put(b, 0, 2);
          rusp_align(b);
          b->out[b->pos++] = (unsigned char)take; b->out[b->pos++] = (unsigned char)(take >> 8);
          b->out[b->pos++] = (unsigned char)~take; b->out[b->pos++] = (unsigned char)(~take >> 8);
          memcpy(b->out + b->pos, raw + off, take);
          b->pos += take; off += take;
        }
      }

      /* Writes one block (the smallest of dynamic, fixed and stored). */
      static void rusp_block(rusp_bw *b, const rusp_sym *s, int ns, const unsigned char *raw, size_t rawlen, int last) {
        uint32_t fll[286], fd[30];
        memset(fll, 0, sizeof fll); memset(fd, 0, sizeof fd);
        uint64_t extra = 0;
        for (int i = 0; i < ns; i++) {
          if (s[i].dist == 0) { fll[s[i].lit]++; continue; }
          int ls = rusp_len_sym[s[i].lit], ds = rusp_dsym(s[i].dist);
          fll[257 + ls]++; fd[ds]++;
          extra += rusp_len_extra[ls] + rusp_dist_extra[ds];
        }
        fll[256] = 1;
        uint8_t ll[286], dl[30];
        rusp_huff(fll, 286, 15, ll); rusp_two(ll, 286);
        rusp_huff(fd, 30, 15, dl); rusp_two(dl, 30);
        int hlit = 286; while (hlit > 257 && ll[hlit - 1] == 0) hlit--;
        int hdist = 30; while (hdist > 1 && dl[hdist - 1] == 0) hdist--;
        /* run-length coded code lengths */
        uint8_t all[316], rle_sym[316], rle_ext[316];
        int na = 0, nr = 0;
        for (int i = 0; i < hlit; i++) all[na++] = ll[i];
        for (int i = 0; i < hdist; i++) all[na++] = dl[i];
        for (int i = 0; i < na;) {
          int cur = all[i], run = 1;
          while (i + run < na && all[i + run] == cur) run++;
          if (cur == 0 && run >= 3) {
            int r = run > 138 ? 138 : run;
            if (r >= 11) { rle_sym[nr] = 18; rle_ext[nr++] = (uint8_t)(r - 11); }
            else { rle_sym[nr] = 17; rle_ext[nr++] = (uint8_t)(r - 3); }
            i += r;
          } else if (cur != 0 && run >= 4) {
            rle_sym[nr] = (uint8_t)cur; rle_ext[nr++] = 0;
            int r = run - 1 > 6 ? 6 : run - 1;
            rle_sym[nr] = 16; rle_ext[nr++] = (uint8_t)(r - 3);
            i += 1 + r;
          } else {
            rle_sym[nr] = (uint8_t)cur; rle_ext[nr++] = 0;
            i++;
          }
        }
        uint32_t fcl[19]; memset(fcl, 0, sizeof fcl);
        for (int i = 0; i < nr; i++) fcl[rle_sym[i]]++;
        uint8_t cl[19];
        rusp_huff(fcl, 19, 7, cl); rusp_two(cl, 19);
        int hclen = 19; while (hclen > 4 && cl[rusp_cl_order[hclen - 1]] == 0) hclen--;
        /* sizes in bits */
        uint64_t dyn = 3 + 5 + 5 + 4 + 3 * (uint64_t)hclen, fix = 3;
        for (int i = 0; i < nr; i++) dyn += cl[rle_sym[i]] + (rle_sym[i] == 16 ? 2 : rle_sym[i] == 17 ? 3 : rle_sym[i] == 18 ? 7 : 0);
        for (int i = 0; i < 286; i++) { dyn += (uint64_t)fll[i] * ll[i]; fix += (uint64_t)fll[i] * rusp_fix_ll[i]; }
        for (int i = 0; i < 30; i++) { dyn += (uint64_t)fd[i] * dl[i]; fix += (uint64_t)fd[i] * 5; }
        dyn += extra; fix += extra;
        uint64_t chunks = rawlen == 0 ? 1 : (rawlen + 65534) / 65535;
        uint64_t stored = 8 * ((uint64_t)rawlen + 5 * chunks) + 7;
        if (stored < dyn && stored < fix) {
          rusp_stored(b, raw, rawlen, last);
          return;
        }
        rusp_put(b, last ? 1 : 0, 1);
        if (fix <= dyn) {
          rusp_put(b, 1, 2);
          rusp_emit_syms(b, s, ns, rusp_fix_ll, rusp_fix_ll_code, rusp_fix_d, rusp_fix_d_code);
          return;
        }
        rusp_put(b, 2, 2);
        rusp_put(b, (uint32_t)(hlit - 257), 5);
        rusp_put(b, (uint32_t)(hdist - 1), 5);
        rusp_put(b, (uint32_t)(hclen - 4), 4);
        for (int i = 0; i < hclen; i++) rusp_put(b, cl[rusp_cl_order[i]], 3);
        uint16_t clc[19], llc[286], dc[30];
        rusp_codes(cl, 19, clc);
        rusp_codes(ll, 286, llc);
        rusp_codes(dl, 30, dc);
        for (int i = 0; i < nr; i++) {
          int sy = rle_sym[i];
          rusp_put(b, clc[sy], cl[sy]);
          if (sy == 16) rusp_put(b, rle_ext[i], 2);
          else if (sy == 17) rusp_put(b, rle_ext[i], 3);
          else if (sy == 18) rusp_put(b, rle_ext[i], 7);
        }
        rusp_emit_syms(b, s, ns, ll, llc, dl, dc);
      }

      #define RUSP_WSIZE 32768
      #define RUSP_WMASK (RUSP_WSIZE - 1)
      #define RUSP_HBITS 15
      #define RUSP_HSIZE (1 << RUSP_HBITS)
      #define RUSP_SYMS 16384
      static const int rusp_cfg[10][4] = { /* good, lazy, nice, chain (zlib's configuration_table) */
        {0, 0, 0, 0}, {4, 4, 8, 4}, {4, 5, 16, 8}, {4, 6, 32, 32}, {4, 4, 16, 16},
        {8, 16, 32, 32}, {8, 16, 128, 128}, {8, 32, 128, 256}, {32, 128, 258, 1024}, {32, 258, 258, 4096} };

      static _Thread_local unsigned char *rusp_gz_buf = NULL;
      static _Thread_local size_t rusp_gz_cap = 0;
      static _Thread_local int32_t *rusp_gz_prev = NULL;
      static _Thread_local int32_t *rusp_gz_head = NULL;
      static _Thread_local rusp_sym *rusp_gz_syms = NULL;

      #define RUSP_HASH(p) ((((uint32_t)d[p] << 10) ^ ((uint32_t)d[(p) + 1] << 5) ^ (uint32_t)d[(p) + 2]) & (RUSP_HSIZE - 1))

      /* The output and match buffers for n input bytes (0 on success). */
      static int rusp_gz_prepare(intptr_t n) {
        rusp_defl_init();
        size_t cap = (size_t)n + (size_t)n / 256 + 1024;
        if (cap > rusp_gz_cap) {
          unsigned char *nb = (unsigned char *)realloc(rusp_gz_buf, cap);
          if (!nb) return -1;
          rusp_gz_buf = nb; rusp_gz_cap = cap;
        }
        /* prev links the positions of the last window only (by position
           modulo its size): matches are never farther than the window, so
           a 32 K-entry table serves an input of any length */
        if (!rusp_gz_prev) {
          rusp_gz_prev = (int32_t *)malloc(RUSP_WSIZE * sizeof(int32_t));
          if (!rusp_gz_prev) return -1;
        }
        if (!rusp_gz_head) rusp_gz_head = (int32_t *)malloc(RUSP_HSIZE * sizeof(int32_t));
        if (!rusp_gz_syms) rusp_gz_syms = (rusp_sym *)malloc(RUSP_SYMS * sizeof(rusp_sym));
        if (!rusp_gz_head || !rusp_gz_syms) return -1;
        return 0;
      }

      /* DEFLATE blocks for d[0..len) into b (the LZ77 window starts empty:
         nothing refers to bytes before d); the final block is marked last
         only when `last`. */
      static void rusp_deflate_into(rusp_bw *bp, const unsigned char *d, intptr_t len, intptr_t level, int last) {
        rusp_bw b = *bp;
        int32_t *head = rusp_gz_head, *prev = rusp_gz_prev;
        rusp_sym *syms = rusp_gz_syms;
        for (int i = 0; i < RUSP_HSIZE; i++) head[i] = -1;
        int good = rusp_cfg[level][0], lazy = rusp_cfg[level][1], nice = rusp_cfg[level][2], chain0 = rusp_cfg[level][3];
        int ns = 0;
        intptr_t blk = 0, done = 0;
        if (level == 0) {
          rusp_stored(&b, d, (size_t)len, last);
        } else {
          intptr_t s = 0;
          int prev_len = 2, prev_dist = 0, avail = 0;
          #define RUSP_FLUSH_IF_FULL() do { if (ns == RUSP_SYMS) { rusp_block(&b, syms, ns, d + blk, (size_t)(done - blk), 0); ns = 0; blk = done; } } while (0)
          while (s < len) {
            int cur_len = 2, cur_dist = 0;
            int32_t cand = -1;
            if (s + 2 < len) { uint32_t h = RUSP_HASH(s); cand = head[h]; prev[s & RUSP_WMASK] = cand; head[h] = (int32_t)s; }
            if (cand >= 0 && prev_len < lazy && s - cand < RUSP_WSIZE) {
              intptr_t maxlen = len - s > 258 ? 258 : len - s;
              int best = prev_len, chain = prev_len >= good ? chain0 >> 2 : chain0;
              if (best < maxlen) {
                /* (strictly inside the window: the slot of a position a
                   whole window back is already the current one's) */
                while (cand >= 0 && s - cand < RUSP_WSIZE && chain-- > 0) {
                  if (d[cand + best] == d[s + best] && d[cand] == d[s] && d[cand + 1] == d[s + 1]) {
                    int l = 2;
                    while (l < maxlen && d[cand + l] == d[s + l]) l++;
                    if (l > best) {
                      best = l; cur_dist = (int)(s - cand);
                      if (l >= nice || l >= maxlen) break;
                    }
                  }
                  cand = prev[cand & RUSP_WMASK];
                }
                if (cur_dist > 0) cur_len = best;
                if (cur_len == 3 && cur_dist > 4096) cur_len = 2; /* zlib's TOO_FAR */
              }
            }
            if (prev_len >= 3 && cur_len <= prev_len) {
              syms[ns].lit = (uint16_t)prev_len; syms[ns].dist = (uint16_t)prev_dist; ns++;
              intptr_t end = s - 1 + prev_len;
              done = end;
              for (intptr_t p = s + 1; p < end; p++)
                if (p + 2 < len) { uint32_t h = RUSP_HASH(p); prev[p & RUSP_WMASK] = head[h]; head[h] = (int32_t)p; }
              s = end; avail = 0; prev_len = 2;
              RUSP_FLUSH_IF_FULL();
            } else {
              if (avail) {
                syms[ns].lit = d[s - 1]; syms[ns].dist = 0; ns++;
                done = s;
                RUSP_FLUSH_IF_FULL();
              }
              avail = 1; prev_len = cur_len; prev_dist = cur_dist; s++;
            }
          }
          if (avail) { syms[ns].lit = d[s - 1]; syms[ns].dist = 0; ns++; done = s; }
          rusp_block(&b, syms, ns, d + blk, (size_t)(done - blk), last);
          #undef RUSP_FLUSH_IF_FULL
        }
        *bp = b;
      }

      /* gzip(data[0..n)) at `level` (0-9) as a binary String; empty on failure. */
      const char *rusp_gzip(const char *data, intptr_t n, intptr_t level) {
        sp_ffi_bin_len = 0;
        if (n < 0) return "";
        if (level < 0 || level > 9) level = 6;
        if (rusp_gz_prepare(n) != 0) return "";
        const unsigned char *d = (const unsigned char *)data;
        rusp_bw b = { rusp_gz_buf, 0, 0, 0 };
        static const unsigned char hdr[10] = {0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3};
        memcpy(b.out, hdr, 10);
        if (level == 9) b.out[8] = 2; else if (level == 1) b.out[8] = 4;
        b.pos = 10;
        rusp_deflate_into(&b, d, n, level, 1);
        rusp_align(&b);
        uint32_t crc = rusp_crc_update(0, d, (size_t)n);
        for (int i = 0; i < 4; i++) b.out[b.pos++] = (unsigned char)(crc >> (8 * i));
        for (int i = 0; i < 4; i++) b.out[b.pos++] = (unsigned char)((uint32_t)n >> (8 * i));
        sp_ffi_bin_len = (int)b.pos;
        return (const char *)b.out;
      }

      /* One part of a raw DEFLATE stream (Rusp::PageCache): the blocks of
         data[0..n), compressed on their own (nothing refers to an earlier
         part), then -- unless `last` -- an empty stored block, so the part
         ends on a byte boundary (zlib's full flush). Bytes of the caller's
         (a stored block) can then go between two parts and the whole is
         still one valid stream. Empty on failure. */
      const char *rusp_gzs_part(const char *data, intptr_t n, intptr_t level, intptr_t last) {
        sp_ffi_bin_len = 0;
        if (n < 0) return "";
        if (level < 0 || level > 9) level = 6;
        if (rusp_gz_prepare(n) != 0) return "";
        const unsigned char *d = (const unsigned char *)data;
        rusp_bw b = { rusp_gz_buf, 0, 0, 0 };
        rusp_deflate_into(&b, d, n, level, last ? 1 : 0);
        if (last) rusp_align(&b);
        else rusp_stored(&b, d, 0, 0);
        sp_ffi_bin_len = (int)b.pos;
        return (const char *)b.out;
      }

      /* CRC-32 of A then B from crc(A), crc(B) and B's length: zlib's
         crc32_combine, by squaring the GF(2) operator that appends one
         zero bit (32x32 bit matrices, O(log len2)). */
      static uint32_t rusp_gf2_times(const uint32_t *mat, uint32_t vec) {
        uint32_t sum = 0;
        while (vec) { if (vec & 1) sum ^= *mat; vec >>= 1; mat++; }
        return sum;
      }
      static void rusp_gf2_square(uint32_t *sq, const uint32_t *mat) {
        for (int k = 0; k < 32; k++) sq[k] = rusp_gf2_times(mat, mat[k]);
      }
      intptr_t rusp_crc32_combine(intptr_t crc1l, intptr_t crc2l, intptr_t len2) {
        uint32_t crc1 = (uint32_t)crc1l, crc2 = (uint32_t)crc2l;
        if (len2 <= 0) return (intptr_t)(crc1 ^ crc2); /* (B empty: its CRC is 0) */
        uint32_t even[32], odd[32];
        odd[0] = 0xedb88320u; /* the operator for one zero bit */
        uint32_t row = 1;
        for (int k = 1; k < 32; k++) { odd[k] = row; row <<= 1; }
        rusp_gf2_square(even, odd); /* two zero bits */
        rusp_gf2_square(odd, even); /* four */
        do {
          rusp_gf2_square(even, odd); /* the first square gives one zero byte */
          if (len2 & 1) crc1 = rusp_gf2_times(even, crc1);
          len2 >>= 1;
          if (len2 == 0) break;
          rusp_gf2_square(odd, even);
          if (len2 & 1) crc1 = rusp_gf2_times(odd, crc1);
          len2 >>= 1;
        } while (len2 != 0);
        return (intptr_t)(crc1 ^ crc2);
      }

      /* Holes of a fixed length in a page whose bytes are otherwise fixed
         (Rusp::PageCache): CRC-32 is affine, so crc(page with t in every
         hole) = crc(page with zeros there) ^ M * crc0(t), crc0 the raw CRC
         register (no initial or final inversion) and M the XOR, over the
         holes, of the operator that appends the bytes after that hole.
         rusp_crc_op_add makes M (32 words, as 128 bytes) one hole at a
         time when the page is stored; rusp_crc_apply then costs a hit the
         raw CRC of the token and one 32x32 bit product. */
      static void rusp_gf2_mul(uint32_t *out, const uint32_t *a, const uint32_t *b) {
        uint32_t t[32];
        for (int k = 0; k < 32; k++) t[k] = rusp_gf2_times(a, b[k]);
        memcpy(out, t, sizeof t);
      }
      static _Thread_local char rusp_crc_op_buf[128]; /* per thread: returned until Spinel copies it */
      const char *rusp_crc_op_add(const char *op, intptr_t oplen, intptr_t nbytes) {
        uint32_t m[32], acc[32], p[32], two[32], four[32];
        memset(acc, 0, sizeof acc);
        if (oplen == 128) memcpy(acc, op, 128);
        /* the operator for nbytes zero bytes: (one zero byte)^nbytes */
        uint32_t odd[32];
        odd[0] = 0xedb88320u;
        for (int k = 1; k < 32; k++) odd[k] = 1u << (k - 1);
        rusp_gf2_square(two, odd);
        rusp_gf2_square(four, two);
        rusp_gf2_square(p, four);
        for (int k = 0; k < 32; k++) m[k] = 1u << k;
        intptr_t r = nbytes < 0 ? 0 : nbytes;
        while (r) {
          if (r & 1) rusp_gf2_mul(m, p, m);
          rusp_gf2_square(two, p);
          memcpy(p, two, sizeof p);
          r >>= 1;
        }
        for (int k = 0; k < 32; k++) acc[k] ^= m[k];
        memcpy(rusp_crc_op_buf, acc, 128);
        sp_ffi_bin_len = 128;
        return rusp_crc_op_buf;
      }
      intptr_t rusp_crc_apply(intptr_t base, const char *op, intptr_t oplen, const char *tok, intptr_t n) {
        if (oplen != 128) return base;
        rusp_crc_init();
        uint32_t c = 0, m[32];
        const unsigned char *p = (const unsigned char *)tok;
        for (intptr_t i = 0; i < n; i++) c = rusp_crc_t[0][(c ^ p[i]) & 0xff] ^ (c >> 8);
        memcpy(m, op, 128);
        return (intptr_t)((uint32_t)base ^ rusp_gf2_times(m, c));
      }

      intptr_t rusp_crc32(const char *data, intptr_t n) { return (intptr_t)rusp_crc_update(0, (const unsigned char *)data, (size_t)n); }
    C
    ffi_func :rusp_gzip, [:str, :long, :long], :binstr
    ffi_func :rusp_crc32, [:str, :long], :long
    ffi_func :rusp_gzs_part, [:str, :long, :long, :long], :binstr
    ffi_func :rusp_crc32_combine, [:long, :long, :long], :long
    ffi_func :rusp_crc_op_add, [:str, :long, :long], :binstr
    ffi_func :rusp_crc_apply, [:long, :str, :long, :str, :long], :long

    # Zlib.crc32
    #: (String) -> Integer
    def self.crc32(data)
      Gzip.rusp_crc32(data, data.bytesize)
    end

    #: (String, ?Integer) -> String
    def self.compress(data, level = 6)
      Gzip.rusp_gzip(data, data.bytesize, level)
    end

    # The CRC-32 of a + b from the CRC-32s of a and b and b's length (zlib's crc32_combine).
    #: (Integer, Integer, Integer) -> Integer
    def self.crc32_combine(a, b, len_b)
      Gzip.rusp_crc32_combine(a, b, len_b)
    end

    # The hole operator M of Rusp::PageCache's token holes, with one more
    # hole followed by `after` bytes (see rusp_crc_op_add). "" to start.
    #: (String, Integer) -> String
    def self.crc_op_add(op, after)
      Gzip.rusp_crc_op_add(op, op.bytesize, after)
    end

    # The page's CRC-32 with `token` in every hole: base (zeros in the
    # holes) and M from crc_op_add.
    #: (Integer, String, String) -> Integer
    def self.crc_apply(base, op, token)
      Gzip.rusp_crc_apply(base, op, op.bytesize, token, token.bytesize)
    end

    # One raw DEFLATE stream in parts, one per String (see rusp_gzs_part):
    # bytes of the caller's can go between two parts. [] when it failed.
    #: (Array[String], ?Integer) -> Array[String]
    def self.deflate_parts(parts, level = 6)
      out = [""]
      out.clear
      last = parts.size - 1
      i = 0
      while i <= last
        s = parts[i]
        z = Gzip.rusp_gzs_part(s, s.bytesize, level, i == last ? 1 : 0)
        if z.empty?
          out.clear
          return out
        end
        out << z
        i += 1
      end
      out
    end

    # Does the request's Accept-Encoding allow gzip (and not refuse it with q=0)?
    #: (Rusp::Request) -> bool
    def self.accepts?(request)
      ae = request["accept-encoding"]
      return false if ae.nil?
      i = ae.index("gzip")
      return false if i.nil?
      rest = ae[i + 4, 8].to_s
      !(rest.start_with?(";q=0") && !rest.start_with?(";q=0."))
    end
  end
end
