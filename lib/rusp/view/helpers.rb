# View helpers and the view-side renderer.
#
# Templates are compiled by `rusp build` into methods on Rusp::Controller;
# inside a template, `render` is compiled to `view_render`, `yield :x` to
# `rusp_yield`, and block helpers (`<%= render "card" do %>`,
# `<% content_for :title do %>`, `<% cache @post do %>`) receive the output
# buffer and capture their block from it. Partials are reached through the
# `rusp_partial` dispatch the build generates (a `case` over template
# names), never by computed method names.
#
# Helpers here are only ever called from views (and actions), never on the
# HTTP hot path.
require_relative "escape"

module Rusp
  # The build's digest of app/ (tmp/rusp/views.rb sets it): in fragment keys.
  $rusp_views_digest = ""

  # Fingerprinted asset names: "/app.css" -> "/app-1f2e3d4c5b6a7980.css".
  ASSET_PATHS = Params.table
  IMMUTABLE_ASSETS = Params.table
  RUSP_ASSET_EXTRAS = true unless defined?(RUSP_ASSET_EXTRAS)
  NO_YIELDS = Params.table

  # Registers `fp` as a second name of the asset at `path`; it is served
  # with a far-future, immutable Cache-Control (the name changes whenever
  # the content does).
  def self.fingerprint(path, fp)
    a = ASSETS[path]
    return if a.nil?
    ASSETS[fp] = a
    ASSET_PATHS[path] = fp
    IMMUTABLE_ASSETS[fp] = "1"
  end

  # (PUBLIC_FILE_HEADERS: config.public_file_server.headers, rusp/support/environment)
  # Prefix of asset URLs in tags, e.g. "https://cdn.example.com"
  # (config.asset_host; RUSP_ASSET_HOST).
  $rusp_asset_host = ENV["RUSP_ASSET_HOST"].to_s

  # "app", ".css" -> "/app-<sha>.css" (or "/app.css" if not embedded).
  def self.asset_path(name, ext = "")
    n = name.to_s
    return n if n.start_with?("http://") || n.start_with?("https://") || n.start_with?("//") || n.start_with?("data:")
    path = "/" + n.delete_prefix("/")
    path += ext if !ext.empty? && File.extname(path).empty?
    # app/assets/stylesheets/application.css is served at /assets/application.css
    Rusp.with_asset_host(ASSET_PATHS[path] || ASSET_PATHS["/assets" + path] || path)
  end

  #: (String) -> String
  def self.with_asset_host(path)
    h = $rusp_asset_host
    h.empty? ? path : h.delete_suffix("/") + path
  end

  # Does the request's Accept-Encoding allow gzip (and not refuse it with q=0)?
  #: (Rusp::Request) -> bool
  def self.accepts_gzip?(request)
    ae = request["accept-encoding"]
    return false if ae.nil?
    i = ae.index("gzip")
    return false if i.nil?
    rest = ae[i + 4, 8].to_s.delete(" ")
    !(rest.start_with?(";q=0") && !rest.start_with?(";q=0."))
  end

  # Import maps (config/importmap.rb, the default for JavaScript):
  # rusp build writes one Rusp.importmap_pin per pin.
  IMPORTMAP_NAMES = [""]
  IMPORTMAP_NAMES.pop
  IMPORTMAP_URLS = [""]
  IMPORTMAP_URLS.pop
  IMPORTMAP_PRELOAD = [false]
  IMPORTMAP_PRELOAD.pop

  #: (String, String, bool) -> void
  def self.importmap_pin(name, url, preload)
    IMPORTMAP_NAMES << name
    IMPORTMAP_URLS << url
    IMPORTMAP_PRELOAD << preload
  end

  # {"imports":{"application":"/assets/application-<sha>.js",...}}, with
  # the fingerprinted URLs; "</" cannot close the script element.
  #: () -> String
  def self.importmap_json
    out = +"{\"imports\":{"
    i = 0
    while i < IMPORTMAP_NAMES.size
      out << "," if i > 0
      JSON.string_into(out, IMPORTMAP_NAMES[i])
      out << ":"
      JSON.string_into(out, Rusp.asset_path(IMPORTMAP_URLS[i]))
      i += 1
    end
    out << "}}"
    out.gsub("</", "<\\/")
  end

  class App
    private

    def asset_response(request, asset)
      # (rusp build passes -D RUSP_ASSET_EXTRAS=false to an app with no gzip
      # copies, per-file Cache-Control or public_file_server headers)
      return asset_response_plain(request, asset) unless RUSP_ASSET_EXTRAS
      r = Response.new
      gz = asset.gzip? && Rusp.accepts_gzip?(request)
      etag = gz ? asset.gzip_etag : asset.etag
      r.headers["ETag"] = etag
      cc = asset.cache_control
      if cc.empty?
        cc = IMMUTABLE_ASSETS.key?(request.path) ? "public, max-age=31536000, immutable" : "public, max-age=3600"
      end
      r.headers["Cache-Control"] = cc
      r.headers["Vary"] = "Accept-Encoding" if asset.gzip?
      # config.public_file_server.headers (Rusp.configure)
      PUBLIC_FILE_HEADERS.each { |k, v| r.headers[k] = v } unless PUBLIC_FILE_HEADERS.empty?
      if request["if-none-match"] == etag
        r.status = 304
        r.content_type = ""
        return r
      end
      r.content_type = asset.content_type
      if gz
        r.headers["Content-Encoding"] = "gzip"
        r.body = asset.gzip_body
      else
        r.body = asset.body
      end
      r
    end

    def asset_response_plain(request, asset)
      r = Response.new
      r.headers["ETag"] = asset.etag
      r.headers["Cache-Control"] = IMMUTABLE_ASSETS.key?(request.path) ? "public, max-age=31536000, immutable" : "public, max-age=3600"
      if request["if-none-match"] == asset.etag
        r.status = 304
        r.content_type = ""
        return r
      end
      r.content_type = asset.content_type
      r.body = asset.body
      r
    end
  end

  # A GET / request for rendering outside HTTP (mail, broadcasts), so
  # *_url helpers, sessions and CSRF helpers have something to read.
  # Host: RUSP_HOST (default localhost).
  def self.synthetic_request(host = nil)
    h = host || ENV["RUSP_HOST"] || "localhost"
    raw = "GET / HTTP/1.1\r\nHost: #{h}\r\n\r\n"
    Request.new("GET", "/", "HTTP/1.1", raw, 0, raw.bytesize, "", false)
  end

  # Anything with current_page/total_pages works with `paginate`; this is
  # a ready-made one: PageInfo.new(current_page: 2, total_pages: 7).
  class PageInfo
    attr_reader :current_page, :total_pages, :per_page, :total_count

    def initialize(current_page: 1, total_pages: 1, per_page: 25, total_count: 0)
      @current_page = current_page.to_i
      @total_pages = total_pages.to_i
      @per_page = per_page.to_i
      @total_count = total_count.to_i
    end
  end

  # ["btn", { "active" => true, "off" => false }, [:x]] -> "btn active x"
  def self.class_names_of(v)
    out = []
    Rusp.collect_classes(v, out)
    out.join(" ")
  end

  def self.collect_classes(v, out)
    if v.is_a?(Array)
      v.each { |x| Rusp.collect_classes(x, out) }
    elsif v.is_a?(Hash)
      v.each { |k, x| out << k.to_s if x && !out.include?(k.to_s) }
    elsif !v.nil? && v != false
      v.to_s.split(" ").each { |c| out << c unless c.empty? || out.include?(c) }
    end
  end

  # { class: ["a", {b: true}], data: { turbo_frame: "x" }, disabled: true, hidden: false }
  #   -> ' class="a b" data-turbo-frame="x" disabled'
  def self.tag_attributes(attrs)
    out = +""
    attrs.each do |k, v|
      next if v.nil? || v == false
      key = k.to_s.tr("_", "-")
      next unless Rusp.attr_name_ok?(key)
      if (key == "data" || key == "aria") && v.is_a?(Hash)
        v.each do |k2, v2|
          next if v2.nil? || !Rusp.attr_name_ok?(k2.to_s)
          sv = v2.is_a?(Hash) || v2.is_a?(Array) ? JSON.generate(v2) : v2.to_s
          out << " " << key << "-" << k2.to_s.tr("_", "-") << "=\"" << Rusp.escape_html(sv) << "\""
        end
      elsif key == "class"
        cls = Rusp.class_names_of(v)
        out << " class=\"" << Rusp.escape_html(cls) << "\"" unless cls.empty?
      elsif v == true
        out << " " << key
      else
        sv = v.is_a?(Array) ? v.map(&:to_s).join(" ") : v.to_s
        out << " " << key << "=\"" << Rusp.escape_html(sv) << "\""
      end
    end
    out
  end

  # <input type="submit" name="commit" value="Save">, the submit button of
  # submit_tag and a form builder's submit (name: nil leaves the name out;
  # the clicked button's name and value come with the form's params).
  def self.submit_input(value, opts)
    name = opts.key?(:name) ? opts[:name] : "commit"
    rest = opts.reject { |k, _v| k == :name || k == :value || k == :type }
    s = +"<input type=\"submit\""
    s << " name=\"" << Rusp.escape_html(name.to_s) << "\"" unless name.nil? || name == false
    s << " value=\"" << Rusp.escape_html(value) << "\""
    s << Rusp.tag_attributes(rest) unless rest.empty?
    s << ">"
    Rusp.raw(s)
  end

  VOID_TAGS = %w[area base br col embed hr img input link meta source track wbr]

  def self.content_tag_html(name, content, attrs)
    n = name.to_s
    return Rusp.raw("<#{n}#{Rusp.tag_attributes(attrs)}>") if VOID_TAGS.include?(n)
    Rusp.raw("<#{n}#{Rusp.tag_attributes(attrs)}>#{Rusp.out(content)}</#{n}>")
  end

  # tag.div("Hi", class: "box") / tag.br -- one real method per element.
  class TagBuilder
    # tag.div(class: "box") { ... } in a helper: the block's capture is the content.
    def build(name, content, attrs, blk = nil)
      Rusp.content_tag_html(name, blk.nil? ? content : Rusp.capture(blk, []), attrs)
    end

    def div(content = nil, **a, &b);      build("div", content, a, b); end
    def span(content = nil, **a, &b);     build("span", content, a, b); end
    def p(content = nil, **a, &b);        build("p", content, a, b); end
    def a(content = nil, **a, &b);        build("a", content, a, b); end
    def b(content = nil, **a, &b);        build("b", content, a, b); end
    def i(content = nil, **a, &b);        build("i", content, a, b); end
    def em(content = nil, **a, &b);       build("em", content, a, b); end
    def strong(content = nil, **a, &b);   build("strong", content, a, b); end
    def small(content = nil, **a, &b);    build("small", content, a, b); end
    def code(content = nil, **a, &b);     build("code", content, a, b); end
    def pre(content = nil, **a, &b);      build("pre", content, a, b); end
    def mark(content = nil, **a, &b);     build("mark", content, a, b); end
    def h1(content = nil, **a, &b);       build("h1", content, a, b); end
    def h2(content = nil, **a, &b);       build("h2", content, a, b); end
    def h3(content = nil, **a, &b);       build("h3", content, a, b); end
    def h4(content = nil, **a, &b);       build("h4", content, a, b); end
    def h5(content = nil, **a, &b);       build("h5", content, a, b); end
    def h6(content = nil, **a, &b);       build("h6", content, a, b); end
    def ul(content = nil, **a, &b);       build("ul", content, a, b); end
    def ol(content = nil, **a, &b);       build("ol", content, a, b); end
    def li(content = nil, **a, &b);       build("li", content, a, b); end
    def dl(content = nil, **a, &b);       build("dl", content, a, b); end
    def dt(content = nil, **a, &b);       build("dt", content, a, b); end
    def dd(content = nil, **a, &b);       build("dd", content, a, b); end
    def table(content = nil, **a, &b);    build("table", content, a, b); end
    def thead(content = nil, **a, &b);    build("thead", content, a, b); end
    def tbody(content = nil, **a, &b);    build("tbody", content, a, b); end
    def tr(content = nil, **a, &b);       build("tr", content, a, b); end
    def td(content = nil, **a, &b);       build("td", content, a, b); end
    def th(content = nil, **a, &b);       build("th", content, a, b); end
    def section(content = nil, **a, &b);  build("section", content, a, b); end
    def article(content = nil, **a, &b);  build("article", content, a, b); end
    def aside(content = nil, **a, &b);    build("aside", content, a, b); end
    def header(content = nil, **a, &b);   build("header", content, a, b); end
    def footer(content = nil, **a, &b);   build("footer", content, a, b); end
    def nav(content = nil, **a, &b);      build("nav", content, a, b); end
    def main(content = nil, **a, &b);     build("main", content, a, b); end
    def figure(content = nil, **a, &b);   build("figure", content, a, b); end
    def label(content = nil, **a, &b);    build("label", content, a, b); end
    def button(content = nil, **a, &b);   build("button", content, a, b); end
    def form(content = nil, **a, &b);     build("form", content, a, b); end
    def select(content = nil, **a, &b);   build("select", content, a, b); end
    def option(content = nil, **a, &b);   build("option", content, a, b); end
    def textarea(content = nil, **a, &b); build("textarea", content, a, b); end
    def time(content = nil, **a, &b);     build("time", content, a, b); end
    def template(content = nil, **a, &b); build("template", content, a, b); end
    def summary(content = nil, **a, &b);  build("summary", content, a, b); end
    def details(content = nil, **a, &b);  build("details", content, a, b); end
    def br(**a);                      build("br", nil, a); end
    def hr(**a);                      build("hr", nil, a); end
    def img(**a);                     build("img", nil, a); end
    def input(**a);                   build("input", nil, a); end
    def meta(**a);                    build("meta", nil, a); end
    def link(**a);                    build("link", nil, a); end
    # the other HTML and SVG elements (the tag builder takes any name)
    def fieldset(content = nil, **a, &b); build("fieldset", content, a, b); end
    def legend(content = nil, **a, &b); build("legend", content, a, b); end
    def dialog(content = nil, **a, &b); build("dialog", content, a, b); end
    def blockquote(content = nil, **a, &b); build("blockquote", content, a, b); end
    def cite(content = nil, **a, &b); build("cite", content, a, b); end
    def abbr(content = nil, **a, &b); build("abbr", content, a, b); end
    def sup(content = nil, **a, &b); build("sup", content, a, b); end
    def sub(content = nil, **a, &b); build("sub", content, a, b); end
    def u(content = nil, **a, &b); build("u", content, a, b); end
    def s(content = nil, **a, &b); build("s", content, a, b); end
    def del(content = nil, **a, &b); build("del", content, a, b); end
    def ins(content = nil, **a, &b); build("ins", content, a, b); end
    def kbd(content = nil, **a, &b); build("kbd", content, a, b); end
    def samp(content = nil, **a, &b); build("samp", content, a, b); end
    def var(content = nil, **a, &b); build("var", content, a, b); end
    def q(content = nil, **a, &b); build("q", content, a, b); end
    def address(content = nil, **a, &b); build("address", content, a, b); end
    def caption(content = nil, **a, &b); build("caption", content, a, b); end
    def tfoot(content = nil, **a, &b); build("tfoot", content, a, b); end
    def colgroup(content = nil, **a, &b); build("colgroup", content, a, b); end
    def hgroup(content = nil, **a, &b); build("hgroup", content, a, b); end
    def menu(content = nil, **a, &b); build("menu", content, a, b); end
    def output(content = nil, **a, &b); build("output", content, a, b); end
    def progress(content = nil, **a, &b); build("progress", content, a, b); end
    def meter(content = nil, **a, &b); build("meter", content, a, b); end
    def optgroup(content = nil, **a, &b); build("optgroup", content, a, b); end
    def datalist(content = nil, **a, &b); build("datalist", content, a, b); end
    def noscript(content = nil, **a, &b); build("noscript", content, a, b); end
    def object(content = nil, **a, &b); build("object", content, a, b); end
    def canvas(content = nil, **a, &b); build("canvas", content, a, b); end
    def iframe(content = nil, **a, &b); build("iframe", content, a, b); end
    def video(content = nil, **a, &b); build("video", content, a, b); end
    def audio(content = nil, **a, &b); build("audio", content, a, b); end
    def picture(content = nil, **a, &b); build("picture", content, a, b); end
    def figcaption(content = nil, **a, &b); build("figcaption", content, a, b); end
    def search(content = nil, **a, &b); build("search", content, a, b); end
    def script(content = nil, **a, &b); build("script", content, a, b); end
    def style(content = nil, **a, &b); build("style", content, a, b); end
    def body(content = nil, **a, &b); build("body", content, a, b); end
    def head(content = nil, **a, &b); build("head", content, a, b); end
    def html(content = nil, **a, &b); build("html", content, a, b); end
    def title(content = nil, **a, &b); build("title", content, a, b); end
    def svg(content = nil, **a, &b); build("svg", content, a, b); end
    def g(content = nil, **a, &b); build("g", content, a, b); end
    def defs(content = nil, **a, &b); build("defs", content, a, b); end
    def symbol(content = nil, **a, &b); build("symbol", content, a, b); end
    def text(content = nil, **a, &b); build("text", content, a, b); end
    def tspan(content = nil, **a, &b); build("tspan", content, a, b); end
    def clip_path(content = nil, **a, &b); build("clipPath", content, a, b); end
    def linear_gradient(content = nil, **a, &b); build("linearGradient", content, a, b); end
    def radial_gradient(content = nil, **a, &b); build("radialGradient", content, a, b); end
    def mask(content = nil, **a, &b); build("mask", content, a, b); end
    def pattern(content = nil, **a, &b); build("pattern", content, a, b); end
    def foreign_object(content = nil, **a, &b); build("foreignObject", content, a, b); end
    def area(**a); build("area", nil, a); end
    def base(**a); build("base", nil, a); end
    def col(**a); build("col", nil, a); end
    def embed(**a); build("embed", nil, a); end
    def source(**a); build("source", nil, a); end
    def track(**a); build("track", nil, a); end
    def wbr(**a); build("wbr", nil, a); end
    def path(**a); build("path", nil, a); end
    def circle(**a); build("circle", nil, a); end
    def ellipse(**a); build("ellipse", nil, a); end
    def line(**a); build("line", nil, a); end
    def polygon(**a); build("polygon", nil, a); end
    def polyline(**a); build("polyline", nil, a); end
    def rect(**a); build("rect", nil, a); end
    def stop(**a); build("stop", nil, a); end
    def use(**a); build("use", nil, a); end
  end

  TAG_BUILDER = TagBuilder.new

  # Rusp::Component: a view component with its own template
  # (app/components/card_component.rb + card_component.html.erb):
  #
  #   class CardComponent < Rusp::Component
  #     def initialize(title:, tone: "info")
  #       @title = title
  #       @tone = tone
  #     end
  #   end
  #
  #   <%= render CardComponent.new(title: "Hello") do %>
  #     Body here. <% slot :footer do %>Footer<% end %>
  #   <% end %>
  #
  # In the template, `yield` is the block and `yield :footer` a named slot.
  # Components see every helper; the build compiles the template into the
  # class (`rusp_template`).
  class Component < Controller
    def render?;       true; end
    def before_render; end

    def rusp_template(__o)
      raise Error, "#{self.class.name} has no template (app/components/#{Record.underscore(self.class.name.to_s)}.html.erb)"
    end

    def rusp_push_yields(y)
      (@rusp_yields ||= []) << y
    end
  end

  class Controller
    # Template dispatch: `rusp build` redefines these with a `case` over the
    # app's templates (tmp/rusp/views.rb); these are the empty-app versions.
    #: (String, String) -> String
    def rusp_view(name, __o);                   raise Error, "missing template #{name}"; end
    #: (String, String, untyped, untyped) -> String
    def rusp_partial(name, __o, obj, locals);   raise Error, "missing partial #{name}"; end
    #: (String, String, String) -> String
    def rusp_layout(name, __o, content);        raise Error, "missing layout #{name}"; end
    def rusp_view?(name);    false; end
    def rusp_partial?(name); false; end
    def rusp_layout?(name);  false; end
    # The app's Jbuilder templates (app/views/**/*.json.jbuilder; tmp/rusp/views.rb,
    # cli/jbuilder.rb): is there one of this name, and its JSON text.
    def rusp_jbuilder?(name); false; end
    #: (String) -> String
    def rusp_jbuilder_render(name); raise Error, "missing template #{name} (app/views/#{name}.json.jbuilder)"; end
    # A local's name as the Symbol partials read it (`locals[:note]`).
    # `rusp build` generates the table from every partial and render call;
    # no String#to_sym at run time (it would put Spinel into its "any string
    # may name a method" mode for the whole app). nil: no template reads it.
    def rusp_local_key(name); nil; end

    # ---- rendering partials, collections, components, layouts ------------------------

    # `render` inside a template:
    #   render "posts/post", post: p, compact: true      (any locals)
    #   render @posts / render @post                     (partial inferred: posts/_post)
    #   render partial: "x", collection: list, as: :item, spacer_template: "sep"
    #   render partial: "x", collection: list, cached: true   (each item's HTML kept)
    #   render CardComponent.new(title: "Hi")
    #   render "card", layout: "boxed"                   (a partial wrapped in a partial layout)
    def view_render(target = nil, partial: nil, collection: nil, locals: nil, object: nil, as: nil, layout: nil,
                    spacer_template: nil, **rest)
      out = +""
      rusp_render_into(out, target, partial, collection, locals, object, as, layout, spacer_template, rest, nil)
      Rusp.raw(out)
    end

    # `<%= render "components/card", title: "x" do %>...<% end %>` and
    # `<%= render layout: "boxed" do %>...<% end %>`: the block is captured
    # and the partial's `yield` (or `yield :slot`) emits it.
    def view_render_block(__o, target = nil, partial: nil, collection: nil, locals: nil, object: nil, as: nil,
                          layout: nil, spacer_template: nil, **rest)
      st = (@rusp_slot_stack ||= [])
      st << Params.table
      start = __o.bytesize
      yield
      inner = __o.byteslice(start, __o.bytesize - start).to_s
      __o.replace(__o.byteslice(0, start).to_s)
      slots = st.pop
      slots[""] = inner
      rusp_render_into(__o, target, partial, collection, locals, object, as, layout, spacer_template, rest, slots)
      ""
    end

    # Controller-level `render partial: ...` (and `render "x", a: 1` from a
    # helper) goes through the same renderer.
    def render_partial_value(name, collection, locals, object, rest)
      out = +""
      rusp_render_into(out, name, nil, collection, locals, object, nil, nil, nil, rest, nil)
      SafeString.new(out)
    end

    def rusp_render_into(out, target, partial, collection, locals, object, as, layout, spacer, rest, yields)
      if target.is_a?(Component)
        rusp_render_component(out, target, yields)
        return out
      end
      # (a fresh Hash, never rest's own object: storing into rest, or a dup
      # of it, joins every caller's **rest to these keys' type and widens it)
      merged = {}
      rest.each { |k, v| merged[k] = v }
      if locals
        locals.each do |k, v|
          key = k.is_a?(Symbol) ? k : rusp_local_key(k.to_s)
          merged[key] = v unless key.nil?
        end
      end
      pname = nil
      lay = layout
      if !partial.nil?
        pname = partial.to_s
      elsif target.is_a?(String) || target.is_a?(Symbol)
        pname = target.to_s
      elsif target.nil? && !layout.nil?
        pname = layout.to_s # render layout: "boxed" do ... end
        lay = nil
      end
      coll = collection
      obj = object
      if coll.nil? && !target.nil? && pname.nil?
        if Rusp.collection?(target)
          coll = target
        else
          obj = target
        end
      end
      if coll
        if rest.key?(:cached)
          on = rest[:cached] ? true : false
          merged = merged.dup
          merged.delete(:cached)
          return rusp_render_cached_collection(out, coll, pname, merged, as, lay, yields, spacer) if on
        end
        rl = $rusp_rl
        ct0 = rl.nil? ? 0 : Native.rusp_now_us
        cg0 = rl.nil? ? 0 : Native.rusp_gc_us
        last = ""
        i = 0
        coll.each do |item|
          rusp_render_into(out, spacer.to_s, nil, nil, nil, nil, nil, nil, nil, rest, nil) if i > 0 && spacer
          n = pname || Rusp.partial_for(item)
          h = merged.dup
          lname = as.nil? ? File.basename(n) : as.to_s
          lk = rusp_local_key(lname)
          h[lk] = item unless lk.nil?
          ck = rusp_local_key(lname + "_counter")
          h[ck] = i unless ck.nil?
          unless rl.nil?
            rl.skip_partial = true # (the collection has one line for its items)
            last = n
          end
          rusp_render_partial_once(out, n, item, h, lay, yields)
          i += 1
        end
        RequestLog.collection_done(rl, rusp_partial_path(last), i, -1, ct0, cg0) unless rl.nil? || i == 0
        return out
      end
      n = pname || Rusp.partial_for(obj)
      if obj.nil?
        lname = File.basename(n)
        lk = rusp_local_key(lname)
        obj = lk.nil? ? nil : merged[lk]
        obj = merged.values.first if obj.nil? && !merged.empty? && as.nil?
        unless as.nil?
          ak = as.is_a?(Symbol) ? as : rusp_local_key(as.to_s)
          obj = ak.nil? ? nil : merged[ak]
        end
      end
      rusp_render_partial_once(out, n, obj, merged, lay, yields)
      out
    end

    def rusp_render_partial_once(out, name, obj, locals, lay, yields)
      full = rusp_partial_path(name)
      if lay
        inner = +""
        rusp_call_partial(inner, full, obj, locals, yields)
        y = Params.table
        y[""] = inner
        rusp_call_partial(out, rusp_partial_path(lay.to_s), obj, locals, y)
      else
        rusp_call_partial(out, full, obj, locals, yields)
      end
    end

    def rusp_call_partial(out, full, obj, locals, yields)
      rl = $rusp_rl
      return rusp_call_partial_logged(rl, out, full, obj, locals, yields) unless rl.nil?
      st = (@rusp_yields ||= [])
      st << (yields || NO_YIELDS)
      begin
        rusp_partial(full, out, obj, locals)
      ensure
        st.pop
      end
    end

    # The same, timed for the request log (rusp/support/request_log).
    def rusp_call_partial_logged(rl, out, full, obj, locals, yields)
      skip = rl.skip_partial
      rl.skip_partial = false
      prev = RequestLog.partial_begin(rl, full)
      t0 = Native.rusp_now_us
      g0 = Native.rusp_gc_us
      st = (@rusp_yields ||= [])
      st << (yields || NO_YIELDS)
      begin
        rusp_partial(full, out, obj, locals)
      ensure
        st.pop
      end
      RequestLog.partial_done(rl, full, t0, g0, prev, skip)
    end

    # "form" -> "posts/form" (the current controller's), falling back to
    # "application/form"; "posts/form" stays as is.
    def rusp_partial_path(name)
      return name if name.include?("/")
      cp = @controller_path.to_s
      full = cp.empty? ? name : cp + "/" + name
      return full if rusp_partial?(full)
      alt = "application/" + name
      rusp_partial?(alt) ? alt : full
    end

    def rusp_render_component(out, comp, yields)
      comp.rusp_adopt(self)
      comp.rusp_push_yields(yields || NO_YIELDS)
      return out unless comp.render?
      comp.before_render
      comp.rusp_template(out)
      out
    end

    # A component (or live view) rendered from this view shares its
    # request, session, flash, locale and content_for.
    def rusp_adopt(parent)
      @request = parent.request
      @params = parent.params
      @response = parent.response
      @rusp_locale = parent.rusp_locale_override
      @rusp_content_for = parent.rusp_content_for_table
      @rendering_view = true
      @controller_path = "" if @controller_path.nil?
      @action_name = "" if @action_name.nil?
    end

    def rusp_locale_override;  @rusp_locale; end

    def rusp_content_for_table
      t = @rusp_content_for
      return t if t
      t = Params.table
      @rusp_content_for = t
      t
    end

    # `yield` / `yield :name` in templates. In a partial or component: the
    # block given to `render` (or a named slot of it); elsewhere (layouts)
    # `yield :title` reads content_for.
    def rusp_yield(name = nil)
      key = name.nil? ? "" : name.to_s
      st = @rusp_yields
      if st && !st.empty?
        v = st.last[key]
        return Rusp.raw(v) if v
        return Rusp.raw("") if key.empty?
      end
      return Rusp.raw("") if key.empty?
      content_for(key) || Rusp.raw("")
    end

    # <% slot :footer do %>...<% end %> inside a component/partial block.
    def slot_block(__o, name)
      start = __o.bytesize
      yield
      inner = __o.byteslice(start, __o.bytesize - start).to_s
      __o.replace(__o.byteslice(0, start).to_s)
      st = @rusp_slot_stack
      if st && !st.empty?
        st.last[name.to_s] = inner
      else
        rusp_content_for_table[name.to_s] = rusp_content_for_table[name.to_s].to_s + inner
      end
      ""
    end

    # ---- content_for ------------------------------------------------------------------

    # content_for :title, "Posts"   /   content_for(:title) -> the content (or nil)
    def content_for(name, content = nil)
      t = rusp_content_for_table
      k = name.to_s
      if content.nil?
        v = t[k]
        return v.nil? ? nil : Rusp.raw(v)
      end
      t[k] = t[k].to_s + Rusp.out(content)
      nil
    end

    def content_for?(name)
      t = @rusp_content_for
      !t.nil? && !t[name.to_s].to_s.empty?
    end

    # <% content_for :sidebar do %>...<% end %>
    def content_for_block(__o, name)
      start = __o.bytesize
      yield
      inner = __o.byteslice(start, __o.bytesize - start).to_s
      __o.replace(__o.byteslice(0, start).to_s)
      t = rusp_content_for_table
      t[name.to_s] = t[name.to_s].to_s + inner
      ""
    end

    # ---- fragment caching ---------------------------------------------------------------

    # <% cache @post do %>...<% end %>: the block's HTML is kept in
    # Rusp.cache. The key names the build (a digest of app/), the template
    # and line, what was given (a record by its cache_key) and the locale;
    # the entry's version is the records' cache_version, so an edit (or a
    # touch from a child, belongs_to touch: true) renders again and
    # overwrites the one entry instead of leaving the old one behind.
    # Blocks nest: an outer block kept whole is reused whole; when it renders
    # again, the inner ones still come from the cache.
    def cache_block(__o, site, key, expires_in: nil)
      k = "views/" + $rusp_views_digest + "/" + site + "/" + Rusp.cache_key_for(key) + "/" + locale.to_s
      ver = Rusp.cache_version_for(key)
      c = Rusp.cache
      rl = $rusp_rl
      ft = rl.nil? ? 0 : Native.rusp_now_us
      hit = c.read(k, version: ver)
      RequestLog.fragment("Read", k, ft) unless rl.nil?
      if hit.is_a?(String)
        __o << rusp_fragment_fill(hit)
        return ""
      end
      mark = c.fill_mark(k)
      start = __o.bytesize
      yield
      kept = rusp_fragment_cut(__o.byteslice(start, __o.bytesize - start).to_s)
      ft = rl.nil? ? 0 : Native.rusp_now_us
      c.fill(k, kept, mark, expires_in: expires_in, version: ver) unless kept.nil?
      RequestLog.fragment("Write", k, ft) unless rl.nil? || kept.nil?
      ""
    end

    # A fragment as kept: the session's CSRF token is cut out (a form in a
    # cached block would otherwise hand one viewer's token to the next) and
    # each hit puts its own viewer's token back (rusp_fragment_fill). Holes
    # are NUL bytes, so a fragment that has one of its own is not kept.
    #: (String) -> String?
    def rusp_fragment_cut(frag)
      return nil if frag.start_with?("\x00")
      s = @session
      return frag if s.nil?
      t = s["_csrf_token"]
      return frag if t.nil?
      tok = t.to_s
      return frag if tok.empty? || !frag.include?(tok)
      return nil if frag.include?("\x00")
      "\x00" + frag.gsub(tok, "\x00")
    end

    #: (String) -> String
    def rusp_fragment_fill(v)
      return v unless v.start_with?("\x00")
      v.byteslice(1, v.bytesize - 1).to_s.gsub("\x00", form_authenticity_token.to_s)
    end

    # render partial: "x", collection: list, cached: true: each item's HTML
    # is kept as if the partial were wrapped in `cache item`, and all the
    # items are looked up at once (one round trip with a shared store);
    # only the misses render.
    def rusp_render_cached_collection(out, coll, pname, merged, as, lay, yields, spacer)
      items = coll.to_a
      keys = [""]
      keys.clear
      versions = [""]
      versions.clear
      loc = locale.to_s
      items.each do |item|
        n = pname || Rusp.partial_for(item)
        keys << "views/" + $rusp_views_digest + "/" + rusp_partial_path(n) + "/" + Rusp.cache_key_for(item) + "/" + loc
        versions << Rusp.cache_version_for(item)
      end
      c = Rusp.cache
      rl = $rusp_rl
      ct0 = rl.nil? ? 0 : Native.rusp_now_us
      cg0 = rl.nil? ? 0 : Native.rusp_gc_us
      nhit = 0
      hits = c.read_multi_versioned(keys, versions)
      i = 0
      while i < items.size
        rusp_render_into(out, spacer.to_s, nil, nil, nil, nil, nil, nil, nil, merged, nil) if i > 0 && spacer
        k = keys[i]
        hit = hits[k]
        if hit.is_a?(String)
          out << rusp_fragment_fill(hit)
          nhit += 1
        else
          item = items[i]
          n = pname || Rusp.partial_for(item)
          h = merged.dup
          lname = as.nil? ? File.basename(n) : as.to_s
          lk = rusp_local_key(lname)
          h[lk] = item unless lk.nil?
          ck = rusp_local_key(lname + "_counter")
          h[ck] = i unless ck.nil?
          mark = c.fill_mark(k)
          buf = +""
          rl.skip_partial = true unless rl.nil?
          rusp_render_partial_once(buf, n, item, h, lay, yields)
          out << buf
          kept = rusp_fragment_cut(buf)
          c.fill(k, kept, mark, version: versions[i]) unless kept.nil?
        end
        i += 1
      end
      unless rl.nil? || items.empty?
        RequestLog.collection_done(rl, rusp_partial_path(pname || Rusp.partial_for(items[0])), items.size, nhit, ct0, cg0)
      end
      out
    end

    # ---- tags ---------------------------------------------------------------------------

    # tag.div("x", class: "y") -- see Rusp::TagBuilder
    def tag
      TAG_BUILDER
    end

    # Legacy form, tag(:br) / tag(:input, type: "text") (templates compile
    # `tag(:name ...)` to this).
    def rusp_tag_legacy(name, attrs = nil, open = false, **kw)
      a = attrs.nil? ? kw : attrs
      Rusp.raw("<#{name}#{Rusp.tag_attributes(a)}>")
    end

    # <%= tag.section(class: "x") do %>...<% end %>
    def tag_block(__o, name, content = nil, **attrs)
      __o << "<" << name.to_s << (attrs.empty? ? "" : Rusp.tag_attributes(attrs)) << ">"
      yield
      __o << "</" << name.to_s << ">"
      ""
    end

    def content_tag_block(__o, name, content = nil, **attrs)
      tag_block(__o, name, nil, **attrs) { yield }
    end

    def link_to_block(__o, url, **attrs)
      __o << "<a href=\"" << Rusp.escape_html(Rusp.safe_href(url_for(url))) << "\"" << (attrs.empty? ? "" : Rusp.tag_attributes(attrs)) << ">"
      yield
      __o << "</a>"
      ""
    end

    # submit_tag "Search", class: "btn" / submit_tag (value "Save changes")
    def submit_tag(value = "Save changes", **opts)
      Rusp.submit_input(value.to_s, opts)
    end

    def button_tag(content = "Button", **attrs)
      attrs[:type] = "submit" unless attrs.key?(:type)
      Rusp.raw("<button#{(attrs.empty? ? "" : Rusp.tag_attributes(attrs))}>#{Rusp.out(content)}</button>")
    end

    def button_tag_block(__o, **attrs)
      attrs[:type] = "submit" unless attrs.key?(:type)
      tag_block(__o, :button, nil, **attrs) { yield }
    end

    # class_names("btn", { "btn-primary" => primary?, "disabled" => off })
    def class_names(*args)
      Rusp.class_names_of(args)
    end

    def token_list(*args)
      Rusp.class_names_of(args)
    end

    # ---- records and URLs -------------------------------------------------------------

    # dom_id(@post) -> "post_5"; dom_id(Post.new) -> "new_post"; dom_id(@post, :edit) -> "edit_post_5"
    def dom_id(record, prefix = nil)
      # new_record?, not persisted?: a destroyed record keeps its id (turbo_stream.remove)
      return dom_class(record, prefix || "new") if record.new_record? || record.id.nil?
      dom_class(record, prefix) + "_" + record.id.to_s
    end

    def dom_class(record, prefix = nil)
      base = Record.underscore(record.class.name.to_s).tr("/", "_")
      prefix.nil? ? base : prefix.to_s + "_" + base
    end

    # url_for(@post) -> "/posts/5"; url_for([@post, @comment]) -> "/posts/5/comments/9"
    # (a new last record gives the collection: "/posts/5/comments"); strings pass through.
    def url_for(target)
      if target.is_a?(Array)
        parts = +""
        target.each do |t|
          if t.is_a?(String) || t.is_a?(Symbol)
            parts << "/" << t.to_s
          elsif t.persisted?
            parts << "/" << t.class.table_name.to_s << "/" << t.to_param.to_s
          else
            parts << "/" << t.class.table_name.to_s
          end
        end
        return parts.empty? ? "/" : parts
      end
      return Rusp.path_for(target) if target.is_a?(Record)
      target.to_s
    end

    # current_page?("/posts") -- compares the path (and the query, when given)
    def current_page?(target)
      req = request
      return false if req.nil?
      u = url_for(target)
      u.include?("?") ? req.target == u : req.path == u
    end

    # mail_to "ada@example.com", "Write to Ada", subject: "Hi"
    def mail_to(email, name = nil, subject: nil, body: nil, cc: nil, bcc: nil, **attrs)
      q = []
      q << "subject=" + Rusp.uri_escape(subject.to_s) unless subject.nil?
      q << "body=" + Rusp.uri_escape(body.to_s) unless body.nil?
      q << "cc=" + Rusp.uri_escape(cc.to_s) unless cc.nil?
      q << "bcc=" + Rusp.uri_escape(bcc.to_s) unless bcc.nil?
      href = "mailto:" + email.to_s + (q.empty? ? "" : "?" + q.join("&"))
      Rusp.raw("<a href=\"#{Rusp.escape_html(href)}\"#{(attrs.empty? ? "" : Rusp.tag_attributes(attrs))}>#{Rusp.out(name || email)}</a>")
    end

    # ---- assets (fingerprinted when embedded) -------------------------------------------

    def asset_path(name)
      Rusp.asset_path(name)
    end

    # The other asset path helpers: image_path("logo.png") is the
    # file's fingerprinted path, the _url forms the same on this request's
    # host (a full URL is answered as it is).
    def image_path(name);      Rusp.asset_path(name); end
    def font_path(name);       Rusp.asset_path(name); end
    def javascript_path(name); Rusp.asset_path(name, ".js"); end
    def stylesheet_path(name); Rusp.asset_path(name, ".css"); end
    def asset_url(name);       rusp_asset_url(Rusp.asset_path(name)); end
    def image_url(name);       rusp_asset_url(Rusp.asset_path(name)); end
    def font_url(name);        rusp_asset_url(Rusp.asset_path(name)); end

    #: (String) -> String
    def rusp_asset_url(path)
      return path if path.include?("://")
      request.base_url + path
    end

    # The import map, a modulepreload link per preloaded pin, and the
    # entry point's import. With a
    # nonce-based CSP the three carry the response's nonce.
    def javascript_importmap_tags(entry = "application")
      nonce = $rusp_csp_nonce_policy.empty? ? "" : content_security_policy_nonce
      na = nonce.empty? ? "" : " nonce=\"#{Rusp.escape_html(nonce)}\""
      out = +"<script type=\"importmap\" data-turbo-track=\"reload\"#{na}>"
      out << Rusp.importmap_json << "</script>\n"
      i = 0
      while i < IMPORTMAP_NAMES.size
        if IMPORTMAP_PRELOAD[i]
          out << "<link rel=\"modulepreload\" href=\"" << Rusp.escape_html(Rusp.asset_path(IMPORTMAP_URLS[i])) << "\"#{na}>\n"
        end
        i += 1
      end
      out << "<script type=\"module\"#{na}>import \"" << entry.to_s.gsub(/[^\w\/@.-]/, "") << "\"</script>"
      Rusp.raw(out)
    end

    # stylesheet_link_tag "application", "admin"; :app is every stylesheet
    # under app/assets.
    def stylesheet_link_tag(*names, media: nil, **attrs)
      m = media.nil? ? "" : " media=\"#{Rusp.escape_html(media.to_s)}\""
      list = [""].first(0)
      names.each do |n|
        if n.to_s == "app" && !n.is_a?(String)
          ASSET_PATHS.keys.sort.each { |k| list << k if k.start_with?("/assets/") && k.end_with?(".css") }
        else
          list << n.to_s
        end
      end
      Rusp.raw(list.map { |n| "<link rel=\"stylesheet\" href=\"#{Rusp.escape_html(Rusp.asset_path(n, ".css"))}\"#{m}#{(attrs.empty? ? "" : Rusp.tag_attributes(attrs))}>" }.join("\n"))
    end

    def javascript_include_tag(*names, defer: true, type: nil, **attrs)
      d = defer && type.to_s != "module" ? " defer" : ""
      ty = type.nil? ? "" : " type=\"#{Rusp.escape_html(type.to_s)}\""
      Rusp.raw(names.map { |n| "<script src=\"#{Rusp.escape_html(Rusp.asset_path(n, ".js"))}\"#{ty}#{d}#{(attrs.empty? ? "" : Rusp.tag_attributes(attrs))}></script>" }.join("\n"))
    end

    def image_tag(src, alt: "", size: nil, **attrs)
      wh = ""
      if size
        parts = size.to_s.split("x")
        wh = " width=\"#{parts[0].to_i}\" height=\"#{(parts[1] || parts[0]).to_i}\""
      end
      Rusp.raw("<img src=\"#{Rusp.escape_html(Rusp.asset_path(src))}\" alt=\"#{Rusp.escape_html(alt.to_s)}\"#{wh}#{(attrs.empty? ? "" : Rusp.tag_attributes(attrs))}>")
    end

    # Rusp's client (Rusp::Live events, Turbo Stream fallback): embedded by
    # `rusp build` when the app uses it.
    def rusp_javascript_tag
      Rusp.raw("<script src=\"#{Rusp.asset_path("/rusp.js")}\" defer></script>")
    end

    # The vendored Turbo (MIT, 37signals), embedded when this helper appears
    # in a view.
    def turbo_include_tag
      Rusp.raw("<script type=\"module\" src=\"#{Rusp.asset_path("/turbo.min.js")}\"></script>")
    end

    # ---- forms ------------------------------------------------------------------------

    # <%= form_with model: @post, multipart: true, class: "card", data: { turbo: false } do |f| %>
    # model: [@post, @comment] posts to the nested path.
    def form_with(__o, model: nil, url: nil, method: nil, scope: nil, multipart: false, local: true, **attrs)
      target = url
      verb = method
      obj = model
      if model.is_a?(Array)
        obj = model.last
        target ||= url_for(model)
        verb ||= obj.persisted? ? :patch : :post
      elsif model
        target ||= model.persisted? ? Rusp.path_for(model) : "/" + model.class.table_name.to_s
        verb ||= model.persisted? ? :patch : :post
      end
      verb ||= :post
      m = verb.to_s.downcase
      enc = multipart ? " enctype=\"multipart/form-data\"" : ""
      __o << "<form method=\"#{m == "get" ? "get" : "post"}\" action=\"#{Rusp.escape_html(target.to_s)}\"#{enc}#{(attrs.empty? ? "" : Rusp.tag_attributes(attrs))}>"
      __o << "<input type=\"hidden\" name=\"_method\" value=\"#{m}\">" unless m == "get" || m == "post"
      __o << "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{form_authenticity_token}\">" unless m == "get"
      sc = scope ? scope.to_s : (obj ? Record.underscore(obj.class.name.to_s.split("::").last.to_s) : "")
      yield FormBuilder.new(self, obj, sc)
      __o << "</form>"
      ""
    end

    # options_for_select([["Label", "v"], "w"], "v") / ({ "Label" => "v" }, selected): <option> tags
    def options_for_select(container, selected = nil)
      sel = selected.is_a?(Array) ? selected.map(&:to_s) : [selected.to_s]
      out = +""
      list = container.is_a?(Hash) ? container.to_a : container.to_a
      list.each do |c|
        label = c.is_a?(Array) ? c[0].to_s : c.to_s
        value = c.is_a?(Array) ? c[1].to_s : c.to_s
        mark = !selected.nil? && sel.include?(value) ? " selected" : ""
        out << "<option value=\"" << Rusp.escape_html(value) << "\"" << mark << ">" << Rusp.escape_html(label) << "</option>\n"
      end
      Rusp.raw(out)
    end

    # options_from_collection_for_select(Author.all, :id, :name, selected)
    def options_from_collection_for_select(collection, value_method, text_method, selected = nil)
      pairs = [["", ""]].first(0)
      collection.each { |item| pairs << [Rusp.attribute_of(item, text_method.to_s).to_s, Rusp.attribute_of(item, value_method.to_s).to_s] }
      options_for_select(pairs, selected)
    end

    # form_for(@post) / form_for(resource, as: :user, url: session_path(:user), html: { method: :post, class: "x" })
    # / form_for(:search, url: "/search"): form_with's form, with the id and
    # usual class (new_post / edit_post_1) unless html: names them.
    def form_for(__o, record, as: nil, url: nil, method: nil, html: nil, multipart: false, **_opts, &blk)
      attrs = {}
      verb = method
      unless html.nil?
        html.each do |k, v|
          if k.to_s == "method"
            verb = v
          elsif k.to_s == "multipart"
            multipart = v ? true : false
          else
            attrs[k] = v
          end
        end
      end
      obj = record.is_a?(Symbol) || record.is_a?(String) ? nil : record
      scope = as.nil? ? (obj.nil? ? record.to_s : nil) : as.to_s
      unless obj.nil? || obj.is_a?(Array)
        key = Record.underscore(obj.class.name.to_s.split("::").last.to_s)
        base = obj.persisted? ? "edit_#{key}" : "new_#{key}"
        attrs[:class] = base unless attrs.key?(:class)
        attrs[:id] = obj.persisted? ? "#{base}_#{obj.id}" : base unless attrs.key?(:id)
      end
      form_with(__o, model: obj, url: url, method: verb, scope: scope, multipart: multipart, **attrs, &blk)
    end

    # ---- text -------------------------------------------------------------------------

    # Removes every tag (script/style content too); the text stays escaped.
    def strip_tags(html)
      s = html.to_s
      s = s.gsub(/<(script|style)\b.*?<\/\1\s*>/im, "").gsub(/<!--.*?-->/m, "").gsub(/<\/?[a-zA-Z][^>]*>/, "")
      Rusp.raw(s.gsub("<", "&lt;").gsub(">", "&gt;"))
    end

    # sanitize(html) keeps an allowlist of tags and attributes (the
    # default lists), drops scripts, event handlers and javascript: URLs.
    def sanitize(html, tags: nil, attributes: nil)
      Rusp.raw(Rusp::Sanitizer.clean(html.to_s, tags || Rusp::Sanitizer::TAGS, attributes || Rusp::Sanitizer::ATTRIBUTES))
    end

    # The HTML of a has_rich_text attribute, sanitized again on the way out
    # (`<%= @post.body %>`), in a .rusp-content element.
    def rich_text(html)
      Rusp.raw("<div class=\"rusp-content\">" + Rusp::RichText.sanitize(html) + "</div>")
    end

    # auto_link("see https://x.io or mail a@b.co") -- links URLs and emails (text is escaped).
    def auto_link(text, **attrs)
      s = Rusp.out(text)
      extra = (attrs.empty? ? "" : Rusp.tag_attributes(attrs))
      out = s.gsub(/(https?:\/\/[^\s<]+[^\s<.,;:!?)\]'"])|([\w.+-]+@[\w-]+(?:\.[\w-]+)+)/) do |m|
        if m.start_with?("http")
          "<a href=\"#{m}\"#{extra}>#{m}</a>"
        else
          "<a href=\"mailto:#{m}\"#{extra}>#{m}</a>"
        end
      end
      Rusp.raw(out)
    end

    # excerpt("The quick brown fox", "brown", radius: 4) -> "...ick brown fo..."
    def excerpt(text, phrase, radius: 100, omission: "...")
      s = text.to_s
      idx = s.downcase.index(phrase.to_s.downcase)
      return nil if idx.nil?
      from = idx - radius
      from = 0 if from < 0
      to = idx + phrase.to_s.length + radius
      to = s.length if to > s.length
      (from > 0 ? omission : "") + s[from, to - from].to_s + (to < s.length ? omission : "")
    end

    # highlight("Ruby is fun", "fun") -> "Ruby is <mark>fun</mark>" (case-insensitive, escaped)
    def highlight(text, phrases, highlighter: nil)
      if phrases.is_a?(Symbol) # highlight(code, :ruby): syntax highlighting (rusp/view/highlight)
        if defined?(Rusp::Highlight)
          return Rusp.raw(Rusp::Highlight.html(text.to_s, phrases.to_s))
        else
          return Rusp.raw(Rusp.escape_html(text.to_s))
        end
      end
      s = Rusp.out(text)
      list = phrases.is_a?(Array) ? phrases.map(&:to_s) : [phrases.to_s]
      list.each do |ph|
        next if ph.empty?
        e = Rusp.escape_html(ph)
        low = s.downcase
        pe = e.downcase
        out = +""
        pos = 0
        while (i = low.index(pe, pos))
          out << s[pos, i - pos].to_s
          found = s[i, pe.length].to_s
          out << (highlighter.nil? ? "<mark>" + found + "</mark>" : highlighter.to_s.gsub("\\1", found))
          pos = i + pe.length
        end
        out << s[pos, s.length - pos].to_s
        s = out
      end
      Rusp.raw(s)
    end

    # cycle("odd", "even") alternates on each call (per named cycle).
    def cycle(*values, name: "default")
      c = @rusp_cycles
      if c.nil?
        c = { "" => 0 }
        c.delete("")
        @rusp_cycles = c
      end
      i = (c[name.to_s] || -1) + 1
      c[name.to_s] = i
      values[i % values.length].to_s
    end

    def reset_cycle(name = "default")
      c = @rusp_cycles
      c.delete(name.to_s) if c
    end

    # ---- numbers ----------------------------------------------------------------------

    # number_with_precision(111.2345, precision: 2) -> "111.23"
    def number_with_precision(n, precision: 3, delimiter: "", separator: ".", strip_insignificant_zeros: false)
      Rusp.format_number(n.to_f, precision.to_i, delimiter.to_s, separator.to_s, strip_insignificant_zeros)
    end

    # number_to_currency(1234.5) -> "$1,234.50"; units and separators come
    # from the locale (number.currency.format.*) unless given.
    def number_to_currency(n, unit: nil, precision: nil, delimiter: nil, separator: nil, format: nil, locale: nil)
      loc = (locale || self.locale).to_s
      u = unit || Rusp::I18n.lookup(loc, "number.currency.format.unit") || "$"
      pr = precision || (Rusp::I18n.lookup(loc, "number.currency.format.precision") || "2").to_i
      de = delimiter || Rusp::I18n.lookup(loc, "number.currency.format.delimiter") || ","
      se = separator || Rusp::I18n.lookup(loc, "number.currency.format.separator") || "."
      f = (format || Rusp::I18n.lookup(loc, "number.currency.format.format") || "%u%n").to_s
      v = n.to_f
      num = Rusp.format_number(v.abs, pr.to_i, de.to_s, se.to_s, false)
      s = f.gsub("%u", u.to_s).gsub("%n", num)
      v < 0 ? "-" + s : s
    end

    def number_to_percentage(n, precision: 3, strip_insignificant_zeros: false)
      Rusp.format_number(n.to_f, precision.to_i, "", ".", strip_insignificant_zeros) + "%"
    end

    # number_to_human_size(1234567) -> "1.18 MB" (three significant digits)
    def number_to_human_size(n, precision: 3)
      bytes = n.to_f
      loc = locale.to_s
      units = %w[byte kb mb gb tb pb]
      if bytes.abs < 1024
        k = bytes.to_i == 1 ? "one" : "other"
        u = Rusp::I18n.lookup(loc, "number.human.storage_units.units.byte." + k) || (k == "one" ? "Byte" : "Bytes")
        return "#{bytes.to_i} #{u}"
      end
      exp = 0
      v = bytes
      while v.abs >= 1024 && exp < units.length - 1
        v /= 1024.0
        exp += 1
      end
      digits = v.abs >= 100 ? 0 : (v.abs >= 10 ? 1 : 2)
      digits = precision.to_i - 3 + digits
      digits = 0 if digits < 0
      num = Rusp.format_number(v, digits, "", Rusp::I18n.lookup(loc, "number.format.separator") || ".", true)
      "#{num} #{Rusp::I18n.lookup(loc, "number.human.storage_units.units." + units[exp].to_s)}"
    end

    # ---- dates and times ---------------------------------------------------------------

    # distance_of_time_in_words(from, to) -> "about 2 hours" (localized)
    def distance_of_time_in_words(from, to = nil, include_seconds: false)
      a = Rusp.to_time(from)
      b = to.nil? ? Time.now : Rusp.to_time(to)
      return "" if a.nil? || b.nil?
      secs = (b - a).abs
      mins = (secs / 60.0).round
      s = secs.round
      sc = "datetime.distance_in_words."
      if mins <= 1
        unless include_seconds
          return mins == 0 ? dt_words(sc + "less_than_x_minutes", 1) : dt_words(sc + "x_minutes", mins)
        end
        return dt_words(sc + "less_than_x_seconds", 5) if s <= 4
        return dt_words(sc + "less_than_x_seconds", 10) if s <= 9
        return dt_words(sc + "less_than_x_seconds", 20) if s <= 19
        return dt_words(sc + "half_a_minute", nil) if s <= 39
        return dt_words(sc + "less_than_x_minutes", 1) if s <= 59
        return dt_words(sc + "x_minutes", 1)
      end
      return dt_words(sc + "x_minutes", mins) if mins < 45
      return dt_words(sc + "about_x_hours", 1) if mins < 90
      return dt_words(sc + "about_x_hours", (mins / 60.0).round) if mins < 1440
      return dt_words(sc + "x_days", 1) if mins < 2520
      return dt_words(sc + "x_days", (mins / 1440.0).round) if mins < 43_200
      return dt_words(sc + "about_x_months", (mins / 43_200.0).round) if mins < 86_400
      return dt_words(sc + "x_months", (mins / 43_200.0).round) if mins < 525_600
      years = mins / 525_600
      rem = mins % 525_600
      if rem < 131_400
        dt_words(sc + "about_x_years", years)
      elsif rem < 394_200
        dt_words(sc + "over_x_years", years)
      else
        dt_words(sc + "almost_x_years", years + 1)
      end
    end

    def dt_words(key, count)
      count.nil? ? Rusp::I18n.t(key, locale: locale) : Rusp::I18n.t(key, count: count, locale: locale)
    end

    # ---- i18n -------------------------------------------------------------------------

    # t("posts.created", title: x) / t(".title") (lazy: <controller>.<action>.title)
    # / t("inbox", count: n). A missing key renders as
    # <span class="translation_missing">.
    def t(key, **opts)
      k = key.to_s
      k = @controller_path.to_s.tr("/", ".") + "." + @action_name.to_s + k if k.start_with?(".")
      opts[:locale] = locale unless opts.key?(:locale)
      html = k.end_with?("_html") || k.end_with?(".html")
      if html
        esc = opts.dup
        # Every interpolated value escaped -- count too unless it is a number
        # (t("x_html", count: params[:n]) interpolated it raw), and a String
        # default (one of fallback keys stays as is).
        opts.each do |kk, vv|
          next if kk == :locale || kk == :scope
          next if kk == :count && (vv.is_a?(Integer) || vv.is_a?(Float))
          next if kk == :default && !vv.is_a?(String)
          esc[kk] = Rusp.out(vv)
        end
        v = Rusp::I18n.translate_or_nil(k, esc)
        return Rusp.raw(v) unless v.nil?
      end
      v = Rusp::I18n.translate_or_nil(k, opts)
      return v unless v.nil?
      loc = (opts[:locale] || locale).to_s
      return "translation missing: #{loc}.#{k}" unless @rendering_view
      label = k.split(".").last.to_s.tr("_", " ").capitalize
      Rusp.raw("<span class=\"translation_missing\" title=\"translation missing: #{Rusp.escape_html(loc + "." + k)}\">#{Rusp.escape_html(label)}</span>")
    end

    def translate(key, **opts)
      t(key, **opts)
    end

    # l(post.created_at, format: :short)
    def l(value, format: :default)
      Rusp::I18n.l(value, format: format, locale: locale)
    end

    def localize(value, format: :default)
      l(value, format: format)
    end

    # The locale of this request (or job/mail): set with `self.locale = x`
    # in a before_action; unknown locales are ignored.
    def locale
      b = Rusp::I18n.block_locale
      return b unless b.empty?
      lo = @rusp_locale
      lo.nil? ? Rusp::I18n.locale : lo
    end

    def locale=(l)
      s = l.to_s
      @rusp_locale = s if !s.empty? && Rusp::I18n.available_locales.include?(s)
    end

    def rusp_page_link(base, keep, param, n, label, rel)
      q = (keep + ["#{param}=#{n}"]).join("&")
      r = rel.empty? ? "" : " rel=\"#{rel}\""
      "<a href=\"#{Rusp.escape_html(base + "?" + q)}\"#{r}>#{label}</a>"
    end

    # ---- pagination -------------------------------------------------------------------

    # paginate(@page) -- links for anything with current_page/total_pages
    # (other query parameters are kept). Labels: views.pagination.*
    def paginate(collection, param: "page", window: 2)
      cur = collection.current_page.to_i
      total = collection.total_pages.to_i
      return Rusp.raw("") if total <= 1
      req = request
      base = req.nil? ? "" : req.path
      keep = []
      if req && !req.query_string.empty?
        req.query_string.split("&").each { |pair| keep << pair unless pair.start_with?(param + "=") || pair.empty? }
      end
      out = +"<nav class=\"pagination\" aria-label=\"Pagination\">"
      prev_label = Rusp.escape_html(Rusp::I18n.t("views.pagination.previous", locale: locale))
      next_label = Rusp.escape_html(Rusp::I18n.t("views.pagination.next", locale: locale))
      gap = "<span class=\"gap\">#{Rusp.escape_html(Rusp::I18n.t("views.pagination.truncate", locale: locale))}</span>"
      out << (cur > 1 ? rusp_page_link(base, keep, param, cur - 1, prev_label, "prev") : "<span class=\"disabled\">#{prev_label}</span>")
      last_shown = 0
      (1..total).each do |n|
        next unless n == 1 || n == total || (n - cur).abs <= window
        out << gap if last_shown > 0 && n > last_shown + 1
        out << (n == cur ? "<span class=\"current\" aria-current=\"page\">#{n}</span>" : rusp_page_link(base, keep, param, n, n.to_s, ""))
        last_shown = n
      end
      out << (cur < total ? rusp_page_link(base, keep, param, cur + 1, next_label, "next") : "<span class=\"disabled\">#{next_label}</span>")
      out << "</nav>"
      Rusp.raw(out)
    end
  end

  # Is `x` a list to render as a collection (Array, Relation, any Enumerable)?
  def self.collection?(x)
    return false if x.nil? || x.is_a?(Hash) || x.is_a?(String)
    x.is_a?(Array) || x.is_a?(Enumerable)
  end

  # Post -> "posts/post", Admin::User -> "admin/users/user"
  def self.partial_for(obj)
    raise Error, "render: nothing to render (nil)" if obj.nil?
    parts = Record.underscore(obj.class.name.to_s).split("/")
    base = parts.pop.to_s
    (parts + [Inflect.pluralize(base), base]).join("/")
  end

  # A fragment's key: records by cache_key ("posts/5"), arrays joined.
  def self.cache_key_for(key)
    if key.is_a?(Array)
      key.map { |k| Rusp.cache_key_for(k) }.join("/")
    elsif key.is_a?(Record)
      key.cache_key
    else
      key.to_s
    end
  end

  # ... and its version: the records' cache_version (updated_at), joined;
  # "" when no record is named.
  #: (untyped) -> String
  def self.cache_version_for(key)
    if key.is_a?(Array)
      v = +""
      key.each do |k|
        x = Rusp.cache_version_for(k)
        next if x.empty?
        v << "-" unless v.empty?
        v << x
      end
      v
    elsif key.is_a?(Record)
      key.cache_version.to_s
    else
      ""
    end
  end

  # Fixed-point formatting with a thousands delimiter.
  def self.format_number(v, precision, delimiter, separator, strip_zeros)
    s = precision > 0 ? format("%.#{precision}f", v) : v.round.to_s
    neg = s.start_with?("-")
    s = s[1..].to_s if neg
    int, frac = s.split(".", 2)
    int = int.to_s
    unless delimiter.empty?
      int = int.reverse.scan(/\d{1,3}/).join(delimiter).reverse
    end
    f = frac.to_s
    f = f.sub(/0+\z/, "") if strip_zeros
    (neg ? "-" : "") + int + (f.empty? ? "" : separator + f)
  end

  # Percent-encoding for URI components (spaces as %20, not +).
  def self.uri_escape(s)
    s.gsub(/[^A-Za-z0-9\-._~]/) { |c| c.bytes.map { |b| "%%%02X" % b }.join }
  end

  # The allowlist sanitizer behind `sanitize`.
  # Rich text (has_rich_text, with no separate table):
  # the HTML an editor produces, kept to the sanitizer's allowlist.
  module RichText
    #: (untyped) -> String
    def self.sanitize(html)
      return "" if html.nil?
      Sanitizer.clean(html.to_s, Sanitizer::TAGS, Sanitizer::ATTRIBUTES)
    end
  end

  module Sanitizer
    TAGS = %w[a abbr acronym address b big blockquote br cite code dd del dfn div dl dt em h1 h2 h3 h4 h5 h6 hr i img
              ins kbd li mark ol p pre q s samp small span strike strong sub sup table tbody td tfoot th thead tr tt u ul var]
    ATTRIBUTES = %w[abbr alt cite class datetime height href lang name src title width xml:lang]
    PROTOCOLS = %w[http https mailto tel]
    DROP_CONTENT = %w[script style iframe object embed template noscript]

    def self.clean(html, tags, attributes)
      out = +""
      i = 0
      n = html.length
      while i < n
        lt = html.index("<", i)
        if lt.nil?
          out << html[i, n - i].to_s.gsub(">", "&gt;")
          break
        end
        out << html[i, lt - i].to_s.gsub(">", "&gt;")
        rest = html[lt, n - lt].to_s
        if rest.start_with?("<!--")
          e = html.index("-->", lt + 4)
          i = e.nil? ? n : e + 3
          next
        end
        m = rest.match(/\A<(\/?)([a-zA-Z][a-zA-Z0-9]*)((?:\s+[^\s"'>\/=]+(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'=<>`]+))?)*)\s*\/?>/)
        if m.nil?
          out << "&lt;"
          i = lt + 1
          next
        end
        name = m[2].to_s.downcase
        closing = !m[1].to_s.empty?
        i = lt + m[0].to_s.length
        if DROP_CONTENT.include?(name)
          unless closing
            e = html.downcase.index("</" + name, i)
            if e.nil?
              i = n
            else
              gt = html.index(">", e)
              i = gt.nil? ? n : gt + 1
            end
          end
          next
        end
        next unless tags.include?(name)
        if closing
          out << "</" << name << ">"
          next
        end
        out << "<" << name
        m[3].to_s.scan(/([^\s"'>\/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/).each do |a|
          an = a[0].to_s.downcase
          next unless attributes.include?(an)
          val = Sanitizer.decode((a[1] || a[2] || a[3] || "").to_s)
          next if (an == "href" || an == "src" || an == "cite") && !Sanitizer.safe_url?(val)
          out << " " << an << "=\"" << Rusp.escape_html(val) << "\""
        end
        out << ">"
      end
      out
    end

    def self.decode(s)
      return s unless s.include?("&")
      s.gsub(/&#[xX]([0-9a-fA-F]+);?|&#(\d+);?|&(amp|lt|gt|quot|apos|colon|Tab|NewLine);/) do |m|
        if m.start_with?("&#x") || m.start_with?("&#X")
          m.delete_prefix("&#x").delete_prefix("&#X").delete_suffix(";").to_i(16).chr(Encoding::UTF_8)
        elsif m.start_with?("&#")
          m.delete_prefix("&#").delete_suffix(";").to_i.chr(Encoding::UTF_8)
        else
          case m
          when "&amp;" then "&"
          when "&lt;" then "<"
          when "&gt;" then ">"
          when "&quot;" then "\""
          when "&apos;" then "'"
          when "&colon;" then ":"
          when "&Tab;" then "\t"
          else "\n"
          end
        end
      end
    end

    # Relative URLs, and absolute ones with an allowed scheme.
    def self.safe_url?(v)
      s = v.gsub(/[\x00-\x20]/, "").downcase
      colon = s.index(":")
      return true if colon.nil?
      slash = s.index("/") || s.length
      q = s.index("?") || s.length
      h = s.index("#") || s.length
      return true if colon > slash || colon > q || colon > h
      PROTOCOLS.include?(s[0, colon].to_s)
    end
  end
end
