# Rusp::TLS -- a TLS 1.3 (RFC 8446) and TLS 1.2 (RFC 5246) client in Ruby,
# for the HTTP client, the mailer's STARTTLS/SMTPS and other outbound
# connections:
#
#   sock = Rusp::TCPClient.connect("example.com", 443, 10.0)
#   tls = Rusp::TLS::Connection.handshake(sock, "example.com", Rusp::TLS.trust_store)
#   tls.version       # 0x0304 (TLS 1.3) or 0x0303 (TLS 1.2)
#   tls.write("GET / HTTP/1.1\r\n...")
#   tls.read_some     # decrypted bytes, nil at the end
#   tls.close
#
# One ClientHello offers both versions; the server picks.
#
# TLS 1.3: X25519 or P-256 (secp256r1, after a HelloRetryRequest from a
# server without X25519) for the key exchange, TLS_AES_128_GCM_SHA256 /
# TLS_AES_256_GCM_SHA384 for the records, the key schedule in HKDF-SHA256/384.
#
# TLS 1.2, for servers that have not moved on: only forward-secret ECDHE
# (X25519 or P-256) with AES-GCM -- TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
# ..._AES_256_GCM_SHA384, TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256 and
# ..._AES_256_GCM_SHA384. Not offered, so a server that wants them fails
# the handshake: CBC suites, RSA key exchange, finite-field DHE, RC4/3DES,
# TLS 1.1 and older. The ServerKeyExchange signature (RSA PKCS #1 v1.5,
# RSA-PSS or ECDSA, under the certificate's key, whose type must match the
# suite) is checked before the client sends its key share, the extended
# master secret (RFC 7627) is used whenever the server supports it
# (RUSP_TLS12_REQUIRE_EMS=1 refuses servers that do not), records carry
# RFC 5288's explicit nonce (the sequence number) and the server's
# Finished is verified before any application data is sent.
# Renegotiation is never done: the client signals it (an empty
# renegotiation_info) and answers a HelloRequest with a no_renegotiation
# warning. A TLS 1.3-capable server that answers with TLS 1.2 or older and
# the RFC 8446 downgrade marker in its random is refused (a man in the
# middle stripping TLS 1.3).
#
# Either way the server's certificate chain is verified against the trust
# store, with validity dates and the name against the host (rusp/x509),
# and the handshake signature (ECDSA P-256/P-384, RSA-PSS; RSA PKCS #1 v1.5
# only in TLS 1.2) and Finished MAC are checked before a byte of
# application data is sent. The ephemeral private keys never reach the
# Bignum code of rusp/x509: X25519 (rusp/x25519) and P-256 (rusp/p256,
# constant-time C) do the secret arithmetic. There is no session
# resumption (tickets are ignored), no 0-RTT and no client certificate (an
# empty one is sent if the server asks). Errors raise Rusp::TLS::Error.
require_relative "../crypto/aes_gcm"
require_relative "../crypto/digest"
require_relative "../crypto/secure_random"
require_relative "x25519"
require_relative "p256"
require_relative "x509"
require_relative "tcp_client"

