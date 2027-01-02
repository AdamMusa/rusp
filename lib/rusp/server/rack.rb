# Rack middleware: `config.middleware.use Klass, args` (config/application.rb,
# an initializer, a gem's Railtie) runs Klass in front of the app as Rack
# defines it: `Klass.new(app, *args)`, then `call(env)` per request,
# answering `[status, headers, body]`.
#
# Compiled in only for an app or gem that registers one. `rusp build` reads
# the registrations from the source and writes tmp/rusp/rack_stack.rb, which
# builds the chain once with literal constructor calls
# (Rusp::RackStack.build), and loads this file, which puts the chain in
# App#call and shares the session with it. Every other app has none of it.
#
# The env is a view of the request already parsed (RackEnv): REQUEST_METHOD,
# PATH_INFO, QUERY_STRING, SERVER_NAME, SERVER_PORT, rack.url_scheme,
# CONTENT_TYPE, CONTENT_LENGTH, rack.input and HTTP_* are read from it
# when a middleware asks; only the keys a middleware writes are stored.
# The innermost app runs Rusp's own path (Rusp.use middleware, CORS,
# routing, the controller) and answers the Rusp response as the triple
# without copying it: its status, its headers table, and a body that
# writes the response's own bytes. A middleware that returns its own
# triple has it written into a new response.
module Rusp
  # rack.input: the request body, read like an IO.
  class RackInput
    def initialize(body)
      @body = body
      @pos = 0
    end

    def read(length = nil, buffer = nil)
      return nil if !length.nil? && @pos >= @body.bytesize && length > 0
      n = length.nil? ? @body.bytesize - @pos : length
      s = @body.byteslice(@pos, n).to_s
      @pos += s.bytesize
      buffer.nil? ? s : buffer.replace(s)
    end

    def gets
      return nil if @pos >= @body.bytesize
      i = @body.index("\n", @pos)
      stop = i.nil? ? @body.bytesize : i + 1
      s = @body.byteslice(@pos, stop - @pos).to_s
      @pos = stop
      s
    end

    def each
      while (l = gets)
        yield l
      end
    end

    def rewind
      @pos = 0
      0
    end

    def string
      @body
    end

    def close
      nil
    end
  end

  # The Rack env of one request, over the parsed request.
  class RackEnv
    attr_reader :request

    def initialize(request)
      @request = request
      @set = {} #: Hash[String, untyped]
      @input = nil
    end

    def [](key)
      k = key.to_s
      return @set[k] if @set.key?(k)
      read(k)
    end

    def []=(key, value)
      @set[key.to_s] = value
    end

    def fetch(key, default = nil)
      k = key.to_s
      return @set[k] if @set.key?(k)
      v = read(k)
      return v unless v.nil?
      block_given? ? yield(k) : default
    end

    def key?(key)
      k = key.to_s
      @set.key?(k) || !read(k).nil?
    end

    def include?(key)
      key?(key)
    end

    def has_key?(key)
      key?(key)
    end

    def delete(key)
      @set.delete(key.to_s)
    end

    def merge!(other)
      other.each { |k, v| @set[k.to_s] = v }
      self
    end

    # What the parsed request answers for a key (nil when it has none).
    def read(k)
      r = @request
      case k
      when "REQUEST_METHOD" then r.request_method
      when "PATH_INFO" then r.path
      when "QUERY_STRING" then r.query_string
      when "REQUEST_URI" then r.target
      when "SCRIPT_NAME" then ""
      when "SERVER_NAME" then r.host_name
      when "SERVER_PORT" then r.port.to_s
      when "SERVER_PROTOCOL", "HTTP_VERSION" then r.version
      when "REMOTE_ADDR" then r.ip
      when "rack.url_scheme" then r.ssl? ? "https" : "http"
      when "rack.input"
        @input = RackInput.new(r.body) if @input.nil?
        @input
      when "rack.session" then Rusp.rack_session(r)
      when "CONTENT_TYPE" then r.header("content-type")
      when "CONTENT_LENGTH"
        n = r.header("content-length")
        n.nil? && !r.body.empty? ? r.body.bytesize.to_s : n
      else
        k.start_with?("HTTP_") ? r.header(k.delete_prefix("HTTP_").downcase.tr("_", "-")) : nil
      end
    end
  end

  # The body of a Rusp response as a Rack body: each yields the response's
  # own bytes.
  class RackBody
    attr_reader :response

    def initialize(response)
      @response = response
    end

    def each
      yield @response.body
      nil
    end

    def close
      nil
    end
  end

  # The innermost Rack app: Rusp's own request path.
  class RackApp
    def call(env)
      r = APP.rusp_rack_inner(env.request)
      [r.status, r.headers, RackBody.new(r)]
    end
  end

  class App
    # App#call with the Rack chain in front of Rusp's own path. (This file is
    # loaded only for an app with a chain, so every other app keeps
    # lib/rusp/controller/app.rb's call as it is; keep the two in step.)
    #: (Rusp::Request) -> Rusp::Response
    def call(request)
      return rusp_rack_call(request) unless $rusp_rl_on
      RequestLog.start(request)
      response = rusp_rack_call(request)
      unless $rusp_rl.nil?
        if response.equal?(PARKED)
          $rusp_rl = nil # (run again later, and logged then)
        else
          RequestLog.finish(request, response, "") # (requests not logged in text: the events)
        end
      end
      response
    end

    #: (Rusp::Request) -> Rusp::Response
    def rusp_rack_call(request)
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
      response = Rusp.rack_dispatch(request)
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

    # The path a request takes without Rack (Rusp.use middleware, CORS,
    # routing, the controller).
    #: (Rusp::Request) -> Rusp::Response
    def rusp_rack_inner(request)
      mws = @middleware
      cors = @cors
      if mws.empty?
        cors.nil? ? dispatch(request) : dispatch_cors(request, cors)
      else
        dispatch_middleware(request, mws, cors)
      end
    end
  end

  # The request's session, shared by its Rack middleware (env["rack.session"])
  # and its controller: opened on first use, read from the cookie when a
  # key is read, committed once on the final response (rack_dispatch).
  $rusp_rack_session = nil
  $rusp_rack_session_request = nil

  #: (Rusp::Request) -> Rusp::Session
  def self.rack_session(request)
    s = $rusp_rack_session
    return s if !s.nil? && $rusp_rack_session_request.equal?(request)
    s = Session.new(Cookies.new(request, Response.new))
    $rusp_rack_session = s
    $rusp_rack_session_request = request
    s
  end

  class Session
    # Read from the cookie yet? (A middleware leaves an unread session alone.)
    def loaded?
      !@data.nil?
    end

    # The cookies a commit writes to (the session a Rack middleware opened
    # before the controller's response existed, committed on the final one).
    def rusp_cookies=(c)
      @cookies = c
    end
  end

  class Controller
    # The request's session is the one its Rack middleware share
    # (env["rack.session"]), committed after the chain (Rusp.rack_dispatch).
    def session
      s = @session
      return s if s
      s = Rusp.rack_session(@request)
      @session = s
      s
    end

    def rusp_finalize
      fl = @flash
      fl.commit if fl # (into the session, which the chain's end commits)
    end
  end

  # The request's Rack env, the one its middleware wrote to (a key a
  # middleware sets, read by the controller through request.env).
  $rusp_rack_env = nil
  $rusp_rack_env_request = nil

  #: (Rusp::Request) -> Rusp::RackEnv
  def self.rack_env(request)
    e = $rusp_rack_env
    return e if !e.nil? && $rusp_rack_env_request.equal?(request)
    e = RackEnv.new(request)
    $rusp_rack_env = e
    $rusp_rack_env_request = request
    e
  end

  class Request
    def env
      Rusp.rack_env(self)
    end
  end

  # One request through the Rack chain (App#call, above).
  #: (Rusp::Request) -> Rusp::Response
  def self.rack_dispatch(request)
    $rusp_rack_session = nil
    $rusp_rack_session_request = nil
    $rusp_rack_env = nil
    $rusp_rack_env_request = nil
    triple = RackStack.app.call(Rusp.rack_env(request))
    response = Rusp.rack_response(triple)
    s = $rusp_rack_session
    if !s.nil? && $rusp_rack_session_request.equal?(request) && s.dirty?
      s.rusp_cookies = Cookies.new(request, response)
      s.commit
    end
    $rusp_rack_session = nil
    $rusp_rack_session_request = nil
    response
  rescue => e
    Rusp.log_error(e, "rack middleware: #{request.request_method} #{request.target}")
    r = Response.new
    r.status = 500
    r.body = "Internal Server Error"
    r
  end

  # A middleware's triple as a Rusp response: the innermost app's own
  # response when the body is still its (status and headers as the chain
  # left them), else a new one with the triple's headers and body.
  def self.rack_response(triple)
    status = triple[0].to_i
    headers = triple[1]
    body = triple[2]
    if body.is_a?(RackBody)
      r = body.response
      r.status = status
      rh = r.headers
      unless headers.equal?(rh)
        headers.each { |k, v| rh["#{k}"] = "#{v}" }
      end
      return r
    end
    r = Response.new
    r.status = status
    rh = r.headers
    headers.each do |k, v|
      key = "#{k}"
      if key.downcase == "content-type"
        r.content_type = "#{v}"
      else
        rh[key] = "#{v}"
      end
    end
    out = +""
    body.each { |s| out << "#{s}" }
    body.close if body.respond_to?(:close)
    r.body = out
    r
  end
end
