# The controller API third-party gems call, provided by Rusp (see
# active_support.rb beside this file): ActionController::Base is
# Rusp::Controller, and the names gems reach through it.
require_relative "rails"

module Rusp
  class Controller
    # Renderers a gem registers (ActionController::Renderers.add), by name:
    # `render name: obj` runs the block on the controller (render, below).
    RENDERERS = {} #: Hash[Symbol, Proc]

    alias_method :rusp_render_own, :render

    # before_action / after_action with a block inside a gem's method
    # (`def inertia_share(**props, &blk) before_action { ...props... } end`):
    # the block closes over that call's arguments, so the build cannot turn
    # it into a named method as it does a class body's. It is kept here and
    # run on the controller (instance_exec) under the name rusp_proc_N.
    PROC_CALLBACKS = [] #: Array[Proc]

    class << self
      alias_method :rusp_before_action_own, :before_action
      alias_method :rusp_after_action_own, :after_action
    end

    def self.before_action(*names, only: nil, except: nil, **conds, &block)
      rusp_before_action_own(*names, only: only, except: except) unless names.empty?
      rusp_proc_callback("before", block, only, except, conds) unless block.nil?
      nil
    end

    def self.after_action(*names, only: nil, except: nil, **conds, &block)
      rusp_after_action_own(*names, only: only, except: except) unless names.empty?
      rusp_proc_callback("after", block, only, except, conds) unless block.nil?
      nil
    end

    # (if:/unless: given as a Proc guard the block, as Rails does; a Symbol
    # would be a method called by a computed name, which Rusp never does)
    def self.rusp_proc_callback(kind, block, only, except, conds)
      cond_if = conds[:if]
      cond_unless = conds[:unless]
      run = block
      unless cond_if.nil? && cond_unless.nil?
        run = proc do
          ok = cond_if.nil? || Controller.rusp_cond_true(self, cond_if)
          ok &&= cond_unless.nil? || !Controller.rusp_cond_true(self, cond_unless)
          instance_exec(&block) if ok
        end
      end
      PROC_CALLBACKS << run
      CALLBACKS << Callback.new(self.name, kind, "rusp_proc_#{PROC_CALLBACKS.size - 1}", Controller.names(only), Controller.names(except))
      nil
    end

    def self.rusp_cond_true(ctrl, cond)
      raise ArgumentError, "a block callback's if:/unless: is a Proc here (#{cond.inspect})" unless cond.is_a?(Proc)
      ctrl.instance_exec(&cond)
    end

    def self.rusp_proc_callback_id(name)
      return -1 unless name.start_with?("rusp_proc_")
      i = name[10..].to_i
      i < PROC_CALLBACKS.size ? 2_000_000 + i : -1
    end

    alias_method :rusp_no_callback_own, :rusp_no_callback

    def rusp_no_callback(id)
      pr = id >= 2_000_000 ? PROC_CALLBACKS[id - 2_000_000] : nil
      return rusp_no_callback_own(id) if pr.nil?
      instance_exec(&pr)
      nil
    end

    # render name: obj, through the renderer registered under `name`: the
    # block runs on the controller with the object and the other options.
    # Anything else renders as Rusp does (lib/rusp/controller/controller.rb).
    def render(template = nil, **opts)
      if template.nil? && !RENDERERS.empty?
        opts.each do |k, v|
          blk = RENDERERS[k]
          next if blk.nil?
          instance_exec(v, opts.reject { |k2, _v| k2 == k }, &blk)
          return nil
        end
      end
      # (Rails' render template: "name" is Rusp's render "name")
      if template.nil? && opts.key?(:template)
        t = opts[:template]
        name = t.to_s
        # (its locals: read by the template's prologue, cli/rusp.rb compile_views)
        @rusp_view_locals = opts[:locals]
        # (layout: true is the default layout)
        return rusp_render_own(name.include?("/") ? name : "/" + name,
                               **opts.reject { |k, v| k == :template || k == :formats || k == :locals || (k == :layout && v == true) })
      end
      rusp_render_own(template, **opts.reject { |k, _v| k == :formats })
    end

    # helper_method :current_policy / helper MyGem::Helper: a view renders
    # with the controller as its context, so the controller's methods are
    # already the view's (nothing to declare).
    def self.helper_method(*names)
      nil
    end

    def self.helper(*mods)
      nil
    end

    # Rails' redirect_to(options, response_options): the second a Hash of
    # status:, notice:, alert:, allow_other_host: (and options of a gem's
    # own, which its redirect_to read before calling this one).
    def redirect_to(url, response_options = nil, status: :found, notice: nil, alert: nil, allow_other_host: false, **rest)
      ro = response_options
      if ro.is_a?(Hash)
        status = ro[:status] || status
        notice = ro[:notice] || notice
        alert = ro[:alert] || alert
        allow_other_host = ro[:allow_other_host] || allow_other_host
      end
      rusp_redirect(url, status, notice, alert, allow_other_host)
    end

    # A helper's `controller`: a view renders on the controller itself.
    def controller
      self
    end

    # Is this controller's class (or an ancestor) protected from forgery
    # (protect_from_forgery, on by default for the app's controllers)?
    def protect_against_forgery?
      c = self.class
      until c.nil?
        v = CSRF_PROTECTED[c.name.to_s]
        return v unless v.nil?
        c = c.superclass
      end
      false
    end

    # ActionView's safe_join: the items escaped unless already safe,
    # joined by the escaped separator, as safe HTML.
    def safe_join(items, sep = "")
      out = +""
      items.each_with_index do |x, i|
        out << Rusp.out(sep) if i > 0
        out << Rusp.out(x)
      end
      Rusp.raw(out)
    end

    # Klass.action(:respond): a Rack endpoint that runs the action on a new
    # controller for the env's request (ActionEndpoint, below).
    def self.action(name)
      ActionEndpoint.new(self, name.to_s)
    end

    # self.response_body = "..." (or a Rack body's parts): the body sent,
    # with no render after the action.
    def response_body=(body)
      @response.body = body.is_a?(Array) ? body.map { |x| x.to_s }.join : body.to_s
      @performed = true
    end

    # self.response = [status, headers, body]: another endpoint's answer
    # (Klass.action(:x).call(env)) as this controller's.
    def response=(triple)
      @response.status = triple[0].to_i
      h = triple[1]
      h.each { |k, v| @response.headers[k.to_s] = v.to_s } if h.is_a?(Hash)
      out = +""
      b = triple[2]
      b.each { |part| out << part.to_s } unless b.nil?
      @response.body = out
      @performed = true
    end

    # ActionController::Base.helpers: the view helpers outside a request
    # (helpers.tag, Rusp's tag builder).
    class HelperProxy
      def tag
        Rusp::TAG_BUILDER
      end
    end

    def self.helpers
      HelperProxy.new
    end

    # main_app.new_session_url(...): the app's route helpers are the
    # controller's own.
    def main_app
      self
    end
  end

  # A controller's action as a Rack endpoint: a route made for it once
  # (the action looked up by name in the controller's table), the
  # controller built and run on the env's request, its response the triple.
  class ActionEndpoint
    def initialize(klass, name)
      @klass = klass
      @name = name
      @route = nil
    end

    def call(env)
      r = @route
      if r.nil?
        cp = ActiveSupport::Inflector.underscore(@klass.name.to_s).delete_suffix("_controller")
        r = Route.new("GET", "", cp, @name, nil)
        r.controller_class = @klass
        r.action_id = @klass.rusp_action_id(@name)
        @route = r
      end
      res = @klass.rusp_build.rusp_process(env.request, Params::NONE, r)
      [res.status, res.headers, [res.body]]
    end
  end
