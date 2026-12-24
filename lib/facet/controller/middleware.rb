# App-wide middleware (Rack middleware, Laravel's global middleware,
# Phoenix's endpoint plugs): code that sees every request before routing
# and every response after it.
#
#   # app/middleware/request_stamp.rb
#   class RequestStamp < Facet::Middleware
#     def before(request)               # nil: go on; a Response: answer with it
#       return respond(403, "Blocked\n") if request.path.start_with?("/wp-admin")
#       nil
#     end
#
#     def after(request, response)      # change the response in place
#       response.headers["X-Served-By"] = "shop"
#     end
#   end
#
#   # config/app.rb
#   Facet.use RequestStamp.new
#
# `before` hooks run in the order the middleware was added; the `after`
# hooks of those whose `before` ran then run in reverse order (the first
# added wraps the rest), also for a response a `before` returned. They run
# after host authorization and maintenance mode, around routing, static
# files, CORS and the controller; an exception in a hook is a 500, like one
# in an action. app/middleware/ is loaded before config/app.rb. With no
# middleware a request pays one empty-array check.
module Facet
  class Middleware
    #: (Facet::Request) -> Facet::Response?
    def before(request)
      nil
    end

    #: (Facet::Request, Facet::Response) -> void
    def after(request, response)
      nil
    end

    # A response to return from `before`.
    #: (Integer, String, ?content_type: String) -> Facet::Response
    def respond(status, body = "", content_type: "text/plain; charset=utf-8")
      r = Response.new
      r.status = status
      r.body = body
      r.content_type = content_type
      r
    end
  end

  # Facet.use MyMiddleware.new (config/app.rb)
  def self.use(middleware)
    APP.middleware << middleware
  end
end
