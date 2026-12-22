module Facet
  class Error < StandardError; end
  class NotFound < Error; end
  class RecordNotFound < NotFound; end
  class BadRequest < Error; end
  class ParameterMissing < BadRequest; end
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

    def html(&block); add(:html, block); end
    def json(&block); add(:json, block); end
    def xml(&block);  add(:xml, block); end
    def text(&block); add(:text, block); end
    def csv(&block);  add(:csv, block); end
    def js(&block);   add(:js, block); end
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
    def pick(wanted)
      wanted.each do |w|
        if w == :any
          return @formats.first unless @formats.empty?
        elsif @formats.include?(w)
          return w
        elsif @formats.include?(:any)
          return :any
        end
      end
      nil
    end
  end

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

    #
    # using: :token (default) checks the authenticity token;
    # using: :header_only trusts the browser's Sec-Fetch-Site header instead
    # (same-origin passes; cross-site and same-site are refused; without the
    # header, the Origin header must match the Host) -- no tokens in forms,
    # as in Rails 8 and Campfire;
    # using: :header_or_legacy_token uses the header when the browser sends
    # it and falls back to the token when it does not.
    def self.protect_from_forgery(with: :exception, using: :token)
      CSRF_PROTECTED[self.name.to_s] = true
      CSRF_STRATEGY[self.name.to_s] = using.to_s
    end

    def self.skip_forgery_protection
      CSRF_PROTECTED[self.name.to_s] = false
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
        unless BASIC_AUTH_RULES.empty?
          ba = APP.basic_auth_rule(route)
          if ba && !facet_basic_auth_ok?(ba)
            request_http_basic_authentication(ba.realm)
            facet_finalize
            return @response
          end
        end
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
      target = url.is_a?(Record) ? Facet.path_for(url) : url.to_s
      if !allow_other_host && !Facet.same_host_url?(target, request.host.to_s)
        raise UnsafeRedirectError, "Unsafe redirect to #{target[0, 100].inspect}; pass allow_other_host: true to redirect to another host"
      end
      flash[:notice] = notice unless notice.nil?
      flash[:alert] = alert unless alert.nil?
      head(status, location: target)
    end

    # Back to the Referer when it is this site, else to the fallback.
    def redirect_back(fallback_location: "/", allow_other_host: false, **opts)
      ref = request["referer"].to_s
      target = ref.empty? || (!allow_other_host && !Facet.same_host_url?(ref, request.host.to_s)) ? fallback_location : ref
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
      c = FormatCollector.new
      yield c
      fmt = c.pick(request.path_format_or_accept)
      if fmt.nil?
        head(:not_acceptable)
        return nil
      end
      @facet_format = fmt
      blk = c.block_for(fmt)
      if blk
        blk.call
      elsif fmt == :html || (fmt == :any && VIEWS.key?(@controller_path + "/" + @action_name))
        render(@action_name) if VIEWS.key?(@controller_path + "/" + @action_name)
      end
      nil
    end

    # ---- HTTP caching ----------------------------------------------------------------

    # fresh_when @post  /  fresh_when etag: [@post, current_user.id], last_modified: @post.updated_at
    # Sets ETag / Last-Modified and answers 304 Not Modified (with no body)
    # when the client's cached copy is still current.
    def fresh_when(record = nil, etag: nil, last_modified: nil, public: false)
      tag = ""
      unless record.nil?
        tag = Facet.weak_etag(Facet.record_cache_key(record))
      end
      tag = Facet.weak_etag(etag.to_s) unless etag.nil?
      h = @response.headers
      h["ETag"] = tag unless tag.empty?
      lm = last_modified.nil? ? nil : Facet.to_utc_time(last_modified)
      h["Last-Modified"] = lm.httpdate if lm
      h["Cache-Control"] = public ? "public" : "max-age=0, private, must-revalidate" unless h.key?("Cache-Control")
      head(:not_modified) if facet_fresh?(tag, lm)
      nil
    end

    # if stale?(@post) ... render ... end   (false after answering 304)
    def stale?(record = nil, etag: nil, last_modified: nil, public: false)
      fresh_when(record, etag: etag, last_modified: last_modified, public: public)
      !@performed
    end

    def facet_fresh?(tag, lm)
      inm = request["if-none-match"]
      if inm
        return !tag.empty? && Facet.etag_matches?(inm, tag)
      end
      ims = request["if-modified-since"]
      return false if ims.nil? || lm.nil?
      t = Facet.parse_httpdate(ims)
      !t.nil? && lm.to_i <= t.to_i
    end

    # expires_in 3600, public: true  -> Cache-Control: max-age=3600, public
    def expires_in(seconds, public: false, must_revalidate: false, immutable: false)
      v = "max-age=#{seconds.to_i}, #{public ? "public" : "private"}"
      v += ", must-revalidate" if must_revalidate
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
      ctype = type.nil? ? (fname.empty? ? "application/octet-stream" : Facet.mime_type(fname)) : Facet.content_type_for(type.to_s)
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
      ctype = type.nil? ? Facet.mime_type(fname) : Facet.content_type_for(type.to_s)
      etag = "\"" + File.size(p).to_s(16) + "-" + File.mtime(p).to_i.to_s(16) + "\""
      @response.status = Response.code_for(status)
      @response.headers["Last-Modified"] = File.mtime(p).httpdate
      @response.deliver(request, nil, p, ctype, disposition.to_s, fname, etag)
      @performed = true
      @response
    end

    # ---- HTTP Basic authentication -----------------------------------------------------

    def facet_basic_auth_ok?(rule)
      cred = http_basic_credentials
      return false if cred.nil?
      # Compare digests so neither the length nor the content leaks.
      u = Facet.secure_compare(Digest::SHA256.hexdigest(cred[0]), Digest::SHA256.hexdigest(rule.name))
      p = Facet.secure_compare(Digest::SHA256.hexdigest(cred[1]), Digest::SHA256.hexdigest(rule.password))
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
      strategy = APP.csrf_strategy(@controller_path)
      if strategy != "token"
        site = request["sec-fetch-site"]
        if site
          return if site == "same-origin" || site == "none"
          raise InvalidAuthenticityToken, "Cross-origin request refused (Sec-Fetch-Site: #{site})."
        end
        if strategy == "header_only" || strategy == "header"
          origin = request["origin"]
          if origin && Facet.same_host_url?(origin + "/", request.host.to_s)
            return
          end
          raise InvalidAuthenticityToken, "Can't verify the request's origin (no Sec-Fetch-Site or matching Origin header)."
        end
      end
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
    def form_with(__o, model: nil, url: nil, method: nil, scope: nil, multipart: false)
      target = url
      verb = method
      if model
        target ||= model.persisted? ? Facet.path_for(model) : "/" + model.class.table_name.to_s
        verb ||= model.persisted? ? :patch : :post
      end
      verb ||= :post
      m = verb.to_s.downcase
      enc = multipart ? " enctype=\"multipart/form-data\"" : ""
      __o << "<form method=\"#{m == "get" ? "get" : "post"}\" action=\"#{Facet.escape_html(target.to_s)}\"#{enc}>"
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

  # Is `url` a path on this site, or an absolute URL whose authority is
  # `host`? Scheme-relative ("//evil.com"), backslash tricks ("/\\evil.com")
  # and other schemes (javascript:) count as other hosts.
  #: (String, String) -> bool
  def self.same_host_url?(url, host)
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

  # A Record's cache key: "Post/5-2026-12-22 10:00:00".
  def self.record_cache_key(record)
    "#{record.class.name}/#{record.to_param}-#{record.read_attribute("updated_at")}"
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
    else Facet.mime_type("x." + type)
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
