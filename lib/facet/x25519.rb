# Facet::X25519 -- Diffie-Hellman on Curve25519 (RFC 7748), in Ruby, for
# the TLS client's key exchange.
#
#   priv = SecureRandom.random_bytes(32)
#   pub  = X25519.public_key(priv)            # 32 bytes
#   shared = X25519.shared(priv, peer_pub)    # 32 bytes (nil: low-order peer key)
#
# Field elements are 16 limbs of 16 bits (the representation of TweetNaCl,
# whose ladder this follows). The private key is secret, so the code has
# no branch and no memory access that depends on it: the Montgomery
# ladder always runs 255 steps, and the conditional swap is a masked XOR
# (`sel`). Every product of two limbs and every sum of 16 of them fits a
# 64-bit Integer, so Spinel compiles the arithmetic to plain machine
# operations. Verified against the RFC 7748 test vectors
# (test/unit/crypto_test.rb).
module Facet
  module X25519
    #: () -> Array[Integer]
    def self.gf
      Array.new(16, 0)
    end

    #: (Array[Integer]) -> void
    def self.carry(o)
      i = 0
      while i < 16
        o[i] += 65_536
        c = o[i] >> 16
        if i < 15
          o[i + 1] += c - 1
        else
          o[0] += 38 * (c - 1)
        end
        o[i] -= c << 16
        i += 1
      end
      nil
    end

    # Swaps p and q when b is 1, leaves them when 0; no branch on b.
    #: (Array[Integer], Array[Integer], Integer) -> void
    def self.sel(p, q, b)
      c = ~(b - 1)
      i = 0
      while i < 16
        t = c & (p[i] ^ q[i])
        p[i] ^= t
        q[i] ^= t
        i += 1
      end
      nil
    end

    #: (Array[Integer], Array[Integer], Array[Integer]) -> void
    def self.add(o, a, b)
      i = 0
      while i < 16
        o[i] = a[i] + b[i]
        i += 1
      end
      nil
    end

    #: (Array[Integer], Array[Integer], Array[Integer]) -> void
    def self.sub(o, a, b)
      i = 0
      while i < 16
        o[i] = a[i] - b[i]
        i += 1
      end
      nil
    end

    # o = a * b (o may be a or b); t is 31 limbs of scratch.
    #: (Array[Integer], Array[Integer], Array[Integer], Array[Integer]) -> void
    def self.mul(o, a, b, t)
      i = 0
      while i < 31
        t[i] = 0
        i += 1
      end
      i = 0
      while i < 16
        ai = a[i]
        j = 0
        while j < 16
          t[i + j] += ai * b[j]
          j += 1
        end
        i += 1
      end
      i = 0
      while i < 15
        t[i] += 38 * t[i + 16]
        i += 1
      end
      i = 0
      while i < 16
        o[i] = t[i]
        i += 1
      end
      X25519.carry(o)
      X25519.carry(o)
      nil
    end

    # o = i^(p - 2), the inverse.
    #: (Array[Integer], Array[Integer], Array[Integer]) -> void
    def self.invert(o, inp, t)
      c = X25519.gf
      k = 0
      while k < 16
        c[k] = inp[k]
        k += 1
      end
      a = 253
      while a >= 0
        X25519.mul(c, c, c, t)
        X25519.mul(c, c, inp, t) if a != 2 && a != 4
        a -= 1
      end
      k = 0
      while k < 16
        o[k] = c[k]
        k += 1
      end
      nil
    end

    #: (Array[Integer]) -> String
    def self.pack(n)
      t = X25519.gf
      m = X25519.gf
      i = 0
      while i < 16
        t[i] = n[i]
        i += 1
      end
      X25519.carry(t)
      X25519.carry(t)
      X25519.carry(t)
      j = 0
      while j < 2
        m[0] = t[0] - 0xffed
        i = 1
        while i < 15
          m[i] = t[i] - 0xffff - ((m[i - 1] >> 16) & 1)
          m[i - 1] &= 0xffff
          i += 1
        end
        m[15] = t[15] - 0x7fff - ((m[14] >> 16) & 1)
        b = (m[15] >> 16) & 1
        m[14] &= 0xffff
        X25519.sel(t, m, 1 - b)
        j += 1
      end
      out = "".b
      i = 0
      while i < 16
        out << (t[i] & 0xff) << ((t[i] >> 8) & 0xff)
        i += 1
      end
      out
    end

    #: (String) -> Array[Integer]
    def self.unpack(s)
      o = X25519.gf
      i = 0
      while i < 16
        o[i] = s.getbyte(2 * i).to_i + (s.getbyte(2 * i + 1).to_i << 8)
        i += 1
      end
      o[15] &= 0x7fff
      o
    end

    # The u-coordinate of scalar * point (both 32 bytes, little-endian).
    #: (String, String) -> String
    def self.scalarmult(scalar, point)
      raise ArgumentError, "X25519 needs 32-byte inputs" unless scalar.bytesize == 32 && point.bytesize == 32
      z = Array.new(32, 0)
      i = 0
      while i < 32
        z[i] = scalar.getbyte(i).to_i
        i += 1
      end
      z[31] = (z[31] & 127) | 64
      z[0] &= 248
      x = X25519.unpack(point)
      a = X25519.gf
      b = X25519.gf
      c = X25519.gf
      d = X25519.gf
      e = X25519.gf
      f = X25519.gf
      t = Array.new(31, 0)
      k121665 = X25519.gf
      k121665[0] = 0xDB41
      k121665[1] = 1
      i = 0
      while i < 16
        b[i] = x[i]
        i += 1
      end
      a[0] = 1
      d[0] = 1
      i = 254
      while i >= 0
        r = (z[i >> 3] >> (i & 7)) & 1
        X25519.sel(a, b, r)
        X25519.sel(c, d, r)
        X25519.add(e, a, c)
        X25519.sub(a, a, c)
        X25519.add(c, b, d)
        X25519.sub(b, b, d)
        X25519.mul(d, e, e, t)
        X25519.mul(f, a, a, t)
        X25519.mul(a, c, a, t)
        X25519.mul(c, b, e, t)
        X25519.add(e, a, c)
        X25519.sub(a, a, c)
        X25519.mul(b, a, a, t)
        X25519.sub(c, d, f)
        X25519.mul(a, c, k121665, t)
        X25519.add(a, a, d)
        X25519.mul(c, c, a, t)
        X25519.mul(a, d, f, t)
        X25519.mul(d, b, x, t)
        X25519.mul(b, e, e, t)
        X25519.sel(a, b, r)
        X25519.sel(c, d, r)
        i -= 1
      end
      X25519.invert(c, c, t)
      X25519.mul(a, a, c, t)
      out = X25519.pack(a)
      z.fill(0)
      out
    end

    BASE = ("\x09" + ("\x00" * 31)).b

    #: (String) -> String
    def self.public_key(priv)
      X25519.scalarmult(priv, BASE)
    end

    # The shared secret, or nil when it is all zeros (a low-order peer key,
    # which RFC 7748 6.1 says to refuse).
    #: (String, String) -> String?
    def self.shared(priv, peer)
      s = X25519.scalarmult(priv, peer)
      acc = 0
      i = 0
      while i < 32
        acc |= s.getbyte(i).to_i
        i += 1
      end
      acc == 0 ? nil : s
    end
  end
end
