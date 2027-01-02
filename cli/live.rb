# Live templates -> statics and dynamic slots (`rusp build`, tmp/rusp/live.rb).
#
# A live view's template is compiled twice: to plain HTML (compile_erb,
# the first render inside the page) and here into `rusp_diff_template`,
# which writes a diff through Rusp::LiveWriter (lib/rusp/view/live_diff.rb):
#
#   text            -> statics (numbered, sent once per socket)
#   <%= x %>        -> a slot: its output hashed, sent when it changed
#   <% if %>/case   -> a slot holding a branch: each branch has statics of its own
#   <% x.each do %> -> a slot holding a loop: the body's statics once, a slot list per item
#   block helpers   -> a slot holding their whole output (form_with ... do)
#
# Inside a loop's body, branches and inner loops are one slot each. A
# template whose blocks the parser cannot follow is one slot.
#
# A slot outside loops whose expression reads only instance variables
# (with literals, operators and a few pure methods: live_scalar_ivars) is
# skipped when each of them holds an immediate (Integer, Float, Symbol,
# true, false, nil) equal to its value at the last render: a copy of it
# (@rusp_was_<name>) is kept on the view after each render.
#
# Change tracking (LiveTrack below): a node whose instance variables no
# handler run since the last render may have changed is not evaluated.
require "ripper"

