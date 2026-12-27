# Rusp::X509 -- what the TLS client needs to trust a server, in Ruby:
# DER parsing, X.509 certificates (RFC 5280), RSA (PKCS #1 v1.5 and PSS,
# RFC 8017) and ECDSA (P-256, P-384; FIPS 186-4) signature verification,
# the system's trust store, and chain and hostname verification
# (RFC 5280 6, RFC 6125).
#
#   store = Rusp::X509::TrustStore.system          # SSL_CERT_FILE, else the OS bundle
#   leaf = Rusp::X509::Certificate.new(der)
#   Rusp::X509.verify_chain([leaf, *intermediates], "example.com", store, Time.now.to_i)
#     # raises Rusp::X509::Error naming what failed
#
# What is checked: every signature up to a trust anchor of the store (by
# subject and key), each certificate's validity dates, CA basic
# constraints, key usage and path length on issuers, DNS and IP name
# constraints, the leaf's extended key usage (serverAuth) and its names
# against the host (subjectAltName only, as browsers do; a wildcard
# stands for exactly one leftmost label). An unknown critical extension
# fails the chain. SHA-1 signatures are refused. Names are compared as
# their DER bytes. Revocation (OCSP, CRLs) is not checked.
#
# Signature checks work on public values only, so they use Ruby's
# arbitrary-size Integers (Bignum: `pow` with a modulus, Jacobian
# coordinates for the curves). The one secret in the TLS handshake, the
# X25519 private key, never comes here.
require_relative "../crypto/base64"
require_relative "../crypto/digest"

