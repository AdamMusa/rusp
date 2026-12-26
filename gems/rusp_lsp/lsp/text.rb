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
      start = 0
      n = text.length
      while true
        i = text.index("\n", start)
        if i.nil?
          out << text[start, n - start].to_s
          break
        end
        l = text[start, i - start].to_s
        l = l[0, l.length - 1].to_s if l.end_with?("\r")
        out << l
        start = i + 1
      end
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
      quote = ""
      i = 0
      n = line.length
      while i < n
        ch = line[i].to_s
        if !quote.empty?
          if ch == "\\"
            i += 2
            next
          end
          quote = "" if ch == quote
        elsif ch == "\"" || ch == "'" || ch == "`"
          quote = ch
        elsif ch == "?" && i + 1 < n && (line[i + 1] == "\"" || line[i + 1] == "'" || line[i + 1] == "#") && (i == 0 || !line[i - 1].to_s.match?(/\w/))
          i += 2 # ?" ?' ?# character literals
          next
        elsif ch == "#" && line[i + 1] != "{"
          return line[0, i].to_s
        end
        i += 1
      end
      line
    end

    # The code with the contents of string literals blanked (quotes kept),
    # so words inside strings are not taken for code; same length.
    #: (String) -> String
    def self.blank_strings(code)
      out = +""
      quote = ""
      i = 0
      n = code.length
      while i < n
        ch = code[i].to_s
        if !quote.empty?
          if ch == "\\" && i + 1 < n
            out << "  "
            i += 2
            next
          end
          if ch == quote
            quote = ""
            out << ch
          else
            out << " "
          end
        elsif ch == "\"" || ch == "'"
          quote = ch
          out << ch
        elsif ch == "%" && (k = percent_literal(code, i)) > i
          # %w[...] %i[...] %q(...) %(...): blanked like a string
          j = i
          j += 1 while j < n && !"([{<|!/".include?(code[j].to_s)
          out << code[i, j - i + 1].to_s
          out << " " * (k - j - 1)
          out << code[k].to_s
          i = k + 1
          next
        else
          out << ch
        end
        i += 1
      end
      out
    end

    # The index of the closing delimiter of a %-literal starting at i, or -1.
    #: (String, Integer) -> Integer
    def self.percent_literal(code, i)
      j = i + 1
      kind = code[j].to_s
      if "qQwWiI".include?(kind) && !kind.empty?
        j += 1
      else
        k = i - 1
        k -= 1 while k >= 0 && code[k] == " "
        prev = k >= 0 ? code[k].to_s : ""
        return -1 unless prev.empty? || "(,=[{|&!?:".include?(prev)
      end
      open = code[j].to_s
      close = { "(" => ")", "[" => "]", "{" => "}", "<" => ">", "|" => "|", "!" => "!", "/" => "/" }[open]
      return -1 if close.nil?
      depth = 1
      k = j + 1
      while k < code.length
        c = code[k].to_s
        if c == "\\"
          k += 2
          next
        end
        if c == close && open != close
          depth -= 1
          return k if depth == 0
        elsif c == open && open != close
          depth += 1
        elsif c == close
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
