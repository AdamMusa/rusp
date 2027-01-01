# Rusp::Digest -- SHA-1, SHA-256, SHA-384, SHA-512 and MD5, with CRuby's
# digest API (the framework's ETags, WebSocket accept keys, HMAC, token
# digests and TLS all go through here):
#
#   Digest::SHA256.hexdigest(data)   # 64 hex characters
#   Digest::SHA256.digest(data)      # 32 raw bytes (binary String)
#   Digest::SHA1.base64digest(data)
#   d = Digest::SHA256.new           # incremental (require "digest"): update / <<,
#   d << part1 << part2              # then digest, hexdigest, base64digest
#   d.hexdigest
#   Digest::SHA256.file(path).hexdigest
#
# The classes are CRuby's shape (Digest::Class, Digest::Base,
# Digest::Instance, Digest.hexencode), so a gem's `require "digest"`
# (or "digest/sha1", "digest/sha2", "digest/md5") gets this module:
# lib/rusp/stdlib holds those features, ahead of Spinel's own on the
# build's feature path.
#
# On macOS the hashes come from CommonCrypto (CC_SHA256 and friends, part
# of libSystem: nothing extra to link); elsewhere from the portable C below
# (FIPS 180-4, RFC 1321), which RUSP_PORTABLE_DIGEST also selects on
# macOS so both paths are tested. Verified against the FIPS/RFC test
# vectors (test/unit/crypto_test.rb).
require_relative "base64"