module Rusp
  module X509
    class Error < StandardError; end

    BIG = 18_446_744_073_709_551_616 # 2**64: seeds Bignum accumulators

    # Big-endian bytes as an Integer (any size).
    #: (String) -> untyped
    def self.int_of(s)
      v = BIG - BIG
      i = 0
      n = s.bytesize
      while i < n
        v = (v << 8) | s.getbyte(i).to_i
        i += 1
      end
      v
    end

    # An Integer as exactly `len` big-endian bytes (nil if it does not fit).
    #: (untyped, Integer) -> String?
    def self.bytes_of(v, len)
      out = Array.new(len, 0)
      i = len - 1
      while i >= 0
        out[i] = (v & 255).to_i
        v = v >> 8
        i -= 1
      end
      return nil unless v == 0
      out.pack("C*").b
    end

    #: (String) -> String
    def self.hex(s)
      s.unpack1("H*").to_s
    end

    # Constant-time equality of two byte strings.
    #: (String, String) -> bool
    def self.same?(a, b)
      return false unless a.bytesize == b.bytesize
      r = 0
      i = 0
      while i < a.bytesize
        r |= a.getbyte(i).to_i ^ b.getbyte(i).to_i
        i += 1
      end
      r == 0
    end

    # ---- DER ------------------------------------------------------------------

    # One DER element of `buf`: its tag, and where its header and content are.
    class Der
      attr_reader :tag #: Integer
      attr_reader :start #: Integer
      attr_reader :off #: Integer
      attr_reader :len #: Integer

      # @rbs @buf: String

      #: (String, Integer, Integer, Integer, Integer) -> void
      def initialize(buf, tag, start, off, len)
        @buf = buf
        @tag = tag
        @start = start
        @off = off
        @len = len
      end

      #: () -> Integer
      def stop
        @off + @len
      end

      #: () -> String
      def buf
        @buf
      end

      # The content bytes.
      #: () -> String
      def value
        @buf.byteslice(@off, @len).to_s
      end

      # Header and content: the element as it was encoded.
      #: () -> String
      def raw
        @buf.byteslice(@start, @off + @len - @start).to_s
      end

      # The elements inside a constructed one.
      #: () -> Array[Rusp::X509::Der]
      def children
        out = [self]
        out.clear
        pos = @off
        e = @off + @len
        while pos < e
          d = X509.der_at(@buf, pos, e)
          out << d
          pos = d.stop
        end
        out
      end

      # The i-th child (raises if there is none).
      #: (Integer) -> Rusp::X509::Der
      def [](i)
        c = children
        raise Error, "malformed certificate (element #{i} missing)" if i >= c.size
        c[i]
      end

      # INTEGER content as an Integer.
      #: () -> untyped
      def int
        raise Error, "expected an INTEGER" unless @tag == 2
        X509.int_of(value)
      end

      # BIT STRING content without its unused-bits byte.
      #: () -> String
      def bits
        raise Error, "expected a BIT STRING" unless @tag == 3 && @len >= 1
        @buf.byteslice(@off + 1, @len - 1).to_s
      end

      # An element parsed from this one's content (OCTET STRING / BIT STRING wrappers).
      #: (Integer) -> Rusp::X509::Der
      def inner(skip)
        X509.der_at(@buf, @off + skip, @off + @len)
      end
    end

    # The element at pos (not past limit).
    #: (String, Integer, Integer) -> Rusp::X509::Der
    def self.der_at(buf, pos, limit)
      raise Error, "malformed DER (truncated)" if pos + 2 > limit
      tag = buf.getbyte(pos).to_i
      raise Error, "malformed DER (high tag number)" if (tag & 0x1f) == 0x1f
      l = buf.getbyte(pos + 1).to_i
      off = pos + 2
      if l >= 0x80
        nb = l & 0x7f
        raise Error, "malformed DER (length)" if nb == 0 || nb > 4 || off + nb > limit
        l = 0
        k = 0
        while k < 4
          break if k >= nb
          l = (l << 8) | buf.getbyte(off + k).to_i
          k += 1
        end
        off += nb
      end
      raise Error, "malformed DER (length past the end)" if off + l > limit
      Der.new(buf, tag, pos, off, l)
    end

    #: (String) -> Rusp::X509::Der
    def self.der(buf)
      d = X509.der_at(buf, 0, buf.bytesize)
      raise Error, "malformed DER (trailing bytes)" unless d.stop == buf.bytesize
      d
    end

    # ---- object identifiers (content bytes, in hex) ---------------------------------------

    OID_RSA = "2a864886f70d010101"
    OID_RSA_SHA256 = "2a864886f70d01010b"
    OID_RSA_SHA384 = "2a864886f70d01010c"
    OID_RSA_SHA512 = "2a864886f70d01010d"
    OID_RSA_PSS = "2a864886f70d01010a"
    OID_MGF1 = "2a864886f70d010108"
    OID_EC = "2a8648ce3d0201"
    OID_P256 = "2a8648ce3d030107"
    OID_P384 = "2b81040022"
    OID_ECDSA_SHA256 = "2a8648ce3d040302"
    OID_ECDSA_SHA384 = "2a8648ce3d040303"
    OID_ECDSA_SHA512 = "2a8648ce3d040304"
    OID_SHA256 = "608648016503040201"
    OID_SHA384 = "608648016503040202"
    OID_SHA512 = "608648016503040203"
    OID_CN = "550403"
    OID_SAN = "551d11"
    OID_BASIC = "551d13"
    OID_KEY_USAGE = "551d0f"
    OID_EKU = "551d25"
    OID_NAME_CONSTRAINTS = "551d1e"
    OID_POLICIES = "551d20"
    OID_POLICY_CONSTRAINTS = "551d24"
    OID_INHIBIT_ANY = "551d36"
    OID_SERVER_AUTH = "2b06010505070301"
    OID_ANY_EKU = "551d2500"

    # Hash algorithms, as Rusp::Digest numbers them.
    SHA256 = 2
    SHA384 = 3
    SHA512 = 4

    # Signature schemes.
    RSA_PKCS1 = 1
    RSA_PSS = 2
    ECDSA = 3

    #: (Integer) -> Integer
    def self.hash_len(alg)
      alg == SHA256 ? 32 : (alg == SHA384 ? 48 : 64)
    end

    #: (Integer, String) -> String
    def self.digest(alg, data)
      Digest.raw(alg, data, X509.hash_len(alg))
    end

    # ---- curves and keys --------------------------------------------------------------

    class Curve
      attr_reader :name #: String
      attr_reader :size #: Integer
      attr_reader :p, :a, :b, :gx, :gy, :n

      #: (String, Integer, String, String, String, String, String) -> void
      def initialize(name, size, p, b, gx, gy, n)
        @name = name
        @size = size
        @p = X509.int_of([p].pack("H*"))
        @a = @p - 3
        @b = X509.int_of([b].pack("H*"))
        @gx = X509.int_of([gx].pack("H*"))
        @gy = X509.int_of([gy].pack("H*"))
        @n = X509.int_of([n].pack("H*"))
      end
    end

    P256 = Curve.new("P-256", 32,
                     "ffffffff00000001000000000000000000000000ffffffffffffffffffffffff",
                     "5ac635d8aa3a93e7b3ebbd55769886bc651d06b0cc53b0f63bce3c3e27d2604b",
                     "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296",
                     "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5",
                     "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
    P384 = Curve.new("P-384", 48,
                     "fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffeffffffff0000000000000000ffffffff",
                     "b3312fa7e23ee7e4988e056be3f82d19181d9c6efe8141120314088f5013875ac656398d8a2ed19d2a85c8edd3ec2aef",
                     "aa87ca22be8b05378eb1c71ef320ad746e1d3b628ba79b9859f741e082542a385502f25dbf55296c3a545e3872760ab7",
                     "3617de4a96262c6f5d9e98bf9292dc29f8f41dbd289a147ce9da3113b5f0b8c00a60b1ce1d7e819d7a431d7c90ea0e5f",
                     "ffffffffffffffffffffffffffffffffffffffffffffffffc7634d81f4372ddf581a0db248b0a77aecec196accc52973")

    # A subject public key: RSA (n, e) or EC (curve, point).
    class PublicKey
      attr_reader :kind #: Integer
      attr_reader :bits #: Integer
      attr_reader :n, :e, :x, :y
      # @rbs @curve: Rusp::X509::Curve?

      #: (Integer, Integer, untyped, untyped, Rusp::X509::Curve?, untyped, untyped) -> void
      def initialize(kind, bits, n, e, curve, x, y)
        @kind = kind
        @bits = bits
        @n = n
        @e = e
        @curve = curve
        @x = x
        @y = y
      end

      #: () -> Rusp::X509::Curve
      def curve
        c = @curve
        raise Error, "not an EC key" if c.nil?
        c
      end

      #: () -> bool
      def rsa?
        @kind == 1
      end
    end

    # SubjectPublicKeyInfo -> PublicKey.
    #: (Rusp::X509::Der) -> Rusp::X509::PublicKey
    def self.public_key(spki)
      alg = spki[0]
      oid = X509.hex(alg[0].value)
      key = spki[1].bits
      zero = BIG - BIG
      if oid == OID_RSA
        rk = X509.der(key)
        n = rk[0].int
        e = rk[1].int
        bits = n.bit_length.to_i
        raise Error, "RSA key of #{bits} bits is too small" if bits < 2048
        raise Error, "RSA key of #{bits} bits is too large" if bits > 8192
        # e = 3 .. 2**32 + 1, odd: a huge public exponent is a CPU attack
        raise Error, "RSA public exponent out of range" if e < 3 || e.bit_length > 33 || e.even?
        return PublicKey.new(1, bits, n, e, nil, zero, zero)
      elsif oid == OID_EC
        params = alg.children
        raise Error, "EC key without a named curve" if params.size < 2 || params[1].tag != 6
        cv = X509.hex(params[1].value)
        curve = if cv == OID_P256 then P256
                elsif cv == OID_P384 then P384
                else raise Error, "unsupported elliptic curve"
                end
        sz = curve.size
        raise Error, "EC point not in uncompressed form" unless key.bytesize == 1 + 2 * sz && key.getbyte(0) == 4
        x = X509.int_of(key.byteslice(1, sz).to_s)
        y = X509.int_of(key.byteslice(1 + sz, sz).to_s)
        p = curve.p
        raise Error, "EC point out of range" unless x < p && y < p
        raise Error, "EC point not on the curve" unless (y * y - (x * x * x + curve.a * x + curve.b)) % p == 0
        return PublicKey.new(2, sz * 8, zero, zero, curve, x, y)
      end
      raise Error, "unsupported public key algorithm"
    end

    # ---- signature verification ---------------------------------------------------------------

    DIGEST_INFO = {
      2 => ["3031300d060960864801650304020105000420"].pack("H*").b,
      3 => ["3041300d060960864801650304020205000430"].pack("H*").b,
      4 => ["3051300d060960864801650304020305000440"].pack("H*").b
    }

    # Does `sig` sign `msg` under `key`? scheme: RSA_PKCS1, RSA_PSS or
    # ECDSA; hash: SHA256/SHA384/SHA512; salt: the PSS salt length (-1:
    # the hash length, as TLS 1.3 requires).
    #: (Rusp::X509::PublicKey, Integer, Integer, String, String, ?Integer) -> bool
    def self.verify(key, scheme, hash, msg, sig, salt = -1)
      h = X509.digest(hash, msg)
      if scheme == ECDSA
        return false if key.rsa?
        X509.ecdsa_verify(key, h, sig)
      else
        return false unless key.rsa?
        k = (key.bits + 7) / 8
        return false unless sig.bytesize == k
        s = X509.int_of(sig)
        n = key.n
        return false unless s < n
        m = s.pow(key.e, n)
        if scheme == RSA_PKCS1
          em = X509.bytes_of(m, k)
          return false if em.nil?
          di = DIGEST_INFO[hash]
          return false if di.nil?
          t = di + h
          return false if k < t.bytesize + 11
          want = ("\x00\x01".b + ("\xff" * (k - t.bytesize - 3)).b + "\x00".b + t).b
          X509.same?(em, want)
        else
          X509.pss_verify(m, key.bits, hash, h, salt < 0 ? X509.hash_len(hash) : salt)
        end
      end
    end

    # MGF1 (RFC 8017 B.2.1).
    #: (Integer, String, Integer) -> String
    def self.mgf1(hash, seed, len)
      out = "".b
      c = 0
      while out.bytesize < len
        out << X509.digest(hash, seed + [c].pack("N").b)
        c += 1
      end
      out.byteslice(0, len).to_s
    end

    # EMSA-PSS-VERIFY (RFC 8017 9.1.2), m = s^e mod n.
    #: (untyped, Integer, Integer, String, Integer) -> bool
    def self.pss_verify(m, mod_bits, hash, mhash, slen)
      hlen = X509.hash_len(hash)
      em_bits = mod_bits - 1
      em_len = (em_bits + 7) / 8
      em = X509.bytes_of(m, em_len)
      return false if em.nil?
      return false if em_len < hlen + slen + 2
      return false unless em.getbyte(em_len - 1) == 0xbc
      db_len = em_len - hlen - 1
      masked = em.byteslice(0, db_len).to_s
      hh = em.byteslice(db_len, hlen).to_s
      top = 8 * em_len - em_bits # leftmost bits that must be zero
      mask_top = top > 0 ? (0xff << (8 - top)) & 0xff : 0
      return false unless (masked.getbyte(0).to_i & mask_top) == 0
      dbmask = X509.mgf1(hash, hh, db_len)
      db = Array.new(db_len, 0)
      i = 0
      while i < db_len
        db[i] = masked.getbyte(i).to_i ^ dbmask.getbyte(i).to_i
        i += 1
      end
      db[0] &= (0xff >> top)
      ps = em_len - hlen - slen - 2
      i = 0
      while i < ps
        return false unless db[i] == 0
        i += 1
      end
      return false unless db[ps] == 1
      salt = db[(db_len - slen), slen].to_a.pack("C*").b
      hp = X509.digest(hash, ("\x00" * 8).b + mhash + salt)
      X509.same?(hp, hh)
    end

    # ECDSA verification (FIPS 186-4 6.4.2); sig is DER (r, s).
    #: (Rusp::X509::PublicKey, String, String) -> bool
    def self.ecdsa_verify(key, h, sig)
      c = key.curve
      begin
        d = X509.der(sig)
        r = d[0].int
        s = d[1].int
      rescue Error
        return false
      end
      n = c.n
      return false unless r > 0 && r < n && s > 0 && s < n
      e = X509.int_of(h)
      nbits = n.bit_length.to_i
      e = e >> (h.bytesize * 8 - nbits) if h.bytesize * 8 > nbits
      w = s.pow(n - 2, n)
      u1 = e * w % n
      u2 = r * w % n
      pt = X509.ec_add(c, X509.ec_mul(c, u1, c.gx, c.gy), X509.ec_mul(c, u2, key.x, key.y))
      z = pt[2]
      return false if z == 0
      p = c.p
      zi = z.pow(p - 2, p)
      x = pt[0] * zi * zi % p
      x % n == r
    end

    # Point doubling in Jacobian coordinates (a = -3).
    #: (Rusp::X509::Curve, Array[untyped]) -> Array[untyped]
    def self.ec_double(c, q)
      p = c.p
      x = q[0]
      y = q[1]
      z = q[2]
      return q if z == 0 || y == 0
      y2 = y * y % p
      s = 4 * x * y2 % p
      z2 = z * z % p
      m = 3 * (x - z2) * (x + z2) % p
      x3 = (m * m - 2 * s) % p
      y3 = (m * (s - x3) - 8 * y2 * y2) % p
      z3 = 2 * y * z % p
      [x3, y3, z3]
    end

    #: (Rusp::X509::Curve, Array[untyped], Array[untyped]) -> Array[untyped]
    def self.ec_add(c, a, b)
      return b if a[2] == 0
      return a if b[2] == 0
      p = c.p
      z1z1 = a[2] * a[2] % p
      z2z2 = b[2] * b[2] % p
      u1 = a[0] * z2z2 % p
      u2 = b[0] * z1z1 % p
      s1 = a[1] * b[2] * z2z2 % p
      s2 = b[1] * a[2] * z1z1 % p
      h = (u2 - u1) % p
      r = (s2 - s1) % p
      if h == 0
        return X509.ec_double(c, a) if r == 0
        zero = BIG - BIG
        return [zero, zero + 1, zero]
      end
      hh = h * h % p
      hhh = h * hh % p
      v = u1 * hh % p
      x3 = (r * r - hhh - 2 * v) % p
      y3 = (r * (v - x3) - s1 * hhh) % p
      z3 = h * a[2] * b[2] % p
      [x3, y3, z3]
    end

    # k * (x, y), Jacobian result.
    #: (Rusp::X509::Curve, untyped, untyped, untyped) -> Array[untyped]
    def self.ec_mul(c, k, x, y)
      zero = BIG - BIG
      acc = [zero, zero + 1, zero]
      pt = [x, y, zero + 1]
      i = k.bit_length.to_i - 1
      while i >= 0
        acc = X509.ec_double(c, acc)
        acc = X509.ec_add(c, acc, pt) if ((k >> i) & 1) == 1
        i -= 1
      end
      acc
    end

    # An AlgorithmIdentifier of a signature -> [scheme, hash, salt length].
    #: (Rusp::X509::Der) -> Array[Integer]
    def self.sig_alg(alg)
      oid = X509.hex(alg[0].value)
      return [RSA_PKCS1, SHA256, 0] if oid == OID_RSA_SHA256
      return [RSA_PKCS1, SHA384, 0] if oid == OID_RSA_SHA384
      return [RSA_PKCS1, SHA512, 0] if oid == OID_RSA_SHA512
      return [ECDSA, SHA256, 0] if oid == OID_ECDSA_SHA256
      return [ECDSA, SHA384, 0] if oid == OID_ECDSA_SHA384
      return [ECDSA, SHA512, 0] if oid == OID_ECDSA_SHA512
      if oid == OID_RSA_PSS
        # RSASSA-PSS-params: [0] hash, [1] MGF1(hash), [2] salt length
        kids = alg.children
        raise Error, "RSA-PSS without parameters" if kids.size < 2
        hash = 0
        salt = 20
        mgf_hash = 0
        kids[1].children.each do |f|
          if f.tag == 0xa0
            hash = X509.hash_of(X509.hex(f.inner(0)[0].value))
          elsif f.tag == 0xa1
            m = f.inner(0)
            raise Error, "RSA-PSS with a mask function other than MGF1" unless X509.hex(m[0].value) == OID_MGF1
            mgf_hash = X509.hash_of(X509.hex(m[1][0].value))
          elsif f.tag == 0xa2
            salt = f.inner(0).int.to_i
          end
        end
        raise Error, "RSA-PSS with SHA-1 is not accepted" if hash == 0
        raise Error, "RSA-PSS with a different MGF1 hash" unless mgf_hash == hash
        return [RSA_PSS, hash, salt]
      end
      raise Error, "unsupported signature algorithm (#{oid})"
    end

    #: (String) -> Integer
    def self.hash_of(oid)
      return SHA256 if oid == OID_SHA256
      return SHA384 if oid == OID_SHA384
      return SHA512 if oid == OID_SHA512
      0
    end

    # ---- certificates ----------------------------------------------------------------------

    # Seconds since the epoch of a UTCTime / GeneralizedTime ("...Z").
    #: (Rusp::X509::Der) -> Integer
    def self.time_of(d)
      s = d.value
      raise Error, "malformed certificate time" unless s.end_with?("Z") && s.match?(/\A\d+Z\z/)
      if d.tag == 23 && s.bytesize == 13
        yy = s[0, 2].to_s.to_i
        y = yy < 50 ? 2000 + yy : 1900 + yy
        rest = s[2, 10].to_s
      elsif d.tag == 24 && s.bytesize == 15
        y = s[0, 4].to_s.to_i
        rest = s[4, 10].to_s
      else
        raise Error, "malformed certificate time"
      end
      mo = rest[0, 2].to_s.to_i
      dd = rest[2, 2].to_s.to_i
      hh = rest[4, 2].to_s.to_i
      mi = rest[6, 2].to_s.to_i
      ss = rest[8, 2].to_s.to_i
      # days from civil (Howard Hinnant's algorithm)
      yr = mo <= 2 ? y - 1 : y
      era = (yr >= 0 ? yr : yr - 399) / 400
      yoe = yr - era * 400
      doy = (153 * (mo + (mo > 2 ? -3 : 9)) + 2) / 5 + dd - 1
      doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
      days = era * 146_097 + doe - 719_468
      days * 86_400 + hh * 3600 + mi * 60 + ss
    end

    class Certificate
      attr_reader :der #: String
      attr_reader :tbs #: String
      attr_reader :issuer #: String
      attr_reader :subject #: String
      attr_reader :not_before #: Integer
      attr_reader :not_after #: Integer
      attr_reader :public_key #: Rusp::X509::PublicKey
      attr_reader :sig_scheme #: Integer
      attr_reader :sig_hash #: Integer
      attr_reader :sig_salt #: Integer
      attr_reader :signature #: String
      attr_reader :ca #: bool
      attr_reader :has_basic #: bool
      attr_reader :path_len #: Integer
      attr_reader :key_usage #: Integer
      attr_reader :eku #: Array[String]
      attr_reader :dns_names #: Array[String]
      attr_reader :ip_names #: Array[String]
      attr_reader :nc_permitted #: Array[Array[String]]
      attr_reader :nc_excluded #: Array[Array[String]]
      attr_reader :common_name #: String

      #: (String) -> void
      def initialize(der)
        @der = der.b
        root = X509.der(@der)
        tbs = root[0]
        @tbs = tbs.raw
        outer_alg = root[1]
        @signature = root[2].bits
        f = tbs.children
        raise Error, "malformed certificate (empty TBSCertificate)" if f.empty?
        i = 0
        i += 1 if f[0].tag == 0xa0 # version
        raise Error, "malformed certificate (too few TBSCertificate fields)" if f.size < i + 6
        inner_alg = f[i + 1]
        raise Error, "certificate signature algorithms disagree" unless inner_alg.raw == outer_alg.raw
        # (an algorithm Rusp does not verify, such as a root's own SHA-1
        # self-signature, only matters if a signature by it must be checked)
        sa = begin
          X509.sig_alg(outer_alg)
        rescue Error
          [0, 0, 0]
        end
        @sig_scheme = sa[0]
        @sig_hash = sa[1]
        @sig_salt = sa[2]
        @issuer = f[i + 2].raw
        validity = f[i + 3]
        @not_before = X509.time_of(validity[0])
        @not_after = X509.time_of(validity[1])
        subj = f[i + 4]
        @subject = subj.raw
        @common_name = X509.common_name(subj)
        @public_key = X509.public_key(f[i + 5])
        @ca = false
        @has_basic = false
        @path_len = -1
        @key_usage = -1
        @eku = [""]
        @eku.clear
        @dns_names = [""]
        @dns_names.clear
        @ip_names = [""]
        @ip_names.clear
        @nc_permitted = [[""]]
        @nc_permitted.clear
        @nc_excluded = [[""]]
        @nc_excluded.clear
        k = i + 6
        while k < f.size
          parse_extensions(f[k][0]) if f[k].tag == 0xa3
          k += 1
        end
      end

      #: (Rusp::X509::Der) -> void
      def parse_extensions(seq)
        seq.children.each do |ext|
          parts = ext.children
          raise Error, "malformed extension" if parts.size < 2
          oid = X509.hex(parts[0].value)
          critical = parts.size > 2 && parts[1].tag == 1 && parts[1].value.getbyte(0).to_i != 0
          val = parts[parts.size - 1]
          raise Error, "malformed extension" unless val.tag == 4
          v = val.inner(0)
          if oid == OID_BASIC
            @has_basic = true
            v.children.each do |x|
              if x.tag == 1
                @ca = x.value.getbyte(0).to_i != 0
              elsif x.tag == 2
                @path_len = x.int.to_i
              end
            end
          elsif oid == OID_KEY_USAGE
            b = v.value
            @key_usage = b.bytesize >= 2 ? b.getbyte(1).to_i : 0
            @key_usage |= 0x100 if b.bytesize >= 3 && (b.getbyte(2).to_i & 0x80) != 0
          elsif oid == OID_EKU
            v.children.each { |x| @eku << X509.hex(x.value) }
          elsif oid == OID_SAN
            v.children.each do |g|
              if g.tag == 0x82 # dNSName
                @dns_names << g.value.downcase
              elsif g.tag == 0x87 # iPAddress
                @ip_names << g.value.b
              end
            end
          elsif oid == OID_NAME_CONSTRAINTS
            v.children.each do |sub|
              list = sub.tag == 0xa0 ? @nc_permitted : (sub.tag == 0xa1 ? @nc_excluded : nil)
              next if list.nil?
              sub.children.each do |gs|
                base = gs[0]
                if base.tag == 0x82
                  list << ["dns", base.value.downcase]
                elsif base.tag == 0x87
                  list << ["ip", base.value.b]
                else
                  list << ["other", ""]
                end
              end
            end
          elsif critical && oid != OID_POLICIES && oid != OID_POLICY_CONSTRAINTS && oid != OID_INHIBIT_ANY
            raise Error, "unsupported critical extension #{oid}"
          end
        end
        nil
      end

      # Is this certificate signed by `issuer`'s key?
      #: (Rusp::X509::Certificate) -> bool
      def signed_by?(issuer)
        return false if @sig_scheme == 0
        # A budget of signature checks per chain: a hostile server's pool of
        # certificates that all name each other would otherwise make the
        # path search try every ordering (about a million RSA checks).
        $rusp_x509_checks -= 1
        raise Error, "certificate chain too complex (more than #{X509::MAX_SIG_CHECKS} signature checks)" if $rusp_x509_checks < 0
        X509.verify(issuer.public_key, @sig_scheme, @sig_hash, @tbs, @signature, @sig_salt)
      end

      #: (Integer) -> bool
      def valid_at?(now)
        now >= @not_before && now <= @not_after
      end
    end

    #: (Rusp::X509::Der) -> String
    def self.common_name(name)
      cn = ""
      name.children.each do |rdn|
        rdn.children.each do |atv|
          kids = atv.children
          cn = kids[1].value.dup.force_encoding(Encoding::UTF_8) if kids.size >= 2 && X509.hex(kids[0].value) == OID_CN
        end
      end
      cn
    end

    # ---- PEM and the trust store ------------------------------------------------------------

    # The DER of every CERTIFICATE block in a PEM text.
    #: (String) -> Array[String]
    def self.pem_certs(text)
      out = [""]
      out.clear
      pos = 0
      begin_mark = "-----BEGIN CERTIFICATE-----"
      end_mark = "-----END CERTIFICATE-----"
      while true
        a = text.index(begin_mark, pos)
        break if a.nil?
        b = text.index(end_mark, a)
        break if b.nil?
        body = text[(a + begin_mark.length)...b].to_s
        out << Base64.decode64(body)
        pos = b + end_mark.length
      end
      out
    end

    BUNDLES = ["/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt",
               "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem", "/etc/ssl/ca-bundle.pem",
               "/usr/local/etc/openssl/cert.pem", "/opt/homebrew/etc/openssl@3/cert.pem"]

    class TrustStore
      # @rbs @by_subject: Hash[String, Array[Rusp::X509::Certificate]]
      # @rbs @ders: Hash[String, bool]

      attr_reader :count #: Integer

      #: () -> void
      def initialize
        @by_subject = {}
        @ders = {}
        @count = 0
      end

      # Adds every certificate of a PEM text (ones Rusp cannot parse, such
      # as roots with keys of an unsupported kind, are skipped).
      #: (String) -> Integer
      def add_pem(text)
        added = 0
        X509.pem_certs(text).each do |der|
          begin
            add(Certificate.new(der))
            added += 1
          rescue Error
            nil
          end
        end
        added
      end

      #: (Rusp::X509::Certificate) -> void
      def add(cert)
        list = @by_subject[cert.subject]
        if list.nil?
          list = [cert]
          @by_subject[cert.subject] = list
        else
          list << cert
        end
        @ders[cert.der] = true
        @count += 1
        nil
      end

      #: (String) -> Array[Rusp::X509::Certificate]
      def issuers_named(name)
        @by_subject[name] || TrustStore.no_certificates
      end

      #: () -> Array[Rusp::X509::Certificate]
      def self.no_certificates
        []
      end

      #: (Rusp::X509::Certificate) -> bool
      def include?(cert)
        @ders.key?(cert.der)
      end

      # SSL_CERT_FILE if set, else the first bundle of the OS that exists.
      #: () -> Rusp::X509::TrustStore
      def self.system
        s = TrustStore.new
        env = ENV["SSL_CERT_FILE"].to_s
        paths = env.empty? ? BUNDLES : [env]
        paths.each do |p|
          next unless File.file?(p)
          s.add_pem(File.read(p).force_encoding(Encoding::BINARY))
          break if s.count > 0
        end
        raise Error, "no trusted root certificates found (set SSL_CERT_FILE)" if s.count == 0
        s
      end
    end

    # ---- names -------------------------------------------------------------------------------

    # The 4 or 16 bytes of an IP literal, or nil when host is a DNS name.
    #: (String) -> String?
    def self.ip_bytes(host)
      if host.match?(/\A\d{1,3}(\.\d{1,3}){3}\z/)
        parts = host.split(".").map(&:to_i)
        return nil if parts.any? { |x| x > 255 }
        return parts.pack("C*").b
      end
      return nil unless host.include?(":") && host.match?(/\A[0-9a-fA-F:.]+\z/)
      halves = host.split("::", -1)
      return nil if halves.size > 2
      head = halves[0].to_s.empty? ? [""].clear : halves[0].to_s.split(":")
      tail = halves.size == 2 ? (halves[1].to_s.empty? ? [""].clear : halves[1].to_s.split(":")) : [""].clear
      groups = head + tail
      return nil if groups.size > 8 || (halves.size == 1 && groups.size != 8)
      fill = 8 - groups.size
      words = head.map { |g| g.to_i(16) }
      fill.times { words << 0 } if halves.size == 2
      tail.each { |g| words << g.to_i(16) }
      return nil unless words.size == 8 && groups.all? { |g| g.match?(/\A[0-9a-fA-F]{1,4}\z/) }
      words.pack("n*").b
    end

    # Does a certificate name (dNSName) cover host? (RFC 6125 6.4)
    #: (String, String) -> bool
    def self.name_matches?(pattern, host)
      p = pattern.downcase.chomp(".")
      h = host.downcase.chomp(".")
      return false if p.empty? || h.empty?
      return p == h unless p.start_with?("*.")
      rest = p[1..].to_s # ".example.com"
      return false unless rest.count(".") >= 2 # no "*.com"
      return false unless h.end_with?(rest)
      label = h[0, h.length - rest.length].to_s
      !label.empty? && !label.include?(".")
    end

    # Is a DNS name within a name-constraint base? ("example.com" covers
    # itself and its subdomains; ".example.com" only subdomains)
    #: (String, String) -> bool
    def self.dns_within?(name, base)
      b = base.downcase
      return true if b.empty?
      n = name.downcase
      return n.end_with?(b) if b.start_with?(".")
      n == b || n.end_with?("." + b)
    end

    #: (String, String) -> bool
    def self.ip_within?(ip, base)
      return false unless base.bytesize == 2 * ip.bytesize
      k = ip.bytesize
      i = 0
      while i < k
        m = base.getbyte(k + i).to_i
        return false unless (ip.getbyte(i).to_i & m) == (base.getbyte(i).to_i & m)
        i += 1
      end
      true
    end

    # The leaf's names against an issuer's name constraints.
    #: (Rusp::X509::Certificate, Rusp::X509::Certificate) -> void
    def self.check_constraints(issuer, leaf)
      return nil if issuer.nc_permitted.empty? && issuer.nc_excluded.empty?
      leaf.dns_names.each do |n|
        issuer.nc_excluded.each do |c|
          raise Error, "#{n} is excluded by a name constraint" if c[0] == "dns" && X509.dns_within?(n, c[1].to_s)
        end
        dns_bases = issuer.nc_permitted.select { |c| c[0] == "dns" }
        next if dns_bases.empty?
        raise Error, "#{n} is outside the permitted names" unless dns_bases.any? { |c| X509.dns_within?(n, c[1].to_s) }
      end
      leaf.ip_names.each do |ip|
        issuer.nc_excluded.each do |c|
          raise Error, "an IP address is excluded by a name constraint" if c[0] == "ip" && X509.ip_within?(ip, c[1].to_s)
        end
        ip_bases = issuer.nc_permitted.select { |c| c[0] == "ip" }
        next if ip_bases.empty?
        raise Error, "an IP address is outside the permitted names" unless ip_bases.any? { |c| X509.ip_within?(ip, c[1].to_s) }
      end
      nil
    end

    # Does the leaf name host?
    #: (Rusp::X509::Certificate, String) -> bool
    def self.host_matches?(cert, host)
      ip = X509.ip_bytes(host)
      return cert.ip_names.any? { |x| x == ip } unless ip.nil?
      cert.dns_names.any? { |n| X509.name_matches?(n, host) }
    end

    # ---- chains -------------------------------------------------------------------------------

    MAX_SIG_CHECKS = 100
    $rusp_x509_checks = MAX_SIG_CHECKS

    # Verifies that certs[0] (the server's) chains to a root of `store`
    # through the others, is valid at `now` and names `host`. Raises
    # Error naming the first problem.
    # (check_host false: the chain only, for a database's sslmode=verify-ca.)
    #: (Array[Rusp::X509::Certificate], String, Rusp::X509::TrustStore, Integer, ?bool) -> void
    def self.verify_chain(certs, host, store, now, check_host = true)
      raise Error, "the server sent no certificate" if certs.empty?
      leaf = certs[0]
      raise Error, "certificate expired or not yet valid (#{leaf.common_name})" unless leaf.valid_at?(now)
      if check_host && !X509.host_matches?(leaf, host)
        names = (leaf.dns_names + [leaf.common_name]).reject(&:empty?).uniq.first(4).join(", ")
        raise Error, "certificate is for #{names}, not #{host}"
      end
      unless leaf.eku.empty? || leaf.eku.include?(OID_SERVER_AUTH) || leaf.eku.include?(OID_ANY_EKU)
        raise Error, "certificate is not for TLS servers (extended key usage)"
      end
      raise Error, "certificate key usage does not allow signing" if leaf.key_usage >= 0 && (leaf.key_usage & 0x80) == 0
      return nil if store.include?(leaf) # the server's own certificate is trusted directly
      rest = certs[1, certs.size - 1].to_a
      raise Error, "the server sent #{certs.size} certificates (at most 10)" if certs.size > 10
      $rusp_x509_checks = MAX_SIG_CHECKS
      why = X509.extend_path(leaf, leaf, rest, store, now, 0)
      raise Error, why unless why.empty?
      nil
    end

    # Depth-first search for a path from `cert` up to a trust anchor; ""
    # when one is found, else why not.
    #: (Rusp::X509::Certificate, Rusp::X509::Certificate, Array[Rusp::X509::Certificate], Rusp::X509::TrustStore, Integer, Integer) -> String
    def self.extend_path(cert, leaf, pool, store, now, cas)
      return "certificate chain too long" if cas > 8
      why = "unable to get local issuer certificate for #{cert.common_name}"
      store.issuers_named(cert.issuer).each do |root|
        next unless X509.issuer_ok?(root, cas)
        next unless cert.signed_by?(root)
        return "root certificate expired (#{root.common_name})" unless root.valid_at?(now)
        begin
          X509.check_constraints(root, leaf)
        rescue Error => e
          return e.message
        end
        return ""
      end
      pool.each_with_index do |ca, i|
        next unless ca.subject == cert.issuer
        unless X509.issuer_ok?(ca, cas) && ca.has_basic
          why = "#{ca.common_name} is not a CA"
          next
        end
        next unless cert.signed_by?(ca)
        unless ca.valid_at?(now)
          why = "intermediate certificate expired (#{ca.common_name})"
          next
        end
        begin
          X509.check_constraints(ca, leaf)
        rescue Error => e
          why = e.message
          next
        end
        rest = pool.dup
        rest.delete_at(i)
        r = X509.extend_path(ca, leaf, rest, store, now, cas + 1)
        return "" if r.empty?
        why = r
      end
      why
    end

    # May `ca` issue certificates, with `below` CA certificates under it?
    #: (Rusp::X509::Certificate, Integer) -> bool
    def self.issuer_ok?(ca, below)
      return false if ca.has_basic && !ca.ca
      return false if ca.key_usage >= 0 && (ca.key_usage & 0x04) == 0 # keyCertSign
      return false if ca.path_len >= 0 && below > ca.path_len
      true
    end
  end
end
