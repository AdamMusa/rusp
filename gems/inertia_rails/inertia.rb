# Inertia (https://inertiajs.com), server side: controllers pick a page
# component and its props, the official client adapters (@inertiajs/react,
# @inertiajs/vue3, @inertiajs/svelte) render it. Routing, sessions,
# validation and authorization stay in Rusp. Loaded by its
# integration.rusp when the app's Gemfile names gem "inertia_rails".
#
#   class DashboardController < ApplicationController
#     def show
#       render inertia: "Dashboard", props: { user: current_user.name, stats: -> { Stats.compute } }
#     end
#   end
#
# The protocol (https://inertiajs.com/the-protocol):
# * a first visit gets the HTML shell: the app's layout around
#   <script data-page="app" type="application/json">{page}</script> and
#   <div id="app" data-page="{page}"></div> (the script element is what
#   the 3.x adapters read, the attribute what 1.x/2.x read; Rusp.inertia
#   initial_page: :script / :attribute keeps one);
# * a visit made by the client (X-Inertia: true) gets the page object as
#   JSON: {"component","props","url","version","flash","encryptHistory",
#   "clearHistory"} with X-Inertia: true and Vary: X-Inertia;
# * the asset version (the frontend build's digest, Rusp.asset_version,
#   or Rusp.inertia version: "...") travels in X-Inertia-Version: a GET
#   whose version is stale gets 409 with X-Inertia-Location, and the
#   client reloads (InertiaMiddleware below);
# * partial reloads (X-Inertia-Partial-Component/-Data/-Except) send only
#   the props asked for; a lambda prop is evaluated only when sent;
#   inertia_optional { } props only when asked for; inertia_always(v)
#   props even when not asked for;
# * a redirect answering a PUT, PATCH or DELETE is a 303;
# * validation errors: `redirect_to path, inertia: { errors: record.errors }`
#   (each attribute's messages, as an Array) or inertia_errors(...) (each
#   attribute's first message) before a redirect; the next page has them
#   in props.errors (under X-Inertia-Error-Bag's name when the client sends
#   one);
# * history: `redirect_to path, inertia: { clear_history: true }` makes the
#   next page clear the client's history; encryptHistory comes from
#   InertiaRails.configure { |c| c.encrypt_history = true } or
#   `render inertia: ..., encrypt_history: true`;
# * CSRF: the token is also set as the XSRF-TOKEN cookie, which the
#   adapters send back as X-XSRF-TOKEN.
#
# The build rewrites `render inertia: ...` to render_inertia (render's own
# keywords stay untouched), `inertia_share do ... end` in a controller
# class to its rusp_inertia_shared method, and the one-line
# `inertia: { errors: x }` / `inertia: { clear_history: x }` options of
# redirect_to to typed keywords: the `rewrite` lines of integration.rusp.
module Rusp
  $rusp_inertia = true
  $rusp_inertia_version = ""
  $rusp_inertia_layout = ""
  $rusp_inertia_root = "app"
  $rusp_inertia_encrypt = false
  # 0: script element and data-page attribute, 1: script only, 2: attribute only
  $rusp_inertia_initial = 0

  # Static shared props (`inertia_share key: value` in a controller class),
  # JSON-encoded once when the class loads.
  INERTIA_SHARED_CLASSES = [""]
  INERTIA_SHARED_CLASSES.pop
  INERTIA_SHARED_KEYS = [""]
  INERTIA_SHARED_KEYS.pop
  INERTIA_SHARED_JSON = [""]
  INERTIA_SHARED_JSON.pop

  # config/app.rb:
  #   Rusp.inertia version: "2026-12-24", layout: "inertia", root: "app", initial_page: :script, encrypt_history: true
  def self.inertia(version: nil, layout: nil, root: nil, initial_page: nil, encrypt_history: nil)
    $rusp_inertia_version = version.to_s unless version.nil?
    $rusp_inertia_layout = layout.to_s unless layout.nil?
    $rusp_inertia_root = root.to_s unless root.nil?
    $rusp_inertia_encrypt = encrypt_history ? true : false unless encrypt_history.nil?
    unless initial_page.nil?
      ip = initial_page.to_s
      $rusp_inertia_initial = ip == "script" ? 1 : (ip == "attribute" ? 2 : 0)
    end
    nil
  end

  # The current asset version: RUSP_INERTIA_VERSION, else the one the app
  # chose, else the frontend build's (Rusp.asset_version).
  #: () -> String
  def self.inertia_version
    e = ENV["RUSP_INERTIA_VERSION"].to_s
    return e unless e.empty?
    $rusp_inertia_version.empty? ? Rusp.asset_version : $rusp_inertia_version
  end

  # A client visit (GET with X-Inertia) made with another asset version
  # gets 409 and X-Inertia-Location, so the client does a full page load.
  #: (Rusp::Request) -> Rusp::Response?
  def self.inertia_conflict(request)
    return nil unless request.get?
    return nil if request["x-inertia"].nil?
    have = request["x-inertia-version"]
    want = Rusp.inertia_version
    return nil if have.nil? || want.empty? || have == want
    r = Response.new
    r.status = 409
    r.headers["X-Inertia-Location"] = request.target
    r.content_type = ""
    r.body = ""
    r
  end

  # The asset-version check, before routing (Rusp.use).
  class InertiaMiddleware < Middleware
    #: (Rusp::Request) -> Rusp::Response?
    def before(request)
      Rusp.inertia_conflict(request)
    end
  end

  # A prop sent only when a partial reload asks for it (kind 0), or one
  # sent on every partial reload (kind 1).
  class InertiaProp
    attr_reader :kind

    def initialize(kind, value, block)
      @kind = kind
      @value = value
      @block = block
    end

    def resolve
      b = @block
      b.nil? ? @value : b.call
    end
  end

  class Controller
    # The protocol's redirects: a 302 answering a PUT, PATCH or DELETE
    # client visit becomes a 303, so the client follows it with a GET.
    # (Rusp::Controller#rusp_finalize, with this added.)
    def rusp_finalize
      r = @response
      if r.status == 302 && !@request["x-inertia"].nil? && (@request.put? || @request.patch? || @request.delete?)
        r.status = 303
      end
      fl = @flash
      fl.commit if fl
      se = @session
      se.commit if se
    end

    # redirect_to with the Inertia options:
    #   redirect_to edit_post_path(@post), inertia: { errors: @post.errors }
    #   redirect_to root_path, inertia: { clear_history: true }
    # The build turns a one-line `inertia: { errors: x }` into
    # inertia_errors: x and `inertia: { clear_history: x }` into
    # inertia_clear_history: x (integration.rusp); for both at once, call
    # inertia_errors(x) before redirect_to(..., inertia: { clear_history: true }).
    def redirect_to(url, status: :found, notice: nil, alert: nil, allow_other_host: false,
                    inertia_errors: nil, inertia_clear_history: nil)
      rusp_inertia_redirect_errors(inertia_errors) unless inertia_errors.nil?
      session["_inertia_clear_history"] = "1" if inertia_clear_history
      rusp_redirect(url, status, notice, alert, allow_other_host)
    end

    def self.inertia_share(**props)
      n = name.to_s
      props.each do |k, v|
        INERTIA_SHARED_CLASSES << n
        INERTIA_SHARED_KEYS << k.to_s
        INERTIA_SHARED_JSON << JSON.generate(v)
      end
      nil
    end

    # Shared props evaluated per request: `inertia_share do { ... } end`
    # in a controller class becomes this method (rusp build); a
    # subclass's block replaces its parent's.
    def rusp_inertia_shared
      nil
    end

    # inertia_optional { expensive } -- only on a partial reload that names it
    def inertia_optional(&block)
      InertiaProp.new(0, nil, block)
    end

    def inertia_lazy(&block)
      InertiaProp.new(0, nil, block)
    end

    # inertia_always(value) -- also on partial reloads that do not name it
    def inertia_always(value)
      InertiaProp.new(1, value, nil)
    end

    def inertia_request?
      !request["x-inertia"].nil?
    end

    # Errors for the next Inertia page (props.errors), kept in the session
    # across the redirect: a Hash ({ title: "can't be blank" }) or a
    # record's errors (the first message of each attribute).
    def inertia_errors(errors)
      session["_inertia_errors"] = rusp_inertia_errors_json(errors, false)
      nil
    end

    # An external redirect (another site, or a non-Inertia page of this
    # one): 409 with X-Inertia-Location for a client visit, a plain
    # redirect otherwise.
    def inertia_location(url)
      u = url.to_s
      return redirect_to(u, allow_other_host: true) unless inertia_request?
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      @response.status = 409
      @response.body = ""
      @response.content_type = ""
      @response.headers["X-Inertia-Location"] = u
      @performed = true
      @response
    end

    # `render inertia: "Component", props: {...}` (rusp build rewrites
    # render's call to this).
    def render_inertia(inertia: nil, props: nil, status: 200, layout: nil, encrypt_history: nil, clear_history: nil)
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      component = inertia.to_s
      enc = encrypt_history.nil? ? $rusp_inertia_encrypt : (encrypt_history ? true : false)
      clear = clear_history ? true : false
      unless session["_inertia_clear_history"].nil?
        session.delete("_inertia_clear_history")
        clear = true
      end
      page = rusp_inertia_page(component, props, enc, clear)
      r = @response
      r.status = Response.code_for(status)
      r.headers["Vary"] = "X-Inertia"
      rusp_inertia_xsrf_cookie
      if inertia_request?
        r.headers["X-Inertia"] = "true"
        r.body = page
        r.content_type = "application/json; charset=utf-8"
      else
        root = $rusp_inertia_root
        html = +""
        if $rusp_inertia_initial != 2
          html << "<script data-page=\"" << Rusp.escape_html(root) << "\" type=\"application/json\">" << page.gsub("</", "<\\/") << "</script>\n"
        end
        html << "<div id=\"" << Rusp.escape_html(root) << "\""
        html << " data-page=\"" << Rusp.escape_html(page) << "\"" if $rusp_inertia_initial != 1
        html << "></div>"
        lname = layout.nil? ? ($rusp_inertia_layout.empty? ? current_layout : $rusp_inertia_layout) : layout.to_s
        out = html
        if !lname.empty? && rusp_layout?(lname)
          @rendering_view = true
          out = +""
          rusp_layout(lname, out, html)
          @rendering_view = false
        end
        r.body = out
        r.content_type = "text/html; charset=utf-8"
      end
      @performed = true
      r
    end

    private

    # redirect_to's inertia: { errors: ... }: a record's errors as each
    # attribute's messages (an Array), a Hash as it is.
    def rusp_inertia_redirect_errors(errors)
      session["_inertia_errors"] = rusp_inertia_errors_json(errors, true)
    end

    # The errors as a JSON object: a Hash's values as they are (an Array
    # as its first item unless `arrays`), a record's errors by attribute
    # (all messages when `arrays`, else the first).
    def rusp_inertia_errors_json(errors, arrays)
      out = +"{"
      first = true
      if errors.is_a?(Hash)
        errors.each do |k, v|
          out << "," unless first
          first = false
          JSON.string_into(out, k.to_s)
          out << ":"
          if v.is_a?(Array)
            if arrays
              out << "["
              v.each_with_index do |x, i|
                out << "," if i > 0
                JSON.string_into(out, x.to_s)
              end
              out << "]"
            else
              JSON.string_into(out, v.first.to_s)
            end
          else
            JSON.string_into(out, v.to_s)
          end
        end
      else
        errors.attribute_names.each do |a|
          msgs = errors[a]
          next if msgs.empty?
          out << "," unless first
          first = false
          JSON.string_into(out, a.to_s)
          out << ":"
          if arrays
            out << "["
            msgs.each_with_index do |x, i|
              out << "," if i > 0
              JSON.string_into(out, x.to_s)
            end
            out << "]"
          else
            JSON.string_into(out, msgs.first.to_s)
          end
        end
      end
      out << "}"
      out
    end

    # The adapters read the XSRF-TOKEN cookie and send it back as
    # X-XSRF-TOKEN (verify_authenticity_token accepts that header).
    def rusp_inertia_xsrf_cookie
      return unless rusp_csrf_protected?
      t = form_authenticity_token
      return if cookies["XSRF-TOKEN"] == t
      cookies.set("XSRF-TOKEN", t, httponly: false)
    end

    # protect_from_forgery on this class or the nearest ancestor that says.
    def rusp_csrf_protected?
      c = self.class
      while c
        v = CSRF_PROTECTED[c.name.to_s]
        return v == true unless v.nil?
        c = c.superclass
      end
      false
    end

    # "a, b" -> ["a", "b"]
    def rusp_inertia_list(v)
      out = [""]
      out.pop
      return out if v.nil?
      v.split(",").each do |x|
        s = x.strip
        out << s unless s.empty?
      end
      out
    end

    # The page object as JSON.
    def rusp_inertia_page(component, props, encrypt, clear)
      partial = inertia_request? && request["x-inertia-partial-component"].to_s == component
      only = partial ? rusp_inertia_list(request["x-inertia-partial-data"]) : rusp_inertia_list(nil)
      except = partial ? rusp_inertia_list(request["x-inertia-partial-except"]) : rusp_inertia_list(nil)
      out = +"{\"component\":"
      JSON.string_into(out, component)
      out << ",\"props\":{"
      n = 0
      # errors: always there (the adapters' useForm reads it)
      if rusp_inertia_wanted?("errors", partial, only, except, true)
        errs = session["_inertia_errors"]
        session.delete("_inertia_errors") unless errs.nil?
        bag = request["x-inertia-error-bag"].to_s
        out << "\"errors\":"
        if bag.empty?
          out << (errs.nil? ? "{}" : errs.to_s)
        else
          out << "{"
          JSON.string_into(out, bag)
          out << ":" << (errs.nil? ? "{}" : errs.to_s) << "}"
        end
        n += 1
      end
      # static shared props, ancestors first (a later key wins in JSON.parse)
      chain = [""]
      chain.pop
      c = self.class
      while c
        chain.unshift(c.name.to_s)
        c = c.superclass
      end
      chain.each do |cn|
        i = 0
        while i < INERTIA_SHARED_CLASSES.size
          if INERTIA_SHARED_CLASSES[i] == cn && rusp_inertia_wanted?(INERTIA_SHARED_KEYS[i], partial, only, except, false)
            out << "," if n > 0
            JSON.string_into(out, INERTIA_SHARED_KEYS[i])
            out << ":" << INERTIA_SHARED_JSON[i]
            n += 1
          end
          i += 1
        end
      end
      shared = rusp_inertia_shared
      n = rusp_inertia_props_into(out, shared, partial, only, except, n) unless shared.nil?
      rusp_inertia_props_into(out, props, partial, only, except, n) unless props.nil?
      out << "},\"url\":"
      JSON.string_into(out, request.target)
      out << ",\"version\":"
      JSON.string_into(out, Rusp.inertia_version)
      out << ",\"flash\":{"
      fi = 0
      flash.each do |k, v|
        out << "," if fi > 0
        JSON.string_into(out, k.to_s)
        out << ":"
        JSON.string_into(out, v.to_s)
        fi += 1
      end
      out << "},\"encryptHistory\":" << (encrypt ? "true" : "false")
      out << ",\"clearHistory\":" << (clear ? "true" : "false") << "}"
      out
    end

    def rusp_inertia_wanted?(key, partial, only, except, always)
      return true unless partial
      return false if except.include?(key)
      always || only.empty? || only.include?(key)
    end

    # Appends `props`' entries that this request wants; answers the count.
    def rusp_inertia_props_into(out, props, partial, only, except, n)
      props.each do |k, v|
        key = k.to_s
        if v.is_a?(InertiaProp)
          if v.kind == 0
            next unless partial && only.include?(key) && !except.include?(key)
          else
            next if partial && except.include?(key)
          end
          out << "," if n > 0
          JSON.string_into(out, key)
          out << ":"
          JSON.value_into(out, v.resolve, 1)
          n += 1
          next
        end
        next unless rusp_inertia_wanted?(key, partial, only, except, false)
        out << "," if n > 0
        JSON.string_into(out, key)
        out << ":"
        if v.is_a?(Proc)
          JSON.value_into(out, v.call, 1)
        else
          JSON.value_into(out, v, 1)
        end
        n += 1
      end
      n
    end
  end

  Rusp.use(InertiaMiddleware.new)
end
