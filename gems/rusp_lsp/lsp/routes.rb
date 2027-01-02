# config/routes.rb read without running it: the routes Rusp's router
# (lib/rusp/routing/router.rb) draws from the same DSL, with the line of
# each declaration. Names follow the router: a route has a helper only when
# the router names it (resources, resource, root, `as:`).
module RuspLsp
  class RouteEntry
    attr_accessor :name #: String
    attr_accessor :verb #: String
    attr_accessor :pattern #: String
    attr_accessor :controller #: String
    attr_accessor :action #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :len #: Integer
    attr_accessor :decl #: String

    #: (String, String, String, String, String, Integer, Integer, Integer, String) -> void
    def initialize(name, verb, pattern, controller, action, line, col, len, decl)
      @name = name
      @verb = verb
      @pattern = pattern
      @controller = controller
      @action = action
      @line = line
      @col = col
      @len = len
      @decl = decl
    end

    #: () -> String
    def target
      @controller + "#" + @action
    end
  end

  # One statement of the routes file, with the statements of its block.
  class RouteStmt
    attr_accessor :name #: String
    attr_accessor :args #: Array[String]
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :len #: Integer
    attr_accessor :text #: String
    attr_accessor :block #: bool
    attr_accessor :children #: Array[RouteStmt]

    #: (String, Array[String], Integer, Integer, Integer, String) -> void
    def initialize(name, args, line, col, len, text)
      @name = name
      @args = args
      @line = line
      @col = col
      @len = len
      @text = text
      @block = false
      @children = [self]
      @children.pop
    end

    # The value of keyword argument k ("" when absent).
    #: (String) -> String
    def kw(k)
      @args.each do |a|
        if (m = a.match(/\A:?(\w+)(?::\s*|\s*=>\s*)(.*)\z/m)) && m[1].to_s == k && !a.start_with?("\"")
          return m[2].to_s.strip
        end
      end
      ""
    end

    # The positional arguments (no `key:`).
    #: () -> Array[String]
    def positional
      @args.reject { |a| a.match?(/\A:?\w+(?::\s|\s*=>)/) || a.match?(/\A\w+:\z/) }
    end
  end

  class RoutesParser
    RESOURCE_ACTIONS = %w[index create new edit show update destroy].freeze
    SINGULAR_ACTIONS = %w[create new edit show update destroy].freeze

    attr_reader :routes #: Array[RouteEntry]
    attr_reader :names #: Hash[String, RouteEntry]

    #: () -> void
    def initialize
      @routes = [RouteEntry.new("", "", "", "", "", 0, 0, 0, "")]
      @routes.pop
      @names = { "" => RouteEntry.new("", "", "", "", "", 0, 0, 0, "") }
      @names.delete("")
      @path_scope = Text.strs
      @module_scope = Text.strs
      @as_scope = Text.strs
      @shallow = [false]
      @shallow.pop
      # [plural, singular, controller, segment, key, member base, child path]
      @resource_stack = [Text.strs]
      @resource_stack.pop
      @concerns = { "" => [RouteStmt.new("", Text.strs, 0, 0, 0, "")] }
      @concerns.delete("")
    end

    # Reads the routes from the lines of a file: the statements inside its
    # `Rusp.routes do` (or `...routes.draw do`) block.
    #: (Array[String]) -> void
    def parse(lines)
      code = Text.code_lines(lines)
      top = RouteStmt.new("", Text.strs, 0, 0, 0, "")
      stack = [top]
      inside = false
      depth_at_routes = -1
      i = 0
      n = code.length
      while i < n
        c = code[i]
        s = c.strip
        if s.empty?
          i += 1
          next
        end
        first = i
        while (s.end_with?(",") || s.end_with?("\\") || Outline.open_brackets(s) > 0) && i + 1 < n
          i += 1
          s = s.delete_suffix("\\") + " " + code[i].strip
        end
        ind = Text.indent(c)
        b = Text.blank_strings(s)
        opens = b.match?(/\bdo\s*(\|[^|]*\|)?\s*\z/) || b.match?(/\A(if|unless|case|while|until|begin|for)\b/)
        if b.match?(/\Aend\b/)
          if inside
            stack.pop
            inside = false if stack.length == depth_at_routes
          end
          i += 1
          next
        end
        if !inside
          if b.match?(/\.routes(\.draw)?\s+do\b|\.routes(\.draw)?\s*\{|\broutes\.draw\s+do\b/) || b.match?(/\ARusp\.routes\b/)
            inside = true
            depth_at_routes = stack.length
            st = RouteStmt.new("routes", Text.strs, first, ind, 0, s)
            st.block = true
            stack.last.children << st
            stack << st
          end
          i += 1
          next
        end
        st = statement(s, first, ind)
        st.block = opens
        stack.last.children << st
        stack << st if opens
        i += 1
      end
      top.children.each { |r| run_block(r) if r.name == "routes" }
    end

    #: (String, Integer, Integer) -> RouteStmt
    def statement(s, line, ind)
      body = s.sub(/\s*\bdo\s*(\|[^|]*\|)?\s*\z/, "")
      m = body.match(/\A([a-z_]\w*[?!]?)(.*)\z/m)
      return RouteStmt.new("", Text.strs, line, ind, 0, s) if m.nil?
      name = m[1].to_s
      rest = m[2].to_s.strip
      rest = rest[1, rest.length - 2].to_s if rest.start_with?("(") && rest.end_with?(")") && Outline.open_brackets(rest[1, rest.length - 2].to_s) == 0
      args = Text.split_args(rest)
      first_end = name.length
      a0 = args.empty? ? "" : args[0]
      len = a0.empty? ? first_end : (s.index(a0).to_i + a0.length)
      RouteStmt.new(name, args, line, ind, len, s)
    end

    #: (RouteStmt) -> void
    def run_block(st)
      st.children.each { |c| run(c) }
    end

    #: (RouteStmt) -> void
    def run(st)
      case st.name
      when "root"
        t = st.kw("to")
        t = st.positional.empty? ? "" : st.positional[0] if t.empty?
        t = name_of(t)
        add("GET", "/", t, "root", st, false) unless t.empty?
      when "get", "post", "put", "patch", "delete"
        map(st.name.upcase, st)
      when "match"
        via = Text.literal_names(st.kw("via"))
        via = %w[get] if via.empty?
        via = %w[get post put patch delete] if via == ["all"]
        via.each { |v| map(v.upcase, st) }
      when "namespace"
        nm = st.positional.empty? ? "" : name_of(st.positional[0])
        pth = st.kw("path").empty? ? nm : name_of(st.kw("path"))
        as = st.kw("as").empty? ? nm : name_of(st.kw("as"))
        @path_scope.push(normalize(pth))
        @module_scope.push(nm)
        @as_scope.push(as)
        run_block(st)
        @as_scope.pop
        @module_scope.pop
        @path_scope.pop
      when "scope", "api_version"
        pth = st.kw("path")
        pth = st.positional[0] if pth.empty? && st.name == "scope" && !st.positional.empty?
        pth = name_of(pth)
        mod = name_of(st.kw("module"))
        mod = "v" + st.positional[0].strip.delete_prefix(":").delete("\"'") if mod.empty? && st.name == "api_version" && !st.positional.empty?
        as = name_of(st.kw("as"))
        @path_scope.push(pth.empty? ? "" : normalize(pth))
        @module_scope.push(mod) unless mod.empty?
        @as_scope.push(as) unless as.empty?
        run_block(st)
        @as_scope.pop unless as.empty?
        @module_scope.pop unless mod.empty?
        @path_scope.pop
      when "concern"
        @concerns[name_of(st.positional.empty? ? "" : st.positional[0])] = st.children
      when "concerns"
        st.positional.each { |c| Text.literal_names(c).each { |n| replay(n) } }
      when "resources"
        resources(st)
      when "resource"
        resource(st)
      when "member", "collection"
        top = @resource_stack.last
        if top.nil?
          run_block(st)
        else
          @path_scope.pop
          @path_scope.push(st.name == "member" ? "\0" + top[5] + (top[4].empty? ? "" : "/:" + top[4]) : top[3])
          run_block(st)
          @path_scope.pop
          @path_scope.push(top[6])
        end
      else
        run_block(st) if st.block # constraints, defaults, if, each...: their routes count
      end
    end

    #: (String) -> void
    def replay(n)
      list = @concerns[n]
      return if list.nil?
      list.each { |c| run(c) }
    end

    # A literal's name: :posts / "posts" / 'posts' -> posts; else "".
    #: (String) -> String
    def name_of(v)
      l = Text.literal_names(v)
      l.length == 1 ? l[0] : ""
    end

    #: (String, RouteStmt) -> void
    def map(verb, st)
      pos = st.positional
      return if pos.empty?
      p = name_of(pos[0])
      return if p.empty? && !pos[0].start_with?("\"")
      to = st.kw("to")
      as = name_of(st.kw("as"))
      top = @resource_stack.last
      if to.start_with?("redirect")
        add(verb, scoped_path(normalize(p)), "rusp/redirect#show", as, st, false)
        return
      end
      target = name_of(to)
      if target.empty?
        # `get :preview` inside member/collection -> posts#preview
        if top.nil?
          ctrl = name_of(st.kw("controller"))
          act = name_of(st.kw("action"))
          return if ctrl.empty? || act.empty?
          target = ctrl + "#" + act
        else
          target = top[2] + "#" + p.delete_prefix("/")
        end
      elsif !@module_scope.empty? && !target.include?("/")
        target = @module_scope.join("/") + "/" + target
      end
      add(verb, scoped_path(normalize(p)), target, as, st, false)
    end

    #: (RouteStmt) -> void
    def resources(st)
      st.positional.each do |arg|
        plural = name_of(arg)
        next if plural.empty?
        singular = Text.singularize(plural)
        as = name_of(st.kw("as"))
        hname = as.empty? ? plural : as
        hsing = as.empty? ? singular : Text.singularize(as)
        cn = name_of(st.kw("controller"))
        ctrl = controller_for(cn.empty? ? plural : cn)
        pth = name_of(st.kw("path"))
        seg = "/" + (pth.empty? ? plural : pth.delete_prefix("/"))
        key = name_of(st.kw("param"))
        key = "id" if key.empty?
        base = scoped_path(seg)
        sh = st.kw("shallow") == "true" || (!@shallow.empty? && @shallow.last)
        member_base = sh && !@resource_stack.empty? ? shallow_path(seg) : base
        shallow_member = member_base != base
        acts = pick(RESOURCE_ACTIONS, st)
        acts.each do |a|
          case a
          when "index" then add("GET", base, ctrl + "#index", hname, st, false)
          when "create" then add("POST", base, ctrl + "#create", acts.include?("index") ? "" : hname, st, false)
          when "new" then add("GET", base + "/new", ctrl + "#new", "new_" + hsing, st, false)
          when "show" then add("GET", member_base + "/:" + key, ctrl + "#show", hsing, st, shallow_member)
          when "edit" then add("GET", member_base + "/:" + key + "/edit", ctrl + "#edit", "edit_" + hsing, st, shallow_member)
          when "update"
            add("PATCH", member_base + "/:" + key, ctrl + "#update", acts.include?("show") ? "" : hsing, st, shallow_member)
            add("PUT", member_base + "/:" + key, ctrl + "#update", "", st, false)
          when "destroy"
            nm = acts.include?("show") || acts.include?("update") ? "" : hsing
            add("DELETE", member_base + "/:" + key, ctrl + "#destroy", nm, st, shallow_member)
          end
        end
        concerns = st.kw("concerns")
        next unless st.block || !concerns.empty?
        child = member_base == base ? seg + "/:" + singular + "_id" : "\0" + member_base + "/:" + singular + "_id"
        entry = Text.strs
        [plural, singular, ctrl, seg, key, member_base, child].each { |x| entry << x }
        @resource_stack.push(entry)
        @path_scope.push(child)
        @shallow.push(sh)
        Text.literal_names(concerns).each { |c| replay(c) }
        run_block(st)
        @shallow.pop
        @path_scope.pop
        @resource_stack.pop
      end
    end

    #: (RouteStmt) -> void
    def resource(st)
      st.positional.each do |arg|
        singular = name_of(arg)
        next if singular.empty?
        cn = name_of(st.kw("controller"))
        ctrl = controller_for(cn.empty? ? Text.pluralize(singular) : cn)
        pth = name_of(st.kw("path"))
        seg = "/" + (pth.empty? ? singular : pth.delete_prefix("/"))
        base = scoped_path(seg)
        if st.block
          entry = Text.strs
          [singular, singular, ctrl, seg, "", base, seg].each { |x| entry << x }
          @resource_stack.push(entry)
          @path_scope.push(seg)
          @shallow.push(false)
          run_block(st)
          @shallow.pop
          @path_scope.pop
          @resource_stack.pop
        end
        acts = pick(SINGULAR_ACTIONS, st)
        acts.each do |a|
          case a
          when "show" then add("GET", base, ctrl + "#show", singular, st, false)
          when "create" then add("POST", base, ctrl + "#create", acts.include?("show") ? "" : singular, st, false)
          when "new" then add("GET", base + "/new", ctrl + "#new", "new_" + singular, st, false)
          when "edit" then add("GET", base + "/edit", ctrl + "#edit", "edit_" + singular, st, false)
          when "update"
            add("PATCH", base, ctrl + "#update", acts.include?("show") || acts.include?("create") ? "" : singular, st, false)
            add("PUT", base, ctrl + "#update", "", st, false)
          when "destroy"
            nm = acts.include?("show") || acts.include?("create") || acts.include?("update") ? "" : singular
            add("DELETE", base, ctrl + "#destroy", nm, st, false)
          end
        end
      end
    end

    #: (Array[String], RouteStmt) -> Array[String]
    def pick(all, st)
      only = Text.literal_names(st.kw("only"))
      except = Text.literal_names(st.kw("except"))
      return all.select { |a| only.include?(a) } unless st.kw("only").empty?
      return all.reject { |a| except.include?(a) } unless st.kw("except").empty?
      all
    end

    #: (String) -> String
    def shallow_path(seg)
      depth = @path_scope.size - @resource_stack.size
      (depth > 0 ? @path_scope[0, depth].to_a.join : "") + seg
    end

    #: (String) -> String
    def normalize(path)
      p = path
      p = "/" + p unless p.start_with?("/")
      p = p[0, p.length - 1].to_s if p.length > 1 && p.end_with?("/")
      p
    end

    #: (String) -> String
    def scoped_path(p)
      return p if @path_scope.empty?
      start = 0
      @path_scope.each_with_index { |e, i| start = i if e.start_with?("\0") }
      full = @path_scope[start, @path_scope.size - start].to_a.join.delete_prefix("\0") + (p == "/" ? "" : p)
      full.empty? ? "/" : full
    end

    #: (String) -> String
    def controller_for(plural)
      @module_scope.empty? ? plural : @module_scope.join("/") + "/" + plural
    end

    #: (String, String, String, String, RouteStmt, bool) -> void
    def add(verb, pattern, target, name, st, shallow_member)
      hash = target.index("#")
      return if hash.nil?
      nm = name
      short = ""
      unless nm.empty?
        prefix = @as_scope.reject { |x| x.empty? }
        short = prefix.empty? ? nm : prefix.join("_") + "_" + nm
        if !shallow_member && !@resource_stack.empty? && nm != "root"
          parents = @resource_stack.map { |t| t[1] }.join("_")
          nm = if nm.start_with?("new_") then "new_" + parents + "_" + nm.delete_prefix("new_")
               elsif nm.start_with?("edit_") then "edit_" + parents + "_" + nm.delete_prefix("edit_")
               else parents + "_" + nm
               end
        end
        unless prefix.empty?
          pre = prefix.join("_")
          nm = if nm.start_with?("new_") then "new_" + pre + "_" + nm.delete_prefix("new_")
               elsif nm.start_with?("edit_") then "edit_" + pre + "_" + nm.delete_prefix("edit_")
               else pre + "_" + nm
               end
        end
      end
      r = RouteEntry.new(nm, verb, pattern, target[0, hash].to_s, target[(hash + 1)..].to_s, st.line, st.col, st.len, st.text)
      @routes << r
      @names[short] = r if !short.empty? && !@names.key?(short)
      @names[nm] = r if !nm.empty? && !@names.key?(nm)
    end
  end
end
