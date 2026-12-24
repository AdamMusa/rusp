# Facet::Crypto -- AES-256-GCM (NIST SP 800-38D) and HKDF-SHA256 (RFC 5869)
# for encrypted cookies and sessions, without the openssl package.
#
# Why not `require "openssl"`: Spinel's openssl package holds a
# Thread::Mutex, which links the threaded runtime into every program that
# loads it, and that costs the event loop ~0.8 us per request. So the core
# carries its own AEAD: AES block encryption comes from CommonCrypto on
# macOS (hardware AES, part of libSystem: nothing extra to link) and from a
# portable table-based AES elsewhere; the GCM mode and GHASH are below,
# GHASH as a constant-time carry-less multiply (PMULL on arm64). Verified against OpenSSL in
# test/http_feature_test.rb.
require_relative "digest"
require_relative "../server/native"

module Facet
  module Crypto
    ffi_source <<~C
      #include <stdint.h>
      #include <string.h>
      #include <stdlib.h>
      #if defined(__APPLE__) && !defined(FACET_PORTABLE_AES)
      #include <CommonCrypto/CommonCryptor.h>
      #define FACET_CC_AES 1
      #endif

      #ifndef FACET_CC_AES
      static const uint8_t facet_sbox[256] = {
        0x63,0x7c,0x77,0x7b,0xf2,0x6b,0x6f,0xc5,0x30,0x01,0x67,0x2b,0xfe,0xd7,0xab,0x76,
        0xca,0x82,0xc9,0x7d,0xfa,0x59,0x47,0xf0,0xad,0xd4,0xa2,0xaf,0x9c,0xa4,0x72,0xc0,
        0xb7,0xfd,0x93,0x26,0x36,0x3f,0xf7,0xcc,0x34,0xa5,0xe5,0xf1,0x71,0xd8,0x31,0x15,
        0x04,0xc7,0x23,0xc3,0x18,0x96,0x05,0x9a,0x07,0x12,0x80,0xe2,0xeb,0x27,0xb2,0x75,
        0x09,0x83,0x2c,0x1a,0x1b,0x6e,0x5a,0xa0,0x52,0x3b,0xd6,0xb3,0x29,0xe3,0x2f,0x84,
        0x53,0xd1,0x00,0xed,0x20,0xfc,0xb1,0x5b,0x6a,0xcb,0xbe,0x39,0x4a,0x4c,0x58,0xcf,
        0xd0,0xef,0xaa,0xfb,0x43,0x4d,0x33,0x85,0x45,0xf9,0x02,0x7f,0x50,0x3c,0x9f,0xa8,
        0x51,0xa3,0x40,0x8f,0x92,0x9d,0x38,0xf5,0xbc,0xb6,0xda,0x21,0x10,0xff,0xf3,0xd2,
        0xcd,0x0c,0x13,0xec,0x5f,0x97,0x44,0x17,0xc4,0xa7,0x7e,0x3d,0x64,0x5d,0x19,0x73,
        0x60,0x81,0x4f,0xdc,0x22,0x2a,0x90,0x88,0x46,0xee,0xb8,0x14,0xde,0x5e,0x0b,0xdb,
        0xe0,0x32,0x3a,0x0a,0x49,0x06,0x24,0x5c,0xc2,0xd3,0xac,0x62,0x91,0x95,0xe4,0x79,
        0xe7,0xc8,0x37,0x6d,0x8d,0xd5,0x4e,0xa9,0x6c,0x56,0xf4,0xea,0x65,0x7a,0xae,0x08,
        0xba,0x78,0x25,0x2e,0x1c,0xa6,0xb4,0xc6,0xe8,0xdd,0x74,0x1f,0x4b,0xbd,0x8b,0x8a,
        0x70,0x3e,0xb5,0x66,0x48,0x03,0xf6,0x0e,0x61,0x35,0x57,0xb9,0x86,0xc1,0x1d,0x9e,
        0xe1,0xf8,0x98,0x11,0x69,0xd9,0x8e,0x94,0x9b,0x1e,0x87,0xe9,0xce,0x55,0x28,0xdf,
        0x8c,0xa1,0x89,0x0d,0xbf,0xe6,0x42,0x68,0x41,0x99,0x2d,0x0f,0xb0,0x54,0xbb,0x16};

      static uint8_t facet_xt(uint8_t x) { return (uint8_t)((x << 1) ^ (((x >> 7) & 1) * 0x1b)); }

      /* AES key schedule (FIPS 197 5.2) for a 16- or 32-byte key: 11 or 15
         round keys of 16 bytes. */
      static void facet_aes_expand(const uint8_t *key, int nk, uint8_t *rk) {
        static const uint8_t rcon[10] = {0x01,0x02,0x04,0x08,0x10,0x20,0x40,0x80,0x1b,0x36};
        int words = 4 * (nk + 7);
        memcpy(rk, key, (size_t)(4 * nk));
        for (int i = nk; i < words; i++) {
          uint8_t t[4];
          memcpy(t, rk + 4 * (i - 1), 4);
          if (i % nk == 0) {
            uint8_t u = t[0];
            t[0] = facet_sbox[t[1]] ^ rcon[i / nk - 1];
            t[1] = facet_sbox[t[2]]; t[2] = facet_sbox[t[3]]; t[3] = facet_sbox[u];
          } else if (nk > 6 && i % nk == 4) {
            for (int j = 0; j < 4; j++) t[j] = facet_sbox[t[j]];
          }
          for (int j = 0; j < 4; j++) rk[4 * i + j] = rk[4 * (i - nk) + j] ^ t[j];
        }
      }

      static void facet_aes_block(const uint8_t *rk, int rounds, const uint8_t *in, uint8_t *out) {
        uint8_t s[16], t[16];
        for (int i = 0; i < 16; i++) s[i] = in[i] ^ rk[i];
        for (int r = 1; r <= rounds; r++) {
          /* SubBytes + ShiftRows (state is column-major) */
          for (int c = 0; c < 4; c++)
            for (int row = 0; row < 4; row++)
              t[4 * c + row] = facet_sbox[s[4 * ((c + row) & 3) + row]];
          if (r != rounds) {
            for (int c = 0; c < 4; c++) {
              uint8_t a0 = t[4*c], a1 = t[4*c+1], a2 = t[4*c+2], a3 = t[4*c+3];
              uint8_t all = a0 ^ a1 ^ a2 ^ a3;
              s[4*c]   = a0 ^ all ^ facet_xt(a0 ^ a1);
              s[4*c+1] = a1 ^ all ^ facet_xt(a1 ^ a2);
              s[4*c+2] = a2 ^ all ^ facet_xt(a2 ^ a3);
              s[4*c+3] = a3 ^ all ^ facet_xt(a3 ^ a0);
            }
          } else {
            memcpy(s, t, 16);
          }
          for (int i = 0; i < 16; i++) s[i] ^= rk[16 * r + i];
        }
        memcpy(out, s, 16);
      }
      #endif

      /* Encrypts n 16-byte blocks in place (ECB) under a 16- or 32-byte key. */
      static int facet_aes_ecb(const uint8_t *key, long keylen, uint8_t *blocks, size_t n) {
        if (keylen != 16 && keylen != 32) return -1;
      #ifdef FACET_CC_AES
        size_t moved = 0;
        CCCryptorStatus st = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key, (size_t)keylen, NULL,
                                     blocks, n * 16, blocks, n * 16, &moved);
        return st == kCCSuccess && moved == n * 16 ? 0 : -1;
      #else
        uint8_t rk[240];
        int nk = (int)(keylen / 4);
        facet_aes_expand(key, nk, rk);
        for (size_t i = 0; i < n; i++) facet_aes_block(rk, nk + 6, blocks + 16 * i, blocks + 16 * i);
        memset(rk, 0, sizeof rk);
        return 0;
      #endif
      }

      static uint64_t facet_be64(const uint8_t *p) {
        uint64_t v = 0; for (int i = 0; i < 8; i++) v = (v << 8) | p[i]; return v;
      }
      static void facet_put64(uint8_t *p, uint64_t v) {
        for (int i = 7; i >= 0; i--) { p[i] = (uint8_t)v; v >>= 8; }
      }

      /* X <- X * H in GF(2^128), GCM bit order, constant time (no table,
         no secret-dependent branch). The block's bit 0 (the top bit of xh)
         is the coefficient of x^0, so both operands are bit-reversed into
         integers whose bit i is x^i, multiplied carry-less (Karatsuba:
         three 64x64 products: PMULL on arm64, else multiplications with
         holes as BearSSL's ghash_ctmul64 does), reduced modulo
         x^128 + x^7 + x^2 + x + 1 and reversed back. */
      #ifdef __has_builtin
      #if __has_builtin(__builtin_bitreverse64)
      #define facet_rev64(x) __builtin_bitreverse64(x)
      #endif
      #endif
      #ifndef facet_rev64
      static inline uint64_t facet_rev64(uint64_t x) {
        x = ((x & 0x5555555555555555ULL) << 1) | ((x >> 1) & 0x5555555555555555ULL);
        x = ((x & 0x3333333333333333ULL) << 2) | ((x >> 2) & 0x3333333333333333ULL);
        x = ((x & 0x0f0f0f0f0f0f0f0fULL) << 4) | ((x >> 4) & 0x0f0f0f0f0f0f0f0fULL);
        x = ((x & 0x00ff00ff00ff00ffULL) << 8) | ((x >> 8) & 0x00ff00ff00ff00ffULL);
        x = ((x & 0x0000ffff0000ffffULL) << 16) | ((x >> 16) & 0x0000ffff0000ffffULL);
        return (x << 32) | (x >> 32);
      }
      #endif
      #if defined(__aarch64__) && defined(__ARM_FEATURE_AES) && !defined(FACET_PORTABLE_GHASH)
      #include <arm_neon.h>
      /* 64 x 64 -> 128 carry-less: *hi:*lo */
      static inline void facet_clmul64(uint64_t a, uint64_t b, uint64_t *hi, uint64_t *lo) {
        poly128_t p = vmull_p64((poly64_t)a, (poly64_t)b);
        uint64x2_t v = vreinterpretq_u64_p128(p);
        *lo = vgetq_lane_u64(v, 0);
        *hi = vgetq_lane_u64(v, 1);
      }
      #else
      /* The low 64 bits of the carry-less product: each operand split in
         four with three-bit holes, so integer carries never reach a bit
         that is kept. */
      static inline uint64_t facet_bmul64(uint64_t x, uint64_t y) {
        uint64_t x0 = x & 0x1111111111111111ULL, x1 = x & 0x2222222222222222ULL;
        uint64_t x2 = x & 0x4444444444444444ULL, x3 = x & 0x8888888888888888ULL;
        uint64_t y0 = y & 0x1111111111111111ULL, y1 = y & 0x2222222222222222ULL;
        uint64_t y2 = y & 0x4444444444444444ULL, y3 = y & 0x8888888888888888ULL;
        uint64_t z0 = (x0 * y0) ^ (x1 * y3) ^ (x2 * y2) ^ (x3 * y1);
        uint64_t z1 = (x0 * y1) ^ (x1 * y0) ^ (x2 * y3) ^ (x3 * y2);
        uint64_t z2 = (x0 * y2) ^ (x1 * y1) ^ (x2 * y0) ^ (x3 * y3);
        uint64_t z3 = (x0 * y3) ^ (x1 * y2) ^ (x2 * y1) ^ (x3 * y0);
        return (z0 & 0x1111111111111111ULL) | (z1 & 0x2222222222222222ULL) |
               (z2 & 0x4444444444444444ULL) | (z3 & 0x8888888888888888ULL);
      }
      static inline void facet_clmul64(uint64_t a, uint64_t b, uint64_t *hi, uint64_t *lo) {
        *lo = facet_bmul64(a, b);
        /* the high half: the low half of the reversed operands' product, reversed */
        *hi = facet_rev64(facet_bmul64(facet_rev64(a), facet_rev64(b))) >> 1;
      }
      #endif
      static void facet_gmul(uint64_t *xh, uint64_t *xl, uint64_t hh, uint64_t hl) {
        uint64_t a0 = facet_rev64(*xh), a1 = facet_rev64(*xl);
        uint64_t b0 = facet_rev64(hh), b1 = facet_rev64(hl);
        uint64_t l1, l0, h1, h0, m1, m0;
        facet_clmul64(a0, b0, &l1, &l0);
        facet_clmul64(a1, b1, &h1, &h0);
        facet_clmul64(a0 ^ a1, b0 ^ b1, &m1, &m0);
        m0 ^= l0 ^ h0;
        m1 ^= l1 ^ h1;
        uint64_t c0 = l0, c1 = l1 ^ m0, c2 = h0 ^ m1, c3 = h1;
        /* x^128 = x^7 + x^2 + x + 1: fold c3:c2 down, then the <= 7 bits
           that the shifts pushed past x^127 */
        uint64_t t0 = c2 ^ (c2 << 1) ^ (c2 << 2) ^ (c2 << 7);
        uint64_t t1 = c3 ^ (c3 << 1) ^ (c3 << 2) ^ (c3 << 7) ^ (c2 >> 63) ^ (c2 >> 62) ^ (c2 >> 57);
        uint64_t o = (c3 >> 63) ^ (c3 >> 62) ^ (c3 >> 57);
        t0 ^= o ^ (o << 1) ^ (o << 2) ^ (o << 7);
        *xh = facet_rev64(c0 ^ t0);
        *xl = facet_rev64(c1 ^ t1);
      }

      static void facet_ghash_bytes(uint64_t *yh, uint64_t *yl, uint64_t hh, uint64_t hl,
                                    const uint8_t *p, size_t n) {
        uint8_t blk[16];
        while (n > 0) {
          size_t k = n < 16 ? n : 16;
          memset(blk, 0, 16); memcpy(blk, p, k);
          *yh ^= facet_be64(blk); *yl ^= facet_be64(blk + 8);
          facet_gmul(yh, yl, hh, hl);
          p += k; n -= k;
        }
      }

      /* GCTR keystream for n bytes starting at counter block J0+1, plus E(K, J0)
         in ks0. Returns NULL on failure. */
      static uint8_t *facet_gcm_keystream(const uint8_t *key, long keylen, const uint8_t *iv, size_t n,
                                          uint8_t *ks0, uint64_t *hh, uint64_t *hl) {
        size_t nb = (n + 15) / 16;
        uint8_t *b = malloc((nb + 2) * 16);
        if (!b) return NULL;
        memset(b, 0, 16);                       /* block 0: H = E(K, 0) */
        for (size_t i = 0; i <= nb; i++) {      /* block 1: J0, then J0+1 ... */
          uint8_t *c = b + 16 * (i + 1);
          memcpy(c, iv, 12);
          uint32_t ctr = (uint32_t)(i + 1);
          c[12] = (uint8_t)(ctr >> 24); c[13] = (uint8_t)(ctr >> 16);
          c[14] = (uint8_t)(ctr >> 8);  c[15] = (uint8_t)ctr;
        }
        if (facet_aes_ecb(key, keylen, b, nb + 2) != 0) { free(b); return NULL; }
        *hh = facet_be64(b); *hl = facet_be64(b + 8);
        memcpy(ks0, b + 16, 16);
        return b;
      }

      static void facet_gcm_tag(uint64_t hh, uint64_t hl, const uint8_t *aad, size_t aadlen,
                                const uint8_t *ct, size_t ctlen, const uint8_t *ks0, uint8_t *tag) {
        uint64_t yh = 0, yl = 0;
        uint8_t lens[16];
        facet_ghash_bytes(&yh, &yl, hh, hl, aad, aadlen);
        facet_ghash_bytes(&yh, &yl, hh, hl, ct, ctlen);
        facet_put64(lens, (uint64_t)aadlen * 8); facet_put64(lens + 8, (uint64_t)ctlen * 8);
        facet_ghash_bytes(&yh, &yl, hh, hl, lens, 16);
        facet_put64(tag, yh); facet_put64(tag + 8, yl);
        for (int i = 0; i < 16; i++) tag[i] ^= ks0[i];
      }

      /* out <- ciphertext (ptlen bytes) || tag (16). Returns ptlen + 16, or -1. */
      long facet_gcm_seal(const char *key, long keylen, const char *iv, const char *aad, long aadlen,
                          const char *pt, long ptlen, void *out) {
        uint8_t ks0[16]; uint64_t hh, hl;
        uint8_t *ks = facet_gcm_keystream((const uint8_t *)key, keylen, (const uint8_t *)iv, (size_t)ptlen, ks0, &hh, &hl);
        if (!ks) return -1;
        uint8_t *o = out;
        for (long i = 0; i < ptlen; i++) o[i] = (uint8_t)pt[i] ^ ks[32 + i];
        facet_gcm_tag(hh, hl, (const uint8_t *)aad, (size_t)aadlen, o, (size_t)ptlen, ks0, o + ptlen);
        memset(ks, 0, 32 + (size_t)ptlen); free(ks);
        return ptlen + 16;
      }

      /* out <- plaintext. Returns ctlen, or -1 if the tag does not verify. */
      long facet_gcm_open(const char *key, long keylen, const char *iv, const char *aad, long aadlen,
                          const char *ct, long ctlen, const char *tag, void *out) {
        uint8_t ks0[16], want[16]; uint64_t hh, hl;
        uint8_t *ks = facet_gcm_keystream((const uint8_t *)key, keylen, (const uint8_t *)iv, (size_t)ctlen, ks0, &hh, &hl);
        if (!ks) return -1;
        facet_gcm_tag(hh, hl, (const uint8_t *)aad, (size_t)aadlen, (const uint8_t *)ct, (size_t)ctlen, ks0, want);
        uint8_t d = 0;
        for (int i = 0; i < 16; i++) d |= want[i] ^ (uint8_t)tag[i];
        if (d != 0) { free(ks); return -1; }
        uint8_t *o = out;
        for (long i = 0; i < ctlen; i++) o[i] = (uint8_t)ct[i] ^ ks[32 + i];
        memset(ks, 0, 32 + (size_t)ctlen); free(ks);
        return ctlen;
      }

      /* The same for an interpreter (facet server on Fluxpinel), whose FFI
         passes no buffer to C: the output stays in C and comes back as a
         :binstr; facet_gcm_res says what the call returned. */
      #include <stdlib.h>
      static _Thread_local char *facet_gcm_tmp;
      static _Thread_local long facet_gcm_cap, facet_gcm_last;
      static char *facet_gcm_room(long n) {
        if (n > facet_gcm_cap) {
          free(facet_gcm_tmp);
          facet_gcm_tmp = malloc((size_t)n);
          facet_gcm_cap = facet_gcm_tmp ? n : 0;
        }
        return facet_gcm_tmp;
      }
      const char *facet_gcm_seal_bin(const char *key, long keylen, const char *iv, const char *aad, long aadlen,
                                     const char *pt, long ptlen) {
        char *o = facet_gcm_room(ptlen + 16);
        facet_gcm_last = o ? facet_gcm_seal(key, keylen, iv, aad, aadlen, pt, ptlen, o) : -1;
        sp_ffi_bin_len = facet_gcm_last > 0 ? (int)facet_gcm_last : 0;
        return o ? o : "";
      }
      const char *facet_gcm_open_bin(const char *key, long keylen, const char *iv, const char *aad, long aadlen,
                                     const char *ct, long ctlen, const char *tag) {
        char *o = facet_gcm_room(ctlen > 0 ? ctlen : 1);
        facet_gcm_last = o ? facet_gcm_open(key, keylen, iv, aad, aadlen, ct, ctlen, tag, o) : -1;
        sp_ffi_bin_len = facet_gcm_last > 0 ? (int)facet_gcm_last : 0;
        return o ? o : "";
      }
      long facet_gcm_res(void) { return facet_gcm_last; }
    C

    ffi_func :facet_gcm_seal, [:str, :long, :str, :str, :long, :str, :long, :ptr], :long
    ffi_func :facet_gcm_open, [:str, :long, :str, :str, :long, :str, :long, :str, :ptr], :long
    ffi_func :facet_gcm_seal_bin, [:str, :long, :str, :str, :long, :str, :long], :binstr
    ffi_func :facet_gcm_open_bin, [:str, :long, :str, :str, :long, :str, :long, :str], :binstr
    ffi_func :facet_gcm_res, [], :long

    # -> ciphertext || 16-byte tag (binary). AES-256-GCM with a 32-byte
    # key, AES-128-GCM with a 16-byte one (TLS); the IV is 12 bytes.
    #: (String, String, String, String) -> String
    def self.seal(key, iv, aad, plain)
      raise ArgumentError, "AES-GCM needs a 16- or 32-byte key and a 12-byte IV" unless (key.bytesize == 32 || key.bytesize == 16) && iv.bytesize == 12
      if Native::INTERPRETED
        out = Crypto.facet_gcm_seal_bin(key, key.bytesize, iv, aad, aad.bytesize, plain, plain.bytesize)
        raise ArgumentError, "encryption failed" if Crypto.facet_gcm_res < 0
        return out.b
      end
      buf = IO::Buffer.new(plain.bytesize + 16)
      n = Crypto.facet_gcm_seal(key, key.bytesize, iv, aad, aad.bytesize, plain, plain.bytesize, buf)
      raise ArgumentError, "encryption failed" if n < 0
      buf.get_string(0, n).b
    end

    # -> the plaintext (binary), or nil if the message was tampered with.
    #: (String, String, String, String) -> String?
    def self.open(key, iv, aad, sealed)
      return nil unless (key.bytesize == 32 || key.bytesize == 16) && iv.bytesize == 12 && sealed.bytesize >= 16
      n = sealed.bytesize - 16
      ct = sealed.byteslice(0, n).to_s
      tag = sealed.byteslice(n, 16).to_s
      if Native::INTERPRETED
        out = Crypto.facet_gcm_open_bin(key, key.bytesize, iv, aad, aad.bytesize, ct, n, tag)
        return nil if Crypto.facet_gcm_res < 0
        return out.b
      end
      buf = IO::Buffer.new(n > 0 ? n : 1)
      r = Crypto.facet_gcm_open(key, key.bytesize, iv, aad, aad.bytesize, ct, n, tag, buf)
      return nil if r < 0
      r == 0 ? "".b : buf.get_string(0, r).b
    end

    #: (String, String) -> String
    def self.hmac_sha256(key, data)
      Crypto.hmac(2, key, data)
    end

    # HMAC (RFC 2104), in C (Facet::Digest.hmac): alg 2 SHA-256, 3 SHA-384,
    # 4 SHA-512 (Facet::Digest.facet_digest's numbering).
    #: (Integer, String, String) -> String
    def self.hmac(alg, key, data)
      Digest.hmac(alg, key, data)
    end

    # HKDF-SHA256 (RFC 5869): extract, then expand to `length` bytes.
    #: (String, String, String, Integer) -> String
    def self.hkdf(ikm, salt, info, length)
      prk = Crypto.hmac_sha256(salt.empty? ? ("\0" * 32) : salt, ikm)
      out = "".b
      t = "".b
      i = 1
      while out.bytesize < length
        t = Crypto.hmac_sha256(prk, t + info.b + i.chr.b)
        out << t
        i += 1
      end
      out.byteslice(0, length).to_s
    end
  end
end
