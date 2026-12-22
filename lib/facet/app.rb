module Facet
  class BootError < Error; end

  # The application: routes in, Responses out. `call` never raises -- any
  # error becomes an HTTP error response, so one bad request can never take
  # down the connection loop it runs on.
  class App
    attr_reader :router
    attr_accessor :log_requests, :show_exceptions
    attr_reader :cable_enabled #: bool
    attr_accessor :cors, :json_errors

    def initialize
      @router = Router.new
      @booted = false
      @log_requests = false
      @show_exceptions = false
      @cable_enabled = false
      @cable_conn_class = nil
      @cors = nil
      @json_errors = false
    end

    #: (String) -> bool
    def cable_path?(path)
      @router.cable_path?(path)
    end

    def build_cable_connection
      k = @cable_conn_class
      k.nil? ? CableConnection.facet_build : k.facet_build
    end

    # Resolves every route's controller class and callback chain once, and
    # fails fast (before serving anything) on a typo in the route table.
    def boot!
      return if @booted
      @cable_enabled = @router.cable_any?
      if @cable_enabled
        # An app-defined ApplicationConnection authenticates sockets.
        @cable_conn_class = begin
          Object.const_get("ApplicationConnection")
        rescue NameError
          nil
        end
      end
      @router.routes.each do |route|
        cname = Inflect.camelize(route.controller_path) + "Controller"
        klass = begin
          Object.const_get(cname)
        rescue NameError
          raise BootError, "route `#{route}` points at #{cname}, which is not defined"
        end
        route.controller_class = klass
        # Only public methods are actions, as in Rails: a private callback
        # can never be reached from a URL.
        route.action_missing = !klass.public_method_defined?(route.action_sym)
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
        skipped = []
        CALLBACKS.each do |cb|
          next unless chain.include?(cb.owner) && cb.kind == "skip" && cb.applies_to?(action)
          skipped << cb.name
        end
        CALLBACKS.each do |cb|
          next unless chain.include?(cb.owner) && cb.applies_to?(action)
          next if skipped.include?(cb.name)
          route.before << cb.name.to_sym if cb.kind == "before"
          route.after << cb.name.to_sym if cb.kind == "after"
        end
        RATE_LIMITS.each { |rl| route.rate_limits << rl if chain.include?(rl.owner) && rl.applies_to?(action) }
        # Later declarations win, as in Rails; a subclass body runs after its
        # parent's, so its handlers come first.
        RESCUE_RULES.reverse_each { |r| route.rescues << r if chain.include?(r.owner) }
      end
      @booted = true
    end

    #: (Facet::Request) -> Facet::Response
    def call(request)
      t0 = @log_requests ? Native.facet_now_ms : 0
      cors = @cors
      response = cors.nil? ? dispatch(request) : dispatch_cors(request, cors)
      if @log_requests
        rid = Logging.request_id(request)
        response.headers["X-Request-Id"] = rid
        Logging.request(request, response, Native.facet_now_ms - t0, rid)
      end
      response
    end

    # CORS (Fetch standard): answers preflights and decorates responses for
    # allowed origins. Requests without an Origin header pass straight on.
    def dispatch_cors(request, cors)
      origin = request["origin"]
      return dispatch(request) if origin.nil? || !cors.allows?(origin)
      allow = cors.origins.include?("*") && !cors.credentials ? "*" : origin
      if request.request_method == "OPTIONS" && request["access-control-request-method"]
        r = Response.new
        r.status = 204
        r.content_type = ""
        h = r.headers
        h["Access-Control-Allow-Origin"] = allow
        h["Access-Control-Allow-Methods"] = cors.methods
        h["Access-Control-Allow-Headers"] = cors.headers
        h["Access-Control-Max-Age"] = cors.max_age.to_s
        h["Access-Control-Allow-Credentials"] = "true" if cors.credentials
        h["Vary"] = "Origin"
        return r
      end
      r = dispatch(request)
      h = r.headers
      h["Access-Control-Allow-Origin"] = allow
      h["Access-Control-Allow-Credentials"] = "true" if cors.credentials
      h["Access-Control-Expose-Headers"] = cors.expose unless cors.expose.empty?
      h["Vary"] = "Origin"
      r
    end

    def routes_table
      @router.routes.map(&:to_s).join("\n")
    end

    private

    #: (Facet::Request) -> Facet::Response
    def dispatch(request)
      verb = request.request_method
      # HTML forms tunnel PATCH/PUT/DELETE through POST with `_method`.
      if verb == "POST" && !request.body.empty? && request.content_type == "application/x-www-form-urlencoded"
        form = Params.parse_query(request.body, Params.table)
        override = form["_method"]
        verb = override.upcase if override && %w[PATCH PUT DELETE].include?(override.upcase)
      end
      path = request.path
      unless ASSETS.empty?
        asset = ASSETS[path]
        return asset_response(request, asset) if asset && (verb == "GET" || verb == "HEAD")
      end
      route = @router.static_route(verb, path)
      route_params = nil
      if route.nil?
        rp = Params.table
        route = @router.dynamic_route(verb, path, rp)
        if route.nil?
          spa = @router.spa
          if !spa.empty? && (verb == "GET" || verb == "HEAD") && !request.wants_json?
            idx = ASSETS[spa]
            return asset_response(request, idx) if idx
          end
          return error_response(404, "Not Found", request)
        end
        route_params = rp
        request.path_params = rp
      end
      if route.action_missing
        return error_response(404, "The action '#{route.action}' could not be found for #{route.controller_class.name}", request)
      end
      controller = route.controller_class.facet_build
      controller.facet_process(request, Params.new(request, route_params), route)
    rescue InvalidAuthenticityToken => e
      error_response(422, e.message, request)
    rescue NotFound => e
      error_response(404, e.message.empty? ? "Not Found" : e.message, request)
    rescue BadRequest => e
      error_response(400, e.message, request)
    rescue Unauthorized => e
      error_response(401, e.message.empty? ? "Unauthorized" : e.message, request)
    rescue Forbidden => e
      error_response(403, e.message.empty? ? "Forbidden" : e.message, request)
    rescue => e
      Facet.log_error(e, "#{request.request_method} #{request.target}")
      msg = @show_exceptions ? "#{e.class}: #{e.message}\n\n#{(e.backtrace || []).first(15).join("\n")}" : "Internal Server Error"
      error_response(500, msg, request)
    end

    def asset_response(request, asset)
      r = Response.new
      r.headers["ETag"] = asset.etag
      r.headers["Cache-Control"] = "public, max-age=3600"
      if request["if-none-match"] == asset.etag
        r.status = 304
        r.content_type = ""
        return r
      end
      r.content_type = asset.content_type
      r.body = asset.body
      r
    end

    # JSON for API clients ({"error":..., "status":...}), text otherwise.
    def error_response(code, message, request)
      r = Response.new
      r.status = code
      if @json_errors || request.wants_json?
        r.body = JSON.generate({ "error" => message, "status" => code })
        r.content_type = CT_JSON
      else
        r.body = message + "\n"
      end
      r
    end
  end
end
