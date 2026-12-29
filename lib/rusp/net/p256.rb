# Rusp::P256 -- NIST P-256 (secp256r1) in constant-time C: ECDH for the TLS
# client's key exchange and Web Push's message keys, ECDSA signatures for
# VAPID tokens (Rusp::WebPush):
#
#   priv, pub = Rusp::P256.keypair          # 32-byte scalar, 65-byte 04||X||Y
#   Rusp::P256.shared(priv, peer_pub)       # 32-byte x coordinate, or nil
#   sig = Rusp::P256.sign(priv, message)    # 64-byte r||s over SHA-256(message)
#   Rusp::P256.verify(pub, message, sig)    # true / false
#
# The private scalar is secret, so none of the Bignum code of rusp/x509
# (variable time, fine for public signature checks) touches it:
#
#   * field elements are four 64-bit limbs in Montgomery form; add, sub and
#     multiply end with a masked (branch-free) conditional subtraction;
#   * points use projective coordinates and the complete addition formula
#     of Renes, Costello and Batina (2016, algorithm 4 for a = -3), which
#     has no special cases (doubling, the identity) to branch on;
#   * the scalar multiplication is a fixed 4-bit window over all 64 nibbles,
#     each table entry read by scanning the whole table with masks, so the
#     memory access pattern and the operation count never depend on the
#     scalar;
#   * the peer's point must be uncompressed, have coordinates below p and
#     lie on the curve; a result at infinity is refused.
#
# Checked against RFC 5903's P-256 vectors and OpenSSL
# (test/unit/crypto_test.rb, test/tls_feature_test.rb); fuzzed under
# ASan+UBSan (test/fuzz/parsers.rb p256).
require_relative "../crypto/secure_random"
require_relative "../crypto/digest"

