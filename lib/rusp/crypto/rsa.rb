# Rusp::RSA -- RSA signatures with a private key: PKCS #1 v1.5 and PSS
# (RFC 8017), for the integrations that sign requests (Google service
# accounts' RS256 JWTs and V4 signed URLs, and anything else that needs
# RS256/PS256).
#
#   key = Rusp::RSA::PrivateKey.from_pem(File.read("key.pem"))   # PKCS #8 or PKCS #1
#   sig = key.sign_pkcs1(Rusp::RSA::SHA256, data)                 # RS256
#   sig = key.sign_pss(Rusp::RSA::SHA256, data)                   # PS256 (salt = hash length)
#   key.public_key                                                 # a Rusp::X509::PublicKey (verify)
#
# The private operation is C (below), written to be timing-safe:
#
# * Montgomery multiplication over 64-bit limbs, with the final
#   subtraction chosen by a mask, not a branch;
# * fixed-window (4-bit) exponentiation that always squares four times and
#   multiplies once per window, its table entry read by scanning the whole
#   table with masks (no secret-dependent memory address);
# * the exponent's leading zero windows are processed like any other (the
#   work depends on the size of the modulus only);
# * CRT (two half-size exponentiations), with the inputs reduced modulo
#   p and q by Montgomery reduction rather than division;
# * base blinding: the input is multiplied by r^e for a fresh random r and
#   the result by r^-1, so the exponentiation never sees a value an
#   attacker chose; r^-1 is computed with Fermat's little theorem in each
#   half (constant-time exponentiations again, no variable-time inversion);
# * the signature is checked with the public exponent before it is
#   returned (a fault in the CRT halves would otherwise leak a factor);
# * every intermediate holding secrets is wiped before returning.
#
# Moduli of 1024 to 8192 bits are accepted for signing (2048 and up is
# what anyone should use; 1024 is there for old keys and tests).
require_relative "../crypto/base64"
require_relative "../crypto/digest"
require_relative "../crypto/secure_random"
require_relative "../net/x509"

