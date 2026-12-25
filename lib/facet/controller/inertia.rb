# Inertia (https://inertiajs.com), server side: controllers pick a page
# component and its props, the official client adapters (@inertiajs/react,
# @inertiajs/vue3, @inertiajs/svelte) render it. Routing, sessions,
# validation and authorization stay in Facet.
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
#   the 3.x adapters read, the attribute what 1.x/2.x read; Facet.inertia
#   initial_page: :script / :attribute keeps one);
# * a visit made by the client (X-Inertia: true) gets the page object as
#   JSON: {"component","props","url","version","flash"} with X-Inertia: true
#   and Vary: X-Inertia;
# * the asset version (the build's manifest digest, or Facet.inertia
#   version: "...") travels in X-Inertia-Version: a GET whose version is
#   stale gets 409 with X-Inertia-Location, and the client reloads;
# * partial reloads (X-Inertia-Partial-Component/-Data/-Except) send only
#   the props asked for; a lambda prop is evaluated only when sent;
#   inertia_optional { } props only when asked for; inertia_always(v)
#   props even when not asked for;
# * a redirect answering a PUT, PATCH or DELETE is a 303 (Controller#redirect_to);
# * validation errors: inertia_errors(...) before a redirect; the next
#   page has them in props.errors (under X-Inertia-Error-Bag's name when
#   the client sends one);
# * CSRF: the token is also set as the XSRF-TOKEN cookie, which the
#   adapters send back as X-XSRF-TOKEN.
#
# `render inertia: ...` is rewritten by `facet build` to render_inertia
# (render's own keywords stay untouched); `inertia_share do ... end` in a
# controller class becomes its facet_inertia_shared method.
module Facet
  $facet_inertia = true
  $facet_inertia_version = ""
  $facet_inertia_layout = ""
  $facet_inertia_root = "app"
  # 0: script element and data-page attribute, 1: script only, 2: attribute only
  $facet_inertia_initial = 0

  # Static shared props (`inertia_share key: value` in a controller class),
  # JSON-encoded once when the class loads.
  INERTIA_SHARED_CLASSES = [""]
  INERTIA_SHARED_CLASSES.pop
  INERTIA_SHARED_KEYS = [""]
  INERTIA_SHARED_KEYS.pop
  INERTIA_SHARED_JSON = [""]
  INERTIA_SHARED_JSON.pop

  # config/app.rb:
  #   Facet.inertia version: "2026-12-24", layout: "inertia", root: "app", initial_page: :script
  def self.inertia(version: nil, layout: nil, root: nil, initial_page: nil)
    $facet_inertia_version = version.to_s unless version.nil?
    $facet_inertia_layout = layout.to_s unless layout.nil?
    $facet_inertia_root = root.to_s unless root.nil?
    unless initial_page.nil?
      ip = initial_page.to_s
      $facet_inertia_initial = ip == "script" ? 1 : (ip == "attribute" ? 2 : 0)
    end
    nil
  end

  # The current asset version (FACET_INERTIA_VERSION overrides).
  #: () -> String
  def self.inertia_version
    e = ENV["FACET_INERTIA_VERSION"].to_s
    e.empty? ? $facet_inertia_version : e
  end

  # Set by `facet build` from the frontend's manifest, unless the app chose one.
  #: (String) -> void
  def self.inertia_build_version(v)
    $facet_inertia_version = v if $facet_inertia_version.empty?
  end

  # Called by App#dispatch before routing: a client visit (GET with
  # X-Inertia) made with another asset version gets 409 and
  # X-Inertia-Location, so the client does a full page load.
  #: (Facet::Request) -> Facet::Response?
  def self.inertia_conflict(request)
    return nil unless request.get?
    return nil if request["x-inertia"].nil?
    have = request["x-inertia-version"]
    want = Facet.inertia_version
    return nil if have.nil? || want.empty? || have == want
    r = Response.new
    r.status = 409
    r.headers["X-Inertia-Location"] = request.target
    r.content_type = ""
    r.body = ""
    r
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
    # in a controller class becomes this method (facet build); a
    # subclass's block replaces its parent's.
    def facet_inertia_shared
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
      out = +"{"
      first = true
      if errors.is_a?(Hash)
        errors.each do |k, v|
          out << "," unless first
          first = false
          JSON.string_into(out, k.to_s)
          out << ":"
          JSON.string_into(out, v.is_a?(Array) ? v.first.to_s : v.to_s)
        end
      else
        errors.attribute_names.each do |a|
          msgs = errors[a]
          next if msgs.empty?
          out << "," unless first
          first = false
          JSON.string_into(out, a.to_s)
          out << ":"
          JSON.string_into(out, msgs.first.to_s)
        end
      end
      out << "}"
      session["_inertia_errors"] = out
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

    # `render inertia: "Component", props: {...}` (facet build rewrites
    # render's call to this).
    def render_inertia(inertia: nil, props: nil, status: 200, layout: nil)
      raise DoubleRenderError, "render and/or redirect called twice in #{self.class.name}##{@action_name}" if @performed
      component = inertia.to_s
      page = facet_inertia_page(component, props)
      r = @response
      r.status = Response.code_for(status)
      r.headers["Vary"] = "X-Inertia"
      facet_inertia_xsrf_cookie
      if inertia_request?
        r.headers["X-Inertia"] = "true"
        r.body = page
        r.content_type = "application/json; charset=utf-8"
      else
        root = $facet_inertia_root
        html = +""
        if $facet_inertia_initial != 2
          html << "<script data-page=\"" << Facet.escape_html(root) << "\" type=\"application/json\">" << page.gsub("</", "<\\/") << "</script>\n"
        end
        html << "<div id=\"" << Facet.escape_html(root) << "\""
        html << " data-page=\"" << Facet.escape_html(page) << "\"" if $facet_inertia_initial != 1
        html << "></div>"
        lname = layout.nil? ? ($facet_inertia_layout.empty? ? current_layout : $facet_inertia_layout) : layout.to_s
        out = html
        if !lname.empty? && facet_layout?(lname)
          @rendering_view = true
          out = +""
          facet_layout(lname, out, html)
          @rendering_view = false
        end
        r.body = out
        r.content_type = "text/html; charset=utf-8"
      end
      @performed = true
      r
    end

    private

    # The adapters read the XSRF-TOKEN cookie and send it back as
    # X-XSRF-TOKEN (verify_authenticity_token accepts that header).
    def facet_inertia_xsrf_cookie
      return unless facet_csrf_protected?
      t = form_authenticity_token
      return if cookies["XSRF-TOKEN"] == t
      cookies.set("XSRF-TOKEN", t, httponly: false)
    end

    # protect_from_forgery on this class or the nearest ancestor that says.
    def facet_csrf_protected?
      c = self.class
      while c
        v = CSRF_PROTECTED[c.name.to_s]
        return v == true unless v.nil?
        c = c.superclass
      end
      false
    end

    # "a, b" -> ["a", "b"]
    def facet_inertia_list(v)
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
    def facet_inertia_page(component, props)
      partial = inertia_request? && request["x-inertia-partial-component"].to_s == component
      only = partial ? facet_inertia_list(request["x-inertia-partial-data"]) : facet_inertia_list(nil)
      except = partial ? facet_inertia_list(request["x-inertia-partial-except"]) : facet_inertia_list(nil)
      out = +"{\"component\":"
      JSON.string_into(out, component)
      out << ",\"props\":{"
      n = 0
      # errors: always there (the adapters' useForm reads it)
      if facet_inertia_wanted?("errors", partial, only, except, true)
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
          if INERTIA_SHARED_CLASSES[i] == cn && facet_inertia_wanted?(INERTIA_SHARED_KEYS[i], partial, only, except, false)
            out << "," if n > 0
            JSON.string_into(out, INERTIA_SHARED_KEYS[i])
            out << ":" << INERTIA_SHARED_JSON[i]
            n += 1
          end
          i += 1
        end
      end
      shared = facet_inertia_shared
      n = facet_inertia_props_into(out, shared, partial, only, except, n) unless shared.nil?
      facet_inertia_props_into(out, props, partial, only, except, n) unless props.nil?
      out << "},\"url\":"
      JSON.string_into(out, request.target)
      out << ",\"version\":"
      JSON.string_into(out, Facet.inertia_version)
      out << ",\"flash\":{"
      fi = 0
      flash.each do |k, v|
        out << "," if fi > 0
        JSON.string_into(out, k.to_s)
        out << ":"
        JSON.string_into(out, v.to_s)
        fi += 1
      end
      out << "},\"encryptHistory\":false,\"clearHistory\":false}"
      out
    end

    def facet_inertia_wanted?(key, partial, only, except, always)
      return true unless partial
      return false if except.include?(key)
      always || only.empty? || only.include?(key)
    end

    # Appends `props`' entries that this request wants; answers the count.
    def facet_inertia_props_into(out, props, partial, only, except, n)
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
        next unless facet_inertia_wanted?(key, partial, only, except, false)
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
end
