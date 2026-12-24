# Facet::JSON -- RFC 8259 JSON, parser and generator, in Ruby.
#
#   JSON.parse('{"a":[1,2.5,"x",true,null]}')  # => {"a"=>[1, 2.5, "x", true, nil]}
#   JSON.generate({ "a" => [1, nil] })          # => '{"a":[1,null]}'
#   JSON.pretty_generate(obj)
#
# The behaviour is the json gem's (2.18) defaults, which is what the
# framework and its tests were written against:
#
# * parse: objects become Hash[String, untyped], arrays Array, numbers
#   Integer (arbitrary size) or Float, strings UTF-8. Any JSON value may
#   be the document. `\uXXXX` escapes and surrogate pairs are decoded; a
#   high surrogate without its low half, an unknown escape, a raw control
#   character, a leading zero, a trailing comma, NaN/Infinity and nesting
#   deeper than 100 raise ParserError (NestingError for the depth). `/* */`
#   and `//` comments between tokens are skipped, as json 2.18 does.
# * generate: Hash keys are written as Strings (`to_s`), Symbols and other
#   objects as their text, except that an object with its own `to_json`
#   (a record, a relation, an errors list) writes itself. Strings are
#   escaped by Facet::Escape (quote, backslash and control characters;
#   UTF-8 raw) and must be valid UTF-8; NaN and Infinity raise
#   GeneratorError; nesting deeper than 100 raises NestingError.
#
# Inside `module Facet` the bare name `JSON` is this module; lib/facet.rb
# also makes it the top-level `JSON` for application code.
require_relative "../view/escape"

