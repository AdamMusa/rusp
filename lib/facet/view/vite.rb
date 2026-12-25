# Vite in templates: the tag helpers of vite_rails (vite_client_tag,
# vite_javascript_tag, vite_stylesheet_tag, ...) over a frontend that
# `facet build` built once and embedded in the binary.
#
#   <%= vite_client_tag %>                 <%# development: Vite's HMR client %>
#   <%= vite_react_refresh_tag %>          <%# development: @vitejs/plugin-react's preamble %>
#   <%= vite_javascript_tag "inertia" %>   <%# src/inertia.jsx: script, modulepreloads, its CSS %>
#   <%= vite_stylesheet_tag "styles.css" %>
#   <img src="<%= vite_asset_path "images/logo.svg" %>">
#
# In production (no FACET_VITE_DEV_SERVER) the helpers read the build's
# manifest, which `facet build` turned into the tables below
# (build/vite.rb): an entry's hashed file, the chunks it imports (as
# <link rel="modulepreload">) and every stylesheet of the entry and of
# those chunks. Under `facet server` the frontend's dev server runs beside
# the app and FACET_VITE_DEV_SERVER names it: the helpers point at its
# source URLs and hot reload works.
#
# Loaded only by apps with a frontend (or that call a vite_ helper).
module Facet
  # Entry names as templates write them -> the manifest key (the path
  # under the frontend's root): "inertia", "inertia.jsx",
  # "src/inertia.jsx" -> "src/inertia.jsx".
  VITE_ALIASES = Params.table
  # Manifest key -> output file under the base ("assets/inertia-BB63yJlG.js").
  VITE_FILES = Params.table
  # Manifest key -> its stylesheets, comma-separated output files.
  VITE_CSS = Params.table
  # Manifest key -> the chunks it imports, comma-separated manifest keys.
  VITE_IMPORTS = Params.table
  # Where the frontend's files are served ("/vite/").
  $facet_vite_base = "/vite/"
  $facet_vite_dev = nil

  #: (String) -> void
  def self.vite_base(base)
    $facet_vite_base = base
    $facet_spa_index = base + "index.html"
  end

  #: (String, String) -> void
  def self.vite_alias(name, key)
    VITE_ALIASES[name] = key unless VITE_ALIASES.key?(name)
  end

  #: (String, String, String, String) -> void
  def self.vite_chunk(key, file, css, imports)
    VITE_FILES[key] = file
    VITE_CSS[key] = css unless css.empty?
    VITE_IMPORTS[key] = imports unless imports.empty?
  end

  # The dev server's origin under `facet server` ("http://localhost:5173"),
  # or "" (production: the embedded build).
  #: () -> String
  def self.vite_dev_server
    d = $facet_vite_dev
    return d if d
    d = ENV["FACET_VITE_DEV_SERVER"].to_s.delete_suffix("/")
    $facet_vite_dev = d
    d
  end

  #: () -> bool
  def self.vite_dev?
    !Facet.vite_dev_server.empty?
  end

  #: (String) -> String
  def self.vite_key(name)
    n = name.delete_prefix("/")
    VITE_ALIASES[n] || n
  end

  # The URL of a file under the base: the dev server's in development,
  # the embedded (asset host) one otherwise.
  #: (String) -> String
  def self.vite_url(path)
    d = Facet.vite_dev_server
    return d + $facet_vite_base + path unless d.empty?
    Facet.with_asset_host($facet_vite_base + path)
  end

  # "" for an entry the build does not have.
  #: (String) -> String
  def self.vite_file_url(name)
    key = Facet.vite_key(name)
    return Facet.vite_url(key) if Facet.vite_dev?
    f = VITE_FILES[key]
    f.nil? ? "" : Facet.vite_url(f)
  end

  # The chunks `key` imports, depth first, each once.
  #: (String, Array[String]) -> void
  def self.vite_collect_imports(key, seen)
    imps = VITE_IMPORTS[key]
    return if imps.nil?
    imps.split(",").each do |k|
      next if seen.include?(k)
      seen << k
      Facet.vite_collect_imports(k, seen)
    end
  end

  # The stylesheets of an entry and of every chunk it imports, each once.
  #: (String) -> Array[String]
  def self.vite_stylesheets(key)
    keys = [key]
    Facet.vite_collect_imports(key, keys)
    out = [""]
    out.pop
    keys.each do |k|
      css = VITE_CSS[k]
      next if css.nil?
      css.split(",").each { |c| out << c unless out.include?(c) }
    end
    out
  end

  class Controller
    # Vite's client (HMR) in development; nothing in production.
    def vite_client_tag(crossorigin: "anonymous")
      return Facet.raw("") unless Facet.vite_dev?
      Facet.raw("<script src=\"#{Facet.escape_html(Facet.vite_url("@vite/client"))}\" type=\"module\"#{vite_nonce_attr}></script>")
    end

    # @vitejs/plugin-react's preamble (Fast Refresh) in development;
    # nothing in production. Only for apps that use the plugin.
    def vite_react_refresh_tag
      return Facet.raw("") unless Facet.vite_dev?
      url = Facet.vite_url("@react-refresh")
      Facet.raw("<script type=\"module\"#{vite_nonce_attr}>\n" \
                "import RefreshRuntime from #{JSON.generate(url)}\n" \
                "RefreshRuntime.injectIntoGlobalHook(window)\n" \
                "window.$RefreshReg$ = () => {}\n" \
                "window.$RefreshSig$ = () => (type) => type\n" \
                "window.__vite_plugin_react_preamble_installed__ = true\n" \
                "</script>")
    end

    # A script tag per entry; in production also a modulepreload link per
    # chunk the entry imports and a stylesheet link per CSS file it
    # pulls in (skip_preload_tags:, skip_style_tags: leave them out).
    def vite_javascript_tag(*names, type: "module", crossorigin: "anonymous", skip_preload_tags: false, skip_style_tags: false, defer: false)
      na = vite_nonce_attr
      co = crossorigin.to_s.empty? ? "" : " crossorigin=\"#{Facet.escape_html(crossorigin.to_s)}\""
      out = +""
      names.each do |n|
        name = n.to_s
        key = Facet.vite_key(name)
        if Facet.vite_dev?
          out << "<script src=\"" << Facet.escape_html(Facet.vite_url(key)) << "\" type=\"" << Facet.escape_html(type.to_s) << "\"#{co}#{na}></script>\n"
          next
        end
        file = VITE_FILES[key]
        if file.nil?
          out << "<!-- vite: no entry #{Facet.escape_html(name)} in the build (facet build) -->\n"
          next
        end
        out << "<script src=\"" << Facet.escape_html(Facet.vite_url(file)) << "\" type=\"" << Facet.escape_html(type.to_s) << "\"#{co}#{defer ? " defer" : ""}#{na}></script>\n"
        unless skip_preload_tags
          imports = [""]
          imports.pop
          Facet.vite_collect_imports(key, imports)
          imports.each do |k|
            f = VITE_FILES[k]
            next if f.nil? || f.end_with?(".css")
            out << "<link rel=\"modulepreload\" href=\"" << Facet.escape_html(Facet.vite_url(f)) << "\"#{co}#{na}>\n"
          end
        end
        unless skip_style_tags
          Facet.vite_stylesheets(key).each do |c|
            out << "<link rel=\"stylesheet\" href=\"" << Facet.escape_html(Facet.vite_url(c)) << "\"#{na}>\n"
          end
        end
      end
      Facet.raw(out.chomp)
    end

    def vite_typescript_tag(*names, **opts)
      vite_javascript_tag(*names, **opts)
    end

    # A stylesheet entry (an input of its own, e.g. "styles.css").
    def vite_stylesheet_tag(*names, media: "screen")
      out = +""
      m = media.to_s.empty? ? "" : " media=\"#{Facet.escape_html(media.to_s)}\""
      names.each do |n|
        url = Facet.vite_file_url(n.to_s)
        if url.empty?
          out << "<!-- vite: no stylesheet #{Facet.escape_html(n.to_s)} in the build (facet build) -->\n"
          next
        end
        out << "<link rel=\"stylesheet\" href=\"" << Facet.escape_html(url) << "\"#{m}#{vite_nonce_attr}>\n"
      end
      Facet.raw(out.chomp)
    end

    # The URL of a file of the frontend (an image an entry imports, or
    # any manifest key).
    def vite_asset_path(name)
      url = Facet.vite_file_url(name.to_s)
      url.empty? ? Facet.vite_url(name.to_s.delete_prefix("/")) : url
    end

    def vite_image_tag(name, alt: "", **attrs)
      Facet.raw("<img src=\"#{Facet.escape_html(vite_asset_path(name))}\" alt=\"#{Facet.escape_html(alt.to_s)}\"#{(attrs.empty? ? "" : Facet.tag_attributes(attrs))}>")
    end

    private

    def vite_nonce_attr
      return "" if $facet_csp_nonce_policy.empty?
      nonce = content_security_policy_nonce
      nonce.empty? ? "" : " nonce=\"#{Facet.escape_html(nonce)}\""
    end
  end
end
