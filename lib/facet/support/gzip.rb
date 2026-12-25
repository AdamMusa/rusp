# Facet::Gzip -- gzip (RFC 1952) of Facet's own: DEFLATE (RFC 1951) with
# LZ77 over hash chains and lazy matching (zlib's deflate_slow, with its
# per-level good/lazy/nice/chain settings), dynamic Huffman blocks (fixed
# or stored when smaller), and CRC-32. For responses compressed once and
# served many times (Facet::PageCache keeps both forms of a cached page).
# No C library is linked (the framework's one library is vendor/sqlite).
#
#   Facet::Gzip.compress(html)          # level 6
#   Facet::Gzip.compress(html, 1)       # fastest
#   Facet::Gzip.accepts?(request)       # Accept-Encoding allows gzip?
module Facet
  module Gzip
    ffi_source <<~C
      #include <stdlib.h>
      #include <string.h>
      #include <stdint.h>

      /* ---- CRC-32 (IEEE, reflected), slicing by 8 ---- */
      static uint32_t facet_crc_t[8][256];
      static int facet_crc_ready = 0;
      static void facet_crc_init(void) {
        if (facet_crc_ready) return;
        for (uint32_t i = 0; i < 256; i++) {
          uint32_t c = i;
          for (int k = 0; k < 8; k++) c = (c & 1) ? 0xedb88320u ^ (c >> 1) : c >> 1;
          facet_crc_t[0][i] = c;
        }
        for (uint32_t i = 0; i < 256; i++)
          for (int t = 1; t < 8; t++)
            facet_crc_t[t][i] = (facet_crc_t[t - 1][i] >> 8) ^ facet_crc_t[0][facet_crc_t[t - 1][i] & 0xff];
        facet_crc_ready = 1;
      }
      static uint32_t facet_crc_update(uint32_t crc, const unsigned char *p, size_t n) {
        facet_crc_init();
        uint32_t c = ~crc;
        while (n >= 8) {
          uint32_t a = c ^ ((uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24);
          uint32_t b = (uint32_t)p[4] | (uint32_t)p[5] << 8 | (uint32_t)p[6] << 16 | (uint32_t)p[7] << 24;
          c = facet_crc_t[7][a & 0xff] ^ facet_crc_t[6][(a >> 8) & 0xff] ^ facet_crc_t[5][(a >> 16) & 0xff] ^ facet_crc_t[4][a >> 24] ^
              facet_crc_t[3][b & 0xff] ^ facet_crc_t[2][(b >> 8) & 0xff] ^ facet_crc_t[1][(b >> 16) & 0xff] ^ facet_crc_t[0][b >> 24];
          p += 8; n -= 8;
        }
        while (n--) c = facet_crc_t[0][(c ^ *p++) & 0xff] ^ (c >> 8);
        return ~c;
      }

      /* ---- DEFLATE tables ---- */
      static const uint16_t facet_len_base[29] = {3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258};
      static const uint8_t facet_len_extra[29] = {0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0};
      static const uint16_t facet_dist_base[30] = {1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577};
      static const uint8_t facet_dist_extra[30] = {0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13};
      static const uint8_t facet_cl_order[19] = {16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15};
      static uint8_t facet_len_sym[259];   /* match length -> code - 257 */
      static uint8_t facet_dist_sym[512];  /* (d-1) < 256: [d-1]; else [256 + ((d-1) >> 7)] */
      static uint8_t facet_fix_ll[288], facet_fix_d[30];
      static uint16_t facet_fix_ll_code[288], facet_fix_d_code[30];
      static int facet_defl_ready = 0;

      static uint16_t facet_rev(uint32_t c, int n) {
        uint32_t r = 0;
        for (int i = 0; i < n; i++) { r = (r << 1) | (c & 1); c >>= 1; }
        return (uint16_t)r;
      }
      /* canonical Huffman codes (bit-reversed for an LSB-first writer) from lengths */
      static void facet_codes(const uint8_t *len, int n, uint16_t *code) {
        int count[16] = {0};
        uint32_t next[16];
        for (int i = 0; i < n; i++) count[len[i]]++;
        count[0] = 0;
        uint32_t c = 0;
        for (int b = 1; b < 16; b++) { c = (c + count[b - 1]) << 1; next[b] = c; }
        for (int i = 0; i < n; i++) code[i] = len[i] ? facet_rev(next[len[i]]++, len[i]) : 0;
      }
      static void facet_defl_init(void) {
        if (facet_defl_ready) return;
        for (int s = 0; s < 29; s++) {
          int hi = s == 28 ? 258 : facet_len_base[s + 1] - 1;
          if (s == 27) hi = 257;
          for (int l = facet_len_base[s]; l <= hi && l <= 258; l++) facet_len_sym[l] = (uint8_t)s;
        }
        facet_len_sym[258] = 28;
        for (int s = 0; s < 30; s++) {
          int hi = s == 29 ? 32768 : facet_dist_base[s + 1] - 1;
          for (int d = facet_dist_base[s]; d <= hi; d++) {
            if (d - 1 < 256) facet_dist_sym[d - 1] = (uint8_t)s;
            else facet_dist_sym[256 + ((d - 1) >> 7)] = (uint8_t)s;
          }
        }
        for (int i = 0; i < 288; i++) facet_fix_ll[i] = i < 144 ? 8 : i < 256 ? 9 : i < 280 ? 7 : 8;
        for (int i = 0; i < 30; i++) facet_fix_d[i] = 5;
        facet_codes(facet_fix_ll, 288, facet_fix_ll_code);
        facet_codes(facet_fix_d, 30, facet_fix_d_code);
        facet_defl_ready = 1;
      }
      static int facet_dsym(int d) { return d <= 256 ? facet_dist_sym[d - 1] : facet_dist_sym[256 + ((d - 1) >> 7)]; }

      /* Huffman code lengths for freq[0..n), none longer than maxbits
         (frequencies are flattened until the tree fits). */
      static void facet_huff(const uint32_t *freq_in, int n, int maxbits, uint8_t *len) {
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
      static void facet_two(uint8_t *len, int n) {
        int used = 0, first = -1;
        for (int i = 0; i < n; i++) if (len[i]) { used++; if (first < 0) first = i; }
        if (used >= 2) return;
        if (used == 0) { len[0] = 1; len[1] = 1; return; }
        len[first] = 1;
        len[first == 0 ? 1 : 0] = 1;
      }

      typedef struct { unsigned char *out; size_t pos; uint64_t bits; int nbits; } facet_bw;
      static void facet_put(facet_bw *b, uint32_t v, int n) {
        b->bits |= (uint64_t)v << b->nbits;
        b->nbits += n;
        while (b->nbits >= 8) { b->out[b->pos++] = (unsigned char)b->bits; b->bits >>= 8; b->nbits -= 8; }
      }
      static void facet_align(facet_bw *b) {
        if (b->nbits > 0) { b->out[b->pos++] = (unsigned char)b->bits; b->bits = 0; b->nbits = 0; }
      }

      /* A block's symbols: lit (dist 0) or (length, distance). */
      typedef struct { uint16_t lit; uint16_t dist; } facet_sym;

      static void facet_emit_syms(facet_bw *b, const facet_sym *s, int ns, const uint8_t *ll, const uint16_t *llc,
                                  const uint8_t *dl, const uint16_t *dc) {
        for (int i = 0; i < ns; i++) {
          if (s[i].dist == 0) { facet_put(b, llc[s[i].lit], ll[s[i].lit]); continue; }
          int l = s[i].lit, d = s[i].dist;
          int ls = facet_len_sym[l];
          facet_put(b, llc[257 + ls], ll[257 + ls]);
          if (facet_len_extra[ls]) facet_put(b, (uint32_t)(l - facet_len_base[ls]), facet_len_extra[ls]);
          int ds = facet_dsym(d);
          facet_put(b, dc[ds], dl[ds]);
          if (facet_dist_extra[ds]) facet_put(b, (uint32_t)(d - facet_dist_base[ds]), facet_dist_extra[ds]);
        }
        facet_put(b, llc[256], ll[256]);
      }

      /* raw as stored blocks (65,535 bytes at most each) */
      static void facet_stored(facet_bw *b, const unsigned char *raw, size_t rawlen, int last) {
        uint64_t chunks = rawlen == 0 ? 1 : (rawlen + 65534) / 65535;
        size_t off = 0;
        for (uint64_t c = 0; c < chunks; c++) {
          size_t take = rawlen - off > 65535 ? 65535 : rawlen - off;
          facet_put(b, (last && c == chunks - 1) ? 1 : 0, 1);
          facet_put(b, 0, 2);
          facet_align(b);
          b->out[b->pos++] = (unsigned char)take; b->out[b->pos++] = (unsigned char)(take >> 8);
          b->out[b->pos++] = (unsigned char)~take; b->out[b->pos++] = (unsigned char)(~take >> 8);
          memcpy(b->out + b->pos, raw + off, take);
          b->pos += take; off += take;
        }
      }

      /* Writes one block (the smallest of dynamic, fixed and stored). */
      static void facet_block(facet_bw *b, const facet_sym *s, int ns, const unsigned char *raw, size_t rawlen, int last) {
        uint32_t fll[286], fd[30];
        memset(fll, 0, sizeof fll); memset(fd, 0, sizeof fd);
        uint64_t extra = 0;
        for (int i = 0; i < ns; i++) {
          if (s[i].dist == 0) { fll[s[i].lit]++; continue; }
          int ls = facet_len_sym[s[i].lit], ds = facet_dsym(s[i].dist);
          fll[257 + ls]++; fd[ds]++;
          extra += facet_len_extra[ls] + facet_dist_extra[ds];
        }
        fll[256] = 1;
        uint8_t ll[286], dl[30];
        facet_huff(fll, 286, 15, ll); facet_two(ll, 286);
        facet_huff(fd, 30, 15, dl); facet_two(dl, 30);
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
        facet_huff(fcl, 19, 7, cl); facet_two(cl, 19);
        int hclen = 19; while (hclen > 4 && cl[facet_cl_order[hclen - 1]] == 0) hclen--;
        /* sizes in bits */
        uint64_t dyn = 3 + 5 + 5 + 4 + 3 * (uint64_t)hclen, fix = 3;
        for (int i = 0; i < nr; i++) dyn += cl[rle_sym[i]] + (rle_sym[i] == 16 ? 2 : rle_sym[i] == 17 ? 3 : rle_sym[i] == 18 ? 7 : 0);
        for (int i = 0; i < 286; i++) { dyn += (uint64_t)fll[i] * ll[i]; fix += (uint64_t)fll[i] * facet_fix_ll[i]; }
        for (int i = 0; i < 30; i++) { dyn += (uint64_t)fd[i] * dl[i]; fix += (uint64_t)fd[i] * 5; }
        dyn += extra; fix += extra;
        uint64_t chunks = rawlen == 0 ? 1 : (rawlen + 65534) / 65535;
        uint64_t stored = 8 * ((uint64_t)rawlen + 5 * chunks) + 7;
        if (stored < dyn && stored < fix) {
          facet_stored(b, raw, rawlen, last);
          return;
        }
        facet_put(b, last ? 1 : 0, 1);
        if (fix <= dyn) {
          facet_put(b, 1, 2);
          facet_emit_syms(b, s, ns, facet_fix_ll, facet_fix_ll_code, facet_fix_d, facet_fix_d_code);
          return;
        }
        facet_put(b, 2, 2);
        facet_put(b, (uint32_t)(hlit - 257), 5);
        facet_put(b, (uint32_t)(hdist - 1), 5);
        facet_put(b, (uint32_t)(hclen - 4), 4);
        for (int i = 0; i < hclen; i++) facet_put(b, cl[facet_cl_order[i]], 3);
        uint16_t clc[19], llc[286], dc[30];
        facet_codes(cl, 19, clc);
        facet_codes(ll, 286, llc);
        facet_codes(dl, 30, dc);
        for (int i = 0; i < nr; i++) {
          int sy = rle_sym[i];
          facet_put(b, clc[sy], cl[sy]);
          if (sy == 16) facet_put(b, rle_ext[i], 2);
          else if (sy == 17) facet_put(b, rle_ext[i], 3);
          else if (sy == 18) facet_put(b, rle_ext[i], 7);
        }
        facet_emit_syms(b, s, ns, ll, llc, dl, dc);
      }

      #define FACET_WSIZE 32768
      #define FACET_HBITS 15
      #define FACET_HSIZE (1 << FACET_HBITS)
      #define FACET_SYMS 16384
      static const int facet_cfg[10][4] = { /* good, lazy, nice, chain (zlib's configuration_table) */
        {0, 0, 0, 0}, {4, 4, 8, 4}, {4, 5, 16, 8}, {4, 6, 32, 32}, {4, 4, 16, 16},
        {8, 16, 32, 32}, {8, 16, 128, 128}, {8, 32, 128, 256}, {32, 128, 258, 1024}, {32, 258, 258, 4096} };

      static _Thread_local unsigned char *facet_gz_buf = NULL;
      static _Thread_local size_t facet_gz_cap = 0;
      static _Thread_local int32_t *facet_gz_prev = NULL;
      static _Thread_local size_t facet_gz_prevcap = 0;
      static _Thread_local int32_t *facet_gz_head = NULL;
      static _Thread_local facet_sym *facet_gz_syms = NULL;

      #define FACET_HASH(p) ((((uint32_t)d[p] << 10) ^ ((uint32_t)d[(p) + 1] << 5) ^ (uint32_t)d[(p) + 2]) & (FACET_HSIZE - 1))

      /* gzip(data[0..n)) at `level` (0-9) as a binary String; empty on failure. */
      const char *facet_gzip(const char *data, long n, long level) {
        sp_ffi_bin_len = 0;
        if (n < 0) return "";
        if (level < 0 || level > 9) level = 6;
        facet_defl_init();
        size_t cap = (size_t)n + (size_t)n / 256 + 1024;
        if (cap > facet_gz_cap) {
          unsigned char *nb = (unsigned char *)realloc(facet_gz_buf, cap);
          if (!nb) return "";
          facet_gz_buf = nb; facet_gz_cap = cap;
        }
        if ((size_t)n + 1 > facet_gz_prevcap) {
          int32_t *np = (int32_t *)realloc(facet_gz_prev, ((size_t)n + 1) * sizeof(int32_t));
          if (!np) return "";
          facet_gz_prev = np; facet_gz_prevcap = (size_t)n + 1;
        }
        if (!facet_gz_head) facet_gz_head = (int32_t *)malloc(FACET_HSIZE * sizeof(int32_t));
        if (!facet_gz_syms) facet_gz_syms = (facet_sym *)malloc(FACET_SYMS * sizeof(facet_sym));
        if (!facet_gz_head || !facet_gz_syms) return "";
        const unsigned char *d = (const unsigned char *)data;
        int32_t *head = facet_gz_head, *prev = facet_gz_prev;
        facet_sym *syms = facet_gz_syms;
        for (int i = 0; i < FACET_HSIZE; i++) head[i] = -1;
        facet_bw b = { facet_gz_buf, 0, 0, 0 };
        static const unsigned char hdr[10] = {0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3};
        memcpy(b.out, hdr, 10);
        if (level == 9) b.out[8] = 2; else if (level == 1) b.out[8] = 4;
        b.pos = 10;
        long len = n;
        int good = facet_cfg[level][0], lazy = facet_cfg[level][1], nice = facet_cfg[level][2], chain0 = facet_cfg[level][3];
        int ns = 0;
        long blk = 0, done = 0;
        if (level == 0) {
          facet_stored(&b, d, (size_t)len, 1);
        } else {
          long s = 0;
          int prev_len = 2, prev_dist = 0, avail = 0;
          #define FACET_FLUSH_IF_FULL() do { if (ns == FACET_SYMS) { facet_block(&b, syms, ns, d + blk, (size_t)(done - blk), 0); ns = 0; blk = done; } } while (0)
          while (s < len) {
            int cur_len = 2, cur_dist = 0;
            int32_t cand = -1;
            if (s + 2 < len) { uint32_t h = FACET_HASH(s); cand = head[h]; prev[s] = cand; head[h] = (int32_t)s; }
            if (cand >= 0 && prev_len < lazy && s - cand <= FACET_WSIZE) {
              long maxlen = len - s > 258 ? 258 : len - s;
              int best = prev_len, chain = prev_len >= good ? chain0 >> 2 : chain0;
              if (best < maxlen) {
                while (cand >= 0 && s - cand <= FACET_WSIZE && chain-- > 0) {
                  if (d[cand + best] == d[s + best] && d[cand] == d[s] && d[cand + 1] == d[s + 1]) {
                    int l = 2;
                    while (l < maxlen && d[cand + l] == d[s + l]) l++;
                    if (l > best) {
                      best = l; cur_dist = (int)(s - cand);
                      if (l >= nice || l >= maxlen) break;
                    }
                  }
                  cand = prev[cand];
                }
                if (cur_dist > 0) cur_len = best;
                if (cur_len == 3 && cur_dist > 4096) cur_len = 2; /* zlib's TOO_FAR */
              }
            }
            if (prev_len >= 3 && cur_len <= prev_len) {
              syms[ns].lit = (uint16_t)prev_len; syms[ns].dist = (uint16_t)prev_dist; ns++;
              long end = s - 1 + prev_len;
              done = end;
              for (long p = s + 1; p < end; p++)
                if (p + 2 < len) { uint32_t h = FACET_HASH(p); prev[p] = head[h]; head[h] = (int32_t)p; }
              s = end; avail = 0; prev_len = 2;
              FACET_FLUSH_IF_FULL();
            } else {
              if (avail) {
                syms[ns].lit = d[s - 1]; syms[ns].dist = 0; ns++;
                done = s;
                FACET_FLUSH_IF_FULL();
              }
              avail = 1; prev_len = cur_len; prev_dist = cur_dist; s++;
            }
          }
          if (avail) { syms[ns].lit = d[s - 1]; syms[ns].dist = 0; ns++; done = s; }
          facet_block(&b, syms, ns, d + blk, (size_t)(done - blk), 1);
        }
        facet_align(&b);
        uint32_t crc = facet_crc_update(0, d, (size_t)len);
        for (int i = 0; i < 4; i++) b.out[b.pos++] = (unsigned char)(crc >> (8 * i));
        for (int i = 0; i < 4; i++) b.out[b.pos++] = (unsigned char)((uint32_t)len >> (8 * i));
        sp_ffi_bin_len = (int)b.pos;
        return (const char *)b.out;
      }

      long facet_crc32(const char *data, long n) { return (long)facet_crc_update(0, (const unsigned char *)data, (size_t)n); }
    C
    ffi_func :facet_gzip, [:str, :long, :long], :binstr
    ffi_func :facet_crc32, [:str, :long], :long

    # Zlib.crc32
    #: (String) -> Integer
    def self.crc32(data)
      Gzip.facet_crc32(data, data.bytesize)
    end

    #: (String, ?Integer) -> String
    def self.compress(data, level = 6)
      Gzip.facet_gzip(data, data.bytesize, level)
    end

    # Does the request's Accept-Encoding allow gzip (and not refuse it with q=0)?
    #: (Facet::Request) -> bool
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