module Facet
  module JSON
    class JSONError < StandardError; end
    class ParserError < JSONError; end
    class NestingError < ParserError; end
    class GeneratorError < JSONError; end

    MAX_NESTING = 100
    # A number token longer than this is refused: Integer accumulation is
    # quadratic in the digit count (an 8 MB body of digits held a worker
    # for minutes), and no real number needs it (Python caps at 4300 too).
    MAX_NUMBER_LENGTH = 4300
    # JSON from clients (JSON.parse_untrusted: request bodies, WebSocket
    # messages): at most this many members per object, and in all. Spinel's
    # String hash is not seeded, so colliding keys are easy to make and
    # each one costs a walk of the whole cluster (hash flooding).
    UNTRUSTED_MAX_OBJECT_KEYS = (ENV["FACET_MAX_PARAMS"] || "1000").to_i
    UNTRUSTED_MAX_KEYS = (ENV["FACET_MAX_JSON_KEYS"] || "10000").to_i

    # ---- parsing --------------------------------------------------------------

    # A recursive-descent parser over the source's bytes. Each reader takes
    # the index where its value starts and leaves the index just past it in
    # @i; positions otherwise live in locals. A read past the end gives 0
    # (`getbyte(i).to_i`), which no token starts with, so the end of input
    # needs no separate test in the loops.
    class Parser
      # @rbs @s: String
      # @rbs @i: Integer
      # @rbs @n: Integer

      # @rbs @max_obj: Integer
      # @rbs @keys_left: Integer

      # max_obj / max_keys: member limits per object and in all (0: none).
      #: (String, ?Integer, ?Integer) -> void
      def initialize(source, max_obj = 0, max_keys = 0)
        @s = source
        @i = 0
        @n = source.bytesize
        @max_obj = max_obj
        @keys_left = max_keys > 0 ? max_keys : -1
      end

      #: () -> untyped
      def parse
        i = ws(0)
        raise ParserError, "unexpected end of input" if i >= @n
        v = value(i, 0)
        i = ws(@i)
        fail_at(i, "unexpected character") if i < @n
        v
      end

      # Raises ParserError naming the line and column of byte i, as the
      # gem does.
      #: (Integer, String) -> void
      def fail_at(i, what)
        @i = i
        raise ParserError, "unexpected end of input" if i >= @n
        line = 1
        col = 1
        k = 0
        while k < i
          if @s.getbyte(k) == 10
            line += 1
            col = 1
          else
            col += 1
          end
          k += 1
        end
        near = @s.byteslice(i, 32).to_s.dup.force_encoding(Encoding::UTF_8)
        near = near.scrub("?") unless near.valid_encoding?
        raise ParserError, "#{what}: '#{near}' at line #{line} column #{col}"
      end

      # The first index at or after i that is not whitespace or a comment.
      #: (Integer) -> Integer
      def ws(i)
        s = @s
        n = @n
        while i < n
          c = s.getbyte(i).to_i
          if c == 32 || c == 10 || c == 13 || c == 9
            i += 1
          elsif c == 47 # '/'
            i = comment(i)
          else
            break
          end
        end
        i
      end

      #: (Integer) -> Integer
      def comment(i)
        s = @s
        n = @n
        c = s.getbyte(i + 1).to_i
        if c == 42 # /* ... */
          k = i + 2
          while k + 1 < n
            return k + 2 if s.getbyte(k) == 42 && s.getbyte(k + 1) == 47
            k += 1
          end
          @i = n
          raise ParserError, "unterminated comment, expected closing '*/'"
        elsif c == 47 # // ... end of line
          k = i + 2
          k += 1 while k < n && s.getbyte(k) != 10
          return k
        end
        fail_at(i, "unexpected character")
        i
      end

      # The value at i (not whitespace).
      #: (Integer, Integer) -> untyped
      def value(i, depth)
        c = @s.getbyte(i).to_i
        if c == 34 # "
          string(i)
        elsif c == 123 # {
          object(i, depth + 1)
        elsif c == 91 # [
          array(i, depth + 1)
        elsif c == 45 || (c >= 48 && c <= 57)
          number(i)
        elsif c == 116 && literal?(i, "true")
          @i = i + 4
          true
        elsif c == 102 && literal?(i, "false")
          @i = i + 5
          false
        elsif c == 110 && literal?(i, "null")
          @i = i + 4
          nil
        else
          fail_at(i, "unexpected character")
          nil
        end
      end

      #: (Integer, String) -> bool
      def literal?(i, word)
        k = word.bytesize
        return false if i + k > @n
        j = 0
        while j < k
          return false unless @s.getbyte(i + j) == word.getbyte(j)
          j += 1
        end
        true
      end

      #: (Integer, Integer) -> Hash[String, untyped]
      def object(i, depth)
        raise NestingError, "nesting of #{depth} is too deep" if depth > MAX_NESTING
        s = @s
        h = JSON.new_object
        i += 1
        c = s.getbyte(i).to_i
        if c <= 32 || c == 47
          i = ws(i)
          c = s.getbyte(i).to_i
        end
        if c == 125 # }
          @i = i + 1
          return h
        end
        members = 0
        while true
          fail_at(i, "expected object key") unless c == 34
          if @max_obj > 0
            members += 1
            fail_at(i, "too many object members (limit #{@max_obj})") if members > @max_obj
            @keys_left -= 1
            fail_at(i, "too many object members in the document") if @keys_left == 0
          end
          k = string(i)
          i = @i
          c = s.getbyte(i).to_i
          if c != 58
            i = ws(i)
            c = s.getbyte(i).to_i
            fail_at(i, "expected ':' after object key") unless c == 58
          end
          i += 1
          c = s.getbyte(i).to_i
          if c <= 32 || c == 47
            i = ws(i)
            fail_at(i, "unexpected end of input") if i >= @n
          end
          h[k] = value(i, depth)
          i = @i
          c = s.getbyte(i).to_i
          if c <= 32 || c == 47
            i = ws(i)
            c = s.getbyte(i).to_i
          end
          if c == 44 # ,
            i += 1
            c = s.getbyte(i).to_i
            if c <= 32 || c == 47
              i = ws(i)
              c = s.getbyte(i).to_i
            end
            next
          end
          fail_at(i, "expected ',' or '}' after object value") unless c == 125
          @i = i + 1
          return h
        end
      end

      #: (Integer, Integer) -> Array[untyped]
      def array(i, depth)
        raise NestingError, "nesting of #{depth} is too deep" if depth > MAX_NESTING
        s = @s
        a = JSON.new_array
        i += 1
        c = s.getbyte(i).to_i
        if c <= 32 || c == 47
          i = ws(i)
          c = s.getbyte(i).to_i
        end
        if c == 93 # ]
          @i = i + 1
          return a
        end
        while true
          fail_at(i, "unexpected end of input") if i >= @n
          a << value(i, depth)
          i = @i
          c = s.getbyte(i).to_i
          if c <= 32 || c == 47
            i = ws(i)
            c = s.getbyte(i).to_i
          end
          if c == 44
            i += 1
            c = s.getbyte(i).to_i
            if c <= 32 || c == 47
              i = ws(i)
              c = s.getbyte(i).to_i
            end
            fail_at(i, "unexpected character") if c == 93 # a trailing comma
            next
          end
          fail_at(i, "expected ',' or ']' after array value") unless c == 93
          @i = i + 1
          return a
        end
      end

      # The string literal whose opening quote is at i.
      #: (Integer) -> String
      def string(i)
        s = @s
        n = @n
        start = i + 1
        j = start
        c = 0
        while j < n
          c = s.getbyte(j).to_i
          break if c == 34 || c == 92 || c < 32
          j += 1
        end
        if j < n && c == 34
          @i = j + 1
          return s.byteslice(start, j - start).to_s.force_encoding(Encoding::UTF_8)
        end
        fail_at(j, "unexpected end of input") if j >= n
        fail_at(j, "invalid ASCII control character in string") if c < 32
        string_escaped(start, j)
      end

      # The rest of a string with escapes: [start, i) has none, i is a
      # backslash.
      #: (Integer, Integer) -> String
      def string_escaped(start, i)
        s = @s
        n = @n
        out = s.byteslice(start, i - start).to_s.force_encoding(Encoding::UTF_8)
        while true
          fail_at(i, "unexpected end of input") if i >= n
          c = s.getbyte(i).to_i
          if c == 34
            @i = i + 1
            return out
          elsif c < 32
            fail_at(i, "invalid ASCII control character in string")
          elsif c != 92
            # a run up to the next quote, backslash or control character
            j = i + 1
            while j < n
              d = s.getbyte(j).to_i
              break if d == 34 || d == 92 || d < 32
              j += 1
            end
            out << s.byteslice(i, j - i).to_s.force_encoding(Encoding::UTF_8)
            i = j
            next
          end
          e = s.getbyte(i + 1).to_i
          if e == 34 then out << "\""
          elsif e == 92 then out << "\\"
          elsif e == 47 then out << "/"
          elsif e == 110 then out << "\n"
          elsif e == 116 then out << "\t"
          elsif e == 114 then out << "\r"
          elsif e == 98 then out << "\b"
          elsif e == 102 then out << "\f"
          elsif e == 117 # \uXXXX
            cp = hex4(i + 2)
            i += 6
            if cp >= 0xD800 && cp <= 0xDBFF
              fail_at(i, "incomplete surrogate pair") unless s.getbyte(i) == 92 && s.getbyte(i + 1) == 117
              lo = hex4(i + 2)
              fail_at(i, "invalid surrogate pair") unless lo >= 0xDC00 && lo <= 0xDFFF
              cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
              i += 6
            end
            out << JSON.utf8(cp)
            next
          elsif i + 1 >= n
            fail_at(n, "unexpected end of input")
          else
            fail_at(i, "invalid escape character in string")
          end
          i += 2
        end
      end

      # Four hex digits at i.
      #: (Integer) -> Integer
      def hex4(i)
        fail_at(i, "incomplete unicode character escape sequence") if i + 4 > @n
        v = 0
        k = 0
        while k < 4
          c = @s.getbyte(i + k).to_i
          d = if c >= 48 && c <= 57 then c - 48
              elsif c >= 97 && c <= 102 then c - 87
              elsif c >= 65 && c <= 70 then c - 55
              else -1
              end
          fail_at(i, "incomplete unicode character escape sequence") if d < 0
          v = (v << 4) | d
          k += 1
        end
        v
      end

      # -?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)? at i.
      #: (Integer) -> untyped
      def number(i)
        s = @s
        start = i
        neg = s.getbyte(i) == 45
        i += 1 if neg
        ds = i
        c = s.getbyte(i).to_i
        while c >= 48 && c <= 57
          i += 1
          c = s.getbyte(i).to_i
        end
        nd = i - ds
        fail_at(start, "unexpected character") if nd == 0 || (nd > 1 && s.getbyte(ds) == 48)
        fail_at(start, "number too long") if nd > MAX_NUMBER_LENGTH
        if c == 46 || c == 101 || c == 69 # . e E
          if c == 46
            i += 1
            fs = i
            c = s.getbyte(i).to_i
            while c >= 48 && c <= 57
              i += 1
              c = s.getbyte(i).to_i
            end
            fail_at(start, "unexpected character") if i == fs
          end
          if c == 101 || c == 69
            i += 1
            c = s.getbyte(i).to_i
            if c == 43 || c == 45
              i += 1
              c = s.getbyte(i).to_i
            end
            es = i
            while c >= 48 && c <= 57
              i += 1
              c = s.getbyte(i).to_i
            end
            fail_at(start, "unexpected character") if i == es
          end
          @i = i
          fail_at(start, "number too long") if i - start > MAX_NUMBER_LENGTH
          return s.byteslice(start, i - start).to_s.to_f
        end
        @i = i
        if nd < 19 || (nd == 19 && JSON.fits_int64?(s, ds, neg))
          JSON.small_int(s, ds, i, neg)
        else
          JSON.big_int(s, ds, i, neg)
        end
      end
    end

    # A fresh Hash of the type a parsed object has.
    #: () -> Hash[String, untyped]
    def self.new_object
      {}
    end

    #: () -> Array[untyped]
    def self.new_array
      []
    end

    # The value of the decimal digits [ds, e) of s, which fit in 64 bits
    # (at most 19). The first 18 accumulate under a literal bound, which
    # keeps v a machine Integer (Spinel widens a value grown v * 10 + d
    # under a run-time bound to a Bignum); a 19th is added on its own.
    #: (String, Integer, Integer, bool) -> Integer
    def self.small_int(s, ds, e, neg)
      v = 0
      k = 0
      n = e - ds
      while k < 18
        break if k >= n
        v = v * 10 + (s.getbyte(ds + k).to_i - 48)
        k += 1
      end
      if n == 19
        d = s.getbyte(ds + 18).to_i - 48
        return neg ? -(v * 10) - d : v * 10 + d
      end
      neg ? -v : v
    end

    INT64_MAX_DIGITS = "9223372036854775807"

    # Do the 19 digits at ds fit in 64 bits (-2**63 .. 2**63 - 1)?
    # Same-length digit strings compare as numbers.
    #: (String, Integer, bool) -> bool
    def self.fits_int64?(s, ds, neg)
      k = 0
      while k < 19
        a = s.getbyte(ds + k).to_i
        b = INT64_MAX_DIGITS.getbyte(k).to_i
        b += 1 if neg && k == 18
        return a < b if a != b
        k += 1
      end
      true
    end

    BIG = 18_446_744_073_709_551_616 # 2**64: makes big_int's accumulator a Bignum

    # 19 or more digits: an arbitrary-size Integer.
    #: (String, Integer, Integer, bool) -> untyped
    def self.big_int(s, ds, e, neg)
      v = BIG - BIG
      k = ds
      while k < e
        v = v * 10 + (s.getbyte(k) - 48)
        k += 1
      end
      neg ? -v : v
    end

    # Code point cp as UTF-8 (a lone low surrogate as its three bytes,
    # as the gem writes it).
    #: (Integer) -> String
    def self.utf8(cp)
      b = "".b
      if cp < 0x80
        b << cp
      elsif cp < 0x800
        b << (0xC0 | (cp >> 6)) << (0x80 | (cp & 0x3F))
      elsif cp < 0x10000
        b << (0xE0 | (cp >> 12)) << (0x80 | ((cp >> 6) & 0x3F)) << (0x80 | (cp & 0x3F))
      else
        b << (0xF0 | (cp >> 18)) << (0x80 | ((cp >> 12) & 0x3F)) << (0x80 | ((cp >> 6) & 0x3F)) << (0x80 | (cp & 0x3F))
      end
      b.force_encoding(Encoding::UTF_8)
    end

    #: (String, ?untyped) -> untyped
    def self.parse(source, opts = nil)
      Parser.new(source.to_s).parse
    end

    # JSON from a client: as parse, with member limits (see
    # UNTRUSTED_MAX_KEYS) against hash flooding.
    #: (String) -> untyped
    def self.parse_untrusted(source)
      Parser.new(source.to_s, UNTRUSTED_MAX_OBJECT_KEYS, UNTRUSTED_MAX_KEYS).parse
    end

    # ---- generating -----------------------------------------------------------

    #: (untyped, ?untyped) -> String
    def self.generate(obj, opts = nil)
      out = JSON.buffer
      JSON.emit(out, obj, 0)
      out
    end

    # A fresh UTF-8 output String with room for a small document (one
    # allocation instead of growing step by step).
    #: () -> String
    def self.buffer
      out = +""
      Escape.facet_reserve(out, 120) unless Native::INTERPRETED # an interpreter passes no String to C
      out
    end

    # s as a JSON string literal, in Ruby (Escape.json_str_into's fallback,
    # and its whole job under an interpreter).
    #: (String) -> String
    # JSON.escape_html_entities = false: < > & and U+2028/U+2029 go out
    # raw (Rails' ActiveSupport.escape_html_entities_in_json = false), for
    # an API whose JSON is never embedded in HTML. On by default.
    #: (bool) -> void
    def self.escape_html_entities=(on)
      RAW_HTML[0] = on ? false : true
      Escape.facet_json_set_html_safe(on ? 1 : 0) unless Native::INTERPRETED
      nil
    end

    def self.escape_html_entities?
      !RAW_HTML[0]
    end

    def self.quote(s)
      out = +"\""
      n = s.bytesize
      from = 0
      i = 0
      while i < n
        c = s.getbyte(i).to_i
        if c == 34 || c == 92 || c < 32 || ((c == 60 || c == 62 || c == 38) && !RAW_HTML[0])
          # (< > & as \u00XX: JSON stays safe inside <script>, as Rails' to_json)
          out << s.byteslice(from, i - from).to_s.force_encoding(Encoding::UTF_8) if i > from
          out << (c == 34 ? "\\\"" : c == 92 ? "\\\\" : c == 10 ? "\\n" : c == 13 ? "\\r" : c == 9 ? "\\t" :
                  c == 8 ? "\\b" : c == 12 ? "\\f" : "\\u00" + HEX[c >> 4].to_s + HEX[c & 15].to_s)
          from = i + 1
        elsif c == 0xE2 && !RAW_HTML[0] && s.getbyte(i + 1) == 0x80 && (s.getbyte(i + 2) == 0xA8 || s.getbyte(i + 2) == 0xA9)
          out << s.byteslice(from, i - from).to_s.force_encoding(Encoding::UTF_8) if i > from
          out << (s.getbyte(i + 2) == 0xA8 ? "\\u2028" : "\\u2029")
          i += 2
          from = i + 1
        end
        i += 1
      end
      out << s.byteslice(from, n - from).to_s.force_encoding(Encoding::UTF_8) if n > from
      out << "\""
    end

    HEX = "0123456789abcdef"
    # [true] once JSON.escape_html_entities = false
    RAW_HTML = [false]

    #: (untyped, ?untyped) -> String
    def self.dump(obj, opts = nil)
      JSON.generate(obj)
    end

    # A value inside a container: Strings and Integers without the call
    # to emit.
    #: (String, untyped, Integer) -> void
    def self.value_into(out, x, depth)
      if x.is_a?(String)
        JSON.string_into(out, x)
      elsif x.is_a?(Integer) && x.bit_length < 63
        Escape.int_into(out, x)
      else
        JSON.emit(out, x, depth)
      end
      nil
    end

    #: (String, untyped, Integer) -> void
    def self.emit(out, v, depth)
      if v.is_a?(String)
        JSON.string_into(out, v)
      elsif v.is_a?(Integer)
        if v.bit_length < 63
          Escape.int_into(out, v)
        else
          out << v.to_s
        end
      elsif v.is_a?(Hash)
        d = depth + 1
        raise NestingError, "nesting of #{d} is too deep" if d > MAX_NESTING
        out << "{"
        first = true
        v.each_pair do |k, x|
          out << "," unless first
          first = false
          JSON.string_into(out, JSON.key_text(k))
          out << ":"
          JSON.value_into(out, x, d)
        end
        out << "}"
      elsif v.is_a?(Array)
        d = depth + 1
        raise NestingError, "nesting of #{d} is too deep" if d > MAX_NESTING
        out << "["
        i = 0
        n = v.size
        while i < n
          out << "," if i > 0
          JSON.emit(out, v[i], d)
          i += 1
        end
        out << "]"
      elsif v.nil?
        out << "null"
      elsif v == true
        out << "true"
      elsif v == false
        out << "false"
      elsif v.is_a?(Float)
        raise GeneratorError, "#{v} not allowed in JSON" unless v.finite?
        out << v.to_s
      elsif v.is_a?(Symbol)
        JSON.string_into(out, v.name)
      elsif v.respond_to?(:to_json)
        out << v.to_json.to_s
      else
        JSON.string_into(out, v.to_s)
      end
      nil
    end

    # A Hash key as text (a Symbol's own frozen name: no allocation).
    #: (untyped) -> String
    def self.key_text(k)
      return k if k.is_a?(String)
      return k.name if k.is_a?(Symbol)
      k.to_s
    end

    # A JSON string literal; the bytes must be UTF-8 (a binary String is
    # taken when its bytes are).
    #: (String, String) -> void
    def self.string_into(out, s)
      unless s.ascii_only?
        ok = if s.encoding == Encoding::UTF_8
               s.valid_encoding?
             else
               s.dup.force_encoding(Encoding::UTF_8).valid_encoding?
             end
        raise GeneratorError, "source sequence is illegal/malformed utf-8" unless ok
      end
      Escape.json_str_into(out, s)
      nil
    end

    # Two-space indentation, "key": value, as the gem's pretty_generate.
    #: (untyped, ?untyped) -> String
    def self.pretty_generate(obj, opts = nil)
      out = +""
      JSON.pretty_emit(out, obj, 0)
      out
    end

    #: (String, untyped, Integer) -> void
    def self.pretty_emit(out, v, depth)
      if v.is_a?(Hash)
        if v.empty?
          out << "{}"
          return nil
        end
        d = depth + 1
        raise NestingError, "nesting of #{d} is too deep" if d > MAX_NESTING
        out << "{\n"
        first = true
        v.each do |k, x|
          out << ",\n" unless first
          first = false
          out << ("  " * d)
          JSON.string_into(out, JSON.key_text(k))
          out << ": "
          JSON.pretty_emit(out, x, d)
        end
        out << "\n" << ("  " * depth) << "}"
      elsif v.is_a?(Array)
        if v.empty?
          out << "[]"
          return nil
        end
        d = depth + 1
        raise NestingError, "nesting of #{d} is too deep" if d > MAX_NESTING
        out << "[\n"
        i = 0
        while i < v.size
          out << ",\n" if i > 0
          out << ("  " * d)
          JSON.pretty_emit(out, v[i], d)
          i += 1
        end
        out << "\n" << ("  " * depth) << "]"
      else
        JSON.emit(out, v, depth)
      end
      nil
    end
  end
end
