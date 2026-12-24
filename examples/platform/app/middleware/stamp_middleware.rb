# App-wide middleware (Facet.use in config/app.rb): blocks one path before
# routing and stamps every response.
class StampMiddleware < Facet::Middleware
  def before(request)
    return respond(403, "blocked by middleware\n") if request.path == "/wp-login.php"
    nil
  end

  def after(request, response)
    response.headers["X-Platform"] = "yes"
    response.headers["X-Order"] = response.headers["X-Order"].to_s + "stamp"
  end
end

# Added second: its after hook runs first.
class OrderMiddleware < Facet::Middleware
  def after(request, response)
    response.headers["X-Order"] = response.headers["X-Order"].to_s + "order,"
  end
end
