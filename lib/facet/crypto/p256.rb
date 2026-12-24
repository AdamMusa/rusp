# Facet::P256 -- NIST P-256 (secp256r1) with secret scalars: key pairs,
# ECDH (SP 800-56A, the x coordinate) and ECDSA signatures (FIPS 186-4,
# SHA-256), in C, without OpenSSL. Web Push needs all three (RFC 8291's
# message key agreement, RFC 8292's ES256 VAPID tokens).
#
#   priv, pub = Facet::P256.generate          # 32-byte scalar, 65-byte 0x04||X||Y
#   Facet::P256.public_key(priv)              # -> pub
#   Facet::P256.ecdh(priv, peer_pub)          # -> 32-byte shared secret (nil: not a curve point)
#   sig = Facet::P256.sign(priv, message)     # -> 64-byte r||s over SHA-256(message)
#   Facet::P256.verify(pub, message, sig)     # -> true/false
#
# Field and scalar arithmetic are Montgomery multiplications on four
# 64-bit limbs; points use the complete projective addition formulas for
# a = -3 (Renes, Costello and Batina 2016), which have no special cases
# (doubling, the identity), so a scalar multiplication is a Montgomery
# ladder of 256 constant-time steps: no branch or table index depends on
# a secret. Inversions are Fermat exponentiations by public exponents.
# (Facet::X509 verifies certificate signatures with Ruby Integers; those
# only ever see public values.)
require_relative "digest"
require_relative "secure_random"