module Rusp
  module TLS
    class Error < StandardError; end

    CHANGE_CIPHER_SPEC = 20
    ALERT = 21
    HANDSHAKE = 22
    APPLICATION_DATA = 23

    AES_128_GCM_SHA256 = 0x1301
    AES_256_GCM_SHA384 = 0x1302
    X25519_GROUP = 0x001d
    SECP256R1_GROUP = 0x0017
    SECP384R1_GROUP = 0x0018 # (listed for TLS 1.2 certificates; no P-384 key exchange)

    # TLS 1.2 suites: ECDHE with AES-GCM only.
    ECDHE_ECDSA_AES128 = 0xc02b
    ECDHE_ECDSA_AES256 = 0xc02c
    ECDHE_RSA_AES128 = 0xc02f
    ECDHE_RSA_AES256 = 0xc030

    # The last 8 bytes of ServerHello.random from a TLS 1.3 server that
    # negotiated 1.2 (or 1.1 and older): RFC 8446 4.1.3.
    DOWNGRADE_12 = "DOWNGRD\x01".b
    DOWNGRADE_11 = "DOWNGRD\x00".b

    # ServerHello.random of a HelloRetryRequest (RFC 8446 4.1.3)
    HRR_RANDOM = ["cf21ad74e59a6111be1d8c021e65b891c2a211167abb8c5e079e09e2c8a8339c"].pack("H*").b

    # What the client accepts in CertificateVerify (and certificates).
    SIG_ALGS = [0x0403, 0x0503, 0x0804, 0x0805, 0x0806, 0x0401, 0x0501, 0x0601]

    ALERTS = { 0 => "close_notify", 10 => "unexpected_message", 20 => "bad_record_mac", 40 => "handshake_failure",
               42 => "bad_certificate", 43 => "unsupported_certificate", 44 => "certificate_revoked",
               45 => "certificate_expired", 46 => "certificate_unknown", 47 => "illegal_parameter",
               48 => "unknown_ca", 50 => "decode_error", 51 => "decrypt_error", 70 => "protocol_version",
               71 => "insufficient_security", 80 => "internal_error", 109 => "missing_extension",
               110 => "unsupported_extension", 112 => "unrecognized_name", 116 => "certificate_required",
               100 => "no_renegotiation", 120 => "no_application_protocol" }

    @@store = nil

    # The system trust store (rusp/x509), read once per process.
    #: () -> Rusp::X509::TrustStore
    def self.trust_store
      s = @@store
      return s if s
      s = begin
        X509::TrustStore.system
      rescue X509::Error => e
        raise Error, e.message
      end
      @@store = s
      s
    end

    #: (Integer) -> String
    def self.u8(v)
      [v & 0xff].pack("C").b
    end

    #: (Integer) -> String
    def self.u16(v)
      [v & 0xffff].pack("n").b
    end

    #: (Integer) -> String
    def self.u24(v)
      [(v >> 16) & 0xff, (v >> 8) & 0xff, v & 0xff].pack("CCC").b
    end

    #: (String, Integer) -> Integer
    def self.get16(s, i)
      (s.getbyte(i).to_i << 8) | s.getbyte(i + 1).to_i
    end

    #: (String, Integer) -> Integer
    def self.get24(s, i)
      (s.getbyte(i).to_i << 16) | (s.getbyte(i + 1).to_i << 8) | s.getbyte(i + 2).to_i
    end

    # ---- the key schedule (RFC 8446 7.1) ----------------------------------------------------

    #: (Integer) -> Integer
    def self.hash_len(alg)
      alg == 2 ? 32 : 48
    end

    #: (Integer, String) -> String
    def self.hash(alg, data)
      Digest.raw(alg, data, TLS.hash_len(alg))
    end

    #: (Integer, String, String, Integer) -> String
    def self.hkdf_expand(alg, prk, info, len)
      out = "".b
      t = "".b
      i = 1
      while out.bytesize < len
        t = Crypto.hmac(alg, prk, t + info + TLS.u8(i))
        out << t
        i += 1
      end
      out.byteslice(0, len).to_s
    end

    #: (Integer, String, String, String, Integer) -> String
    def self.expand_label(alg, secret, label, context, len)
      full = ("tls13 " + label).b
      info = TLS.u16(len) + TLS.u8(full.bytesize) + full + TLS.u8(context.bytesize) + context
      TLS.hkdf_expand(alg, secret, info, len)
    end

    #: (Integer, String, String, String) -> String
    def self.derive_secret(alg, secret, label, transcript)
      TLS.expand_label(alg, secret, label, TLS.hash(alg, transcript), TLS.hash_len(alg))
    end

    # The TLS 1.2 PRF (RFC 5246 5): P_hash over HMAC-SHA256 or -SHA384.
    #: (Integer, String, String, String, Integer) -> String
    def self.prf(alg, secret, label, seed, len)
      s = label.b + seed
      a = s
      out = "".b
      while out.bytesize < len
        a = Crypto.hmac(alg, secret, a)
        out << Crypto.hmac(alg, secret, a + s)
      end
      out.byteslice(0, len).to_s
    end

    #: (Integer) -> String
    def self.u64(v)
      [(v >> 32) & 0xffffffff, v & 0xffffffff].pack("NN").b
    end

    #: (Integer) -> bool
    def self.tls12_suite?(suite)
      suite == ECDHE_ECDSA_AES128 || suite == ECDHE_ECDSA_AES256 || suite == ECDHE_RSA_AES128 || suite == ECDHE_RSA_AES256
    end

    # What a ServerHello (or HelloRetryRequest) says.
    class Hello
      attr_accessor :version #: Integer
      attr_accessor :legacy_version #: Integer
      attr_accessor :random #: String
      attr_accessor :session_id #: String
      attr_accessor :suite #: Integer
      # (named_group, not group: a framework method named like a Relation
      # method joins every polymorphic call of that name in an app, and an
      # Integer group there turned Model.where(...).group(...).count into an
      # untyped value)
      attr_accessor :named_group #: Integer
      attr_accessor :key #: String
      attr_accessor :cookie #: String
      attr_accessor :ems #: bool
      attr_accessor :reneg #: Integer
      attr_accessor :hrr #: bool

      #: () -> void
      def initialize
        @version = 0
        @legacy_version = 0
        @random = ""
        @session_id = ""
        @suite = 0
        @named_group = 0
        @key = ""
        @cookie = ""
        @ems = false
        @reneg = -1
        @hrr = false
      end
    end

    # A ServerHello message (header included). version: 0x0304 when the
    # server chose TLS 1.3 (supported_versions), else its legacy version.
    # reneg: -1 without renegotiation_info, 0 when empty, 1 otherwise.
    #: (String) -> Rusp::TLS::Hello
    def self.parse_server_hello(sh)
      raise Error, "expected ServerHello" unless sh.getbyte(0) == 2
      raise Error, "malformed ServerHello" unless TLS.get24(sh, 1) == sh.bytesize - 4
      b = sh.byteslice(4, sh.bytesize - 4).to_s
      raise Error, "malformed ServerHello" if b.bytesize < 38
      h = Hello.new
      h.legacy_version = TLS.get16(b, 0)
      h.random = b.byteslice(2, 32).to_s
      h.hrr = h.random == HRR_RANDOM
      i = 34
      sl = b.getbyte(i).to_i
      raise Error, "malformed ServerHello" if sl > 32 || i + 1 + sl + 3 > b.bytesize
      h.session_id = b.byteslice(i + 1, sl).to_s
      i += 1 + sl
      h.suite = TLS.get16(b, i)
      raise Error, "the server chose compression" unless b.getbyte(i + 2) == 0
      i += 3
      h.version = h.legacy_version
      return h if i == b.bytesize # TLS 1.2 without extensions
      raise Error, "malformed ServerHello extensions" if i + 2 > b.bytesize
      elen = TLS.get16(b, i)
      i += 2
      e = i + elen
      raise Error, "malformed ServerHello extensions" unless e == b.bytesize
      seen = []
      while i < e
        raise Error, "malformed ServerHello extension" if i + 4 > e
        type = TLS.get16(b, i)
        len = TLS.get16(b, i + 2)
        raise Error, "malformed ServerHello extension" if i + 4 + len > e
        raise Error, "duplicate ServerHello extension #{type}" if seen.include?(type)
        seen << type
        data = b.byteslice(i + 4, len).to_s
        if type == 43
          raise Error, "malformed supported_versions" unless len == 2
          h.version = TLS.get16(data, 0)
        elsif type == 51
          raise Error, "malformed key_share" if len < 2
          h.named_group = TLS.get16(data, 0)
          unless h.hrr
            raise Error, "malformed key_share" if len < 4
            kl = TLS.get16(data, 2)
            raise Error, "malformed key_share" unless 4 + kl == len
            h.key = data.byteslice(4, kl).to_s
          end
        elsif type == 44
          raise Error, "malformed cookie" if len < 3 || TLS.get16(data, 0) != len - 2
          h.cookie = data
        elsif type == 23
          raise Error, "malformed extended_master_secret" unless len == 0
          h.ems = true
        elsif type == 0xff01
          h.reneg = len == 1 && data.getbyte(0) == 0 ? 0 : 1
        end
        i += 4 + len
      end
      h
    end

    # What a TLS 1.2 ServerKeyExchange (ECDHE) carries.
    class KeyExchange
      attr_accessor :named_group #: Integer
      attr_accessor :point #: String
      attr_accessor :params #: String
      attr_accessor :scheme #: Integer
      attr_accessor :sig #: String

      #: () -> void
      def initialize
        @named_group = 0
        @point = ""
        @params = ""
        @scheme = 0
        @sig = ""
      end
    end

    # A ServerKeyExchange message (header included) for an ECDHE suite:
    # a named curve, the server's point, the signature over both randoms
    # and those parameters.
    #: (String) -> Rusp::TLS::KeyExchange
    def self.parse_key_exchange(m)
      raise Error, "expected ServerKeyExchange (Rusp needs an ECDHE cipher suite)" unless m.getbyte(0) == 12
      raise Error, "malformed ServerKeyExchange" unless TLS.get24(m, 1) == m.bytesize - 4
      raise Error, "malformed ServerKeyExchange" if m.bytesize < 4 + 4
      raise Error, "the server's key exchange does not use a named curve" unless m.getbyte(4) == 3
      k = KeyExchange.new
      k.named_group = TLS.get16(m, 5)
      pl = m.getbyte(7).to_i
      raise Error, "malformed ServerKeyExchange" if pl == 0 || 8 + pl + 4 > m.bytesize
      k.point = m.byteslice(8, pl).to_s
      k.params = m.byteslice(4, 4 + pl).to_s
      i = 8 + pl
      k.scheme = TLS.get16(m, i)
      sl = TLS.get16(m, i + 2)
      raise Error, "malformed ServerKeyExchange" unless i + 4 + sl == m.bytesize && sl > 0
      k.sig = m.byteslice(i + 4, sl).to_s
      k
    end

    # The ServerKeyExchange signature (TLS 1.2: PKCS #1 v1.5 allowed).
    #: (Rusp::X509::PublicKey, Integer, String, String) -> bool
    def self.verify_ske(key, scheme, signed, sig)
      case scheme
      when 0x0401 then key.rsa? && X509.verify(key, X509::RSA_PKCS1, X509::SHA256, signed, sig)
      when 0x0501 then key.rsa? && X509.verify(key, X509::RSA_PKCS1, X509::SHA384, signed, sig)
      when 0x0601 then key.rsa? && X509.verify(key, X509::RSA_PKCS1, X509::SHA512, signed, sig)
      when 0x0403 then !key.rsa? && X509.verify(key, X509::ECDSA, X509::SHA256, signed, sig)
      when 0x0503 then !key.rsa? && X509.verify(key, X509::ECDSA, X509::SHA384, signed, sig)
      when 0x0804, 0x0805, 0x0806 then TLS.verify_cv(key, scheme, signed, sig)
      else false
      end
    end

    # ---- a connection -----------------------------------------------------------------------

    class Connection
      # @rbs @sock: Rusp::TCPClient
      # @rbs @raw: String
      # @rbs @hs: String
      # @rbs @alg: Integer
      # @rbs @keylen: Integer
      # @rbs @rkey: String
      # @rbs @riv: String
      # @rbs @rseq: Integer
      # @rbs @wkey: String
      # @rbs @wiv: String
      # @rbs @wseq: Integer
      # @rbs @rsecret: String
      # @rbs @wsecret: String
      # @rbs @rtype: Integer
      # @rbs @eof: bool
      # @rbs @ready: bool
      # @rbs @v12: bool
      # @rbs @ccs_ok: bool
      # @rbs @rkey_next: String
      # @rbs @riv_next: String
      # @rbs @version: Integer
      # @rbs @suite: Integer
      # @rbs @verify: Integer
      # @rbs @alpn: String

      #: (Rusp::TCPClient, String, Rusp::X509::TrustStore) -> Rusp::TLS::Connection
      def self.handshake(sock, host, store)
        c = Connection.new(sock)
        c.run_handshake(host, store)
        c
      end

      # For the database clients' sslmode (rusp/db_tls): verify 0 checks
      # the chain and the name (as handshake does), 1 the chain only
      # (verify-ca), 2 nothing (require: encryption without authentication,
      # libpq's meaning). The handshake's own signatures and Finished MACs
      # are checked in every mode.
      # alpn: the one protocol offered ("" none; PostgreSQL 17+ refuses any
      # but "postgresql").
      #: (Rusp::TCPClient, String, Rusp::X509::TrustStore, Integer, String) -> Rusp::TLS::Connection
      def self.handshake_verify(sock, host, store, verify, alpn)
        c = Connection.new(sock)
        c.verify_mode = verify
        c.alpn = alpn
        c.run_handshake(host, store)
        c
      end

      #: (Integer) -> void
      def verify_mode=(v)
        @verify = v
      end

      #: (String) -> void
      def alpn=(v)
        @alpn = v
      end

      # The server's chain, as verify_mode asks.
      #: (Array[Rusp::X509::Certificate], String, Rusp::X509::TrustStore) -> void
      def check_chain(certs, host, store)
        return nil if @verify == 2
        X509.verify_chain(certs, host, store, Time.now.to_i, @verify == 0)
        nil
      end

      #: (Rusp::TCPClient) -> void
      def initialize(sock)
        @sock = sock
        @raw = "".b
        @hs = "".b
        @alg = 2
        @keylen = 16
        @rkey = ""
        @riv = ""
        @rseq = 0
        @wkey = ""
        @wiv = ""
        @wseq = 0
        @rsecret = ""
        @wsecret = ""
        @rtype = 0
        @eof = false
        @ready = false
        @v12 = false
        @ccs_ok = false
        @rkey_next = ""
        @riv_next = ""
        @version = 0
        @suite = 0
        @verify = 0
        @alpn = "http/1.1"
      end

      # 0x0304 (TLS 1.3) or 0x0303 (TLS 1.2), once the handshake is done.
      #: () -> Integer
      def version
        @version
      end

      # The negotiated cipher suite (0x1301, 0xc02f, ...).
      #: () -> Integer
      def suite
        @suite
      end

      # ---- records ----

      #: (Integer, String) -> void
      def send_plain(type, payload)
        @sock.write(TLS.u8(type) + TLS.u16(0x0303) + TLS.u16(payload.bytesize) + payload)
        nil
      end

      # 12-byte nonce: the IV XOR the record sequence number.
      #: (String, Integer) -> String
      def nonce(iv, seq)
        b = Array.new(12, 0)
        i = 0
        while i < 12
          b[i] = iv.getbyte(i).to_i
          i += 1
        end
        k = 0
        while k < 8
          b[11 - k] ^= (seq >> (8 * k)) & 0xff
          k += 1
        end
        b.pack("C*").b
      end

      #: (Integer, String) -> void
      def send_sealed(type, data)
        off = 0
        n = data.bytesize
        while true
          chunk = data.byteslice(off, n - off > 16_384 ? 16_384 : n - off).to_s
          if @v12
            # RFC 5288: salt (4) || explicit nonce (8, the sequence number);
            # the AAD is seq || type || version || length.
            explicit = TLS.u64(@wseq)
            aad = explicit + TLS.u8(type) + TLS.u16(0x0303) + TLS.u16(chunk.bytesize)
            sealed = Crypto.seal(@wkey, @wiv + explicit, aad, chunk)
            @wseq += 1
            @sock.write(TLS.u8(type) + TLS.u16(0x0303) + TLS.u16(8 + sealed.bytesize) + explicit + sealed)
          else
            inner = chunk + TLS.u8(type)
            hdr = TLS.u8(APPLICATION_DATA) + TLS.u16(0x0303) + TLS.u16(inner.bytesize + 16)
            sealed = Crypto.seal(@wkey, nonce(@wiv, @wseq), hdr, inner)
            @wseq += 1
            @sock.write(hdr + sealed)
          end
          off += chunk.bytesize
          break if off >= n
        end
        nil
      end

      # Bytes from the socket until `n` are buffered (false: the peer closed).
      #: (Integer) -> bool
      def fill(n)
        while @raw.bytesize < n
          chunk = @sock.read_some(16_384)
          return false if chunk.nil?
          @raw << chunk
        end
        true
      end

      # The next record's (decrypted) content; its type in @rtype. nil
      # when the connection ended between records.
      #: () -> String?
      def read_record
        while true
          unless fill(5)
            return nil if @raw.empty?
            raise Error, "connection closed in the middle of a record"
          end
          type = @raw.getbyte(0).to_i
          len = TLS.get16(@raw, 3)
          raise Error, "record too large (#{len} bytes)" if len > 16_384 + 256
          raise Error, "connection closed in the middle of a record" unless fill(5 + len)
          hdr = @raw.byteslice(0, 5).to_s
          body = @raw.byteslice(5, len).to_s
          @raw = @raw.byteslice(5 + len, @raw.bytesize - 5 - len).to_s
          if @v12
            if type == CHANGE_CIPHER_SPEC
              raise Error, "unexpected change_cipher_spec" unless @ccs_ok && body == "\x01".b
              raise Error, "handshake data split by change_cipher_spec" unless @hs.empty?
              @ccs_ok = false
              @rkey = @rkey_next
              @riv = @riv_next
              @rseq = 0
              next
            end
            raise Error, "unexpected record type #{type}" unless type == HANDSHAKE || type == ALERT || (type == APPLICATION_DATA && @ready)
            @rtype = type
            return body if @rkey.empty?
            raise Error, "bad record MAC" if body.bytesize < 24
            aad = TLS.u64(@rseq) + TLS.u8(type) + TLS.u16(0x0303) + TLS.u16(body.bytesize - 24)
            plain = Crypto.open(@rkey, @riv + body.byteslice(0, 8).to_s, aad, body.byteslice(8, body.bytesize - 8).to_s)
            raise Error, "bad record MAC" if plain.nil?
            @rseq += 1
            return plain
          end
          if type == CHANGE_CIPHER_SPEC
            next if !@ready && body == "\x01".b # middlebox compatibility; ignored
            raise Error, "unexpected change_cipher_spec"
          end
          if @rkey.empty?
            raise Error, "unexpected record type #{type}" unless type == HANDSHAKE || type == ALERT
            @rtype = type
            return body
          end
          raise Error, "unencrypted record after the handshake keys" unless type == APPLICATION_DATA
          plain = Crypto.open(@rkey, nonce(@riv, @rseq), hdr, body)
          raise Error, "bad record MAC" if plain.nil?
          @rseq += 1
          k = plain.bytesize - 1
          k -= 1 while k >= 0 && plain.getbyte(k) == 0
          raise Error, "record without a content type" if k < 0
          @rtype = plain.getbyte(k).to_i
          return plain.byteslice(0, k).to_s
        end
      end

      #: (String) -> void
      def alert(body)
        level = body.getbyte(0).to_i
        desc = body.getbyte(1).to_i
        if desc == 0
          @eof = true
          return nil
        end
        return nil if level == 1 && @ready && desc != 0 # warnings after the handshake (e.g. no_renegotiation)
        name = ALERTS[desc] || "alert #{desc}"
        raise Error, "the server sent a#{level == 2 ? " fatal" : "n"} #{name} alert"
      end

      # The next handshake message (header and body).
      #: () -> String
      def next_message
        while true
          if @hs.bytesize >= 4
            n = TLS.get24(@hs, 1)
            if @hs.bytesize >= 4 + n
              m = @hs.byteslice(0, 4 + n).to_s
              @hs = @hs.byteslice(4 + n, @hs.bytesize - 4 - n).to_s
              return m
            end
            raise Error, "handshake message too large (#{n} bytes)" if n > 131_072
          end
          body = read_record
          raise Error, "the server closed the connection during the handshake" if body.nil?
          if @rtype == ALERT
            alert(body)
            raise Error, "the server closed the connection during the handshake"
          end
          raise Error, "unexpected record (type #{@rtype}) during the handshake" unless @rtype == HANDSHAKE
          @hs << body
        end
      end

      #: (String) -> void
      def set_read(secret)
        @rsecret = secret
        @rkey = TLS.expand_label(@alg, secret, "key", "", @keylen)
        @riv = TLS.expand_label(@alg, secret, "iv", "", 12)
        @rseq = 0
        nil
      end

      #: (String) -> void
      def set_write(secret)
        @wsecret = secret
        @wkey = TLS.expand_label(@alg, secret, "key", "", @keylen)
        @wiv = TLS.expand_label(@alg, secret, "iv", "", 12)
        @wseq = 0
        nil
      end

      # ---- the handshake ----

      # One ClientHello for TLS 1.3 and 1.2: the key share is X25519 (or,
      # after a HelloRetryRequest, P-256); `cookie` is the HRR's cookie
      # extension, echoed.
      #: (String, String, String, Integer, String, String) -> String
      def client_hello(host, random, sid, group, pub, cookie)
        exts = "".b
        if X509.ip_bytes(host).nil?
          name = host.b
          entry = TLS.u8(0) + TLS.u16(name.bytesize) + name
          exts << TLS.ext(0, TLS.u16(entry.bytesize) + entry) # server_name
        end
        # supported_groups: X25519 and P-256 for the key exchange; P-384 last,
        # only so that TLS 1.2 servers with a P-384 ECDSA certificate may use
        # it (RFC 8422 5.1: the list covers certificate curves too). A server
        # that picks P-384 for the key exchange is refused with a clear error.
        exts << TLS.ext(10, TLS.u16(6) + TLS.u16(X25519_GROUP) + TLS.u16(SECP256R1_GROUP) + TLS.u16(SECP384R1_GROUP))
        exts << TLS.ext(11, TLS.u8(1) + TLS.u8(0)) # ec_point_formats: uncompressed (TLS 1.2)
        algs = SIG_ALGS.pack("n*").b
        exts << TLS.ext(13, TLS.u16(algs.bytesize) + algs) # signature_algorithms
        exts << TLS.ext(23, "".b) # extended_master_secret (TLS 1.2)
        exts << TLS.ext(0xff01, TLS.u8(0)) # renegotiation_info: empty, never renegotiates (TLS 1.2)
        exts << TLS.ext(43, TLS.u8(4) + TLS.u16(0x0304) + TLS.u16(0x0303)) # supported_versions: TLS 1.3, 1.2
        exts << TLS.ext(44, cookie) unless cookie.empty?
        share = TLS.u16(group) + TLS.u16(pub.bytesize) + pub
        exts << TLS.ext(51, TLS.u16(share.bytesize) + share) # key_share
        alpn = @alpn.b
        exts << TLS.ext(16, TLS.u16(alpn.bytesize + 1) + TLS.u8(alpn.bytesize) + alpn) unless alpn.empty?
        suites = TLS.u16(AES_128_GCM_SHA256) + TLS.u16(AES_256_GCM_SHA384) +
                 TLS.u16(ECDHE_ECDSA_AES128) + TLS.u16(ECDHE_RSA_AES128) + TLS.u16(ECDHE_ECDSA_AES256) + TLS.u16(ECDHE_RSA_AES256)
        body = TLS.u16(0x0303) + random + TLS.u8(32) + sid + TLS.u16(suites.bytesize) + suites +
               TLS.u8(1) + TLS.u8(0) + TLS.u16(exts.bytesize) + exts
        TLS.u8(1) + TLS.u24(body.bytesize) + body
      end

      #: (String, Rusp::X509::TrustStore) -> void
      def run_handshake(host, store)
        priv = SecureRandom.random_bytes(32)
        pub = X25519.public_key(priv)
        crand = SecureRandom.random_bytes(32)
        sid = SecureRandom.random_bytes(32)
        ch = client_hello(host, crand, sid, X25519_GROUP, pub, "")
        send_plain(HANDSHAKE, ch)
        sh = first_server_hello
        h = TLS.parse_server_hello(sh)
        if h.version != 0x0304
          # TLS 1.2 (or a refusal): the downgrade marker first.
          tail = h.random.byteslice(24, 8).to_s
          if tail == DOWNGRADE_12 || tail == DOWNGRADE_11
            raise Error, "the server offered TLS 1.3 but answered with an older version (a downgrade attack?)"
          end
          raise Error, "the server chose TLS version #{h.version.to_s(16)}; Rusp needs TLS 1.3 or 1.2" unless h.version == 0x0303 && !h.hrr
          raise Error, "the server resumed a session Rusp never had" if h.session_id == sid
          run_tls12(host, store, crand, h, ch + sh, priv, pub)
          return nil
        end
        raise Error, "ServerHello session id mismatch" unless h.session_id == sid
        suite = h.suite
        raise Error, "the server chose a cipher suite Rusp did not offer" unless suite == AES_128_GCM_SHA256 || suite == AES_256_GCM_SHA384
        @alg = suite == AES_256_GCM_SHA384 ? 3 : 2
        @keylen = suite == AES_256_GCM_SHA384 ? 32 : 16
        alg = @alg
        shared = ""
        transcript = ch + sh
        if h.hrr
          # A server without X25519 asks for another key share: P-256.
          raise Error, "the server asked for a key exchange Rusp does not offer (it needs X25519 or P-256)" unless h.named_group == SECP256R1_GROUP
          kp = P256.keypair
          ch2 = client_hello(host, crand, sid, SECP256R1_GROUP, kp[1], h.cookie)
          transcript = TLS.u8(254) + TLS.u24(TLS.hash_len(alg)) + TLS.hash(alg, ch) + sh + ch2
          send_plain(HANDSHAKE, ch2)
          sh = first_server_hello
          h2 = TLS.parse_server_hello(sh)
          raise Error, "a second HelloRetryRequest" if h2.hrr
          raise Error, "the server changed its version after a HelloRetryRequest" unless h2.version == 0x0304
          raise Error, "ServerHello session id mismatch" unless h2.session_id == sid
          raise Error, "the server changed its cipher suite after a HelloRetryRequest" unless h2.suite == suite
          raise Error, "the server chose a key exchange group Rusp did not offer" unless h2.named_group == SECP256R1_GROUP
          s = P256.shared(kp[0], h2.key)
          raise Error, "bad P-256 key share from the server" if s.nil?
          shared = s
          transcript << sh
        else
          raise Error, "the server chose a key exchange group Rusp did not offer" unless h.named_group == X25519_GROUP
          raise Error, "bad X25519 key share from the server" unless h.key.bytesize == 32
          s = X25519.shared(priv, h.key)
          raise Error, "the server's X25519 key is of low order" if s.nil?
          shared = s
        end
        @version = 0x0304
        @suite = suite
        finish_tls13(host, store, shared, transcript)
      end

      # The server's first handshake message, with a hint when the server
      # refuses everything Rusp offers.
      #: () -> String
      def first_server_hello
        next_message
      rescue Error => e
        raise e unless e.message.include?("alert")
        raise Error, "#{e.message} (Rusp's client needs TLS 1.3, or TLS 1.2 with ECDHE and AES-GCM)"
      end

      # TLS 1.3 from the handshake secret on (RFC 8446 4.3 - 4.4).
      #: (String, Rusp::X509::TrustStore, String, String) -> void
      def finish_tls13(host, store, shared, transcript)
        alg = @alg
        hl = TLS.hash_len(alg)
        zeros = ("\x00" * hl).b
        early = Crypto.hmac(alg, zeros, zeros)
        hs_secret = Crypto.hmac(alg, TLS.derive_secret(alg, early, "derived", ""), shared)
        c_hs = TLS.derive_secret(alg, hs_secret, "c hs traffic", transcript)
        s_hs = TLS.derive_secret(alg, hs_secret, "s hs traffic", transcript)
        master = Crypto.hmac(alg, TLS.derive_secret(alg, hs_secret, "derived", ""), zeros)
        set_read(s_hs)
        set_write(c_hs)

        # EncryptedExtensions
        ee = next_message
        raise Error, "expected EncryptedExtensions" unless ee.getbyte(0) == 8
        transcript << ee

        # [CertificateRequest] Certificate CertificateVerify
        m = next_message
        cert_context = nil
        if m.getbyte(0) == 13
          cert_context = m.byteslice(5, m.getbyte(4).to_i).to_s
          transcript << m
          m = next_message
        end
        raise Error, "expected the server's Certificate" unless m.getbyte(0) == 11
        certs = TLS.parse_certificates(m)
        transcript << m
        begin
          check_chain(certs, host, store)
        rescue X509::Error => ex
          raise Error, "certificate verify failed: #{ex.message}"
        end

        cv = next_message
        raise Error, "expected CertificateVerify" unless cv.getbyte(0) == 15
        scheme = TLS.get16(cv, 4)
        slen = TLS.get16(cv, 6)
        sig = cv.byteslice(8, slen).to_s
        raise Error, "malformed CertificateVerify" unless sig.bytesize == slen
        signed = (" " * 64).b + "TLS 1.3, server CertificateVerify".b + "\x00".b + TLS.hash(alg, transcript)
        raise Error, "the server's CertificateVerify signature does not verify" unless TLS.verify_cv(certs[0].public_key, scheme, signed, sig)
        transcript << cv

        # Finished
        fin = next_message
        raise Error, "expected Finished" unless fin.getbyte(0) == 20
        fkey = TLS.expand_label(alg, s_hs, "finished", "", hl)
        want = Crypto.hmac(alg, fkey, TLS.hash(alg, transcript))
        got = fin.byteslice(4, fin.bytesize - 4).to_s
        raise Error, "the server's Finished does not verify" unless X509.same?(want, got)
        transcript << fin
        raise Error, "handshake data after the server's Finished" unless @hs.empty?
        c_ap = TLS.derive_secret(alg, master, "c ap traffic", transcript)
        s_ap = TLS.derive_secret(alg, master, "s ap traffic", transcript)

        # the client's flight
        send_plain(CHANGE_CIPHER_SPEC, "\x01".b)
        unless cert_context.nil?
          empty = TLS.u8(11) + TLS.u24(cert_context.bytesize + 4) + TLS.u8(cert_context.bytesize) + cert_context + TLS.u24(0)
          send_sealed(HANDSHAKE, empty)
          transcript << empty
        end
        ckey = TLS.expand_label(alg, c_hs, "finished", "", hl)
        vd = Crypto.hmac(alg, ckey, TLS.hash(alg, transcript))
        send_sealed(HANDSHAKE, TLS.u8(20) + TLS.u24(vd.bytesize) + vd)
        set_read(s_ap)
        set_write(c_ap)
        @ready = true
        nil
      end

      # TLS 1.2 after the ServerHello (RFC 5246 7.3, RFC 8422, RFC 7627).
      #: (String, Rusp::X509::TrustStore, String, Rusp::TLS::Hello, String, String, String) -> void
      def run_tls12(host, store, crand, h, transcript, xpriv, xpub)
        suite = h.suite
        raise Error, "the server chose a TLS 1.2 cipher suite Rusp did not offer (it needs ECDHE with AES-GCM)" unless TLS.tls12_suite?(suite)
        raise Error, "the server sent a non-empty renegotiation_info" if h.reneg == 1
        if !h.ems && ENV["RUSP_TLS12_REQUIRE_EMS"].to_s == "1"
          raise Error, "the server does not support the extended master secret (RUSP_TLS12_REQUIRE_EMS=1)"
        end
        @v12 = true
        @alg = suite == ECDHE_ECDSA_AES256 || suite == ECDHE_RSA_AES256 ? 3 : 2
        @keylen = @alg == 3 ? 32 : 16
        alg = @alg
        srand = h.random

        # Certificate
        m = next_message
        raise Error, "expected the server's Certificate" unless m.getbyte(0) == 11
        certs = TLS.parse_certificates(m, false)
        transcript << m
        begin
          check_chain(certs, host, store)
        rescue X509::Error => ex
          raise Error, "certificate verify failed: #{ex.message}"
        end
        key = certs[0].public_key
        ecdsa_suite = suite == ECDHE_ECDSA_AES128 || suite == ECDHE_ECDSA_AES256
        raise Error, "the server's certificate key does not match its cipher suite" unless ecdsa_suite == !key.rsa?

        # ServerKeyExchange: the server's ECDHE share, signed with the certificate's key
        m = next_message
        kx = TLS.parse_key_exchange(m)
        transcript << m
        unless TLS.verify_ske(key, kx.scheme, crand + srand + kx.params, kx.sig)
          raise Error, "the server's ServerKeyExchange signature does not verify"
        end

        # [CertificateRequest] ServerHelloDone
        m = next_message
        creq = false
        if m.getbyte(0) == 13
          creq = true
          transcript << m
          m = next_message
        end
        raise Error, "expected ServerHelloDone" unless m.getbyte(0) == 14 && m.bytesize == 4
        transcript << m

        # the key exchange
        pms = ""
        cpub = ""
        if kx.named_group == X25519_GROUP
          raise Error, "bad X25519 key share from the server" unless kx.point.bytesize == 32
          s = X25519.shared(xpriv, kx.point)
          raise Error, "the server's X25519 key is of low order" if s.nil?
          pms = s
          cpub = xpub
        elsif kx.named_group == SECP256R1_GROUP
          kp = P256.keypair
          s = P256.shared(kp[0], kx.point)
          raise Error, "bad P-256 key share from the server" if s.nil?
          pms = s
          cpub = kp[1]
        else
          raise Error, "the server chose a key exchange curve Rusp did not offer (it needs X25519 or P-256)"
        end

        # the client's flight: [Certificate] ClientKeyExchange ChangeCipherSpec Finished
        if creq
          empty = TLS.u8(11) + TLS.u24(3) + TLS.u24(0)
          send_plain(HANDSHAKE, empty)
          transcript << empty
        end
        cke = TLS.u8(16) + TLS.u24(1 + cpub.bytesize) + TLS.u8(cpub.bytesize) + cpub
        send_plain(HANDSHAKE, cke)
        transcript << cke
        master = if h.ems
                   TLS.prf(alg, pms, "extended master secret", TLS.hash(alg, transcript), 48)
                 else
                   TLS.prf(alg, pms, "master secret", crand + srand, 48)
                 end
        kl = @keylen
        kb = TLS.prf(alg, master, "key expansion", srand + crand, 2 * kl + 8)
        @wkey = kb.byteslice(0, kl).to_s
        @rkey_next = kb.byteslice(kl, kl).to_s
        @wiv = kb.byteslice(2 * kl, 4).to_s
        @riv_next = kb.byteslice(2 * kl + 4, 4).to_s
        send_plain(CHANGE_CIPHER_SPEC, "\x01".b)
        @wseq = 0
        vd = TLS.prf(alg, master, "client finished", TLS.hash(alg, transcript), 12)
        fin = TLS.u8(20) + TLS.u24(12) + vd
        send_sealed(HANDSHAKE, fin)
        transcript << fin

        # the server's ChangeCipherSpec and Finished
        @ccs_ok = true
        m = next_message
        if m.getbyte(0) == 4 && @rkey.empty? # NewSessionTicket (not asked for; hashed, ignored)
          transcript << m
          m = next_message
        end
        raise Error, "expected the server's Finished after its change_cipher_spec" unless m.getbyte(0) == 20 && !@rkey.empty?
        want = TLS.prf(alg, master, "server finished", TLS.hash(alg, transcript), 12)
        raise Error, "the server's Finished does not verify" unless m.bytesize == 16 && X509.same?(want, m.byteslice(4, 12).to_s)
        raise Error, "handshake data after the server's Finished" unless @hs.empty?
        @version = 0x0303
        @suite = suite
        @ready = true
        nil
      end

      # ---- application data ----

      #: (String) -> void
      def write(data)
        raise Error, "the connection is closed" if @eof
        send_sealed(APPLICATION_DATA, data.b)
      end

      # Decrypted bytes (binary), or nil once the server closed.
      #: () -> String?
      def read_some
        while true
          return nil if @eof
          body = read_record
          if body.nil?
            @eof = true
            return nil
          end
          if @rtype == APPLICATION_DATA
            return body unless body.empty?
          elsif @rtype == ALERT
            alert(body)
          elsif @rtype == HANDSHAKE
            @v12 ? post_handshake12(body) : post_handshake(body)
          else
            raise Error, "unexpected record type #{@rtype}"
          end
        end
      end

      # NewSessionTicket (ignored) and KeyUpdate after the handshake.
      #: (String) -> void
      def post_handshake(body)
        @hs << body
        while @hs.bytesize >= 4
          n = TLS.get24(@hs, 1)
          # (as during the handshake: a message's length bounds what is buffered)
          raise Error, "handshake message too large (#{n} bytes)" if n > 131_072
          break if @hs.bytesize < 4 + n
          m = @hs.byteslice(0, 4 + n).to_s
          @hs = @hs.byteslice(4 + n, @hs.bytesize - 4 - n).to_s
          t = m.getbyte(0).to_i
          if t == 24 # KeyUpdate
            set_read(TLS.expand_label(@alg, @rsecret, "traffic upd", "", TLS.hash_len(@alg)))
            if m.getbyte(4) == 1 # update_requested: answer, then move on
              send_sealed(HANDSHAKE, TLS.u8(24) + TLS.u24(1) + TLS.u8(0))
              set_write(TLS.expand_label(@alg, @wsecret, "traffic upd", "", TLS.hash_len(@alg)))
            end
          elsif t != 4
            raise Error, "unexpected handshake message #{t} after the handshake"
          end
        end
        nil
      end

      # TLS 1.2 after the handshake: a HelloRequest (the server asking to
      # renegotiate) gets a no_renegotiation warning; anything else is an error.
      #: (String) -> void
      def post_handshake12(body)
        @hs << body
        while @hs.bytesize >= 4
          n = TLS.get24(@hs, 1)
          raise Error, "unexpected handshake message after the handshake (Rusp never renegotiates)" if n > 0
          break if @hs.bytesize < 4 + n
          t = @hs.getbyte(0).to_i
          @hs = @hs.byteslice(4 + n, @hs.bytesize - 4 - n).to_s
          raise Error, "unexpected handshake message #{t} after the handshake (Rusp never renegotiates)" unless t == 0 && n == 0
          send_sealed(ALERT, TLS.u8(1) + TLS.u8(100))
        end
        nil
      end

      # Sends close_notify (the socket is the caller's to close).
      #: () -> void
      def close
        return nil unless @ready
        @ready = false
        begin
          send_sealed(ALERT, TLS.u8(1) + TLS.u8(0))
        rescue Net::Error
          nil
        end
        nil
      end
    end

    #: (Integer, String) -> String
    def self.ext(type, data)
      TLS.u16(type) + TLS.u16(data.bytesize) + data
    end

    # The certificates of a Certificate message, the server's first.
    # (TLS 1.3 messages have a context and per-certificate extensions;
    # TLS 1.2's, `v13` false, a plain list.)
    #: (String, ?bool) -> Array[Rusp::X509::Certificate]
    def self.parse_certificates(m, v13 = true)
      out = X509::TrustStore.no_certificates
      raise Error, "malformed Certificate message" unless m.bytesize >= 7 && TLS.get24(m, 1) == m.bytesize - 4
      i = 4
      if v13
        ctx = m.getbyte(i).to_i
        i += 1 + ctx
      end
      total = TLS.get24(m, i)
      i += 3
      e = i + total
      raise Error, "malformed Certificate message" if e > m.bytesize
      while i < e
        raise Error, "malformed Certificate message" if i + 3 > e
        n = TLS.get24(m, i)
        der = m.byteslice(i + 3, n).to_s
        raise Error, "malformed Certificate message" unless der.bytesize == n && i + 3 + n <= e
        i += 3 + n
        if v13
          el = TLS.get16(m, i)
          i += 2 + el
          raise Error, "malformed Certificate message" if i > e
        end
        begin
          out << X509::Certificate.new(der)
        rescue X509::Error => ex
          raise Error, "certificate verify failed: #{ex.message}" if out.empty?
          # an extra certificate Rusp cannot read may still be unneeded
        end
        raise Error, "too many certificates" if out.size > 10
      end
      raise Error, "the server sent no certificate" if out.empty?
      out
    end

    # The CertificateVerify signature under the leaf's key.
    #: (Rusp::X509::PublicKey, Integer, String, String) -> bool
    def self.verify_cv(key, scheme, signed, sig)
      case scheme
      when 0x0403
        !key.rsa? && key.curve.size == 32 && X509.verify(key, X509::ECDSA, X509::SHA256, signed, sig)
      when 0x0503
        !key.rsa? && key.curve.size == 48 && X509.verify(key, X509::ECDSA, X509::SHA384, signed, sig)
      when 0x0804
        X509.verify(key, X509::RSA_PSS, X509::SHA256, signed, sig)
      when 0x0805
        X509.verify(key, X509::RSA_PSS, X509::SHA384, signed, sig)
      when 0x0806
        X509.verify(key, X509::RSA_PSS, X509::SHA512, signed, sig)
      else
        false
      end
    end
  end
end
