module Facet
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
    attr_accessor :action_id #: Integer
    attr_accessor :action_missing #: bool
    attr_reader :param_keys #: Array[String]
    attr_accessor :csrf #: bool
    attr_accessor :rate_limits
    attr_accessor :rescues
    attr_reader :rescue_ids #: Array[Integer]

    #: (String, String, String, String, String) -> void
    def initialize(verb, pattern, controller_path, action, name)
      @verb = verb
      @pattern = pattern
      @controller_path = controller_path
      @action = action
      @action_id = -1
      @action_missing = false
      # CSRF protection is on unless the controller chain says
      # skip_forgery_protection (as ActionController::Base, Laravel's web
      # group and Phoenix's browser pipeline); App#boot! settles it.
      @csrf = true
      @rate_limits = []
      # Names of the dynamic segments, in order: "/posts/:post_id/c/*rest"
      # -> ["post_id", "rest"]. Kept per route, since routes that share a
      # trie node may name the same segment differently.
      keys = [""]
      keys.pop
      pattern.split("/").each do |seg|
        keys << seg[1..].to_s if seg.start_with?(":") || seg.start_with?("*")
      end
      @param_keys = keys
      @name = name
      @controller_class = nil
      # Callback numbers (Controller.facet_callback_id), resolved at boot.
      @before = [0]
      @before.pop
      @after = [0]
      @after.pop
      @rescues = []
      @rescue_ids = [0]
      @rescue_ids.pop
    end

    def to_s
      "#{@verb.ljust(7)} #{@pattern.ljust(32)} #{@controller_path}##{@action}"
    end
  end

  # Segment trie for patterns with dynamic segments (`/users/:id`,
  # `/files/*path`). Static patterns never reach it: they are answered
  # from one Hash lookup keyed by "VERB path".
  class RouteNode
    # Static child segments, as two parallel arrays: matched against the
    # request path in place (no String per segment), scanned in order.
    attr_reader :child_names #: Array[String]
    attr_reader :child_nodes
    attr_accessor :param_child #: Facet::RouteNode?
    attr_accessor :glob_name #: String
    attr_accessor :glob_routes #: Hash[String, Facet::Route]
    attr_accessor :routes #: Hash[String, Facet::Route]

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
    #: (String) -> Facet::RouteNode
    def child!(seg)
      i = @child_names.index(seg)
      return @child_nodes[i.to_i] if i
      n = RouteNode.new
      @child_names << seg
      @child_nodes << n
      n
    end

    # The static child whose name is path[pos, len], or nil.
    #: (String, Integer, Integer) -> Facet::RouteNode?
    def child_at(path, pos, len)
      names = @child_names
      i = 0
      n = names.size
      while i < n
        nm = names[i]
        return @child_nodes[i] if nm.bytesize == len && Native.facet_bytes_eq(path, pos, nm, len) == 1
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

    def initialize
      @routes = []
      # "VERB path" / path -> index into @routes: a typed String => Integer
      # table, so a lookup never boxes the key or the value.
      @static = Router.index_table
      @cable_paths = Router.index_table
      @spa = ""
      @static_get = Router.index_table
      @root = RouteNode.new
      @path_scope = []
      @module_scope = []
      @resource_stack = []
      @member_mode = []
    end

    # ---- the DSL ----------------------------------------------------------

    def draw(&block)
      instance_eval(&block)
      add_health_route
      self
    end

    # GET /up -> 200 "OK" unless the app routes that path itself or turned
    # it off (Facet.health_check, in facet/logging).
    def add_health_route
      hp = HEALTH[0].to_s
      return if hp.empty? || @static_get.key?(hp)
      add("GET", hp, "facet/health#show", nil)
    end

    # Inside Facet.routes: health_check "/healthz" (or false).
    def health_check(path, body: "OK")
      Facet.health_check(path, body: body)
    end

    # WebSocket endpoint speaking the Action Cable protocol.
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

    # Unknown GET paths serve the single-page app's entry file (client-side
    # routing), as a decoupled React/Vue/Svelte build expects.
    def spa_fallback(file = "index.html")
      @spa = "/" + file.to_s.delete_prefix("/")
    end

    def spa
      @spa
    end

    def root(to)
      add("GET", "/", to, "root")
    end

    def get(path, to: nil, as: nil);    map("GET", path, to, as); end
    def post(path, to: nil, as: nil);   map("POST", path, to, as); end
    def put(path, to: nil, as: nil);    map("PUT", path, to, as); end
    def patch(path, to: nil, as: nil);  map("PATCH", path, to, as); end
    def delete(path, to: nil, as: nil); map("DELETE", path, to, as); end

    # `match "/x", to: "a#b", via: [:get, :post]`
    def match(path, to: nil, via: [:get], as: nil)
      via.each { |v| map(v.to_s.upcase, path, to, as) }
    end

    def namespace(name, &block)
      @path_scope.push("/" + name.to_s)
      @module_scope.push(name.to_s)
      instance_eval(&block)
      @module_scope.pop
      @path_scope.pop
    end

    def scope(path, &block)
      @path_scope.push(normalize(path))
      instance_eval(&block)
      @path_scope.pop
    end

    # `resources :posts, only: [:index, :show] do ... end`
    def resources(name, only: nil, except: nil, &block)
      plural = name.to_s
      singular = Inflect.singularize(plural)
      ctrl = controller_for(plural)
      base = scoped_path("/" + plural)
      acts = pick(RESOURCE_ACTIONS, only, except)
      acts.each do |a|
        case a
        when :index   then add("GET",    base,                  ctrl + "#index",   plural)
        when :create  then add("POST",   base,                  ctrl + "#create",  nil)
        when :new     then add("GET",    base + "/new",         ctrl + "#new",     "new_" + singular)
        when :show    then add("GET",    base + "/:id",         ctrl + "#show",    singular)
        when :edit    then add("GET",    base + "/:id/edit",    ctrl + "#edit",    "edit_" + singular)
        when :update
          add("PATCH", base + "/:id", ctrl + "#update", nil)
          add("PUT",   base + "/:id", ctrl + "#update", nil)
        when :destroy then add("DELETE", base + "/:id",         ctrl + "#destroy", nil)
        end
      end
      if block
        @resource_stack.push([plural, singular, ctrl])
        @path_scope.push("/" + plural + "/:" + singular + "_id")
        instance_eval(&block)
        @path_scope.pop
        @resource_stack.pop
      end
    end

    # Singular resource: `resource :profile` (no :id, no index).
    def resource(name, only: nil, except: nil)
      singular = name.to_s
      ctrl = controller_for(Inflect.pluralize(singular))
      base = scoped_path("/" + singular)
      pick(SINGULAR_ACTIONS, only, except).each do |a|
        case a
        when :show    then add("GET",    base,           ctrl + "#show",    singular)
        when :create  then add("POST",   base,           ctrl + "#create",  nil)
        when :new     then add("GET",    base + "/new",  ctrl + "#new",     "new_" + singular)
        when :edit    then add("GET",    base + "/edit", ctrl + "#edit",    "edit_" + singular)
        when :update
          add("PATCH", base, ctrl + "#update", nil)
          add("PUT",   base, ctrl + "#update", nil)
        when :destroy then add("DELETE", base,           ctrl + "#destroy", nil)
        end
      end
    end

    # Inside `resources ... do`: routes on one record (`/posts/:id/publish`).
    def member(&block)
      @member_mode.push(true)
      @path_scope.pop
      top = @resource_stack.last
      @path_scope.push("/" + top[0] + "/:id")
      instance_eval(&block)
      @path_scope.pop
      @path_scope.push("/" + top[0] + "/:" + top[1] + "_id")
      @member_mode.pop
    end

    # Inside `resources ... do`: routes on the collection (`/posts/search`).
    def collection(&block)
      @member_mode.push(true)
      @path_scope.pop
      top = @resource_stack.last
      @path_scope.push("/" + top[0])
      instance_eval(&block)
      @path_scope.pop
      @path_scope.push("/" + top[0] + "/:" + top[1] + "_id")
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

    #: (String, String, Hash[String, String]) -> Facet::Route?
    def recognize(verb, path, params)
      static_route(verb, path) || dynamic_route(verb, path, params)
    end

    # Patterns without dynamic segments: one Hash lookup, no allocation
    # for GET (the common case).
    #: (String, String) -> Facet::Route?
    def static_route(verb, path)
      i = verb == "GET" ? @static_get[path] : @static[verb + " " + path]
      if i.nil? && path.length > 1 && path.end_with?("/")
        p = path[0, path.length - 1]
        i = verb == "GET" ? @static_get[p] : @static[verb + " " + p]
      end
      i.nil? ? nil : @routes[i]
    end

    #: (String, String, Hash[String, String]) -> Facet::Route?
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

    #: (String) -> bool
    def path_exists?(path)
      %w[GET POST PUT PATCH DELETE].any? { |v| !recognize(v, path, Params.table).nil? }
    end

    # ---- internals ---------------------------------------------------------

    private

    def map(verb, path, to, as)
      top = @resource_stack.last
      p = path.to_s
      target = to
      if target.nil?
        # `get :preview` inside member/collection -> posts#preview
        raise ArgumentError, "route #{verb} #{p} needs to: \"controller#action\"" if top.nil?
        target = top[2] + "#" + p.delete_prefix("/")
      elsif !@module_scope.empty? && !target.include?("/")
        target = @module_scope.join("/") + "/" + target
      end
      add(verb, scoped_path(normalize(p)), target, as.nil? ? nil : as.to_s)
    end

    def add(verb, pattern, target, name)
      hash = target.index("#")
      raise ArgumentError, "bad route target #{target.inspect}, expected \"controller#action\"" if hash.nil?
      route = Route.new(verb, pattern, target[0, hash], target[(hash + 1)..].to_s, name.to_s)
      @routes << route
      nm = name.to_s
      nm = @module_scope.join("_") + "_" + nm if !nm.empty? && !@module_scope.empty? # api_notes_path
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
            node.glob_routes[verb] = route
            return route
          else
            node = node.child!(s)
          end
          i += 1
        end
        node.routes[verb] = route
      else
        idx = @routes.size - 1
        @static[verb + " " + pattern] = idx
        @static_get[pattern] = idx if verb == "GET"
        @static["HEAD " + pattern] = idx if verb == "GET" && !@static.key?("HEAD " + pattern)
      end
      route
    end

    # Matches path[pos, len - pos] (segments separated by "/") below
    # `node`, depth first: static children, then a :param, then a *glob.
    # Captured values are pushed while unwinding (so in reverse order).
    #: (Facet::RouteNode, String, Integer, Integer, String, Array[String]) -> Facet::Route?
    def walk(node, path, pos, len, verb, vals)
      if pos >= len # no segment left
        r = node.routes[verb]
        r = node.routes["GET"] if r.nil? && verb == "HEAD"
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
          vals << Params.unescape(path.byteslice(pos, seglen).to_s)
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

    def normalize(path)
      p = path.to_s
      p = "/" + p unless p.start_with?("/")
      p = p[0, p.length - 1] if p.length > 1 && p.end_with?("/")
      p
    end

    def scoped_path(p)
      return p if @path_scope.empty?
      full = @path_scope.join + (p == "/" ? "" : p)
      full.empty? ? "/" : full
    end

    def controller_for(plural)
      @module_scope.empty? ? plural : @module_scope.join("/") + "/" + plural
    end

    def pick(all, only, except)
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
    # Rails' irregular nouns (and the -f/-fe words), both ways.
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