module Facet
  module P256
    ffi_source <<~C
      #include <stdint.h>
      #include <string.h>
      typedef unsigned __int128 facet_u128;
      typedef uint64_t facet_fe[4];
      typedef struct { facet_fe x, y, z; } facet_pt;

      static const facet_fe FACET_P = { 0xffffffffffffffffULL, 0x00000000ffffffffULL, 0x0000000000000000ULL, 0xffffffff00000001ULL };
      static const facet_fe FACET_N = { 0xf3b9cac2fc632551ULL, 0xbce6faada7179e84ULL, 0xffffffffffffffffULL, 0xffffffff00000000ULL };
      static const facet_fe FACET_B = { 0x3bce3c3e27d2604bULL, 0x651d06b0cc53b0f6ULL, 0xb3ebbd55769886bcULL, 0x5ac635d8aa3a93e7ULL };
      static const facet_fe FACET_GX = { 0xf4a13945d898c296ULL, 0x77037d812deb33a0ULL, 0xf8bce6e563a440f2ULL, 0x6b17d1f2e12c4247ULL };
      static const facet_fe FACET_GY = { 0xcbb6406837bf51f5ULL, 0x2bce33576b315eceULL, 0x8ee7eb4a7c0f9e16ULL, 0x4fe342e2fe1a7f9bULL };

      /* A modulus with what Montgomery arithmetic needs: -m^-1 mod 2^64 and R^2 mod m. */
      typedef struct { facet_fe m; uint64_t m0inv; facet_fe r2; facet_fe one; } facet_mod;
      static facet_mod facet_mp, facet_mn;
      static int facet_p256_ready = 0;

      /* r = a - b; answers the borrow (0 or 1). */
      static uint64_t facet_sub4(facet_fe r, const facet_fe a, const facet_fe b) {
        facet_u128 t; uint64_t borrow = 0;
        for (int i = 0; i < 4; i++) {
          t = (facet_u128)a[i] - b[i] - borrow;
          r[i] = (uint64_t)t;
          borrow = (uint64_t)(t >> 64) & 1;
        }
        return borrow;
      }
      static uint64_t facet_add4(facet_fe r, const facet_fe a, const facet_fe b) {
        facet_u128 t; uint64_t carry = 0;
        for (int i = 0; i < 4; i++) {
          t = (facet_u128)a[i] + b[i] + carry;
          r[i] = (uint64_t)t;
          carry = (uint64_t)(t >> 64);
        }
        return carry;
      }
      /* r = mask ? a : b, mask all ones or zero */
      static void facet_sel(facet_fe r, uint64_t mask, const facet_fe a, const facet_fe b) {
        for (int i = 0; i < 4; i++) r[i] = (a[i] & mask) | (b[i] & ~mask);
      }
      static void facet_madd(facet_fe r, const facet_fe a, const facet_fe b, const facet_mod *M) {
        facet_fe s, t;
        uint64_t carry = facet_add4(s, a, b);
        uint64_t borrow = facet_sub4(t, s, M->m);
        /* keep s - m unless the sum was below m (borrow without carry) */
        uint64_t use_s = (uint64_t)0 - (borrow & ~carry & 1);
        facet_sel(r, use_s, s, t);
      }
      static void facet_msub(facet_fe r, const facet_fe a, const facet_fe b, const facet_mod *M) {
        facet_fe d, t;
        uint64_t borrow = facet_sub4(d, a, b);
        facet_add4(t, d, M->m);
        facet_sel(r, (uint64_t)0 - borrow, t, d);
      }
      /* Montgomery product a*b*R^-1 mod m (CIOS), inputs below m. */
      static void facet_mmul(facet_fe r, const facet_fe a, const facet_fe b, const facet_mod *M) {
        uint64_t t[6] = {0, 0, 0, 0, 0, 0};
        for (int i = 0; i < 4; i++) {
          facet_u128 c = 0;
          for (int j = 0; j < 4; j++) {
            c += (facet_u128)a[j] * b[i] + t[j];
            t[j] = (uint64_t)c;
            c >>= 64;
          }
          c += t[4];
          t[4] = (uint64_t)c;
          t[5] = (uint64_t)(c >> 64);
          uint64_t q = t[0] * M->m0inv;
          c = (facet_u128)q * M->m[0] + t[0];
          c >>= 64;
          for (int j = 1; j < 4; j++) {
            c += (facet_u128)q * M->m[j] + t[j];
            t[j - 1] = (uint64_t)c;
            c >>= 64;
          }
          c += t[4];
          t[3] = (uint64_t)c;
          c >>= 64;
          t[4] = t[5] + (uint64_t)c;
        }
        facet_fe lo = { t[0], t[1], t[2], t[3] }, s;
        uint64_t borrow = facet_sub4(s, lo, M->m);
        uint64_t keep_lo = (uint64_t)0 - (borrow & ~(t[4] != 0) & 1);
        facet_sel(r, keep_lo, lo, s);
      }
      /* a^e (Montgomery form in and out); e is public. */
      static void facet_mpow(facet_fe r, const facet_fe a, const facet_fe e, const facet_mod *M) {
        facet_fe acc;
        memcpy(acc, M->one, sizeof acc);
        for (int i = 255; i >= 0; i--) {
          facet_mmul(acc, acc, acc, M);
          if ((e[i / 64] >> (i % 64)) & 1) facet_mmul(acc, acc, a, M);
        }
        memcpy(r, acc, sizeof acc);
      }
      static void facet_minv(facet_fe r, const facet_fe a, const facet_mod *M) {
        facet_fe e, two = { 2, 0, 0, 0 };
        facet_sub4(e, M->m, two);
        facet_mpow(r, a, e, M);
      }
      static void facet_to_mont(facet_fe r, const facet_fe a, const facet_mod *M) { facet_mmul(r, a, M->r2, M); }
      static void facet_from_mont(facet_fe r, const facet_fe a, const facet_mod *M) {
        facet_fe one = { 1, 0, 0, 0 };
        facet_mmul(r, a, one, M);
      }
      static void facet_mod_init(facet_mod *M, const facet_fe m) {
        memcpy(M->m, m, sizeof(facet_fe));
        uint64_t inv = 1; /* m^-1 mod 2^64 by Newton's iteration (m odd) */
        for (int i = 0; i < 7; i++) inv *= 2 - m[0] * inv;
        M->m0inv = (uint64_t)0 - inv;
        /* R mod m and R^2 mod m by doubling 1 */
        facet_fe x = { 1, 0, 0, 0 };
        for (int i = 0; i < 512; i++) {
          facet_madd(x, x, x, M);
          if (i == 255) memcpy(M->one, x, sizeof x);
        }
        memcpy(M->r2, x, sizeof x);
      }
      static void facet_p256_init(void) {
        if (facet_p256_ready) return;
        facet_mod_init(&facet_mp, FACET_P);
        facet_mod_init(&facet_mn, FACET_N);
        facet_p256_ready = 1;
      }

      static void facet_be_to_fe(facet_fe r, const unsigned char *b) {
        for (int i = 0; i < 4; i++) {
          uint64_t w = 0;
          for (int j = 0; j < 8; j++) w = (w << 8) | b[(3 - i) * 8 + j];
          r[i] = w;
        }
      }
      static void facet_fe_to_be(unsigned char *b, const facet_fe a) {
        for (int i = 0; i < 4; i++)
          for (int j = 0; j < 8; j++) b[(3 - i) * 8 + j] = (unsigned char)(a[i] >> (56 - 8 * j));
      }
      static int facet_fe_lt(const facet_fe a, const facet_fe m) { facet_fe t; return (int)facet_sub4(t, a, m); }
      static int facet_fe_zero(const facet_fe a) { return (a[0] | a[1] | a[2] | a[3]) == 0; }

      /* Complete addition, a = -3 (RCB 2016, algorithm 4); coordinates in Montgomery form. */
      static void facet_pt_add(facet_pt *r, const facet_pt *p, const facet_pt *q, const facet_fe bm) {
        const facet_mod *M = &facet_mp;
        facet_fe xx, yy, zz, t0, t1, xy, yz, xz, bzz, bzz3, ymb, ypb, zz3, bxz, bxz3, xx3, x3, y3, z3;
        facet_mmul(xx, p->x, q->x, M);
        facet_mmul(yy, p->y, q->y, M);
        facet_mmul(zz, p->z, q->z, M);
        facet_madd(t0, p->x, p->y, M); facet_madd(t1, q->x, q->y, M); facet_mmul(xy, t0, t1, M);
        facet_madd(t0, xx, yy, M); facet_msub(xy, xy, t0, M);
        facet_madd(t0, p->y, p->z, M); facet_madd(t1, q->y, q->z, M); facet_mmul(yz, t0, t1, M);
        facet_madd(t0, yy, zz, M); facet_msub(yz, yz, t0, M);
        facet_madd(t0, p->x, p->z, M); facet_madd(t1, q->x, q->z, M); facet_mmul(xz, t0, t1, M);
        facet_madd(t0, xx, zz, M); facet_msub(xz, xz, t0, M);
        facet_mmul(t0, bm, zz, M); facet_msub(bzz, xz, t0, M);
        facet_madd(bzz3, bzz, bzz, M); facet_madd(bzz3, bzz3, bzz, M);
        facet_msub(ymb, yy, bzz3, M);
        facet_madd(ypb, yy, bzz3, M);
        facet_madd(zz3, zz, zz, M); facet_madd(zz3, zz3, zz, M);
        facet_mmul(t0, bm, xz, M); facet_madd(t1, zz3, xx, M); facet_msub(bxz, t0, t1, M);
        facet_madd(bxz3, bxz, bxz, M); facet_madd(bxz3, bxz3, bxz, M);
        facet_madd(xx3, xx, xx, M); facet_madd(xx3, xx3, xx, M); facet_msub(xx3, xx3, zz3, M);
        facet_mmul(t0, ypb, xy, M); facet_mmul(t1, yz, bxz3, M); facet_msub(x3, t0, t1, M);
        facet_mmul(t0, ypb, ymb, M); facet_mmul(t1, xx3, bxz3, M); facet_madd(y3, t0, t1, M);
        facet_mmul(t0, ymb, yz, M); facet_mmul(t1, xy, xx3, M); facet_madd(z3, t0, t1, M);
        memcpy(r->x, x3, sizeof x3); memcpy(r->y, y3, sizeof y3); memcpy(r->z, z3, sizeof z3);
      }
      static void facet_pt_cswap(facet_pt *a, facet_pt *b, uint64_t bit) {
        uint64_t mask = (uint64_t)0 - bit;
        for (int i = 0; i < 4; i++) {
          uint64_t t;
          t = (a->x[i] ^ b->x[i]) & mask; a->x[i] ^= t; b->x[i] ^= t;
          t = (a->y[i] ^ b->y[i]) & mask; a->y[i] ^= t; b->y[i] ^= t;
          t = (a->z[i] ^ b->z[i]) & mask; a->z[i] ^= t; b->z[i] ^= t;
        }
      }
      /* r = k*p (k a plain scalar, p in Montgomery form): a ladder of 256 complete additions pairs. */
      static void facet_pt_mul(facet_pt *r, const facet_fe k, const facet_pt *p) {
        facet_fe bm;
        facet_to_mont(bm, FACET_B, &facet_mp);
        facet_pt r0, r1;
        memset(&r0, 0, sizeof r0);
        memcpy(r0.y, facet_mp.one, sizeof r0.y); /* the identity (0:1:0) */
        r1 = *p;
        for (int i = 255; i >= 0; i--) {
          uint64_t bit = (k[i / 64] >> (i % 64)) & 1;
          facet_pt_cswap(&r0, &r1, bit);
          facet_pt_add(&r1, &r0, &r1, bm);
          facet_pt_add(&r0, &r0, &r0, bm);
          facet_pt_cswap(&r0, &r1, bit);
        }
        *r = r0;
      }
      /* Projective (Montgomery) -> affine plain coordinates; 0 for the identity. */
      static int facet_pt_affine(facet_fe x, facet_fe y, const facet_pt *p) {
        facet_fe zi, t;
        if (facet_fe_zero(p->z)) return 0;
        facet_minv(zi, p->z, &facet_mp);
        facet_mmul(t, p->x, zi, &facet_mp); facet_from_mont(x, t, &facet_mp);
        facet_mmul(t, p->y, zi, &facet_mp); facet_from_mont(y, t, &facet_mp);
        return 1;
      }
      static void facet_pt_base(facet_pt *g) {
        facet_to_mont(g->x, FACET_GX, &facet_mp);
        facet_to_mont(g->y, FACET_GY, &facet_mp);
        memcpy(g->z, facet_mp.one, sizeof g->z);
      }
      /* 0x04||X||Y -> a point (Montgomery form) if it is on the curve. */
      static int facet_pt_decode(facet_pt *p, const unsigned char *in) {
        facet_fe x, y, xm, ym, l, r, t;
        if (in[0] != 4) return 0;
        facet_be_to_fe(x, in + 1);
        facet_be_to_fe(y, in + 33);
        if (!facet_fe_lt(x, FACET_P) || !facet_fe_lt(y, FACET_P)) return 0;
        facet_to_mont(xm, x, &facet_mp);
        facet_to_mont(ym, y, &facet_mp);
        facet_mmul(l, ym, ym, &facet_mp);                       /* y^2 */
        facet_mmul(r, xm, xm, &facet_mp); facet_mmul(r, r, xm, &facet_mp); /* x^3 */
        facet_madd(t, xm, xm, &facet_mp); facet_madd(t, t, xm, &facet_mp); facet_msub(r, r, t, &facet_mp); /* - 3x */
        facet_to_mont(t, FACET_B, &facet_mp); facet_madd(r, r, t, &facet_mp);
        if (memcmp(l, r, sizeof l) != 0) return 0;
        memcpy(p->x, xm, sizeof xm); memcpy(p->y, ym, sizeof ym); memcpy(p->z, facet_mp.one, sizeof p->z);
        return 1;
      }
      static int facet_scalar_ok(const facet_fe k) { return !facet_fe_zero(k) && facet_fe_lt(k, FACET_N); }

      static unsigned char facet_p256_out[72];

      /* priv (32 bytes) -> 0x04||X||Y, "" if priv is not in [1, n-1]. */
      const char *facet_p256_public(const char *priv) {
        facet_p256_init();
        facet_fe k, x, y;
        facet_pt g, q;
        sp_ffi_bin_len = 0;
        facet_be_to_fe(k, (const unsigned char *)priv);
        if (!facet_scalar_ok(k)) return "";
        facet_pt_base(&g);
        facet_pt_mul(&q, k, &g);
        if (!facet_pt_affine(x, y, &q)) return "";
        facet_p256_out[0] = 4;
        facet_fe_to_be(facet_p256_out + 1, x);
        facet_fe_to_be(facet_p256_out + 33, y);
        sp_ffi_bin_len = 65;
        return (const char *)facet_p256_out;
      }

      /* The x coordinate of priv*peer; "" if peer is not a curve point. */
      const char *facet_p256_ecdh(const char *priv, const char *peer) {
        facet_p256_init();
        facet_fe k, x, y;
        facet_pt p, q;
        sp_ffi_bin_len = 0;
        facet_be_to_fe(k, (const unsigned char *)priv);
        if (!facet_scalar_ok(k) || !facet_pt_decode(&p, (const unsigned char *)peer)) return "";
        facet_pt_mul(&q, k, &p);
        if (!facet_pt_affine(x, y, &q)) return "";
        facet_fe_to_be(facet_p256_out, x);
        sp_ffi_bin_len = 32;
        return (const char *)facet_p256_out;
      }

      /* ECDSA: r||s over the 32-byte hash with nonce k; "" if k (or r, s) is unusable: try another k. */
      const char *facet_p256_sign(const char *priv, const char *hash, const char *nonce) {
        facet_p256_init();
        const facet_mod *N = &facet_mn;
        facet_fe d, e, k, x, y, r, s, t, dm, rm, em, km, ki;
        facet_pt g, q;
        sp_ffi_bin_len = 0;
        facet_be_to_fe(d, (const unsigned char *)priv);
        facet_be_to_fe(k, (const unsigned char *)nonce);
        if (!facet_scalar_ok(d) || !facet_scalar_ok(k)) return "";
        facet_be_to_fe(e, (const unsigned char *)hash);
        if (!facet_fe_lt(e, FACET_N)) facet_sub4(e, e, FACET_N);
        facet_pt_base(&g);
        facet_pt_mul(&q, k, &g);
        if (!facet_pt_affine(x, y, &q)) return "";
        memcpy(r, x, sizeof r);
        if (!facet_fe_lt(r, FACET_N)) facet_sub4(r, r, FACET_N);
        if (facet_fe_zero(r)) return "";
        facet_to_mont(dm, d, N); facet_to_mont(rm, r, N); facet_to_mont(em, e, N); facet_to_mont(km, k, N);
        facet_mmul(t, rm, dm, N);
        facet_madd(t, t, em, N);
        facet_minv(ki, km, N);
        facet_mmul(t, ki, t, N);
        facet_from_mont(s, t, N);
        if (facet_fe_zero(s)) return "";
        facet_fe_to_be(facet_p256_out, r);
        facet_fe_to_be(facet_p256_out + 32, s);
        sp_ffi_bin_len = 64;
        return (const char *)facet_p256_out;
      }

      /* 1 if sig (r||s) is pub's signature of the 32-byte hash. (Public values only.) */
      long facet_p256_verify(const char *pub, const char *hash, const char *sig) {
        facet_p256_init();
        const facet_mod *N = &facet_mn;
        facet_fe r, s, e, w, u1, u2, t, x, y;
        facet_pt q, g, a, b, sum;
        if (!facet_pt_decode(&q, (const unsigned char *)pub)) return 0;
        facet_be_to_fe(r, (const unsigned char *)sig);
        facet_be_to_fe(s, (const unsigned char *)sig + 32);
        if (!facet_scalar_ok(r) || !facet_scalar_ok(s)) return 0;
        facet_be_to_fe(e, (const unsigned char *)hash);
        if (!facet_fe_lt(e, FACET_N)) facet_sub4(e, e, FACET_N);
        facet_to_mont(t, s, N); facet_minv(w, t, N);
        facet_to_mont(t, e, N); facet_mmul(t, t, w, N); facet_from_mont(u1, t, N);
        facet_to_mont(t, r, N); facet_mmul(t, t, w, N); facet_from_mont(u2, t, N);
        facet_pt_base(&g);
        facet_pt_mul(&a, u1, &g);
        facet_pt_mul(&b, u2, &q);
        facet_fe bm; facet_to_mont(bm, FACET_B, &facet_mp);
        facet_pt_add(&sum, &a, &b, bm);
        if (!facet_pt_affine(x, y, &sum)) return 0;
        if (!facet_fe_lt(x, FACET_N)) facet_sub4(x, x, FACET_N);
        return memcmp(x, r, sizeof x) == 0 ? 1 : 0;
      }
    C

    ffi_func :facet_p256_public, [:str], :binstr
    ffi_func :facet_p256_ecdh, [:str, :str], :binstr
    ffi_func :facet_p256_sign, [:str, :str, :str], :binstr
    ffi_func :facet_p256_verify, [:str, :str, :str], :long

    # -> [private scalar (32 bytes), public key (65 bytes, uncompressed)]
    #: () -> Array[String]
    def self.generate
      while true
        priv = SecureRandom.random_bytes(32)
        pub = P256.facet_p256_public(priv).b
        return [priv, pub] if pub.bytesize == 65
      end
    end

    #: (String) -> String
    def self.public_key(priv)
      raise ArgumentError, "a P-256 private key is 32 bytes" unless priv.bytesize == 32
      pub = P256.facet_p256_public(priv).b
      raise ArgumentError, "not a P-256 private key" unless pub.bytesize == 65
      pub
    end

    # The shared secret with `peer` (65-byte uncompressed point), or nil when
    # `peer` is not a point of the curve.
    #: (String, String) -> String?
    def self.ecdh(priv, peer)
      return nil unless priv.bytesize == 32 && peer.bytesize == 65
      s = P256.facet_p256_ecdh(priv, peer).b
      s.bytesize == 32 ? s : nil
    end

    # ECDSA P-256 / SHA-256, as JWS ES256 wants it: r||s, 32 bytes each.
    #: (String, String) -> String
    def self.sign(priv, message)
      raise ArgumentError, "a P-256 private key is 32 bytes" unless priv.bytesize == 32
      hash = Digest::SHA256.digest(message)
      while true
        sig = P256.facet_p256_sign(priv, hash, SecureRandom.random_bytes(32)).b
        return sig if sig.bytesize == 64
        raise ArgumentError, "not a P-256 private key" if P256.facet_p256_public(priv).bytesize != 65
      end
    end

    #: (String, String, String) -> bool
    def self.verify(pub, message, sig)
      return false unless pub.bytesize == 65 && sig.bytesize == 64
      P256.facet_p256_verify(pub, Digest::SHA256.digest(message), sig) == 1
    end
  end
end