end

module ActionController
  # ActionController::Renderers.add :name do |obj, options| ... end: the
  # block `render name: obj` runs on the controller (Rusp::Controller#render).
  module Renderers
    def self.add(key, &block)
      Rusp::Controller::RENDERERS[key] = block
      nil
    end

    def self.remove(key)
      Rusp::Controller::RENDERERS.delete(key)
      nil
    end
  end

  # The bare controller base: Rusp::Controller, as Base is.
  Metal = Rusp::Controller

  # Mixins a controller includes for what Rusp::Controller already has
  # (url_for and the route helpers, redirect_to).
  module UrlFor
  end

  module Redirecting
  end

  class Parameters < Hash
  end

  class RoutingError < StandardError
  end

  class BadRequest < StandardError
  end
end

module ActionDispatch
  class IllegalStateError < StandardError
  end

  # A request as a Rack middleware sees it: ActionDispatch::Request.new(env)
  # over the env of Rusp's Rack chain (its session is the controller's).
  class Request
    # request.headers["X-Inertia"]: the env's HTTP_ entries by header name.
    class Headers
      def initialize(env)
        @env = env
      end

      def [](name)
        n = name.to_s
        @env[n.include?("_") && n == n.upcase ? n : "HTTP_" + n.upcase.tr("-", "_")]
      end

      def key?(name)
        !self[name].nil?
      end

      def []=(name, value)
        @env["HTTP_" + name.to_s.upcase.tr("-", "_")] = value
      end
    end

    attr_reader :env

    def initialize(env)
      @env = env
    end

    def session = @env["rack.session"]
    # (the session's flash: what a middleware can keep for the next request)
    def flash = Rusp::Flash.new(@env["rack.session"])
    def headers = Headers.new(@env)
    def [](name) = Headers.new(@env)[name]
    def key?(k) = @env.key?(k)
    def get_header(k) = @env[k]
    def set_header(k, v) = (@env[k] = v)
    def request_method = @env["REQUEST_METHOD"].to_s
    def method = request_method
    def path = @env["PATH_INFO"].to_s
    def query_string = @env["QUERY_STRING"].to_s
    def fullpath = query_string.empty? ? path : "#{path}?#{query_string}"
    def original_fullpath = fullpath
    # (scheme, the Host header -- with its port -- else the server's name, and the path)
    def url = "#{@env["rack.url_scheme"] || "http"}://#{@env["HTTP_HOST"] || @env["SERVER_NAME"]}#{fullpath}"
    def original_url = url
    def host = @env["SERVER_NAME"].to_s
    def get? = request_method == "GET"
    def post? = request_method == "POST"
    def put? = request_method == "PUT"
    def patch? = request_method == "PATCH"
    def delete? = request_method == "DELETE"
    def head? = request_method == "HEAD"
    def xhr? = @env["HTTP_X_REQUESTED_WITH"] == "XMLHttpRequest"
    def content_type = @env["CONTENT_TYPE"]
    def user_agent = @env["HTTP_USER_AGENT"]
    def referer = @env["HTTP_REFERER"]
  end
