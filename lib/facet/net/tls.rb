# Facet::TLS -- a TLS 1.3 client (RFC 8446) in Ruby, for the HTTP client
# and the mailer's STARTTLS:
#
#   sock = Facet::TCPClient.connect("example.com", 443, 10.0)
#   tls = Facet::TLS::Connection.handshake(sock, "example.com", Facet::TLS.trust_store)
#   tls.write("GET / HTTP/1.1\r\n...")
#   tls.read_some     # decrypted bytes, nil at the end
#   tls.close
#
# The handshake offers X25519 for the key exchange (X25519 in
# facet/x25519) and TLS_AES_128_GCM_SHA256 / TLS_AES_256_GCM_SHA384 for
# the records (AES-GCM from Facet::Crypto); the key schedule is
# HKDF-SHA256/384 over Facet::Digest. The server's certificate chain is
# verified against the trust store, with its validity dates and its name
# against the host (facet/x509), and its CertificateVerify signature
# (ECDSA P-256/P-384 or RSA-PSS) and Finished MAC are checked before a
# byte of application data is sent. There is no TLS 1.2 fallback, no
# session resumption (tickets the server sends are ignored), no 0-RTT and
# no client certificate (an empty one is sent if the server asks).
# Errors raise Facet::TLS::Error.
require_relative "../crypto/aes_gcm"
require_relative "../crypto/digest"
require_relative "../crypto/secure_random"
require_relative "x25519"
require_relative "x509"
require_relative "tcp_client"

