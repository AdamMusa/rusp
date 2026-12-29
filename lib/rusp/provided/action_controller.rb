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
      rusp_render_own(template, **opts)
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
    def headers = Headers.new(@env)
    def get_header(k) = @env[k]
    def set_header(k, v) = (@env[k] = v)
    def request_method = @env["REQUEST_METHOD"].to_s
    def method = request_method
    def path = @env["PATH_INFO"].to_s
    def query_string = @env["QUERY_STRING"].to_s
    def fullpath = query_string.empty? ? path : "#{path}?#{query_string}"
    def original_fullpath = fullpath
    def url = "#{@env["rack.url_scheme"]}://#{@env["SERVER_NAME"]}#{fullpath}"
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
