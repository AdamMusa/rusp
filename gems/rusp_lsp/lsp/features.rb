# The rest of what an editor asks a language server, from the same index:
# references and rename (methods, constants, columns, instance variables
# across controllers and their views, locals within their method), workspace
# symbols, folding and selection ranges, signature help, document links,
# code lenses (an action's routes, a test to run), inlay hints (Spinel's
# inferred types after a save), semantic tokens, the call hierarchy and
# formatting. Positions are characters here; the server turns them into
# the UTF-16 units editors count.
module RuspLsp
  # A range in a file: [line, col, end col] on one line.
  class Hit
    attr_accessor :file #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :len #: Integer
    attr_accessor :text #: String

    #: (String, Integer, Integer, Integer) -> void
    def initialize(file, line, col, len)
      @file = file
      @line = line
      @col = col
      @len = len
      @text = ""
    end
  end

  module Features
    # ---- what the cursor is on -----------------------------------------------------

    # [word, kind] at a position: kind "ivar" (@x), "const" (Post), "local"
    # (a variable of the enclosing method) or "name" (a method, a column, a
    # symbol); [] when nothing.
    #: (AppIndex, String, String, Integer, Integer) -> Array[String]
    def self.word_at(index, rel, text, line, ch)
      out = Text.strs
      l = Text.lines(text)[line].to_s
      r = Text.word_range(l, ch)
      return out if r[1] <= r[0]
      w = l[r[0], r[1] - r[0]].to_s
      return out if Checks::KEYWORDS.include?(w)
      if r[0] > 0 && l[r[0] - 1] == "@" && (r[0] < 2 || l[r[0] - 2] != "@")
        out << "@" + w << "ivar"
      elsif w.match?(/\A[A-Z]/)
        out << w << "const"
      elsif local?(index, rel, text, line, w)
        out << w << "local"
      else
        out << w << "name"
      end
      out
    end

    # Is w a local variable of the method around line (assigned, a parameter
    # or a block parameter there)?
    #: (AppIndex, String, String, Integer, String) -> bool
    def self.local?(index, rel, text, line, w)
      m = method_at(index, rel, text, line)
      return false if m.nil?
      lines = Text.lines(text)
      body = lines[m.line, m.end_line - m.line + 1].to_a.join("\n")
      Checks.file_locals(body).key?(w)
    end

    #: (AppIndex, String, String, Integer) -> MethodInfo?
    def self.method_at(index, rel, text, line)
      return nil unless rel.end_with?(".rb")
      Outline.scan(rel, Text.lines(text)).each do |c|
        c.methods_list.each { |m| return m if m.line <= line && line <= m.end_line }
      end
      nil
    end

    # ---- references and rename ----------------------------------------------------------

    # Every place the word at the cursor is named: a local within its method;
    # an instance variable in the controller's file and its views (or the
    # file, elsewhere); anything else across the app's Ruby, views and routes.
    #: (AppIndex, String, String, Integer, Integer) -> Array[Hit]
    def self.references(index, rel, text, line, ch)
      out = [Hit.new("", 0, 0, 0)]
      out.pop
      t = word_at(index, rel, text, line, ch)
      return out if t.empty?
      w = t[0]
      kind = t[1]
      if kind == "local"
        m = method_at(index, rel, text, line)
        return out if m.nil?
        scan_file(index, rel, w, m.line, m.end_line, out)
        return out
      end
      files = Text.strs
      if kind == "ivar"
        files = ivar_files(index, rel)
      else
        index.ruby_files.each { |f| files << f }
        index.view_files.each { |f| files << f }
        files << index.routes_file unless files.include?(index.routes_file)
      end
      files.each { |f| scan_file(index, f, w, 0, -1, out) }
      out
    end

    # A controller and its views share instance variables.
    #: (AppIndex, String) -> Array[String]
    def self.ivar_files(index, rel)
      out = Text.strs
      out << rel
      dir = ""
      if rel.start_with?("app/views/")
        dir = File.dirname(rel.delete_prefix("app/views/"))
        cname = index.controller_paths[dir]
        c = cname.nil? ? nil : index.controllers[cname]
        out << c.file unless c.nil? || out.include?(c.file)
      else
        c = index.controller_for_file(rel)
        dir = c.nil? ? "" : Text.underscore(c.name.delete_suffix("Controller"))
      end
      unless dir.empty?
        index.view_files.each { |f| out << f if f.start_with?("app/views/#{dir}/") && !out.include?(f) }
      end
      out
    end

    # The word's occurrences in a file's code (strings and comments left
    # out; a `:symbol` and a `key:` count), within lines from..to (-1: all).
    #: (AppIndex, String, String, Integer, Integer, Array[Hit]) -> void
    def self.scan_file(index, f, w, from, to, out)
      text = index.text(f)
      return if text.empty? || !text.include?(w)
      lines = Text.lines(text)
      spans = f.end_with?(".erb") ? Spans.erb(lines) : Spans.ruby(lines)
      ivar = w.start_with?("@")
      spans.each do |sp|
        next if sp.line < from || (to >= 0 && sp.line > to)
        b = sp.blank
        pos = 0
        while (i = b.index(w, pos))
          pos = i + w.length
          before = i > 0 ? b[i - 1].to_s : ""
          after = b[i + w.length].to_s
          next if Text.word_char?(after) || after == "?" && !w.end_with?("?") || after == "!" && !w.end_with?("!")
          next if !ivar && (Text.word_char?(before) || before == "@" || before == "$")
          next if ivar && before == "@"
          out << Hit.new(f, sp.line, sp.col + i, w.length)
        end
      end
      # route targets name actions in strings: to: "posts#show"
      return unless f == index.routes_file && !ivar
      lines.each_with_index do |l, ln|
        l.scan(/["'][\w\/]+#(\w+)["']/) do
          md = Regexp.last_match
          out << Hit.new(f, ln, md.begin(1).to_i, w.length) if md[1].to_s == w
        end
      end
    end

    # A new name for what the cursor is on, or "" when it can't be one.
    #: (String, String) -> String
    def self.valid_name(old, name)
      return "" if name.empty? || Checks::KEYWORDS.include?(name)
      return name if old.start_with?("@") && name.match?(/\A@[a-z_]\w*\z/)
      return "@" + name if old.start_with?("@") && name.match?(/\A[a-z_]\w*\z/)
      return name if old.match?(/\A[A-Z]/) && name.match?(/\A[A-Z]\w*\z/)
      return name if old.match?(/\A[a-z_]/) && name.match?(/\A[a-z_]\w*[?!=]?\z/)
      ""
    end

    # ---- workspace symbols ----------------------------------------------------------------

    # Classes, modules, methods and routes whose name contains the query
    # (case ignored; the letters in order also match: "pc" finds PostsController).
    #: (AppIndex, String) -> Array[Hit]
    def self.workspace_symbols(index, query)
      out = [Hit.new("", 0, 0, 0)]
      out.pop
      q = query.downcase
      index.file_classes.each do |file, list|
        list.each do |c|
          unless c.name.empty?
            if fuzzy?(c.name.downcase, q)
              h = Hit.new(file, c.line, c.col, c.short_name.length)
              h.text = (c.is_module ? "module " : "class ") + c.name
              out << h
            end
          end
          c.methods_list.each do |m|
            next unless fuzzy?(m.name.downcase, q)
            h = Hit.new(file, m.line, m.col, m.name.length)
            h.text = "method " + (c.name.empty? ? "" : c.name + (m.singleton ? "." : "#")) + m.name
            out << h
          end
        end
        break if out.length > 500
      end
      index.route_names.each do |n, r|
        next unless fuzzy?((n + "_path").downcase, q)
        h = Hit.new(index.routes_file, r.line, r.col, r.len)
        h.text = "route #{n}_path #{r.verb} #{r.pattern}"
        out << h
      end
      out
    end

    #: (String, String) -> bool
    def self.fuzzy?(name, q)
      return true if q.empty? || name.include?(q)
      i = 0
      name.each_char { |c| i += 1 if i < q.length && c == q[i] }
      i == q.length
    end

    # ---- folding and selection -------------------------------------------------------------

    # [start, end] line pairs: classes, methods, multi-line blocks (do/end by
    # indentation in Ruby; <% ... do %> ... <% end %> and tags in views),
    # runs of comment lines.
    #: (String, String) -> Array[Array[Integer]]
    def self.folding(rel, text)
      out = [[0, 0]]
      out.pop
      lines = Text.lines(text)
      if rel.end_with?(".erb")
        stack = [0]
        stack.pop
        lines.each_with_index do |l, i|
          if l.match?(/<%[-=]?.*\b(do|if|unless|case|while|until|each)\b[^%]*%>/) && !l.match?(/<%[-=]?\s*end\b/) && !l.include?("<% end")
            stack << i unless l.match?(/\bend\s*-?%>/)
          elsif l.match?(/<%-?\s*end\b/) && !stack.empty?
            s = stack.pop.to_i
            out << [s, i - 1] if i - 1 > s
          end
        end
        return out
      end
      return out unless rel.end_with?(".rb")
      Outline.scan(rel, lines).each do |c|
        out << [c.line, c.end_line - 1] if !c.name.empty? && c.end_line - 1 > c.line
        c.methods_list.each { |m| out << [m.line, m.end_line - 1] if m.end_line - 1 > m.line }
      end
      # do ... end blocks by indentation, and comment runs
      opens = [[0, 0]]
      opens.pop
      run = -1
      Text.code_lines(lines).each_with_index do |c, i|
        raw = lines[i].to_s
        if raw.strip.start_with?("#")
          run = i if run < 0
        else
          out << [run, i - 1] if run >= 0 && i - 1 > run
          run = -1
        end
        s = c.rstrip
        next if s.strip.empty?
        ind = Text.indent(s)
        if s.match?(/\bdo(\s*\|[^|]*\|)?\z/) || s.match?(/\A\s*(if|unless|case|while|until|begin)\b/) && !s.match?(/\bend\z/)
          opens << [ind, i]
        elsif s.strip.match?(/\A(end|\})\b/) && !opens.empty? && opens.last[0] == ind
          o = opens.pop.to_a
          out << [o[1].to_i, i - 1] if i - 1 > o[1].to_i
        end
      end
      out << [run, lines.length - 1] if run >= 0 && lines.length - 1 > run
      out.uniq
    end

    # Nested ranges around a position, innermost first: the word, the
    # line's code, the method, the class. Each [line, col, end line, end col].
    #: (String, String, Integer, Integer) -> Array[Array[Integer]]
    def self.selection(rel, text, line, ch)
      out = [[0, 0, 0, 0]]
      out.pop
      lines = Text.lines(text)
      l = lines[line].to_s
      r = Text.word_range(l, ch)
      out << [line, r[0], line, r[1]] if r[1] > r[0]
      ind = Text.indent(l)
      out << [line, ind, line, l.rstrip.length] if l.rstrip.length > ind
      if rel.end_with?(".rb")
        best_m = [-1, -1]
        Outline.scan(rel, lines).reverse.each do |c|
          c.methods_list.each do |m|
            best_m = [m.line, m.end_line] if m.line <= line && line <= m.end_line && (best_m[0] < 0 || m.line > best_m[0])
          end
        end
        out << [best_m[0], 0, best_m[1], lines[best_m[1]].to_s.length] if best_m[0] >= 0
        cs = Outline.scan(rel, lines).select { |c| !c.name.empty? && c.line <= line && line <= c.end_line }
        cs.sort_by { |c| -c.line }.each { |c| out << [c.line, 0, c.end_line, lines[c.end_line].to_s.length] }
      end
      out << [0, 0, lines.length - 1, lines.last.to_s.length]
      out
    end

    # ---- signature help ---------------------------------------------------------------------

    # Inside `name(` ... of a method the app (or Rusp) defines: [label,
    # params joined by "\t", active parameter], [] otherwise.
    #: (AppIndex, String, String, Integer, Integer) -> Array[String]
    def self.signature(index, rel, text, line, ch)
      out = Text.strs
      pre = Text.blank_strings(Text.lines(text)[line].to_s[0, ch].to_s)
      depth = 0
      commas = 0
      i = pre.length - 1
      while i >= 0
        c = pre[i]
        if c == ")" || c == "]" || c == "}"
          depth += 1
        elsif c == "[" || c == "{"
          depth -= 1 if depth > 0
        elsif c == "("
          break if depth == 0
          depth -= 1
        elsif c == "," && depth == 0
          commas += 1
        end
        i -= 1
      end
      return out if i < 0
      m = pre[0, i].to_s.match(/([A-Za-z_]\w*[?!]?)\z/)
      return out if m.nil?
      name = m[1].to_s
      params = ""
      loc = index.app_defs[name]
      src = ""
      if !loc.nil?
        lc = Loc.parse(loc)
        src = Text.lines(index.text(lc.file))[lc.line].to_s
      elsif !(rl = index.rusp_defs[name]).nil?
        lc = Loc.parse(rl)
        p = File.join(index.rusp_home, lc.file)
        src = File.file?(p) ? File.read(p).split("\n")[lc.line].to_s : ""
      end
      dm = src.match(/def\s+(?:self\.)?#{Regexp.escape(name)}\s*\(([^)]*)\)/)
      return out if dm.nil?
      params = dm[1].to_s.strip
      out << "#{name}(#{params})" << Text.split_args(params).join("\t") << commas.to_s
      out
    end

    # ---- document links and code lenses ---------------------------------------------------------

    # render "x" / partial: "x" / layout "x" -> their template; to: "c#a" -> the controller.
    #: (AppIndex, String, String) -> Array[Hit]
    def self.links(index, rel, text)
      out = [Hit.new("", 0, 0, 0)]
      out.pop
      lines = Text.lines(text)
      dir = rel.start_with?("app/views/") ? File.dirname(rel.delete_prefix("app/views/")) : ""
      c = index.controller_for_file(rel)
      cpath = c.nil? ? "" : Text.underscore(c.name.delete_suffix("Controller"))
      lines.each_with_index do |l, i|
        l.scan(/\b(render|partial:|layout)\s*\(?\s*["']([\w\/]+)["']/) do
          md = Regexp.last_match
          name = md[2].to_s
          file = ""
          if md[1].to_s == "layout"
            v = index.layouts[name]
            file = v.nil? ? "" : v.file
          else
            key = index.partial_key(name, dir.empty? ? cpath : dir)
            v = index.partials[key] || index.views[name.include?("/") ? name : cpath + "/" + name]
            file = v.nil? ? "" : v.file
          end
          next if file.empty?
          h = Hit.new(rel, i, md.begin(2).to_i, name.length)
          h.text = file
          out << h
        end
        next unless rel == index.routes_file
        l.scan(/["']([\w\/]+)#(\w+)["']/) do
          md = Regexp.last_match
          cn = index.controller_paths[md[1].to_s]
          k = cn.nil? ? nil : index.controllers[cn]
          next if k.nil?
          h = Hit.new(rel, i, md.begin(1).to_i, md[1].to_s.length + 1 + md[2].to_s.length)
          h.text = k.file
          out << h
        end
      end
      out
    end

    # Above each controller action: the routes that reach it; above each
    # test: "Run test" (the client runs `rusp test FILE:LINE`).
    #: (AppIndex, String, String) -> Array[Hit]
    def self.lenses(index, rel, text)
      out = [Hit.new("", 0, 0, 0)]
      out.pop
      lines = Text.lines(text)
      if rel.start_with?("test/") && rel.end_with?("_test.rb")
        lines.each_with_index do |l, i|
          next unless l.match?(/\A\s*(def test_\w+|test\s+["'])/)
          h = Hit.new(rel, i, Text.indent(l), 0)
          h.text = "Run test"
          out << h
        end
        return out
      end
      c = index.controller_for_file(rel)
      return out if c.nil?
      path = Text.underscore(c.name.delete_suffix("Controller"))
      c.methods_list.each do |m|
        rs = index.routes.select { |r| r.controller == path && r.action == m.name }
        next if rs.empty?
        h = Hit.new(rel, m.line, m.col, m.name.length)
        h.text = rs.map { |r| "#{r.verb} #{r.pattern}" }.uniq.join("  ")
        out << h
      end
      out
    end

    # ---- inlay hints and semantic tokens ---------------------------------------------------------

    # `name = ...` lines Spinel typed: ": Type" after the variable (after a save).
    #: (String, Array[TypeEntry]) -> Array[Hit]
    def self.inlay(text, types)
      out = [Hit.new("", 0, 0, 0)]
      out.pop
      lines = Text.lines(text)
      seen = Text.strs
      types.each do |te|
        next if te.rbs.empty? || te.name.empty? || te.line != te.end_line
        next unless te.kind.include?("Write") || te.kind.include?("Target")
        l = lines[te.line].to_s
        at = l.index(te.name, te.col)
        next if at.nil?
        key = te.line.to_s + ":" + at.to_s
        next if seen.include?(key)
        seen << key
        h = Hit.new("", te.line, at + te.name.length, 0)
        h.text = ": " + te.rbs
        out << h
      end
      out
    end

    TOKEN_TYPES = %w[class method property parameter variable].freeze
    TOKEN_MODIFIERS = %w[declaration readonly].freeze

    # Constants (class), method definitions (method, declaration), instance
    # variables (property), as LSP's relative integers.
    #: (String, String) -> Array[Integer]
    def self.tokens(rel, text)
      data = [0]
      data.pop
      lines = Text.lines(text)
      spans = rel.end_with?(".erb") ? Spans.erb(lines) : Spans.ruby(lines)
      found = [[0, 0, 0, 0, 0]]
      found.pop
      spans.each do |sp|
        sp.blank.scan(/(?<![\w:@$])(@?)([A-Z]\w*|[a-z_]\w*[?!]?)/) do
          md = Regexp.last_match
          w = md[2].to_s
          at = md.begin(0).to_i
          if md[1].to_s == "@"
            found << [sp.line, sp.col + at, w.length + 1, 2, 0]
          elsif w.match?(/\A[A-Z]/)
            found << [sp.line, sp.col + at, w.length, 0, 0]
          elsif at >= 4 && sp.blank[0, at].to_s.match?(/\bdef\s+(self\.)?\z/)
            found << [sp.line, sp.col + at, w.length, 1, 1]
          end
        end
      end
      pl = 0
      pc = 0
      found.sort_by { |f| [f[0], f[1]] }.each do |f|
        dl = f[0] - pl
        dc = dl == 0 ? f[1] - pc : f[1]
        data << dl << dc << f[2] << f[3] << f[4]
        pl = f[0]
        pc = f[1]
      end
      data
    end

    # ---- call hierarchy -----------------------------------------------------------------------

    # The app's methods that call name: [file, method line, method col, name, owner].
    #: (AppIndex, String) -> Array[Hit]
    def self.callers(index, name)
      out = [Hit.new("", 0, 0, 0)]
      out.pop
      index.file_classes.each do |file, list|
        list.each do |c|
          c.methods_list.each do |m|
            next unless m.calls.include?(name)
            h = Hit.new(file, m.line, m.col, m.name.length)
            h.text = (c.name.empty? ? "" : c.name + "#") + m.name
            out << h
          end
        end
      end
      out
    end

    # The app's methods name calls (by name).
    #: (AppIndex, String) -> Array[Hit]
    def self.callees(index, name)
      out = [Hit.new("", 0, 0, 0)]
      out.pop
      done = Text.strs
      index.file_classes.each do |_file, list|
        list.each do |c|
          c.methods_list.each do |m|
            next unless m.name == name
            m.calls.each do |n|
              loc = index.app_defs[n]
              next if loc.nil? || done.include?(n)
              done << n
              lc = Loc.parse(loc)
              h = Hit.new(lc.file, lc.line, lc.col, n.length)
              h.text = n
              out << h
            end
          end
        end
      end
      out
    end

    # ---- formatting ---------------------------------------------------------------------------

    # One line of Ruby in the omakase style (rubocop-rails-omakase's
    # defaults): "double quotes" for a plain 'string', spaces inside the
    # brackets of an array literal ([ 1, 2 ]) and inside braces ({ a: 1 },
    # { |x| x }). Only what can't change the program.
    #: (String) -> String
    def self.style_line(l)
      b = Text.blank_strings(l)
      return l if b.length != l.length
      edits = [[0, 0, 0]] # [at, length, which: 0 a double-quoted copy, 1 "[ ", 2 " ]", 3 "{ ", 4 " }"]
      edits.pop
      i = 0
      while i < b.length
        c = b[i]
        if c == "'"
          j = b.index("'", i + 1)
          break if j.nil?
          body = l[i + 1, j - i - 1].to_s
          prev = i > 0 ? b[i - 1].to_s : ""
          edits << [i, j - i + 1, 0] unless body.include?("\"") || body.include?("\\") || body.include?("#") || prev == "?" || prev == "%"
          i = j + 1
          next
        end
        if c == "[" || c == "{"
          close = Checks.matching(b, i)
          if close > i + 1
            prev = b[0, i].to_s.rstrip[-1].to_s
            literal = c == "{" ? prev != "#" : !(Text.word_char?(prev) || prev == ")" || prev == "]" || prev == "}" || prev == "?" || prev == "!")
            inner = b[i + 1, close - i - 1].to_s
            if literal && !inner.strip.empty?
              edits << [i + 1, 0, c == "[" ? 1 : 3] unless inner.start_with?(" ")
              edits << [close, 0, c == "[" ? 2 : 4] unless inner.end_with?(" ")
            end
          end
        end
        i += 1
      end
      return l if edits.empty?
      out = l
      edits.sort_by { |e| -e[0] }.each do |e|
        at = e[0]
        rep = case e[2]
              when 0 then "\"" + out[at + 1, e[1] - 2].to_s + "\""
              when 1, 3 then " "
              else " "
              end
        out = out[0, at].to_s + rep + out[at + e[1], out.length - at - e[1]].to_s
      end
      out
    end

    # The text with what a formatter can fix without changing the code:
    # trailing spaces, tabs in the indentation (two spaces), one final
    # newline, at most one blank line in a row, and in Ruby the omakase
    # style of style_line.
    #: (String, String) -> String
    def self.formatted(rel, text)
      out = Text.strs
      blank = 0
      ruby = rel.end_with?(".rb")
      in_doc = ""
      text.split("\n", -1).each do |l0|
        l = l0.end_with?("\r") ? l0[0, l0.length - 1].to_s : l0
        unless in_doc.empty?
          out << l
          in_doc = "" if l.strip == in_doc
          next
        end
        if ruby && (m = l.match(/<<[~-]?(['"]?)([A-Z_]+)\1/))
          in_doc = m[2].to_s
        end
        ind = Text.indent(l)
        lead = l[0, ind].to_s.gsub("\t", "  ")
        l = (lead + l[ind, l.length - ind].to_s).rstrip
        l = style_line(l) if ruby && in_doc.empty? && !l.lstrip.start_with?("#")
        if l.empty?
          blank += 1
          next if ruby && blank > 1
        else
          blank = 0
        end
        out << l
      end
      out.pop while !out.empty? && out.last.empty?
      out.join("\n") + "\n"
    end
  end
end
