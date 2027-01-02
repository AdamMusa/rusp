# Rusp::LiveWriter -- the static/dynamic diff of a live view.
#
# `rusp build` compiles each live template twice: once to plain HTML
# (`rusp_template`, the first render inside the page) and once into its
# static parts and dynamic slots (`rusp_diff_template`). The statics of
# every template, branch and loop body get a number at build time and
# travel once per socket; afterwards a render sends only the slots whose
# output changed, by index:
#
#   <p>Count: <%= @count %></p> <% if @admin %><a>edit</a><% end %>
#
#   first render  {"t":{"5":["<p>Count: ","</p> ",""],"6":["<a>edit</a>"]},"s":5,"0":"10","1":{"s":6}}
#   @count += 1   {"0":"11"}
#
# The server keeps no rendered HTML: per slot it keeps a 64-bit hash of
# the slot's last output (one Integer), and a slot is sent when the hash
# of its new output differs. A loop (`<% @rows.each do |r| %>`) keeps the
# hashes of each item's slots; an update sends only the items that
# changed ({"k":{"7":{"1":"new"}}}), items that moved by index
# ({"k":{"3":4}}), new items in full and the new count ({"n":999}).
# A loop whose items hold only `<%= %>` slots (and `<% %>` statements)
# also keeps the value of each slot of each item when it is an Integer, a
# String (a copy) or nil: an item whose values are those of the item at
# its index in the last render is not rendered at all (its output, a
# function of those values, is the same), so an event that changes one
# row of a thousand renders that row.
# Streams (`@streams[:rows].each_item`) keep nothing: their pending inserts
# are sent with where they go, and deletes by DOM id.
#
# Rendering is synchronous, so one writer per process serves every live
# view: the scratch buffer the slots render into, the diff being written
# and the stack of open nodes. A view's own state is a LiveDiff: its tree
# of LiveNodes and the set of statics its client holds.
module Rusp
  # The JSON text of each template's statics, by number (tmp/rusp/live.rb
  # sets the app's). 0: the empty branch; 1: one slot holding all the
  # HTML (a live class without a compiled template).
  LIVE_STATICS = ["[\"\"]", "[\"\",\"\"]"]

  def self.live_statics(list)
    LIVE_STATICS.clear
    h = 0
    list.each do |s|
      LIVE_STATICS << s
      h = ((h & 0x1FFFFFFFFFFFFF) * 31 + LiveNative.hash(s, 0, s.bytesize)) & 0x3FFFFFFFFFFFFFFF # (within 63 bits)
    end
    $rusp_live_build = h.to_s(36)
    nil
  end

  # What the statics of this build hash to: a client that kept the statics
  # of an earlier join (a reconnect) may reuse them when its page's token
  # names the same build (LiveChannel#join).
  $rusp_live_build = "0"

  module LiveNative
    ffi_source <<-C
      #include <stdint.h>
      #include <string.h>
      #ifdef SP_RUNTIME_H
      static sp_String *rl_buf(const char *dst) {
        sp_String *h = sp_str_fd_owner(dst);
        if (!h || h->data != dst || sp_String_is_immutable(h)) return NULL;
        return h;
      }
      #else
      typedef struct { char *data; int64_t len, cap; } sp_String;
      static sp_String *rl_buf(const char *dst) { (void)dst; return NULL; }
      static int sp_fd_grow(sp_String *h, int64_t n) { (void)h; (void)n; return 0; }
      static void sp_fd_publish(sp_String *h) { (void)h; }
      #endif

      static int rl_room(sp_String *h, int64_t need) {
        if (need < h->cap) return 1;
        int64_t want = need + need / 2 + 32;
        if (!sp_fd_grow(h, want / 2)) return 0;
        if (need >= h->cap && !sp_fd_grow(h, need)) return 0;
        return need < h->cap;
      }
      static void rl_commit(sp_String *h, int64_t len) {
        h->len = len;
        h->data[len] = 0;
        sp_fd_publish(h);
      }

      static inline uint64_t rl_mix(uint64_t a, uint64_t b) {
        __uint128_t r = (__uint128_t)a * b;
        return (uint64_t)r ^ (uint64_t)(r >> 64);
      }
      /* A 64-bit hash of s[from, from + n), kept to 62 bits and never 0
         (0 is "no output yet"). */
      intptr_t rusp_live_hash(const char *s, intptr_t from, intptr_t n) {
        const unsigned char *p = (const unsigned char *)s + from;
        uint64_t h = 0x9E3779B97F4A7C15ULL ^ (uint64_t)n;
        intptr_t k = n;
        while (k >= 16) {
          uint64_t a, b;
          memcpy(&a, p, 8); memcpy(&b, p + 8, 8);
          h = rl_mix(h ^ a ^ 0xa0761d6478bd642fULL, b ^ 0xe7037ed1a0b428dbULL);
          p += 16; k -= 16;
        }
        if (k >= 8) {
          uint64_t a; memcpy(&a, p, 8);
          h = rl_mix(h ^ a, 0x8ebc6af09c88c6e3ULL);
          p += 8; k -= 8;
        }
        uint64_t t = 0;
        memcpy(&t, p, (size_t)k);
        h = rl_mix(h ^ t ^ 0x589965cc75374cc3ULL, 0x1d8e4e27c47d124fULL ^ (uint64_t)k);
        h &= 0x3FFFFFFFFFFFFFFFULL;
        return (intptr_t)(h ? h : 1);
      }

      /* Cuts the String whose bytes s are to n bytes; -1 when s is not a
         live buffer. */
      intptr_t rusp_live_trunc(const char *s, intptr_t n) {
        sp_String *h = rl_buf(s);
        if (!h || n < 0 || n > h->len) return -1;
        rl_commit(h, n);
        return n;
      }

      /* Appends src[from, from + n) to dst as a JSON string literal. Only
         what JSON requires is escaped (quote, backslash, control
         characters): the text goes to a WebSocket client's JSON.parse,
         never into a <script>. -1 when dst is not a live buffer. */
      intptr_t rusp_live_json(const char *dst, const char *src, intptr_t from, intptr_t n) {
        sp_String *h = rl_buf(dst);
        if (!h || h->data == src) return -1;
        const unsigned char *p = (const unsigned char *)src + from;
        intptr_t extra = 2;
        for (intptr_t i = 0; i < n; i++) {
          unsigned char c = p[i];
          if (c == '"' || c == '\\\\') extra += 1;
          else if (c < 0x20) extra += (c == '\\n' || c == '\\r' || c == '\\t') ? 1 : 5;
        }
        int64_t at = h->len;
        if (!rl_room(h, at + n + extra)) return -1;
        char *w = h->data + at;
        *w++ = '"';
        if (extra == 2) { memcpy(w, p, (size_t)n); w += n; }
        else {
          static const char hex[] = "0123456789abcdef";
          for (intptr_t i = 0; i < n; i++) {
            unsigned char c = p[i];
            if (c == '"' || c == '\\\\') { *w++ = '\\\\'; *w++ = (char)c; }
            else if (c == '\\n') { *w++ = '\\\\'; *w++ = 'n'; }
            else if (c == '\\r') { *w++ = '\\\\'; *w++ = 'r'; }
            else if (c == '\\t') { *w++ = '\\\\'; *w++ = 't'; }
            else if (c < 0x20) { *w++ = '\\\\'; *w++ = 'u'; *w++ = '0'; *w++ = '0'; *w++ = hex[c >> 4]; *w++ = hex[c & 15]; }
            else *w++ = (char)c;
          }
        }
        *w++ = '"';
        rl_commit(h, (int64_t)(w - h->data));
        return (intptr_t)h->len;
      }

      /* Appends src[from, from + n) to dst as it is. */
      intptr_t rusp_live_append(const char *dst, const char *src, intptr_t from, intptr_t n) {
        sp_String *h = rl_buf(dst);
        if (!h || h->data == src) return -1;
        int64_t at = h->len;
        if (!rl_room(h, at + n)) return -1;
        memcpy(h->data + at, src + from, (size_t)n);
        rl_commit(h, at + n);
        return (intptr_t)h->len;
      }
    C

    ffi_func :rusp_live_hash, [:ptr, :long, :long], :long
    ffi_func :rusp_live_trunc, [:ptr, :long], :long
    ffi_func :rusp_live_json, [:ptr, :ptr, :long, :long], :long
    ffi_func :rusp_live_append, [:ptr, :ptr, :long, :long], :long

    #: (String, Integer, Integer) -> Integer
    def self.hash(b, from, n)
      return (b.byteslice(from, n).to_s.hash & 0x3FFFFFFFFFFFFFFF) | 1 if Native::INTERPRETED
      LiveNative.rusp_live_hash(b, from, n)
    end

    #: (String, Integer) -> void
    def self.trunc(b, n)
      return if b.bytesize == n
      if Native::INTERPRETED || LiveNative.rusp_live_trunc(b, n) < 0
        b.replace(b.byteslice(0, n).to_s)
      end
      nil
    end

    #: (String, String, Integer, Integer) -> void
    def self.json(out, src, from, n)
      if Native::INTERPRETED || LiveNative.rusp_live_json(out, src, from, n) < 0
        out << JSON.generate(src.byteslice(from, n).to_s.force_encoding(Encoding::UTF_8))
      end
      nil
    end

    #: (String, String, Integer, Integer) -> void
    def self.append(out, src, from, n)
      return if n <= 0
      if Native::INTERPRETED || LiveNative.rusp_live_append(out, src, from, n) < 0
        out << src.byteslice(from, n).to_s
      end
      nil
    end
  end

  # One node of a view's last render: a template (or branch) with a hash
  # per slot and a child per nested branch or loop, or a loop with a hash
  # per slot of each item (n items).
  class LiveNode
    # @rbs @tid: Integer
    # @rbs @n: Integer
    # @rbs @h: Array[Integer]
    # @rbs @kids: Array[Rusp::LiveNode]?
    # @rbs @mk: Array[Integer]?
    # @rbs @mi: Array[Integer]?
    # @rbs @ms: Array[String]?

    attr_reader :tid #: Integer
    attr_accessor :n #: Integer

    #: (Integer, Integer) -> void
    def initialize(tid, nslots)
      @tid = tid
      @n = 0
      h = [0]
      h.clear
      i = 0
      while i < nslots
        h << 0
        i += 1
      end
      @h = h
      @kids = nil
      @mk = nil
      @mi = nil
      @ms = nil
    end

    # A loop's slot values of its last render (LiveWriter#memo), by item
    # and slot: the kind of each (0 none kept, 1 an Integer, 2 a String,
    # 3 nil), the Integers and the Strings. Whether value x is v; v
    # becomes it. (One method per kind: each array stays typed.)
    #: (Integer) -> void
    def memo_room(x)
      if @mk.nil?
        a = [0]
        a.clear
        @mk = a
        b = [0]
        b.clear
        @mi = b
        c = [""]
        c.clear
        @ms = c
      end
      mk = @mk
      mi = @mi
      ms = @ms
      return if mk.nil? || mi.nil? || ms.nil?
      while mk.size <= x
        mk << 0
        mi << 0
        ms << ""
      end
      nil
    end

    #: (Integer, Integer) -> bool
    def memo_int(x, v)
      memo_room(x)
      mk = @mk
      mi = @mi
      return false if mk.nil? || mi.nil?
      return true if mk[x] == 1 && mi[x] == v
      mk[x] = 1
      mi[x] = v.to_i # (an Integer: the conversion keeps the array typed when the caller's value is untyped)
      false
    end

    #: (Integer, String) -> bool
    def memo_str(x, v)
      memo_room(x)
      mk = @mk
      ms = @ms
      return false if mk.nil? || ms.nil?
      return true if mk[x] == 2 && ms[x] == v
      mk[x] = 2
      ms[x] = v.to_s.dup # (a copy: the String may change in place)
      false
    end

    # nil (kind 3), or a value not kept (0: never the same).
    #: (Integer, Integer) -> bool
    def memo_kind(x, kind)
      memo_room(x)
      mk = @mk
      return false if mk.nil?
      return true if kind == 3 && mk[x] == 3
      mk[x] = kind
      false
    end

    #: () -> Array[Integer]
    def h
      @h
    end

    #: (Array[Integer]) -> void
    def h=(a)
      @h = a
    end

    #: (Integer) -> Rusp::LiveNode?
    def kid(k)
      ks = @kids
      return nil if ks.nil? || k >= ks.size
      x = ks[k]
      x.tid < 0 ? nil : x
    end

    #: (Integer, Rusp::LiveNode) -> void
    def set_kid(k, node)
      ks = @kids
      if ks.nil?
        ks = [node]
        ks.clear
        @kids = ks
      end
      ks << LIVE_NO_NODE while ks.size <= k
      ks[k] = node
      nil
    end
  end

  LIVE_NO_NODE = LiveNode.new(-1, 0)

  # A view's diff state: its last render and the statics its client has
  # (bits of an Integer, an Array past the first 60; a live component asks
  # its view's).
  class LiveDiff
    # @rbs @root: Rusp::LiveNode?
    # @rbs @bits: Integer
    # @rbs @more: Array[Integer]?
    # @rbs @parent: Rusp::LiveDiff?

    #: (Rusp::LiveDiff?) -> void
    def initialize(parent = nil)
      @root = nil
      @bits = 0
      @more = nil
      @parent = parent
    end

    #: () -> Rusp::LiveNode?
    def root
      @root
    end

    #: (Rusp::LiveNode?) -> void
    def root=(r)
      @root = r
    end

    # Forget the last render (a new view on the same subscription renders
    # in full); the statics the client holds stay known.
    def reset
      @root = nil
    end

    # Forget everything (a client that reconnected has no statics).
    def clear
      @root = nil
      @bits = 0
      m = @more
      m.clear unless m.nil?
    end

    # Whether the client holds statics `tid`; marks it held.
    #: (Integer) -> bool
    def sent?(tid)
      pa = @parent
      return pa.sent?(tid) unless pa.nil?
      if tid < 60
        bit = 1 << tid
        return true if (@bits & bit) != 0
        @bits = @bits | bit
        return false
      end
      s = @more
      if s.nil?
        s = [0]
        s.clear
        @more = s
      end
      t = tid - 60
      w = t >> 5
      s << 0 while s.size <= w
      bit = 1 << (t & 31)
      return true if (s[w] & bit) != 0
      s[w] = s[w] | bit
      false
    end
  end

  # The process's writer (see the top of this file).
  class LiveWriter
    # @rbs @view: Rusp::LiveDiff?
    # @rbs @owner: Rusp::Live?
    # @rbs @buf: String
    # @rbs @out: String
    # @rbs @defs: String
    # @rbs @d: Integer
    # @rbs @st_node: Array[Rusp::LiveNode]
    # @rbs @st_full: Array[Integer]
    # @rbs @st_mark: Array[Integer]
    # @rbs @st_cnt: Array[Integer]
    # @rbs @in_comp: bool
    # @rbs @c_node: Rusp::LiveNode
    # @rbs @c_full: bool
    # @rbs @c_mark: Integer
    # @rbs @c_body: Integer
    # @rbs @c_tid: Integer
    # @rbs @c_cnt: Integer
    # @rbs @c_i: Integer
    # @rbs @c_shift: Integer
    # @rbs @c_ns: Integer
    # @rbs @c_nh: Array[Integer]
    # @rbs @c_pos: Array[Integer]
    # @rbs @c_item0: Integer
    # @rbs @c_buf0: Integer
    # @rbs @c_stream: Rusp::LiveViewStream?
    # @rbs @c_mx: Integer
    # @rbs @c_msame: bool

    attr_reader :buf #: String
    attr_reader :out #: String
    attr_reader :defs #: String

    def initialize
      @view = nil
      @owner = nil
      @buf = +""
      @out = +""
      @defs = +""
      @d = 0
      n = [LIVE_NO_NODE]
      n.clear
      @st_node = n
      @st_full = [0]
      @st_full.clear
      @st_mark = [0]
      @st_mark.clear
      @st_cnt = [0]
      @st_cnt.clear
      @in_comp = false
      @c_node = LIVE_NO_NODE
      @c_full = false
      @c_mark = 0
      @c_body = 0
      @c_tid = 0
      @c_cnt = 0
      @c_i = 0
      @c_shift = 0
      @c_ns = 0
      @c_nh = [0]
      @c_nh.clear
      @c_pos = [0]
      @c_pos.clear
      @c_item0 = 0
      @c_buf0 = 0
      @c_stream = nil
      @c_mx = 0
      @c_msame = false
    end

    # A render of `owner` (a view or a live component) into `view`'s
    # state starts; the statics definitions are kept from the parts
    # before unless `fresh`.
    #: (Rusp::LiveDiff, Rusp::Live, bool) -> void
    def begin_view(view, owner, fresh = true)
      @view = view
      @owner = owner
      @buf.force_encoding(Encoding::UTF_8)
      LiveNative.trunc(@buf, 0)
      LiveNative.trunc(@out, 0)
      LiveNative.trunc(@defs, 0) if fresh
      @d = 0
      @in_comp = false
      nil
    end

    def finish
      @owner = nil
      nil
    end

    # Is `live`'s diff being written (live_component then writes a
    # reference to the component, not its HTML)?
    #: (Rusp::Live) -> bool
    def rendering?(live)
      o = @owner
      !o.nil? && o.equal?(live)
    end

    #: () -> Rusp::LiveDiff
    def view
      v = @view
      raise Error, "live diff written outside a render" if v.nil?
      v
    end

    #: (Rusp::LiveNode, bool, Integer, Integer) -> void
    def push(node, full, mark, cnt)
      d = @d
      if d < @st_node.size
        @st_node[d] = node
        @st_full[d] = full ? 1 : 0
        @st_mark[d] = mark
        @st_cnt[d] = cnt
      else
        @st_node << node
        @st_full << (full ? 1 : 0)
        @st_mark << mark
        @st_cnt << cnt
      end
      @d = d + 1
      nil
    end

    # `"s":tid`, and the statics into the definitions when the client
    # does not hold them.
    #: (Integer) -> void
    def statics(tid)
      o = @out
      o << "\"s\":"
      Escape.int_into(o, tid)
      return if view.sent?(tid)
      df = @defs
      df << "," unless df.empty?
      df << "\""
      Escape.int_into(df, tid)
      df << "\":"
      df << LIVE_STATICS[tid]
      nil
    end

    #: (String, Integer) -> void
    def key(o, k)
      o << "\""
      Escape.int_into(o, k)
      o << "\":"
      nil
    end

    #: (Integer, Integer) -> void
    def open_root(tid, ns)
      v = view
      r = v.root
      o = @out
      o << "{"
      if r.nil? || r.tid != tid
        r = LiveNode.new(tid, ns)
        v.root = r
        statics(tid)
        push(r, true, 0, 1)
      else
        push(r, false, 0, 0)
      end
      nil
    end

    def close_root
      @out << "}"
      @d = 0
      nil
    end

    # The open node was rendered before (not in full): a slot whose inputs
    # did not change since may be left out (cli/live.rb, live_scalar_ivars).
    #: () -> bool
    def kept?
      @st_full[@d - 1] == 0
    end

    # A `<%= %>` slot whose output starts at `s` in the scratch buffer.
    #: (Integer, Integer) -> void
    def slot(k, s)
      b = @buf
      n = b.bytesize - s
      if @in_comp
        # (an item's slots are hashed at its end, together)
        p = @c_pos
        p[2 * k] = s
        p[2 * k + 1] = n
        return
      end
      h = LiveNative.hash(b, s, n)
      d = @d - 1
      node = @st_node[d]
      hs = node.h
      if @st_full[d] == 1 || hs[k] != h
        hs[k] = h
        o = @out
        o << "," if @st_cnt[d] > 0
        key(o, k)
        LiveNative.json(o, b, s, n)
        @st_cnt[d] += 1
      end
      LiveNative.trunc(b, s)
      nil
    end

    # A branch (`if`/`case`) in slot k of the open node.
    #: (Integer, Integer, Integer) -> void
    def open_tree(k, tid, ns)
      d = @d - 1
      parent = @st_node[d]
      kid = parent.kid(k)
      o = @out
      mark = o.bytesize
      o << "," if @st_cnt[d] > 0
      key(o, k)
      o << "{"
      if @st_full[d] == 1 || kid.nil? || kid.tid != tid
        kid = LiveNode.new(tid, ns)
        parent.set_kid(k, kid)
        statics(tid)
        push(kid, true, mark, 1)
      else
        push(kid, false, mark, 0)
      end
      nil
    end

    def close_tree
      @d -= 1
      d = @d
      if @st_full[d] == 0 && @st_cnt[d] == 0
        LiveNative.trunc(@out, @st_mark[d])
      else
        @out << "}"
        @st_cnt[d - 1] += 1
      end
      nil
    end

    # A loop in slot k of the open node; its body has ns slots. The node
    # keeps ns + 1 hashes per item: the item's (all its output, and where
    # each slot ends), then each slot's. An item whose own hash did not
    # change costs one hash and one compare.
    #: (Integer, Integer, Integer) -> void
    def open_comp(k, tid, ns)
      d = @d - 1
      parent = @st_node[d]
      kid = parent.kid(k)
      o = @out
      @c_mark = o.bytesize
      o << "," if @st_cnt[d] > 0
      key(o, k)
      o << "{"
      @c_body = o.bytesize
      full = @st_full[d] == 1 || kid.nil? || kid.tid != tid
      if full
        kid = LiveNode.new(tid, 0)
        parent.set_kid(k, kid)
        statics(tid)
        o << ",\"d\":["
      else
        o << "\"k\":{"
      end
      @c_node = kid
      @c_full = full
      @c_tid = tid
      @c_cnt = 0
      @c_i = 0
      @c_shift = 0
      @c_ns = ns
      @c_nh.clear
      @c_stream = nil
      @c_buf0 = @buf.bytesize
      p = @c_pos
      p << 0 while p.size < 2 * ns + 2
      @in_comp = true
      nil
    end

    # The loop is a stream's (LiveViewStream#each_item): its items are sent whole,
    # with where they go, and nothing of them is kept.
    #: (Rusp::LiveViewStream) -> void
    def stream_mark(st)
      return unless @in_comp && @c_i == 0
      o = @out
      LiveNative.trunc(o, @c_body)
      statics(@c_tid)
      o << ",\"d\":["
      @c_full = true
      @c_stream = st
      nil
    end

    def item_begin
      @c_item0 = @buf.bytesize
      @c_mx = @c_i * @c_ns
      @c_msame = true
      nil
    end

    # The value of the item's next slot (a loop compiled with values kept:
    # see the top of this file), before any of its slots is rendered.
    #: (untyped) -> void
    def memo(v)
      unless @c_stream.nil? # (a stream keeps nothing of its items)
        @c_msame = false
        return
      end
      x = @c_mx
      @c_mx = x + 1
      node = @c_node
      same = if v.is_a?(Integer)
               node.memo_int(x, v)
             elsif v.is_a?(String)
               node.memo_str(x, v)
             else
               node.memo_kind(x, v.nil? ? 3 : 0)
             end
      @c_msame = false unless same
      nil
    end

    # Every value of the item is that of the item at its index in the
    # last render: the item is kept as it was, and not rendered (the
    # caller skips its slots and item_end).
    #: () -> bool
    def item_kept?
      return false unless @c_msame && !@c_full && @c_stream.nil?
      i = @c_i
      node = @c_node
      return false if i >= node.n
      old = node.h
      keep_hashes(old[i * (@c_ns + 1)], old, i)
      @c_shift = 0 # (new item i is old item i: the next items are looked for from there)
      @c_i = i + 1
      true
    end

    # Does old item j have the item hash ih?
    #: (Array[Integer], Integer, Integer, Integer) -> bool
    def same_item(old, j, ih, st)
      j >= 0 && j < @c_node.n && old[j * st] == ih
    end

    # The new hashes of the current item: its own, then each slot's
    # (copied from old item j when it is the same, else computed).
    #: (Integer, Array[Integer], Integer) -> void
    def keep_hashes(ih, old, j)
      nh = @c_nh
      nh << ih
      ns = @c_ns
      if j >= 0
        ob = j * (ns + 1) + 1
        x = 0
        while x < ns
          nh << old[ob + x]
          x += 1
        end
        return
      end
      b = @buf
      p = @c_pos
      x = 0
      while x < ns
        nh << LiveNative.hash(b, p[2 * x], p[2 * x + 1])
        x += 1
      end
      nil
    end

    def item_end
      ns = @c_ns
      st = ns + 1
      i = @c_i
      o = @out
      b = @buf
      p = @c_pos
      i0 = @c_item0
      # the item's hash: its output, and where each slot ends
      ih = LiveNative.hash(b, i0, b.bytesize - i0)
      x = 0
      while x < ns
        ih = (ih & 0x1FFFFFFFFFFFFFF) * 31 + p[2 * x + 1] + 1 # (no Integer overflow)
        x += 1
      end
      ih = 1 if ih == 0
      if @c_stream
        o << "," if @c_cnt > 0
        item_array(o, b, p, ns)
        @c_cnt += 1
      elsif @c_full
        o << "," if @c_cnt > 0
        item_array(o, b, p, ns)
        @c_cnt += 1
        keep_hashes(ih, @c_nh, -1)
      else
        old = @c_node.h
        j = i + @c_shift
        if same_item(old, j, ih, st)
          if j != i
            o << "," if @c_cnt > 0
            key(o, i)
            Escape.int_into(o, j)
            @c_cnt += 1
          end
          keep_hashes(ih, old, j)
        elsif same_item(old, j + 1, ih, st)
          @c_shift += 1
          o << "," if @c_cnt > 0
          key(o, i)
          Escape.int_into(o, j + 1)
          @c_cnt += 1
          keep_hashes(ih, old, j + 1)
        elsif same_item(old, j - 1, ih, st)
          @c_shift -= 1
          o << "," if @c_cnt > 0
          key(o, i)
          Escape.int_into(o, j - 1)
          @c_cnt += 1
          keep_hashes(ih, old, j - 1)
        elsif j == i && i < @c_node.n
          # the same item, some slots changed
          keep_hashes(ih, old, -1)
          nh = @c_nh
          nb = nh.size - ns
          ob = i * st + 1
          o << "," if @c_cnt > 0
          key(o, i)
          o << "{"
          first = true
          x = 0
          while x < ns
            if old[ob + x] != nh[nb + x]
              o << "," unless first
              first = false
              key(o, x)
              LiveNative.json(o, b, p[2 * x], p[2 * x + 1])
            end
            x += 1
          end
          o << "}"
          @c_cnt += 1
        else
          o << "," if @c_cnt > 0
          key(o, i)
          item_array(o, b, p, ns)
          @c_cnt += 1
          keep_hashes(ih, old, -1)
        end
      end
      @c_i = i + 1
      nil
    end

    #: (String, String, Array[Integer], Integer) -> void
    def item_array(o, b, p, ns)
      o << "["
      x = 0
      while x < ns
        o << "," if x > 0
        LiveNative.json(o, b, p[2 * x], p[2 * x + 1])
        x += 1
      end
      o << "]"
      nil
    end

    def close_comp
      @in_comp = false
      LiveNative.trunc(@buf, @c_buf0) # (the items' output stays until here)
      node = @c_node
      o = @out
      d = @d - 1
      st = @c_stream
      if !st.nil?
        if @c_i == 0 && !st.ops?
          LiveNative.trunc(o, @c_mark)
        else
          o << "],\"st\":"
          st.ops_json(o)
          o << "}"
          @st_cnt[d] += 1
        end
        st.rusp_sent
        node.n = 0
        @c_nh.clear
        return
      end
      if @c_full
        o << "]}"
        @st_cnt[d] += 1
      elsif @c_cnt == 0 && @c_i == node.n
        LiveNative.trunc(o, @c_mark)
      else
        o << "}"
        if @c_i != node.n
          o << ",\"n\":"
          Escape.int_into(o, @c_i)
        end
        o << "}"
        @st_cnt[d] += 1
      end
      # the new hashes become the node's; its old array is the next scratch
      old = node.h
      node.h = @c_nh
      old.clear
      @c_nh = old
      node.n = @c_i
      nil
    end
  end

  $rusp_live_w = LiveWriter.new

  # A stream (`stream :rows, items` in a live view): a collection the
  # server does not keep. Each render sends the items inserted since the
  # last one (`stream_insert`), the DOM ids deleted (`stream_delete`) and
  # whether the client empties the container first (`reset: true`); the
  # client keeps the items in the DOM.
  #
  #   <ul id="rows" rusp-update="stream">
  #     <% @streams[:rows].each_item do |dom_id, row| %><li id="<%= dom_id %>"><%= row.name %></li><% end %>
  #   </ul>
  class LiveViewStream
    # @rbs @name: String
    # @rbs @items: Array[untyped]
    # @rbs @ids: Array[String]
    # @rbs @at: Array[Integer]
    # @rbs @deletes: Array[String]
    # @rbs @reset: bool
    # @rbs @limit: Integer

    attr_reader :name #: String

    #: (String) -> void
    def initialize(name)
      @name = name
      @items = []
      @ids = [""]
      @ids.clear
      @at = [0]
      @at.clear
      @deletes = [""]
      @deletes.clear
      @reset = false
      @limit = 0
    end

    #: (String, untyped, Integer) -> void
    def insert(id, item, at)
      @items << item
      @ids << id
      @at << at
      nil
    end

    #: (String) -> void
    def delete(id)
      @deletes << id
      nil
    end

    def reset!
      @items.clear
      @ids.clear
      @at.clear
      @deletes.clear
      @reset = true
      nil
    end

    #: (Integer) -> void
    def limit_to(n)
      @limit = n
    end

    #: () -> bool
    def ops?
      !@deletes.empty? || @reset
    end

    # The pending inserts, as the template's loop reads them:
    # `@streams[:rows].each_item do |dom_id, row|`.
    def each_item
      $rusp_live_w.stream_mark(self)
      i = 0
      n = @items.size
      while i < n
        yield @ids[i], @items[i]
        i += 1
      end
      self
    end

    # [[at, ...], [deleted ids], reset, limit]
    #: (String) -> void
    def ops_json(o)
      o << "[["
      i = 0
      while i < @at.size
        o << "," if i > 0
        Escape.int_into(o, @at[i])
        i += 1
      end
      o << "],["
      i = 0
      while i < @deletes.size
        o << "," if i > 0
        Escape.json_str_into(o, @deletes[i])
        i += 1
      end
      o << "],"
      o << (@reset ? "1" : "0")
      o << ","
      Escape.int_into(o, @limit)
      o << "]"
      nil
    end

    # Sent: nothing of it is kept.
    def rusp_sent
      @items.clear
      @ids.clear
      @at.clear
      @deletes.clear
      @reset = false
      nil
    end
  end
end
