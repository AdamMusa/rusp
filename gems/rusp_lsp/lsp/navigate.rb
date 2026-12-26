# Go to definition, hover and document symbols.
module RuspLsp
  # A position Spinel typed: the node's range (0-based lines and columns),
  # its name, kind and inferred type, and for a method its signature.
  class TypeEntry
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :end_line #: Integer
    attr_accessor :end_col #: Integer
    attr_accessor :name #: String
    attr_accessor :kind #: String
    attr_accessor :rbs #: String
    attr_accessor :signature #: String
    attr_accessor :owner #: String

    #: (Integer, Integer, Integer, Integer) -> void
    def initialize(line, col, end_line, end_col)
      @line = line
      @col = col
      @end_line = end_line
      @end_col = end_col
      @name = ""
      @kind = ""
      @rbs = ""
      @signature = ""
      @owner = ""
    end

    #: (Integer, Integer) -> bool
    def covers?(l, c)
      return false if l < @line || l > @end_line
      return false if l == @line && c < @col
      return false if l == @end_line && c > @end_col
      true
    end

    # A size for "smallest enclosing".
    #: () -> Integer
    def extent
      (@end_line - @line) * 10_000 + (@end_col - @col)
    end
  end

  # A document symbol, with its children.
  class Sym
    attr_accessor :name #: String
    attr_accessor :kind #: Integer
    attr_accessor :detail #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :end_line #: Integer
    attr_accessor :sel_col #: Integer
    attr_accessor :sel_len #: Integer
    attr_accessor :children #: Array[Sym]

    #: (String, Integer, String, Integer, Integer, Integer) -> void
    def initialize(name, kind, detail, line, col, end_line)
      @name = name
      @kind = kind
      @detail = detail
      @line = line
      @col = col
      @end_line = end_line
      @sel_col = col
      @sel_len = name.length
      @children = [self]
      @children.pop
    end
  end

  module Navigate
    # What the cursor is on: [kind, text, call] where kind is "string",
    # "symbol", "const", "ivar" or "word", call the method the literal is an
    # argument of ("render", "layout", "t", "to", "class_name"...) or "".
    #: (String, Integer) -> Array[String]
    def self.target(l, ch)
      out = Text.strs
      # a string literal around the cursor
      q = 0
      quote = ""
      start = -1
      i = 0
      while i < l.length
        c = l[i].to_s
        if quote.empty? && (c == "\"" || c == "'")
          quote = c
          start = i
        elsif !quote.empty? && c == "\\"
          i += 1
        elsif !quote.empty? && c == quote
          if start < ch && ch <= i
            pre = l[0, start].to_s
            call = ""
            if (m = pre.match(/(\w+):\s*\z/))
              call = m[1].to_s
            elsif (m = pre.match(/(?:\A|[^\w.])((?:I18n\.)?\w+[?!]?)\s*\(?\s*\z/))
              call = m[1].to_s
            elsif (m = pre.match(/\b(render|layout)\b.*,\s*\z/))
              call = m[1].to_s
            end
            out << "string" << l[start + 1, i - start - 1].to_s << call << (start + 1).to_s
            return out
          end
          quote = ""
        end
        i += 1
        q += 1
      end
      r = Text.word_range(l, ch)
      w = l[r[0], r[1] - r[0]].to_s
      if r[0] > 0 && l[r[0] - 1] == ":" && (r[0] < 2 || l[r[0] - 2] != ":")
        pre = l[0, r[0] - 1].to_s
        m = pre.match(/\A\s*(\w+)/)
        out << "symbol" << w << (m.nil? ? "" : m[1].to_s) << r[0].to_s
        return out
      end
      if r[0] > 0 && l[r[0] - 1] == "@"
        out << "ivar" << w << "" << (r[0] - 1).to_s
        return out
      end
      if w.match?(/\A[A-Z]/)
        # the whole constant path: Api::NotesController
        s = r[0]
        while s >= 2 && l[s - 2, 2] == "::"
          s -= 2
          s -= 1 while s > 0 && Text.word_char?(l[s - 1].to_s)
        end
        e = r[1]
        while l[e, 2] == "::"
          e += 2
          e += 1 while e < l.length && Text.word_char?(l[e].to_s)
        end
        out << "const" << l[s, e - s].to_s << "" << s.to_s
        return out
      end
      recv = ""
      if r[0] > 0 && l[r[0] - 1] == "."
        m = l[0, r[0] - 1].to_s.match(/(@?\w+)\z/)
        recv = m.nil? ? "?" : m[1].to_s
      end
      out << "word" << w << recv << r[0].to_s
      out
    end

    #: (AppIndex, String) -> Loc
    def self.file_loc(index, rel)
      Loc.new(rel, 0, 0)
    end

    #: (AppIndex, String, String, Integer, Integer) -> Array[Loc]
    def self.definition(index, rel, text, line, ch)
      out = [Loc.new("", 0, 0)]
      out.pop
      lines = Text.lines(text)
      l = lines[line].to_s
      t = target(l, ch)
      return out if t.empty? || t[1].empty?
      kind = t[0]
      word = t[1]
      call = t[2]
      case kind
      when "string"
        if call == "render" || call == "partial" || (call == "layout" && rel.end_with?(".erb"))
          dir = rel.start_with?("app/views/") ? File.dirname(rel.delete_prefix("app/views/")) : ""
          c = index.controller_for_file(rel)
          cpath = c.nil? ? "" : Text.underscore(c.name.delete_suffix("Controller"))
          if c && call == "render" && !l.match?(/render\s*\(?\s*partial:/)
            key = word.include?("/") ? word : cpath + "/" + word
            v = index.views[key]
            out << file_loc(index, v.file) unless v.nil?
          end
          pk = index.partial_key(word, dir.empty? ? cpath : dir)
          pv = index.partials[pk]
          out << file_loc(index, pv.file) unless pv.nil?
          if out.empty?
            index.partials.each { |k, v| out << file_loc(index, v.file) if k.end_with?("/" + word) }
          end
        elsif call == "layout"
          v = index.layouts[word]
          out << file_loc(index, v.file) unless v.nil?
        elsif call == "t" || call == "translate" || call == "I18n.t"
          key = word
          if key.start_with?(".") && rel.start_with?("app/views/")
            r = rel.delete_prefix("app/views/").sub(/\..*\z/, "")
            d = File.dirname(r)
            key = (d == "." ? "" : d.tr("/", ".") + ".") + File.basename(r).delete_prefix("_") + key
          end
          loc = index.locale_keys[key]
          out << Loc.parse(loc) unless loc.nil?
        elsif call == "to" || word.match?(/\A[\w\/]+#\w+\z/)
          h = word.index("#")
          return out if h.nil?
          action_loc(index, word[0, h].to_s, word[(h + 1)..].to_s, out)
        elsif call == "class_name"
          class_loc(index, word, "", out)
        end
      when "symbol"
        symbol_definition(index, rel, word, call, out)
      when "const"
        scope = ""
        own = index.file_classes[rel]
        unless own.nil?
          c = Checks.enclosing(own, line)
          scope = c.nil? ? "" : c.name
        end
        class_loc(index, word, scope, out)
      when "word"
        if word.match?(/_(path|url)\z/)
          r = index.route_names[word.sub(/_(path|url)\z/, "")]
          unless r.nil?
            out << Loc.new(index.routes_file, r.line, r.col)
            return out
          end
        end
        recv = call
        if !recv.empty? && recv != "?"
          m = Complete.guess_model(index, recv.delete_prefix("@"))
          if m && (col = index.schema.column(m.table, word))
            out << Loc.new(col.file, col.line, 0)
            return out
          end
          if m && (a = m.assoc(word))
            out << Loc.new(a.file, a.line, a.col)
            return out
          end
        end
        c = index.controller_for_file(rel)
        if c
          mi = index.controller_methods(c.name)[word]
          unless mi.nil?
            index.chain(c.name).each { |k| return out << Loc.new(k.file, mi.line, mi.col) if k.methods_list.include?(mi) }
          end
        end
        m = index.model_for_file(rel)
        if m
          col = index.schema.column(m.table, word)
          return out << Loc.new(col.file, col.line, 0) unless col.nil?
        end
        loc = index.helper_defs[word] || index.app_defs[word]
        unless loc.nil?
          out << Loc.parse(loc)
          return out
        end
        rl = index.rusp_defs[word]
        unless rl.nil?
          lc = Loc.parse(rl)
          out << Loc.new(File.join(index.rusp_home, lc.file), lc.line, lc.col)
        end
      end
      out
    end

    #: (AppIndex, String, String, Array[Loc]) -> void
    def self.action_loc(index, path, action, out)
      cname = index.controller_paths[path]
      if cname.nil?
        return
      end
      mi = index.controller_methods(cname)[action]
      if mi.nil?
        v = index.views[path + "/" + action]
        out << Loc.new(v.file, 0, 0) unless v.nil?
        c = index.controllers[cname]
        out << Loc.new(c.file, c.line, c.col) if out.empty? && !c.nil?
        return
      end
      index.chain(cname).each do |k|
        if k.methods_list.include?(mi)
          out << Loc.new(k.file, mi.line, mi.col)
          return
        end
      end
    end

    #: (AppIndex, String, String, Array[Loc]) -> void
    def self.class_loc(index, name, scope, out)
      full = index.resolve_const(name, scope)
      list = index.classes[full] || index.classes[name]
      return if list.nil?
      list.each { |c| out << Loc.new(c.file, c.line, c.col) }
    end

    #: (AppIndex, String, String, String, Array[Loc]) -> void
    def self.symbol_definition(index, rel, word, decl, out)
      if rel == index.routes_file && (decl == "resources" || decl == "resource")
        path = decl == "resource" ? Text.pluralize(word) : word
        index.controller_paths.each do |p, cname|
          next unless p == path || p.end_with?("/" + path)
          c = index.controllers[cname]
          out << Loc.new(c.file, c.line, c.col) unless c.nil?
        end
        return
      end
      if AppIndex::ASSOC_MACROS.include?(decl) && (m = index.model_for_file(rel)) && (a = m.assoc(word))
        class_loc(index, a.target, m.name, out)
        return
      end
      if (m = index.model_for_file(rel))
        col = index.schema.column(m.table, word)
        if col
          out << Loc.new(col.file, col.line, 0)
          return
        end
        m.klass.methods_list.each { |mi| return out << Loc.new(m.klass.file, mi.line, mi.col) if mi.name == word }
      end
      c = index.controller_for_file(rel)
      if c
        mi = index.controller_methods(c.name)[word]
        unless mi.nil?
          index.chain(c.name).each { |k| return out << Loc.new(k.file, mi.line, mi.col) if k.methods_list.include?(mi) }
        end
        cpath = Text.underscore(c.name.delete_suffix("Controller"))
        v = index.views[cpath + "/" + word]
        out << Loc.new(v.file, 0, 0) unless v.nil?
        return
      end
      loc = index.app_defs[word]
      out << Loc.parse(loc) unless loc.nil?
    end

    # ---- hover ------------------------------------------------------------------

    #: (AppIndex, String, String, Integer, Integer, Array[TypeEntry]) -> String
    def self.hover(index, rel, text, line, ch, types)
      lines = Text.lines(text)
      l = lines[line].to_s
      t = target(l, ch)
      return "" if t.empty? || t[1].empty?
      kind = t[0]
      word = t[1]
      if kind == "word" && word.match?(/_(path|url)\z/)
        r = index.route_names[word.sub(/_(path|url)\z/, "")]
        return "```\n#{r.verb} #{r.pattern}  ->  #{r.target}\n```\nroute `#{r.name}` (#{index.routes_file}:#{r.line + 1})" unless r.nil?
      end
      if kind == "const"
        own = index.file_classes[rel]
        scope = ""
        unless own.nil?
          c = Checks.enclosing(own, line)
          scope = c.nil? ? "" : c.name
        end
        m = index.model(word, scope)
        unless m.nil?
          cols = index.schema.tables[m.table]
          s = +"```ruby\nclass #{m.name} < #{m.klass.parent}\n```\ntable `#{m.table}`"
          unless cols.nil?
            s << "\n\n" << cols.map { |c| "- `#{c.name}` #{c.type}" }.join("\n")
          end
          s << "\n\nassociations: " << m.assocs.map { |a| "#{a.kind} :#{a.name}" }.join(", ") unless m.assocs.empty?
          return s
        end
      end
      if kind == "symbol" || kind == "word"
        m = index.model_for_file(rel)
        m = Complete.guess_model(index, t[2].delete_prefix("@")) if kind == "word" && !t[2].empty? && t[2] != "?"
        if m && (col = index.schema.column(m.table, word))
          return "```ruby\n#{m.table}.#{col.name}: #{col.type}\n```\ncolumn of `#{m.name}` (#{col.file}:#{col.line + 1})"
        end
      end
      # Spinel's inferred type at this position
      best = nil
      types.each do |te|
        next unless te.covers?(line, ch)
        next if te.rbs.empty? || te.kind == "StatementsNode"
        best = te if best.nil? || te.extent <= best.extent
      end
      unless best.nil?
        if best.kind == "DefNode"
          return "```ruby\n#{best.owner.empty? ? "" : best.owner + "#"}#{best.name}: #{best.signature}\n```\nSpinel's inferred signature"
        end
        label = best.name.empty? ? word : best.name
        return "```ruby\n#{label}: #{best.rbs}\n```\nSpinel's inferred type"
      end
      if kind == "word"
        rl = index.rusp_defs[word]
        unless rl.nil?
          lc = Loc.parse(rl)
          src = File.join(index.rusp_home, lc.file)
          sig = File.file?(src) ? File.read(src).split("\n")[lc.line].to_s.strip : ""
          return "```ruby\n#{sig}\n```\nRusp (#{lc.file}:#{lc.line + 1})"
        end
      end
      ""
    end

    # ---- symbols ----------------------------------------------------------------

    #: (AppIndex, String, String) -> Array[Sym]
    def self.symbols(index, rel, text)
      out = [Sym.new("", 0, "", 0, 0, 0)]
      out.pop
      lines = Text.lines(text)
      if rel == index.routes_file
        index.routes.each do |r|
          name = "#{r.verb} #{r.pattern}"
          s = Sym.new(name, 12, "#{r.target}#{r.name.empty? ? "" : "  (" + r.name + "_path)"}", r.line, r.col, r.line)
          s.sel_len = r.len
          out << s
        end
        return out if rel != "app.rb"
      end
      return out unless rel.end_with?(".rb")
      Outline.scan(rel, lines).each do |c|
        holder = out
        unless c.name.empty?
          cs = Sym.new(c.name, c.is_module ? 2 : 5, c.parent.empty? ? "" : "< " + c.parent, c.line, c.col, c.end_line)
          cs.sel_col = lines[c.line].to_s.index(c.short_name).to_i
          cs.sel_len = c.short_name.length
          out << cs
          holder = cs.children
        end
        c.macros.each do |mc|
          next unless AppIndex::ASSOC_MACROS.include?(mc.name) || mc.name == "scope" || Checks::VALIDATES.include?(mc.name) ||
                      Checks::CONTROLLER_CALLBACKS.include?(mc.name) || mc.name == "layout"
          s = Sym.new("#{mc.name} #{mc.args.split(",")[0].to_s.strip}", mc.name == "scope" ? 6 : 7, "", mc.line, mc.col, mc.line)
          s.sel_len = mc.name.length
          holder << s
        end
        c.methods_list.each do |m|
          s = Sym.new((m.singleton ? "self." : "") + m.name, m.name == "initialize" ? 9 : 6, m.visibility == "public" ? "" : m.visibility, m.line, Text.indent(lines[m.line].to_s), m.end_line)
          s.sel_col = m.col
          s.sel_len = m.name.length
          holder << s
        end
      end
      out
    end
  end
end