module Facet
  module TLS
    class Error < StandardError; end

    CHANGE_CIPHER_SPEC = 20
    ALERT = 21
    HANDSHAKE = 22
    APPLICATION_DATA = 23

    AES_128_GCM_SHA256 = 0x1301
    AES_256_GCM_SHA384 = 0x1302
    X25519_GROUP = 0x001d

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
               120 => "no_application_protocol" }

    @@store = nil

    # The system trust store (facet/x509), read once per process.
    #: () -> Facet::X509::TrustStore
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

    # ---- a connection -----------------------------------------------------------------------

    class Connection
      # @rbs @sock: Facet::TCPClient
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

      #: (Facet::TCPClient, String, Facet::X509::TrustStore) -> Facet::TLS::Connection
      def self.handshake(sock, host, store)
        c = Connection.new(sock)
        c.run_handshake(host, store)
        c
      end

      #: (Facet::TCPClient) -> void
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
          inner = chunk + TLS.u8(type)
          hdr = TLS.u8(APPLICATION_DATA) + TLS.u16(0x0303) + TLS.u16(inner.bytesize + 16)
          sealed = Crypto.seal(@wkey, nonce(@wiv, @wseq), hdr, inner)
          @wseq += 1
          @sock.write(hdr + sealed)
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

      #: (String, String) -> String
      def client_hello(host, pub)
        exts = "".b
        if X509.ip_bytes(host).nil?
          name = host.b
          entry = TLS.u8(0) + TLS.u16(name.bytesize) + name
          exts << TLS.ext(0, TLS.u16(entry.bytesize) + entry) # server_name
        end
        exts << TLS.ext(10, TLS.u16(2) + TLS.u16(X25519_GROUP)) # supported_groups
        algs = SIG_ALGS.pack("n*").b
        exts << TLS.ext(13, TLS.u16(algs.bytesize) + algs) # signature_algorithms
        exts << TLS.ext(43, TLS.u8(2) + TLS.u16(0x0304)) # supported_versions: TLS 1.3
        share = TLS.u16(X25519_GROUP) + TLS.u16(32) + pub
        exts << TLS.ext(51, TLS.u16(share.bytesize) + share) # key_share
        alpn = "http/1.1".b
        exts << TLS.ext(16, TLS.u16(alpn.bytesize + 1) + TLS.u8(alpn.bytesize) + alpn)
        sid = SecureRandom.random_bytes(32)
        suites = TLS.u16(AES_128_GCM_SHA256) + TLS.u16(AES_256_GCM_SHA384)
        body = TLS.u16(0x0303) + SecureRandom.random_bytes(32) + TLS.u8(32) + sid + TLS.u16(suites.bytesize) + suites +
               TLS.u8(1) + TLS.u8(0) + TLS.u16(exts.bytesize) + exts
        TLS.u8(1) + TLS.u24(body.bytesize) + body
      end

      #: (String, Facet::X509::TrustStore) -> void
      def run_handshake(host, store)
        priv = SecureRandom.random_bytes(32)
        pub = X25519.public_key(priv)
        ch = client_hello(host, pub)
        sid = ch.byteslice(4 + 2 + 32 + 1, 32).to_s
        send_plain(HANDSHAKE, ch)
        transcript = ch.dup

        # ServerHello
        sh = begin
          next_message
        rescue Error => e
          raise e unless e.message.include?("alert")
          raise Error, "#{e.message} (Facet's client needs TLS 1.3 with X25519 and AES-GCM)"
        end
        raise Error, "expected ServerHello" unless sh.getbyte(0) == 2
        b = sh.byteslice(4, sh.bytesize - 4).to_s
        raise Error, "malformed ServerHello" if b.bytesize < 38
        if b.byteslice(2, 32) == HRR_RANDOM
          raise Error, "the server asked for a key exchange Facet does not offer (it needs X25519)"
        end
        i = 34
        sl = b.getbyte(i).to_i
        raise Error, "ServerHello session id mismatch" unless b.byteslice(i + 1, sl) == sid
        i += 1 + sl
        suite = TLS.get16(b, i)
        raise Error, "the server chose a cipher suite Facet did not offer" unless suite == AES_128_GCM_SHA256 || suite == AES_256_GCM_SHA384
        raise Error, "the server chose compression" unless b.getbyte(i + 2) == 0
        i += 3
        elen = TLS.get16(b, i)
        i += 2
        e = i + elen
        raise Error, "malformed ServerHello extensions" if e > b.bytesize
        version = 0
        server_pub = ""
        while i + 4 <= e
          type = TLS.get16(b, i)
          len = TLS.get16(b, i + 2)
          data = b.byteslice(i + 4, len).to_s
          raise Error, "malformed ServerHello extension" if data.bytesize != len
          if type == 43
            version = TLS.get16(data, 0) if len == 2
          elsif type == 51
            raise Error, "the server chose a key exchange group Facet did not offer" unless len >= 4 && TLS.get16(data, 0) == X25519_GROUP
            kl = TLS.get16(data, 2)
            server_pub = data.byteslice(4, kl).to_s
          end
          i += 4 + len
        end
        raise Error, "the server does not speak TLS 1.3" unless version == 0x0304
        raise Error, "bad X25519 key share from the server" unless server_pub.bytesize == 32
        transcript << sh
        @alg = suite == AES_256_GCM_SHA384 ? 3 : 2
        @keylen = suite == AES_256_GCM_SHA384 ? 32 : 16
        alg = @alg
        hl = TLS.hash_len(alg)

        shared = X25519.shared(priv, server_pub)
        raise Error, "the server's X25519 key is of low order" if shared.nil?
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
          X509.verify_chain(certs, host, store, Time.now.to_i)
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
            post_handshake(body)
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
    #: (String) -> Array[Facet::X509::Certificate]
    def self.parse_certificates(m)
      out = X509::TrustStore.none
      i = 4
      ctx = m.getbyte(i).to_i
      i += 1 + ctx
      total = TLS.get24(m, i)
      i += 3
      e = i + total
      raise Error, "malformed Certificate message" if e > m.bytesize
      while i < e
        n = TLS.get24(m, i)
        der = m.byteslice(i + 3, n).to_s
        raise Error, "malformed Certificate message" unless der.bytesize == n
        i += 3 + n
        el = TLS.get16(m, i)
        i += 2 + el
        begin
          out << X509::Certificate.new(der)
        rescue X509::Error => ex
          raise Error, "certificate verify failed: #{ex.message}" if out.empty?
          # an extra certificate Facet cannot read may still be unneeded
        end
        raise Error, "too many certificates" if out.size > 10
      end
      raise Error, "the server sent no certificate" if out.empty?
      out
    end

    # The CertificateVerify signature under the leaf's key.
    #: (Facet::X509::PublicKey, Integer, String, String) -> bool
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
