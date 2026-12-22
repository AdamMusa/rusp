module Facet
  class Error < StandardError; end
  class NotFound < Error; end
  class RecordNotFound < NotFound; end
  class BadRequest < Error; end
  class ParameterMissing < BadRequest; end
  class Unauthorized < Error; end
  class Forbidden < Error; end
  class DoubleRenderError < Error; end

  # A callback declared in a controller body (before_action and friends).
  # Declarations are recorded here and resolved per route at boot, so a
  # request only walks a short Array of method names.
  class Callback
    attr_reader :owner, :kind, :name, :only, :except

    def initialize(owner, kind, name, only, except)
      @owner = owner
      @kind = kind
      @name = name
      @only = only
      @except = except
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

  class Controller
    attr_reader :request, :params, :response, :action_name

    # ---- class-level DSL ---------------------------------------------------

    def self.before_action(*names, only: nil, except: nil)
      names.each { |n| CALLBACKS << Callback.new(self.name, "before", n.to_s, Controller.names(only), Controller.names(except)) }
    end

    def self.after_action(*names, only: nil, except: nil)
      names.each { |n| CALLBACKS << Callback.new(self.name, "after", n.to_s, Controller.names(only), Controller.names(except)) }
    end

    def self.skip_before_action(*names, only: nil, except: nil)
      names.each { |n| CALLBACKS << Callback.new(self.name, "skip", n.to_s, Controller.names(only), Controller.names(except)) }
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

    def self.skip_forgery_protection
      CSRF_PROTECTED[self.name.to_s] = false
    end

    # Builds a controller for one request. Called on the route's class as a
    # class method, which Spinel dispatches by class id; a bare
    # `klass.new` on a class held in a variable would first test it against
    # every builtin class that could also flow there.
    def self.facet_build
      new
    end

    def self.names(list)
      list.nil? ? [] : list.map(&:to_s)
    end

    # ---- per-request entry point (called by the server) --------------------

    #: (Facet::Request, Facet::Params, Facet::Route) -> Facet::Response
    def facet_process(request, params, route)
      @request = request
      @params = params
      @response = Response.new
      @performed = false
      @action_name = route.action
      @controller_path = route.controller_path
      @route = route
      @cookies = nil
      @session = nil
      @flash = nil
      begin
        verify_authenticity_token if route.csrf && !request.get? && !request.head?
        if !route.rate_limits.empty? && facet_rate_limited?(route)
          facet_finalize
          return @response
        end
        route.before.each do |cb|
          send(cb)
          if @performed # a before_action that renders halts the chain
            facet_finalize
            return @response
          end
        end
        send(route.action_sym)
        route.after.each { |cb| send(cb) }
        unless @performed
          # Implicit render, as in Rails: posts#index renders posts/index.
          if VIEWS.key?(@controller_path + "/" + @action_name)
            render(@action_name)
          else
            head(:no_content)
          end
        end
      rescue => e
        rule = route.rescues.find { |r| e.is_a?(r.klass) }
        raise e if rule.nil?
        @response = Response.new
        @performed = false
        send(rule.handler, e)
        head(:internal_server_error) unless @performed
      end
      facet_finalize
      @response
    end

    def facet_finalize
      fl = @flash
      fl.commit if fl
      se = @session
      se.commit if se
    end

    # ---- rendering -----------------------------------------------------------

    # render :new, status: :unprocessable_entity
    # render "posts/show" / render json: {...} / render plain: "..." / render html: "..."
    # In a view: render "posts/post", post: p / render partial: "x", collection: list
    def render(template = nil, json: nil, plain: nil, html: nil, body: nil, status: 200, content_type: nil,
               location: nil, layout: nil, partial: nil, collection: nil, locals: nil, object: nil, **rest)
      unless partial.nil? && (template.nil? || template.is_a?(Symbol) || rest.empty?) && !@rendering_view
        return render_partial_value((partial || template).to_s, collection, locals, object, rest)
      end
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      r = @response
      r.status = Response.code_for(status)
      if !json.nil?
        r.body = json.is_a?(String) ? json : JSON.generate(json)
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
      else
        name = (template || @action_name).to_s
        name = @controller_path + "/" + name unless name.include?("/")
        r.body = render_template(name, layout)
        r.content_type = "text/html; charset=utf-8"
      end
      r.content_type = content_type.to_s unless content_type.nil?
      r.headers["Location"] = location.to_s unless location.nil?
      @performed = true
      r
    end

    def render_template(name, layout)
      sym = VIEWS[name]
      raise Error, "missing template #{name} (looked for app/views/#{name}.html.erb)" if sym.nil?
      content = +""
      @rendering_view = true
      send(sym, content)
      lname = layout.nil? ? current_layout : (layout == false ? "" : layout.to_s)
      lsym = lname.empty? ? nil : LAYOUTS[lname]
      out = content
      if lsym
        out = +""
        send(lsym, out, content)
      end
      @rendering_view = false
      out
    end

    def current_layout
      c = self.class
      while c
        d = LAYOUT_DECLS[c.name.to_s]
        return d if d
        c = c.superclass
      end
      LAYOUTS.key?("application") ? "application" : ""
    end

    def render_partial_value(name, collection, locals, object, rest)
      full = name.include?("/") ? name : @controller_path + "/" + name
      sym = PARTIALS[full]
      raise Error, "missing partial #{full} (app/views/<dir>/_<name>.html.erb)" if sym.nil?
      out = +""
      if collection
        collection.each { |item| send(sym, out, item) }
      else
        obj = object
        obj = locals.values.first if obj.nil? && locals && !locals.empty?
        obj = rest.values.first if obj.nil? && !rest.empty?
        send(sym, out, obj)
      end
      SafeString.new(out)
    end

    def head(status, location: nil)
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      @response.status = Response.code_for(status)
      @response.body = ""
      @response.content_type = ""
      @response.headers["Location"] = location.to_s unless location.nil?
      @performed = true
      @response
    end

    # redirect_to posts_path, notice: "Saved"
    def redirect_to(url, status: :found, notice: nil, alert: nil)
      flash[:notice] = notice unless notice.nil?
      flash[:alert] = alert unless alert.nil?
      target = url.is_a?(Record) ? Facet.path_for(url) : url.to_s
      head(status, location: target)
    end

    def redirect_back(fallback_location: "/", **opts)
      redirect_to(request["referer"] || fallback_location, **opts)
    end

    def performed?
      @performed
    end

    def headers
      @response.headers
    end

    # ---- state -------------------------------------------------------------------

    def cookies
      c = @cookies
      return c if c
      c = Cookies.new(@request, @response)
      @cookies = c
      c
    end

    def session
      s = @session
      return s if s
      s = Session.new(cookies)
      @session = s
      s
    end

    def flash
      f = @flash
      return f if f
      f = Flash.new(session)
      @flash = f
      f
    end

    def reset_session
      session.clear
    end

    def form_authenticity_token
      t = session["_csrf_token"]
      if t.nil?
        t = SecureRandom.urlsafe_base64(32)
        session["_csrf_token"] = t
      end
      t
    end

    def verify_authenticity_token
      expected = session["_csrf_token"].to_s
      given = (params["authenticity_token"] || request["x-csrf-token"]).to_s
      ok = !expected.empty? && Facet.secure_compare(given, expected)
      raise InvalidAuthenticityToken, "Can't verify CSRF token authenticity." unless ok
    end

    # ---- helpers (usable in actions and in views) ----------------------------------

    def h(text)
      Facet.escape_html(text.to_s)
    end

    def raw(text)
      Facet.raw(text)
    end

    def link_to(text, url, class: nil, method: nil, **attrs)
      href = url.is_a?(Record) ? Facet.path_for(url) : url.to_s
      css = binding.local_variable_get(:class)
      extra = css ? " class=\"#{Facet.escape_html(css.to_s)}\"" : ""
      attrs.each { |k, v| extra += " #{k.to_s.tr("_", "-")}=\"#{Facet.escape_html(v.to_s)}\"" }
      Facet.raw("<a href=\"#{Facet.escape_html(href)}\"#{extra}>#{Facet.out(text)}</a>")
    end

    # A one-button form: button_to "Delete", post_path(@post), method: :delete
    def button_to(text, url, method: :post, confirm: nil)
      href = url.is_a?(Record) ? Facet.path_for(url) : url.to_s
      m = method.to_s.downcase
      override = m == "post" ? "" : "<input type=\"hidden\" name=\"_method\" value=\"#{m}\">"
      onsubmit = confirm ? " onsubmit=\"return confirm('#{Facet.escape_html(confirm.to_s)}')\"" : ""
      Facet.raw("<form class=\"button_to\" method=\"post\" action=\"#{Facet.escape_html(href)}\"#{onsubmit}>#{override}" \
                "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{form_authenticity_token}\">" \
                "<button type=\"submit\">#{Facet.escape_html(text.to_s)}</button></form>")
    end

    # <%= form_with model: @post do |f| %> ... <% end %>
    # (the template compiler passes the output buffer as the first argument)
    def form_with(__o, model: nil, url: nil, method: nil, scope: nil)
      target = url
      verb = method
      if model
        target ||= model.persisted? ? Facet.path_for(model) : "/" + model.class.table_name.to_s
        verb ||= model.persisted? ? :patch : :post
      end
      verb ||= :post
      m = verb.to_s.downcase
      __o << "<form method=\"#{m == "get" ? "get" : "post"}\" action=\"#{Facet.escape_html(target.to_s)}\">"
      __o << "<input type=\"hidden\" name=\"_method\" value=\"#{m}\">" unless m == "get" || m == "post"
      __o << "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{form_authenticity_token}\">" unless m == "get"
      sc = scope ? scope.to_s : (model ? Record.underscore(model.class.name.to_s.split("::").last.to_s) : "")
      yield FormBuilder.new(self, model, sc)
      __o << "</form>"
      ""
    end

    def csrf_meta_tags
      Facet.raw("<meta name=\"csrf-param\" content=\"authenticity_token\"><meta name=\"csrf-token\" content=\"#{form_authenticity_token}\">")
    end

    def stylesheet_link_tag(name)
      Facet.raw("<link rel=\"stylesheet\" href=\"/#{Facet.escape_html(name.to_s)}.css\">")
    end

    def javascript_include_tag(name)
      Facet.raw("<script src=\"/#{Facet.escape_html(name.to_s)}.js\" defer></script>")
    end

    def image_tag(src, alt: "")
      Facet.raw("<img src=\"/#{Facet.escape_html(src.to_s.delete_prefix("/"))}\" alt=\"#{Facet.escape_html(alt.to_s)}\">")
    end

    def content_tag(tag, content, class: nil)
      css = binding.local_variable_get(:class)
      attr = css ? " class=\"#{Facet.escape_html(css.to_s)}\"" : ""
      Facet.raw("<#{tag}#{attr}>#{Facet.out(content)}</#{tag}>")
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
      paras = text.to_s.split(/\n{2,}/).map { |p| "<p>" + Facet.escape_html(p).gsub("\n", "<br>") + "</p>" }
      Facet.raw(paras.join("\n"))
    end

    def number_with_delimiter(n)
      n.to_i.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
    end

    def time_ago_in_words(ts)
      m = ts.to_s.match(/(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d):(\d\d)/)
      return "" unless m
      t = Time.utc(m[1].to_i, m[2].to_i, m[3].to_i, m[4].to_i, m[5].to_i, m[6].to_i)
      secs = (Time.now - t).to_i
      if secs < 60 then "less than a minute"
      elsif secs < 3600 then pluralize(secs / 60, "minute")
      elsif secs < 86_400 then pluralize(secs / 3600, "hour")
      else pluralize(secs / 86_400, "day")
      end
    end

    # posts_path, post_path(@post), edit_post_path(@post), new_post_path, root_path
    def method_missing(name, *args)
      n = name.to_s
      if n.end_with?("_path") || n.end_with?("_url")
        base = n.end_with?("_path") ? n[0, n.length - 5] : n[0, n.length - 4]
        pattern = NAMED_ROUTES[base]
        if pattern
          path = Facet.fill_route(pattern, args)
          return n.end_with?("_url") ? "http://#{request.host}#{path}" : path
        end
      end
      super
    end

    def respond_to_missing?(name, include_private = false)
      n = name.to_s
      ((n.end_with?("_path") || n.end_with?("_url")) && NAMED_ROUTES.key?(n.sub(/_(path|url)\z/, ""))) || super
    end
  end

  # "/posts/:post_id/comments/:id" + [post, comment] -> "/posts/1/comments/7"
  def self.fill_route(pattern, args)
    i = 0
    segs = pattern.split("/").map do |seg|
      if seg.start_with?(":") || seg.start_with?("*")
        v = args[i]
        i += 1
        v.is_a?(Record) ? v.to_param : Params.escape(v.to_s)
      else
        seg
      end
    end
    p = segs.join("/")
    p.empty? ? "/" : p
  end

  # A record's canonical path: Post 5 -> /posts/5
  def self.path_for(record)
    "/" + record.class.table_name.to_s + "/" + record.to_param.to_s
  end

  def self.escape_html(s)
    return s unless s.match?(/[&<>"']/)
    s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;").gsub("\"", "&quot;").gsub("'", "&#39;")
  end
end