module Rusp
  module RSA
    class Error < StandardError; end

    SHA256 = 2
    SHA384 = 3
    SHA512 = 4

    ffi_source <<~C
      #include <stdint.h>
      #include <string.h>
      #include <stdlib.h>

      typedef uint64_t fr_l;
      typedef unsigned __int128 fr_d;
      #define FR_MAX 128              /* limbs of the largest modulus (8192 bits) */
      #define FR_W (2 * FR_MAX + 2)   /* a product, plus room for carries */

      static void fr_wipe(void *p, size_t n) {
        volatile unsigned char *v = (volatile unsigned char *)p;
        while (n--) *v++ = 0;
      }

      /* big-endian bytes -> L limbs (little-endian); -1 if they do not fit */
      static int fr_from_be(fr_l *x, int L, const unsigned char *s, intptr_t n) {
        memset(x, 0, (size_t)L * 8);
        for (intptr_t i = 0; i < n; i++) {
          unsigned char b = s[n - 1 - i];
          intptr_t li = i / 8;
          if (li >= L) { if (b) return -1; continue; }
          x[li] |= (fr_l)b << (8 * (i % 8));
        }
        return 0;
      }

      static void fr_to_be(unsigned char *out, intptr_t k, const fr_l *x, int L) {
        for (intptr_t i = 0; i < k; i++) {
          intptr_t li = i / 8;
          out[k - 1 - i] = li < L ? (unsigned char)(x[li] >> (8 * (i % 8))) : 0;
        }
      }

      /* -m^-1 mod 2^64 (m odd) */
      static fr_l fr_m0inv(fr_l m0) {
        fr_l inv = m0;
        for (int i = 0; i < 6; i++) inv *= 2 - m0 * inv;
        return (fr_l)0 - inv;
      }

      /* out = (a if mask is all ones, else b) */
      static void fr_select(fr_l *out, const fr_l *a, const fr_l *b, fr_l mask, int L) {
        for (int i = 0; i < L; i++) out[i] = (a[i] & mask) | (b[i] & ~mask);
      }

      /* Montgomery reduction of t (2L+1 limbs, t[2L] = 0 on entry; t < m*R)
         into out (L limbs, < m). Constant time. Clobbers t. */
      static void fr_redc(fr_l *out, fr_l *t, const fr_l *m, int L, fr_l m0inv) {
        fr_l c2 = 0;
        for (int i = 0; i < L; i++) {
          fr_l u = t[i] * m0inv;
          fr_l carry = 0;
          for (int j = 0; j < L; j++) {
            fr_d p = (fr_d)u * m[j] + t[i + j] + carry;
            t[i + j] = (fr_l)p;
            carry = (fr_l)(p >> 64);
          }
          fr_d s = (fr_d)t[i + L] + carry + c2;
          t[i + L] = (fr_l)s;
          c2 = (fr_l)(s >> 64);
        }
        t[2 * L] += c2;
        /* res = t[L .. 2L]; subtract m once if res >= m */
        fr_l d[FR_MAX];
        fr_l borrow = 0;
        for (int j = 0; j < L; j++) {
          fr_d s = (fr_d)t[L + j] - m[j] - borrow;
          d[j] = (fr_l)s;
          borrow = (fr_l)(s >> 64) & 1;
        }
        fr_l top = t[2 * L];
        fr_l mask = (fr_l)0 - ((top | (borrow ^ 1)) & 1);
        fr_select(out, d, t + L, mask, L);
        fr_wipe(d, sizeof d);
      }

      /* out = a*b*R^-1 mod m (a, b < m; L limbs). out may alias a or b. */
      static void fr_mul(fr_l *out, const fr_l *a, const fr_l *b, const fr_l *m, int L, fr_l m0inv) {
        fr_l t[FR_W];
        memset(t, 0, sizeof(fr_l) * (size_t)(2 * L + 1));
        for (int i = 0; i < L; i++) {
          fr_l carry = 0;
          for (int j = 0; j < L; j++) {
            fr_d p = (fr_d)a[i] * b[j] + t[i + j] + carry;
            t[i + j] = (fr_l)p;
            carry = (fr_l)(p >> 64);
          }
          t[i + L] = carry;
        }
        fr_redc(out, t, m, L, m0inv);
        fr_wipe(t, sizeof t);
      }

      /* R^2 mod m by doubling 2*64*L times (constant time). */
      static void fr_r2(fr_l *x, const fr_l *m, int L) {
        fr_l d[FR_MAX];
        memset(x, 0, (size_t)L * 8);
        x[0] = 1;
        for (int k = 0; k < 128 * L; k++) {
          fr_l c = 0;
          for (int j = 0; j < L; j++) {
            fr_l nc = x[j] >> 63;
            x[j] = (x[j] << 1) | c;
            c = nc;
          }
          fr_l borrow = 0;
          for (int j = 0; j < L; j++) {
            fr_d s = (fr_d)x[j] - m[j] - borrow;
            d[j] = (fr_l)s;
            borrow = (fr_l)(s >> 64) & 1;
          }
          fr_l mask = (fr_l)0 - ((c | (borrow ^ 1)) & 1);
          fr_select(x, d, x, mask, L);
        }
        fr_wipe(d, sizeof d);
      }

      /* A wide number X (nx limbs, X < m*R) -> X*R mod m (Montgomery form). */
      static void fr_to_mont_wide(fr_l *out, const fr_l *X, int nx, const fr_l *m, int L, fr_l m0inv, const fr_l *r2) {
        fr_l t[FR_W];
        memset(t, 0, sizeof(fr_l) * (size_t)(2 * L + 1));
        for (int i = 0; i < nx && i < 2 * L; i++) t[i] = X[i];
        fr_redc(out, t, m, L, m0inv);          /* X R^-1 */
        fr_mul(out, out, r2, m, L, m0inv);     /* X */
        fr_mul(out, out, r2, m, L, m0inv);     /* X R */
        fr_wipe(t, sizeof t);
      }

      /* out = base^exp mod m, all in Montgomery form (base, out); exp has
         le limbs. Fixed 4-bit windows, masked table reads. */
      static void fr_exp(fr_l *out, const fr_l *base, const fr_l *exp, int le, const fr_l *m, int L, fr_l m0inv,
                         const fr_l *one) {
        static _Thread_local fr_l tabs[16][FR_MAX];
        fr_l (*tab)[FR_MAX] = tabs;
        fr_l acc[FR_MAX], sel[FR_MAX];
        memcpy(tab[0], one, (size_t)L * 8);
        memcpy(tab[1], base, (size_t)L * 8);
        for (int i = 2; i < 16; i++) fr_mul(tab[i], tab[i - 1], base, m, L, m0inv);
        memcpy(acc, one, (size_t)L * 8);
        for (int w = le * 16 - 1; w >= 0; w--) {
          for (int s = 0; s < 4; s++) fr_mul(acc, acc, acc, m, L, m0inv);
          fr_l bits = (exp[w / 16] >> (4 * (w % 16))) & 15;
          memset(sel, 0, (size_t)L * 8);
          for (fr_l k = 0; k < 16; k++) {
            fr_l x = k ^ bits;
            fr_l mask = (((x | ((fr_l)0 - x)) >> 63) & 1) - 1; /* all ones when k == bits */
            for (int j = 0; j < L; j++) sel[j] |= tab[k][j] & mask;
          }
          fr_mul(acc, acc, sel, m, L, m0inv);
        }
        memcpy(out, acc, (size_t)L * 8);
        fr_wipe(tab, sizeof tabs);
        fr_wipe(acc, sizeof acc);
        fr_wipe(sel, sizeof sel);
      }

      /* Montgomery context for one modulus. */
      typedef struct { int L; fr_l m[FR_MAX]; fr_l r2[FR_MAX]; fr_l one[FR_MAX]; fr_l m0inv; } fr_ctx;

      static void fr_ctx_init(fr_ctx *c, const fr_l *m, int L) {
        fr_l unit[FR_MAX];
        c->L = L;
        memcpy(c->m, m, (size_t)L * 8);
        c->m0inv = fr_m0inv(m[0]);
        fr_r2(c->r2, m, L);
        memset(unit, 0, sizeof unit);
        unit[0] = 1;
        fr_mul(c->one, unit, c->r2, m, L, c->m0inv); /* R mod m */
      }

      /* x mod m (x wide, nx limbs; x < m*R) in normal form. */
      static void fr_mod(fr_l *out, const fr_l *x, int nx, const fr_ctx *c) {
        fr_l unit[FR_MAX];
        memset(unit, 0, sizeof unit);
        unit[0] = 1;
        fr_to_mont_wide(out, x, nx, c->m, c->L, c->m0inv, c->r2);
        fr_mul(out, out, unit, c->m, c->L, c->m0inv);
      }

      /* x^e mod m, normal form in and out (x < m*R, wide nx limbs). */
      static void fr_powmod(fr_l *out, const fr_l *x, int nx, const fr_l *e, int le, const fr_ctx *c) {
        fr_l xm[FR_MAX], unit[FR_MAX];
        memset(unit, 0, sizeof unit);
        unit[0] = 1;
        fr_to_mont_wide(xm, x, nx, c->m, c->L, c->m0inv, c->r2);
        fr_exp(out, xm, e, le, c->m, c->L, c->m0inv, c->one);
        fr_mul(out, out, unit, c->m, c->L, c->m0inv);
        fr_wipe(xm, sizeof xm);
      }

      /* CRT recombination: m = m2 + q * (qinv * (m1 - m2) mod p); m1 < p,
         m2 < q (both Lh limbs); out has 2*Lh limbs. */
      static void fr_crt(fr_l *out, const fr_l *m1, const fr_l *m2, const fr_ctx *P, const fr_l *q, const fr_l *qinv_m) {
        int L = P->L;
        fr_l m2p[FR_MAX], h[FR_MAX], d[FR_MAX];
        fr_mod(m2p, m2, L, P);                 /* m2 mod p */
        fr_l borrow = 0;
        for (int j = 0; j < L; j++) {          /* d = m1 - m2p (mod p) */
          fr_d s = (fr_d)m1[j] - m2p[j] - borrow;
          d[j] = (fr_l)s;
          borrow = (fr_l)(s >> 64) & 1;
        }
        fr_l mask = (fr_l)0 - borrow, carry = 0;
        for (int j = 0; j < L; j++) {
          fr_d s = (fr_d)d[j] + (P->m[j] & mask) + carry;
          d[j] = (fr_l)s;
          carry = (fr_l)(s >> 64);
        }
        /* h = qinv * d mod p: qinv_m is qinv in Montgomery form */
        fr_mul(h, d, qinv_m, P->m, L, P->m0inv);
        /* out = h * q + m2 */
        memset(out, 0, sizeof(fr_l) * (size_t)(2 * L));
        for (int i = 0; i < L; i++) {
          fr_l c = 0;
          for (int j = 0; j < L; j++) {
            fr_d p = (fr_d)h[i] * q[j] + out[i + j] + c;
            out[i + j] = (fr_l)p;
            c = (fr_l)(p >> 64);
          }
          out[i + L] = c;
        }
        carry = 0;
        for (int j = 0; j < 2 * L; j++) {
          fr_d s = (fr_d)out[j] + (j < L ? m2[j] : 0) + carry;
          out[j] = (fr_l)s;
          carry = (fr_l)(s >> 64);
        }
        fr_wipe(m2p, sizeof m2p); fr_wipe(h, sizeof h); fr_wipe(d, sizeof d);
      }

      typedef struct {
        int Ln, L;
        fr_ctx N, P, Q;
        fr_l e[FR_MAX], dp[FR_MAX], dq[FR_MAX], qinv_m[FR_MAX], pm2[FR_MAX], qm2[FR_MAX];
      } fr_key;

      static int fr_limbs(intptr_t bytes) { return (int)((bytes + 7) / 8); }

      /* x - 2 (x odd and > 2) */
      static void fr_sub2(fr_l *out, const fr_l *x, int L) {
        fr_l borrow = 2;
        for (int j = 0; j < L; j++) {
          fr_d s = (fr_d)x[j] - borrow;
          out[j] = (fr_l)s;
          borrow = (fr_l)(s >> 64) & 1;
        }
      }

      /* Reads "len(4) bytes" fields from the packed key. */
      static const unsigned char *fr_field(const unsigned char **pos, const unsigned char *end, intptr_t *len) {
        if (end - *pos < 4) return NULL;
        const unsigned char *p = *pos;
        intptr_t n = ((intptr_t)p[0] << 24) | ((intptr_t)p[1] << 16) | ((intptr_t)p[2] << 8) | p[3];
        if (n < 0 || end - p - 4 < n) return NULL;
        *pos = p + 4 + n;
        *len = n;
        return p + 4;
      }

      static _Thread_local fr_key rusp_rsa_k;
      static _Thread_local unsigned char rusp_rsa_out[3 * FR_MAX * 8];
      static _Thread_local intptr_t rusp_rsa_res;

      /* The private operation s = m^d mod n (CRT, blinded, verified).
         key: n, e, p, q, dP, dQ, qInv as length-prefixed big-endian fields;
         m: the encoded message (|n| bytes); rnd: random bytes (>= |n|);
         blind: the blinding pair (r^e, r^-1 mod n; 2|n| bytes) from the
         previous call, or empty for a fresh one made from rnd.
         Answers the signature and the next blinding pair (the pair
         squared), 3|n| bytes; rusp_rsa_res: |n|, or < 0 on error. */
      const char *rusp_rsa_private(const char *key, intptr_t keylen, const char *msg, intptr_t mlen, const char *rnd, intptr_t rlen,
                                    const char *blind, intptr_t blen) {
        fr_key *k = &rusp_rsa_k;
        const unsigned char *pos = (const unsigned char *)key, *end = pos + keylen;
        const unsigned char *f[7];
        intptr_t fl[7];
        rusp_rsa_res = -1;
        sp_ffi_bin_len = 0;
        for (int i = 0; i < 7; i++) {
          f[i] = fr_field(&pos, end, &fl[i]);
          if (!f[i]) return "";
        }
        intptr_t nbytes = fl[0];
        if (nbytes < 128 || nbytes > FR_MAX * 8 || mlen != nbytes || (blen != 2 * nbytes && rlen < nbytes)) return "";
        if (f[0][0] == 0) return "";
        int Ln = fr_limbs(nbytes);
        intptr_t hb = fl[2] > fl[3] ? fl[2] : fl[3];
        int L = fr_limbs(hb);
        if (2 * L > FR_MAX || L < 1) return "";
        fr_l n[FR_MAX], p[FR_MAX], q[FR_MAX], tmp[FR_MAX];
        memset(k, 0, sizeof *k);
        k->Ln = Ln; k->L = L;
        if (fr_from_be(n, Ln, f[0], fl[0]) || fr_from_be(k->e, 1, f[1], fl[1]) || fr_from_be(p, L, f[2], fl[2]) ||
            fr_from_be(q, L, f[3], fl[3]) || fr_from_be(k->dp, L, f[4], fl[4]) || fr_from_be(k->dq, L, f[5], fl[5]) ||
            fr_from_be(tmp, L, f[6], fl[6])) { fr_wipe(k, sizeof *k); return ""; }
        if (!(n[0] & 1) || !(p[0] & 1) || !(q[0] & 1)) { fr_wipe(k, sizeof *k); fr_wipe(p, sizeof p); fr_wipe(q, sizeof q); return ""; }
        fr_ctx_init(&k->N, n, Ln);
        fr_ctx_init(&k->P, p, L);
        fr_ctx_init(&k->Q, q, L);
        fr_mul(k->qinv_m, tmp, k->P.r2, p, L, k->P.m0inv); /* qinv in Montgomery form mod p */
        fr_sub2(k->pm2, p, L);
        fr_sub2(k->qm2, q, L);

        fr_l m[FR_MAX], r[FR_MAX], re[FR_MAX], c[FR_MAX], m1[FR_MAX], m2[FR_MAX], s[2 * FR_MAX];
        fr_l ri[2 * FR_MAX], rp[FR_MAX], rq[FR_MAX], chk[FR_MAX];
        if (fr_from_be(m, Ln, (const unsigned char *)msg, mlen)) goto fail;
        /* m < n (checked in constant time is unnecessary: m is public) */
        {
          fr_l borrow = 0;
          for (int j = 0; j < Ln; j++) { fr_d d = (fr_d)m[j] - n[j] - borrow; borrow = (fr_l)(d >> 64) & 1; }
          if (!borrow) goto fail;
        }
        memset(ri, 0, sizeof ri);
        if (blen == 2 * nbytes) {
          /* the previous pair, squared there: r^e and r^-1 */
          memset(r, 0, sizeof r);
          if (fr_from_be(re, Ln, (const unsigned char *)blind, nbytes) ||
              fr_from_be(ri, Ln, (const unsigned char *)blind + nbytes, nbytes)) goto fail;
        } else {
          /* r: |n|-1 random bytes, so r < n */
          fr_from_be(r, Ln, (const unsigned char *)rnd + 1, nbytes - 1);
          fr_powmod(re, r, Ln, k->e, 1, &k->N);
          /* r^-1 mod n: r^(p-2) mod p and r^(q-2) mod q, recombined */
          fr_powmod(rp, r, Ln, k->pm2, L, &k->P);
          fr_powmod(rq, r, Ln, k->qm2, L, &k->Q);
          fr_crt(ri, rp, rq, &k->P, q, k->qinv_m);
          for (int j = Ln; j < 2 * FR_MAX; j++) ri[j] = 0; /* (< n) */
        }
        /* blind: c = m * r^e mod n */
        {
          fr_l a[FR_MAX], b[FR_MAX];
          fr_to_mont_wide(a, m, Ln, k->N.m, Ln, k->N.m0inv, k->N.r2);
          fr_to_mont_wide(b, re, Ln, k->N.m, Ln, k->N.m0inv, k->N.r2);
          fr_mul(a, a, b, k->N.m, Ln, k->N.m0inv);
          memset(b, 0, sizeof b); b[0] = 1;
          fr_mul(c, a, b, k->N.m, Ln, k->N.m0inv);
          fr_wipe(a, sizeof a);
        }
        /* s' = c^d by CRT */
        fr_powmod(m1, c, Ln, k->dp, L, &k->P);
        fr_powmod(m2, c, Ln, k->dq, L, &k->Q);
        memset(s, 0, sizeof s);
        fr_crt(s, m1, m2, &k->P, q, k->qinv_m);
        /* unblind: s = s' * r^-1 mod n */
        {
          fr_l a[FR_MAX], b[FR_MAX];
          fr_to_mont_wide(a, s, 2 * L < Ln ? 2 * L : Ln, k->N.m, Ln, k->N.m0inv, k->N.r2);
          fr_to_mont_wide(b, ri, Ln, k->N.m, Ln, k->N.m0inv, k->N.r2);
          fr_mul(a, a, b, k->N.m, Ln, k->N.m0inv);
          fr_l unit[FR_MAX];
          memset(unit, 0, sizeof unit); unit[0] = 1;
          fr_mul(s, a, unit, k->N.m, Ln, k->N.m0inv);
          /* the next pair: (r^e)^2 and (r^-1)^2 */
          fr_mul(b, b, b, k->N.m, Ln, k->N.m0inv);
          fr_mul(ri, b, unit, k->N.m, Ln, k->N.m0inv);
          fr_to_mont_wide(a, re, Ln, k->N.m, Ln, k->N.m0inv, k->N.r2);
          fr_mul(a, a, a, k->N.m, Ln, k->N.m0inv);
          fr_mul(re, a, unit, k->N.m, Ln, k->N.m0inv);
          fr_wipe(a, sizeof a); fr_wipe(b, sizeof b);
        }
        /* verify: s^e mod n == m */
        fr_powmod(chk, s, Ln, k->e, 1, &k->N);
        {
          fr_l diff = 0;
          for (int j = 0; j < Ln; j++) diff |= chk[j] ^ m[j];
          if (diff) goto fail;
        }
        fr_to_be(rusp_rsa_out, nbytes, s, Ln);
        fr_to_be(rusp_rsa_out + nbytes, nbytes, re, Ln);
        fr_to_be(rusp_rsa_out + 2 * nbytes, nbytes, ri, Ln);
        rusp_rsa_res = nbytes;
        sp_ffi_bin_len = (int)(3 * nbytes);
      fail:
        fr_wipe(k, sizeof *k); fr_wipe(p, sizeof p); fr_wipe(q, sizeof q); fr_wipe(tmp, sizeof tmp);
        fr_wipe(m1, sizeof m1); fr_wipe(m2, sizeof m2); fr_wipe(c, sizeof c); fr_wipe(r, sizeof r);
        fr_wipe(re, sizeof re); fr_wipe(ri, sizeof ri); fr_wipe(rp, sizeof rp); fr_wipe(rq, sizeof rq);
        if (rusp_rsa_res < 0) fr_wipe(s, sizeof s);
        return rusp_rsa_res < 0 ? "" : (const char *)rusp_rsa_out;
      }
      intptr_t rusp_rsa_result(void) { return rusp_rsa_res; }
    C

    ffi_func :rusp_rsa_private, [:str, :long, :str, :long, :str, :long, :str, :long], :binstr
    ffi_func :rusp_rsa_result, [], :long

    # PKCS #8 rsaEncryption, and PKCS #1 RSAPrivateKey: the integers that
    # matter for signing.
    class PrivateKey
      attr_reader :bits #: Integer

      # @rbs @fields: Array[String]
      # @rbs @packed: String
      # @rbs @blind: String
      # @rbs @blind_uses: Integer

      #: (Array[String]) -> void
      def initialize(fields)
        @fields = fields # n, e, d, p, q, dP, dQ, qInv (big-endian, no leading zeros)
        n = fields[0]
        raise Error, "RSA key: empty modulus" if n.empty?
        top = n.getbyte(0).to_i
        b = 0
        while top > 0
          b += 1
          top >>= 1
        end
        @bits = (n.bytesize - 1) * 8 + b
        raise Error, "RSA key of #{@bits} bits is not supported (1024 to 8192)" if @bits < 1024 || @bits > 8192
        [3, 4].each do |i|
          raise Error, "RSA key: prime too large" if fields[i].bytesize * 2 > 128 * 8
          raise Error, "RSA key: bad prime" if fields[i].empty? || (fields[i].getbyte(fields[i].bytesize - 1).to_i & 1) == 0
        end
        raise Error, "RSA key: bad public exponent" if fields[1].empty? || fields[1].bytesize > 8
        packed = "".b
        [0, 1, 3, 4, 5, 6, 7].each do |i|
          f = fields[i]
          packed << [f.bytesize].pack("N").b << f
        end
        @packed = packed
        @blind = ""
        @blind_uses = 0
      end

      # The size of a signature in bytes.
      #: () -> Integer
      def size
        (@bits + 7) / 8
      end

      # The public half, for Rusp::X509.verify.
      #: () -> Rusp::X509::PublicKey
      def public_key
        zero = X509::BIG - X509::BIG
        X509::PublicKey.new(1, @bits, X509.int_of(@fields[0]), X509.int_of(@fields[1]), nil, zero, zero)
      end

      # The modulus and exponent (big-endian bytes), e.g. for a JWK.
      #: () -> String
      def n_bytes
        @fields[0]
      end

      #: () -> String
      def e_bytes
        @fields[1]
      end

      # RSASSA-PKCS1-v1_5 (RS256/384/512).
      #: (Integer, String) -> String
      def sign_pkcs1(hash, msg)
        di = X509::DIGEST_INFO[hash]
        raise Error, "unsupported hash" if di.nil?
        t = di + X509.digest(hash, msg.b)
        k = size
        raise Error, "RSA key too small for this hash" if k < t.bytesize + 11
        em = ("\x00\x01".b + ("\xff" * (k - t.bytesize - 3)).b + "\x00".b + t).b
        private_op(em)
      end

      # RSASSA-PSS with MGF1 of the same hash and a salt as long as the hash
      # (PS256/384/512, TLS 1.3, RFC 8017's recommendation).
      #: (Integer, String) -> String
      def sign_pss(hash, msg)
        hlen = X509.hash_len(hash)
        em_bits = @bits - 1
        em_len = (em_bits + 7) / 8
        raise Error, "RSA key too small for PSS with this hash" if em_len < 2 * hlen + 2
        mhash = X509.digest(hash, msg.b)
        salt = SecureRandom.random_bytes(hlen)
        h = X509.digest(hash, ("\x00" * 8).b + mhash + salt)
        db = ("\x00" * (em_len - 2 * hlen - 2)).b + "\x01".b + salt
        mask = X509.mgf1(hash, h, db.bytesize)
        out = Array.new(db.bytesize, 0)
        i = 0
        while i < db.bytesize
          out[i] = db.getbyte(i).to_i ^ mask.getbyte(i).to_i
          i += 1
        end
        out[0] &= (0xff >> (8 * em_len - em_bits))
        em = out.pack("C*").b + h + "\xbc".b
        em = "\x00".b + em if em.bytesize < size
        private_op(em)
      end

      # s = em^d mod n in C, blinded. The blinding pair is squared after
      # each use and made afresh every 32 signatures (OpenSSL's schedule);
      # a failure is retried once with a fresh pair.
      #: (String) -> String
      def private_op(em)
        tries = 0
        while tries < 2
          k = size
          @blind = "" if @blind_uses >= 32 || tries > 0
          @blind_uses = 0 if @blind.empty?
          rnd = @blind.empty? ? SecureRandom.random_bytes(k) : "".b
          out = RSA.rusp_rsa_private(@packed, @packed.bytesize, em, em.bytesize, rnd, @blind.empty? ? k : 0, @blind, @blind.bytesize)
          if RSA.rusp_rsa_result == k && out.bytesize == 3 * k
            @blind = out.byteslice(k, 2 * k).to_s.b
            @blind_uses += 1
            return out.byteslice(0, k).to_s.b
          end
          tries += 1
        end
        raise Error, "RSA signing failed (inconsistent key?)"
      end

      # -----BEGIN PRIVATE KEY----- (PKCS #8) or -----BEGIN RSA PRIVATE KEY----- (PKCS #1).
      #: (String) -> Rusp::RSA::PrivateKey
      def self.from_pem(text)
        t = text.to_s.b # (any bytes: a broken file must raise RSA::Error, not an encoding error)
        [["-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----", false],
         ["-----BEGIN RSA PRIVATE KEY-----", "-----END RSA PRIVATE KEY-----", true]].each do |mark|
          a = t.index(mark[0].to_s.b)
          next if a.nil?
          b = t.index(mark[1].to_s.b, a)
          raise Error, "RSA key: unterminated PEM block" if b.nil?
          body = t[(a + mark[0].to_s.length)...b].to_s
          raise Error, "RSA key: bad PEM body" unless body.match?(/\A[A-Za-z0-9+\/=\s]*\z/n)
          der = Base64.decode64(body.gsub(/\s/n, ""))
          return mark[2] == true ? PrivateKey.from_pkcs1(der) : PrivateKey.from_der(der)
        end
        raise Error, "RSA key: no PRIVATE KEY block (encrypted keys are not supported)"
      end

      # PKCS #8 PrivateKeyInfo (or, failing that, PKCS #1).
      #: (String) -> Rusp::RSA::PrivateKey
      def self.from_der(der)
        d = begin
          X509.der(der.b)
        rescue X509::Error => e
          raise Error, "RSA key: #{e.message}"
        end
        raise Error, "RSA key: not a SEQUENCE" unless d.tag == 0x30
        kids = PrivateKey.kids(d)
        raise Error, "RSA key: too few fields" if kids.size < 3
        if kids[1].tag == 0x30
          alg = PrivateKey.kids(kids[1])
          raise Error, "RSA key: no algorithm" if alg.empty?
          raise Error, "RSA key: not an RSA key" unless alg[0].tag == 6 && X509.hex(alg[0].value) == X509::OID_RSA
          raise Error, "RSA key: no key" unless kids[2].tag == 4
          return PrivateKey.from_pkcs1(kids[2].value)
        end
        PrivateKey.from_pkcs1(der)
      end

      # RSAPrivateKey ::= SEQUENCE { version, n, e, d, p, q, dP, dQ, qInv, ... }
      #: (String) -> Rusp::RSA::PrivateKey
      def self.from_pkcs1(der)
        d = begin
          X509.der(der.b)
        rescue X509::Error => e
          raise Error, "RSA key: #{e.message}"
        end
        raise Error, "RSA key: not a SEQUENCE" unless d.tag == 0x30
        kids = PrivateKey.kids(d)
        raise Error, "RSA key: too few fields" if kids.size < 9
        fields = [""]
        fields.clear
        i = 1
        while i <= 8
          k = kids[i]
          raise Error, "RSA key: expected an INTEGER" unless k.tag == 2
          v = k.value
          raise Error, "RSA key: negative integer" if !v.empty? && v.getbyte(0).to_i >= 0x80
          j = 0
          j += 1 while j < v.bytesize && v.getbyte(j) == 0
          fields << v.byteslice(j, v.bytesize - j).to_s.b
          i += 1
        end
        PrivateKey.new(fields)
      end

      #: (Rusp::X509::Der) -> Array[Rusp::X509::Der]
      def self.kids(d)
        d.children
      rescue X509::Error => e
        raise Error, "RSA key: #{e.message}"
      end
    end
  end
end