end

module AbstractController
  # (the before/after/around_action chain: Rusp::Controller's own)
  module Callbacks
  end
end

module Rusp
  # The parts of Rails' request API gems call on a controller's request
  # that Rusp::Request does not answer itself (its headers are read by
  # name, case aside, with request["X-Name"]; the build lowers a gem's
  # `request.headers["X-Name"]` to that).
  class Request
    # Rack's env-style key?("HTTP_X_NAME"): whether the request has
    # that header (the env's CONTENT_TYPE and CONTENT_LENGTH too).
    #: (String) -> bool
    def key?(name)
      n = name.start_with?("HTTP_") ? name[5..].to_s : name
      !header(n.downcase.tr("_", "-")).nil?
    end

    #: (String) -> String?
    def get_header(name)
      n = name.start_with?("HTTP_") ? name[5..].to_s : name
      header(n.downcase.tr("_", "-"))
    end

    # The path with its query string, as the client asked for it.
    #: () -> String
    def fullpath
      target
    end

    #: () -> String
    def original_fullpath
      target
    end
  end

  # A gem's session value of any JSON type (Rails' session keeps them;
  # Rusp's keeps Strings): stored as its JSON text behind a marker. The
  # build lowers a gem's session[k] and session[k] = v to these.
  class Session
    JSON_MARK = "\u0001json:"

    def rusp_value(k)
      v = self[k]
      return v if v.nil? || !v.start_with?(JSON_MARK)
      JSON.parse(v[JSON_MARK.length..].to_s)
    end

    def rusp_set_value(k, v)
      self[k] = v.nil? || v.is_a?(String) ? v : JSON_MARK + JSON.generate(v)
    end
  end

  # ActionDispatch::Flash::FlashHash's to_hash and key?: this request's
  # messages by name (Rusp's flash holds Strings).
  class Flash
    #: () -> Hash[String, String]
    def to_hash
      h = {}
      now_table.each { |k, v| h[k] = v }
      h
    end

    def key?(k)
      !self[k].nil?
    end

    # flash.keep: this request's messages survive to the next one too.
    def keep
      n = now_table
      @session["_flash"] = JSON.generate(n) unless n.empty?
      nil
    end
  end
end

module Rusp
  # Rack's header accessors on a controller's response.
  class Response
    def set_header(name, value)
      headers[name.to_s] = value.to_s
    end

    def get_header(name)
      headers[name.to_s]
    end
  end
end

# Mime[:json]: the content type for a format, as Rails' Mime::Type would
# give it to render's content_type: (a String here; nil for one it does
# not know).
module Mime
  TYPES = { json: "application/json", html: "text/html", text: "text/plain", js: "text/javascript", xml: "application/xml",
            css: "text/css", csv: "text/csv", md: "text/markdown", turbo_stream: "text/vnd.turbo-stream.html" }.freeze

  def self.[](format)
    TYPES[format.to_sym]
  end
end
