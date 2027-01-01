module Rusp
  class BootError < Error; end

  # A framework endpoint that answers some paths before routing (Active
  # Storage's blob URLs, for one). rusp/storage installs a subclass; the
  # base answers nothing, so apps without storage pay one nil check.
  class RequestHook
    # The path prefix this hook owns.
    #: () -> String
    def prefix
      "/"
    end

    #: (Rusp::Request) -> Rusp::Response?
    def call(request)
      nil
    end
  end

  # A write met SQLite's lock with nothing written yet and the event loop
  # can retry the request (Rusp::DB.parkable?): not a StandardError, so
  # no rescue in the app's own code catches it on the way out.
  class WriteBusy < Exception; end

  # The application: routes in, Responses out. `call` never raises -- any
  # error becomes an HTTP error response, so one bad request can never take
  # down the connection loop it runs on.
  class App
    attr_reader :router
    attr_accessor :log_requests, :show_exceptions
    attr_reader :cable_enabled #: bool
    attr_accessor :cors, :json_errors
    attr_accessor :hook #: Rusp::RequestHook?
    attr_accessor :allowed_hosts #: Array[String]?
    attr_accessor :maintenance #: Rusp::MaintenanceState?
    attr_reader :middleware # Rusp::Middleware objects (a boxed array: Rusp.use adds to it from outside the class)

    # What dispatch answers for a request whose write was parked: no
    # response is written; the loop keeps the request and runs it again.
    PARKED = Response.new

    def initialize
      @router = Router.new
      @booted = false
      @log_requests = false
      @show_exceptions = false
      @cable_enabled = false
      @cors = nil
      @json_errors = false
      @hook = nil
      @allowed_hosts = nil
      @maintenance = nil
      @middleware = [Middleware.new]
      @middleware.pop
      @basic_auth = nil
      @csrf_strategies = Params.table
    end

    # The CSRF strategy of a controller ("token", "header_only",
    # "header_or_legacy_token"), resolved at boot; RUSP_CSRF_STRATEGY
    # sets the default.
    #: (String) -> String
    def csrf_strategy(controller_path)
      st = @csrf_strategies[controller_path]
      return st if st
      d = ENV["RUSP_CSRF_STRATEGY"]
      d.nil? || d.empty? ? "token" : d
    end

    # Host authorization: with RUSP_HOSTS (or
    # Rusp.allow_hosts) set, a request whose Host is not listed gets 403,
    # which defeats DNS rebinding. "example.com" matches itself,
    # ".example.com" also its subdomains, "*" anything.
    #: (Array[String]) -> void
    def allow_hosts(list)
      ah = @allowed_hosts
      if ah.nil?
        ah = [""]
        ah.pop
        @allowed_hosts = ah
      end
      list.each { |h| ah << h.strip.downcase unless h.strip.empty? }
    end

    #: (String, Array[String]) -> bool
    def self.host_allowed?(host, list)
      return false if host.empty?
      list.each do |a|
        return true if a == "*" || a == host
        return true if a.start_with?(".") && (host == a[1..] || host.end_with?(a))
      end
      false
    end

    # Routes behind http_basic_authenticate_with, resolved at boot:
    # "controller_path#action" -> the rule. nil when no controller uses it,
    # so the common case costs one nil check.
    def basic_auth_rule(route)
      t = @basic_auth
      return nil if t.nil?
      t[route.controller_path + "#" + route.action]
    end

    #: (String) -> bool
    def cable_path?(path)
      @router.cable_path?(path)
    end

    #: () -> Array[String]
    def cable_paths
      @router.cable_paths
    end

    # Resolves every route's controller class and callback chain once, and
    # fails fast (before serving anything) on a typo in the route table.
    def boot!
      return if @booted
      # The WebSocket connection class and channels come from
      # Rusp.cable_connection / Rusp.channels (see rusp/cable).
      @cable_enabled = @router.cable_any?
      @router.routes.each do |route|
        cname = Inflect.camelize(route.controller_path) + "Controller"
        klass = CONTROLLERS[cname]
        if klass.nil?
          # As Rails does: the app boots, and the route answers 404 (a
          # routing error) when it is requested.
          Rusp.logger.warn("route `#{route}` points at #{cname}, which is not defined: it answers 404")
          route.missing_controller = cname
          route.action_missing = true
          next
        end
        route.controller_class = klass
        # Only public methods are actions: a private callback
        # can never be reached from a URL. (rusp_action_id is generated.)
        aid = klass.rusp_action_id(route.action)
        route.action_id = aid
        route.action_missing = aid < 0
        chain = []
        c = klass
        while c
          chain << c.name.to_s
          c = c.superclass
        end
        action = route.action
        chain.each do |n|
          v = CSRF_PROTECTED[n]
          unless v.nil?
            route.csrf = v
            break
          end
        end
        chain.each do |n|
          st = CSRF_STRATEGY[n]
          unless st.nil?
            @csrf_strategies[route.controller_path] = st.to_s
            break
          end
        end
        skipped = []
        CALLBACKS.each do |cb|
          next unless chain.include?(cb.owner) && cb.kind == "skip" && cb.applies_to?(action)
          skipped << cb.name
        end
        # The chain in order: prepended callbacks (the last prepended
        # first), then the rest as declared (a parent's body runs first).
        ordered = []
        CALLBACKS.reverse_each { |cb| ordered << cb if cb.prepend }
        CALLBACKS.each { |cb| ordered << cb unless cb.prepend }
        ordered.each do |cb|
          next unless chain.include?(cb.owner) && cb.applies_to?(action)
          next if skipped.include?(cb.name)
          kind = cb.kind
          if kind == "around"
            id = klass.rusp_around_id(cb.name)
            raise BootError, "#{cname}: around_action :#{cb.name} names no method of the controller" if id < 0
            route.around << id
            route.chain_kinds << 2
            route.chain_ids << id
            next
          end
          next unless kind == "before" || kind == "after"
          id = klass.rusp_callback_id(cb.name)
          raise BootError, "#{cname}: #{kind}_action :#{cb.name} names no method of the controller" if id < 0
          if kind == "before"
            route.before << id
            route.chain_kinds << 0
          else
            route.after << id
            route.chain_kinds << 1
          end
          route.chain_ids << id
        end
        RATE_LIMITS.each { |rl| route.rate_limits << rl if chain.include?(rl.owner) && rl.applies_to?(action) }
        BASIC_AUTH_RULES.reverse_each do |ba|
          next unless chain.include?(ba.owner) && ba.applies_to?(action)
          t = @basic_auth
          if t.nil?
            t = {}
            @basic_auth = t
          end
          key = route.controller_path + "#" + action
          t[key] = ba unless t.key?(key)
        end
        # Later declarations win; a subclass body runs after its
        # parent's, so its handlers come first.
        RESCUE_RULES.reverse_each do |r|
          next unless chain.include?(r.owner)
          id = klass.rusp_rescue_id(r.handler)
          raise BootError, "#{cname}: rescue_from #{r.klass} names no handler method #{r.handler}" if id < 0
          route.rescues << r
          route.rescue_ids << id
        end
      end
      hosts = ENV["RUSP_HOSTS"]
      allow_hosts(hosts.split(",")) if hosts && !hosts.strip.empty?
      @maintenance = Maintenance.read
      @booted = true
    end

    # Once a second, from each event loop's housekeeping tick: picks up
    # `bin/<app> down` / `up` (rusp/support/maintenance) without a file
    # check per request.
    #: (Integer) -> void
    def tick(sec)
      @maintenance = Maintenance.read
    end

    #: (Rusp::Request) -> Rusp::Response
    def call(request)
      return call_unwatched(request) unless $rusp_request_watched
      t0 = $rusp_http_events ? Time.now.to_f : 0.0
      RequestLog.start(request) if $rusp_rl_on
      response = call_unwatched(request)
      unless $rusp_rl.nil?
        if response.equal?(PARKED)
          $rusp_rl = nil # (run again later, and logged then)
        else
          RequestLog.finish(request, response, "") # (requests not logged in text: the events)
        end
      end
      events_request(request, response, t0) if $rusp_http_events
      response
    end

    # A request has been answered: rusp/events redefines this (http.request
    # events); a no-op here. A redefinition, not an alias chain (see
    # DB.sql_ran).
    #: (Rusp::Request, Rusp::Response, Float) -> void
    def events_request(request, response, t0)
      nil
    end

    def call_unwatched(request)
      t0 = @log_requests ? Native.rusp_now_ms : 0
      Telemetry.request_start(request) if $rusp_telemetry # telemetry hook
      ah = @allowed_hosts
      if ah && !App.host_allowed?(request.host_name, ah)
        return error_response(403, "Blocked host: #{request.host_name}", request)
      end
      mt = @maintenance
      if mt
        mr = Maintenance.response(request, mt)
        return mr if mr
      end
      cors = @cors
      mws = @middleware
      response = if mws.empty?
                   cors.nil? ? dispatch(request) : dispatch_cors(request, cors)
                 else
                   dispatch_middleware(request, mws, cors)
                 end
      request.cleanup_uploads
      return response if response.equal?(PARKED) # (run again later: not logged yet)
      if @log_requests
        rid = Logging.request_id(request)
        response.headers["X-Request-Id"] = rid
        if $rusp_rlog && !$rusp_rl.nil?
          RequestLog.finish(request, response, rid)
        else
          Logging.request(request, response, Native.rusp_now_ms - t0, rid)
        end
      end
      Telemetry.request_stop(request, response) if $rusp_telemetry # telemetry hook
      response
    end

    # CORS (Fetch standard): answers preflights and decorates responses for
    # allowed origins. Requests without an Origin header pass straight on.
    #
    # Every value stored in the response's headers is a String: the
    # headers table is a typed String => String Hash, and a local that
    # also held other values would be a converted copy of it (Spinel), so
    # the headers set through it would be lost.
    def dispatch_cors(request, cors)
      origin = request["origin"]
      return dispatch(request) if origin.nil? || !cors.allows?(origin)
      # (Interpolation: each value is a String whatever inference says.)
      # (Never "*" with credentials, and never a reflected Origin for "*":
      # Rusp.cors refuses that pair, and this keeps it so if set directly.)
      allow = cors.origins.include?("*") ? "*" : "#{origin}"
      return dispatch(request) if allow == "*" && cors.credentials
      if request.request_method == "OPTIONS" && request["access-control-request-method"]
        r = Response.new
        r.status = 204
        r.content_type = ""
        h = r.headers
        h["Access-Control-Allow-Origin"] = allow
        h["Access-Control-Allow-Methods"] = "#{cors.allowed_methods}"
        h["Access-Control-Allow-Headers"] = "#{cors.headers}"
        h["Access-Control-Max-Age"] = "#{cors.max_age}"
        h["Access-Control-Allow-Credentials"] = "true" if cors.credentials
        h["Vary"] = "Origin"
        return r
      end
      r = dispatch(request)
      h = r.headers
      h["Access-Control-Allow-Origin"] = allow
      h["Access-Control-Allow-Credentials"] = "true" if cors.credentials
      h["Access-Control-Expose-Headers"] = "#{cors.expose}" unless cors.expose.empty?
      h["Vary"] = "Origin"
      r
    end

    # Rusp.use: before hooks in order (one may answer), then the after
    # hooks of those that ran, in reverse (rusp/controller/middleware).
    #: (Rusp::Request, Array[Rusp::Middleware], untyped) -> Rusp::Response
    def dispatch_middleware(request, mws, cors)
      ran = 0
      response = nil
      begin
        mws.each do |m|
          ran += 1
          r = m.before(request)
          unless r.nil?
            response = r
            break
          end
        end
        response = cors.nil? ? dispatch(request) : dispatch_cors(request, cors) if response.nil?
        i = ran - 1
        while i >= 0
          mws[i].after(request, response)
          i -= 1
        end
      rescue => e
        Rusp.log_error(e, "middleware: #{request.request_method} #{request.target}")
        msg = @show_exceptions ? "#{e.class}: #{e.message}" : "Internal Server Error"
        return error_response(500, msg, request)
      end
      response
    end

    # The routes as a table: Prefix (right-aligned), Verb, URI Pattern,
    # Controller#Action, under a header.
    def routes_table
      rows = [["Prefix", "Verb", "URI Pattern", "Controller#Action"]]
      @router.routes.each { |r| rows << r.table_row }
      w0 = 0
      w1 = 0
      w2 = 0
      rows.each do |r|
        w0 = r[0].length if r[0].length > w0
        w1 = r[1].length if r[1].length > w1
        w2 = r[2].length if r[2].length > w2
      end
      rows.map { |r| "#{r[0].rjust(w0)} #{r[1].ljust(w1)} #{r[2].ljust(w2)} #{r[3]}" }.join("\n")
    end

    private

    #: (Rusp::Request) -> Rusp::Response
    def dispatch(request)
      verb = request.request_method
      # HTML forms tunnel PATCH/PUT/DELETE through POST with `_method`.
      if verb == "POST" && !request.body.empty?
        kind = request.rusp_body_kind # (judged in C: no Content-Type String for a JSON body)
        override = nil
        if kind == 1
          override = Params.form_value(request.body, "_method")
        elsif kind == 3
          override = request.multipart.fields["_method"]
        end
        verb = override.upcase if override && %w[PATCH PUT DELETE].include?(override.upcase)
      end
      path = request.path
      hook = @hook
      if hook && path.start_with?(hook.prefix)
        hr = hook.call(request)
        return hr if hr
      end
      unless ASSETS.empty?
        asset = ASSETS[path]
        # /favicon.ico, which browsers ask for on a page that links no icon
        # (Rusp's own pages among them), is the app's public/icon.svg when
        # it has no favicon.ico of its own (rusp new writes the icon only).
        asset = ASSETS["/icon.svg"] if asset.nil? && path == "/favicon.ico"
        if asset && (verb == "GET" || verb == "HEAD")
          RequestLog.quiet unless $rusp_rl.nil?
          return asset_response(request, asset)
        end
      end
      route = @router.static_route(verb, path)
      route_params = Params::NONE
      if route.nil?
        # "/posts/1.json": route without the format suffix (an implicit
        # "(.:format)"), and remember the format for respond_to.
        fmt = Request.path_format(path)
        if fmt
          bare = path[0, path.rindex(".").to_i].to_s
          route = @router.static_route(verb, bare)
          route = @router.dynamic_match(verb, bare, request) if route.nil?
          request.format = fmt if route
        end
        # (the dynamic segments stay where they are in the path: the
        # request reads one when the action asks for it)
        route = @router.dynamic_match(verb, path, request) if route.nil?
        if route.nil?
          if verb == "GET" || verb == "HEAD"
            spa = @router.spa_file
            if !spa.empty? && !request.wants_json?
              idx = ASSETS[spa]
              return asset_response(request, idx) if idx
            end
            if RUSP_SPA && !@router.spa_prefixes.empty?
              sr = spa_response(request, path)
              return sr if sr
            end
          end
          return error_response(404, "Not Found", request)
        end
        # A Hash only where something renames or reads them all at once:
        # request constraints (the alternatives name the segments their
        # own way), or a match Router#walk answered.
        rp = route.req_constrained ? request.path_params : request.rusp_built_path_params
        route_params = rp unless rp.nil?
      end
      if route.req_constrained # subdomain:, host:, a lambda, api_version
        route = @router.request_route(route, request, path, route_params)
        return error_response(404, "Not Found", request) if route.nil?
      end
      if route.action_missing
        return error_response(404, "uninitialized constant #{route.missing_controller}", request) unless route.missing_controller.empty?
        return error_response(404, "The action '#{route.action}' could not be found for #{route.controller_class.name}", request)
      end
      Telemetry.route_matched(route) if $rusp_telemetry # telemetry hook: route stats, action span
      RequestLog.processing(route, request, route_params) unless $rusp_rl.nil?
      controller = route.controller_class.rusp_build
      controller.rusp_process(request, route_params, route)
    rescue WriteBusy
      PARKED # (the event loop retries the request: see Rusp::DB.parkable?)
    rescue InvalidAuthenticityToken => e
      RequestLog.exception(e) unless $rusp_rl.nil?
      error_response(422, e.message, request)
    rescue NotFound => e
      RequestLog.exception(e) unless $rusp_rl.nil?
      error_response(404, e.message.empty? ? "Not Found" : e.message, request)
    rescue BadRequest => e
      RequestLog.exception(e) unless $rusp_rl.nil?
      error_response(400, e.message, request)
    rescue PayloadTooLarge => e
      RequestLog.exception(e) unless $rusp_rl.nil?
      error_response(413, e.message, request)
    rescue Unauthorized => e
      RequestLog.exception(e) unless $rusp_rl.nil?
      error_response(401, e.message.empty? ? "Unauthorized" : e.message, request)
    rescue Forbidden => e
      RequestLog.exception(e) unless $rusp_rl.nil?
      error_response(403, e.message.empty? ? "Forbidden" : e.message, request)
    rescue => e
      if $rusp_rlog && !$rusp_rl.nil?
        Rusp.count_error(e, "#{request.request_method} #{request.target}")
        RequestLog.exception(e) # (written after the request's Completed line)
      else
        Rusp.log_error(e, "#{request.request_method} #{request.target}")
      end
      msg = @show_exceptions ? "#{e.class}: #{e.message}\n\n#{(e.backtrace || []).first(15).join("\n")}" : "Internal Server Error"
      error_response(500, msg, request)
    ensure
      $rusp_qc_on = false # (the query cache: an action that raised skipped request_done)
    end

    # `spa "/app"` (Router#spa): index.html for an unmatched GET under the
    # prefix from a client that accepts HTML. A path whose last segment
    # has an extension (/app/missing.js) stays a 404.
    #: (Rusp::Request, String) -> Rusp::Response?
    def spa_response(request, path)
      return nil if request.wants_json?
      accept = request["accept"].to_s
      last = path[(path.rindex("/") || 0)..].to_s
      html = accept.include?("text/html") || ((accept.empty? || accept.include?("*/*")) && !last.include?("."))
      return nil unless html
      prefixes = @router.spa_prefixes
      files = @router.spa_files
      i = 0
      while i < prefixes.size
        pre = prefixes[i]
        if pre == "/" || path == pre || path.start_with?(pre + "/")
          f = files[i]
          idx = f.empty? ? Rusp.spa_index : ASSETS["/" + f.delete_prefix("/")]
          return asset_response(request, idx) if idx
        end
        i += 1
      end
      nil
    end

    # JSON for API clients ({"error":..., "status":...}), text otherwise.
    def error_response(code, message, request)
      r = Response.new
      r.status = code
      page = !RUSP_ERROR_PAGES || @show_exceptions || ASSETS.empty? ? nil : ASSETS["/#{code}.html"]
      if @json_errors || request.wants_json?
        r.body = JSON.generate({ "error" => message, "status" => code })
        r.content_type = CT_JSON
      elsif page
        # public/404.html, 422.html, 500.html (not in development, which shows the error)
        r.body = page.body
        r.content_type = "text/html; charset=utf-8"
      else
        r.body = message + "\n"
      end
      r
    end
  end

  # Compile-time switches `rusp build` sets with -D when the app uses the
  # feature (cli/rusp.rb spinel_compile): `spa "/x"` routes,
  # public/404.html-style error pages. Off, their code folds away.
  RUSP_SPA = false unless defined?(RUSP_SPA)
  RUSP_ERROR_PAGES = false unless defined?(RUSP_ERROR_PAGES)

  # The frontend build's asset version (a digest of its manifest; "dev"
  # under `rusp server`), set by build/vite.rb; "" without a frontend.
  $rusp_asset_version = ""

  #: () -> String
  def self.asset_version
    $rusp_asset_version
  end

  #: (String) -> void
  def self.build_asset_version(v)
    $rusp_asset_version = v
  end

  # The single-page app's entry: the frontend build's index.html
  # (embedded under the Vite base, see rusp/view/vite), else
  # public/index.html.
  $rusp_spa_index = "/vite/index.html"

  #: () -> Rusp::Asset?
  def self.spa_index
    a = ASSETS[$rusp_spa_index]
    a = ASSETS["/index.html"] if a.nil?
    a
  end

  # config/app.rb: Rusp.spa "/app" (the same as `spa "/app"` in the routes).
  def self.spa(prefix = "/", index: "")
    APP.router.spa(prefix, index: index)
  end

  # Rusp.allow_hosts "example.com", ".example.com"  (see App#allow_hosts)
  def self.allow_hosts(*hosts)
    APP.allow_hosts(hosts.map(&:to_s))
  end
end
