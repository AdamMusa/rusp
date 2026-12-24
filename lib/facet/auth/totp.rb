# Facet::TOTP -- time-based one-time passwords (RFC 6238 over RFC 4226
# HOTP, HMAC-SHA1, 6 digits, 30-second steps): what Google Authenticator,
# 1Password, Authy and every other authenticator app speak. Used by the
# two-factor step of `facet generate authentication`.
#
#   secret = Facet::TOTP.random_secret              # Base32, 160 bits
#   Facet::TOTP.provisioning_uri(secret, "ada@example.com", issuer: "Shop")
#   # => "otpauth://totp/Shop:ada%40example.com?secret=...&issuer=Shop"
#   Facet::TOTP.now(secret)                         # "492039"
#   step = Facet::TOTP.verify(secret, params[:code], after: user.otp_last_step)
#   # => the time step that matched (store it: a code is good once), or nil
#
#   codes = Facet::TOTP.recovery_codes              # 10 x "xxxxx-xxxxx"
#   Facet::TOTP.digest_codes(codes)                 # what to store
#   rest = Facet::TOTP.use_recovery_code(stored, params[:code])  # nil, or the rest
#
# No dependency: HMAC-SHA1 over Facet::Digest, Base32 in Ruby.
module Facet
  module TOTP
    ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
    INTERVAL = 30
    DIGITS = 6

    # A new shared secret: `bytes` random bytes, Base32 (no padding).
    #: (?Integer) -> String
    def self.random_secret(bytes = 20)
      TOTP.base32_encode(SecureRandom.random_bytes(bytes))
    end

    #: (String) -> String
    def self.base32_encode(bin)
      out = +""
      buffer = 0
      bits = 0
      i = 0
      n = bin.bytesize
      while i < n
        buffer = ((buffer << 8) | bin.getbyte(i).to_i) & 0xffff
        bits += 8
        while bits >= 5
          out << ALPHABET[(buffer >> (bits - 5)) & 31].to_s
          bits -= 5
        end
        i += 1
      end
      out << ALPHABET[(buffer << (5 - bits)) & 31].to_s if bits > 0
      out
    end

    # Base32 (case, spaces, dashes and padding ignored) -> binary; nil for
    # a character outside the alphabet.
    #: (String) -> String?
    def self.base32_decode(str)
      out = "".b
      buffer = 0
      bits = 0
      str.upcase.each_char do |c|
        next if c == " " || c == "-" || c == "="
        v = ALPHABET.index(c)
        return nil if v.nil?
        buffer = ((buffer << 5) | v) & 0xffff
        bits += 5
        if bits >= 8
          out << ((buffer >> (bits - 8)) & 255)
          bits -= 8
        end
      end
      out
    end

    # HMAC-SHA1 (RFC 2104).
    #: (String, String) -> String
    def self.hmac_sha1(key, data)
      k = key.bytesize > 64 ? Digest.raw(1, key, 20) : key.b
      ipad = "".b
      opad = "".b
      i = 0
      while i < 64
        b = i < k.bytesize ? k.getbyte(i).to_i : 0
        ipad << (b ^ 0x36)
        opad << (b ^ 0x5c)
        i += 1
      end
      Digest.raw(1, opad + Digest.raw(1, ipad + data.b, 20), 20)
    end

    # HOTP (RFC 4226) of a counter: a zero-padded decimal String.
    #: (String, Integer, ?Integer) -> String
    def self.hotp(secret, counter, digits = DIGITS)
      key = TOTP.base32_decode(secret)
      return "" if key.nil?
      msg = "".b
      shift = 56
      while shift >= 0
        msg << ((counter >> shift) & 255)
        shift -= 8
      end
      mac = TOTP.hmac_sha1(key, msg)
      off = mac.getbyte(19).to_i & 15
      code = ((mac.getbyte(off).to_i & 0x7f) << 24) | (mac.getbyte(off + 1).to_i << 16) |
             (mac.getbyte(off + 2).to_i << 8) | mac.getbyte(off + 3).to_i
      mod = 10**digits
      (code % mod).to_s.rjust(digits, "0")
    end

    # The time step of a Unix time.
    #: (Integer) -> Integer
    def self.step_at(unix)
      unix / INTERVAL
    end

    # The code for a Unix time.
    #: (String, Integer) -> String
    def self.at(secret, unix)
      TOTP.hotp(secret, TOTP.step_at(unix))
    end

    #: (String) -> String
    def self.now(secret)
      TOTP.at(secret, Time.now.to_i)
    end

    # Checks a code against the current step and `drift` steps either side
    # (clock skew). Returns the matching step, or nil. Steps at or before
    # `after` never match, so a code can be used once: store the returned
    # step and pass it back next time.
    #: (String, String, ?drift: Integer, ?after: Integer, ?at: Integer?) -> Integer?
    def self.verify(secret, code, drift: 1, after: 0, at: nil)
      c = code.to_s.delete(" ")
      return nil unless c.length == DIGITS && c.match?(/\A\d+\z/)
      now = TOTP.step_at(at.nil? ? Time.now.to_i : at)
      s = now - drift
      while s <= now + drift
        return s if s > after && Facet.secure_compare(TOTP.hotp(secret, s), c)
        s += 1
      end
      nil
    end

    # The otpauth:// URI an authenticator app reads (from a QR code, or
    # pasted): label "Issuer:account", the secret, the issuer.
    #: (String, String, ?issuer: String) -> String
    def self.provisioning_uri(secret, account, issuer: "Facet")
      label = TOTP.uri_escape(issuer) + ":" + TOTP.uri_escape(account)
      "otpauth://totp/#{label}?secret=#{secret}&issuer=#{TOTP.uri_escape(issuer)}&algorithm=SHA1&digits=#{DIGITS}&period=#{INTERVAL}"
    end

    #: (String) -> String
    def self.uri_escape(s)
      out = +""
      s.each_byte do |b|
        if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 46 || b == 95 || b == 126
          out << b.chr
        else
          out << "%" << b.to_s(16).upcase.rjust(2, "0")
        end
      end
      out
    end

    # ---- recovery codes -----------------------------------------------------

    # `n` single-use recovery codes, "xxxxx-xxxxx" (lowercase letters and digits).
    #: (?Integer) -> Array[String]
    def self.recovery_codes(n = 10)
      out = [""]
      out.pop
      chars = "abcdefghijkmnpqrstuvwxyz23456789"
      n.times do
        c = +""
        10.times do |i|
          c << "-" if i == 5
          c << chars[SecureRandom.random_number(chars.length)].to_s
        end
        out << c
      end
      out
    end

    # What to store: the SHA-256 of each code, space-separated.
    #: (Array[String]) -> String
    def self.digest_codes(codes)
      codes.map { |c| Digest::SHA256.hexdigest(TOTP.normalize_code(c)) }.join(" ")
    end

    # Spends a recovery code: the stored digests without the one that
    # matched, or nil when none did.
    #: (String, String) -> String?
    def self.use_recovery_code(stored, code)
      d = Digest::SHA256.hexdigest(TOTP.normalize_code(code))
      list = stored.to_s.split(" ")
      hit = -1
      list.each_with_index { |x, i| hit = i if hit < 0 && Facet.secure_compare(x, d) }
      return nil if hit < 0
      list.delete_at(hit)
      list.join(" ")
    end

    #: (String) -> Integer
    def self.remaining_codes(stored)
      stored.to_s.split(" ").size
    end

    #: (String) -> String
    def self.normalize_code(c)
      s = c.to_s.strip.downcase.delete(" ")
      s.length == 10 && !s.include?("-") ? s[0, 5].to_s + "-" + s[5, 5].to_s : s
    end
  end
end