module Rusp
  module Digest
    ffi_source <<~C
      #include <stdint.h>
      #include <string.h>
      #include <stdlib.h>
      #if defined(__APPLE__) && !defined(RUSP_PORTABLE_DIGEST)
      #include <CommonCrypto/CommonDigest.h>
      #include <CommonCrypto/CommonHMAC.h>
      #define RUSP_CC_DIGEST 1
      #endif

      #ifndef RUSP_CC_DIGEST
      #define FD_ROR32(x, n) (((x) >> (n)) | ((x) << (32 - (n))))
      #define FD_ROL32(x, n) (((x) << (n)) | ((x) >> (32 - (n))))
      #define FD_ROR64(x, n) (((x) >> (n)) | ((x) << (64 - (n))))
      static uint32_t fd_be32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
      static uint64_t fd_be64(const uint8_t *p) { return (uint64_t)fd_be32(p) << 32 | fd_be32(p + 4); }
      static uint32_t fd_le32(const uint8_t *p) { return (uint32_t)p[3] << 24 | (uint32_t)p[2] << 16 | (uint32_t)p[1] << 8 | p[0]; }

      typedef void (*fd_block_fn)(void *st, const uint8_t *p);

      static void fd_sha1_block(void *sv, const uint8_t *p) {
        uint32_t *h = (uint32_t *)sv, w[80];
        for (int t = 0; t < 16; t++) w[t] = fd_be32(p + 4 * t);
        for (int t = 16; t < 80; t++) w[t] = FD_ROL32(w[t-3] ^ w[t-8] ^ w[t-14] ^ w[t-16], 1);
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4];
        for (int t = 0; t < 80; t++) {
          uint32_t f, k;
          if (t < 20) { f = (b & c) | (~b & d); k = 0x5a827999; }
          else if (t < 40) { f = b ^ c ^ d; k = 0x6ed9eba1; }
          else if (t < 60) { f = (b & c) | (b & d) | (c & d); k = 0x8f1bbcdc; }
          else { f = b ^ c ^ d; k = 0xca62c1d6; }
          uint32_t tmp = FD_ROL32(a, 5) + f + e + k + w[t];
          e = d; d = c; c = FD_ROL32(b, 30); b = a; a = tmp;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e;
      }

      static const uint32_t fd_k256[64] = {
        0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
        0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
        0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
        0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
        0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
        0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
        0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
        0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2};
      static void fd_sha256_block(void *sv, const uint8_t *p) {
        uint32_t *h = (uint32_t *)sv, w[64];
        for (int t = 0; t < 16; t++) w[t] = fd_be32(p + 4 * t);
        for (int t = 16; t < 64; t++) {
          uint32_t s0 = FD_ROR32(w[t-15], 7) ^ FD_ROR32(w[t-15], 18) ^ (w[t-15] >> 3);
          uint32_t s1 = FD_ROR32(w[t-2], 17) ^ FD_ROR32(w[t-2], 19) ^ (w[t-2] >> 10);
          w[t] = w[t-16] + s0 + w[t-7] + s1;
        }
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
        for (int t = 0; t < 64; t++) {
          uint32_t t1 = hh + (FD_ROR32(e, 6) ^ FD_ROR32(e, 11) ^ FD_ROR32(e, 25)) + ((e & f) ^ (~e & g)) + fd_k256[t] + w[t];
          uint32_t t2 = (FD_ROR32(a, 2) ^ FD_ROR32(a, 13) ^ FD_ROR32(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
          hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
      }

      static const uint64_t fd_k512[80] = {
        0x428a2f98d728ae22ULL,0x7137449123ef65cdULL,0xb5c0fbcfec4d3b2fULL,0xe9b5dba58189dbbcULL,0x3956c25bf348b538ULL,
        0x59f111f1b605d019ULL,0x923f82a4af194f9bULL,0xab1c5ed5da6d8118ULL,0xd807aa98a3030242ULL,0x12835b0145706fbeULL,
        0x243185be4ee4b28cULL,0x550c7dc3d5ffb4e2ULL,0x72be5d74f27b896fULL,0x80deb1fe3b1696b1ULL,0x9bdc06a725c71235ULL,
        0xc19bf174cf692694ULL,0xe49b69c19ef14ad2ULL,0xefbe4786384f25e3ULL,0x0fc19dc68b8cd5b5ULL,0x240ca1cc77ac9c65ULL,
        0x2de92c6f592b0275ULL,0x4a7484aa6ea6e483ULL,0x5cb0a9dcbd41fbd4ULL,0x76f988da831153b5ULL,0x983e5152ee66dfabULL,
        0xa831c66d2db43210ULL,0xb00327c898fb213fULL,0xbf597fc7beef0ee4ULL,0xc6e00bf33da88fc2ULL,0xd5a79147930aa725ULL,
        0x06ca6351e003826fULL,0x142929670a0e6e70ULL,0x27b70a8546d22ffcULL,0x2e1b21385c26c926ULL,0x4d2c6dfc5ac42aedULL,
        0x53380d139d95b3dfULL,0x650a73548baf63deULL,0x766a0abb3c77b2a8ULL,0x81c2c92e47edaee6ULL,0x92722c851482353bULL,
        0xa2bfe8a14cf10364ULL,0xa81a664bbc423001ULL,0xc24b8b70d0f89791ULL,0xc76c51a30654be30ULL,0xd192e819d6ef5218ULL,
        0xd69906245565a910ULL,0xf40e35855771202aULL,0x106aa07032bbd1b8ULL,0x19a4c116b8d2d0c8ULL,0x1e376c085141ab53ULL,
        0x2748774cdf8eeb99ULL,0x34b0bcb5e19b48a8ULL,0x391c0cb3c5c95a63ULL,0x4ed8aa4ae3418acbULL,0x5b9cca4f7763e373ULL,
        0x682e6ff3d6b2b8a3ULL,0x748f82ee5defb2fcULL,0x78a5636f43172f60ULL,0x84c87814a1f0ab72ULL,0x8cc702081a6439ecULL,
        0x90befffa23631e28ULL,0xa4506cebde82bde9ULL,0xbef9a3f7b2c67915ULL,0xc67178f2e372532bULL,0xca273eceea26619cULL,
        0xd186b8c721c0c207ULL,0xeada7dd6cde0eb1eULL,0xf57d4f7fee6ed178ULL,0x06f067aa72176fbaULL,0x0a637dc5a2c898a6ULL,
        0x113f9804bef90daeULL,0x1b710b35131c471bULL,0x28db77f523047d84ULL,0x32caab7b40c72493ULL,0x3c9ebe0a15c9bebcULL,
        0x431d67c49c100d4cULL,0x4cc5d4becb3e42b6ULL,0x597f299cfc657e2aULL,0x5fcb6fab3ad6faecULL,0x6c44198c4a475817ULL};
      static void fd_sha512_block(void *sv, const uint8_t *p) {
        uint64_t *h = (uint64_t *)sv, w[80];
        for (int t = 0; t < 16; t++) w[t] = fd_be64(p + 8 * t);
        for (int t = 16; t < 80; t++) {
          uint64_t s0 = FD_ROR64(w[t-15], 1) ^ FD_ROR64(w[t-15], 8) ^ (w[t-15] >> 7);
          uint64_t s1 = FD_ROR64(w[t-2], 19) ^ FD_ROR64(w[t-2], 61) ^ (w[t-2] >> 6);
          w[t] = w[t-16] + s0 + w[t-7] + s1;
        }
        uint64_t a = h[0], b = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7];
        for (int t = 0; t < 80; t++) {
          uint64_t t1 = hh + (FD_ROR64(e, 14) ^ FD_ROR64(e, 18) ^ FD_ROR64(e, 41)) + ((e & f) ^ (~e & g)) + fd_k512[t] + w[t];
          uint64_t t2 = (FD_ROR64(a, 28) ^ FD_ROR64(a, 34) ^ FD_ROR64(a, 39)) + ((a & b) ^ (a & c) ^ (b & c));
          hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d; h[4] += e; h[5] += f; h[6] += g; h[7] += hh;
      }

      static const uint32_t fd_md5_k[64] = {
        0xd76aa478,0xe8c7b756,0x242070db,0xc1bdceee,0xf57c0faf,0x4787c62a,0xa8304613,0xfd469501,
        0x698098d8,0x8b44f7af,0xffff5bb1,0x895cd7be,0x6b901122,0xfd987193,0xa679438e,0x49b40821,
        0xf61e2562,0xc040b340,0x265e5a51,0xe9b6c7aa,0xd62f105d,0x02441453,0xd8a1e681,0xe7d3fbc8,
        0x21e1cde6,0xc33707d6,0xf4d50d87,0x455a14ed,0xa9e3e905,0xfcefa3f8,0x676f02d9,0x8d2a4c8a,
        0xfffa3942,0x8771f681,0x6d9d6122,0xfde5380c,0xa4beea44,0x4bdecfa9,0xf6bb4b60,0xbebfbc70,
        0x289b7ec6,0xeaa127fa,0xd4ef3085,0x04881d05,0xd9d4d039,0xe6db99e5,0x1fa27cf8,0xc4ac5665,
        0xf4292244,0x432aff97,0xab9423a7,0xfc93a039,0x655b59c3,0x8f0ccc92,0xffeff47d,0x85845dd1,
        0x6fa87e4f,0xfe2ce6e0,0xa3014314,0x4e0811a1,0xf7537e82,0xbd3af235,0x2ad7d2bb,0xeb86d391};
      static const uint8_t fd_md5_r[64] = {7,12,17,22,7,12,17,22,7,12,17,22,7,12,17,22,5,9,14,20,5,9,14,20,5,9,14,20,5,9,14,20,
        4,11,16,23,4,11,16,23,4,11,16,23,4,11,16,23,6,10,15,21,6,10,15,21,6,10,15,21,6,10,15,21};
      static void fd_md5_block(void *sv, const uint8_t *p) {
        uint32_t *h = (uint32_t *)sv, m[16];
        for (int i = 0; i < 16; i++) m[i] = fd_le32(p + 4 * i);
        uint32_t a = h[0], b = h[1], c = h[2], d = h[3];
        for (int i = 0; i < 64; i++) {
          uint32_t f; int g;
          if (i < 16) { f = (b & c) | (~b & d); g = i; }
          else if (i < 32) { f = (d & b) | (~d & c); g = (5 * i + 1) % 16; }
          else if (i < 48) { f = b ^ c ^ d; g = (3 * i + 5) % 16; }
          else { f = c ^ (b | ~d); g = (7 * i) % 16; }
          uint32_t tmp = d; d = c; c = b;
          b = b + FD_ROL32(a + f + fd_md5_k[i] + m[g], fd_md5_r[i]);
          a = tmp;
        }
        h[0] += a; h[1] += b; h[2] += c; h[3] += d;
      }
      #endif

      /* A running hash (alg: 1 SHA-1, 2 SHA-256, 3 SHA-384, 4 SHA-512,
         5 MD5): the one-shot digests and Digest instances' update/finish
         both go through it. */
      #ifdef RUSP_CC_DIGEST
      typedef union { CC_SHA1_CTX s1; CC_SHA256_CTX s256; CC_SHA512_CTX s512; CC_MD5_CTX md5; } rusp_dg;
      #else
      typedef struct { union { uint32_t w[16]; uint64_t d[8]; } h; uint64_t total; uint8_t buf[128]; uint32_t used; } rusp_dg;
      static const uint32_t fd_iv1[5] = {0x67452301,0xefcdab89,0x98badcfe,0x10325476,0xc3d2e1f0};
      static const uint32_t fd_iv256[8] = {0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19};
      static const uint64_t fd_iv384[8] = {0xcbbb9d5dc1059ed8ULL,0x629a292a367cd507ULL,0x9159015a3070dd17ULL,0x152fecd8f70e5939ULL,
                                           0x67332667ffc00b31ULL,0x8eb44a8768581511ULL,0xdb0c2e0d64f98fa7ULL,0x47b5481dbefa4fa4ULL};
      static const uint64_t fd_iv512[8] = {0x6a09e667f3bcc908ULL,0xbb67ae8584caa73bULL,0x3c6ef372fe94f82bULL,0xa54ff53a5f1d36f1ULL,
                                           0x510e527fade682d1ULL,0x9b05688c2b3e6c1fULL,0x1f83d9abfb41bd6bULL,0x5be0cd19137e2179ULL};
      static fd_block_fn fd_block_of(intptr_t alg) {
        return alg == 1 ? fd_sha1_block : alg == 2 ? fd_sha256_block : alg == 5 ? fd_md5_block : fd_sha512_block;
      }
      #endif

      /* The digest's length in bytes (0: unknown alg). */
      static intptr_t rusp_dg_size(intptr_t alg) {
        return alg == 1 ? 20 : alg == 2 ? 32 : alg == 3 ? 48 : alg == 4 ? 64 : alg == 5 ? 16 : 0;
      }

      static void rusp_dg_init(intptr_t alg, rusp_dg *c) {
        memset(c, 0, sizeof *c);
      #ifdef RUSP_CC_DIGEST
      #pragma clang diagnostic push
      #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        switch (alg) {
          case 1: CC_SHA1_Init(&c->s1); break;
          case 2: CC_SHA256_Init(&c->s256); break;
          case 3: CC_SHA384_Init(&c->s512); break;
          case 4: CC_SHA512_Init(&c->s512); break;
          case 5: CC_MD5_Init(&c->md5); break;
        }
      #pragma clang diagnostic pop
      #else
        if (alg == 1) memcpy(c->h.w, fd_iv1, sizeof fd_iv1);
        else if (alg == 2) memcpy(c->h.w, fd_iv256, sizeof fd_iv256);
        else if (alg == 3) memcpy(c->h.d, fd_iv384, sizeof fd_iv384);
        else if (alg == 4) memcpy(c->h.d, fd_iv512, sizeof fd_iv512);
        else if (alg == 5) { c->h.w[0] = 0x67452301; c->h.w[1] = 0xefcdab89; c->h.w[2] = 0x98badcfe; c->h.w[3] = 0x10325476; }
      #endif
      }

      static void rusp_dg_update(intptr_t alg, rusp_dg *c, const uint8_t *m, size_t n) {
      #ifdef RUSP_CC_DIGEST
      #pragma clang diagnostic push
      #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        while (n > 0) {
          CC_LONG k = n > 0x40000000 ? 0x40000000 : (CC_LONG)n; /* (CC_LONG is 32 bits) */
          switch (alg) {
            case 1: CC_SHA1_Update(&c->s1, m, k); break;
            case 2: CC_SHA256_Update(&c->s256, m, k); break;
            case 3: CC_SHA384_Update(&c->s512, m, k); break;
            case 4: CC_SHA512_Update(&c->s512, m, k); break;
            case 5: CC_MD5_Update(&c->md5, m, k); break;
          }
          m += k; n -= k;
        }
      #pragma clang diagnostic pop
      #else
        fd_block_fn block = fd_block_of(alg);
        size_t bs = alg == 3 || alg == 4 ? 128 : 64, i = 0;
        c->total += n;
        if (c->used > 0) {
          size_t take = bs - c->used < n ? bs - c->used : n;
          memcpy(c->buf + c->used, m, take);
          c->used += (uint32_t)take;
          i = take;
          if (c->used < bs) return;
          block(&c->h, c->buf);
          c->used = 0;
        }
        for (; i + bs <= n; i += bs) block(&c->h, m + i);
        memcpy(c->buf, m + i, n - i);
        c->used = (uint32_t)(n - i);
      #endif
      }

      /* Writes the digest to out and answers its length (0: unknown alg). */
      static intptr_t rusp_dg_final(intptr_t alg, rusp_dg *c, uint8_t *o) {
      #ifdef RUSP_CC_DIGEST
      #pragma clang diagnostic push
      #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        switch (alg) {
          case 1: CC_SHA1_Final(o, &c->s1); break;
          case 2: CC_SHA256_Final(o, &c->s256); break;
          case 3: CC_SHA384_Final(o, &c->s512); break;
          case 4: CC_SHA512_Final(o, &c->s512); break;
          case 5: CC_MD5_Final(o, &c->md5); break;
          default: return 0;
        }
      #pragma clang diagnostic pop
        return rusp_dg_size(alg);
      #else
        /* Merkle-Damgard padding: 0x80, zeros, the length in bits (big-
           or, for MD5, little-endian) in the last 8 bytes of the block */
        intptr_t outn = rusp_dg_size(alg);
        if (outn == 0) return 0;
        size_t bs = alg == 3 || alg == 4 ? 128 : 64, r = c->used;
        uint8_t tail[256]; memset(tail, 0, sizeof tail);
        memcpy(tail, c->buf, r); tail[r] = 0x80;
        size_t lenpos = bs - (bs == 128 ? 16 : 8);
        size_t total = r + 1 > lenpos ? 2 * bs : bs;
        uint64_t bits = c->total * 8;
        int le = alg == 5;
        for (int k = 0; k < 8; k++)
          tail[le ? total - 8 + k : total - 1 - k] = (uint8_t)(bits >> (8 * k));
        fd_block_fn block = fd_block_of(alg);
        block(&c->h, tail);
        if (total == 2 * bs) block(&c->h, tail + bs);
        for (intptr_t i = 0; i < outn; i++) {
          if (alg == 3 || alg == 4) o[i] = (uint8_t)(c->h.d[i / 8] >> (56 - 8 * (i % 8)));
          else if (le) o[i] = (uint8_t)(c->h.w[i / 4] >> (8 * (i % 4)));
          else o[i] = (uint8_t)(c->h.w[i / 4] >> (24 - 8 * (i % 4)));
        }
        return outn;
      #endif
      }

      /* Writes the digest of data to out and answers its length (-1:
         unknown alg). */
      intptr_t rusp_digest(intptr_t alg, const char *data, intptr_t n, void *out) {
        if (rusp_dg_size(alg) == 0) return -1;
      #ifdef RUSP_CC_DIGEST
      #pragma clang diagnostic push
      #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        const uint8_t *m = (const uint8_t *)data;
        uint8_t *o = (uint8_t *)out;
        if (n <= 0x40000000) {
          switch (alg) {
            case 1: CC_SHA1(m, (CC_LONG)n, o); return 20;
            case 2: CC_SHA256(m, (CC_LONG)n, o); return 32;
            case 3: CC_SHA384(m, (CC_LONG)n, o); return 48;
            case 4: CC_SHA512(m, (CC_LONG)n, o); return 64;
            case 5: CC_MD5(m, (CC_LONG)n, o); return 16;
          }
        }
      #pragma clang diagnostic pop
      #endif
        rusp_dg c;
        rusp_dg_init(alg, &c);
        rusp_dg_update(alg, &c, (const uint8_t *)data, (size_t)n);
        return rusp_dg_final(alg, &c, (uint8_t *)out);
      }

      /* A Digest instance's running state, in and out as a binary String
         (an empty one: a fresh hash). Each update answers a new state, so
         an instance's dup keeps its own. */
      static _Thread_local rusp_dg rusp_dg_state;
      static void rusp_dg_load(intptr_t alg, const char *st, intptr_t slen) {
        if (slen == (intptr_t)sizeof(rusp_dg)) memcpy(&rusp_dg_state, st, sizeof(rusp_dg));
        else rusp_dg_init(alg, &rusp_dg_state);
      }

      const char *rusp_digest_update_bin(intptr_t alg, const char *st, intptr_t slen, const char *data, intptr_t n) {
        sp_ffi_bin_len = 0;
        if (rusp_dg_size(alg) == 0 || n < 0) return (const char *)&rusp_dg_state;
        rusp_dg_load(alg, st, slen);
        rusp_dg_update(alg, &rusp_dg_state, (const uint8_t *)data, (size_t)n);
        sp_ffi_bin_len = (int)sizeof(rusp_dg);
        return (const char *)&rusp_dg_state;
      }

      /* The digest as a binary String (:binstr): no buffer crosses the
         FFI, so the same call works compiled and under an interpreter. */
      static _Thread_local char rusp_digest_out[64];
      const char *rusp_digest_bin(intptr_t alg, const char *data, intptr_t n) {
        intptr_t k = rusp_digest(alg, data, n, rusp_digest_out);
        sp_ffi_bin_len = k > 0 ? (int)k : 0;
        return rusp_digest_out;
      }

      /* The digest of a state (rusp_digest_update_bin's), as a binary
         String; the state itself is left as it is. */
      const char *rusp_digest_final_bin(intptr_t alg, const char *st, intptr_t slen) {
        rusp_dg_load(alg, st, slen);
        intptr_t k = rusp_dg_final(alg, &rusp_dg_state, (uint8_t *)rusp_digest_out);
        sp_ffi_bin_len = k > 0 ? (int)k : 0;
        return rusp_digest_out;
      }

      /* HMAC (RFC 2104) of data under key, as a binary String: alg 1
         SHA-1, 2 SHA-256, 3 SHA-384, 4 SHA-512 (rusp_digest's numbers).
         Empty (length 0) for another alg or when memory runs out. */
      const char *rusp_hmac_bin(intptr_t alg, const char *key, intptr_t klen, const char *data, intptr_t dlen) {
        intptr_t size = alg == 1 ? 20 : alg == 2 ? 32 : alg == 3 ? 48 : alg == 4 ? 64 : 0;
        sp_ffi_bin_len = 0;
        if (size == 0 || klen < 0 || dlen < 0) return rusp_digest_out;
      #ifdef RUSP_CC_DIGEST
        CCHmacAlgorithm a = alg == 1 ? kCCHmacAlgSHA1 : alg == 2 ? kCCHmacAlgSHA256 : alg == 3 ? kCCHmacAlgSHA384 : kCCHmacAlgSHA512;
        CCHmac(a, key, (size_t)klen, data, (size_t)dlen, rusp_digest_out);
      #else
        size_t bs = alg == 3 || alg == 4 ? 128 : 64;
        uint8_t k0[128], inner[64];
        memset(k0, 0, sizeof k0);
        if ((size_t)klen > bs) rusp_digest(alg, key, klen, k0);
        else if (klen > 0) memcpy(k0, key, (size_t)klen);
        uint8_t *m = (uint8_t *)malloc(bs + ((size_t)dlen > (size_t)size ? (size_t)dlen : (size_t)size));
        if (!m) return rusp_digest_out;
        for (size_t i = 0; i < bs; i++) m[i] = k0[i] ^ 0x36;
        if (dlen > 0) memcpy(m + bs, data, (size_t)dlen);
        rusp_digest(alg, (const char *)m, (intptr_t)bs + dlen, inner);
        for (size_t i = 0; i < bs; i++) m[i] = k0[i] ^ 0x5c;
        memcpy(m + bs, inner, (size_t)size);
        rusp_digest(alg, (const char *)m, (intptr_t)bs + size, rusp_digest_out);
        /* key-derived pads and the inner hash: not left in freed memory */
        memset(m, 0, bs + ((size_t)dlen > (size_t)size ? (size_t)dlen : (size_t)size));
        memset(k0, 0, sizeof k0); memset(inner, 0, sizeof inner);
        free(m);
      #endif
        sp_ffi_bin_len = (int)size;
        return rusp_digest_out;
      }

      /* The WebSocket handshake's Sec-WebSocket-Accept for a key (RFC 6455
         4.2.2): base64 of SHA-1(key + the protocol's GUID), 28 bytes. One
         String for the caller instead of four. */
      static _Thread_local char rusp_ws_acc[32]; /* per thread: concurrent handshakes */
      const char *rusp_ws_accept_bin(const char *key, intptr_t klen) {
        static const char g[] = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
        static const char b64[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        char m[256 + 36];
        uint8_t d[64];
        if (klen < 0 || klen > 256) { sp_ffi_bin_len = 0; return rusp_ws_acc; }
        memcpy(m, key, (size_t)klen);
        memcpy(m + klen, g, 36);
        rusp_digest(1, m, klen + 36, d);
        char *o = rusp_ws_acc;
        for (int i = 0; i < 18; i += 3) {
          uint32_t v = (uint32_t)d[i] << 16 | (uint32_t)d[i + 1] << 8 | d[i + 2];
          *o++ = b64[v >> 18]; *o++ = b64[(v >> 12) & 63]; *o++ = b64[(v >> 6) & 63]; *o++ = b64[v & 63];
        }
        uint32_t v = (uint32_t)d[18] << 16 | (uint32_t)d[19] << 8;
        *o++ = b64[v >> 18]; *o++ = b64[(v >> 12) & 63]; *o++ = b64[(v >> 6) & 63]; *o++ = '=';
        sp_ffi_bin_len = 28;
        return rusp_ws_acc;
      }
    C

    ffi_func :rusp_digest_bin, [:long, :str, :long], :binstr
    ffi_func :rusp_ws_accept_bin, [:str, :long], :binstr
    ffi_func :rusp_hmac_bin, [:long, :str, :long, :str, :long], :binstr
    ffi_func :rusp_digest_update_bin, [:long, :str, :long, :str, :long], :binstr
    ffi_func :rusp_digest_final_bin, [:long, :str, :long], :binstr

    # The raw digest of `data` under algorithm `alg` (see rusp_digest).
    #: (Integer, String, Integer) -> String
    def self.raw(alg, data, size)
      Digest.rusp_digest_bin(alg, data, data.bytesize).b
    end

    # HMAC of `data` under `key` with algorithm `alg` (1 SHA-1, 2 SHA-256,
    # 3 SHA-384, 4 SHA-512), raw bytes.
    #: (Integer, String, String) -> String
    def self.hmac(alg, key, data)
      out = Digest.rusp_hmac_bin(alg, key, key.bytesize, data, data.bytesize)
      raise ArgumentError, "HMAC: unknown algorithm #{alg}" if out.empty?
      out.b
    end

    #: (String) -> String
    def self.hex(bin)
      bin.unpack1("H*").to_s
    end

    # CRuby's class tree: Digest::Instance (the instance methods over
    # update, reset and finish), Digest::Class (the class methods over an
    # instance's) and Digest::Base (the built-in digests). The one-shot
    # class methods below are all the framework uses; the rest of the
    # API (new, update, <<, digest, hexdigest, file, Digest::SHA2,
    # Digest.hexencode) is lib/rusp/stdlib/digest.rb, loaded by a program
    # that requires "digest" (a gem, or the build for an app that uses it:
    # cli/compat.rb), so a binary without one carries none of it.
    module Instance
    end

    class Class
      include Instance
    end

    class Base < Class
    end

    class SHA1 < Base
      #: (String) -> String
      def self.digest(data) = Digest.raw(1, data, 20)
      #: (String) -> String
      def self.hexdigest(data) = Digest.hex(Digest.raw(1, data, 20))
      #: (String) -> String
      def self.base64digest(data) = Base64.strict_encode64(Digest.raw(1, data, 20))
    end

    class SHA256 < Base
      #: (String) -> String
      def self.digest(data) = Digest.raw(2, data, 32)
      #: (String) -> String
      def self.hexdigest(data) = Digest.hex(Digest.raw(2, data, 32))
      #: (String) -> String
      def self.base64digest(data) = Base64.strict_encode64(Digest.raw(2, data, 32))
    end

    class SHA384 < Base
      #: (String) -> String
      def self.digest(data) = Digest.raw(3, data, 48)
      #: (String) -> String
      def self.hexdigest(data) = Digest.hex(Digest.raw(3, data, 48))
      #: (String) -> String
      def self.base64digest(data) = Base64.strict_encode64(Digest.raw(3, data, 48))
    end

    class SHA512 < Base
      #: (String) -> String
      def self.digest(data) = Digest.raw(4, data, 64)
      #: (String) -> String
      def self.hexdigest(data) = Digest.hex(Digest.raw(4, data, 64))
      #: (String) -> String
      def self.base64digest(data) = Base64.strict_encode64(Digest.raw(4, data, 64))
    end

    class MD5 < Base
      #: (String) -> String
      def self.digest(data) = Digest.raw(5, data, 16)
      #: (String) -> String
      def self.hexdigest(data) = Digest.hex(Digest.raw(5, data, 16))
      #: (String) -> String
      def self.base64digest(data) = Base64.strict_encode64(Digest.raw(5, data, 16))
    end
  end
end
