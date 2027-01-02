# Text helpers of the Rusp language server: lines, Ruby comments and
# string literals, words under the cursor, inflection, URIs.
module RuspLsp
  module Text
    # A typed empty list of Strings.
    #: () -> Array[String]
    def self.strs
      a = [""]
      a.pop
      a
    end

    # The text's lines, without their line ends ("\r\n" or "\n").
    #: (String) -> Array[String]
    def self.lines(text)
      out = strs
      text.split("\n", -1).each { |l| out << (l.end_with?("\r") ? l[0, l.length - 1].to_s : l) }
      out << "" if out.empty?
      out
    end

    #: (String) -> Integer
    def self.indent(line)
      i = 0
      i += 1 while i < line.length && (line[i] == " " || line[i] == "\t")
      i
    end

    # The line without a trailing `# comment` (quotes and `#{` respected).
    #: (String) -> String
    def self.strip_comment(line)
      return line unless line.include?("#")
      quote = 0
      i = 0
      n = line.bytesize
      while i < n
        ch = line.getbyte(i).to_i
        if quote != 0
          if ch == 92 # backslash
            i += 2
            next
          end
          quote = 0 if ch == quote
        elsif ch == 34 || ch == 39 || ch == 96 # " ' `
          quote = ch
        elsif ch == 63 && i + 1 < n && [34, 39, 35].include?(line.getbyte(i + 1).to_i) && (i == 0 || !word_byte?(line.getbyte(i - 1).to_i))
          i += 2 # ?" ?' ?# character literals
          next
        elsif ch == 35 && line.getbyte(i + 1).to_i != 123 # # not #{
          return line.byteslice(0, i).to_s
        end
        i += 1
      end
      line
    end

    #: (Integer) -> bool
    def self.word_byte?(b)
      (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
    end

    # The index of the `}` that closes an interpolation whose code starts
    # at `from` (strings inside skipped), -1 when the line ends first.
    #: (String, Integer) -> Integer
    def self.interpolation_end(code, from)
      depth = 1
      q = 0
      j = from
      n = code.bytesize
      while j < n
        b = code.getbyte(j).to_i
        if q != 0
          if b == 92
            j += 2
            next
          end
          q = 0 if b == q
        elsif b == 34 || b == 39
          q = b
        elsif b == 123
          depth += 1
        elsif b == 125
          depth -= 1
          return j if depth == 0
        end
        j += 1
      end
      -1
    end

    # The code with the contents of string literals blanked (quotes kept),
    # so words inside strings are not taken for code; same length.
    #: (String) -> String
    def self.blank_strings(code)
      return code unless code.include?("\"") || code.include?("'") || code.include?("%") || code.include?("/")
      out = +""
      quote = 0
      i = 0
      run = 0 # start of the code copied as is
      n = code.bytesize
      while i < n
        ch = code.getbyte(i).to_i
        if quote != 0
          if ch == quote
            quote = 0
            out << code.byteslice(i, 1).to_s
            run = i + 1
            i += 1
            next
          end
          if quote == 34 && ch == 35 && code.getbyte(i + 1).to_i == 123
            # "a#{x ? " b" : c}": the interpolation is code, its own strings blanked
            k = interpolation_end(code, i + 2)
            if k > 0
              out << "\#{" << blank_strings(code.byteslice(i + 2, k - i - 2).to_s) << "}"
              i = k + 1
              run = i
              next
            end
          end
          len = 1
          len = 2 if ch == 92 && i + 1 < n && code.getbyte(i + 1).to_i < 128
          len = utf8_len(ch) if ch >= 192
          out << (ch < 128 ? " " * len : code.byteslice(i, len).to_s)
          i += len
          run = i
          next
        end
        if ch == 34 || ch == 39
          out << code.byteslice(run, i + 1 - run).to_s
          quote = ch
          i += 1
          run = i
          next
        end
        if ch == 47 && regexp_start?(code, i) # /.../: blanked like a string (/\ANote/ names no constant)
          k = regexp_end(code, i)
          if k > i
            out << code.byteslice(run, i + 1 - run).to_s
            p = i + 1
            while p < k
              b = code.getbyte(p).to_i
              l2 = b >= 192 ? utf8_len(b) : 1
              out << (b < 128 ? " " : code.byteslice(p, l2).to_s)
              p += l2
            end
            out << code.byteslice(k, 1).to_s
            i = k + 1
            run = i
            next
          end
        end
        if ch == 37 # %w[...] %i[...] %q(...) %(...): blanked like a string
          k = percent_literal_at(code, i)
          if k > i
            j = i
            j += 1 while j < n && !"([{<|!/".include?(code.byteslice(j, 1).to_s)
            out << code.byteslice(run, j + 1 - run).to_s
            p = j + 1
            while p < k
              b = code.getbyte(p).to_i
              l2 = b >= 192 ? utf8_len(b) : 1
              out << (b < 128 ? " " : code.byteslice(p, l2).to_s)
              p += l2
            end
            out << code.byteslice(k, 1).to_s
            i = k + 1
            run = i
            next
          end
        end
        i += 1
      end
      out << code.byteslice(run, n - run).to_s if run < n
      out
    end

    # Does the / at byte i start a regexp rather than divide? After an
    # operator, an opening bracket, a comma or the start of the code, or
    # after a word and a space when no space follows (`assert_match /x/`).
    #: (String, Integer) -> bool
    def self.regexp_start?(code, i)
      j = i - 1
      j -= 1 while j >= 0 && code.getbyte(j).to_i == 32
      return true if j < 0
      prev = code.byteslice(j, 1).to_s
      return true if "(,=!~{[|&;:?<>+-*%^".include?(prev)
      word = prev.match?(/\w/)
      return false unless word && j < i - 1
      nxt = code.byteslice(i + 1, 1).to_s
      return false if nxt.empty? || nxt == " " || nxt == "="
      w = code.byteslice(0, j + 1).to_s[/[A-Za-z_]\w*[?!]?\z/].to_s
      !w.empty? && !w.match?(/\A[A-Z]/) # (a method name: `x /y/`; not a constant or number dividing)
    end

    # The byte index of the / that closes the regexp opened at byte i, or -1.
    #: (String, Integer) -> Integer
    def self.regexp_end(code, i)
      n = code.bytesize
      p = i + 1
      cls = false
      while p < n
        b = code.getbyte(p).to_i
        if b == 92
          p += 2
          next
        end
        if cls
          cls = false if b == 93
        elsif b == 91
          cls = true
        elsif b == 47
          return p
        end
        p += 1
      end
      -1
    end

    #: (Integer) -> Integer
    def self.utf8_len(b)
      return 4 if b >= 240
      return 3 if b >= 224
      2
    end

    # The byte index of the closing delimiter of a %-literal at byte i, or -1.
    #: (String, Integer) -> Integer
    def self.percent_literal_at(code, i)
      j = i + 1
      kind = code.getbyte(j).to_i
      if [113, 81, 119, 87, 105, 73].include?(kind) # q Q w W i I
        j += 1
      else
        k = i - 1
        k -= 1 while k >= 0 && code.getbyte(k).to_i == 32
        return -1 unless k < 0 || "(,=[{|&!?:".include?(code.byteslice(k, 1).to_s)
      end
      open = code.byteslice(j, 1).to_s
      close = { "(" => ")", "[" => "]", "{" => "}", "<" => ">", "|" => "|", "!" => "!", "/" => "/" }[open]
      return -1 if close.nil?
      oc = open.getbyte(0).to_i
      cc = close.getbyte(0).to_i
      depth = 1
      k = j + 1
      n = code.bytesize
      while k < n
        c = code.getbyte(k).to_i
        if c == 92
          k += 2
          next
        end
        if c == cc && oc != cc
          depth -= 1
          return k if depth == 0
        elsif c == oc && oc != cc
          depth += 1
        elsif c == cc
          return k
        end
        k += 1
      end
      -1
    end

    # Each line's code: the comment dropped; heredoc bodies and
    # =begin/=end blocks blanked (""), so they are not read as code.
    #: (Array[String]) -> Array[String]
    def self.code_lines(lines)
      out = strs
      heredocs = strs
      in_doc = false
      lines.each do |line|
        if in_doc
          in_doc = false if line.start_with?("=end")
          out << ""
          next
        end
        if line.start_with?("=begin")
          in_doc = true
          out << ""
          next
        end
        unless heredocs.empty?
          heredocs.shift if line.strip == heredocs[0]
          out << ""
          next
        end
        code = strip_comment(line)
        blanked = blank_strings(code)
        blanked.scan(/<<[~-]?(["']?)([A-Z_][A-Z0-9_]*)\1/).each { |m| heredocs << m[1].to_s }
        if blanked.match?(/<<[~-]?["']/)
          # a quoted heredoc tag was blanked: read it from the code itself
          code.scan(/<<[~-]?["']([A-Z_][A-Z0-9_]*)["']/).each { |m| heredocs << m[0].to_s }
        end
        out << code
      end
      out
    end

    # [start, end) of the identifier (with a trailing ? or !) around col.
    #: (String, Integer) -> Array[Integer]
    def self.word_range(line, col)
      s = col
      s -= 1 while s > 0 && word_char?(line[s - 1].to_s)
      e = col
      e += 1 while e < line.length && word_char?(line[e].to_s)
      e += 1 if e < line.length && (line[e] == "?" || line[e] == "!")
      [s, e]
    end

    #: (String) -> bool
    def self.word_char?(c)
      !c.empty? && (c.match?(/\w/) ? true : false)
    end

    # ---- inflection (Rusp's rules: lib/rusp/routing/router.rb) ----------------------

    IRREGULAR = { "person" => "people", "man" => "men", "woman" => "women", "child" => "children", "mouse" => "mice",
                  "ox" => "oxen", "shelf" => "shelves", "leaf" => "leaves", "half" => "halves", "wolf" => "wolves",
                  "knife" => "knives", "life" => "lives", "wife" => "wives", "thief" => "thieves", "status" => "statuses",
                  "bus" => "buses", "alias" => "aliases", "quiz" => "quizzes", "index" => "indices", "matrix" => "matrices",
                  "vertex" => "vertices", "datum" => "data", "medium" => "media", "analysis" => "analyses", "crisis" => "crises" }

    #: (String) -> String
    def self.underscore(s)
      s.gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2").gsub(/([a-z\d])([A-Z])/, "\\1_\\2").gsub("::", "/").downcase
    end

    #: (String) -> String
    def self.camelize(s)
      s.split("/").map { |p| p.split("_").map { |w| w.capitalize }.join }.join("::")
    end

    #: (String) -> String
    def self.pluralize(w)
      i = w.rindex("_")
      last = i ? w[(i + 1)..].to_s : w
      head = i ? w[0, i + 1].to_s : ""
      IRREGULAR.each { |s, p| return head + p if last == s }
      IRREGULAR.each { |_s, p| return w if last == p }
      if w.end_with?("y") && !"aeiou".include?(w[w.length - 2].to_s) then w[0, w.length - 1].to_s + "ies"
      elsif w.end_with?("ss") then w + "es" # (progress -> progresses)
      elsif w.end_with?("s") then w
      elsif w.end_with?("x") || w.end_with?("ch") || w.end_with?("sh") then w + "es"
      else w + "s"
      end
    end

    #: (String) -> String
    def self.singularize(w)
      i = w.rindex("_")
      head = i ? w[0, i + 1].to_s : ""
      last = i ? w[(i + 1)..].to_s : w
      IRREGULAR.each { |s, p| return head + s if last == p }
      if w.end_with?("ies") then w[0, w.length - 3].to_s + "y"
      elsif w.end_with?("sses") || w.end_with?("xes") || w.end_with?("ches") || w.end_with?("shes") then w[0, w.length - 2].to_s
      elsif w.end_with?("s") && !w.end_with?("ss") then w[0, w.length - 1].to_s
      else w
      end
    end

    # ---- did you mean -------------------------------------------------------------

    #: (String, String) -> Integer
    def self.edit_distance(a, b)
      prev = (0..b.length).to_a
      i = 0
      while i < a.length
        cur = [i + 1]
        j = 0
        while j < b.length
          cost = a[i] == b[j] ? 0 : 1
          v = prev[j + 1] + 1
          v = cur[j] + 1 if cur[j] + 1 < v
          v = prev[j] + cost if prev[j] + cost < v
          cur << v
          j += 1
        end
        prev = cur
        i += 1
      end
      prev[b.length]
    end

    # The closest of `known` to `word` (a likely typo), or "".
    #: (String, Array[String]) -> String
    def self.closest(word, known)
      best = ""
      best_d = word.length / 3 + 1
      best_d = 3 if best_d > 3
      known.each do |k|
        next if k == word || (k.length - word.length).abs > best_d
        d = edit_distance(word, k)
        if d < best_d || (d == best_d && best.empty?)
          best = k
          best_d = d
        end
      end
      best
    end

    # ---- argument lists ------------------------------------------------------------

    # Splits `a, b: [1, 2], c` at its top-level commas.
    #: (String) -> Array[String]
    def self.split_args(s)
      out = strs
      depth = 0
      quote = ""
      cur = +""
      i = 0
      while i < s.length
        ch = s[i].to_s
        if !quote.empty?
          cur << ch
          if ch == "\\" && i + 1 < s.length
            cur << s[i + 1].to_s
            i += 2
            next
          end
          quote = "" if ch == quote
        elsif ch == "\"" || ch == "'"
          quote = ch
          cur << ch
        elsif ch == "(" || ch == "[" || ch == "{"
          depth += 1
          cur << ch
        elsif ch == ")" || ch == "]" || ch == "}"
          depth -= 1
          cur << ch
        elsif ch == "," && depth == 0
          out << cur.strip
          cur = +""
        else
          cur << ch
        end
        i += 1
      end
      out << cur.strip unless cur.strip.empty?
      out
    end

    # The literal names in a value: `:a` -> ["a"], `"a"` -> ["a"],
    # `[:a, :b]` / `%i[a b]` / `%w[a b]` -> ["a", "b"]; anything else -> [].
    #: (String) -> Array[String]
    def self.literal_names(v)
      s = v.strip
      out = strs
      if (m = s.match(/\A:(\w+[?!]?)\z/)) || (m = s.match(/\A"([^"]*)"\z/)) || (m = s.match(/\A'([^']*)'\z/))
        out << m[1].to_s
      elsif (m = s.match(/\A%[iwIW][\[(]([^\])]*)[\])]\z/))
        m[1].to_s.split(" ").each { |w| out << w unless w.empty? }
      elsif s.start_with?("[") && s.end_with?("]")
        split_args(s[1, s.length - 2].to_s).each do |part|
          literal_names(part).each { |w| out << w }
        end
      end
      out
    end

    # ---- URIs ---------------------------------------------------------------------

    #: (String) -> String
    def self.uri_to_path(uri)
      return uri unless uri.start_with?("file://")
      s = uri.delete_prefix("file://")
      out = +""
      i = 0
      while i < s.length
        if s[i] == "%" && i + 2 < s.length + 1 && s[i + 1, 2].to_s.match?(/\A\h\h\z/)
          out << s[i + 1, 2].to_s.to_i(16).chr
          i += 3
        else
          out << s[i].to_s
          i += 1
        end
      end
      out.force_encoding("UTF-8")
    end

    #: (String) -> String
    def self.path_to_uri(path)
      out = +"file://"
      path.each_char do |c|
        if c.match?(%r{[A-Za-z0-9/._~\-]})
          out << c
        else
          c.bytes.each { |b| out << "%" << b.to_s(16).upcase.rjust(2, "0") }
        end
      end
      out
    end
  end
end
