# Rack middleware the app registers in config/application.rb.
class NotebookStamp
  def initialize(app)
    @app = app
  end

  def call(env)
    status, headers, body = @app.call(env)
    headers["x-notebook"] = "stamped"
    [status, headers, body]
  end
end
