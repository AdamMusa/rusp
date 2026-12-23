# Facet::MySQL::RSA -- RSA-OAEP encryption with a server's public key, for
# caching_sha2_password's full authentication over TCP without TLS (the
# one step of the MySQL handshake that needs public-key crypto). Pure Ruby:
# the PEM/DER key parsed by hand, OAEP with SHA-1 and MGF1 (RFC 8017, what
# MySQL's RSA_PKCS1_OAEP_PADDING means), and modular exponentiation over
# 28-bit limbs with Montgomery multiplication (Spinel's Integer is 64-bit:
# no Bignum needed). It encrypts a password once per connection, so it is
# written for clarity, not speed; a 2048-bit key takes well under a
# millisecond.
module Facet
  module MySQL
    module RSA
      BITS = 28
      MASK = (1 << 28) - 1

      # c = OAEP(plain)^e mod n, as k big-endian bytes.
      #: (String, String) -> String
      def self.encrypt_oaep_pem(pem, plain)
        b64 = pem.lines.reject { |l| l.start_with?("-----") }.join.delete("\n\r ")
        der = Base64.decode64(b64).b
        key = RSA.parse_spki(der)
        nn = RSA.strip(key[0])
        em = RSA.oaep(plain, nn.bytesize)
        RSA.modexp(em, RSA.strip(key[1]), nn)
      end

      # Leading zero bytes removed.
      #: (String) -> String
      def self.strip(s)
        i = 0
        i += 1 while i < s.bytesize - 1 && s.getbyte(i).to_i == 0
        s.byteslice(i, s.bytesize - i).to_s
      end

      # [modulus, exponent] (big-endian bytes) from a SubjectPublicKeyInfo
      # (BEGIN PUBLIC KEY) or an RSAPublicKey (BEGIN RSA PUBLIC KEY).
      #: (String) -> Array[String]
      def self.parse_spki(der)
        p = 0
        raise ConnectionNotEstablished, "MySQL: bad RSA public key" unless der.getbyte(p).to_i == 0x30
        p = RSA.after_header(der, p)
        if der.getbyte(p).to_i == 0x30
          # AlgorithmIdentifier, then BIT STRING holding RSAPublicKey
          inner = p
          p = RSA.skip_tlv(der, inner)
          raise ConnectionNotEstablished, "MySQL: bad RSA public key" unless der.getbyte(p).to_i == 0x03
          p = RSA.after_header(der, p) + 1 # unused-bits byte
          raise ConnectionNotEstablished, "MySQL: bad RSA public key" unless der.getbyte(p).to_i == 0x30
          p = RSA.after_header(der, p)
        end
        n = RSA.int_at(der, p)
        p = RSA.skip_tlv(der, p)
        e = RSA.int_at(der, p)
        [n, e]
      end

      # DER length at der[p + 1...]: [content length, header length].
      #: (String, Integer) -> Array[Integer]
      def self.len_at(der, p)
        l = der.getbyte(p + 1).to_i
        return [l, 2] if l < 0x80
        nb = l & 0x7f
        v = 0
        i = 0
        while i < nb
          v = (v << 8) | der.getbyte(p + 2 + i).to_i
          i += 1
        end
        [v, 2 + nb]
      end

      #: (String, Integer) -> Integer
      def self.after_header(der, p)
        p + RSA.len_at(der, p)[1]
      end

      #: (String, Integer) -> Integer
      def self.skip_tlv(der, p)
        l = RSA.len_at(der, p)
        p + l[1] + l[0]
      end

      #: (String, Integer) -> String
      def self.int_at(der, p)
        raise ConnectionNotEstablished, "MySQL: bad RSA public key" unless der.getbyte(p).to_i == 0x02
        l = RSA.len_at(der, p)
        der.byteslice(p + l[1], l[0]).to_s
      end

      # RFC 8017 EME-OAEP encoding with SHA-1 and an empty label.
      #: (String, Integer) -> String
      def self.oaep(m, k)
        h = 20
        raise ConnectionNotEstablished, "MySQL: password too long for the server's RSA key" if m.bytesize > k - 2 * h - 2
        lhash = Digest::SHA1.digest("")
        db = lhash.b + ("\0" * (k - m.bytesize - 2 * h - 2)).b + 1.chr.b + m.b
        seed = SecureRandom.random_bytes(h).b
        masked_db = Wire.xor(db, RSA.mgf1(seed, k - h - 1))
        masked_seed = Wire.xor(seed, RSA.mgf1(masked_db, h))
        0.chr.b + masked_seed + masked_db
      end

      #: (String, Integer) -> String
      def self.mgf1(seed, len)
        out = "".b
        c = 0
        while out.bytesize < len
          out << Digest::SHA1.digest(seed + Wire.be32(c)).b
          c += 1
        end
        out.byteslice(0, len).to_s
      end

      # ---- multi-precision arithmetic on 28-bit limbs (little-endian) ----

      # Big-endian bytes -> limbs (at least `size` of them).
      #: (String, Integer) -> Array[Integer]
      def self.limbs(s, size)
        out = [0]
        out.clear
        acc = 0
        bits = 0
        i = s.bytesize - 1
        while i >= 0
          acc |= s.getbyte(i).to_i << bits
          bits += 8
          if bits >= BITS
            out << (acc & MASK)
            acc >>= BITS
            bits -= BITS
          end
          i -= 1
        end
        out << acc if bits > 0
        out << 0 while out.size < size
        out
      end

      # Limbs -> k big-endian bytes.
      #: (Array[Integer], Integer) -> String
      def self.bytes(a, k)
        out = Array.new(k, 0)
        acc = 0
        bits = 0
        j = k - 1
        a.each do |x|
          acc |= x << bits
          bits += BITS
          while bits >= 8 && j >= 0
            out[j] = acc & 255
            acc >>= 8
            bits -= 8
            j -= 1
          end
        end
        while j >= 0 && bits > 0
          out[j] = acc & 255
          acc >>= 8
          bits -= 8
          j -= 1
        end
        s = "".b
        out.each { |x| s << x.chr }
        s
      end

      # a >= b (same size)
      #: (Array[Integer], Array[Integer]) -> bool
      def self.ge(a, b)
        i = a.size - 1
        while i >= 0
          return a[i] > b[i] if a[i] != b[i]
          i -= 1
        end
        true
      end

      # a -= b in place (a >= b)
      #: (Array[Integer], Array[Integer]) -> void
      def self.sub!(a, b)
        borrow = 0
        i = 0
        while i < a.size
          d = a[i] - (i < b.size ? b[i] : 0) - borrow
          if d < 0
            d += 1 << BITS
            borrow = 1
          else
            borrow = 0
          end
          a[i] = d
          i += 1
        end
        nil
      end

      # Montgomery product a*b*R^-1 mod n (CIOS); every array has s limbs.
      #: (Array[Integer], Array[Integer], Array[Integer], Integer) -> Array[Integer]
      def self.mont(a, b, n, ninv)
        s = n.size
        t = Array.new(s + 2, 0)
        i = 0
        while i < s
          bi = b[i]
          carry = 0
          j = 0
          while j < s
            x = t[j] + a[j] * bi + carry
            t[j] = x & MASK
            carry = x >> BITS
            j += 1
          end
          x = t[s] + carry
          t[s] = x & MASK
          t[s + 1] = x >> BITS
          m = (t[0] * ninv) & MASK
          x = t[0] + m * n[0]
          carry = x >> BITS
          j = 1
          while j < s
            x = t[j] + m * n[j] + carry
            t[j - 1] = x & MASK
            carry = x >> BITS
            j += 1
          end
          x = t[s] + carry
          t[s - 1] = x & MASK
          t[s] = t[s + 1] + (x >> BITS)
          t[s + 1] = 0
          i += 1
        end
        r = t.first(s)
        if t[s] != 0 || RSA.ge(r, n)
          RSA.sub!(r, n)
        end
        r
      end

      # m^e mod n, all big-endian bytes; the result is n's size.
      #: (String, String, String) -> String
      def self.modexp(mb, eb, nb)
        n = RSA.limbs(nb, 0)
        s = n.size
        m = RSA.limbs(mb, s)
        # -n^-1 mod 2^28 (Newton's iteration)
        n0 = n[0]
        inv = 1
        5.times do
          t = (n0 * inv) & MASK
          inv = (inv * ((2 - t) & MASK)) & MASK
        end
        ninv = (-inv) & MASK
        # R^2 mod n by doubling 1, 2 * s * BITS times
        r2 = Array.new(s, 0)
        r2[0] = 1
        (2 * s * BITS).times do
          carry = 0
          i = 0
          while i < s
            x = (r2[i] << 1) | carry
            r2[i] = x & MASK
            carry = x >> BITS
            i += 1
          end
          RSA.sub!(r2, n) if carry != 0 || RSA.ge(r2, n)
        end
        xm = RSA.mont(m, r2, n, ninv)
        one = Array.new(s, 0)
        one[0] = 1
        acc = RSA.mont(one, r2, n, ninv) # 1 in Montgomery form
        i = 0
        while i < eb.bytesize
          byte = eb.getbyte(i).to_i
          bit = 7
          while bit >= 0
            acc = RSA.mont(acc, acc, n, ninv)
            acc = RSA.mont(acc, xm, n, ninv) if ((byte >> bit) & 1) == 1
            bit -= 1
          end
          i += 1
        end
        res = RSA.mont(acc, one, n, ninv)
        RSA.bytes(res, nb.bytesize)
      end
    end
  end
end
