# Rusp::Highlight -- syntax highlighting of code, on the server.
#
#   Rusp::Highlight.html("puts :hi", "ruby")
#   # => "puts <span class=\"tok-sym\">:hi</span>"
#   <%= highlight(code, :ruby) %>              # in a view (a SafeString)
#
# Rusp::Markdown highlights its fenced code blocks with it (```ruby).
#
# Languages: ruby (rb), erb (html.erb), javascript (js, mjs, jsx) and
# typescript (ts, tsx), shell (sh, bash, zsh, console), sql, yaml (yml),
# json, html (xml, svg) and css. Any other name comes back escaped, with no
# markup. Tokens are spans with short classes for a stylesheet to colour:
#
#   tok-kw keyword        tok-str string, regexp   tok-com comment
#   tok-num number        tok-sym symbol, hash key tok-const constant
#   tok-var @ivar, $var   tok-fn function name     tok-op operator
#   tok-tag HTML tag, ERB delimiter                tok-attr attribute, key
#
# Safety: the input is never markup. Every byte of it is HTML-escaped and
# lands in the output exactly once, inside or between spans; the only tags
# written are these spans, with these class names. (test/unit/highlight_test.rb
# checks that for random and hostile input in every language.)
#
# Speed: one forward pass over the bytes per language, no regexps, so no
# backtracking; a construct left open (a string, a comment, an
# interpolation) runs to the end of the code instead of being searched for
# again. Heredocs, %-literals and the regexp-or-division question are
# decided by simple rules, as an editor does: good on real code, never
# wrong in a way that could break the page.
module Rusp
  module Highlight
    LANGUAGES = {
      "ruby" => "ruby", "rb" => "ruby", "erb" => "erb", "html.erb" => "erb", "rhtml" => "erb",
      "javascript" => "js", "js" => "js", "mjs" => "js", "jsx" => "js", "typescript" => "js", "ts" => "js", "tsx" => "js",
      "sh" => "sh", "bash" => "sh", "shell" => "sh", "zsh" => "sh", "console" => "sh",
      "sql" => "sql", "yaml" => "yaml", "yml" => "yaml", "json" => "json",
      "html" => "html", "xml" => "html", "svg" => "html", "css" => "css"
    }

    RUBY_KEYWORDS = {}
    %w[BEGIN END alias and begin break case class def defined? do else elsif end ensure false for if in module next nil not
       or redo rescue retry return self super then true undef unless until when while yield __method__ __FILE__ __LINE__
       require require_relative include extend private protected public attr_reader attr_writer attr_accessor
       raise loop lambda proc].each { |w| RUBY_KEYWORDS[w] = true }
    # Keywords after which an expression starts (so "/" opens a regexp).
    RUBY_VALUE_WORDS = {}
    %w[end self true false nil __method__ __FILE__ __LINE__].each { |w| RUBY_VALUE_WORDS[w] = true }

    JS_KEYWORDS = {}
    %w[break case catch class const continue debugger default delete do else export extends finally for function if import in
       instanceof let new return super switch this throw try typeof var void while with yield async await of static get set
       true false null undefined NaN Infinity from as interface type enum implements declare readonly private protected
       public abstract namespace keyof unknown never any string number boolean].each { |w| JS_KEYWORDS[w] = true }
    JS_VALUE_WORDS = {}
    %w[this super true false null undefined NaN Infinity].each { |w| JS_VALUE_WORDS[w] = true }

    SH_KEYWORDS = {}
    %w[if then else elif fi for while until do done case esac in function select time return local export readonly
       declare unset set shift source alias exit break continue].each { |w| SH_KEYWORDS[w] = true }

    SQL_KEYWORDS = {}
    %w[select from where and or not insert into values update set delete create table index view drop alter add column
       primary key foreign references unique null default join left right inner outer full cross on as order by group having
       limit offset distinct union all exists in is like between case when then else end begin commit rollback transaction
       returning with recursive integer text real blob varchar boolean timestamp date if constraint check cascade asc desc
       pragma vacuum explain conflict do nothing replace trigger].each { |w| SQL_KEYWORDS[w] = true }

    YAML_WORDS = {}
    %w[true false yes no on off null ~ True False TRUE FALSE Null NULL].each { |w| YAML_WORDS[w] = true }

    # The canonical language for a name, "" when there is none.
    #: (String) -> String
    def self.language(name)
      l = LANGUAGES[name.to_s.downcase]
      l.nil? ? "" : l
    end

    #: (String, untyped) -> String
    def self.html(code, lang)
      s = code.to_s
      l = Highlight.language(lang.to_s)
      out = +""
      if l.empty?
        Highlight.escape_into(out, s, 0, s.bytesize)
        return out
      end
      Scanner.new(s, out).run(l)
      out
    end

    # s[from...to] HTML-escaped onto out.
    #: (String, String, Integer, Integer) -> void
    def self.escape_into(out, s, from, to)
      i = from
      start = from
      while i < to
        b = s.getbyte(i)
        if b == 38 || b == 60 || b == 62 || b == 34 || b == 39
          out << s.byteslice(start, i - start).to_s if i > start
          out << (b == 38 ? "&amp;" : b == 60 ? "&lt;" : b == 62 ? "&gt;" : b == 34 ? "&quot;" : "&#39;")
          start = i + 1
        end
        i += 1
      end
      out << s.byteslice(start, to - start).to_s if to > start
      nil
    end

    class Scanner
      #: (String, String) -> void
      def initialize(s, out)
        @s = s
        @n = s.bytesize
        @out = out
      end

      #: (String) -> void
      def run(lang)
        case lang
        when "ruby" then ruby(0, @n)
        when "erb" then markup(0, @n, true)
        when "html" then markup(0, @n, false)
        when "js" then js(0, @n)
        when "sh" then sh(0, @n)
        when "sql" then sql(0, @n)
        when "yaml" then yaml(0, @n)
        when "json" then json(0, @n)
        when "css" then css(0, @n)
        else text(0, @n)
        end
      end

      private

      # ---- output -------------------------------------------------------------------

      #: (Integer, Integer) -> void
      def text(a, b)
        Highlight.escape_into(@out, @s, a, b) if b > a
      end

      #: (String, Integer, Integer) -> void
      def tok(cls, a, b)
        return if b <= a
        @out << "<span class=\"" << cls << "\">"
        Highlight.escape_into(@out, @s, a, b)
        @out << "</span>"
      end

      # ---- bytes ----------------------------------------------------------------------

      #: (Integer) -> Integer
      def at(i)
        i >= 0 && i < @n ? @s.getbyte(i).to_i : -1
      end

      #: (Integer) -> bool
      def ident_start?(c)
        (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c == 95 || c >= 128
      end

      #: (Integer) -> bool
      def ident?(c)
        ident_start?(c) || (c >= 48 && c <= 57)
      end

      #: (Integer) -> bool
      def digit?(c)
        c >= 48 && c <= 57
      end

      #: (Integer) -> bool
      def upper?(c)
        c >= 65 && c <= 90
      end

      #: (Integer) -> bool
      def space?(c)
        c == 32 || c == 9 || c == 13
      end

      #: (Integer) -> bool
      def op_char?(c)
        c == 61 || c == 43 || c == 45 || c == 42 || c == 47 || c == 37 || c == 60 || c == 62 || c == 33 ||
          c == 38 || c == 124 || c == 94 || c == 126 || c == 63
      end

      # Are s[i...e] the bytes of a number (digits and ".", plus "_ - + e E :"
      # when loose: YAML's 1_000, 1e3, 12:30)?
      #: (Integer, Integer, bool) -> bool
      def numeric?(i, e, loose)
        j = i
        while j < e
          x = at(j)
          ok = digit?(x) || x == 46 || (loose && (x == 95 || x == 45 || x == 43 || x == 101 || x == 69 || x == 58))
          return false unless ok
          j += 1
        end
        true
      end

      # End of the identifier starting at i (before b).
      #: (Integer, Integer) -> Integer
      def ident_end(i, b)
        j = i
        j += 1 while j < b && ident?(at(j))
        j
      end

      # End of the line holding i (the index of its "\n", or b).
      #: (Integer, Integer) -> Integer
      def line_end(i, b)
        j = i
        j += 1 while j < b && at(j) != 10
        j
      end

      #: (Integer, Integer, String) -> bool
      def starts?(i, b, str)
        k = 0
        while k < str.bytesize
          return false if i + k >= b || at(i + k) != str.getbyte(k)
          k += 1
        end
        true
      end

      # Index of the first occurrence of str at or after i (before b), else b.
      #: (Integer, Integer, String) -> Integer
      def find(i, b, str)
        j = i
        while j < b
          return j if starts?(j, b, str)
          j += 1
        end
        b
      end

      # End of a number starting at i: digits, _, ., hex digits, exponents.
      #: (Integer, Integer) -> Integer
      def number_end(i, b)
        j = i + 1
        while j < b
          c = at(j)
          if ident?(c)
            j += 1
          elsif c == 46 && digit?(at(j + 1))
            j += 1
          elsif (c == 43 || c == 45) && (at(j - 1) == 101 || at(j - 1) == 69) && !(at(i) == 48 && (at(i + 1) == 120 || at(i + 1) == 88))
            j += 1
          else
            break
          end
        end
        j
      end

      # End of a quoted run starting at i (the quote q), escapes skipped,
      # stopping after the closing quote (or at b, or at a newline when
      # one_line).
      #: (Integer, Integer, Integer, bool) -> Integer
      def quoted_end(i, b, q, one_line)
        j = i + 1
        while j < b
          c = at(j)
          return j if one_line && c == 10
          if c == 92
            j += 2
            next
          end
          return j + 1 if c == q
          j += 1
        end
        b
      end

      # ---- Ruby -----------------------------------------------------------------------

      # The bracket that closes an opening one, else 0.
      #: (Integer) -> Integer
      def closer(c)
        c == 40 ? 41 : c == 91 ? 93 : c == 123 ? 125 : c == 60 ? 62 : 0
      end

      #: (Integer, Integer) -> void
      def ruby(a, b)
        i = a
        start = a
        expr = true # an expression may start here ("/" opens a regexp, "%w" a literal)
        want_def = false
        heredocs = [""]
        heredocs.pop
        line_start = true
        while i < b
          c = at(i)
          if c == 10
            i += 1
            line_start = true
            expr = true
            unless heredocs.empty?
              text(start, i)
              i = heredoc_bodies(heredocs, i, b)
              heredocs.clear
              start = i
            end
            next
          end
          if line_start && c == 61 && starts?(i, b, "=begin")
            text(start, i)
            e = find(i, b, "\n=end")
            e = e < b ? line_end(e + 1, b) : b
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          line_start = false if !space?(c)
          if space?(c)
            i += 1
            next
          end
          if c == 35 # comment
            text(start, i)
            e = line_end(i, b)
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 34 || c == 96 # "string" `command`, with #{interpolation}
            text(start, i)
            i = dq_string(i, b, c, c)
            start = i
            expr = false
            next
          end
          if c == 39
            text(start, i)
            e = quoted_end(i, b, 39, false)
            tok("tok-str", i, e)
            i = e
            start = i
            expr = false
            next
          end
          if c == 58 # :symbol, :"symbol", ::
            n1 = at(i + 1)
            if n1 == 58
              text(start, i)
              tok("tok-op", i, i + 2)
              i += 2
              start = i
              expr = true
              next
            end
            if ident_start?(n1) && (expr || i == a || space?(at(i - 1)) || at(i - 1) == 40 || at(i - 1) == 44 || at(i - 1) == 91 || at(i - 1) == 123)
              text(start, i)
              e = ident_end(i + 1, b)
              e += 1 if e < b && (at(e) == 63 || at(e) == 33 || at(e) == 61) && at(e + 1) != 61 && at(e + 1) != 62
              tok("tok-sym", i, e)
              i = e
              start = i
              expr = false
              next
            end
            if n1 == 34
              text(start, i)
              e = quoted_end(i + 1, b, 34, false)
              tok("tok-sym", i, e)
              i = e
              start = i
              expr = false
              next
            end
            text(start, i)
            tok("tok-op", i, i + 1)
            i += 1
            start = i
            expr = true
            next
          end
          if c == 64 || c == 36 # @ivar @@cvar $global
            j = i + 1
            j += 1 if c == 64 && at(j) == 64
            if ident_start?(at(j))
              text(start, i)
              e = ident_end(j, b)
              tok("tok-var", i, e)
              i = e
              start = i
              expr = false
              next
            end
            if c == 36 && j < b && (digit?(at(j)) || at(j) == 33 || at(j) == 64 || at(j) == 126 || at(j) == 48)
              text(start, i)
              tok("tok-var", i, j + 1)
              i = j + 1
              start = i
              expr = false
              next
            end
          end
          if digit?(c)
            text(start, i)
            e = number_end(i, b)
            tok("tok-num", i, e)
            i = e
            start = i
            expr = false
            next
          end
          if ident_start?(c)
            e = ident_end(i, b)
            e += 1 if e < b && (at(e) == 63 || at(e) == 33) && at(e + 1) != 61
            word = @s.byteslice(i, e - i).to_s
            # a hash key or keyword argument: "name: value"
            if at(e) == 58 && at(e + 1) != 58 && !want_def && at(i - 1) != 46
              text(start, i)
              tok("tok-sym", i, e + 1)
              i = e + 1
              start = i
              expr = true
              next
            end
            text(start, i)
            if want_def
              if word == "self" && at(e) == 46
                tok("tok-kw", i, e)
                tok("tok-op", e, e + 1)
                i = e + 1
                start = i
                next
              end
              tok("tok-fn", i, e)
              want_def = false
              expr = false
            elsif at(i - 1) != 46 && RUBY_KEYWORDS.key?(word)
              tok("tok-kw", i, e)
              want_def = word == "def"
              expr = !RUBY_VALUE_WORDS.key?(word)
            elsif upper?(c)
              tok("tok-const", i, e)
              expr = false
            elsif at(e) == 40
              tok("tok-fn", i, e)
              expr = true
            else
              text(i, e)
              # a method called with an argument after a space ("split /,/",
              # "puts %w[a]"), not an operator between spaces ("x / 2")
              expr = space?(at(e)) && !space?(at(e + 1)) && !space?(at(e + 2)) && at(e + 1) != 61 && at(e + 2) != 61
            end
            i = e
            start = i
            next
          end
          if want_def && op_char?(c) # def ==(other), def <=>(o), def [](k)
            text(start, i)
            e = i + 1
            e += 1 while e < b && (op_char?(at(e)) || at(e) == 91 || at(e) == 93) && at(e) != 40
            tok("tok-fn", i, e)
            want_def = false
            i = e
            start = i
            next
          end
          if c == 47 && expr # /regexp/flags
            text(start, i)
            e = quoted_end(i, b, 47, true)
            e = ident_end(e, b) if e < b && at(e - 1) == 47
            tok("tok-str", i, e)
            i = e
            start = i
            expr = false
            next
          end
          if c == 37 && expr # %w[...] %i(...) %q{...} %(...)
            kind = at(i + 1)
            j = i + 1
            j += 1 if kind == 119 || kind == 87 || kind == 105 || kind == 73 || kind == 113 || kind == 81 || kind == 114 || kind == 115
            open = at(j)
            if open == 40 || open == 91 || open == 123 || open == 60 || open == 124 || open == 33 || open == 47
              text(start, i)
              close = closer(open)
              close = open if close == 0
              e = j + 1
              depth = 1
              while e < b && depth > 0
                d = at(e)
                if d == 92
                  e += 2
                  next
                end
                if d == close
                  depth -= 1
                elsif d == open && close != open
                  depth += 1
                end
                e += 1
              end
              e = b if e > b
              e = ident_end(e, b) if kind == 114
              tok(kind == 105 || kind == 73 || kind == 115 ? "tok-sym" : "tok-str", i, e)
              i = e
              start = i
              expr = false
              next
            end
          end
          if c == 60 && at(i + 1) == 60 # <<~HEREDOC
            j = i + 2
            squig = at(j) == 126 || at(j) == 45
            j += 1 if squig
            q = at(j)
            quoted = q == 39 || q == 34 || q == 96
            k = quoted ? j + 1 : j
            if (quoted || upper?(at(k)) || (squig && ident_start?(at(k)))) && (expr || squig || quoted)
              e = ident_end(k, b)
              if e > k
                id = @s.byteslice(k, e - k).to_s
                e += 1 if quoted && at(e) == q
                text(start, i)
                tok("tok-str", i, e)
                heredocs << id
                i = e
                start = i
                expr = false
                next
              end
            end
          end
          if op_char?(c)
            text(start, i)
            e = i + 1
            e += 1 while e < b && e < i + 3 && op_char?(at(e)) && at(e) != 47 && at(e) != 37
            tok("tok-op", i, e)
            i = e
            start = i
            expr = true
            next
          end
          if c == 41 || c == 93 || c == 125
            expr = false
          elsif c == 40 || c == 91 || c == 123 || c == 44 || c == 59
            expr = true
          elsif c == 46
            expr = false
          end
          i += 1
        end
        text(start, b)
      end

      # The bodies of the heredocs opened on the line that just ended, as
      # strings; answers where the code goes on.
      #: (Array[String], Integer, Integer) -> Integer
      def heredoc_bodies(ids, i, b)
        ids.each do |id|
          body = i
          while i < b
            e = line_end(i, b)
            line = @s.byteslice(i, e - i).to_s.strip
            i = e < b ? e + 1 : b
            break if line == id
          end
          tok("tok-str", body, i)
        end
        i
      end

      # A double-quoted Ruby string (or `command`) from i, its #{...}
      # highlighted as Ruby; answers the index after it.
      #: (Integer, Integer, Integer, Integer) -> Integer
      def dq_string(i, b, open, close)
        part = i
        j = i + 1
        while j < b
          c = at(j)
          if c == 92
            j += 2
            next
          end
          if c == close
            tok("tok-str", part, j + 1)
            return j + 1
          end
          if c == 35 && at(j + 1) == 123
            tok("tok-str", part, j)
            e = brace_end(j + 2, b)
            tok("tok-op", j, j + 2)
            inner_end = e < b ? e : b
            ruby(j + 2, inner_end)
            if e < b
              tok("tok-op", e, e + 1)
              j = e + 1
            else
              j = b
            end
            part = j
            next
          end
          j += 1
        end
        tok("tok-str", part, b) if part < b
        b
      end

      # The index of the } closing an interpolation whose body starts at i
      # (nested braces and quoted strings inside skipped), else b.
      #: (Integer, Integer) -> Integer
      def brace_end(i, b)
        depth = 1
        j = i
        while j < b
          c = at(j)
          if c == 34 || c == 39 || c == 96
            j = quoted_end(j, b, c, false)
            next
          end
          if c == 123
            depth += 1
          elsif c == 125
            depth -= 1
            return j if depth == 0
          end
          j += 1
        end
        b
      end

      # ---- HTML and ERB ------------------------------------------------------------------

      # An ERB tag at i (<% ... %>): the delimiters as tags, the Ruby inside
      # highlighted, <%# %> a comment; answers the index after it.
      #: (Integer, Integer) -> Integer
      def erb_tag(i, b)
        close = find(i + 2, b, "%>")
        e = close < b ? close + 2 : b
        if at(i + 2) == 35
          tok("tok-com", i, e)
          return e
        end
        k = i + 2
        k += 1 while k < close && k < i + 4 && (at(k) == 61 || at(k) == 45)
        tok("tok-tag", i, k)
        inner_end = close
        inner_end -= 1 if close < b && at(close - 1) == 45 && close - 1 >= k
        ruby(k, inner_end)
        tok("tok-tag", inner_end, e)
        e
      end

      #: (Integer, Integer, bool) -> void
      def markup(a, b, erb)
        i = a
        start = a
        while i < b
          c = at(i)
          if c == 60 && erb && at(i + 1) == 37
            text(start, i)
            i = erb_tag(i, b)
            start = i
            next
          end
          if c == 60 && starts?(i, b, "<!--")
            text(start, i)
            e = find(i + 4, b, "-->")
            e = e < b ? e + 3 : b
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 60 && (ident_start?(at(i + 1)) || (at(i + 1) == 47 && ident_start?(at(i + 2))) || at(i + 1) == 33 || at(i + 1) == 63)
            text(start, i)
            i = html_tag(i, b, erb)
            start = i
            next
          end
          i += 1
        end
        text(start, b)
      end

      # One tag from its "<": name, attributes, values (ERB inside them
      # highlighted); a <script> or <style> element's content as JS or CSS.
      #: (Integer, Integer, bool) -> Integer
      def html_tag(i, b, erb)
        j = i + 1
        closing = at(j) == 47
        j += 1 if closing || at(j) == 33 || at(j) == 63
        e = j
        e += 1 while e < b && (ident?(at(e)) || at(e) == 45 || at(e) == 58 || at(e) == 46)
        name = @s.byteslice(j, e - j).to_s
        name = name.ascii_only? ? name.downcase : ""
        tok("tok-tag", i, e)
        k = e
        start = k
        while k < b
          c = at(k)
          if c == 62 || (c == 47 && at(k + 1) == 62) || (c == 63 && at(k + 1) == 62)
            text(start, k)
            gt = c == 62 ? k + 1 : k + 2
            tok("tok-tag", k, gt)
            k = gt
            if !closing && (name == "script" || name == "style")
              stop = find(k, b, "</" + name)
              if name == "script"
                js(k, stop)
              else
                css(k, stop)
              end
              return stop
            end
            return k
          end
          if c == 60 && erb && at(k + 1) == 37
            text(start, k)
            k = erb_tag(k, b)
            start = k
            next
          end
          if c == 34 || c == 39
            text(start, k)
            k = attr_value(k, b, c, erb)
            start = k
            next
          end
          if ident_start?(c) || c == 64 || c == 58
            text(start, k)
            n = k + 1
            n += 1 while n < b && (ident?(at(n)) || at(n) == 45 || at(n) == 58 || at(n) == 46 || at(n) == 64)
            tok("tok-attr", k, n)
            k = n
            start = k
            next
          end
          break if c == 60 # an unclosed tag: the next one starts here
          k += 1
        end
        text(start, k)
        k
      end

      # A quoted attribute value from its quote; ERB inside highlighted.
      #: (Integer, Integer, Integer, bool) -> Integer
      def attr_value(i, b, q, erb)
        part = i
        j = i + 1
        while j < b
          c = at(j)
          if c == q
            tok("tok-str", part, j + 1)
            return j + 1
          end
          if c == 60 && erb && at(j + 1) == 37
            tok("tok-str", part, j)
            j = erb_tag(j, b)
            part = j
            next
          end
          j += 1
        end
        tok("tok-str", part, b)
        b
      end

      # ---- JavaScript and TypeScript ---------------------------------------------------------

      #: (Integer, Integer) -> void
      def js(a, b)
        i = a
        start = a
        expr = true
        want_fn = false
        while i < b
          c = at(i)
          if space?(c) || c == 10
            i += 1
            next
          end
          if c == 47 && at(i + 1) == 47
            text(start, i)
            e = line_end(i, b)
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 47 && at(i + 1) == 42
            text(start, i)
            e = find(i + 2, b, "*/")
            e = e < b ? e + 2 : b
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 34 || c == 39
            text(start, i)
            e = quoted_end(i, b, c, true)
            tok("tok-str", i, e)
            i = e
            start = i
            expr = false
            next
          end
          if c == 96 # `template ${expr}`
            text(start, i)
            i = template(i, b)
            start = i
            expr = false
            next
          end
          if c == 47 && expr
            text(start, i)
            e = regexp_end(i, b)
            tok("tok-str", i, e)
            i = e
            start = i
            expr = false
            next
          end
          if digit?(c) || (c == 46 && digit?(at(i + 1)))
            text(start, i)
            e = number_end(i, b)
            tok("tok-num", i, e)
            i = e
            start = i
            expr = false
            next
          end
          if ident_start?(c) || c == 36
            e = i + 1
            e += 1 while e < b && (ident?(at(e)) || at(e) == 36)
            word = @s.byteslice(i, e - i).to_s
            text(start, i)
            if want_fn
              tok("tok-fn", i, e)
              want_fn = false
              expr = false
            elsif at(i - 1) != 46 && JS_KEYWORDS.key?(word)
              tok("tok-kw", i, e)
              want_fn = word == "function" || word == "class"
              expr = !JS_VALUE_WORDS.key?(word)
            elsif at(e) == 40
              tok("tok-fn", i, e)
              expr = true
            elsif upper?(c)
              tok("tok-const", i, e)
              expr = false
            else
              text(i, e)
              expr = false
            end
            i = e
            start = i
            next
          end
          if op_char?(c)
            text(start, i)
            e = i + 1
            e += 1 while e < b && e < i + 4 && op_char?(at(e)) && !(at(e) == 47 && (at(e + 1) == 47 || at(e + 1) == 42))
            tok("tok-op", i, e)
            i = e
            start = i
            expr = true
            next
          end
          if c == 41 || c == 93 || c == 125
            expr = false
          elsif c == 40 || c == 91 || c == 123 || c == 44 || c == 59 || c == 58
            expr = true
          elsif c == 46
            expr = false
          end
          want_fn = false if c == 40 || c == 123 || c == 61
          i += 1
        end
        text(start, b)
      end

      # A regexp literal from its "/": to the closing "/" (classes and
      # escapes skipped, never past the line), then its flags.
      #: (Integer, Integer) -> Integer
      def regexp_end(i, b)
        j = i + 1
        klass = false
        while j < b
          c = at(j)
          return j if c == 10
          if c == 92
            j += 2
            next
          end
          if c == 91
            klass = true
          elsif c == 93
            klass = false
          elsif c == 47 && !klass
            return ident_end(j + 1, b)
          end
          j += 1
        end
        b
      end

      # A template literal; its ${...} highlighted as JavaScript.
      #: (Integer, Integer) -> Integer
      def template(i, b)
        part = i
        j = i + 1
        while j < b
          c = at(j)
          if c == 92
            j += 2
            next
          end
          if c == 96
            tok("tok-str", part, j + 1)
            return j + 1
          end
          if c == 36 && at(j + 1) == 123
            tok("tok-str", part, j)
            e = brace_end(j + 2, b)
            tok("tok-op", j, j + 2)
            js(j + 2, e)
            if e < b
              tok("tok-op", e, e + 1)
              j = e + 1
            else
              j = b
            end
            part = j
            next
          end
          j += 1
        end
        tok("tok-str", part, b) if part < b
        b
      end

      # ---- shell --------------------------------------------------------------------------

      #: (Integer, Integer) -> void
      def sh(a, b)
        i = a
        start = a
        command = true # the next word is a command name
        while i < b
          c = at(i)
          if c == 10 || c == 59 || c == 124 || c == 38 || c == 40
            command = true
            i += 1
            next
          end
          if space?(c)
            i += 1
            next
          end
          if c == 35 && (i == a || space?(at(i - 1)) || at(i - 1) == 10)
            text(start, i)
            e = line_end(i, b)
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 39
            text(start, i)
            e = i + 1
            e += 1 while e < b && at(e) != 39
            e += 1 if e < b
            tok("tok-str", i, e)
            i = e
            start = i
            command = false
            next
          end
          if c == 34
            text(start, i)
            i = sh_string(i, b)
            start = i
            command = false
            next
          end
          if c == 36
            text(start, i)
            e = sh_var_end(i, b)
            tok("tok-var", i, e)
            i = e
            start = i
            command = false
            next
          end
          if c == 92
            i += 2
            next
          end
          # a word
          e = i
          while e < b
            d = at(e)
            break if space?(d) || d == 10 || d == 59 || d == 124 || d == 38 || d == 40 || d == 41 || d == 34 || d == 39 || d == 36
            e += 1
          end
          if e == i
            i += 1
            next
          end
          word = @s.byteslice(i, e - i).to_s
          text(start, i)
          if SH_KEYWORDS.key?(word)
            tok("tok-kw", i, e)
            command = true
          elsif command && !word.include?("=")
            tok("tok-fn", i, e)
            command = false
          elsif c == 45
            tok("tok-attr", i, e)
          elsif digit?(c) && numeric?(i, e, false)
            tok("tok-num", i, e)
          else
            text(i, e)
          end
          i = e
          start = i
        end
        text(start, b)
      end

      #: (Integer, Integer) -> Integer
      def sh_var_end(i, b)
        j = i + 1
        c = at(j)
        if c == 123
          e = find(j, b, "}")
          return e < b ? e + 1 : b
        end
        if c == 40
          return j + 1 # "$(": the command inside is highlighted as shell
        end
        return ident_end(j, b) if ident_start?(c)
        return j + 1 if digit?(c) || c == 63 || c == 64 || c == 42 || c == 35 || c == 33 || c == 36
        j
      end

      #: (Integer, Integer) -> Integer
      def sh_string(i, b)
        part = i
        j = i + 1
        while j < b
          c = at(j)
          if c == 92
            j += 2
            next
          end
          if c == 34
            tok("tok-str", part, j + 1)
            return j + 1
          end
          if c == 36 && (ident_start?(at(j + 1)) || at(j + 1) == 123)
            tok("tok-str", part, j)
            e = sh_var_end(j, b)
            tok("tok-var", j, e)
            j = e
            part = j
            next
          end
          j += 1
        end
        tok("tok-str", part, b)
        b
      end

      # ---- SQL ------------------------------------------------------------------------------

      #: (Integer, Integer) -> void
      def sql(a, b)
        i = a
        start = a
        while i < b
          c = at(i)
          if c == 45 && at(i + 1) == 45
            text(start, i)
            e = line_end(i, b)
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 47 && at(i + 1) == 42
            text(start, i)
            e = find(i + 2, b, "*/")
            e = e < b ? e + 2 : b
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 39 || c == 34 || c == 96
            text(start, i)
            e = i + 1
            while e < b
              if at(e) == c
                if at(e + 1) == c
                  e += 2
                  next
                end
                e += 1
                break
              end
              e += 1
            end
            e = b if e > b
            tok(c == 39 ? "tok-str" : "tok-const", i, e)
            i = e
            start = i
            next
          end
          if digit?(c) && !ident?(at(i - 1))
            text(start, i)
            e = number_end(i, b)
            tok("tok-num", i, e)
            i = e
            start = i
            next
          end
          if ident_start?(c)
            e = ident_end(i, b)
            word = @s.byteslice(i, e - i).to_s
            word = word.ascii_only? ? word.downcase : "" # (downcase raises on invalid UTF-8)
            text(start, i)
            if SQL_KEYWORDS.key?(word)
              tok("tok-kw", i, e)
            elsif at(e) == 40
              tok("tok-fn", i, e)
            else
              text(i, e)
            end
            i = e
            start = i
            next
          end
          if c == 63 || (c == 36 && digit?(at(i + 1))) || (c == 58 && ident_start?(at(i + 1)))
            text(start, i)
            e = i + 1
            e = ident_end(e, b) if c != 63
            tok("tok-var", i, e)
            i = e
            start = i
            next
          end
          if op_char?(c)
            text(start, i)
            tok("tok-op", i, i + 1)
            i += 1
            start = i
            next
          end
          i += 1
        end
        text(start, b)
      end

      # ---- YAML -----------------------------------------------------------------------------

      #: (Integer, Integer) -> void
      def yaml(a, b)
        i = a
        while i < b
          e = line_end(i, b)
          yaml_line(i, e)
          if e < b
            text(e, e + 1)
            i = e + 1
          else
            i = b
          end
        end
      end

      #: (Integer, Integer) -> void
      def yaml_line(a, b)
        i = a
        i += 1 while i < b && space?(at(i))
        text(a, i)
        if starts?(i, b, "---") || starts?(i, b, "...")
          tok("tok-op", i, i + 3)
          i += 3
        end
        while i < b && at(i) == 45 && (i + 1 == b || space?(at(i + 1)))
          tok("tok-op", i, i + 1)
          k = i + 1
          k += 1 while k < b && space?(at(k))
          text(i + 1, k)
          i = k
        end
        return if i >= b
        if at(i) == 35
          tok("tok-com", i, b)
          return
        end
        # key: (plain or quoted) followed by ":" and a space or the end
        k = i
        if at(k) == 34 || at(k) == 39
          k = quoted_end(k, b, at(k), true)
        else
          k += 1 while k < b && at(k) != 58 && at(k) != 35 && !(at(k) == 32 && at(k + 1) == 35)
        end
        if k < b && at(k) == 58 && (k + 1 == b || space?(at(k + 1))) && k > i
          tok("tok-attr", i, k)
          text(k, k + 1)
          i = k + 1
        end
        yaml_value(i, b)
      end

      #: (Integer, Integer) -> void
      def yaml_value(a, b)
        i = a
        i += 1 while i < b && space?(at(i))
        text(a, i)
        return if i >= b
        c = at(i)
        if c == 35
          tok("tok-com", i, b)
          return
        end
        # a trailing comment
        cm = i
        q = 0
        while cm < b
          d = at(cm)
          if q != 0
            q = 0 if d == q
          elsif d == 34 || d == 39
            q = d if cm == i
          elsif d == 35 && space?(at(cm - 1))
            break
          end
          cm += 1
        end
        v_end = cm
        v_end -= 1 while v_end > i && space?(at(v_end - 1))
        word = @s.byteslice(i, v_end - i).to_s
        if c == 34 || c == 39
          tok("tok-str", i, v_end)
        elsif c == 38 || c == 42
          tok("tok-var", i, v_end)
        elsif c == 124 || c == 62
          tok("tok-op", i, v_end)
        elsif YAML_WORDS.key?(word)
          tok("tok-kw", i, v_end)
        elsif !word.empty? && (digit?(c) || ((c == 45 || c == 43) && digit?(at(i + 1)))) && numeric?(i, v_end, true)
          tok("tok-num", i, v_end)
        elsif c == 60 && at(i + 1) == 37
          markup(i, v_end, true)
        else
          tok("tok-str", i, v_end)
        end
        text(v_end, cm)
        tok("tok-com", cm, b) if cm < b
      end

      # ---- JSON -----------------------------------------------------------------------------

      #: (Integer, Integer) -> void
      def json(a, b)
        i = a
        start = a
        while i < b
          c = at(i)
          if c == 34
            text(start, i)
            e = quoted_end(i, b, 34, false)
            k = e
            k += 1 while k < b && (space?(at(k)) || at(k) == 10)
            tok(at(k) == 58 ? "tok-attr" : "tok-str", i, e)
            i = e
            start = i
            next
          end
          if digit?(c) || (c == 45 && digit?(at(i + 1)))
            text(start, i)
            e = number_end(i, b)
            tok("tok-num", i, e)
            i = e
            start = i
            next
          end
          if ident_start?(c)
            e = ident_end(i, b)
            word = @s.byteslice(i, e - i).to_s
            text(start, i)
            if word == "true" || word == "false" || word == "null"
              tok("tok-kw", i, e)
            else
              text(i, e)
            end
            i = e
            start = i
            next
          end
          i += 1
        end
        text(start, b)
      end

      # ---- CSS ------------------------------------------------------------------------------

      #: (Integer, Integer) -> void
      def css(a, b)
        i = a
        start = a
        decl = [false] # per open block: does it hold declarations?
        decl.pop
        prelude_at = false # the current prelude is an at-rule
        while i < b
          c = at(i)
          in_decl = !decl.empty? && decl.last == true
          if c == 47 && at(i + 1) == 42
            text(start, i)
            e = find(i + 2, b, "*/")
            e = e < b ? e + 2 : b
            tok("tok-com", i, e)
            i = e
            start = i
            next
          end
          if c == 34 || c == 39
            text(start, i)
            e = quoted_end(i, b, c, true)
            tok("tok-str", i, e)
            i = e
            start = i
            next
          end
          if c == 123
            decl << !prelude_at
            prelude_at = false
            i += 1
            next
          end
          if c == 125
            decl.pop unless decl.empty?
            i += 1
            next
          end
          if c == 59
            prelude_at = false
            i += 1
            next
          end
          if c == 64 && ident_start?(at(i + 1))
            text(start, i)
            e = ident_end(i + 1, b)
            e += 1 while e < b && (ident?(at(e)) || at(e) == 45)
            tok("tok-kw", i, e)
            prelude_at = true
            i = e
            start = i
            next
          end
          if in_decl
            if c == 45 && at(i + 1) == 45 # --custom-property
              text(start, i)
              e = i + 2
              e += 1 while e < b && (ident?(at(e)) || at(e) == 45)
              tok("tok-var", i, e)
              i = e
              start = i
              next
            end
            if ident_start?(c) || (c == 45 && ident_start?(at(i + 1)))
              e = i + 1
              e += 1 while e < b && (ident?(at(e)) || at(e) == 45)
              k = e
              k += 1 while k < b && space?(at(k))
              text(start, i)
              if at(k) == 58 && property_position?(i, a)
                tok("tok-attr", i, e)
              elsif at(e) == 40
                tok("tok-fn", i, e)
              else
                text(i, e)
              end
              i = e
              start = i
              next
            end
            if c == 33 && ident_start?(at(i + 1)) # !important
              text(start, i)
              e = ident_end(i + 1, b)
              tok("tok-kw", i, e)
              i = e
              start = i
              next
            end
            if digit?(c) || (c == 46 && digit?(at(i + 1))) || (c == 35 && ident?(at(i + 1)))
              text(start, i)
              e = i + 1
              e += 1 while e < b && (ident?(at(e)) || at(e) == 46 || at(e) == 37)
              tok("tok-num", i, e)
              i = e
              start = i
              next
            end
          elsif !space?(c) && c != 10 && c != 44
            # a selector (or an at-rule's prelude)
            text(start, i)
            e = i
            while e < b
              d = at(e)
              break if d == 123 || d == 44 || d == 10 || d == 59 || (d == 47 && at(e + 1) == 42) || d == 125
              e += 1
            end
            e -= 1 while e > i && space?(at(e - 1))
            if prelude_at
              text(i, e)
            else
              tok("tok-tag", i, e)
            end
            i = e
            start = i
            next
          end
          i += 1
        end
        text(start, b)
      end

      # Does the identifier at i start a declaration (after "{", ";" or a
      # line start)?
      #: (Integer, Integer) -> bool
      def property_position?(i, a)
        j = i - 1
        j -= 1 while j >= a && (space?(at(j)) || at(j) == 10)
        j < a || at(j) == 123 || at(j) == 59
      end
    end
  end

  # <%= highlight(code, :ruby) %> (Controller#highlight in
  # rusp/view/helpers) calls this when the second argument is a Symbol.
  $rusp_code_highlighter = ->(code, lang) { Highlight.html(code, lang) }
end