module RuspCLI
  class LiveTok
    attr_accessor :kind #: String
    attr_accessor :code #: String
    attr_accessor :from #: Integer
    attr_accessor :to #: Integer

    #: (String, String, Integer, Integer) -> void
    def initialize(kind, code, from, to)
      @kind = kind
      @code = code
      @from = from
      @to = to
    end
  end

  class LiveTNode
    attr_accessor :kind #: String
    attr_accessor :code #: String
    attr_accessor :raw #: bool
    attr_accessor :src #: String
    # @rbs @kids: Array[RuspCLI::LiveTNode]?

    #: (String, String, String) -> void
    def initialize(kind, code, src)
      @kind = kind
      @code = code
      @raw = false
      @src = src
      @kids = nil
    end

    #: () -> Array[RuspCLI::LiveTNode]
    def kids
      k = @kids
      return k if k
      k = [self]
      k.clear
      @kids = k
      k
    end
  end

  # Statics of the app's live templates by number (0 and 1 are Rusp's own).
  LIVE_TIDS = ["[\"\"]", "[\"\",\"\"]"]

  # The instance variables a template's skippable slots read (copied after
  # each render: compile_live_diff).
  LIVE_KEPT = [""]
  LIVE_KEPT.clear

  # Methods whose result depends only on the immediate they are called on.
  LIVE_PURE = %w[to_s to_i to_f round floor ceil abs zero? positive? negative? even? odd? nil? succ pred inspect]
  LIVE_WORDS = %w[nil true false and or not]

  # The instance variables a slot's expression reads when it reads nothing
  # else -- literals (strings without interpolation, numbers, symbols),
  # operators and LIVE_PURE methods are allowed; anything else (a helper,
  # a local, a constant, a block, an index) answers none.
  #: (String) -> Array[String]
  def self.live_scalar_ivars(code)
    none = [""].first(0)
    ivars = [""].first(0)
    i = 0
    n = code.length
    dot = false
    while i < n
      c = code[i].to_s
      if c == "'" || c == "\""
        j = i + 1
        while j < n && code[j].to_s != c
          return none if code[j].to_s == "\\" || (c == "\"" && code[j].to_s == "#")
          j += 1
        end
        return none if j >= n
        i = j + 1
        dot = false
      elsif c == "@"
        j = i + 1
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        name = code[i + 1, j - i - 1].to_s
        return none if name.empty? || !name.match?(/\A[a-z_]/)
        ivars << name unless ivars.include?(name)
        i = j
        dot = false
      elsif c.match?(/[0-9]/)
        j = i
        j += 1 while j < n && code[j].to_s.match?(/[0-9_]/)
        if j + 1 < n && code[j].to_s == "." && code[j + 1].to_s.match?(/[0-9]/)
          j += 1
          j += 1 while j < n && code[j].to_s.match?(/[0-9_]/)
        end
        i = j
        dot = false
      elsif c == ":" && i + 1 < n && code[i + 1].to_s.match?(/[a-z_]/i) && (i == 0 || code[i - 1].to_s != ":")
        j = i + 1
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        i = j
        dot = false
      elsif c.match?(/[a-zA-Z_]/)
        j = i
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        j += 1 if dot && j < n && code[j].to_s == "?"
        w = code[i, j - i].to_s
        return none unless dot ? LIVE_PURE.include?(w) : LIVE_WORDS.include?(w)
        i = j
        dot = false
      elsif c == "."
        return none if dot || (i + 1 < n && code[i + 1].to_s == ".")
        dot = true
        i += 1
      elsif " \t+-*/%=!<>?:(),&|".include?(c)
        return none if dot
        i += 1
      else
        return none
      end
    end
    ivars
  end

  # ---- change tracking ---------------------------------------------------------
  #
  # A render after an event evaluates only the parts of the template whose
  # inputs the event may have changed. At build time:
  #
  #   * each slot, branch (`if`/`case`) and loop of the template outside loop
  #     bodies gets the set of instance variables it reads -- directly, through
  #     locals the template set, and through the view's own methods it calls;
  #     each such variable gets a bit;
  #   * each handler (an event's method, handle_event, handle_info,
  #     handle_params, update_assigns) gets the set it may change: every
  #     instance variable it mentions (a read can lead to a change in place:
  #     `row = @rows[i]; row.n += 1`), through the view's methods it calls,
  #     widened to the variables that may hold the same objects (`@sel =
  #     @rows[i]` ties @sel and @rows);
  #   * the dispatch marks those bits dirty before the handler runs
  #     (@rusp_dirty), the render evaluates a node only when it was never
  #     rendered or one of its bits is dirty, and clears the bits after.
  #
  # A node is always evaluated (as without tracking) when its inputs cannot
  # be told: globals, class variables, constants other than Rusp::JS, `self`,
  # helpers that are not known to be pure functions of their arguments
  # (render, live_component, uploads, current_user, params, ...). A handler
  # that passes `self` along or calls a method by a computed name marks every
  # bit. An evaluated node's output is still hashed and sent only when it
  # changed.
  class LiveTrack
    ALL = 0x3FFFFFFFFFFFFFFF
    # Helpers whose output depends only on their arguments (and on what is
    # fixed for a view's life: its locale, its request's host).
    PURE = %w[h raw t translate l localize number_to_currency number_to_human_size number_to_percentage
              number_with_precision number_with_delimiter number_to_human pluralize truncate highlight excerpt
              simple_format auto_link sanitize strip_tags dom_id dom_class class_names token_list link_to button_to
              mail_to image_tag tag content_tag url_for asset_path distance_of_time_in_words safe_join
              escape_javascript j live_patch live_redirect myself live_id format sprintf Integer Float String
              Array Rational form_with form_for fields_for label]
    CONSTS = %w[Rusp::JS]
    DYNAMIC = %w[send __send__ public_send instance_variable_get instance_variable_set instance_variables
                 instance_eval instance_exec eval binding method define_method remove_instance_variable]
    STREAMS = %w[stream stream_insert stream_delete stream_delete_by_dom_id streams]
    # The view's flash (Rusp::Live#flash): read as the variable "flash".
    FLASH_READS = %w[flash notice alert]
    FLASH_WRITES = %w[flash put_flash clear_flash]
    MUTATORS = %w[<< push append unshift prepend insert concat store replace add update merge! []=]
    # The result of these is a new value, never an object another variable holds.
    SCALAR = %w[size length count to_s to_i to_f to_sym to_r inspect round floor ceil abs zero? empty? any? none?
                all? present? blank? nil? include? sum join to_json strftime upcase downcase capitalize strip
                succ pred even? odd? positive? negative? hash]
    # ... and a number, true, false or nil (an object no change in place can reach).
    NUMERIC = %w[size length count to_i to_f to_r round floor ceil abs zero? empty? any? none? all? present? blank?
                 nil? include? even? odd? positive? negative? hash succ pred key? start_with? end_with? match?]

    # What a piece of Ruby mentions.
    class Facts
      attr_accessor :ivars, :calls, :consts, :impure, :selfv, :dynamic, :sup

      def initialize
        @ivars = []
        @calls = []
        @consts = []
        @impure = false
        @selfv = false
        @dynamic = false
        @sup = false
      end
    end

    attr_reader :bits

    # methods: name -> sexp of the body (or [:attr, ivar]) of the class and
    # the app classes it inherits from; app_defs: method names defined
    # elsewhere in the app.
    def initialize(methods, app_defs)
      @methods = methods
      @app_defs = app_defs
      @bits = {}
      @facts = {}
      @write_memo = {}
      @alias = {}
      @numeric = numeric_ivars
      methods.each_value { |b| aliases(b, {}) unless b[0] == :attr }
    end

    # The instance variables every assignment of which (in the class) gives
    # a number, true, false, nil or a Symbol: they never share an object
    # with another variable.
    def numeric_ivars
      assigns = []
      @methods.each_value do |b|
        next if b[0] == :attr
        each_node(b) do |n|
          if n[0] == :assign && n[1].is_a?(Array) && n[1][0] == :var_field && n[1][1].is_a?(Array) && n[1][1][0] == :@ivar
            assigns << [n[1][1][1].to_s.delete_prefix("@"), n[2]]
          end
        end
      end
      # (attr writers assign whatever they are given)
      @methods.each { |name, b| assigns << [b[1], nil] if b[0] == :attr && name.end_with?("=") }
      set = assigns.map(&:first).uniq
      loop do
        drop = assigns.find { |v, rhs| set.include?(v) && !numeric?(rhs, set) }
        break if drop.nil?
        set.delete(drop[0])
      end
      set
    end

    def each_node(n, &blk)
      return unless n.is_a?(Array)
      blk.call(n) if n[0].is_a?(Symbol)
      n.each { |x| each_node(x, &blk) if x.is_a?(Array) }
    end

    def numeric?(n, set)
      return false unless n.is_a?(Array)
      case n[0]
      when :@int, :@float, :@rational, :@imaginary, :symbol_literal, :dyna_symbol
        true
      when :var_ref
        k = n[1]
        k.is_a?(Array) && ((k[0] == :@kw && %w[true false nil].include?(k[1])) || (k[0] == :@ivar && set.include?(k[1].to_s.delete_prefix("@"))))
      when :binary
        if %i[== != < > <= >= <=> === =~ !~].include?(n[2])
          true
        else
          numeric?(n[1], set) && numeric?(n[3], set)
        end
      when :unary
        n[1] == :! || n[1] == :not || numeric?(n[2], set)
      when :paren
        n[1].is_a?(Array) && n[1].size == 1 && numeric?(n[1][0], set)
      when :ifop
        numeric?(n[2], set) && numeric?(n[3], set)
      when :call, :method_add_arg
        c = n[0] == :method_add_arg ? n[1] : n
        c.is_a?(Array) && c[0] == :call && c[3].is_a?(Array) && NUMERIC.include?(c[3][1].to_s)
      else
        false
      end
    end

    # The live class `cls` in `file` (and its app ancestors among `classes`,
    # scan_classes' list) -> its tracker.
    def self.for_class(cls, classes, app_defs)
      methods = {}
      chain = []
      c = cls
      seen = {}
      while c && !seen[c]
        seen[c] = true
        entry = classes.find { |x| x[0].to_s == c }
        break if entry.nil?
        chain.unshift(entry)
        c = entry[1].to_s
      end
      chain.each { |e| class_methods(File.read(e[3].to_s), e[0].to_s, methods) }
      new(methods, app_defs)
    end

    # The defs (and attr_* methods) of class `cls` in `src` into `out`.
    def self.class_methods(src, cls, out)
      tree = Ripper.sexp(src)
      return if tree.nil?
      find_class(tree, cls) { |body| collect_defs(body, out) }
    end

    def self.find_class(node, cls, &blk)
      return unless node.is_a?(Array)
      if node[0] == :class
        name = const_name(node[1])
        if name == cls || name.split("::").last == cls
          blk.call(node[3])
          return
        end
      end
      node.each { |n| find_class(n, cls, &blk) if n.is_a?(Array) }
    end

    def self.const_name(n)
      return "" unless n.is_a?(Array)
      case n[0]
      when :@const then n[1].to_s
      when :const_ref, :var_ref, :top_const_ref then const_name(n[1])
      when :const_path_ref then "#{const_name(n[1])}::#{const_name(n[2])}"
      else ""
      end
    end

    def self.collect_defs(node, out)
      return unless node.is_a?(Array)
      if node[0] == :def
        out[node[1][1].to_s] = node[3]
        return
      end
      return if node[0] == :class || node[0] == :module || node[0] == :defs || node[0] == :sclass
      if node[0] == :command && node[1].is_a?(Array) && %w[attr_reader attr_accessor attr_writer].include?(node[1][1].to_s)
        kind = node[1][1].to_s
        args = node[2].is_a?(Array) ? node[2][1] : nil
        (args.is_a?(Array) ? args : []).each do |a|
          next unless a.is_a?(Array) && a[0] == :symbol_literal
          name = a.flatten.find { |x| x.is_a?(String) }.to_s
          out[name] = [:attr, name] unless kind == "attr_writer"
          out[name + "="] = [:attr, name] unless kind == "attr_reader"
        end
        return
      end
      node.each { |n| collect_defs(n, out) if n.is_a?(Array) }
    end

    # The facts of a sexp.
    def self.facts(node, f = Facts.new)
      return f unless node.is_a?(Array)
      case node[0]
      when :@ivar
        f.ivars << node[1].to_s.delete_prefix("@") unless f.ivars.include?(node[1].to_s.delete_prefix("@"))
        return f
      when :@gvar, :@cvar, :@backref, :yield, :yield0
        f.impure = true
        return f
      when :zsuper, :super
        f.sup = true
      when :var_ref, :var_field
        k = node[1]
        if k.is_a?(Array) && k[0] == :@kw && k[1] == "self"
          f.selfv = true
          return f
        end
        if k.is_a?(Array) && k[0] == :@const
          f.consts << k[1].to_s
          return f
        end
        return facts(k, f)
      when :const_path_ref, :top_const_ref
        f.consts << const_name(node)
        return f
      when :vcall, :fcall
        call(f, node[1][1].to_s) if node[1].is_a?(Array)
        return f
      when :command
        call(f, node[1][1].to_s) if node[1].is_a?(Array)
        facts(node[2], f)
        return f
      when :call, :command_call, :field
        recv = node[1]
        meth = node[3]
        name = meth.is_a?(Array) ? meth[1].to_s : ""
        if self_ref?(recv)
          call(f, node[0] == :field ? name + "=" : name)
        else
          facts(recv, f)
        end
        node[4..].to_a.each { |x| facts(x, f) }
        return f
      end
      node.each { |n| facts(n, f) if n.is_a?(Array) }
      f
    end

    def self.self_ref?(n)
      n.is_a?(Array) && n[0] == :var_ref && n[1].is_a?(Array) && n[1][0] == :@kw && n[1][1] == "self"
    end

    def self.call(f, name)
      f.dynamic = true if DYNAMIC.include?(name)
      f.calls << name unless f.calls.include?(name)
    end

    # ---- what a template node reads -------------------------------------------

    # The instance variables Ruby `code` (a slot, or a node's code joined)
    # reads; nil when they cannot be told. `tlocals`: the template's locals
    # so far (name -> variables, or nil).
    def reads(code, tlocals)
      tree = Ripper.sexp(code)
      return nil if tree.nil?
      slot_closure(LiveTrack.facts(tree), tlocals, {})
    end

    def slot_closure(f, tlocals, seen)
      return nil if f.impure || f.selfv || f.dynamic || f.sup
      return nil unless f.consts.all? { |c| CONSTS.include?(c) }
      out = f.ivars.dup
      f.calls.each do |n|
        if tlocals.key?(n)
          v = tlocals[n]
          return nil if v.nil?
          v.each { |x| out << x unless out.include?(x) }
        elsif @methods.key?(n)
          v = method_reads(n, seen)
          return nil if v.nil?
          v.each { |x| out << x unless out.include?(x) }
        elsif FLASH_READS.include?(n)
          out << "flash" unless out.include?("flash")
        elsif PURE.include?(n) || n.match?(/_(path|url)\z/)
          next
        else
          return nil
        end
      end
      out
    end

    def method_reads(name, seen)
      return [] if seen[name] # (recursion: what the outer call reads covers it)
      seen[name] = true
      b = @methods[name]
      b[0] == :attr ? [b[1]] : slot_closure(LiveTrack.facts(b), {}, seen)
    end

    # Ruby code of the template nodes in `src` (ERB), joined into a program.
    def self.erb_code(src, path)
      RuspCLI.live_tokens(src, path).filter_map { |t| t.kind == "out" || t.kind == "raw" || t.kind == "code" ? t.code : nil }.join("\n")
    end

    # The mask of a set of variables (each gets a bit when first seen).
    def mask(vars)
      m = 0
      vars.each do |v|
        b = @bits[v]
        if b.nil?
          b = [@bits.size, 61].min
          @bits[v] = b
        end
        m |= 1 << b
      end
      m
    end

    # ---- what a handler may change ------------------------------------------

    # The mask of what method `name` may change (ALL when it cannot be told).
    def write_mask(name)
      return 0 unless @methods.key?(name)
      w = @write_memo.key?(name) ? @write_memo[name] : (@write_memo[name] = writes(name, {}))
      return ALL if w.nil?
      m = 0
      expand(w).each { |v| m |= 1 << @bits[v] if @bits.key?(v) }
      m
    end

    def writes(name, seen)
      return [] if seen[name] # (recursion: the outer call collects the rest)
      seen[name] = true
      b = @methods[name]
      if b[0] == :attr
        r = [b[1]]
      else
        f = LiveTrack.facts(b)
        r = (f.selfv || f.dynamic) ? nil : f.ivars.dup
        r = nil if r && f.sup # (an app ancestor's method of the same name: not told apart here)
        f.calls.each do |n|
          break if r.nil?
          if @methods.key?(n)
            w = writes(n, seen)
            if w.nil?
              r = nil
            else
              w.each { |x| r << x unless r.include?(x) }
            end
          elsif STREAMS.include?(n)
            r << "streams" unless r.include?("streams")
          elsif FLASH_WRITES.include?(n)
            r << "flash" unless r.include?("flash")
          elsif @app_defs.include?(n)
            r = nil
          end
        end
      end
      r
    end

    # ---- variables that may hold the same objects ------------------------------

    def find(v)
      @alias[v] ||= v
      @alias[v] == v ? v : (@alias[v] = find(@alias[v]))
    end

    def union(a, b)
      return if @numeric.include?(a) || @numeric.include?(b)
      ra = find(a)
      rb = find(b)
      @alias[ra] = rb unless ra == rb
    end

    def expand(vars)
      roots = vars.map { |v| find(v) }
      out = vars.dup
      @alias.each_key { |k| out << k if roots.include?(find(k)) && !out.include?(k) }
      out
    end

    # The variables an expression's value may come from (nil: a new value).
    def sources(node, locals)
      return [] unless node.is_a?(Array)
      return [] if scalar?(node)
      f = LiveTrack.facts(node)
      out = f.ivars.dup
      f.calls.each do |n|
        (locals[n] || []).each { |x| out << x unless out.include?(x) }
        next unless @methods.key?(n)
        w = writes(n, {})
        (w || []).each { |x| out << x unless out.include?(x) }
      end
      walk_refs(node) { |l| (locals[l] || []).each { |x| out << x unless out.include?(x) } }
      out
    end

    def walk_refs(node, &blk)
      return unless node.is_a?(Array)
      if node[0] == :var_ref && node[1].is_a?(Array) && node[1][0] == :@ident
        blk.call(node[1][1].to_s)
        return
      end
      node.each { |n| walk_refs(n, &blk) if n.is_a?(Array) }
    end

    def scalar?(n)
      case n[0]
      when :@int, :@float, :@rational, :@imaginary, :string_literal, :xstring_literal, :symbol_literal, :dyna_symbol,
           :@CHAR, :unary, :defined, :regexp_literal
        true
      when :binary
        !%i[|| && or and].include?(n[2])
      when :var_ref
        n[1].is_a?(Array) && n[1][0] == :@kw && %w[true false nil].include?(n[1][1])
      when :call, :method_add_arg
        c = n[0] == :method_add_arg ? n[1] : n
        c.is_a?(Array) && c[0] == :call && c[3].is_a?(Array) && SCALAR.include?(c[3][1].to_s)
      when :paren
        n[1].is_a?(Array) && n[1].size == 1 && n[1][0].is_a?(Array) && scalar?(n[1][0])
      else
        false
      end
    end

    # The instance variables an assignment target writes into.
    def targets(t, locals)
      return [] unless t.is_a?(Array)
      case t[0]
      when :var_field
        t[1].is_a?(Array) && t[1][0] == :@ivar ? [t[1][1].to_s.delete_prefix("@")] : []
      when :field, :aref_field
        sources(t[1], locals).tap { |s| s.concat(LiveTrack.facts(t[1]).ivars).uniq! }
      else
        []
      end
    end

    # Walks a method body: locals' sources, then the unions its assignments
    # and in-place changes make.
    def aliases(body, locals)
      2.times { alias_walk(body, locals) }
    end

    def alias_walk(n, locals)
      return unless n.is_a?(Array)
      case n[0]
      when :assign, :opassign
        t = n[1]
        rhs = n[0] == :assign ? n[2] : n[3]
        if t.is_a?(Array) && t[0] == :var_field && t[1].is_a?(Array) && t[1][0] == :@ident
          (locals[t[1][1].to_s] ||= []).concat(sources(rhs, locals)).uniq!
        else
          tv = targets(t, locals)
          src = sources(rhs, locals)
          tv.each { |a| src.each { |b| union(a, b) } }
        end
      when :method_add_block
        recv = n[1].is_a?(Array) && n[1][0] == :method_add_arg ? n[1][1] : n[1]
        params = n[2].is_a?(Array) && n[2][1].is_a?(Array) ? n[2][1].flatten : []
        from = recv.is_a?(Array) && (recv[0] == :call || recv[0] == :command_call) ? sources(recv[1], locals) : []
        names = []
        params.each_with_index { |x, i| names << params[i + 1].to_s if x == :@ident }
        names.each { |p| (locals[p] ||= []).concat(from).uniq! }
      when :binary
        if n[2] == :<<
          tv = sources(n[1], locals) | LiveTrack.facts(n[1]).ivars
          src = sources(n[3], locals)
          tv.each { |a| src.each { |b| union(a, b) } }
        end
      when :method_add_arg, :command_call
        c = n[0] == :method_add_arg ? n[1] : n
        if c.is_a?(Array) && (c[0] == :call || c[0] == :command_call) && c[3].is_a?(Array)
          m = c[3][1].to_s
          if MUTATORS.include?(m) || m.end_with?("!")
            tv = LiveTrack.facts(c[1]).ivars | sources(c[1], locals)
            src = sources(n[0] == :method_add_arg ? n[2] : n[4], locals)
            tv.each { |a| src.each { |b| union(a, b) } }
          end
        end
      end
      n.each { |x| alias_walk(x, locals) if x.is_a?(Array) }
    end
  end

  # Method names the app's Ruby defines (a handler calling one outside its
  # class may change anything).
  def self.live_app_defs
    defs = []
    app_glob("app/**/*.rb").each do |f|
      File.read(f).scan(/^\s*def\s+(?:self\.)?([a-z_]\w*[?!=]?)/) { |m| defs << m[0] }
    end
    Dir.glob("lib/**/*.rb").each do |f|
      File.read(f).scan(/^\s*def\s+(?:self\.)?([a-z_]\w*[?!=]?)/) { |m| defs << m[0] }
    end
    defs.uniq
  end

  #: (Array[String]) -> Integer
  def self.live_tid(statics)
    json = +"["
    statics.each_with_index do |s, i|
      json << "," if i > 0
      json << json_str(s)
    end
    json << "]"
    i = LIVE_TIDS.index(json)
    return i.to_i unless i.nil?
    LIVE_TIDS << json
    LIVE_TIDS.size - 1
  end

  # The template's tags and text, as compile_erb reads them.
  #: (String, String) -> Array[RuspCLI::LiveTok]
  def self.live_tokens(src, path)
    toks = [LiveTok.new("", "", 0, 0)]
    toks.clear
    pos = 0
    n = src.length
    while pos < n
      open_at = src.index("<%", pos)
      stop = open_at.nil? ? n : open_at.to_i
      toks << LiveTok.new("text", src[pos, stop - pos].to_s, pos, stop) if stop > pos
      break if open_at.nil?
      close_at = src.index("%>", open_at + 2)
      die("#{path}: unclosed <%") if close_at.nil?
      tag = src[open_at + 2, close_at - open_at - 2].to_s
      trim = tag.end_with?("-")
      tag = tag[0, tag.length - 1].to_s if trim
      e = close_at + 2
      e += 1 if trim && src[e] == "\n"
      e += 2 if trim && src[e, 2] == "\r\n"
      kind = if tag.start_with?("#") then "comment"
             elsif tag.start_with?("==") then "raw"
             elsif tag.start_with?("=") then "out"
             else "code"
             end
      code = kind == "raw" ? tag[2..].to_s : kind == "out" ? tag[1..].to_s : kind == "code" ? (tag.start_with?("-") ? tag[1..].to_s : tag) : ""
      toks << LiveTok.new(kind, code.strip, open_at.to_i, e)
      pos = e
    end
    toks
  end

  # Blocks a snippet of Ruby opens minus the ones it closes (keywords
  # outside strings and comments; `if`/`unless`/`while`/`until` only where
  # a statement starts, not as modifiers).
  #: (String) -> Integer
  def self.live_depth(code)
    d = 0
    i = 0
    n = code.length
    prev = ""
    while i < n
      c = code[i].to_s
      if c == "\"" || c == "'" || c == "`"
        j = i + 1
        while j < n && code[j].to_s != c
          j += 1 if code[j].to_s == "\\"
          j += 1
        end
        i = j + 1
        prev = "x"
      elsif c == "#"
        j = code.index("\n", i)
        i = j.nil? ? n : j.to_i
      elsif c == "@" || c == "$" || (c == ":" && code[i + 1].to_s.match?(/[a-z_]/i))
        # an ivar, global or symbol: never a keyword
        j = i + 1
        j += 1 while j < n && code[j].to_s.match?(/[\w@]/)
        prev = "x"
        i = j
      elsif c.match?(/[a-zA-Z_]/)
        j = i
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        j += 1 if j < n && (code[j].to_s == "?" || code[j].to_s == "!")
        w = code[i, j - i].to_s
        if prev != "."
          stmt = prev.empty? || prev.match?(/[;(=|&,\[{\n!]/) || prev == "then" || prev == "do" || prev == "else" || prev == "and" || prev == "or" || prev == "not"
          if w == "end"
            d -= 1
          elsif %w[if unless while until].include?(w)
            d += 1 if stmt
          elsif %w[case begin def class module do for].include?(w)
            d += 1
          end
        end
        prev = prev != "." && %w[then do else and or not].include?(w) ? w : "x"
        i = j
      elsif c == "{"
        d += 1
        prev = "{"
        i += 1
      elsif c == "}"
        d -= 1
        prev = "x"
        i += 1
      elsif c == " " || c == "\t" || c == "\r"
        i += 1
      else
        prev = c.match?(/[\w)\]]/) ? "x" : c
        i += 1
      end
    end
    d
  end

  # What a `<% %>` / `<%= %>` tag is to the block structure: "if", "case",
  # "loop", "region" (opens a block compiled whole), "branch" (elsif,
  # else, when, in), "end", "code" (a complete statement), or "bad".
  #: (RuspCLI::LiveTok) -> String
  def self.live_role(t)
    code = t.code
    return "code" if t.kind == "comment" || t.kind == "text"
    if t.kind == "out" || t.kind == "raw"
      d = live_depth(code)
      return "code" if d == 0
      return d > 0 ? "region" : "bad"
    end
    return "end" if code == "end" || code == "}"
    return "branch" if code == "else" || code.match?(/\A(elsif|when|in)\b/)
    d = live_depth(code)
    return "code" if d == 0
    return "bad" if d < 0
    return "bad" if d > 1
    return "if" if code.match?(/\A(if|unless)\b/)
    return "case" if code.match?(/\Acase\b/)
    if code.match?(/\bdo\s*(\|[^|]*\|)?\z/)
      m = code.match(/\A([a-z_]\w*)\b/)
      return "region" if m && (STATEMENT_BLOCK_HELPERS.include?(m[1].to_s) || BLOCK_HELPERS.key?(m[1].to_s))
      return "loop"
    end
    "region"
  end

  # Tokens [i, stop) -> nodes (nil when the block structure is not
  # understood). Answers the nodes and where parsing stopped (a branch or
  # end tag of the enclosing block, or stop).
  #: (String, Array[RuspCLI::LiveTok], Integer, Array[RuspCLI::LiveTNode]) -> Integer
  def self.live_parse(src, toks, i, out)
    n = toks.size
    while i < n
      t = toks[i]
      role = live_role(t)
      case role
      when "bad"
        return -1
      when "branch", "end"
        return i
      when "code"
        if t.kind == "text"
          out << LiveTNode.new("text", t.code, "")
        elsif t.kind == "out" || t.kind == "raw"
          node = LiveTNode.new("out", t.code, src[t.from, t.to - t.from].to_s)
          node.raw = t.kind == "raw"
          out << node
        elsif t.kind == "code"
          out << LiveTNode.new("code", t.code, "")
        end
        i += 1
      when "region"
        # to the matching end, whatever is inside
        depth = 1
        j = i + 1
        while j < n && depth > 0
          r = live_role(toks[j])
          return -1 if r == "bad"
          depth += 1 if r == "if" || r == "case" || r == "loop" || r == "region"
          depth -= 1 if r == "end"
          j += 1
        end
        return -1 if depth > 0
        out << LiveTNode.new("region", "", src[t.from, toks[j - 1].to - t.from].to_s)
        i = j
      when "loop"
        node = LiveTNode.new("loop", t.code, "")
        j = live_parse(src, toks, i + 1, node.kids)
        return -1 if j < 0 || j >= n || live_role(toks[j]) != "end"
        node.src = src[t.from, toks[j].to - t.from].to_s
        out << node
        i = j + 1
      else # "if", "case"
        node = LiveTNode.new(role, t.code, "")
        j = i + 1
        if role == "case"
          # text between `case` and the first `when` is whitespace
          j += 1 while j < n && toks[j].kind == "text" && toks[j].code.strip.empty?
          return -1 if j >= n || live_role(toks[j]) != "branch"
        end
        head = t.code
        if role == "case"
          head = toks[j].code
          j += 1
        end
        loop do
          br = LiveTNode.new("branch", head, "")
          j = live_parse(src, toks, j, br.kids)
          return -1 if j < 0 || j >= n
          node.kids << br
          r = live_role(toks[j])
          break if r == "end"
          head = toks[j].code
          j += 1
        end
        node.src = src[t.from, toks[j].to - t.from].to_s
        out << node
        i = j + 1
      end
    end
    i
  end

  # The code of a tree (a template or a branch): its statics, its slot
  # count and the Ruby that writes it. `tlocals`: the template's locals set
  # so far and what they read (change tracking).
  #: (Array[RuspCLI::LiveTNode], String, String, Array[String], Hash[String, untyped]) -> Integer
  def self.live_gen_tree(nodes, path, scope, out, tlocals = {})
    statics = [""]
    code = +""
    k = 0
    tlocals = tlocals.dup
    nodes.each do |nd|
      case nd.kind
      when "text"
        statics[statics.size - 1] = statics.last.to_s + nd.code
      when "code"
        code << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n"
        live_track_locals(nd.code, tlocals)
      when "out", "region"
        kept = nd.kind == "out" ? live_scalar_ivars(nd.code) : [""].first(0)
        ncode = nd.kind == "out" ? nd.code : LiveTrack.erb_code(nd.src, path)
        gate = live_gate(ncode, tlocals)
        same = kept.map do |v|
          "(@#{v}.is_a?(Integer) || @#{v}.is_a?(Float) || @#{v}.is_a?(Symbol) || @#{v}.is_a?(TrueClass) || " \
            "@#{v}.is_a?(FalseClass) || @#{v}.nil?) && @#{v}.eql?(@rusp_was_#{v})"
        end
        kept.each { |v| LIVE_KEPT << v unless LIVE_KEPT.include?(v) }
        slot = live_slot_code(nd, k, path, scope)
        if kept.empty?
          code << live_gated(gate, slot)
        elsif gate.nil?
          code << "    unless __d.kept? && #{same.join(" && ")}\n" << slot << "    end\n"
        else
          code << "    unless __d.kept? && ((__dm & #{gate}) == 0 || #{same.join(" && ")})\n" << slot << "    end\n"
        end
        live_track_after(ncode, tlocals, @live_track&.reads(ncode, tlocals))
        statics << ""
        k += 1
      when "loop"
        item = [""].first(0)
        ns = live_gen_item(nd.kids, path, scope, item)
        tid = live_tid(item[1, item.size - 1].to_a)
        body = +"    __d.open_comp(#{k}, #{tid}, #{ns})\n"
        body << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n"
        body << "    __d.item_begin\n" << item[0].to_s << "    end\n    __d.close_comp\n"
        ncode = LiveTrack.erb_code(nd.src, path)
        code << live_gated(live_gate(ncode, tlocals), body)
        live_track_after(ncode, tlocals, @live_track&.reads(ncode, tlocals))
        statics << ""
        k += 1
      else # if / case
        body = +""
        body << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n" if nd.kind == "case"
        has_else = false
        nd.kids.each do |br|
          head = br.code
          has_else = true if head == "else"
          body << "    #{rewrite_code(head, "live", scope, [""].first(0))}\n"
          sub = [""].first(0)
          ns = live_gen_tree(br.kids, path, scope, sub, tlocals)
          tid = live_tid(sub[1, sub.size - 1].to_a)
          body << "    __d.open_tree(#{k}, #{tid}, #{ns})\n" << sub[0].to_s << "    __d.close_tree\n"
        end
        body << "    else\n    __d.open_tree(#{k}, 0, 0)\n    __d.close_tree\n" unless has_else
        body << "    end\n"
        ncode = LiveTrack.erb_code(nd.src, path)
        code << live_gated(live_gate(ncode, tlocals), body)
        live_track_after(ncode, tlocals, @live_track&.reads(ncode, tlocals))
        statics << ""
        k += 1
      end
    end
    out << code
    statics.each { |s| out << s }
    k
  end

  # The tracker of the template being compiled (nil: no change tracking).
  @live_track = nil

  # A node's mask (Integer), or nil when it is always evaluated.
  #: (String, Hash[String, untyped]) -> Integer?
  def self.live_gate(code, tlocals)
    tr = @live_track
    return nil if tr.nil?
    vars = tr.reads(code, tlocals)
    vars.nil? ? nil : tr.mask(vars)
  end

  # `body` evaluated only when the node was not rendered before or one of
  # its variables is dirty.
  #: (Integer?, String) -> String
  def self.live_gated(gate, body)
    return body if gate.nil?
    return "    unless __d.kept?\n" + body + "    end\n" if gate == 0
    "    if !__d.kept? || (__dm & #{gate}) != 0\n" + body + "    end\n"
  end

  # A `<% %>` statement of the template: the locals it assigns and what they
  # read (nil: cannot be told).
  #: (String, Hash[String, untyped]) -> void
  def self.live_track_locals(code, tlocals)
    tr = @live_track
    return if tr.nil?
    tree = Ripper.sexp(code)
    if tree.nil?
      tlocals.each_key { |k| tlocals[k] = nil }
      return
    end
    stmts = tree[1].is_a?(Array) ? tree[1] : []
    simple = {}
    stmts.each do |st|
      next unless st.is_a?(Array) && st[0] == :assign && st[1].is_a?(Array) && st[1][0] == :var_field && st[1][1].is_a?(Array) && st[1][1][0] == :@ident
      simple[st[1][1][1].to_s] = tr.slot_closure(LiveTrack.facts(st[2]), tlocals, {})
    end
    # any other assignment of a local (op-assign, multiple, in a block): unknown
    assigned = []
    walk = lambda do |n|
      next unless n.is_a?(Array)
      assigned << n[1][1].to_s if n[0] == :var_field && n[1].is_a?(Array) && n[1][0] == :@ident
      n.each { |x| walk.call(x) if x.is_a?(Array) }
    end
    walk.call(tree)
    live_track_after(code, tlocals, tr.reads(code, tlocals))
    assigned.uniq.each { |name| tlocals[name] = simple.key?(name) ? simple[name] : nil }
    nil
  end

  # After a node: a template local it mentions may have been changed by it
  # (assigned, or changed in place), so the local now also reads what the
  # node reads (nil: cannot be told).
  #: (String, Hash[String, untyped], Array[String]?) -> void
  def self.live_track_after(code, tlocals, vars)
    return if @live_track.nil? || tlocals.empty?
    tree = Ripper.sexp(code)
    names = []
    walk = lambda do |n|
      next unless n.is_a?(Array)
      if %i[var_field var_ref vcall fcall].include?(n[0]) && n[1].is_a?(Array) && n[1][0] == :@ident
        names << n[1][1].to_s
      end
      n.each { |x| walk.call(x) if x.is_a?(Array) }
    end
    walk.call(tree)
    names.uniq.each do |name|
      next unless tlocals.key?(name)
      old = tlocals[name]
      tlocals[name] = old.nil? || vars.nil? ? nil : (old | vars)
    end
    nil
  end

  # A loop's body: branches and inner loops are one slot each. A body of
  # `<%= %>` slots and `<% %>` statements alone evaluates its slots'
  # values first and hands them to the writer (LiveWriter#memo): an item
  # whose values are those of its last render is kept without rendering
  # (LiveWriter#item_kept?); otherwise the values are rendered as before.
  #: (Array[RuspCLI::LiveTNode], String, String, Array[String]) -> Integer
  def self.live_gen_item(nodes, path, scope, out)
    statics = [""]
    code = +""
    k = 0
    memo = nodes.any? { |nd| nd.kind == "out" } && nodes.all? { |nd| %w[text code out].include?(nd.kind) }
    @live_memo_n = @live_memo_n.to_i + 1
    vals = +""
    slots = +""
    nodes.each do |nd|
      if nd.kind == "text"
        statics[statics.size - 1] = statics.last.to_s + nd.code
      elsif nd.kind == "code"
        (memo ? vals : code) << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n"
      elsif memo
        v = "__m#{@live_memo_n}_#{k}"
        vals << "    #{v} = (#{rewrite_code(nd.code, "live", scope, [""].first(0))})\n    __d.memo(#{v})\n"
        slots << "    __s = __o.bytesize\n"
        slots << (nd.raw ? "    __o << #{v}.to_s\n" : "    Rusp.out_into(__o, #{v})\n")
        slots << "    __d.slot(#{k}, __s)\n"
        statics << ""
        k += 1
      else
        code << live_slot_code(nd, k, path, scope)
        statics << ""
        k += 1
      end
    end
    code << (memo ? "#{vals}    unless __d.item_kept?\n#{slots}    __d.item_end\n    end\n" : "    __d.item_end\n")
    out << code
    statics.each { |s| out << s }
    k
  end

  # One slot: the output written into the scratch buffer, then handed to
  # the writer.
  #: (RuspCLI::LiveTNode, Integer, String, String) -> String
  def self.live_slot_code(nd, k, path, scope)
    code = +"    __s = __o.bytesize\n"
    if nd.kind == "out"
      rc = rewrite_code(nd.code, "live", scope, [""].first(0))
      code << (nd.raw ? "    __o << (#{rc}).to_s\n" : "    Rusp.out_into(__o, (#{rc}))\n")
    else
      code << compile_erb(nd.src, path, "live", scope)
    end
    code << "    __d.slot(#{k}, __s)\n"
    code
  end

  # The template -> `def rusp_diff_template(__d)`. `track`: the class's
  # LiveTrack (change tracking), or nil.
  #: (String, String, String, untyped) -> String
  def self.compile_live_diff(src, path, scope, track = nil)
    @live_track = track
    LIVE_KEPT.clear
    toks = live_tokens(src, path)
    nodes = [LiveTNode.new("", "", "")].first(0)
    stop = live_parse(src, toks, 0, nodes)
    if stop != toks.size
      # not understood: the whole template is one slot
      nodes.clear
      nodes << LiveTNode.new("region", "", src)
    end
    tree = [""].first(0)
    ns = live_gen_tree(nodes, path, scope, tree)
    tid = live_tid(tree[1, tree.size - 1].to_a)
    keep = +""
    LIVE_KEPT.each { |v| keep << "    @rusp_was_#{v} = @#{v}\n" }
    head = track.nil? ? "" : "    __dm = @rusp_dirty.to_i\n"
    keep << "    @rusp_dirty = 0\n" unless track.nil?
    @live_track = nil
    "  def rusp_diff_template(__d)\n    __o = __d.buf\n#{head}    __d.open_root(#{tid}, #{ns})\n#{tree[0]}    __d.close_root\n#{keep}  end\n"
  end

  # The handlers' marks: rusp_dispatch's lines mark what each event's
  # method may change; rusp_mark(kind) what handle_info (1), handle_params
  # (2), update_assigns (3) and lv:clear-flash (4, the flash) may.
  #: (untyped) -> String
  def self.live_mark_method(track)
    fb = track.bits["flash"]
    m = [track.write_mask("handle_info"), track.write_mask("handle_params"), track.write_mask("update_assigns"),
         fb.nil? ? 0 : 1 << fb]
    return "" if m.all?(&:zero?)
    "  def rusp_mark(k)\n    @rusp_dirty = @rusp_dirty.to_i | (k == 1 ? #{m[0]} : k == 2 ? #{m[1]} : k == 3 ? #{m[2]} : #{m[3]})\n  end\n"
  end

  # `temporary_assign :name, value` lines of a live class -> the reset
  # after each render (a change: the variable's bit is marked).
  #: (String, untyped) -> String
  def self.live_temporaries(src, track = nil)
    resets = +""
    src.each_line do |line|
      m = line.match(/^\s*temporary_assign\s+:(\w+)\s*(?:,\s*(.+?))?\s*$/)
      next unless m
      v = m[2].to_s.strip
      resets << "    @#{m[1]} = #{v.empty? ? "nil" : v}\n"
      bit = track.nil? ? nil : track.bits[m[1].to_s]
      resets << "    @rusp_dirty = @rusp_dirty.to_i | #{1 << bit}\n" unless bit.nil?
    end
    resets.empty? ? "" : "  def rusp_after_render\n#{resets}  end\n"
  end

  # ---- colocated hooks ---------------------------------------------------------
  #
  # A live template may hold its hooks beside the markup that uses them:
  #
  #   <div id="chart" rusp-hook=".Chart"></div>
  #   <script type="rusp/hook" name=".Chart">
  #     export default { mounted() { draw(this.el) } }
  #   </script>
  #
  # `rusp build` takes each such script out of the template and puts it in
  # the embedded rusp.js, ahead of the client (window.RuspHooks). A name
  # starting with a dot belongs to its template: `.Chart` in
  # app/live/stats_live.html.erb is registered as `StatsLive.Chart`, and the
  # template's `rusp-hook=".Chart"` attributes say so. Other names are
  # global. The script is a module body without imports: `export default`
  # gives the hook.

  LIVE_HOOK_OPEN = "<script type=\"rusp/hook\""

  # The scope of a template's dotted hook names: its path under app/live or
  # app/components (or app/views/live, app/views/components), camelized.
  #: (String) -> String
  def self.live_hook_scope(tpl)
    rel = app_rel(tpl).delete_prefix("views/")
    rel = rel.delete_prefix("live/").delete_prefix("components/").delete_suffix(".html.erb")
    camelize(rel)
  end

  # [name, body] of each hook script in `src`, and `src` without them (the
  # template's dotted rusp-hook names scoped). `out`: where the hooks go.
  #: (String, String, Array[Array[String]]) -> String
  def self.live_strip_hooks(src, tpl, out)
    return src unless src.include?(LIVE_HOOK_OPEN)
    scope = live_hook_scope(tpl)
    res = +""
    at = 0
    names = [""].first(0)
    loop do
      i = src.index(LIVE_HOOK_OPEN, at)
      break if i.nil?
      gt = src.index(">", i)
      close = gt.nil? ? nil : src.index("</script>", gt)
      raise "#{tpl}: a <script type=\"rusp/hook\"> without </script>" if close.nil? || gt.nil?
      head = src[i...gt].to_s
      m = head.match(/name="([^"]+)"/)
      raise "#{tpl}: a <script type=\"rusp/hook\"> needs name=\"...\"" if m.nil?
      name = m[1].to_s
      names << name if name.start_with?(".")
      full = name.start_with?(".") ? scope + name : name
      out << [full, src[(gt + 1)...close].to_s]
      res << src[at...i].to_s
      at = close + "</script>".length
      at += 1 if src[at] == "\n"
    end
    res << src[at..].to_s
    names.each { |n| res = res.gsub("rusp-hook=\"#{n}\"", "rusp-hook=\"#{scope}#{n}\"") }
    res
  end

  # The app's colocated hooks as a script for the front of rusp.js ("" when
  # there are none).
  #: () -> String
  def self.live_hooks_js
    hooks = [[""]].first(0)
    tpls = app_glob("app/live/**/*.html.erb") + app_glob("app/components/**/*.html.erb") +
           app_glob("app/views/live/**/*.html.erb") + app_glob("app/views/components/**/*.html.erb")
    tpls.sort.each { |t| live_strip_hooks(File.read(t), t, hooks) }
    return "" if hooks.empty?
    js = +"// The app's colocated hooks (rusp build, from its live templates).\n(function () {\n  var H = (window.RuspHooks = window.RuspHooks || {});\n"
    hooks.each do |h|
      body = h[1].to_s.sub(/export\s+default\s/, "return ")
      js << "  H[" << h[0].to_s.dump << "] = (function () {\n" << body << "\n  })();\n"
    end
    js << "})();\n"
    js
  end
end
