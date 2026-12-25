# App-wide middleware (Rack middleware, Laravel's global middleware,
# Phoenix's endpoint plugs): code that sees every request before routing
# and every response after it.
#
#   # app/middleware/request_stamp.rb
#   class RequestStamp < Rusp::Middleware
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
#   Rusp.use RequestStamp.new
#
# `before` hooks run in the order the middleware was added; the `after`
# hooks of those whose `before` ran then run in reverse order (the first
# added wraps the rest), also for a response a `before` returned. They run
# after host authorization and maintenance mode, around routing, static
# files, CORS and the controller; an exception in a hook is a 500, like one
# in an action. app/middleware/ is loaded before config/app.rb. With no
# middleware a request pays one empty-array check.
module Rusp
  class Middleware
    #: (Rusp::Request) -> Rusp::Response?
    def before(request)
      nil
    end

    #: (Rusp::Request, Rusp::Response) -> void
    def after(request, response)
      nil
    end

    # A response to return from `before`.
    #: (Integer, String, ?content_type: String) -> Rusp::Response
    def respond(status, body = "", content_type: "text/plain; charset=utf-8")
      r = Response.new
      r.status = status
      r.body = body
      r.content_type = content_type
      r
    end
  end

  # Rusp.use MyMiddleware.new (config/app.rb)
  def self.use(middleware)
    APP.middleware << middleware
  end
end
