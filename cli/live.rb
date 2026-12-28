# Live templates -> statics and dynamic slots (`rusp build`, build/live.rb).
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
  # count and the Ruby that writes it.
  #: (Array[RuspCLI::LiveTNode], String, String, Array[String]) -> Integer
  def self.live_gen_tree(nodes, path, scope, out)
    statics = [""]
    code = +""
    k = 0
    nodes.each do |nd|
      case nd.kind
      when "text"
        statics[statics.size - 1] = statics.last.to_s + nd.code
      when "code"
        code << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n"
      when "out", "region"
        code << live_slot_code(nd, k, path, scope)
        statics << ""
        k += 1
      when "loop"
        item = [""].first(0)
        ns = live_gen_item(nd.kids, path, scope, item)
        tid = live_tid(item[1, item.size - 1].to_a)
        code << "    __d.open_comp(#{k}, #{tid}, #{ns})\n"
        code << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n"
        code << "    __d.item_begin\n" << item[0].to_s << "    __d.item_end\n    end\n    __d.close_comp\n"
        statics << ""
        k += 1
      else # if / case
        code << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n" if nd.kind == "case"
        has_else = false
        nd.kids.each do |br|
          head = br.code
          has_else = true if head == "else"
          code << "    #{rewrite_code(head, "live", scope, [""].first(0))}\n"
          sub = [""].first(0)
          ns = live_gen_tree(br.kids, path, scope, sub)
          tid = live_tid(sub[1, sub.size - 1].to_a)
          code << "    __d.open_tree(#{k}, #{tid}, #{ns})\n" << sub[0].to_s << "    __d.close_tree\n"
        end
        code << "    else\n    __d.open_tree(#{k}, 0, 0)\n    __d.close_tree\n" unless has_else
        code << "    end\n"
        statics << ""
        k += 1
      end
    end
    out << code
    statics.each { |s| out << s }
    k
  end

  # A loop's body: branches and inner loops are one slot each.
  #: (Array[RuspCLI::LiveTNode], String, String, Array[String]) -> Integer
  def self.live_gen_item(nodes, path, scope, out)
    statics = [""]
    code = +""
    k = 0
    nodes.each do |nd|
      if nd.kind == "text"
        statics[statics.size - 1] = statics.last.to_s + nd.code
      elsif nd.kind == "code"
        code << "    #{rewrite_code(nd.code, "live", scope, [""].first(0))}\n"
      else
        code << live_slot_code(nd, k, path, scope)
        statics << ""
        k += 1
      end
    end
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

  # The template -> `def rusp_diff_template(__d)`.
  #: (String, String, String) -> String
  def self.compile_live_diff(src, path, scope)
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
    "  def rusp_diff_template(__d)\n    __o = __d.buf\n    __d.open_root(#{tid}, #{ns})\n#{tree[0]}    __d.close_root\n  end\n"
  end

  # `temporary_assign :name, value` lines of a live class -> the reset
  # after each render.
  #: (String) -> String
  def self.live_temporaries(src)
    resets = +""
    src.each_line do |line|
      m = line.match(/^\s*temporary_assign\s+:(\w+)\s*(?:,\s*(.+?))?\s*$/)
      next unless m
      v = m[2].to_s.strip
      resets << "    @#{m[1]} = #{v.empty? ? "nil" : v}\n"
    end
    resets.empty? ? "" : "  def rusp_after_render\n#{resets}  end\n"
  end
end
