module Rusp
  class Error < StandardError; end
  class NotFound < Error; end
end

# A record that is not there (a 404 when it escapes a controller), defined
# as ActiveRecord::RecordNotFound, the name error pages, logs and
# `e.class.name` show; Rusp::RecordNotFound is the same class.
module ActiveRecord
  class RecordNotFound < Rusp::NotFound; end
end

module Rusp
  RecordNotFound = ::ActiveRecord::RecordNotFound

  # Rusp.crash!: the process's state is broken. Not a StandardError, so no
  # request's rescue turns it into a 500: it ends the worker (or the job
  # runner, or a child), and the supervisor starts a fresh one.
  class Crash < Exception; end
  class BadRequest < Error; end
  class ParameterMissing < BadRequest; end
  # Mass assignment of Params that were not `permit`ted (strong parameters).
  class ForbiddenAttributesError < BadRequest; end
  class Unauthorized < Error; end
  class Forbidden < Error; end
  class DoubleRenderError < Error; end
  class UnsafeRedirectError < Error; end
  class PayloadTooLarge < Error; end

  # http_basic_authenticate_with name:, password: -- resolved per route at boot.
  class BasicAuthRule
    attr_reader :owner, :name, :password, :realm

    def initialize(owner, name, password, realm, only, except)
      @owner = owner
      @name = name
      @password = password
      @realm = realm
      @only = only
      @except = except
    end

    def applies_to?(action)
      return false if !@only.empty? && !@only.include?(action)
      return false if @except.include?(action)
      true
    end
  end

  BASIC_AUTH_RULES = []
  # Controller name -> "token" | "header_only" | "header_or_legacy_token"
  CSRF_STRATEGY = {}

  # respond_to's collector: records each declared format and its block;
  # the controller then runs the one the client prefers.
  class FormatCollector
    attr_reader :formats

    def initialize
      @formats = [:html]
      @formats.pop
      @blocks = []
    end

    # A collector for one respond_to, reused from a stack of spares
    # (respond_to inside a format block takes another): no collector and
    # two Arrays allocated per request.
    SPARE = [] #: Array[Rusp::FormatCollector]

    #: () -> Rusp::FormatCollector
    def self.rusp_take
      c = SPARE.pop
      c.nil? ? FormatCollector.new : c
    end

    # Emptied (its blocks let go) and kept for the next respond_to.
    def give_back
      @formats.clear
      @blocks.clear
      SPARE << self if SPARE.size < 4
      nil
    end

    def html(&block); add(:html, block); end
    def json(&block); add(:json, block); end
    def xml(&block);  add(:xml, block); end
    def text(&block); add(:text, block); end
    def csv(&block);  add(:csv, block); end
    def js(&block);   add(:js, block); end
    def turbo_stream(&block); add(:turbo_stream, block); end
    def any(&block);  add(:any, block); end

    def add(fmt, block)
      @formats << fmt
      @blocks << block
      nil
    end

    def block_for(fmt)
      i = @formats.index(fmt)
      i.nil? ? nil : @blocks[i]
    end

    # The first format the client accepts, in the client's order of
    # preference; */* takes the first one declared.
    def pick_format(wanted)
      wanted.each do |w|
        f = pick_one(w)
        return f unless f.nil?
      end
      nil
    end

    # ... for one wanted format (a path suffix: no Array of one).
    #: (Symbol) -> Symbol?
    def pick_one(w)
      if w == :any
        return @formats.first unless @formats.empty?
      elsif @formats.include?(w)
        return w
      elsif @formats.include?(:any)
        return :any
      end
      nil
    end
  end

  # A callback declared in a controller body (before_action and friends).
  # Declarations are recorded here and resolved per route at boot, so a
  # request only walks a short Array of method names.
  class Callback
    attr_reader :owner, :kind, :name, :only, :except
    # prepend_before_action and friends: ahead of the chain declared so far.
    attr_accessor :prepend #: bool

    def initialize(owner, kind, name, only, except)
      @owner = owner
      @kind = kind
      @name = name
      @only = only
      @except = except
      @prepend = false
    end

    def applies_to?(action)
      return false if !@only.empty? && !@only.include?(action)
      return false if @except.include?(action)
      true
    end
  end

  class RescueRule
    attr_reader :owner, :klass, :handler

    def initialize(owner, klass, handler)
      @owner = owner
      @klass = klass
      @handler = handler
    end
  end

  CALLBACKS = []
  RESCUE_RULES = []

  # Controller classes by name ("Api::PostsController" => the class). Filled
  # with literal assignments: by the code `rusp build` generates for the
  # app's controllers, and by the framework for its own (/up, /rusp/jobs).
  # Routes resolve their controller here at boot; nothing looks a class up
  # by a computed name.
  CONTROLLERS = {}

  # Rusp.register_controller "Api::PostsController", Api::PostsController
  def self.register_controller(name, klass)
    CONTROLLERS[name] = klass
  end

  # rusp build folds these away when the app never uses them
  # (-D RUSP_SESSIONS=false: no cookie, session, flash or CSRF token in its
  # code or templates; -D RUSP_TEMPLATES=false: no template): code its
  # requests never run is not linked.
  RUSP_SESSIONS = true unless defined?(RUSP_SESSIONS)
  RUSP_TEMPLATES = true unless defined?(RUSP_TEMPLATES)
  # -D RUSP_TURBO=false: no turbo_stream in the app (render turbo_stream:,
  # format.turbo_stream, a .turbo_stream template, broadcasts).
  RUSP_TURBO = true unless defined?(RUSP_TURBO)

  class Controller
    attr_reader :request, :response, :action_name

    # helper_method :current_user / helper PostsHelper / add_flash_types :success:
    # a view renders with the controller as its context, so the
    # controller's methods are already the view's, and every module of
    # app/helpers is in every view (nothing to declare).
    def self.helper_method(*names)
      nil
    end

    def self.helper(*mods)
      nil
    end

    def self.add_flash_types(*types)
      nil
    end

    # "admin/posts" and "posts" for Admin::PostsController.
    def controller_path; @controller_path.to_s; end
    def controller_name; @controller_path.to_s.split("/").last.to_s; end

    # `sleep` in an action: a request running on a coroutine (RUSP_PARK=1,
    # or a parked database request) parks for that long and its worker
    # serves its other connections meanwhile; anywhere else it sleeps, as
    # Kernel#sleep does.
    def sleep(seconds)
      if Rusp::Co.current >= 0
        Rusp.sleep_ms((seconds.to_f * 1000).to_i)
      else
        Kernel.sleep(seconds)
      end
      seconds
    end
    # @rbs @request: Rusp::Request
    # @rbs @action_name: String
    # @rbs @performed: bool
    # @rbs @rendering_view: bool


    # ---- class-level DSL ---------------------------------------------------

    def self.before_action(*names, only: nil, except: nil)
      names.each { |n| CALLBACKS << Callback.new(self.name, "before", n.to_s, Controller.names(only), Controller.names(except)) }
    end

    def self.after_action(*names, only: nil, except: nil)
      names.each { |n| CALLBACKS << Callback.new(self.name, "after", n.to_s, Controller.names(only), Controller.names(except)) }
    end

    # around_action :in_transaction -- the method runs the rest of the
    # chain (later callbacks, the action and its implicit render) where it
    # yields; one that does not yield halts the request.
    def self.around_action(*names, only: nil, except: nil)
      names.each { |n| CALLBACKS << Callback.new(self.name, "around", n.to_s, Controller.names(only), Controller.names(except)) }
    end

    def self.append_before_action(*names, only: nil, except: nil)
      before_action(*names, only: only, except: except)
    end

    def self.append_after_action(*names, only: nil, except: nil)
      after_action(*names, only: only, except: except)
    end

    def self.append_around_action(*names, only: nil, except: nil)
      around_action(*names, only: only, except: except)
    end

    def self.prepend_before_action(*names, only: nil, except: nil)
      Controller.rusp_prepend_callbacks(self.name, "before", names, only, except)
    end

    def self.prepend_after_action(*names, only: nil, except: nil)
      Controller.rusp_prepend_callbacks(self.name, "after", names, only, except)
    end

    def self.prepend_around_action(*names, only: nil, except: nil)
      Controller.rusp_prepend_callbacks(self.name, "around", names, only, except)
    end

    def self.rusp_prepend_callbacks(owner, kind, names, only, except)
      names.each do |n|
        cb = Callback.new(owner, kind, n.to_s, Controller.names(only), Controller.names(except))
        cb.prepend = true
        CALLBACKS << cb
      end
    end

    def self.skip_before_action(*names, only: nil, except: nil)
      names.each { |n| CALLBACKS << Callback.new(self.name, "skip", n.to_s, Controller.names(only), Controller.names(except)) }
    end

    def self.skip_after_action(*names, only: nil, except: nil)
      skip_before_action(*names, only: only, except: except)
    end

    def self.skip_around_action(*names, only: nil, except: nil)
      skip_before_action(*names, only: only, except: except)
    end

    # rescue_from RecordNotFound, with: :not_found  (handler takes the error)
    def self.rescue_from(klass, with:)
      RESCUE_RULES << RescueRule.new(self.name, klass, with.to_s)
    end

    # layout "admin" / layout false
    def self.layout(name)
      LAYOUT_DECLS[self.name.to_s] = name == false ? "" : name.to_s
    end

    # Rejects non-GET requests whose authenticity token does not match the
    # session's (form field `authenticity_token` or header X-CSRF-Token).
    def self.protect_from_forgery(with: :exception)
      CSRF_PROTECTED[self.name.to_s] = true
    end

    #
    # using: :token (default) checks the authenticity token;
    # using: :header_only trusts the browser's Sec-Fetch-Site header instead
    # (same-origin passes; cross-site and same-site are refused; without the
    # header, the Origin header must match the Host) -- no tokens in forms;
    # using: :header_or_legacy_token uses the header when the browser sends
    # it and falls back to the token when it does not.
    def self.protect_from_forgery(with: :exception, using: :token)
      CSRF_PROTECTED[self.name.to_s] = true
      CSRF_STRATEGY[self.name.to_s] = using.to_s
    end

    def self.skip_forgery_protection
      CSRF_PROTECTED[self.name.to_s] = false
    end

    # allow_browser versions: :modern -- accepted; every browser is served
    # (there is no browser-version gate).
    # helper_method :authenticated? / helper SomeHelper (in a controller, or a
    # concern's `included do`): a view renders with the controller as its
    # context, so the controller's methods are already the view's (nothing
    # to declare).
    def self.helper_method(*names)
      nil
    end

    def self.helper(*mods)
      nil
    end

    def self.allow_browser(versions: nil, block: nil, only: nil, except: nil)
      nil
    end

    # stale_when_importmap_changes -- accepted; the import map is part of
    # the binary, so a new one comes with a new build.
    def self.stale_when_importmap_changes
      nil
    end

    # http_basic_authenticate_with name: "admin", password: ENV["ADMIN_PASSWORD"], except: [:index]
    def self.http_basic_authenticate_with(name:, password:, realm: "Application", only: nil, except: nil)
      BASIC_AUTH_RULES << BasicAuthRule.new(self.name.to_s, name.to_s, password.to_s, realm.to_s,
                                            Controller.names(only), Controller.names(except))
    end

    # Builds a controller for one request. Called on the route's class as a
    # class method, which Spinel dispatches by class id; a bare
    # `klass.new` on a class held in a variable would first test it against
    # every builtin class that could also flow there.
    def self.rusp_build
      new
    end

    # ---- dispatch (generated) ------------------------------------------------------
    #
    # `rusp build` generates, for every controller class, `case`
    # statements that number its actions, callbacks and rescue_from
    # handlers (at boot) and call them by number (per request):
    #
    #   class PostsController
    #     def self.rusp_action_id(name)     # boot: "show" -> 1, else -1
    #       case name
    #       when "index" then 0
    #       when "show" then 1
    #       else -1
    #       end
    #     end
    #
    #     def rusp_action(id)               # per request: a C switch
    #       case id
    #       when 0 then index
    #       when 1 then show
    #       else rusp_no_action(id)
    #       end
    #     end
    #     # rusp_callback_id / rusp_callback(id)       before/after_action
    #     # rusp_rescue_id / rusp_rescue(id, error)     rescue_from handlers
    #   end
    #
    # Routes resolve the numbers once, at boot. No action, callback or
    # handler is ever reached through a computed method name (`send`), so
    # Spinel compiles each to a direct call. These are the versions a class
    # without generated dispatch inherits: it has none of the three.

    def self.rusp_action_id(name)
      -1
    end

    def self.rusp_callback_id(name)
      rusp_framework_callback_id(name)
    end

    # Callbacks a framework macro declares (`verify_authorized`, in
    # rusp/policy, is an after_action :verify_authorized): the app's
    # source does not name them, so the generated dispatch hands names and
    # numbers it does not know to these. Numbered from 1_000_000, apart
    # from the generated ones. rusp/policy redefines both.
    def self.rusp_framework_callback_id(name)
      -1
    end

    def self.rusp_rescue_id(name)
      -1
    end

    # around_action methods, numbered apart from before/after callbacks:
    # they are called with a block (the rest of the chain).
    def self.rusp_around_id(name)
      -1
    end

    def rusp_around_callback(id, &blk)
      rusp_no_callback(id)
    end

    def rusp_action(id)
      rusp_no_action(id)
    end

    def rusp_callback(id)
      rusp_framework_callback(id)
    end

    def rusp_framework_callback(id)
      rusp_no_callback(id)
    end

    def rusp_rescue(id, error)
      raise error
    end

    def rusp_no_action(id)
      raise NotFound, "The action '#{@action_name}' could not be found for #{self.class.name}"
    end

    def rusp_no_callback(id)
      raise Error, "#{self.class.name}: callback #{id} has no method (is the app built with `rusp build`?)"
    end

    # only: :create / only: %i[new create]: the names as Strings.
    def self.names(list)
      return [] if list.nil?
      return [list.to_s] if list.is_a?(Symbol) || list.is_a?(String)
      list.map(&:to_s)
    end

    # ---- per-request entry point (called by the server) --------------------

    # The request's params, built on first use: an action that never reads
    # them costs no Params object.
    #: () -> Rusp::Params
    def params
      p = @params
      return p if p
      p = Params.new(request, @rusp_route_params)
      @params = p
      p
    end

    #: (Rusp::Request, Hash[String, String], Rusp::Route) -> Rusp::Response
    def rusp_process_core(request, route_params, route)
      @request = request
      @params = nil
      @rusp_route_params = route_params
      @response = Response.new
      @performed = false
      @action_name = route.action
      @controller_path = route.controller_path
      @route = route
      @cookies = nil
      @session = nil
      @flash = nil
      @rusp_page_key = nil
      @rusp_page_version = 0
      Rusp.request_begin(request.get?) # (an exception skips request_done: the next request_begin closes up)
      # No rescue_from for this route: no rescue frame either (the app's
      # dispatch maps exceptions to error responses).
      if route.rescues.empty?
        rusp_run(request, route)
        rusp_page_store unless @rusp_page_key.nil?
        rusp_finalize
        Rusp.request_done
        return @response
      end
      begin
        rusp_run(request, route)
      rescue => e
        rules = route.rescues
        i = 0
        n = rules.size
        i += 1 while i < n && !e.is_a?(rules[i].klass)
        raise e if i >= n
        @response = Response.new
        @performed = false
        rusp_rescue(route.rescue_ids[i], e)
        head(:internal_server_error) unless @performed
        @rusp_page_key = nil
      end
      rusp_page_store unless @rusp_page_key.nil?
      rusp_finalize
      Rusp.request_done
      @response
    end

    # Rusp::Streaming redefines rusp_process (a fiber around the action) and
    # calls rusp_process_core itself: a redefinition, not an alias chain (an
    # alias reads the order the files load in; see DB.sql_ran).
    #: (Rusp::Request, Hash[String, String], Rusp::Route) -> Rusp::Response
    def rusp_process(request, route_params, route)
      rusp_process_core(request, route_params, route)
    end

    # Authentication, CSRF, rate limits, callbacks, the action, and the
    # implicit render.
    #: (Rusp::Request, Rusp::Route) -> void
    def rusp_run(request, route)
      unless BASIC_AUTH_RULES.empty?
        ba = APP.basic_auth_rule(route)
        if ba && !rusp_basic_auth_ok?(ba)
          request_http_basic_authentication(ba.realm)
          return
        end
      end
      verify_authenticity_token if route.csrf && !request.get? && !request.head?
      return if !route.rate_limits.empty? && rusp_rate_limited?(route)
      unless route.around.empty?
        rusp_run_chain(route, 0) # around_action: the chain nests
        return
      end
      bef = route.before
      unless bef.empty?
        j = 0
        nb = bef.size
        while j < nb
          rusp_callback(bef[j])
          return if @performed # a before_action that renders halts the chain
          j += 1
        end
      end
      rusp_action(route.action_id)
      aft = route.after
      unless aft.empty?
        j = 0
        na = aft.size
        while j < na
          rusp_callback(aft[j])
          j += 1
        end
      end
      return if @performed
      default_render
    end

    # Does this request want JSON (a format.json branch, a .json path, an
    # Accept of application/json first)? Then a template name with a
    # Jbuilder template renders that one.
    def rusp_json_wanted?
      f = @rusp_format
      return f == :json unless f.nil?
      req = @request
      !req.nil? && req.format == :json
    end

    # The implicit render, when the action rendered nothing: posts#index
    # renders posts/index (or its .json.jbuilder), else 204. A controller
    # (or a concern it includes) may define its own default_render; `super`
    # renders as here.
    def default_render
      vn = @route.view_name
      if rusp_view?(vn) || rusp_jbuilder?(vn)
        render(vn)
      else
        head(:no_content)
      end
    end

    # The instance variables the action set, by name without the @ (for a
    # presenter that renders with them). `rusp build` generates the method
    # over the variables the app's controllers assign when the app calls it.
    def view_assigns
      h = {}
      h
    end

    # What templates render with: the controller itself (views are its
    # methods, and helpers are in reach).
    def view_context
      self
    end

    # Keeps a cache_page response (rusp/controller/page_cache, loaded with
    # the database layer, replaces this).
    def rusp_page_store
      @rusp_page_key = nil
    end

    # The callback chain of a route with around_action callbacks, from
    # position i, in declaration order: a before
    # callback that renders halts; an around callback runs the rest of the
    # chain where it yields; after callbacks of this level run once the
    # action (and anything nested) has finished without halting. The
    # implicit render happens inside the arounds. False when
    # the chain halted.
    #: (Rusp::Route, Integer) -> bool
    def rusp_run_chain(route, i)
      kinds = route.chain_kinds
      ids = route.chain_ids
      n = kinds.size
      start = i
      while i < n
        k = kinds[i]
        if k == 0
          rusp_callback(ids[i])
          return false if @performed
        elsif k == 2
          ran = false
          inner = i + 1
          rusp_around_callback(ids[i]) { ran = rusp_run_chain(route, inner) }
          return false unless ran
          rusp_run_afters(route, start, i)
          return true
        end
        i += 1
      end
      rusp_action(route.action_id)
      default_render unless @performed
      rusp_run_afters(route, start, n)
      true
    end

    #: (Rusp::Route, Integer, Integer) -> void
    def rusp_run_afters(route, from, to)
      kinds = route.chain_kinds
      ids = route.chain_ids
      j = from
      while j < to
        rusp_callback(ids[j]) if kinds[j] == 1
        j += 1
      end
    end

    def rusp_finalize
      return unless RUSP_SESSIONS
      fl = @flash
      fl.commit if fl
      se = @session
      se.commit if se
    end

    # ---- rendering -----------------------------------------------------------

    # render json: obj -- JSON.generate, except that a Hash's own entries
    # are walked here: this method sees only the values apps pass to
    # `render json:` (often one Hash type), so Spinel iterates that Hash
    # directly instead of through the generic, any-Hash path.
    def rusp_json_body(v)
      return JSON.generate(v) unless v.is_a?(Hash)
      out = JSON.buffer
      rusp_json_into(out, v)
      out
    end

    # The same, appended to `out`.
    # (No signature: `v` is typed by what the callers pass, so Spinel walks
    # that Hash type directly instead of a snapshot of a boxed one.)
    def rusp_json_into(out, v)
      unless v.is_a?(Hash)
        out << JSON.generate(v)
        return
      end
      out << "{"
      first = true
      v.each_pair do |k, x|
        out << "," unless first
        first = false
        JSON.string_into(out, JSON.key_text(k))
        out << ":"
        JSON.value_into(out, x, 1)
      end
      out << "}"
      nil
    end

    # `render json: x` as `rusp build` writes it (gen_render_json): what
    # render does for exactly that call, without its fourteen keyword
    # parameters (a Hash for **rest and boxed defaults on every call).
    def rusp_render_json(json)
      # (render's own rules: partials inside a template; json: nil renders the template)
      return render(json: json) if @rendering_view || json.nil?
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      r = @response
      r.status = 200
      sc = @request.rusp_scratch
      if json.is_a?(String)
        r.body = json.to_s # (to_s: the branch is typed for whatever an app passes)
      elsif sc
        sc.clear
        rusp_json_into(sc, json)
        r.rusp_scratch_body(sc)
      else
        r.body = rusp_json_body(json)
      end
      r.content_type = "application/json; charset=utf-8"
      @performed = true
      r
    end

    # `render json: x, status: :created` as `rusp build` writes it
    # (gen_render_json): the same, with the status.
    #: (untyped, Symbol) -> Rusp::Response
    def rusp_render_json_as(json, status)
      return render(json: json, status: status) if @rendering_view || json.nil?
      r = rusp_render_json(json)
      r.status = Response.code_for_symbol(status)
      r
    end

    # render :new, status: :unprocessable_entity
    # render "posts/show" / render json: {...} / render plain: "..." / render html: "..."
    # In a view: render "posts/post", post: p / render partial: "x", collection: list
    def render(template = nil, json: nil, plain: nil, html: nil, body: nil, status: 200, content_type: nil,
               location: nil, layout: nil, partial: nil, collection: nil, locals: nil, object: nil, turbo_stream: nil, **rest)
      # render turbo_stream: turbo_stream.replace(...) (or a list of them)
      return render_turbo_stream(turbo_stream, status: status) if RUSP_TURBO && !turbo_stream.nil?
      unless !RUSP_TEMPLATES || (partial.nil? && (template.nil? || template.is_a?(Symbol) || rest.empty?) && !@rendering_view)
        return render_partial_value((partial || template).to_s, collection, locals, object, rest)
      end
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      r = @response
      r.status = Response.code_for(status)
      if !json.nil?
        sc = @request.rusp_scratch
        if json.is_a?(String)
          r.body = json.to_s # (to_s: the branch is typed for whatever an app passes)
        elsif sc
          # Served by the event loop: into its scratch buffer, no String.
          sc.clear
          rusp_json_into(sc, json)
          r.rusp_scratch_body(sc)
        else
          r.body = rusp_json_body(json)
        end
        r.content_type = "application/json; charset=utf-8"
      elsif !html.nil?
        r.body = html.to_s
        r.content_type = "text/html; charset=utf-8"
      elsif !plain.nil?
        r.body = plain.to_s
        r.content_type = "text/plain; charset=utf-8"
      elsif !body.nil?
        r.body = body.to_s
        r.content_type = "application/octet-stream"
      elsif !RUSP_TEMPLATES
        raise Error, "templates are not in this build: rusp build found none in the app (render plain:, json: or html:)"
      else
        name = (template || @action_name).to_s
        name = @controller_path + "/" + name unless name.include?("/")
        sc = @request.nil? ? nil : @request.rusp_scratch
        if rusp_jbuilder?(name) && (rusp_json_wanted? || !rusp_view?(name))
          # the JSON template (app/views/<name>.json.jbuilder)
          r.body = rusp_jbuilder_render(name)
          r.content_type = content_type.nil? ? "application/json; charset=utf-8" : content_type.to_s
          r.headers["Location"] = url_for(location) unless location.nil? # (a record: its path)
          @performed = true
          return r
        end
        if sc
          # Served by the event loop: the page is written into its scratch
          # buffer (copied into the output right after, then reused), not a
          # String of its own per request -- a page-sized block of garbage
          # less for every render, which the allocator would keep; a layout's
          # inner template goes into its second scratch buffer.
          sc.clear
          render_template_into(name, layout, sc, @request.rusp_view_scratch)
          r.rusp_scratch_body(sc)
        else
          r.body = render_template(name, layout)
        end
        r.content_type = "text/html; charset=utf-8"
      end
      r.content_type = content_type.to_s unless content_type.nil?
      r.headers["Location"] = url_for(location) unless location.nil? # (a record: its path)
      @performed = true
      r
    end

    def render_template(name, layout)
      out = +""
      render_template_into(name, layout, out, nil)
      out
    end

    # The template (and its layout) appended to `out`. With a layout the
    # template's own output goes into `inner` first (the event loop's view
    # scratch buffer; nil: a new String).
    #: (String, untyped, String, String?) -> void
    def render_template_into(name, layout, out, inner)
      raise Error, "missing template #{name} (looked for app/views/#{name}.html.erb)" unless rusp_view?(name)
      tm = $rusp_telemetry ? Telemetry.render_start(name) : -1 # telemetry hook: render span
      rl = $rusp_rl
      RequestLog.view_begin(rl, name) unless rl.nil?
      @rendering_view = true
      lname = layout.nil? ? current_layout : (layout == false ? "" : layout.to_s)
      if !lname.empty? && rusp_layout?(lname)
        content = inner.nil? ? +"" : inner.clear
        rusp_view(name, content)
        RequestLog.view_mid(rl, name, lname) unless rl.nil?
        rusp_layout(lname, out, content)
        RequestLog.view_end(rl, lname) unless rl.nil?
      else
        rusp_view(name, out)
        unless rl.nil?
          RequestLog.view_mid(rl, name, "")
          RequestLog.view_end(rl, "")
        end
      end
      @rendering_view = false
      Telemetry.render_stop(tm, name) if tm >= 0 # telemetry hook
      nil
    end

    def current_layout
      r = @route
      return rusp_find_layout if r.nil? || !r.controller_class.equal?(self.class)
      l = r.layout_memo
      return l unless l.nil?
      l = rusp_find_layout
      r.layout_memo = l
      l
    end

    # The layout declared for this class or the nearest superclass that
    # declares one, else "application" if there is one (the class chain and
    # its names walked: once per route, through current_layout).
    #: () -> String
    def rusp_find_layout
      c = self.class
      while c
        d = LAYOUT_DECLS[c.name.to_s]
        return d if d
        c = c.superclass
      end
      rusp_layout?("application") ? "application" : ""
    end

    # head :created, location: post_path(@post)
    # head :no_content, "X-Request-Id" => id
    def head(status, location: nil, **extra)
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      @response.status = Response.code_for(status)
      @response.body = ""
      @response.content_type = ""
      @response.headers["Location"] = location.to_s unless location.nil?
      extra.each { |k, v| @response.headers[k.to_s] = v.to_s }
      @performed = true
      @response
    end

    # The response status, settable before (or instead of) rendering:
    #   self.status = :accepted
    def status
      @response.status
    end

    def status=(code)
      @response.status = Response.code_for(code)
    end

    def response_body
      @response.body
    end

    # redirect_to posts_path, notice: "Saved"
    # A URL on another host raises UnsafeRedirectError (an open redirect)
    # unless allow_other_host: true says it is meant.
    def redirect_to(url, status: :found, notice: nil, alert: nil, allow_other_host: false)
      rusp_redirect(url, status, notice, alert, allow_other_host)
    end

    # redirect_to's work, for a gem that redefines redirect_to with options of its own.
    def rusp_redirect(url, status, notice, alert, allow_other_host)
      target = url.is_a?(Record) ? Rusp.path_for(url) : url.to_s
      if !allow_other_host && !Rusp.same_host_url?(target, request.host.to_s)
        raise UnsafeRedirectError, "Unsafe redirect to #{target[0, 100].inspect}; pass allow_other_host: true to redirect to another host"
      end
      if RUSP_SESSIONS
        flash[:notice] = notice unless notice.nil?
        flash[:alert] = alert unless alert.nil?
      end
      RequestLog.redirect(target, request, Response.code_for(status)) unless $rusp_rl.nil?
      head(status, location: target)
    end

    # Back to the Referer when it is this site, else to the fallback.
    def redirect_back(fallback_location: "/", allow_other_host: false, **opts)
      ref = request["referer"].to_s
      target = ref.empty? || (!allow_other_host && !Rusp.same_host_url?(ref, request.host.to_s)) ? fallback_location : ref
      redirect_to(target, allow_other_host: allow_other_host, **opts)
    end

    def redirect_back_or_to(fallback_location, **opts)
      redirect_back(fallback_location: fallback_location, **opts)
    end

    # ---- content negotiation -------------------------------------------------------

    # respond_to do |format|
    #   format.html                          # renders the action's template
    #   format.json { render json: @post }
    # end
    # The format comes from a path suffix (/posts/1.json) or the Accept
    # header; one nobody declared is a 406.
    def respond_to
      c = FormatCollector.rusp_take
      yield c
      pf = request.rusp_path_format
      fmt = pf.nil? ? c.pick_format(request.path_format_or_accept) : c.pick_one(pf)
      if fmt.nil?
        c.give_back
        head(:not_acceptable)
        return nil
      end
      @rusp_format = fmt
      blk = c.block_for(fmt)
      c.give_back # (blk is held here; the collector is no longer read)
      if blk
        blk.call
      elsif fmt == :html || fmt == :any
        vn = rusp_action_view
        render(vn) if rusp_view?(vn)
      elsif fmt == :json && rusp_jbuilder?(rusp_action_view)
        render(@action_name) # format.json with no block: the action's .json.jbuilder
      elsif RUSP_TURBO && fmt == :turbo_stream
        # format.turbo_stream with no block: the action's .turbo_stream.erb
        render_turbo_stream if rusp_view?(rusp_action_view + ".turbo_stream")
      end
      nil
    end

    # "posts/show": the action's template, the route's own String unless
    # the action or controller path was changed (not concatenated per
    # request).
    #: () -> String
    def rusp_action_view
      r = @route
      return r.view_name if !r.nil? && r.action.equal?(@action_name) && r.controller_path.equal?(@controller_path)
      @controller_path + "/" + @action_name
    end

    # ---- HTTP caching ----------------------------------------------------------------

    # fresh_when @post  /  fresh_when @posts  /  fresh_when etag: [@post, "v2"], last_modified: @post.updated_at
    # Sets ETag / Last-Modified and answers 304 Not Modified (with no body)
    # when the client's cached copy is still current. The ETag covers what
    # is given (records by cache key and updated_at), the build (a digest of
    # app/: a deploy that changes a template is never answered 304) and,
    # when the request has a session, everything in it (the signed-in user,
    # the CSRF token a form embeds, a flash): a browser shared by two people
    # never shows one the other's copy. Without last_modified:, a record's
    # (or the newest of several) updated_at is the Last-Modified.
    def fresh_when(record = nil, etag: nil, last_modified: nil, public: false)
      src = +""
      src << Rusp.etag_source(record) unless record.nil?
      src << "|" << Rusp.etag_source(etag) unless etag.nil?
      tag = ""
      unless src.empty?
        src << "|" << $rusp_views_digest
        v = rusp_etag_viewer
        src << "|" << v unless v.empty?
        tag = Rusp.weak_etag(src)
      end
      # (Strings only into the typed headers table: see Response#deliver.)
      h = @response.headers
      h["ETag"] = "#{tag}" unless tag.empty?
      lmv = last_modified.nil? && !record.nil? ? Rusp.newest_updated_at(record) : last_modified
      lm = lmv.nil? ? nil : Rusp.to_utc_time(lmv)
      h["Last-Modified"] = "#{lm.httpdate}" if lm
      h["Cache-Control"] = public ? "public" : "max-age=0, private, must-revalidate" unless h.key?("Cache-Control")
      head(:not_modified) if rusp_fresh?(tag, lm)
      nil
    end

    # if stale?(@post) ... render ... end   (false after answering 304)
    def stale?(record = nil, etag: nil, last_modified: nil, public: false)
      fresh_when(record, etag: etag, last_modified: last_modified, public: public)
      !@performed
    end

    # The session's entries, in order ("" without a session cookie).
    #: () -> String
    def rusp_etag_viewer
      return "" unless RUSP_SESSIONS
      return "" if @session.nil? && cookies["_rusp_session"].to_s.empty?
      d = session.to_h
      return "" if d.empty?
      out = +""
      d.keys.sort.each { |k| out << k << "=" << d[k].to_s << "\n" }
      out
    end

    def rusp_fresh?(tag, lm)
      inm = request["if-none-match"]
      if inm
        return !tag.empty? && Rusp.etag_matches?(inm, tag)
      end
      ims = request["if-modified-since"]
      return false if ims.nil? || lm.nil?
      t = Rusp.parse_httpdate(ims)
      !t.nil? && lm.to_i <= t.to_i
    end

    # expires_in 3600, public: true  -> Cache-Control: max-age=3600, public
    # expires_in 30.minutes, public: true, stale_while_revalidate: 1.week
    #   -> max-age=1800, public, stale-while-revalidate=604800
    def expires_in(seconds, public: false, must_revalidate: false, immutable: false, stale_while_revalidate: nil, stale_if_error: nil)
      v = "max-age=#{seconds.to_i}, #{public ? "public" : "private"}"
      v += ", must-revalidate" if must_revalidate
      v += ", stale-while-revalidate=#{stale_while_revalidate.to_i}" unless stale_while_revalidate.nil?
      v += ", stale-if-error=#{stale_if_error.to_i}" unless stale_if_error.nil?
      v += ", immutable" if immutable
      @response.headers["Cache-Control"] = v
    end

    def expires_now
      @response.headers["Cache-Control"] = "no-cache, no-store"
    end

    # ---- files ------------------------------------------------------------------------

    # send_data csv, filename: "report.csv", type: "text/csv"
    # Supports Range (206) and If-None-Match (304) like send_file.
    def send_data(data, filename: nil, type: nil, disposition: "attachment", status: 200)
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      fname = filename.nil? ? "" : filename.to_s
      ctype = type.nil? ? (fname.empty? ? "application/octet-stream" : Rusp.mime_type(fname)) : Rusp.content_type_for(type.to_s)
      bytes = data.to_s
      @response.status = Response.code_for(status)
      etag = "\"" + Digest::SHA256.hexdigest(bytes)[0, 32] + "\""
      @response.deliver(request, bytes, nil, ctype, disposition.to_s, fname, etag)
      @performed = true
      @response
    end

    # send_file "/srv/reports/q3.pdf", disposition: "inline"
    # Missing files are a 404. Only the requested range is read from disk.
    def send_file(path, filename: nil, type: nil, disposition: "attachment", status: 200)
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      p = path.to_s
      raise NotFound, "file not found" unless File.file?(p)
      fname = filename.nil? ? File.basename(p) : filename.to_s
      ctype = type.nil? ? Rusp.mime_type(fname) : Rusp.content_type_for(type.to_s)
      etag = "\"" + File.size(p).to_s(16) + "-" + File.mtime(p).to_i.to_s(16) + "\""
      @response.status = Response.code_for(status)
      @response.headers["Last-Modified"] = File.mtime(p).httpdate
      @response.deliver(request, nil, p, ctype, disposition.to_s, fname, etag)
      @performed = true
      @response
    end

    # ---- HTTP Basic authentication -----------------------------------------------------

    def rusp_basic_auth_ok?(rule)
      cred = http_basic_credentials
      return false if cred.nil?
      # Compare digests so neither the length nor the content leaks.
      u = Rusp.secure_compare(Digest::SHA256.hexdigest(cred[0]), Digest::SHA256.hexdigest(rule.name))
      p = Rusp.secure_compare(Digest::SHA256.hexdigest(cred[1]), Digest::SHA256.hexdigest(rule.password))
      u && p
    end

    # [user, password] from an "Authorization: Basic" header, or nil.
    #: () -> Array[String]?
    def http_basic_credentials
      auth = request["authorization"].to_s
      return nil unless auth[0, 6].to_s.downcase == "basic "
      decoded = begin
        Base64.decode64(auth[6..].to_s.strip)
      rescue ArgumentError
        ""
      end
      decoded = decoded.force_encoding(Encoding::UTF_8)
      colon = decoded.index(":")
      return nil if colon.nil?
      [decoded[0, colon].to_s, decoded[(colon + 1)..].to_s]
    end

    # authenticate_with_http_basic { |user, password| User.find_by(...)&.authenticate(password) }
    # Yields the decoded credentials; nil when the request carries none.
    def authenticate_with_http_basic
      cred = http_basic_credentials
      return nil if cred.nil?
      yield cred[0], cred[1]
    end

    def request_http_basic_authentication(realm = "Application", message = nil)
      @response.headers["WWW-Authenticate"] = "Basic realm=\"#{realm.to_s.gsub("\"", "")}\""
      render plain: (message || "HTTP Basic: Access denied.\n").to_s, status: :unauthorized
    end

    def authenticate_or_request_with_http_basic(realm = "Application", message = nil)
      ok = authenticate_with_http_basic { |u, p| yield u, p }
      return ok if ok
      request_http_basic_authentication(realm, message)
      false
    end

    def performed?
      @performed
    end

    def headers
      @response.headers
    end

    # ---- state -------------------------------------------------------------------

    def cookies
      if RUSP_SESSIONS
        c = @cookies
        return c if c
        c = Cookies.new(request, @response)
        @cookies = c
        c
      else
        raise Error, NO_SESSIONS
      end
    end

    def session
      if RUSP_SESSIONS
        s = @session
        return s if s
        s = Session.new(cookies)
        @session = s
        s
      else
        raise Error, NO_SESSIONS
      end
    end

    def flash
      if RUSP_SESSIONS
        f = @flash
        return f if f
        f = Flash.new(session)
        @flash = f
        f
      else
        raise Error, NO_SESSIONS
      end
    end

    def reset_session
      session.clear
    end

    def form_authenticity_token
      t = session.raw("_csrf_token")
      if t.nil?
        t = SecureRandom.urlsafe_base64(32)
        session["_csrf_token"] = t
      end
      t
    end

    NO_SESSIONS = "cookies, session and flash are not in this build: rusp build found no use of them in the app (RUSP_SESSIONS=1 keeps them)"

    def verify_authenticity_token
      raise Error, NO_SESSIONS unless RUSP_SESSIONS
      strategy = APP.csrf_strategy(@controller_path)
      if strategy != "token"
        site = request["sec-fetch-site"]
        if site
          return if site == "same-origin" || site == "none"
          raise InvalidAuthenticityToken, "Cross-origin request refused (Sec-Fetch-Site: #{site})."
        end
        if strategy == "header_only" || strategy == "header"
          origin = request["origin"]
          if origin && Rusp.same_host_url?(origin + "/", request.host.to_s)
            return
          end
          raise InvalidAuthenticityToken, "Can't verify the request's origin (no Sec-Fetch-Site or matching Origin header)."
        end
      end
      expected = session["_csrf_token"].to_s
      # X-XSRF-TOKEN: what axios-based clients send from the XSRF-TOKEN cookie
      given = (params["authenticity_token"] || request["x-csrf-token"] || request["x-xsrf-token"]).to_s
      ok = !expected.empty? && Rusp.secure_compare(given, expected)
      raise InvalidAuthenticityToken, "Can't verify CSRF token authenticity." unless ok
    end

    # ---- helpers (usable in actions and in views) ----------------------------------

    def h(text)
      Rusp.escape_html(text.to_s)
    end

    def raw(text)
      Rusp.raw(text)
    end

    # JSON text made safe to embed in HTML / <script> (ERB::Util.json_escape):
    # < > & and U+2028/U+2029 as \u escapes. (Rusp's own JSON already
    # escapes them; this is for JSON from elsewhere.)
    def json_escape(s)
      Rusp.json_escape(s.to_s)
    end

    # link_to "Edit", edit_post_path(@post), class: "button"
    # link_to "Delete", @post, data: { turbo_method: :delete, turbo_confirm: "Sure?" }
    # method: :delete is data-turbo-method="delete" (Turbo sends that request).
    # link_to(url, class: "x") { "Text" }: a helper's block (its capture) is the text.
    def link_to(text = nil, url = nil, class: nil, method: nil, **attrs, &blk)
      unless blk.nil?
        url = text
        text = Rusp.capture(blk, [])
      end
      href = Rusp.safe_href(url.is_a?(Record) ? Rusp.path_for(url) : url.to_s)
      css = binding.local_variable_get(:class)
      extra = css ? " class=\"#{Rusp.escape_html(css.to_s)}\"" : ""
      m = method.to_s.downcase
      extra += " data-turbo-method=\"#{Rusp.escape_html(m)}\"" unless m.empty? || m == "get"
      extra += Rusp.tag_attributes(attrs) unless attrs.empty?
      Rusp.raw("<a href=\"#{Rusp.escape_html(href)}\"#{extra}>#{Rusp.out(text)}</a>")
    end

    # A one-button form: button_to "Delete", post_path(@post), method: :delete
    # confirm: asks first (with or without Turbo); form: { data: { turbo_confirm: "Sure?" } }
    # and form_class: go on the <form>, the other options on the <button>.
    def button_to(text, url, method: :post, confirm: nil, form: nil, form_class: nil, **attrs)
      href = Rusp.safe_href(url.is_a?(Record) ? Rusp.path_for(url) : url.to_s)
      m = method.to_s.downcase
      override = m == "post" ? "" : "<input type=\"hidden\" name=\"_method\" value=\"#{Rusp.escape_html(m)}\">"
      # The message is a JavaScript string inside an HTML attribute: JSON
      # (quotes, backslashes, < > & escaped), then HTML-escaped. HTML
      # escaping alone let `');alert(1);('` out (the browser decodes &#39;
      # back to ' before running the handler).
      onsubmit = confirm ? " onsubmit=\"return confirm(#{Rusp.escape_html(JSON.generate(confirm.to_s))})\"" : ""
      fc = form_class.nil? ? "button_to" : form_class.to_s
      fa = form.nil? ? "" : Rusp.tag_attributes(form)
      ba = attrs.empty? ? "" : Rusp.tag_attributes(attrs)
      Rusp.raw("<form class=\"#{Rusp.escape_html(fc)}\" method=\"post\" action=\"#{Rusp.escape_html(href)}\"#{fa}#{onsubmit}>#{override}" \
                "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{form_authenticity_token}\">" \
                "<button type=\"submit\"#{ba}>#{Rusp.escape_html(text.to_s)}</button></form>")
    end

    # A per-response nonce for inline <script nonce="..."> / <style>: the
    # response then carries the policy (Rusp.content_security_policy with
    # :nonce) with this nonce in it.
    def content_security_policy_nonce
      n = @csp_nonce
      return n if n
      n = SecureRandom.base64(16)
      @csp_nonce = n
      t = $rusp_csp_nonce_policy
      @response.headers[$rusp_csp_header] = t.gsub("{{nonce}}", "nonce-" + n) unless t.empty?
      n
    end

    def csrf_meta_tags
      Rusp.raw("<meta name=\"csrf-param\" content=\"authenticity_token\"><meta name=\"csrf-token\" content=\"#{form_authenticity_token}\">")
    end

    # <%= notice %> / <%= alert %>: the flash's two messages.
    def notice
      flash.notice
    end

    def alert
      flash.alert
    end

    # The response's CSP nonce for scripts that read it (Turbo, import
    # maps); nothing under a policy without nonces.
    def csp_meta_tag
      return Rusp.raw("") if $rusp_csp_nonce_policy.empty?
      Rusp.raw("<meta name=\"csp-nonce\" content=\"#{Rusp.escape_html(content_security_policy_nonce)}\">")
    end

    # content_tag(:p, "x", class: "note", data: { id: 1 }) / content_tag(:div, class: "box") { ... }
    def content_tag(tag, content = nil, class: nil, **attrs, &blk)
      css = binding.local_variable_get(:class)
      attrs[:class] = css unless css.nil?
      content = Rusp.capture(blk, []) unless blk.nil?
      Rusp.content_tag_html(tag, content, attrs)
    end

    # safe_join([a, tag.span("b")], ", "): each part escaped unless safe, the separator too.
    def safe_join(parts, sep = "")
      Rusp.raw(parts.flatten.map { |x| Rusp.out(x) }.join(Rusp.out(sep)))
    end

    # capture { ... } / capture(item, &block) in a helper: what the block writes, as a SafeString.
    def capture(*args, &blk)
      Rusp.capture(blk, args)
    end

    # <% x = capture do %> in a template (the buffer is the template's).
    def capture_block(__o, *args, &blk)
      $rusp_view_out = __o
      Rusp.capture(blk, args)
    end

    def pluralize(count, singular, plural = nil)
      word = count.to_i == 1 ? singular : (plural || Inflect.pluralize(singular))
      "#{count} #{word}"
    end

    def truncate(text, length: 30, omission: "...")
      s = text.to_s
      s.length > length ? s[0, length - omission.length] + omission : s
    end

    def simple_format(text)
      paras = text.to_s.split(/\n{2,}/).map { |p| "<p>" + Rusp.escape_html(p).gsub("\n", "<br>") + "</p>" }
      Rusp.raw(paras.join("\n"))
    end

    def number_with_delimiter(n)
      n.to_i.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end

    def time_ago_in_words(ts)
      f = Rusp.scan_datetime(ts.to_s, true)
      return "" if f.nil?
      t = Time.utc(f[0], f[1], f[2], f[3], f[4], f[5])
      secs = (Time.now - t).to_i
      if secs < 60 then "less than a minute"
      elsif secs < 3600 then pluralize(secs / 60, "minute")
      elsif secs < 86_400 then pluralize(secs / 3600, "hour")
      else pluralize(secs / 86_400, "day")
      end
    end

    # Route helpers -- posts_path, post_path(@post), edit_post_path(@post),
    # root_url -- are real methods: `rusp build` generates one for every
    # `*_path` / `*_url` name the app's code uses, each a call to these.
    def rusp_route_path(name, args)
      Rusp.named_route_path(name, args)
    end

    def rusp_route_url(name, args)
      "http://#{request.host}#{Rusp.named_route_path(name, args)}"
    end
  end

  # The path of the named route `name` ("post" -> "/posts/:id") filled
  # with `args`. A name no route has is a NameError, as an undefined
  # helper method would be.
  def self.named_route_path(name, args)
    pattern = NAMED_ROUTES[name]
    raise NameError, "undefined route helper #{name}_path / #{name}_url (no route is named #{name.inspect})" if pattern.nil?
    Rusp.fill_route(pattern, args)
  end

  #: (String) -> String
  def self.json_escape(s)
    s.gsub("&", "\\u0026").gsub(">", "\\u003e").gsub("<", "\\u003c").gsub("\u2028", "\\u2028").gsub("\u2029", "\\u2029")
  end

  # An href that cannot run script: javascript:, vbscript: and data: URLs
  # (a user's "website" field rendered with link_to) become "#". Browsers
  # ignore ASCII whitespace and control characters inside the scheme.
  #: (String) -> String
  def self.safe_href(u)
    return u unless u.include?(":")
    t = u.gsub(/[\x00-\x20]/, "").downcase
    return "#" if t.start_with?("javascript:") || t.start_with?("vbscript:") || t.start_with?("data:")
    u
  end

  # Can this be an HTML attribute name? (No whitespace, quotes, <, >, /,
  # = or control bytes: a key taken from user data would add attributes.)
  #: (String) -> bool
  def self.attr_name_ok?(k)
    n = k.bytesize
    return false if n == 0
    i = 0
    while i < n
      c = k.getbyte(i).to_i
      return false if c <= 32 || c == 34 || c == 39 || c == 47 || c == 60 || c == 61 || c == 62 || c == 127
      i += 1
    end
    true
  end

  # Is `url` a path on this site, or an absolute URL whose authority is
  # `host`? Scheme-relative ("//evil.com"), backslash tricks ("/\\evil.com")
  # and other schemes (javascript:) count as other hosts.
  #: (String, String) -> bool
  def self.same_host_url?(url, host)
    # Browsers delete TAB, CR and LF anywhere in a URL (WHATWG), so "/\t/evil"
    # is "//evil"; refuse every control character rather than guess.
    return false if url.match?(/[\x00-\x1f\x7f]/)
    u = url.strip
    return true if u.empty?
    if u.start_with?("/")
      return false if u.start_with?("//") || u.start_with?("/\\")
      return true
    end
    m = u.match(/\A([a-zA-Z][a-zA-Z0-9+.\-]*):\/\/([^\/?#\\]*)/)
    if m
      scheme = m[1].to_s.downcase
      return false unless scheme == "http" || scheme == "https"
      auth = m[2].to_s.downcase
      at = auth.rindex("@")
      auth = auth[(at + 1)..].to_s if at
      return auth == host.downcase && !host.empty?
    end
    # A relative path ("edit") or anything with a scheme but no authority.
    !u.match?(/\A[a-zA-Z][a-zA-Z0-9+.\-]*:/)
  end

  # A Record's cache key: "Post/5-2026-12-22 10:00:00.123456".
  def self.record_cache_key(record)
    "#{record.class.name}/#{record.to_param}-#{record.cache_version}"
  end

  # What an ETag is made of: records by record_cache_key, lists (and
  # relations) item by item, anything else as text.
  #: (untyped) -> String
  def self.etag_source(x)
    if x.is_a?(Record)
      Rusp.record_cache_key(x)
    elsif x.is_a?(String)
      x
    elsif Rusp.collection?(x)
      out = +"["
      x.each { |i| out << Rusp.etag_source(i) << "," }
      out << "]"
      out
    else
      x.to_s
    end
  end

  # The newest updated_at of a record or a list of them (nil without one).
  def self.newest_updated_at(x)
    if x.is_a?(Record)
      u = x.read_attribute("updated_at")
      return u.nil? ? nil : u.to_s
    end
    return nil unless Rusp.collection?(x)
    best = ""
    x.each do |i|
      next unless i.is_a?(Record)
      u = i.read_attribute("updated_at").to_s
      best = u if u > best
    end
    best.empty? ? nil : best
  end

  #: (String) -> String
  def self.weak_etag(source)
    "W/\"" + Digest::MD5.hexdigest(source) + "\""
  end

  # A Time, or a database timestamp ("2026-12-22 10:00:00", UTC), as UTC.
  def self.to_utc_time(v)
    s = v.to_s
    m = s.match(/(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)(?:\.\d+)?\s*(Z|UTC|[+-]\d\d:?\d\d)?/)
    return nil if m.nil?
    t = Time.utc(m[1].to_i, m[2].to_i, m[3].to_i, m[4].to_i, m[5].to_i, m[6].to_i)
    off = m[7].to_s
    if off.start_with?("+") || off.start_with?("-")
      digits = off.delete(":")
      secs = digits[1, 2].to_s.to_i * 3600 + digits[3, 2].to_s.to_i * 60
      t = off.start_with?("+") ? t - secs : t + secs
    end
    t
  end

  # :json -> "application/json; charset=utf-8"; a full type passes through.
  #: (String) -> String
  def self.content_type_for(type)
    return type if type.include?("/")
    case type
    when "json" then CT_JSON
    when "html" then CT_HTML
    when "text" then CT_PLAIN
    when "csv" then "text/csv; charset=utf-8"
    when "xml" then "application/xml"
    when "pdf" then "application/pdf"
    else Rusp.mime_type("x." + type)
    end
  end

  # "/posts/:post_id/comments/:id" + [post, comment] -> "/posts/1/comments/7"
  # A trailing Hash: its keys fill the
  # segments of their name (post_path(id: 5)), format: and anchor: add
  # ".json" and "#x", and the rest are the query string
  # (edit_password_url(token: t) -> ...?token=t).
  def self.fill_route(pattern, args)
    opts = args.last.is_a?(Hash) ? args.last : nil
    pos = opts.nil? ? args : args[0, args.size - 1]
    used = [""].first(0)
    i = 0
    segs = pattern.split("/").map do |seg|
      if seg.start_with?(":") || seg.start_with?("*")
        name = seg[1..].to_s
        v = nil
        hit = false
        # (the Hash's keys by name: a Symbol's name is its String, no to_sym)
        opts.each { |k, x| (v = x; hit = true) if !hit && (k.is_a?(Symbol) ? k.name : k.to_s) == name } unless opts.nil?
        if hit
          used << name
        else
          v = pos[i]
          i += 1
        end
        v.is_a?(Record) ? v.to_param : Params.escape(v.to_s)
      else
        seg
      end
    end
    p = segs.join("/")
    p = "/" if p.empty?
    return p if opts.nil?
    fmt = ""
    anchor = ""
    q = [""].first(0)
    opts.each do |k, v|
      ks = k.to_s
      next if used.include?(ks) || v.nil?
      if ks == "format"
        fmt = "." + v.to_s
      elsif ks == "anchor"
        anchor = "#" + v.to_s
      elsif v.is_a?(Array)
        v.each { |x| q << Params.escape(ks) + "%5B%5D=" + Params.escape(x.to_s) }
      else
        q << Params.escape(ks) + "=" + Params.escape(v.is_a?(Record) ? v.to_param.to_s : v.to_s)
      end
    end
    p + fmt + (q.empty? ? "" : "?" + q.join("&")) + anchor
  end

  # A record's canonical path: Post 5 -> /posts/5
  def self.path_for(record)
    "/" + record.class.table_name.to_s + "/" + record.to_param.to_s
  end

  # ERB::Util.h: & < > " ' escaped; s itself when nothing needs it. A
  # String goes through the C scanner (Escape.html); no regexp here, so
  # the method needs no match-state frame.
  def self.escape_html(s)
    return Escape.html(s) if s.is_a?(String)
    Rusp.escape_html_other(s)
  end

  # Anything else with match? and gsub (as before: a Symbol without
  # specials comes back as it is).
  def self.escape_html_other(s)
    return s unless s.match?(/[&<>"']/)
    s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;").gsub("'", "&#39;")
  end
end
