# Facet::Base64 -- RFC 4648 Base64 in Ruby (no package): the standard and
# the URL-safe alphabets, with or without padding, strict and lenient
# decoding. The API is the base64 gem's, so framework code reads the same:
#
#   Base64.strict_encode64(bytes)                     # "AAEC..." (no newlines)
#   Base64.strict_decode64(text)                      # ArgumentError if malformed
#   Base64.urlsafe_encode64(bytes, padding: false)    # "-_" alphabet
#   Base64.urlsafe_decode64(text)                     # padding optional
#   Base64.decode64(text)                             # lenient: skips what is not Base64
#
# Encoding and decoding walk the bytes once; the result is binary
# (ASCII-8BIT) for decode and US-ASCII-compatible text for encode.
module Facet
  module Base64
    STD = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

    # Byte -> 6-bit value (-1: not in the alphabet), per alphabet.
    #: (String) -> Array[Integer]
    def self.table(alpha)
      t = [-1] * 256
      i = 0
      while i < 64
        t[alpha.getbyte(i)] = i
        i += 1
      end
      t
    end

    DEC_STD = Base64.table(STD)
    DEC_URL = Base64.table(URL)

    #: (String, String, bool) -> String
    def self.encode(bin, alpha, pad)
      n = bin.bytesize
      out = String.new(capacity: (n + 2) / 3 * 4)
      i = 0
      full = n - n % 3
      while i < full
        v = (bin.getbyte(i) << 16) | (bin.getbyte(i + 1) << 8) | bin.getbyte(i + 2)
        out << alpha.getbyte((v >> 18) & 63) << alpha.getbyte((v >> 12) & 63)
        out << alpha.getbyte((v >> 6) & 63) << alpha.getbyte(v & 63)
        i += 3
      end
      rest = n - full
      if rest == 1
        v = bin.getbyte(i) << 16
        out << alpha.getbyte((v >> 18) & 63) << alpha.getbyte((v >> 12) & 63)
        out << "==" if pad
      elsif rest == 2
        v = (bin.getbyte(i) << 16) | (bin.getbyte(i + 1) << 8)
        out << alpha.getbyte((v >> 18) & 63) << alpha.getbyte((v >> 12) & 63) << alpha.getbyte((v >> 6) & 63)
        out << "=" if pad
      end
      out
    end

    # Strict decoding: every byte in the alphabet, padding only at the end
    # and only where it belongs (`need_pad`: the length must then be a
    # multiple of 4), unused trailing bits zero. nil when malformed.
    #: (String, Array[Integer], bool) -> String?
    def self.decode(s, dec, need_pad)
      n = s.bytesize
      # strip the padding (at most two '=')
      e = n
      pads = 0
      while e > 0 && s.getbyte(e - 1) == 61 && pads < 2
        e -= 1
        pads += 1
      end
      return nil if need_pad && n % 4 != 0
      return nil if pads > 0 && n % 4 != 0
      rem = e % 4
      return nil if rem == 1
      return nil if pads > 0 && (4 - rem) % 4 != pads
      out = "".b
      i = 0
      full = e - rem
      while i < full
        a = dec[s.getbyte(i)]
        b = dec[s.getbyte(i + 1)]
        c = dec[s.getbyte(i + 2)]
        d = dec[s.getbyte(i + 3)]
        return nil if (a | b | c | d) < 0
        v = (a << 18) | (b << 12) | (c << 6) | d
        out << ((v >> 16) & 255) << ((v >> 8) & 255) << (v & 255)
        i += 4
      end
      if rem == 2
        a = dec[s.getbyte(i)]
        b = dec[s.getbyte(i + 1)]
        return nil if (a | b) < 0 || (b & 15) != 0
        out << (((a << 2) | (b >> 4)) & 255)
      elsif rem == 3
        a = dec[s.getbyte(i)]
        b = dec[s.getbyte(i + 1)]
        c = dec[s.getbyte(i + 2)]
        return nil if (a | b | c) < 0 || (c & 3) != 0
        v = (a << 18) | (b << 12) | (c << 6)
        out << ((v >> 16) & 255) << ((v >> 8) & 255)
      end
      out
    end

    #: (String) -> String
    def self.strict_encode64(bin)
      Base64.encode(bin, STD, true)
    end

    # The base64 gem's encode64: lines of 60 characters, each ending "\n".
    #: (String) -> String
    def self.encode64(bin)
      s = Base64.encode(bin, STD, true)
      out = +""
      i = 0
      while i < s.bytesize
        out << s.byteslice(i, 60).to_s << "\n"
        i += 60
      end
      out
    end

    #: (String) -> String
    def self.strict_decode64(s)
      r = Base64.decode(s, DEC_STD, true)
      raise ArgumentError, "invalid base64" if r.nil?
      r
    end

    #: (String, ?padding: bool) -> String
    def self.urlsafe_encode64(bin, padding: true)
      Base64.encode(bin, URL, padding)
    end

    # As the gem: the padding may be left out; "+/" are taken too.
    #: (String) -> String
    def self.urlsafe_decode64(s)
      r = Base64.decode(s, DEC_URL, false)
      if r.nil? && (s.include?("+") || s.include?("/"))
        r = Base64.decode(s.tr("+/", "-_"), DEC_URL, false)
      end
      raise ArgumentError, "invalid base64" if r.nil?
      r
    end

    # Lenient (the gem's decode64, i.e. unpack("m")): bytes outside the
    # alphabet are skipped, decoding stops at the first '='.
    #: (String) -> String
    def self.decode64(s)
      out = "".b
      v = 0
      k = 0
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i)
        i += 1
        break if c == 61
        d = DEC_STD[c]
        next if d < 0
        v = ((v << 6) | d) & 0xffffff
        k += 1
        if k == 4
          out << ((v >> 16) & 255) << ((v >> 8) & 255) << (v & 255)
          v = 0
          k = 0
        end
      end
      if k == 2
        out << ((v >> 4) & 255)
      elsif k == 3
        out << ((v >> 10) & 255) << ((v >> 2) & 255)
      end
      out
    end
  end
end
