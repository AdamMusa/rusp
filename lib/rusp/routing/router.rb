require_relative "constraints"

$rusp_direct_uploads = false # Rusp.direct_uploads (rusp/storage/direct_uploads) sets it
$rusp_direct_upload_max = 100 * 1024 * 1024 # (here: storage loads after config/app.rb)
$rusp_mailbox = false # Rusp.mailbox_routing (rusp/mailer/mailbox) sets it

module Rusp
  # Routes the framework or an integration mounts (a mailbox ingress's
  # webhook, ...): [verb, path, "controller#action"], drawn after the app's
  # own. Rusp.mount_route adds one (before config/routes.rb is drawn).
  MOUNTED_ROUTES = [["", "", ""]]
  MOUNTED_ROUTES.pop

  #: (String, String, String) -> void
  def self.mount_route(verb, path, target)
    MOUNTED_ROUTES << [verb, path, target] unless MOUNTED_ROUTES.any? { |r| r[0] == verb && r[1] == path }
    nil
  end
end

module Rusp
  # A compiled route: the verb, pattern and controller#action it maps to,
  # plus everything the dispatcher would otherwise look up per request
  # (controller class, applicable callbacks) resolved once at boot.
  class Route
    attr_reader :verb #: String
    attr_reader :pattern #: String
    attr_reader :controller_path #: String
    attr_reader :action #: String
    attr_reader :name #: String
    attr_accessor :controller_class
    attr_accessor :before #: Array[Integer]
    attr_accessor :after #: Array[Integer]
    # around_action numbers; when there are any, the whole chain in order:
    # chain_kinds (0 before, 1 after, 2 around) and chain_ids.
    attr_accessor :around #: Array[Integer]
    attr_accessor :chain_kinds #: Array[Integer]
    attr_accessor :chain_ids #: Array[Integer]
    attr_accessor :action_id #: Integer
    attr_accessor :action_missing #: bool
    # A route to a controller the app does not have: that controller's name ("" otherwise).
    attr_accessor :missing_controller #: String
    attr_reader :param_keys #: Array[String]
    # "posts/index": the template an implicit render looks for (made once,
    # not concatenated per request).
    attr_reader :view_name #: String
    attr_accessor :csrf #: bool
    attr_accessor :rate_limits
    attr_accessor :rescues
    attr_reader :rescue_ids #: Array[Integer]
    # Segment constraints (`constraints: { id: /\d+/ }`): checked only for
    # routes that have them (`constrained`); a route that shares a trie
    # node and verb with a constrained one is its `alt`, tried next.
    attr_accessor :constrained #: bool
    attr_accessor :constraint_keys #: Array[String]
    attr_accessor :constraint_res #: Array[Regexp]
    attr_accessor :alt #: Rusp::Route?
    # Request constraints (subdomain:, host:, a lambda, api_version):
    # checked after the path matched, only for routes that have them.
    attr_accessor :req_constrained #: bool
    attr_accessor :req_constraints
    # `get "/old", to: redirect("/new/%{id}", status: 301)`
    attr_accessor :redirect_to #: String
    attr_accessor :redirect_status #: Integer
    # `live "/search", SearchLive`: the live class the page mounts.
    attr_accessor :live_class #: String

    #: (String, String, String, String, String) -> void
    def initialize(verb, pattern, controller_path, action, name)
      @verb = verb
      @pattern = pattern
      @controller_path = controller_path
      @action = action
      @view_name = "#{controller_path}/#{action}".freeze
      @action_id = -1
      @action_missing = false
      @missing_controller = ""
      # CSRF protection is on unless the controller chain says
      # skip_forgery_protection; App#boot! settles it.
      @csrf = true
      @rate_limits = []
      # Names of the dynamic segments, in order: "/posts/:post_id/c/*rest"
      # -> ["post_id", "rest"]. Kept per route, since routes that share a
      # trie node may name the same segment differently.
      keys = [""]
      keys.pop
      pattern.split("/").each do |seg|
        # (Frozen: a Hash copies a key String that is not.)
        keys << seg[1..].to_s.freeze if seg.start_with?(":") || seg.start_with?("*")
      end
      @param_keys = keys
      @name = name
      @controller_class = nil
      # Callback numbers (Controller.rusp_callback_id), resolved at boot.
      @before = [0]
      @before.pop
      @after = [0]
      @after.pop
      @around = [0]
      @around.pop
      @chain_kinds = [0]
      @chain_kinds.pop
      @chain_ids = [0]
      @chain_ids.pop
      @rescues = []
      @rescue_ids = [0]
      @rescue_ids.pop
      @constrained = false
      @constraint_keys = [""]
      @constraint_keys.pop
      @constraint_res = [/x/]
      @constraint_res.pop
      @alt = nil
      @req_constrained = false
      @req_constraints = [RouteConstraint.new]
      @req_constraints.pop
      @redirect_to = ""
      @redirect_status = 301
      @live_class = ""
    end

    def to_s
      "#{@verb.ljust(7)} #{@pattern.ljust(32)} #{target_text}"
    end

    # The constraints, described ("subdomain: \"api\", ..."). Each is
    # narrowed to the constraint classes first: a `describe` on a value of no
    # known class would have every class's describe as a candidate.
    #: (Array[Rusp::RouteConstraint]) -> String
    def self.describe_all(list)
      out = +""
      list.each do |c|
        next unless c.is_a?(RouteConstraint)
        out << ", " unless out.empty?
        out << c.describe
      end
      out
    end

    # controller#action (or the redirect), with any request constraints.
    #: () -> String
    def target_text
      target = @redirect_to.empty? ? "#{@controller_path}##{@action}" : "redirect(#{@redirect_status}) #{@redirect_to}"
      cons = @req_constrained ? "  {" + Route.describe_all(@req_constraints) + "}" : ""
      target + cons
    end

    # One row of `routes`: [prefix (the route's name), verb, pattern, target].
    #: () -> Array[String]
    def table_row
      [@name.to_s, @verb, @pattern, target_text]
    end

    # Do the request constraints hold?
    #: (Rusp::Request) -> bool
    def request_matches?(request)
      @req_constraints.each { |c| return false unless c.matches?(request) }
      true
    end

    # Does path[0, len] satisfy this route's segment constraints? (Only
    # asked of constrained routes.) Each constrained segment must match
    # its pattern as a whole.
    #: (String, Integer) -> bool
    def constraints_match?(path, len)
      segs = path[0, len].to_s.split("/")
      psegs = @pattern.split("/")
      i = 0
      while i < psegs.size
        ps = psegs[i]
        if ps.start_with?(":")
          k = ps[1..].to_s
          j = @constraint_keys.index(k)
          if j
            v = Params.unescape(segs[i].to_s)
            m = v.match(@constraint_res[j.to_i])
            return false if m.nil? || m[0] != v
          end
        end
        i += 1
      end
      true
    end
  end

  # What `redirect("/new")` returns inside Rusp.routes.
  class RouteRedirect
    attr_reader :target #: String
    attr_reader :status #: Integer

    def initialize(target, status)
      @target = target
      @status = status
    end
  end

  # The route trie's matcher, in C: Router builds a copy of its RouteNode
  # trie here (once, at the first request with a dynamic path) and asks it
  # for the leaf a path reaches, in the order Router#walk tries them
  # (static children, then the :param, then the *glob). It answers where
  # the dynamic segments are, not Strings: Request#rusp_path_param slices
  # one when the app reads it. A leaf whose route has segment constraints
  # (`id: /\d+/`) is left to Router#walk, which can call the regexps.
  module RouteNative
    ffi_source <<-'C'
      #include <stdint.h>
      #include <stdlib.h>
      #include <string.h>

      #define RT_FALLBACK (-2)
      #define RT_MAX_SEGS 64
      #define RT_MAX_DEPTH 256

      typedef struct { int32_t cstart, ccount, param; uint16_t leaf, leaf_ruby, glob, glob_ruby; } rt_node;
      typedef struct { int64_t off; int32_t len, child; } rt_kid;
      typedef struct {
        rt_node *nodes; int32_t nn, ncap;
        rt_kid *kids; int32_t nk, kcap;
        char *names; int64_t nl, nlcap;
      } rt_trie;

      /* Tries by handle (index + 1). Built at boot, before the event loops
         start, and only read after that. */
      static rt_trie **rt_tries;
      static intptr_t rt_ntries;

      /* The last match's dynamic segments, left to right: offset bits 0-23,
         length 24-47, bit 48 a *glob (the rest of the path). Per thread. */
      static _Thread_local int64_t rt_seg[RT_MAX_SEGS];
      static _Thread_local intptr_t rt_nseg;

      static rt_trie *rt_get(intptr_t h) {
        return h >= 1 && h <= rt_ntries ? rt_tries[h - 1] : NULL;
      }

      intptr_t rusp_rt_new(void) {
        rt_trie *t = (rt_trie *)calloc(1, sizeof *t);
        if (!t) return 0;
        rt_trie **p = (rt_trie **)realloc(rt_tries, (size_t)(rt_ntries + 1) * sizeof *p);
        if (!p) { free(t); return 0; }
        rt_tries = p;
        rt_tries[rt_ntries++] = t;
        return rt_ntries;
      }

      intptr_t rusp_rt_free(intptr_t h) {
        rt_trie *t = rt_get(h);
        if (!t) return 0;
        free(t->nodes); free(t->kids); free(t->names); free(t);
        rt_tries[h - 1] = NULL;
        return 1;
      }

      /* Node `id` (ids are given in order, from 0): its :param child (-1
         none), the verbs that end at it (leaf), those of them whose route
         has segment constraints (leaf_ruby), and the same for its *glob.
         Verb bits: GET 1, POST 2, PUT 4, PATCH 8, DELETE 16, HEAD 32,
         OPTIONS 64. Answers 0, or -1. */
      intptr_t rusp_rt_node(intptr_t h, intptr_t id, intptr_t param, intptr_t leaf, intptr_t leaf_ruby, intptr_t glob, intptr_t glob_ruby) {
        rt_trie *t = rt_get(h);
        if (!t || id != t->nn || id >= 0x7FFFFFFF) return -1;
        if (t->nn == t->ncap) {
          int32_t c = t->ncap ? t->ncap * 2 : 16;
          rt_node *p = (rt_node *)realloc(t->nodes, (size_t)c * sizeof *p);
          if (!p) return -1;
          t->nodes = p; t->ncap = c;
        }
        rt_node *n = &t->nodes[t->nn++];
        n->cstart = t->nk; n->ccount = 0; n->param = (int32_t)param;
        n->leaf = (uint16_t)leaf; n->leaf_ruby = (uint16_t)leaf_ruby;
        n->glob = (uint16_t)glob; n->glob_ruby = (uint16_t)glob_ruby;
        return 0;
      }

      /* A static child of the last node added, in Router's order. */
      intptr_t rusp_rt_child(intptr_t h, const char *name, intptr_t nlen, intptr_t child) {
        rt_trie *t = rt_get(h);
        if (!t || t->nn == 0 || nlen < 0 || nlen > 0xFFFFFF) return -1;
        if (t->nk == t->kcap) {
          int32_t c = t->kcap ? t->kcap * 2 : 16;
          rt_kid *p = (rt_kid *)realloc(t->kids, (size_t)c * sizeof *p);
          if (!p) return -1;
          t->kids = p; t->kcap = c;
        }
        if (t->nl + nlen > t->nlcap) {
          int64_t c = t->nlcap ? t->nlcap : 256;
          while (c < t->nl + nlen) c *= 2;
          char *p = (char *)realloc(t->names, (size_t)c);
          if (!p) return -1;
          t->names = p; t->nlcap = c;
        }
        memcpy(t->names + t->nl, name, (size_t)nlen);
        rt_kid *k = &t->kids[t->nk++];
        k->off = t->nl; k->len = (int32_t)nlen; k->child = (int32_t)child;
        t->nl += nlen;
        t->nodes[t->nn - 1].ccount++;
        return 0;
      }

      typedef struct { rt_trie *t; const char *p; intptr_t len, verb; int glob; intptr_t segs[RT_MAX_SEGS]; intptr_t nseg; } rt_m;

      /* The verb's route at a node with verbs `have`: the verb's own, or
         GET's for HEAD. 0 none. */
      static intptr_t rt_pick(intptr_t verb, intptr_t have) {
        if (have & verb) return verb;
        if (verb == 32 && (have & 1)) return 1;
        return 0;
      }

      /* Router#walk: the node path[pos, len) reaches below n, -1 none,
         RT_FALLBACK when Ruby must decide. */
      static intptr_t rt_walk(rt_m *m, intptr_t n, intptr_t pos, int depth) {
        if (depth > RT_MAX_DEPTH) return RT_FALLBACK;
        const rt_node *nd = &m->t->nodes[n];
        if (pos >= m->len) {
          intptr_t v = rt_pick(m->verb, nd->leaf);
          if (!v) return -1;
          return (nd->leaf_ruby & v) ? RT_FALLBACK : n;
        }
        const char *s = m->p + pos;
        const char *sl = memchr(s, '/', (size_t)(m->len - pos));
        intptr_t e = sl ? (intptr_t)(sl - m->p) : m->len;
        intptr_t seglen = e - pos;
        for (int32_t i = 0; i < nd->ccount; i++) {
          const rt_kid *k = &m->t->kids[nd->cstart + i];
          if (k->len == seglen && memcmp(m->t->names + k->off, s, (size_t)seglen) == 0) {
            if (k->child < 0 || k->child >= m->t->nn) return RT_FALLBACK;
            intptr_t r = rt_walk(m, k->child, e + 1, depth + 1);
            if (r != -1) return r;
            break; /* (names are unique in a node) */
          }
        }
        if (nd->param >= 0 && seglen > 0) {
          if (nd->param >= m->t->nn) return RT_FALLBACK;
          intptr_t r = rt_walk(m, nd->param, e + 1, depth + 1);
          if (r == RT_FALLBACK) return r;
          if (r >= 0) {
            if (m->nseg >= RT_MAX_SEGS) return RT_FALLBACK;
            m->segs[m->nseg++] = pos | (seglen << 24);
            return r;
          }
        }
        intptr_t v = rt_pick(m->verb, nd->glob);
        if (v) {
          if (nd->glob_ruby & v) return RT_FALLBACK;
          if (m->nseg >= RT_MAX_SEGS) return RT_FALLBACK;
          m->segs[m->nseg++] = pos | ((m->len - pos) << 24) | ((intptr_t)1 << 48);
          m->glob = 1;
          return n;
        }
        return -1;
      }

      /* The leaf `verb` + path[0, len) reaches: node id * 2 (+ 1 when its
         *glob took the rest of the path), -1 no route, RT_FALLBACK ask
         Router#walk. Matching starts at offset 1 (after the leading "/"),
         as Router#dynamic_route does. */
      intptr_t rusp_rt_match(intptr_t h, const char *path, intptr_t len, intptr_t verb) {
        rt_nseg = 0;
        rt_trie *t = rt_get(h);
        if (!t || t->nn == 0 || verb <= 0 || len < 0 || len > 0xFFFFFF) return RT_FALLBACK;
        rt_m m;
        m.t = t; m.p = path; m.len = len; m.verb = verb; m.glob = 0; m.nseg = 0;
        intptr_t r = rt_walk(&m, 0, 1, 0);
        if (r < 0) return r;
        /* captured while unwinding (right to left): stored left to right */
        for (intptr_t i = 0; i < m.nseg; i++) rt_seg[i] = m.segs[m.nseg - 1 - i];
        rt_nseg = m.nseg;
        return r * 2 + m.glob;
      }

      intptr_t rusp_rt_nseg(void) { return rt_nseg; }
      intptr_t rusp_rt_seg(intptr_t i) { return i >= 0 && i < rt_nseg ? (intptr_t)rt_seg[i] : -1; }
    C

    ffi_func :rusp_rt_new, [], :long
    ffi_func :rusp_rt_free, [:long], :long
    ffi_func :rusp_rt_node, [:long, :long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_rt_child, [:long, :str, :long, :long], :long
    ffi_func :rusp_rt_match, [:long, :str, :long, :long], :long
    ffi_func :rusp_rt_nseg, [], :long
    ffi_func :rusp_rt_seg, [:long], :long
  end

  # Segment trie for patterns with dynamic segments (`/users/:id`,
  # `/files/*path`). Static patterns never reach it: they are answered
  # from one Hash lookup keyed by "VERB path".
  class RouteNode
    # Static child segments, as two parallel arrays: matched against the
    # request path in place (no String per segment), scanned in order.
    attr_reader :child_names #: Array[String]
    attr_reader :child_nodes
    attr_accessor :param_child #: Rusp::RouteNode?
    attr_accessor :glob_name #: String
    attr_accessor :glob_routes #: Hash[String, Rusp::Route]
    attr_accessor :routes #: Hash[String, Rusp::Route]

    def initialize
      @child_names = [""]
      @child_names.pop
      @child_nodes = []
      @param_child = nil
      @glob_name = ""
      @glob_routes = {}
      @routes = {}
    end

    # The static child named `seg`, made if missing (route table building).
    #: (String) -> Rusp::RouteNode
    def child!(seg)
      i = @child_names.index(seg)
      return @child_nodes[i.to_i] if i
      n = RouteNode.new
      @child_names << seg
      @child_nodes << n
      n
    end

    # The static child whose name is path[pos, len], or nil.
    #: (String, Integer, Integer) -> Rusp::RouteNode?
    def child_at(path, pos, len)
      names = @child_names
      i = 0
      n = names.size
      while i < n
        nm = names[i]
        return @child_nodes[i] if nm.bytesize == len && Native.rusp_bytes_eq(path, pos, nm, len) == 1
        i += 1
      end
      nil
    end
  end

  class Router
    RESOURCE_ACTIONS = [:index, :new, :create, :show, :edit, :update, :destroy]
    SINGULAR_ACTIONS = [:new, :create, :show, :edit, :update, :destroy]

    attr_reader :routes
    # @rbs @static: Hash[String, Integer]
    # @rbs @static_get: Hash[String, Integer]
    # @rbs @cable_paths: Hash[String, Integer]

    # @rbs @c_trie: Integer
    # @rbs @c_nodes: Array[Rusp::RouteNode]

    def initialize
      @c_trie = 0 # RouteNative's copy of the trie (0: not built yet)
      @c_nodes = [RouteNode.new]
      @c_nodes.pop
      @routes = []
      # "VERB path" / path -> index into @routes: a typed String => Integer
      # table, so a lookup never boxes the key or the value.
      @static = Router.index_table
      @cable_paths = Router.index_table
      @spa = ""
      @spa_prefixes = [""]
      @spa_prefixes.pop
      @spa_files = [""]
      @spa_files.pop
      @static_get = Router.index_table
      @health_idx = -1 # the implicit GET /up's place in @routes (-1: none)
      @root = RouteNode.new
      @path_scope = []
      @module_scope = []
      @resource_stack = []
      @member_mode = [""] # "member" / "collection" inside those blocks
      @member_mode.pop
      @as_scope = [""]
      @as_scope.pop
      @constraint_scope = []
      @concerns = {}
      @shallow = [false]
      @shallow.pop
    end

    # ---- the DSL ----------------------------------------------------------

    def draw(&block)
      instance_eval(&block)
      add_health_route
      op = $rusp_openapi_path # Rusp.openapi (rusp/support/openapi)
      add("GET", op.to_s, "rusp/openapi#show", nil) if !op.nil? && !op.to_s.empty? && !@static_get.key?(op.to_s)
      # Rusp.direct_uploads (rusp/storage/direct_uploads)
      add("POST", "/rusp/storage/direct_uploads", "rusp/direct_uploads#create", nil) if $rusp_direct_uploads
      # Rusp.mailbox_routing (rusp/mailer/mailbox): the relay ingress
      add("POST", "/rusp/mailbox/relay", "rusp/mailbox_relay#create", nil) if $rusp_mailbox
      MOUNTED_ROUTES.each { |r| add(r[0], r[1], r[2], nil) } # Rusp.mount_route (mailbox ingresses, integrations)
      self
    end

    # GET /up -> 200 "OK" unless the app routes that path itself or turned
    # it off (Rusp.health_check, in rusp/logging).
    #
    # Each draw ends here, and Rusp's own libraries draw their routes
    # before the app's: an app route to the same path drawn later takes
    # the implicit route's place (see add), so the path is listed once.
    def add_health_route
      hp = HEALTH[0].to_s
      return if hp.empty? || @static_get.key?(hp)
      add("GET", hp, "rusp/health#show", nil)
      @health_idx = @routes.size - 1
    end

    # Inside Rusp.routes: health_check "/healthz" (or false).
    def health_check(path, body: "OK")
      Rusp.health_check(path, body: body)
    end

    # WebSocket endpoint speaking the actioncable-v1-json subprotocol.
    def cable(path = "/cable")
      @cable_paths[normalize(path)] = 1
    end

    #: (String) -> bool
    def cable_path?(path)
      @cable_paths.key?(path)
    end

    def cable_any?
      !@cable_paths.empty?
    end

    #: () -> Array[String]
    def cable_paths
      @cable_paths.keys
    end

    # Unknown GET paths serve the single-page app's entry file (client-side
    # routing), as a decoupled React/Vue/Svelte build expects.
    def spa_fallback(file = "index.html")
      @spa = "/" + file.to_s.delete_prefix("/")
    end

    def spa_file
      @spa
    end

    # `spa "/app"`: a GET under /app that no route or embedded file
    # answers, from a client that accepts HTML, gets the single-page app's
    # index.html (the frontend's build, else public/index.html), so the
    # client's own router handles /app/settings/42. Routes (an API) and
    # assets still win. `spa "/"` covers every path. `index:` names
    # another embedded file ("/admin.html").
    def spa(prefix = "/", index: "")
      pre = "/" + prefix.to_s.delete_prefix("/").delete_suffix("/")
      @spa_prefixes << pre
      @spa_files << index.to_s
      nil
    end

    #: () -> Array[String]
    def spa_prefixes
      @spa_prefixes
    end

    #: () -> Array[String]
    def spa_files
      @spa_files
    end

    # `root "pages#home"` or `root to: "pages#home"`
    def root(target = nil, to: nil)
      add("GET", "/", (to || target).to_s, "root")
    end

    # `get "/x", to: "a#b"`, or the one-pair form `get "/x" => "a#b"`
    # (its pair arrives as a keyword with a String key: **pair)
    def get(path = nil, to: nil, as: nil, constraints: nil, **pair);    map_pair("GET", path, to, as, constraints, pair); end
    def post(path = nil, to: nil, as: nil, constraints: nil, **pair);   map_pair("POST", path, to, as, constraints, pair); end
    def put(path = nil, to: nil, as: nil, constraints: nil, **pair);    map_pair("PUT", path, to, as, constraints, pair); end
    def patch(path = nil, to: nil, as: nil, constraints: nil, **pair);  map_pair("PATCH", path, to, as, constraints, pair); end
    def delete(path = nil, to: nil, as: nil, constraints: nil, **pair); map_pair("DELETE", path, to, as, constraints, pair); end

    # `live "/search", SearchLive`: a page holding the live view (the
    # application layout around it); links between live routes
    # (live_redirect, push_navigate) mount the next view over the same
    # WebSocket instead of loading a page. The path's parameters and the
    # query reach mount and handle_params.
    def live(path, klass, as: nil)
      name = klass.is_a?(String) ? klass : klass.name.to_s
      route = add("GET", scoped_path(normalize(path.to_s)), "rusp/live_page#show", as.nil? ? "" : as.to_s)
      route.live_class = name
      route
    end

    # `match "/x", to: "a#b", via: [:get, :post]` (via: :all for every verb;
    # also `match "/x" => "a#b", via: ...`)
    def match(path = nil, to: nil, via: [:get], as: nil, constraints: nil, **pair)
      verbs = via.is_a?(Array) ? via.map(&:to_s) : [via.to_s]
      verbs = %w[get post put patch delete] if verbs == ["all"]
      verbs.each { |v| map_pair(v.upcase, path, to, as, constraints, pair) }
    end

    # `get "/old", to: redirect("/new")`; `%{name}` takes a path segment:
    # `get "/stories/:name", to: redirect("/articles/%{name}", status: 302)`.
    def redirect(target, status: 301)
      RouteRedirect.new(target.to_s, status.to_i)
    end

    # `namespace :admin do ... end`: path, controller module and helper prefix.
    def namespace(name, path: nil, as: nil, &block)
      @path_scope.push(normalize(path.nil? ? name.to_s : path.to_s))
      @module_scope.push(name.to_s)
      @as_scope.push(as.nil? ? name.to_s : as.to_s)
      instance_eval(&block)
      @as_scope.pop
      @module_scope.pop
      @path_scope.pop
    end

    # `scope "/v1" do`, `scope path: "/v1", module: "v1", as: "v1" do`
    def scope(spath = nil, path: nil, as: nil, constraints: nil, **opts, &block)
      pth = path.nil? ? spath : path
      mod = opts[:module]
      @path_scope.push(pth.nil? ? "" : normalize(pth))
      @module_scope.push(mod.to_s) unless mod.nil?
      @as_scope.push(as.to_s) unless as.nil?
      @constraint_scope.push(constraints) unless constraints.nil?
      instance_eval(&block)
      @constraint_scope.pop unless constraints.nil?
      @as_scope.pop unless as.nil?
      @module_scope.pop unless mod.nil?
      @path_scope.pop
    end

    # `constraints(id: /\d+/) do ... end`: every route inside.
    def constraints(cons, &block)
      @constraint_scope.push(cons)
      instance_eval(&block)
      @constraint_scope.pop
    end

    # `concern :commentable do resources :comments end`, then
    # `resources :posts, concerns: :commentable` or `concerns :commentable`.
    def concern(name, &block)
      @concerns[name.to_s] = block
    end

    def concerns(*names)
      names.flatten.each do |n|
        blk = @concerns[n.to_s]
        raise ArgumentError, "no routing concern named #{n} (declare it with `concern :#{n} do ... end` first)" if blk.nil?
        instance_eval(&blk)
      end
    end

    # `resources :posts, only: [:index, :show] do ... end`; also path:,
    # controller:, param:, as:, constraints:, concerns:, shallow: true.
    def resources(name, only: nil, except: nil, path: nil, controller: nil, param: nil, as: nil, constraints: nil,
                  concerns: nil, shallow: false, &block)
      plural = name.to_s
      singular = Inflect.singularize(plural)
      hname = as.nil? ? plural : as.to_s
      hsing = as.nil? ? singular : Inflect.singularize(as.to_s)
      ctrl = controller.nil? ? controller_for(plural) : controller_for(controller.to_s)
      seg = "/" + (path.nil? ? plural : path.to_s.delete_prefix("/"))
      key = param.nil? ? "id" : param.to_s
      base = scoped_path(seg)
      # shallow: member routes leave the parents out of the path
      sh = shallow || (!@shallow.empty? && @shallow.last)
      member_base = sh && !@resource_stack.empty? ? shallow_path(seg) : base
      acts = pick(RESOURCE_ACTIONS, only, except)
      acts.each do |a|
        case a
        when :index   then add("GET",    base,                       ctrl + "#index",   hname, constraints)
        when :create  then add("POST",   base,                       ctrl + "#create",  acts.include?(:index) ? nil : hname, constraints)
        when :new     then add("GET",    base + "/new",              ctrl + "#new",     "new_" + hsing, constraints)
        when :show    then add("GET",    member_base + "/:" + key,   ctrl + "#show",    hsing, constraints, member_base != base)
        when :edit    then add("GET",    member_base + "/:" + key + "/edit", ctrl + "#edit", "edit_" + hsing, constraints, member_base != base)
        when :update
          add("PATCH", member_base + "/:" + key, ctrl + "#update", acts.include?(:show) ? nil : hsing, constraints, member_base != base)
          add("PUT",   member_base + "/:" + key, ctrl + "#update", nil, constraints)
        when :destroy
          add("DELETE", member_base + "/:" + key, ctrl + "#destroy", acts.include?(:show) || acts.include?(:update) ? nil : hsing,
              constraints, member_base != base)
        end
      end
      if block || !concerns.nil?
        # children of a shallow-nested resource nest under its shallow path
        child = member_base == base ? seg + "/:" + singular + "_id" : "\0" + member_base + "/:" + singular + "_id"
        @resource_stack.push([plural, singular, ctrl, seg, key, member_base, child])
        @path_scope.push(child)
        @shallow.push(sh)
        @constraint_scope.push(constraints) unless constraints.nil?
        unless concerns.nil?
          list = concerns.is_a?(Array) ? concerns : [concerns]
          list.each { |c| self.concerns(c) }
        end
        instance_eval(&block) if block
        @constraint_scope.pop unless constraints.nil?
        @shallow.pop
        @path_scope.pop
        @resource_stack.pop
      end
    end

    # Singular resource: `resource :profile` (no :id, no index).
    def resource(name, only: nil, except: nil, path: nil, controller: nil, &block)
      singular = name.to_s
      ctrl = controller.nil? ? controller_for(Inflect.pluralize(singular)) : controller_for(controller.to_s)
      base = scoped_path("/" + (path.nil? ? singular : path.to_s.delete_prefix("/")))
      if block
        child = "/" + (path.nil? ? singular : path.to_s.delete_prefix("/"))
        @resource_stack.push([singular, singular, ctrl, child, "", base, child])
        @path_scope.push(child)
        @shallow.push(false)
        instance_eval(&block)
        @shallow.pop
        @path_scope.pop
        @resource_stack.pop
      end
      acts = pick(SINGULAR_ACTIONS, only, except)
      # the path's name goes on its first route
      # (resource :session, only: [:new, :create]: session_path is the POST's)
      acts.each do |a|
        case a
        when :show    then add("GET",    base,           ctrl + "#show",    singular)
        when :create  then add("POST",   base,           ctrl + "#create",  acts.include?(:show) ? nil : singular)
        when :new     then add("GET",    base + "/new",  ctrl + "#new",     "new_" + singular)
        when :edit    then add("GET",    base + "/edit", ctrl + "#edit",    "edit_" + singular)
        when :update
          add("PATCH", base, ctrl + "#update", acts.include?(:show) || acts.include?(:create) ? nil : singular)
          add("PUT",   base, ctrl + "#update", nil)
        when :destroy
          add("DELETE", base, ctrl + "#destroy", acts.include?(:show) || acts.include?(:create) || acts.include?(:update) ? nil : singular)
        end
      end
    end

    # Inside `resources ... do`: routes on one record (`/posts/:id/publish`).
    def member(&block)
      @member_mode.push("member")
      @path_scope.pop
      top = @resource_stack.last
      @path_scope.push("\0" + top[5] + (top[4].empty? ? "" : "/:" + top[4]))
      instance_eval(&block)
      @path_scope.pop
      @path_scope.push(top[6])
      @member_mode.pop
    end

    # Inside `resources ... do`: routes on the collection (`/posts/search`).
    def collection(&block)
      @member_mode.push("collection")
      @path_scope.pop
      top = @resource_stack.last
      @path_scope.push(top[3])
      instance_eval(&block)
      @path_scope.pop
      @path_scope.push(top[6])
      @member_mode.pop
    end

    # ---- lookup ------------------------------------------------------------

    # Answers the Route for verb + path and fills `params` with the dynamic
    # segments, or nil.
    #: () -> Hash[String, Integer]
    def self.index_table
      t = { "" => 0 }
      t.delete("")
      t
    end

    #: (String, String, Hash[String, String]) -> Rusp::Route?
    def recognize(verb, path, params)
      static_route(verb, path) || dynamic_route(verb, path, params)
    end

    # Patterns without dynamic segments: one Hash lookup, no allocation
    # for GET (the common case).
    #: (String, String) -> Rusp::Route?
    def static_route(verb, path)
      i = verb == "GET" ? @static_get[path] : @static[verb + " " + path]
      if i.nil? && path.length > 1 && path.end_with?("/")
        p = path[0, path.length - 1]
        i = verb == "GET" ? @static_get[p] : @static[verb + " " + p]
      end
      i.nil? ? nil : @routes[i]
    end

    # The bit RouteNative knows a verb by (0: another verb, left to Ruby).
    #: (String) -> Integer
    def self.verb_bit(v)
      return 1 if v == "GET"
      return 2 if v == "POST"
      return 32 if v == "HEAD"
      return 8 if v == "PATCH"
      return 4 if v == "PUT"
      return 16 if v == "DELETE"
      v == "OPTIONS" ? 64 : 0
    end

    # The verbs of a node's routes (bits 0-7), and those whose route has
    # segment constraints (bits 8-15).
    #: (Hash[String, Rusp::Route]) -> Integer
    def self.verb_masks(routes)
      m = 0
      routes.each do |v, r|
        b = Router.verb_bit(v)
        m |= b
        m |= b << 8 if r.constrained
      end
      m
    end

    # RouteNative's copy of the trie, built on first use (the trie is
    # complete by then: routes are drawn at boot); 0 when there is none.
    #: () -> Integer
    def c_trie
      t = @c_trie
      return t if t != 0
      @c_trie = -1
      return -1 if Native::INTERPRETED
      nodes = [@root]
      kids = [[0]]
      kids.pop
      params = [0]
      params.pop
      i = 0
      while i < nodes.size
        n = nodes[i]
        ids = [0]
        ids.pop
        n.child_nodes.each do |c|
          ids << nodes.size
          nodes << c
        end
        pc = n.param_child
        if pc
          params << nodes.size
          nodes << pc
        else
          params << -1
        end
        kids << ids
        i += 1
      end
      h = RouteNative.rusp_rt_new
      return -1 if h <= 0
      i = 0
      while i < nodes.size
        n = nodes[i]
        lm = Router.verb_masks(n.routes)
        gm = n.glob_name.empty? ? 0 : Router.verb_masks(n.glob_routes)
        if RouteNative.rusp_rt_node(h, i, params[i], lm & 255, lm >> 8, gm & 255, gm >> 8) != 0
          RouteNative.rusp_rt_free(h)
          return -1
        end
        names = n.child_names
        ids = kids[i]
        j = 0
        while j < names.size
          nm = names[j]
          nl = nm.bytesize
          RouteNative.rusp_rt_child(h, nm, nl, ids[j])
          j += 1
        end
        i += 1
      end
      @c_nodes = nodes
      @c_trie = h
      h
    end

    # dynamic_route for a request: the route, with where its dynamic
    # segments are left on the request (Request#rusp_route_segs), no
    # String or Hash made; the request's path params are a Hash
    # (Request#path_params) only when Router#walk had to answer. nil: no
    # route.
    #: (String, String, Rusp::Request) -> Rusp::Route?
    def dynamic_match(verb, path, request)
      t = c_trie
      vb = Router.verb_bit(verb)
      if t > 0 && vb > 0
        len = path.bytesize
        len -= 1 while len > 1 && path.getbyte(len - 1) == 47
        r = RouteNative.rusp_rt_match(t, path, len, vb)
        return nil if r == -1
        if r >= 0
          node = @c_nodes[r >> 1]
          routes = (r & 1) == 1 ? node.glob_routes : node.routes
          route = routes[verb]
          route = routes["GET"] if route.nil? && verb == "HEAD"
          if route
            n = RouteNative.rusp_rt_nseg
            request.rusp_route_segs(route, n, RouteNative.rusp_rt_seg(0), RouteNative.rusp_rt_seg(1))
            if n > 2
              h = Params.table
              keys = route.param_keys
              j = 0
              while j < n && j < keys.size
                h[keys[j]] = Request.seg_value(path, RouteNative.rusp_rt_seg(j))
                j += 1
              end
              request.path_params = h
            end
            return route
          end
        end
      end
      rp = Params.table
      route = dynamic_route(verb, path, rp)
      request.path_params = rp if route
      route
    end

    #: (String, String, Hash[String, String]) -> Rusp::Route?
    def dynamic_route(verb, path, params)
      vals = [""]
      vals.pop
      # Trailing slashes name no segment ("/users/42/" is "/users/42"), as
      # String#split drops trailing empty fields.
      len = path.bytesize
      len -= 1 while len > 1 && path.getbyte(len - 1) == 47
      r = walk(@root, path, 1, len, verb, vals)
      if r
        keys = r.param_keys
        n = vals.size
        j = 0
        while j < n
          params[keys[j]] = vals[n - 1 - j] # captured while unwinding: reversed
          j += 1
        end
      end
      r
    end

    # A route with request constraints, or the first of its alternatives
    # (same verb and path, declared later) whose constraints hold; the
    # path parameters follow the chosen route's names.
    #: (Rusp::Route, Rusp::Request, String, Hash[String, String]) -> Rusp::Route?
    def request_route(route, request, path, rp)
      r = route
      len = path.bytesize
      len -= 1 while len > 1 && path.getbyte(len - 1) == 47
      while r
        if (!r.constrained || r.constraints_match?(path, len)) && r.request_matches?(request)
          if !r.equal?(route) && !route.param_keys.empty?
            vals = route.param_keys.map { |k| rp[k].to_s }
            r.param_keys.each_with_index { |k, i| rp[k] = vals[i].to_s }
          end
          return r
        end
        r = r.alt
      end
      nil
    end

    # `api_version 2 do resources :posts end`: the routes inside go to
    # V2::PostsController (module: to choose another) when the request asks
    # for version 2 (X-API-Version: 2, header: to name another; Accept:
    # application/vnd.app.v2+json or application/json; version=2;
    # ?api_version=2); `default: true` takes requests that ask for none.
    # Declare the newer versions first: a route whose version does not
    # match falls through to the next one with the same path.
    def api_version(version, default: false, header: "X-API-Version", param: "api_version", path: nil, as: nil, **opts, &block)
      v = version.to_s
      mod = opts[:module].nil? ? "v" + v.tr(".", "_") : opts[:module].to_s
      @constraint_scope.push(ApiVersionConstraint.new(v, default ? true : false, header.to_s, param.to_s))
      @module_scope.push(mod) unless mod.empty?
      @path_scope.push(path.nil? ? "" : normalize(path.to_s))
      @as_scope.push(as.to_s) unless as.nil?
      instance_eval(&block)
      @as_scope.pop unless as.nil?
      @path_scope.pop
      @module_scope.pop unless mod.empty?
      @constraint_scope.pop
    end

    #: (String) -> bool
    def path_exists?(path)
      %w[GET POST PUT PATCH DELETE].any? { |v| !recognize(v, path, Params.table).nil? }
    end

    # ---- internals ---------------------------------------------------------

    private

    # A route given as `"/x" => "a#b"`: the pair is its path and target.
    def map_pair(verb, path, to, as, cons, pair)
      action = ""
      if path.nil?
        raise ArgumentError, "route #{verb}: give a path (\"/x\", to: \"a#b\" or \"/x\" => \"a#b\")" unless pair.size == 1
        pair.each do |k, v|
          path = k.to_s
          to = v
        end
      else
        # `delete :preview, action: :stop_preview` (inside a resource: its controller's action)
        pair.each { |k, v| action = v.to_s if k.to_s == "action" }
      end
      map(verb, path, to, as, cons, action)
    end

    def map(verb, path, to, as, cons = nil, action = "")
      top = @resource_stack.last
      p = path.to_s
      if to.is_a?(RouteRedirect)
        r = add(verb, scoped_path(normalize(p)), "rusp/redirect#show", as.nil? ? nil : as.to_s, cons)
        r.redirect_to = to.target
        r.redirect_status = to.status
        return r
      end
      target = to
      if target.nil? && top.nil?
        # `get "users/show"` (as a controller generator writes it): users#show, named users_show
        segs = p.delete_prefix("/").split("/")
        if segs.size < 2 || segs.any? { |x| x.start_with?(":") || x.start_with?("*") || x.include?(".") }
          raise ArgumentError, "route #{verb} #{p} needs to: \"controller#action\""
        end
        target = segs[0, segs.size - 1].join("/") + "#" + segs.last.to_s
        target = @module_scope.join("/") + "/" + target unless @module_scope.empty?
        as = segs.join("_") if as.nil? && !Rusp::NAMED_ROUTES.key?(segs.join("_"))
      elsif target.nil?
        # `get :preview` inside member/collection -> posts#preview, named as
        # the old stack names it: crop_photo (member, or any route of a
        # singular resource: status_workspace), search_photos (collection),
        # photo_preview (nested in a resource's block)
        word = p.delete_prefix("/")
        target = top[2] + "#" + (action.empty? ? word : action)
        nm = as.nil? ? word : as.to_s
        if nm.match?(/\A[a-z_][a-z0-9_]*\z/)
          mode = @member_mode.empty? ? "" : @member_mode.last.to_s
          as = if mode == "member" || top[4].to_s.empty? then "@" + nm
               elsif mode == "collection" then "@@" + nm
               else nm
               end
        end
      elsif !@module_scope.empty? && !target.include?("/")
        target = @module_scope.join("/") + "/" + target
      end
      if as.nil? && top.nil? && target.is_a?(String)
        # a static path names its route (post "users/verify",
        # to: "users#verify" in namespace :api is api_users_verify), when the name is free
        segs = p.delete_prefix("/").split("/")
        cand = segs.join("_")
        full = (@as_scope.reject(&:empty?) + [cand]).join("_")
        if !segs.empty? && segs.all? { |x| x.match?(/\A[a-z_][a-z0-9_]*\z/) } && !NAMED_ROUTES.key?(full)
          as = cand
        end
      end
      add(verb, scoped_path(normalize(p)), target.to_s, as.nil? ? nil : as.to_s, cons)
    end

    # "@crop" -> crop_photo (a route on a resource's record, or any of a
    # singular resource's), "@@search" -> search_photos (on its collection):
    # the action first, then the scopes' and the resources' names.
    #: (String) -> String
    def action_first_name(marked)
      coll = marked.start_with?("@@")
      parts = @as_scope.reject(&:empty?) + @resource_stack.map { |t| t[1].to_s }
      parts[parts.size - 1] = @resource_stack.last[0].to_s if coll && !@resource_stack.empty?
      ([marked.delete_prefix("@").delete_prefix("@")] + parts).join("_")
    end

    # The path of a shallow member route: the scopes outside every
    # resource (namespace, scope) + this resource's segment.
    def shallow_path(seg)
      depth = @path_scope.size - @resource_stack.size
      (depth > 0 ? @path_scope[0, depth].to_a.join : "") + seg
    end

    def add(verb, pattern, target, name, cons = nil, shallow_member = false)
      hash = target.index("#")
      raise ArgumentError, "bad route target #{target.inspect}, expected \"controller#action\"" if hash.nil?
      full = name.to_s.start_with?("@")
      name = action_first_name(name.to_s) if full
      route = Route.new(verb, pattern, target[0, hash], target[(hash + 1)..].to_s, name.to_s)
      apply_constraints(route, cons)
      hi = @health_idx
      if hi >= 0 && verb == "GET" && !route.req_constrained && pattern == @routes[hi].pattern
        @routes[hi] = route # (the app's own route to the health check's path: in the implicit one's place)
        @health_idx = -1
      else
        hi = -1
        @routes << route
      end
      if @c_trie > 0 # (a route added after the first match: the copy is rebuilt)
        RouteNative.rusp_rt_free(@c_trie)
        @c_trie = 0
      end
      nm = name.to_s
      if full
        nm = name.to_s # (named in full already: action_first_name)
      elsif !nm.empty?
        prefix = @as_scope.reject(&:empty?)
        # the short (Rusp 0.1) names, first come: "comments" for nested
        # comments, "admin_new_user" in a namespace
        short = prefix.empty? ? nm : prefix.join("_") + "_" + nm
        NAMED_ROUTES[short] = pattern unless NAMED_ROUTES.key?(short)
        # Route names: nested resources carry their parents (post_comments,
        # new_post_comment); shallow member routes do not (comment).
        if !shallow_member && !@resource_stack.empty? && nm != "root"
          parents = @resource_stack.map { |t| t[1] }.join("_")
          nm = if nm.start_with?("new_")
                 "new_" + parents + "_" + nm.delete_prefix("new_")
               elsif nm.start_with?("edit_")
                 "edit_" + parents + "_" + nm.delete_prefix("edit_")
               else
                 parents + "_" + nm
               end
        end
        unless prefix.empty?
          pre = prefix.join("_")
          nm = if nm.start_with?("new_")
                 "new_" + pre + "_" + nm.delete_prefix("new_")
               elsif nm.start_with?("edit_")
                 "edit_" + pre + "_" + nm.delete_prefix("edit_")
               else
                 pre + "_" + nm # api_notes_path
               end
        end
      end
      NAMED_ROUTES[nm] = pattern if !nm.empty? && !NAMED_ROUTES.key?(nm)
      if pattern.include?(":") || pattern.include?("*")
        node = @root
        segs = pattern.split("/")
        i = 1
        while i < segs.length
          s = segs[i]
          if s.start_with?(":")
            pc = node.param_child
            if pc.nil?
              pc = RouteNode.new
              node.param_child = pc
            end
            node = pc
          elsif s.start_with?("*")
            node.glob_name = "*"
            node.glob_routes[verb] = route unless node.glob_routes.key?(verb) # (the first declared wins)
            return route
          else
            node = node.child!(s)
          end
          i += 1
        end
        prev = node.routes[verb]
        if prev && (prev.constrained || prev.req_constrained || route.req_constrained)
          prev = prev.alt while prev.alt # first declared wins; this one is tried when the others' constraints fail
          prev.alt = route
        elsif prev.nil?
          node.routes[verb] = route
        end # (the same verb and pattern again: the first declared wins)
      else
        idx = hi >= 0 ? hi : @routes.size - 1
        pi = @static[verb + " " + pattern]
        if pi && pi != idx && (route.req_constrained || @routes[pi].req_constrained)
          # the same path under another request constraint: an alternative
          prev = @routes[pi]
          prev = prev.alt while prev.alt
          prev.alt = route
          return route
        end
        # The same verb and path drawn again (an app's own `get "/dashboard"`
        # and a tool mounted there after it, `mount Rusp::Dashboard =>
        # "/dashboard"`): the first declared wins, so the order
        # of config/routes.rb decides.
        return route if pi
        @static[verb + " " + pattern] = idx
        @static_get[pattern] = idx if verb == "GET"
        @static["HEAD " + pattern] = idx if verb == "GET" && !@static.key?("HEAD " + pattern)
      end
      route
    end

    # Matches path[pos, len - pos] (segments separated by "/") below
    # `node`, depth first: static children, then a :param, then a *glob.
    # Captured values are pushed while unwinding (so in reverse order).
    #: (Rusp::RouteNode, String, Integer, Integer, String, Array[String]) -> Rusp::Route?
    def walk(node, path, pos, len, verb, vals)
      if pos >= len # no segment left
        r = node.routes[verb]
        r = node.routes["GET"] if r.nil? && verb == "HEAD"
        r = r.alt while r && r.constrained && !r.constraints_match?(path, len)
        return r
      end
      e = path.byteindex("/", pos)
      e = len if e.nil? || e > len
      seglen = e - pos
      ch = node.child_at(path, pos, seglen)
      if ch
        r = walk(ch, path, e + 1, len, verb, vals)
        return r if r
      end
      pc = node.param_child
      if pc && seglen > 0
        r = walk(pc, path, e + 1, len, verb, vals)
        if r
          seg = path.byteslice(pos, seglen).to_s
          # (A segment with nothing escaped is used as it is: unescape copies.)
          vals << (seg.include?("%") || seg.include?("+") ? Router.segment_value(seg) : seg.force_encoding(Encoding::UTF_8))
          return r
        end
      end
      unless node.glob_name.empty?
        r = node.glob_routes[verb]
        r = node.glob_routes["GET"] if r.nil? && verb == "HEAD"
        if r
          vals << path.byteslice(pos, len - pos).to_s
          return r
        end
      end
      nil
    end

    # A percent-encoded path segment as a param value. As for query
    # strings (Params.parse_query): bytes that do not decode to UTF-8 are
    # a 400, not a String that raises in the action (a 500), and NUL+"null"
    # stays text -- `find_by(token: params[:token])` on /reset/%00null read
    # params[:token] as nil and matched the rows whose token IS NULL.
    #: (String) -> String
    def self.segment_value(seg)
      v = Params.unescape(seg)
      raise BadRequest, "invalid UTF-8 in the path" unless v.valid_encoding?
      v == Params::NULL ? Params::NULL_TEXT : v
    end

    def normalize(path)
      p = path.to_s
      p = "/" + p unless p.start_with?("/")
      p = p[0, p.length - 1] if p.length > 1 && p.end_with?("/")
      p
    end

    # The scope's path + p. An entry starting with "\0" replaces what comes
    # before it (shallow and member routes carry their full path).
    def scoped_path(p)
      return p if @path_scope.empty?
      start = 0
      @path_scope.each_with_index { |e, i| start = i if e.start_with?("\0") }
      full = @path_scope[start, @path_scope.size - start].to_a.join.delete_prefix("\0") + (p == "/" ? "" : p)
      full.empty? ? "/" : full
    end

    def controller_for(plural)
      @module_scope.empty? ? plural : @module_scope.join("/") + "/" + plural
    end

    # Route + the `constraints:` given here and by enclosing blocks.
    # Segment patterns (`id: /\d+/`) and request constraints (subdomain:,
    # host:, domain:, a lambda, a Rusp::RouteConstraint).
    def apply_constraints(route, cons)
      all = @constraint_scope.dup
      all << cons unless cons.nil?
      return if all.empty?
      keys = route.param_keys
      all.each do |c|
        if c.is_a?(Hash)
          c.each do |k, re|
            ks = k.to_s
            if ks == "subdomain" || ks == "host" || ks == "domain"
              route.req_constraints << (re.is_a?(Regexp) ? HostConstraint.new(ks, "", re) : HostConstraint.new(ks, re.to_s, nil))
              route.req_constrained = true
              next
            end
            next unless keys.include?(ks) && re.is_a?(Regexp)
            route.constraint_keys << ks
            route.constraint_res << re
            route.constrained = true
          end
        elsif c.is_a?(Proc)
          route.req_constraints << LambdaConstraint.new(c)
          route.req_constrained = true
        elsif c.is_a?(RouteConstraint)
          route.req_constraints << c
          route.req_constrained = true
        end
      end
    end

    def pick(all, only, except)
      only = [only] if !only.nil? && !only.is_a?(Array)
      except = [except] if !except.nil? && !except.is_a?(Array)
      if only
        o = only.map(&:to_s)
        all.select { |a| o.include?(a.to_s) }
      elsif except
        x = except.map(&:to_s)
        all.reject { |a| x.include?(a.to_s) }
      else
        all
      end
    end
  end

  # Just enough inflection for resource names.
  module Inflect
    # Irregular nouns (and the -f/-fe words), both ways.
    IRREGULAR = { "person" => "people", "man" => "men", "woman" => "women", "child" => "children", "mouse" => "mice",
                  "ox" => "oxen", "shelf" => "shelves", "leaf" => "leaves", "half" => "halves", "wolf" => "wolves",
                  "knife" => "knives", "life" => "lives", "wife" => "wives", "thief" => "thieves", "status" => "statuses",
                  "bus" => "buses", "alias" => "aliases", "quiz" => "quizzes", "index" => "indices", "matrix" => "matrices",
                  "vertex" => "vertices", "datum" => "data", "medium" => "media", "analysis" => "analyses", "crisis" => "crises" }

    def self.singularize(w)
      irr = Inflect.singular_irregular(w)
      return irr unless irr.nil?
      if w.end_with?("ies") then w[0, w.length - 3] + "y"
      elsif w.end_with?("sses") || w.end_with?("xes") || w.end_with?("ches") || w.end_with?("shes") then w[0, w.length - 2]
      elsif w.end_with?("s") && !w.end_with?("ss") then w[0, w.length - 1]
      else w
      end
    end

    def self.singular_irregular(w)
      i = w.rindex("_")
      head = i ? w[0, i + 1].to_s : ""
      last = i ? w[(i + 1)..].to_s : w
      IRREGULAR.each { |s, p| return head + s if last == p }
      nil
    end

    def self.pluralize(w)
      i = w.rindex("_")
      last = i ? w[(i + 1)..].to_s : w
      head = i ? w[0, i + 1].to_s : ""
      IRREGULAR.each { |s, p| return head + p if last == s }
      IRREGULAR.each { |s, p| return w if last == p }
      if w.end_with?("y") && !"aeiou".include?(w[w.length - 2].to_s) then w[0, w.length - 1] + "ies"
      elsif w.end_with?("ss") then w + "es" # (progress -> progresses, address -> addresses)
      elsif w.end_with?("s") then w # already plural ("stats", "news")
      elsif w.end_with?("x") || w.end_with?("ch") || w.end_with?("sh") then w + "es"
      else w + "s"
      end
    end

    # "api/users" -> "Api::Users"
    def self.camelize(path)
      path.split("/").map { |part| part.split("_").map(&:capitalize).join }.join("::")
    end
  end
end
