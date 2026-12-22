module Facet
  class BootError < Error; end

  # The application: routes in, Responses out. `call` never raises -- any
  # error becomes an HTTP error response, so one bad request can never take
  # down the connection loop it runs on.
  class App
    attr_reader :router
    attr_accessor :log_requests, :show_exceptions

    def initialize
      @router = Router.new
      @booted = false
      @log_requests = false
      @show_exceptions = false
    end

    # Resolves every route's controller class and callback chain once, and
    # fails fast (before serving anything) on a typo in the route table.
    def boot!
      return if @booted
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
        # Later declarations win, as in Rails; a subclass body runs after its
        # parent's, so its handlers come first.
        RESCUE_RULES.reverse_each { |r| route.rescues << r if chain.include?(r.owner) }
      end
      @booted = true
    end

    #: (Facet::Request) -> Facet::Response
    def call(request)
      t0 = @log_requests ? Native.facet_now_ms : 0
      response = dispatch(request)
      if @log_requests
        Facet.log("#{request.request_method} #{request.target} -> #{response.status} (#{Native.facet_now_ms - t0}ms)")
      end
      response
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
        return error_response(404, "Not Found") if route.nil?
        route_params = rp
        request.path_params = rp
      end
      if route.action_missing
        return error_response(404, "The action '#{route.action}' could not be found for #{route.controller_class.name}")
      end
      controller = route.controller_class.facet_build
      controller.facet_process(request, Params.new(request, route_params), route)
    rescue InvalidAuthenticityToken => e
      error_response(422, e.message)
    rescue NotFound => e
      error_response(404, e.message.empty? ? "Not Found" : e.message)
    rescue BadRequest => e
      error_response(400, e.message)
    rescue Unauthorized => e
      error_response(401, e.message.empty? ? "Unauthorized" : e.message)
    rescue Forbidden => e
      error_response(403, e.message.empty? ? "Forbidden" : e.message)
    rescue => e
      Facet.log_error(e, "#{request.request_method} #{request.target}")
      msg = @show_exceptions ? "#{e.class}: #{e.message}\n\n#{(e.backtrace || []).first(15).join("\n")}" : "Internal Server Error"
      error_response(500, msg)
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

    #: (Integer, String) -> Facet::Response
    def error_response(code, message)
      r = Response.new
      r.status = code
      r.body = message + "\n"
      r
    end
  end
end