module Rusp
  module P256
    ffi_source <<-C
      #include <stdint.h>
      #include <string.h>
      #include <pthread.h>

      typedef unsigned __int128 fp_u128;
      static const uint64_t fp_P[4] = {0xffffffffffffffffULL, 0x00000000ffffffffULL, 0x0000000000000000ULL, 0xffffffff00000001ULL};
      static const uint64_t fp_N[4] = {0xf3b9cac2fc632551ULL, 0xbce6faada7179e84ULL, 0xffffffffffffffffULL, 0xffffffff00000000ULL};
      static const uint64_t fp_R2[4] = {0x0000000000000003ULL, 0xfffffffbffffffffULL, 0xfffffffffffffffeULL, 0x00000004fffffffdULL};
      static const uint64_t fp_ONE[4] = {0x0000000000000001ULL, 0xffffffff00000000ULL, 0xffffffffffffffffULL, 0x00000000fffffffeULL};
      static const uint64_t fp_B[4] = {0xd89cdf6229c4bddfULL, 0xacf005cd78843090ULL, 0xe5a220abf7212ed6ULL, 0xdc30061d04874834ULL};
      static const uint64_t fp_GX[4] = {0x79e730d418a9143cULL, 0x75ba95fc5fedb601ULL, 0x79fb732b77622510ULL, 0x18905f76a53755c6ULL};
      static const uint64_t fp_GY[4] = {0xddf25357ce95560aULL, 0x8b4ab8e4ba19e45cULL, 0xd2e88688dd21f325ULL, 0x8571ff1825885d85ULL};

      /* r = a * b * 2^-256 mod p (CIOS; -p^-1 mod 2^64 is 1 for this p). */
      static void fp_mul(uint64_t r[4], const uint64_t a[4], const uint64_t b[4]) {
        uint64_t t[6] = {0, 0, 0, 0, 0, 0};
        for (int i = 0; i < 4; i++) {
          fp_u128 c = 0;
          for (int j = 0; j < 4; j++) { c += (fp_u128)a[j] * b[i] + t[j]; t[j] = (uint64_t)c; c >>= 64; }
          c += t[4]; t[4] = (uint64_t)c; t[5] = (uint64_t)(c >> 64);
          uint64_t m = t[0];
          c = (fp_u128)m * fp_P[0] + t[0]; c >>= 64;
          for (int j = 1; j < 4; j++) { c += (fp_u128)m * fp_P[j] + t[j]; t[j - 1] = (uint64_t)c; c >>= 64; }
          c += t[4]; t[3] = (uint64_t)c; c >>= 64;
          t[4] = t[5] + (uint64_t)c;
        }
        uint64_t s[4], borrow = 0;
        for (int j = 0; j < 4; j++) { fp_u128 d = (fp_u128)t[j] - fp_P[j] - borrow; s[j] = (uint64_t)d; borrow = (uint64_t)(d >> 64) & 1; }
        uint64_t keep = 0 - ((~t[4] & borrow) & 1); /* t < p: keep t */
        for (int j = 0; j < 4; j++) r[j] = (t[j] & keep) | (s[j] & ~keep);
      }

      static void fp_add(uint64_t r[4], const uint64_t a[4], const uint64_t b[4]) {
        uint64_t t[4], s[4], carry = 0, borrow = 0;
        for (int j = 0; j < 4; j++) { fp_u128 c = (fp_u128)a[j] + b[j] + carry; t[j] = (uint64_t)c; carry = (uint64_t)(c >> 64); }
        for (int j = 0; j < 4; j++) { fp_u128 d = (fp_u128)t[j] - fp_P[j] - borrow; s[j] = (uint64_t)d; borrow = (uint64_t)(d >> 64) & 1; }
        uint64_t keep = 0 - ((~carry & borrow) & 1);
        for (int j = 0; j < 4; j++) r[j] = (t[j] & keep) | (s[j] & ~keep);
      }

      static void fp_sub(uint64_t r[4], const uint64_t a[4], const uint64_t b[4]) {
        uint64_t t[4], borrow = 0, carry = 0;
        for (int j = 0; j < 4; j++) { fp_u128 d = (fp_u128)a[j] - b[j] - borrow; t[j] = (uint64_t)d; borrow = (uint64_t)(d >> 64) & 1; }
        uint64_t mask = 0 - borrow;
        for (int j = 0; j < 4; j++) { fp_u128 c = (fp_u128)t[j] + (fp_P[j] & mask) + carry; r[j] = (uint64_t)c; carry = (uint64_t)(c >> 64); }
      }

      /* a^(p-2): the exponent is public, so its bits may steer the loop. */
      static void fp_inv(uint64_t r[4], const uint64_t a[4]) {
        uint64_t e[4] = {fp_P[0] - 2, fp_P[1], fp_P[2], fp_P[3]};
        uint64_t acc[4];
        memcpy(acc, fp_ONE, sizeof acc);
        for (int i = 255; i >= 0; i--) {
          fp_mul(acc, acc, acc);
          if ((e[i / 64] >> (i % 64)) & 1) fp_mul(acc, acc, a);
        }
        memcpy(r, acc, sizeof acc);
      }

      typedef struct { uint64_t x[4], y[4], z[4]; } fp_pt;

      /* Complete projective addition, a = -3 (Renes-Costello-Batina alg. 4). */
      static void fp_padd(fp_pt *o, const fp_pt *p, const fp_pt *q) {
        uint64_t t0[4], t1[4], t2[4], t3[4], t4[4], X3[4], Y3[4], Z3[4];
        fp_mul(t0, p->x, q->x); fp_mul(t1, p->y, q->y); fp_mul(t2, p->z, q->z);
        fp_add(t3, p->x, p->y); fp_add(t4, q->x, q->y); fp_mul(t3, t3, t4);
        fp_add(t4, t0, t1); fp_sub(t3, t3, t4); fp_add(t4, p->y, p->z);
        fp_add(X3, q->y, q->z); fp_mul(t4, t4, X3); fp_add(X3, t1, t2);
        fp_sub(t4, t4, X3); fp_add(X3, p->x, p->z); fp_add(Y3, q->x, q->z);
        fp_mul(X3, X3, Y3); fp_add(Y3, t0, t2); fp_sub(Y3, X3, Y3);
        fp_mul(Z3, fp_B, t2); fp_sub(X3, Y3, Z3); fp_add(Z3, X3, X3);
        fp_add(X3, X3, Z3); fp_sub(Z3, t1, X3); fp_add(X3, t1, X3);
        fp_mul(Y3, fp_B, Y3); fp_add(t1, t2, t2); fp_add(t2, t1, t2);
        fp_sub(Y3, Y3, t2); fp_sub(Y3, Y3, t0); fp_add(t1, Y3, Y3);
        fp_add(Y3, t1, Y3); fp_add(t1, t0, t0); fp_add(t0, t1, t0);
        fp_sub(t0, t0, t2); fp_mul(t1, t4, Y3); fp_mul(t2, t0, Y3);
        fp_mul(Y3, X3, Z3); fp_add(Y3, Y3, t2); fp_mul(X3, t3, X3);
        fp_sub(X3, X3, t1); fp_mul(Z3, t4, Z3); fp_mul(t1, t3, t0);
        fp_add(Z3, Z3, t1);
        memcpy(o->x, X3, 32); memcpy(o->y, Y3, 32); memcpy(o->z, Z3, 32);
      }

      static void fp_wipe(void *p, size_t n) {
        volatile unsigned char *v = (volatile unsigned char *)p;
        while (n--) *v++ = 0;
      }

      /* k (32 big-endian bytes) times p, in constant time. */
      static void fp_smul(fp_pt *o, const unsigned char *k, const fp_pt *p) {
        fp_pt tab[16], acc, sel;
        memset(&tab[0], 0, sizeof tab[0]);
        memcpy(tab[0].y, fp_ONE, 32); /* the identity (0 : 1 : 0) */
        tab[1] = *p;
        for (int i = 2; i < 16; i++) fp_padd(&tab[i], &tab[i - 1], p);
        acc = tab[0];
        for (int i = 0; i < 64; i++) {
          uint64_t nib = (uint64_t)((k[i / 2] >> (i % 2 ? 0 : 4)) & 15);
          for (int d = 0; d < 4; d++) fp_padd(&acc, &acc, &acc);
          memset(&sel, 0, sizeof sel);
          for (uint64_t j = 0; j < 16; j++) {
            uint64_t m = 0 - (((j ^ nib) - 1) >> 63);
            for (int w = 0; w < 4; w++) {
              sel.x[w] |= tab[j].x[w] & m; sel.y[w] |= tab[j].y[w] & m; sel.z[w] |= tab[j].z[w] & m;
            }
          }
          fp_padd(&acc, &acc, &sel);
        }
        *o = acc;
        fp_wipe(tab, sizeof tab);
        fp_wipe(&sel, sizeof sel);
        fp_wipe(&acc, sizeof acc);
      }

      static void fp_from_bytes(uint64_t r[4], const unsigned char *b) {
        for (int w = 0; w < 4; w++) {
          uint64_t v = 0;
          for (int i = 0; i < 8; i++) v = (v << 8) | b[(3 - w) * 8 + i];
          r[w] = v;
        }
      }

      static void fp_to_bytes(unsigned char *b, const uint64_t r[4]) {
        for (int w = 0; w < 4; w++)
          for (int i = 0; i < 8; i++) b[(3 - w) * 8 + i] = (unsigned char)(r[w] >> (56 - 8 * i));
      }

      /* 1 when a < m (as integers). */
      static uint64_t fp_lt(const uint64_t a[4], const uint64_t m[4]) {
        uint64_t borrow = 0;
        for (int j = 0; j < 4; j++) { fp_u128 d = (fp_u128)a[j] - m[j] - borrow; borrow = (uint64_t)(d >> 64) & 1; }
        return borrow;
      }

      /* A valid private scalar: 0 < k < n. */
      static int fp_scalar_ok(const unsigned char *k) {
        uint64_t s[4];
        fp_from_bytes(s, k);
        uint64_t nz = s[0] | s[1] | s[2] | s[3];
        int ok = (int)(fp_lt(s, fp_N) & (uint64_t)(nz != 0));
        fp_wipe(s, sizeof s);
        return ok;
      }

      /* Affine output of a projective point: 0 at infinity. */
      static int fp_affine(unsigned char *x, unsigned char *y, const fp_pt *p) {
        uint64_t zi[4], ax[4], one[4] = {1, 0, 0, 0};
        if ((p->z[0] | p->z[1] | p->z[2] | p->z[3]) == 0) return 0;
        fp_inv(zi, p->z);
        fp_mul(ax, p->x, zi); fp_mul(ax, ax, one); fp_to_bytes(x, ax);
        if (y) { fp_mul(ax, p->y, zi); fp_mul(ax, ax, one); fp_to_bytes(y, ax); }
        fp_wipe(zi, sizeof zi);
        fp_wipe(ax, sizeof ax);
        return 1;
      }

      /* An uncompressed point on the curve (public data: may branch). */
      static int fp_decode(fp_pt *o, const unsigned char *b, intptr_t n) {
        uint64_t x[4], y[4], lhs[4], rhs[4], t[4];
        if (n != 65 || b[0] != 4) return 0;
        fp_from_bytes(x, b + 1);
        fp_from_bytes(y, b + 33);
        if (!fp_lt(x, fp_P) || !fp_lt(y, fp_P)) return 0;
        fp_mul(o->x, x, fp_R2);
        fp_mul(o->y, y, fp_R2);
        memcpy(o->z, fp_ONE, 32);
        fp_mul(lhs, o->y, o->y);
        fp_mul(t, o->x, o->x); fp_mul(rhs, t, o->x);
        fp_add(t, o->x, o->x); fp_add(t, t, o->x);
        fp_sub(rhs, rhs, t); fp_add(rhs, rhs, fp_B);
        return memcmp(lhs, rhs, 32) == 0;
      }

      static _Thread_local unsigned char rusp_p256_out[65];

      /* priv (32 bytes) -> 04 || X || Y; nothing (length 0) when priv is not in [1, n-1]. */
      const char *rusp_p256_public(const char *priv, intptr_t privlen) {
        sp_ffi_bin_len = 0;
        if (privlen != 32 || !fp_scalar_ok((const unsigned char *)priv)) return "";
        fp_pt g, r;
        memcpy(g.x, fp_GX, 32); memcpy(g.y, fp_GY, 32); memcpy(g.z, fp_ONE, 32);
        fp_smul(&r, (const unsigned char *)priv, &g);
        rusp_p256_out[0] = 4;
        int ok = fp_affine(rusp_p256_out + 1, rusp_p256_out + 33, &r);
        fp_wipe(&r, sizeof r);
        if (!ok) return "";
        sp_ffi_bin_len = 65;
        return (const char *)rusp_p256_out;
      }

      /* The x coordinate of priv * peer; nothing for an invalid peer point or scalar. */
      const char *rusp_p256_shared(const char *priv, intptr_t privlen, const char *peer, intptr_t peerlen) {
        sp_ffi_bin_len = 0;
        fp_pt q, r;
        if (privlen != 32 || !fp_scalar_ok((const unsigned char *)priv)) return "";
        if (!fp_decode(&q, (const unsigned char *)peer, peerlen)) return "";
        fp_smul(&r, (const unsigned char *)priv, &q);
        int ok = fp_affine(rusp_p256_out, NULL, &r);
        fp_wipe(&r, sizeof r);
        if (!ok) return "";
        sp_ffi_bin_len = 32;
        return (const char *)rusp_p256_out;
      }

      /* ---- ECDSA (FIPS 186-4) over a 32-byte hash: arithmetic mod n ---- */
      static uint64_t fn_n0, fn_R2[4], fn_ONE[4];
      static int fn_ready = 0;
      /* a - n when a >= n (a < 2n); public values only */
      static void fn_reduce(uint64_t a[4]) {
        uint64_t t[4], borrow = 0;
        for (int j = 0; j < 4; j++) { fp_u128 d = (fp_u128)a[j] - fp_N[j] - borrow; t[j] = (uint64_t)d; borrow = (uint64_t)(d >> 64) & 1; }
        uint64_t keep = 0 - borrow;
        for (int j = 0; j < 4; j++) a[j] = (a[j] & keep) | (t[j] & ~keep);
      }
      static void fn_add(uint64_t r[4], const uint64_t a[4], const uint64_t b[4]) {
        uint64_t t[4], s[4], carry = 0, borrow = 0;
        for (int j = 0; j < 4; j++) { fp_u128 c = (fp_u128)a[j] + b[j] + carry; t[j] = (uint64_t)c; carry = (uint64_t)(c >> 64); }
        for (int j = 0; j < 4; j++) { fp_u128 d = (fp_u128)t[j] - fp_N[j] - borrow; s[j] = (uint64_t)d; borrow = (uint64_t)(d >> 64) & 1; }
        uint64_t keep = 0 - ((~carry & borrow) & 1);
        for (int j = 0; j < 4; j++) r[j] = (t[j] & keep) | (s[j] & ~keep);
      }
      /* a * b * 2^-256 mod n (CIOS) */
      static void fn_mul(uint64_t r[4], const uint64_t a[4], const uint64_t b[4]) {
        uint64_t t[6] = {0, 0, 0, 0, 0, 0};
        for (int i = 0; i < 4; i++) {
          fp_u128 c = 0;
          for (int j = 0; j < 4; j++) { c += (fp_u128)a[j] * b[i] + t[j]; t[j] = (uint64_t)c; c >>= 64; }
          c += t[4]; t[4] = (uint64_t)c; t[5] = (uint64_t)(c >> 64);
          uint64_t m = t[0] * fn_n0;
          c = (fp_u128)m * fp_N[0] + t[0]; c >>= 64;
          for (int j = 1; j < 4; j++) { c += (fp_u128)m * fp_N[j] + t[j]; t[j - 1] = (uint64_t)c; c >>= 64; }
          c += t[4]; t[3] = (uint64_t)c; c >>= 64;
          t[4] = t[5] + (uint64_t)c;
        }
        uint64_t s[4], borrow = 0;
        for (int j = 0; j < 4; j++) { fp_u128 d = (fp_u128)t[j] - fp_N[j] - borrow; s[j] = (uint64_t)d; borrow = (uint64_t)(d >> 64) & 1; }
        uint64_t keep = 0 - ((~t[4] & borrow) & 1);
        for (int j = 0; j < 4; j++) r[j] = (t[j] & keep) | (s[j] & ~keep);
      }
      /* Once per process (pthread_once: event loops of one process run in
         parallel threads, and a flag set before the stores are visible
         gave another thread zero constants: a wrong ECDSA signature). */
      static void fn_init_once(void) {
        uint64_t inv = 1;
        for (int i = 0; i < 7; i++) inv *= 2 - fp_N[0] * inv;
        fn_n0 = 0 - inv;
        uint64_t x[4] = {1, 0, 0, 0};
        for (int i = 0; i < 512; i++) { fn_add(x, x, x); if (i == 255) memcpy(fn_ONE, x, 32); }
        memcpy(fn_R2, x, 32);
        fn_ready = 1;
      }
      static pthread_once_t fn_once = PTHREAD_ONCE_INIT;
      static void fn_init(void) { pthread_once(&fn_once, fn_init_once); }
      /* a^(n-2), Montgomery form in and out (the exponent is public) */
      static void fn_inv(uint64_t r[4], const uint64_t a[4]) {
        uint64_t e[4] = {fp_N[0] - 2, fp_N[1], fp_N[2], fp_N[3]}, acc[4];
        memcpy(acc, fn_ONE, 32);
        for (int i = 255; i >= 0; i--) {
          fn_mul(acc, acc, acc);
          if ((e[i / 64] >> (i % 64)) & 1) fn_mul(acc, acc, a);
        }
        memcpy(r, acc, 32);
      }
      static int fn_zero(const uint64_t a[4]) { return (a[0] | a[1] | a[2] | a[3]) == 0; }

      /* r || s over hash with nonce k; nothing when k (or r, s) is unusable: take another k. */
      const char *rusp_p256_sign(const char *priv, intptr_t privlen, const char *hash, const char *nonce) {
        sp_ffi_bin_len = 0;
        if (privlen != 32 || !fp_scalar_ok((const unsigned char *)priv) || !fp_scalar_ok((const unsigned char *)nonce)) return "";
        fn_init();
        fp_pt g, R;
        memcpy(g.x, fp_GX, 32); memcpy(g.y, fp_GY, 32); memcpy(g.z, fp_ONE, 32);
        fp_smul(&R, (const unsigned char *)nonce, &g);
        unsigned char xb[32];
        int ok = fp_affine(xb, NULL, &R);
        fp_wipe(&R, sizeof R);
        if (!ok) return "";
        uint64_t r[4], e[4], d[4], k[4], t[4], u[4], ki[4], s[4], one[4] = {1, 0, 0, 0};
        fp_from_bytes(r, xb); fn_reduce(r);
        if (fn_zero(r)) return "";
        fp_from_bytes(e, (const unsigned char *)hash); fn_reduce(e);
        fp_from_bytes(d, (const unsigned char *)priv);
        fp_from_bytes(k, (const unsigned char *)nonce);
        fn_mul(d, d, fn_R2); fn_mul(k, k, fn_R2); fn_mul(t, r, fn_R2); fn_mul(e, e, fn_R2);
        fn_mul(u, t, d);           /* r d */
        fn_add(u, u, e);           /* e + r d */
        fn_inv(ki, k);
        fn_mul(u, ki, u);          /* k^-1 (e + r d) */
        fn_mul(s, u, one);
        fp_wipe(d, sizeof d); fp_wipe(k, sizeof k); fp_wipe(ki, sizeof ki); fp_wipe(u, sizeof u);
        if (fn_zero(s)) return "";
        fp_to_bytes(rusp_p256_out, r);
        fp_to_bytes(rusp_p256_out + 32, s);
        sp_ffi_bin_len = 64;
        return (const char *)rusp_p256_out;
      }

      /* 1 when sig (r || s) is pub's signature of hash (public values only). */
      intptr_t rusp_p256_verify(const char *pub, intptr_t publen, const char *hash, const char *sig) {
        fp_pt q, g, a, b, sum;
        if (!fp_decode(&q, (const unsigned char *)pub, publen)) return 0;
        if (!fp_scalar_ok((const unsigned char *)sig) || !fp_scalar_ok((const unsigned char *)sig + 32)) return 0;
        fn_init();
        uint64_t r[4], s[4], e[4], w[4], u1[4], u2[4], one[4] = {1, 0, 0, 0};
        fp_from_bytes(r, (const unsigned char *)sig);
        fp_from_bytes(s, (const unsigned char *)sig + 32);
        fp_from_bytes(e, (const unsigned char *)hash); fn_reduce(e);
        fn_mul(s, s, fn_R2); fn_inv(w, s);
        fn_mul(e, e, fn_R2); fn_mul(u1, e, w); fn_mul(u1, u1, one);
        uint64_t rm[4]; fn_mul(rm, r, fn_R2); fn_mul(u2, rm, w); fn_mul(u2, u2, one);
        unsigned char b1[32], b2[32], xb[32];
        fp_to_bytes(b1, u1); fp_to_bytes(b2, u2);
        memcpy(g.x, fp_GX, 32); memcpy(g.y, fp_GY, 32); memcpy(g.z, fp_ONE, 32);
        fp_smul(&a, b1, &g);
        fp_smul(&b, b2, &q);
        fp_padd(&sum, &a, &b);
        if (!fp_affine(xb, NULL, &sum)) return 0;
        uint64_t x[4];
        fp_from_bytes(x, xb); fn_reduce(x);
        return memcmp(x, r, 32) == 0 ? 1 : 0;
      }
    C

    ffi_func :rusp_p256_public, [:str, :long], :binstr
    ffi_func :rusp_p256_shared, [:str, :long, :str, :long], :binstr
    ffi_func :rusp_p256_sign, [:str, :long, :str, :str], :binstr
    ffi_func :rusp_p256_verify, [:str, :long, :str, :str], :long

    # The public point (65 bytes, uncompressed) of a 32-byte scalar, or nil
    # when the scalar is 0 or not below the group order.
    #: (String) -> String?
    def self.public_key(priv)
      pub = P256.rusp_p256_public(priv, priv.bytesize).b
      pub.bytesize == 65 ? pub : nil
    end

    # A fresh key pair: [32-byte private scalar, 65-byte public point].
    #: () -> Array[String]
    def self.keypair
      while true
        priv = SecureRandom.random_bytes(32)
        pub = P256.public_key(priv)
        return [priv, pub] unless pub.nil?
      end
    end

    # ECDSA P-256 / SHA-256 signature of message, as JWS ES256 lays it out:
    # r || s, 32 bytes each (a fresh random nonce per signature).
    #: (String, String) -> String
    def self.sign(priv, message)
      raise ArgumentError, "not a P-256 private key" if P256.public_key(priv).nil?
      hash = Digest::SHA256.digest(message)
      while true
        sig = P256.rusp_p256_sign(priv, priv.bytesize, hash, SecureRandom.random_bytes(32)).b
        return sig if sig.bytesize == 64
      end
    end

    # Is sig (r || s) pub's ECDSA P-256 / SHA-256 signature of message?
    #: (String, String, String) -> bool
    def self.verify(pub, message, sig)
      return false unless sig.bytesize == 64
      P256.rusp_p256_verify(pub, pub.bytesize, Digest::SHA256.digest(message), sig) == 1
    end

    # The shared secret (the x coordinate, 32 bytes) with a peer's
    # uncompressed point, or nil when the point is malformed or off the curve.
    #: (String, String) -> String?
    def self.shared(priv, peer)
      s = P256.rusp_p256_shared(priv, priv.bytesize, peer, peer.bytesize).b
      s.bytesize == 32 ? s : nil
    end
  end
end
