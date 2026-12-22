# The `facet` command: project generator, code generators and build tool.
# It is itself a Spinel program (see cli/build.sh), so it ships as one
# native binary too.
#
#   facet new blog
#   facet generate scaffold Post title:string body:text published:boolean
#   facet generate model Comment post:references body:text
#   facet generate controller Pages home about
#   facet build            # -> bin/<app>, one self-contained executable
#   facet server           # build, then run in development mode
#   facet routes | facet db:migrate
require_relative "config"
require "yaml"
require "digest"

module FacetCLI
  CONTENT_TYPES = {
    ".css" => "text/css; charset=utf-8", ".js" => "text/javascript; charset=utf-8",
    ".html" => "text/html; charset=utf-8", ".txt" => "text/plain; charset=utf-8",
    ".json" => "application/json", ".svg" => "image/svg+xml", ".png" => "image/png",
    ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".gif" => "image/gif",
    ".ico" => "image/x-icon", ".webp" => "image/webp", ".woff2" => "font/woff2",
    ".map" => "application/json", ".xml" => "application/xml", ".pdf" => "application/pdf"
  }

  def self.say(msg)
    puts msg
    $stdout.flush
  end

  def self.die(msg)
    $stderr.puts "facet: #{msg}"
    exit(1)
  end

  def self.write(path, content, force: false)
    if File.exist?(path) && !force
      say "   identical  #{path}" if File.read(path) == content
      say "        skip  #{path} (exists)" unless File.read(path) == content
      return
    end
    mkdir_p(File.dirname(path))
    File.write(path, content)
    say "      create  #{path}"
  end

  def self.mkdir_p(dir)
    return if dir.empty? || dir == "." || Dir.exist?(dir)
    mkdir_p(File.dirname(dir))
    Dir.mkdir(dir)
  end

  # ---- names -------------------------------------------------------------------

  def self.underscore(s)
    s.gsub(/([a-z\d])([A-Z])/, "\\1_\\2").gsub("::", "/").downcase
  end

  def self.camelize(s)
    s.split("/").map { |p| p.split("_").map(&:capitalize).join }.join("::")
  end

  def self.pluralize(w)
    if w.end_with?("y") && !"aeiou".include?(w[w.length - 2].to_s) then w[0, w.length - 1] + "ies"
    elsif w.end_with?("s") then w
    elsif w.end_with?("x") || w.end_with?("ch") || w.end_with?("sh") then w + "es"
    else w + "s"
    end
  end

  def self.humanize(s)
    s.delete_suffix("_id").tr("_", " ").capitalize
  end

  # ---- ERB -> Ruby -------------------------------------------------------------

  # Block helpers whose `do ... end` body is captured from the output buffer:
  # `<%= render "card" do %>`, `<% content_for :title do %>`, `<% cache @post do %>`.
  # The compiler passes the buffer (`__o`) as the first argument.
  BLOCK_HELPERS = {
    "render" => "view_render_block", "content_for" => "content_for_block", "cache" => "cache_block",
    "turbo_frame_tag" => "turbo_frame_tag_block", "link_to" => "link_to_block",
    "content_tag" => "content_tag_block", "slot" => "slot_block", "button_tag" => "button_tag_block"
  }
  # Of those, the ones that make sense in a non-output tag (`<% ... do %>`).
  STATEMENT_BLOCK_HELPERS = %w[content_for cache slot]
  RUBY_WORDS = %w[if unless else elsif end do while until for in and or not then case when begin rescue ensure
                  return yield self nil true false def class module super next break redo retry defined? alias undef
                  __o __content locals local_assigns]
  # Render options that are never partial locals.
  RENDER_OPTIONS = %w[partial collection locals object as layout status content_type json html plain body location
                      spacer_template formats template cached target targets method]

  # Rewrites one Ruby snippet from a template, outside string literals:
  #   render ...        -> view_render ...   (partials with locals, collections, components)
  #   yield / yield :x  -> layout content / facet_yield(:x)   (content_for, slots)
  #   t(".key")         -> t("posts.index.key")               (lazy lookup, resolved now)
  #   tag(:br)          -> facet_tag_legacy(:br)              (tag.div stays the builder)
  # and collects the bare identifiers it reads (for partial locals).
  def self.rewrite_code(code, kind, scope, idents)
    out = +""
    i = 0
    n = code.length
    while i < n
      c = code[i].to_s
      if c == "\"" || c == "'"
        j = i + 1
        while j < n && code[j].to_s != c
          j += 1 if code[j].to_s == "\\"
          j += 1
        end
        out << code[i, j - i + 1].to_s
        i = j + 1
      elsif c.match?(/[a-z_]/)
        j = i
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        j += 1 if j < n && (code[j].to_s == "?" || code[j].to_s == "!") && code[j + 1].to_s != "="
        word = code[i, j - i].to_s
        prev = i > 0 ? code[i - 1].to_s : ""
        rest = code[j, n - j].to_s
        bare = !prev.match?(/[\w.@$:]/) && !(rest.start_with?(":") && !rest.start_with?("::"))
        if !bare
          out << word
        elsif word == "render"
          out << "view_render"
        elsif word == "yield"
          if rest.match?(/\A\s*[(:]/)
            out << "facet_yield"
          elsif kind == "layout"
            out << "Facet.raw(__content)"
          else
            out << "facet_yield(nil)"
          end
        elsif word == "t" && !scope.empty? && (m = rest.match(/\A(\(\s*|\s+)(["'])\./))
          out << "t" << m[1].to_s << m[2].to_s << scope << "."
          j += m[0].to_s.length
        elsif word == "tag" && rest.match?(/\A(\(\s*|\s+):\w/)
          out << "facet_tag_legacy"
        else
          out << word
          idents << word unless rest.start_with?("(") || idents.include?(word)
        end
        i = j
      elsif c == "@" || c == "$" || c == ":"
        # an ivar, global or symbol: copy its name as is
        j = i + 1
        j += 1 if c == ":" && code[j].to_s == ":"
        j += 1 while j < n && code[j].to_s.match?(/\w/)
        out << code[i, j - i].to_s
        i = j
      elsif c == "#"
        out << code[i, n - i].to_s # a comment to the end of the snippet
        i = n
      else
        out << c
        i += 1
      end
    end
    out
  end

  # Compiles one template to the body of a method that appends to `__o`.
  # Rails semantics: <%= %> escapes (unless the value is SafeString),
  # <%== %> does not, <%# %> is a comment, -%> eats the newline after it.
  # `<%= helper ... do |f| %>` becomes `helper(__o, ...) do |f|`, so block
  # helpers (form_with) write straight into the buffer. `kind` is one of
  # view, layout, partial, live, component; text templates (`.text.erb`)
  # do not escape.
  def self.compile_erb(src, path, kind = "view", scope = "", text = false, idents = [])
    out = +""
    pos = 0
    n = src.length
    lineno = 1
    while pos < n
      open_at = src.index("<%", pos)
      text_part = open_at ? src[pos, open_at - pos] : src[pos..]
      text_part = text_part.to_s
      out << "    __o << #{text_part.dump}\n" unless text_part.empty?
      lineno += text_part.count("\n")
      break unless open_at
      close_at = src.index("%>", open_at + 2)
      die("#{path}:#{lineno}: unclosed <%") unless close_at
      tag = src[open_at + 2, close_at - open_at - 2].to_s
      trim = tag.end_with?("-")
      tag = tag[0, tag.length - 1] if trim
      tag_line = lineno
      lineno += tag.count("\n")
      if tag.start_with?("#")
        # comment
      elsif tag.start_with?("==")
        out << "    __o << (#{rewrite_code(tag[2..].to_s.strip, kind, scope, idents)}).to_s\n"
      elsif tag.start_with?("=")
        code = tag[1..].to_s.strip
        block = compile_block_helper(code, kind, scope, idents, path, tag_line, false)
        if !block.empty?
          out << block
        elsif code == "yield" && kind == "layout"
          out << "    __o << __content\n"
        elsif text
          out << "    __o << (#{rewrite_code(code, kind, scope, idents)}).to_s\n"
        else
          out << "    __o << Facet.out(#{rewrite_code(code, kind, scope, idents)})\n"
        end
      else
        code = (tag.start_with?("-") ? tag[1..].to_s : tag).strip
        block = compile_block_helper(code, kind, scope, idents, path, tag_line, true)
        out << (block.empty? ? "    #{rewrite_code(code, kind, scope, idents)}\n" : block)
      end
      pos = close_at + 2
      pos += 1 if trim && src[pos] == "\n"
      pos += 2 if trim && src[pos, 2] == "\r\n"
    end
    out
  end

  # `helper args do |x|` / `recv.helper(args) do |x|` -> a call that gets the
  # output buffer first. Answers "" when `code` is not such a block call.
  def self.compile_block_helper(code, kind, scope, idents, path, line, statement)
    m = code.match(/\A(?:([a-z_]\w*)\.)?([a-z_]\w*[?!]?)(.*?)\s+do\s*(\|[^|]*\|)?\z/m)
    return "" unless m
    recv = m[1].to_s
    name = m[2].to_s
    args = m[3].to_s.strip
    if args.start_with?("(") && args.end_with?(")") && args.count("(") == 1
      args = args[1, args.length - 2].to_s.strip
    end
    params = m[4].to_s
    if statement
      return "" unless recv.empty? && STATEMENT_BLOCK_HELPERS.include?(name)
    end
    args = rewrite_code(args, kind, scope, idents)
    if name == "cache" && recv.empty?
      # the template and line make two `cache @post` blocks distinct
      site = "#{path.delete_prefix("app/")}:#{line}"
      return "    cache_block(__o, #{site.dump}#{args.empty? ? "" : ", " + args}) do #{params}\n"
    end
    call = if recv == "tag" then "tag_block(__o, :#{name}#{args.empty? ? "" : ", " + args})"
           elsif !recv.empty? then "#{recv}.#{name}(__o#{args.empty? ? "" : ", " + args})"
           else "#{BLOCK_HELPERS[name] || name}(__o#{args.empty? ? "" : ", " + args})"
           end
    "    #{call} do #{params}\n"
  end

  def self.method_suffix(name)
    name.gsub(/[^a-zA-Z0-9]/, "_")
  end

  # Every key any `render`, `locals:`, turbo stream or broadcast call in the
  # app passes, so partials can read them as local variables.
  def self.local_keys
    keys = []
    files = Dir.glob("app/**/*.erb") + Dir.glob("app/**/*.rb")
    files.each do |f|
      File.read(f).each_line do |line|
        next unless line.match?(/\brender\b|locals:|turbo_stream\.|broadcast_\w+|\bcomponent\b/)
        line.scan(/(?<![:\w])([a-z_]\w*):(?!:)/).each do |k|
          key = k[0].to_s
          keys << key unless keys.include?(key) || RENDER_OPTIONS.include?(key) || RUBY_WORDS.include?(key)
        end
        line.scan(/\bas:\s*:(\w+)/).each { |k| keys << k[0].to_s unless keys.include?(k[0].to_s) }
      end
    end
    keys
  end

  # Strict locals (Rails 7.1): `<%# locals: (title:, compact: false) -%>`
  # -> [["title", nil], ["compact", "false"]]
  def self.declared_locals(src)
    m = src.match(/<%#\s*locals:\s*\((.*?)\)\s*-?%>/m)
    return [] unless m
    m[1].to_s.split(",").map do |part|
      kv = part.split(":", 2)
      d = kv[1].to_s.strip
      [kv[0].to_s.strip, d.empty? ? nil : d]
    end.select { |kv| !kv[0].to_s.empty? }
  end

  # app/views/**.{html,text,turbo_stream}.erb -> build/views.rb. Every
  # template becomes a method on Facet::Controller; the build also writes the
  # dispatch methods (`facet_view`, `facet_partial`, `facet_layout`) as plain
  # `case` statements over the template names.
  def self.compile_views
    files = Dir.glob("app/views/**/*.erb").sort
    keys = local_keys
    code = +"# Generated by `facet build` from app/views. Do not edit.\n"
    code << "class Facet::Controller\n"
    regs = []
    views = []
    partials = []
    layouts = []
    files.each do |f|
      rel = f.delete_prefix("app/views/")
      format = "html"
      if rel.end_with?(".html.erb")
        rel = rel.delete_suffix(".html.erb")
      elsif rel.end_with?(".text.erb")
        rel = rel.delete_suffix(".text.erb")
        format = "text"
      elsif rel.end_with?(".turbo_stream.erb")
        rel = rel.delete_suffix(".turbo_stream.erb")
        format = "turbo_stream"
      else
        next
      end
      dir = File.dirname(rel)
      base = File.basename(rel)
      suffix = format == "html" ? "" : "." + format
      prefix = format == "html" ? "" : format == "text" ? "t" : "s"
      src = File.read(f)
      text = format == "text"
      if dir == "layouts"
        body = compile_erb(src, f, "layout", "layouts." + base, text)
        m = "__l#{prefix}_" + method_suffix(base)
        code << "  def #{m}(__o, __content)\n#{body}    __o\n  end\n\n"
        regs << "Facet::LAYOUTS[#{(base + suffix).dump}] = :#{m}"
        layouts << [base + suffix, m]
      elsif base.start_with?("_")
        local = method_suffix(base[1..].to_s)
        key = (dir == "." ? "" : dir + "/") + base[1..].to_s
        idents = []
        body = compile_erb(src, f, "partial", key.tr("/", "."), text, idents)
        m = "__p#{prefix}_" + method_suffix(key)
        pro = +""
        declared = declared_locals(src)
        declared.each do |kv|
          next if kv[0] == local
          default = kv[1].nil? ? "nil" : kv[1].to_s
          pro << "    #{kv[0]} = locals && locals.key?(:#{kv[0]}) ? locals[:#{kv[0]}] : #{default}\n"
        end
        counters = idents.select { |w| w.end_with?("_counter") }
        (keys + counters).each do |k|
          next if k == local || !idents.include?(k) || declared.any? { |kv| kv[0] == k }
          pro << "    #{k} = locals ? locals[:#{k}] : nil\n"
        end
        pro << "    local_assigns = locals\n" if src.include?("local_assigns")
        code << "  def #{m}(__o, #{local}, locals = nil)\n#{pro}#{body}    __o\n  end\n\n"
        regs << "Facet::PARTIALS[#{(key + suffix).dump}] = :#{m}"
        partials << [key + suffix, m]
      else
        body = compile_erb(src, f, "view", rel.tr("/", "."), text)
        m = "__v#{prefix}_" + method_suffix(rel)
        code << "  def #{m}(__o)\n#{body}    __o\n  end\n\n"
        regs << "Facet::VIEWS[#{(rel + suffix).dump}] = :#{m}"
        views << [rel + suffix, m]
      end
    end
    code << dispatch_method("facet_view", "name, __o", views, "(__o)", "missing template \#{name} (app/views/\#{name}.html.erb)")
    code << dispatch_method("facet_partial", "name, __o, obj, locals", partials, "(__o, obj, locals)",
                            "missing partial \#{name} (app/views/<dir>/_<name>.html.erb)")
    code << dispatch_method("facet_layout", "name, __o, content", layouts, "(__o, content)", "missing layout \#{name}")
    [["facet_view?", views], ["facet_partial?", partials], ["facet_layout?", layouts]].each do |pair|
      list = pair[1]
      code << "  def #{pair[0]}(name)\n"
      code << (list.empty? ? "    false\n" : "    case name\n    when #{list.map { |v| v[0].dump }.join(", ")} then true\n    else false\n    end\n")
      code << "  end\n\n"
    end
    code << "end\n\n" << regs.join("\n") << "\n"
    File.write("build/views.rb", code)
    files.size
  end

  def self.dispatch_method(name, params, list, args, missing)
    s = +"  def #{name}(#{params})\n"
    unless list.empty?
      s << "    case name\n"
      list.each { |v| s << "    when #{v[0].dump} then #{v[1]}#{args}\n" }
      s << "    else\n  "
    end
    s << "    raise Facet::Error, \"#{missing}\"\n"
    s << "    end\n" unless list.empty?
    s << "  end\n\n"
    s
  end

  # Class names and public methods of the classes in `dir`.
  #   [[class, parent, [[method, arity], ...], file], ...]
  def self.scan_classes(dir)
    found = []
    Dir.glob("#{dir}/**/*.rb").sort.each do |f|
      cls = ""
      parent = ""
      priv = false
      meths = []
      File.read(f).each_line do |line|
        if (m = line.match(/^\s*class\s+([A-Z][\w:]*)\s*(?:<\s*([\w:]+))?/))
          found << [cls, parent, meths, f] unless cls.empty?
          cls = m[1].to_s
          parent = m[2].to_s
          priv = false
          meths = []
        elsif line.match?(/^\s*(private|protected)\s*$/)
          priv = true
        elsif !priv && (m = line.match(/^\s*def\s+([a-z_]\w*[?!]?)\s*(\(?)(.*)$/))
          params = m[3].to_s.sub(/\).*\z/, "").strip
          params = "" if m[2].to_s.empty? && !params.empty? && !params.match?(/\A[a-z_]/)
          meths << [m[1].to_s, params]
        end
      end
      found << [cls, parent, meths, f] unless cls.empty?
    end
    found
  end

  # app/live/*.rb (Facet::Live) and app/components/*.rb (Facet::Component)
  # -> build/live.rb: each class's template as a real method, its event
  # handlers as a `case` dispatch, and a registry of the live classes.
  LIVE_RESERVED = %w[mount handle_event handle_info handle_params initialize render terminate]
  def self.compile_live
    code = +"# Generated by `facet build` from app/live and app/components. Do not edit.\n"
    names = []
    count = 0
    (scan_classes("app/live") + scan_classes("app/components")).each do |c|
      cls = c[0].to_s
      file = c[3].to_s
      base = File.basename(file, ".rb")
      live = file.start_with?("app/live/")
      tpl = [file.sub(/\.rb\z/, ".html.erb"), "app/views/#{live ? "live" : "components"}/#{base}.html.erb"].find { |t| File.exist?(t) }
      code << "class #{cls}\n"
      if live
        names << cls
        events = c[2].reject { |mm| LIVE_RESERVED.include?(mm[0].to_s) }
        code << "  events #{events.map { |e| ":" + e[0].to_s }.join(", ")}\n" unless events.empty?
        code << "  def facet_dispatch(name, params)\n"
        unless events.empty?
          code << "    case name\n"
          events.each { |e| code << "    when #{e[0].to_s.dump} then #{e[0]}#{e[1].to_s.empty? ? "" : "(params)"}\n" }
          code << "    else\n  "
        end
        code << "    handle_event(name, params)\n"
        code << "    end\n" unless events.empty?
        code << "  end\n"
      end
      if tpl
        count += 1
        body = compile_erb(File.read(tpl), tpl, live ? "live" : "component", (live ? "live." : "components.") + base)
        code << "  def facet_template(__o)\n#{body}    __o\n  end\n"
      end
      code << "end\n\n"
    end
    code << "module Facet\n  def self.live_build(name)\n"
    unless names.empty?
      code << "    case name\n"
      names.each { |n| code << "    when #{n.dump} then #{n}.new\n" }
      code << "    end\n"
    end
    code << "    nil\n" if names.empty?
    code << "  end\nend\n"
    # channels are registered only when used, so other apps do not link them
    code << "Facet::CHANNEL_CLASSES[\"Facet::LiveChannel\"] = Facet::LiveChannel\n" unless names.empty?
    uses_turbo = (Dir.glob("app/**/*.erb") + Dir.glob("app/**/*.rb")).any? { |f| File.read(f).match?(/turbo_stream_from|broadcast_\w+_to/) }
    code << "Facet::CHANNEL_CLASSES[\"Turbo::StreamsChannel\"] = Turbo::StreamsChannel\n" if uses_turbo
    File.write("build/live.rb", code)
    count
  end

  # Mailers: `UserMailer.welcome(user)` class-level entry points (they tell
  # `mail` which templates to render), and the preview registry for
  # /facet/mailers -> build/mailers.rb.
  def self.compile_mailers
    code = +"# Generated by `facet build` from app/mailers. Do not edit.\n"
    previews = []
    scan_classes("app/mailers").each do |c|
      cls = c[0].to_s
      if cls.end_with?("Preview")
        c[2].each { |mm| previews << [underscore(cls.delete_suffix("Preview")) + "/" + mm[0].to_s, cls, mm[0].to_s] }
        next
      end
      next if c[2].empty?
      code << "class #{cls}\n"
      c[2].each do |mm|
        name = mm[0].to_s
        params = mm[1].to_s
        next if name == "initialize" || name.end_with?("?") || name.end_with?("!")
        fwd = params.split(",").map do |p|
          p = p.strip
          if (km = p.match(/\A(\w+):/)) then "#{km[1]}: #{km[1]}"
          else p.sub(/\s*=.*\z/, "").sub(/\A&/, "&").sub(/\A\*\*?/) { |s| s }
          end
        end.join(", ")
        code << "  def self.#{name}(#{params})\n    m = new\n    m.facet_mailer_action = #{name.dump}\n    m.#{name}(#{fwd})\n  end\n"
      end
      code << "end\n\n"
    end
    code << "module Facet\n  def self.mail_previews\n    [#{previews.map { |p| p[0].dump }.join(", ")}]\n  end\n\n"
    code << "  def self.mail_preview(name)\n"
    unless previews.empty?
      code << "    case name\n"
      previews.each { |p| code << "    when #{p[0].dump} then #{p[1]}.new.#{p[2]}\n" }
      code << "    end\n"
    end
    code << "  end\nend\n"
    unless previews.empty?
      code << "\nFacet.routes do\n  get \"/facet/mailers\", to: \"facet/mailer_previews#index\"\n" \
              "  get \"/facet/mailers/*path\", to: \"facet/mailer_previews#show\"\nend\n"
    end
    File.write("build/mailers.rb", code)
    previews.size
  end

  # config/locales/*.yml -> build/locales.rb: the translations as one
  # literal table, flattened to "fr.posts.created" => "...". YAML is read
  # here, at build time; the app never parses it.
  def self.compile_locales
    files = Dir.glob("config/locales/**/*.yml").sort + Dir.glob("config/locales/**/*.yaml").sort
    pairs = []
    files.each do |f|
      data = YAML.load(File.read(f))
      die("#{f}: expected a mapping of locales") unless data.is_a?(Hash)
      flatten_locale("", data, pairs)
    end
    code = +"# Generated by `facet build` from config/locales. Do not edit.\n"
    unless pairs.empty?
      code << "Facet::I18n.load_table({\n"
      pairs.each { |p| code << "  #{p[0].dump} => #{p[1].dump},\n" }
      code << "})\n"
    end
    File.write("build/locales.rb", code)
    files.size
  end

  def self.flatten_locale(prefix, v, out)
    if v.is_a?(Hash)
      v.each { |k, x| flatten_locale(prefix.empty? ? k.to_s : prefix + "." + k.to_s, x, out) }
    elsif v.is_a?(Array)
      v.each_with_index { |x, i| flatten_locale(prefix + "." + i.to_s, x, out) }
    elsif !v.nil?
      out << [prefix, v.to_s]
    end
  end

  # public/** -> build/assets.rb (embedded in the binary). Each file is also
  # served under a fingerprinted name (app-<sha>.css, cached forever); the
  # tag helpers emit that name. Facet's own client (facet.js, and the
  # vendored Turbo when the views ask for it) is embedded when used.
  def self.compile_assets
    files = Dir.glob("public/**/*").select { |f| File.file?(f) }.sort
    code = +"# Generated by `facet build` from public/. Do not edit.\n"
    srcs = (Dir.glob("app/**/*.erb") + Dir.glob("app/**/*.rb")).map { |f| File.read(f) }.join("\n")
    builtin = []
    if Dir.exist?("app/live") || srcs.match?(/facet_javascript_tag|live_render|turbo_stream_from|data-facet-stream/)
      builtin << ["/facet.js", File.join(FACET_HOME, "lib/facet/assets/facet.js")]
    end
    if srcs.include?("turbo_include_tag")
      builtin << ["/turbo.min.js", File.join(FACET_HOME, "lib/facet/assets/turbo.min.js")]
    end
    entries = files.map { |f| [f.delete_prefix("public"), f] } + builtin
    entries.each do |e|
      url = e[0].to_s
      f = e[1].to_s
      ext = File.extname(f).downcase
      ctype = CONTENT_TYPES[ext] || "application/octet-stream"
      body = File.binread(f)
      code << "Facet.asset(#{url.dump}, #{ctype.dump}, #{body.dump})\n"
      code << "Facet.asset(\"/\", #{ctype.dump}, #{body.dump})\n" if url == "/index.html"
      unless ext == ".html" || url.end_with?("robots.txt") || url.end_with?("favicon.ico")
        digest = Digest::SHA256.hexdigest(body)[0, 16]
        dot = url.rindex(".")
        fp = dot && dot > url.rindex("/").to_i ? url[0, dot].to_s + "-" + digest + url[dot..].to_s : url + "-" + digest
        code << "Facet.fingerprint(#{url.dump}, #{fp.dump})\n"
      end
    end
    File.write("build/assets.rb", code)
    entries.size
  end

  def self.singularize(w)
    if w.end_with?("ies") then w[0, w.length - 3] + "y"
    elsif w.end_with?("sses") || w.end_with?("xes") || w.end_with?("ches") || w.end_with?("shes") then w[0, w.length - 2]
    elsif w.end_with?("s") && !w.end_with?("ss") then w[0, w.length - 1]
    else w
    end
  end

  # Reads the schema the migrations build (create_table / add_column) and
  # the associations the models declare, and writes real methods for them
  # (as Rails defines attribute methods from the schema at boot). Real
  # methods dispatch on any receiver; method_missing needs a known class.
  def self.compile_attributes
    tables = {}
    order = []
    Dir.glob("db/migrate/*.rb").sort.each do |f|
      current = ""
      File.read(f).each_line do |line|
        if (m = line.match(/create_table\s+:(\w+)/))
          current = m[1].to_s
          unless tables.key?(current)
            tables[current] = ["id"]
            order << current
          end
        elsif (m = line.match(/drop_table\s+:(\w+)/))
          tables.delete(m[1].to_s)
        elsif (m = line.match(/add_column\s+:(\w+),\s*:(\w+),\s*:(\w+)/))
          (tables[m[1].to_s] ||= ["id"]) << m[2].to_s + ":" + m[3].to_s
        elsif !current.empty? && (m = line.match(/\bt\.(\w+)\s+:(\w+)/))
          type = m[1].to_s
          name = m[2].to_s
          if type == "references" || type == "belongs_to"
            tables[current] << name + "_id:integer"
          else
            tables[current] << name + ":" + type
          end
        elsif !current.empty? && line.match?(/\bt\.timestamps\b/)
          tables[current] << "created_at:datetime"
          tables[current] << "updated_at:datetime"
        elsif line.match?(/^\s*end\b/) && !current.empty? && line.match?(/^\s{2}end/)
          current = ""
        end
      end
    end
    model_src = Dir.glob("app/models/**/*.rb").map { |f| File.read(f) }.join("\n")
    code = +"# Generated by `facet build` from db/migrate and app/models. Do not edit.\n"
    order.each do |table|
      cols = tables[table]
      next if cols.nil?
      cls = camelize(singularize(table))
      next unless model_src.match?(/class\s+#{cls}\b/)
      code << "class #{cls}\n"
      cols.each do |col|
        name, type = col.split(":")
        n = name.to_s
        next if n == "id"
        code << "  def #{n}; read_attribute(#{n.dump}); end\n"
        code << "  def #{n}=(v); write_attribute(#{n.dump}, v); end\n"
        code << "  def #{n}?; Facet::Record.truthy?(read_attribute(#{n.dump})); end\n" if type == "boolean"
      end
      code << "end\n"
    end
    # Association readers, from `has_many :x` / `has_one :x` / `belongs_to :x`.
    Dir.glob("app/models/**/*.rb").sort.each do |f|
      src = File.read(f)
      cm = src.match(/class\s+([A-Z]\w*)/)
      next unless cm
      assocs = src.scan(/^\s*(?:has_many|has_one|belongs_to)\s+:(\w+)/).map { |a| a[0].to_s }
      next if assocs.empty?
      code << "class #{cm[1]}\n"
      assocs.each do |a|
        code << "  def #{a}; association(Facet::Record.association_for(self.class, #{a.dump})); end\n"
      end
      code << "end\n"
    end
    File.write("build/attributes.rb", code)
  end

  # Public methods of each channel become client-callable actions
  # (`ChatChannel.actions :speak, ...`), written to build/channels.rb.
  def self.compile_channels
    code = +"# Generated by `facet build` from app/channels. Do not edit.\n"
    Dir.glob("app/channels/**/*.rb").sort.each do |f|
      cls = ""
      priv = false
      acts = []
      File.read(f).each_line do |line|
        if (m = line.match(/^\s*class\s+([A-Z][\w:]*)\s*<\s*([\w:]+)/))
          unless cls.empty? || acts.empty?
            code << "#{cls}.actions #{acts.map { |a| ":" + a }.join(", ")}\n"
          end
          cls = m[2].to_s.end_with?("Channel") ? m[1].to_s : ""
          priv = false
          acts = []
        elsif line.match?(/^\s*(private|protected)\s*$/)
          priv = true
        elsif !priv && (m = line.match(/^\s*def\s+([a-z_]\w*[?!]?)/))
          a = m[1].to_s
          acts << a unless %w[subscribed unsubscribed receive initialize].include?(a)
        end
      end
      code << "#{cls}.actions #{acts.map { |a| ":" + a }.join(", ")}\n" unless cls.empty? || acts.empty?
    end
    File.write("build/channels.rb", code)
  end

  def self.app_name
    File.basename(Dir.pwd).gsub(/[^a-zA-Z0-9_-]/, "_")
  end

  def self.ruby_files(dir, first = nil)
    files = Dir.glob("#{dir}/**/*.rb").sort
    if first
      f = "#{dir}/#{first}"
      files = [f] + (files - [f]) if files.include?(f)
    end
    files
  end

  def self.build
    die("not a Facet app (no config/routes.rb here)") unless File.exist?("config/routes.rb")
    mkdir_p("build")
    mkdir_p("bin")
    nviews = compile_views
    nassets = compile_assets
    compile_locales
    root = Dir.pwd
    lib = File.join(FACET_HOME, "lib")
    models = ruby_files("app/models", "application_record.rb")
    migrations = Dir.glob("db/migrate/*.rb").sort
    uses_db = !models.empty? || !migrations.empty?
    m = +"# Generated by `facet build`. Do not edit.\n"
    m << "require_relative #{File.join(lib, "facet").dump}\n"
    m << "require_relative #{File.join(lib, "facet/record").dump}\n" if uses_db
    m << "require_relative #{File.join(lib, "facet/jobs").dump}\n" if uses_db
    m << "require_relative #{File.join(lib, "facet/mailer").dump}\n" if uses_db
    model_src = Dir.glob("app/models/**/*.rb").map { |f| File.read(f) }.join
    m << "require_relative #{File.join(lib, "facet/tokens").dump}\n" if model_src.include?("HasApiTokens")
    m << "require_relative #{File.join(root, "config/app").dump}\n" if File.exist?("config/app.rb")
    (models + ruby_files("app/jobs") + ruby_files("app/mailers") + ruby_files("app/helpers") +
     ruby_files("app/channels", "application_connection.rb") +
     ruby_files("app/controllers", "application_controller.rb") +
     ruby_files("app/components") + ruby_files("app/live")).each do |f|
      m << "require_relative #{File.join(root, f).dump}\n"
    end
    if uses_db
      compile_attributes
      m << "require_relative #{File.join(root, "build/attributes").dump}\n"
    end
    compile_channels
    m << "require_relative #{File.join(root, "build/channels").dump}\n"
    m << "require_relative #{File.join(root, "build/views").dump}\n"
    nviews += compile_live
    m << "require_relative #{File.join(root, "build/live").dump}\n"
    if uses_db
      compile_mailers
      m << "require_relative #{File.join(root, "build/mailers").dump}\n"
    end
    m << "require_relative #{File.join(root, "build/locales").dump}\n"
    m << "require_relative #{File.join(root, "build/assets").dump}\n"
    migrations.each { |f| m << "require_relative #{File.join(root, f).dump}\n" }
    m << "require_relative #{File.join(root, "config/routes").dump}\n"
    m << "Facet.run\n"
    File.write("build/main.rb", m)
    out = "bin/#{app_name}"
    say "     compile  #{nviews} templates, #{nassets} assets -> #{out}"
    t0 = Time.now
    ok = system(SPINEL, "build/main.rb", "-o", out)
    die("compilation failed") unless ok
    say "       built  #{out} (#{(File.size(out) / 1024.0 / 1024.0).round(1)} MB) in #{(Time.now - t0).round(1)}s"
    out
  end

  # ---- generators ----------------------------------------------------------------

  def self.parse_fields(args)
    args.map do |a|
      parts = a.split(":")
      [parts[0].to_s, (parts[1] || "string").to_s]
    end
  end

  # A timestamp, but always above every existing version, so two
  # generators in the same second never collide.
  def self.migration_version
    v = Time.now.utc.strftime("%Y%m%d%H%M%S").to_i
    Dir.glob("db/migrate/*.rb").each do |f|
      n = File.basename(f).split("_").first.to_i
      v = n + 1 if n >= v
    end
    v.to_s
  end

  def self.gen_model(name, fields)
    cls = camelize(name)
    file = underscore(name)
    table = pluralize(file)
    belongs = fields.select { |f| f[1] == "references" || f[1] == "belongs_to" }.map { |f| "  belongs_to :#{f[0]}\n" }.join
    validates = fields.reject { |f| f[1] == "references" || f[1] == "boolean" }.first
    vline = validates ? "  validates :#{validates[0]}, presence: true\n" : ""
    write("app/models/#{file}.rb", "class #{cls} < ApplicationRecord\n#{belongs}#{vline}end\n")
    cols = fields.map do |f|
      t = f[1] == "belongs_to" ? "references" : f[1]
      "    t.#{t} :#{f[0]}\n"
    end.join
    version = migration_version
    write("db/migrate/#{version}_create_#{table}.rb",
          "Facet.migration #{version}, \"create #{table}\" do\n  create_table :#{table} do |t|\n#{cols}    t.timestamps\n  end\nend\n")
  end

  def self.add_route(line)
    src = File.read("config/routes.rb")
    return if src.include?(line.strip)
    idx = src.rindex("end")
    File.write("config/routes.rb", src[0, idx].to_s + line + src[idx..].to_s)
    say "       route  #{line.strip}"
  end

  def self.gen_controller(name, actions)
    plural = underscore(name)
    cls = camelize(plural) + "Controller"
    body = actions.map { |a| "  def #{a}\n  end\n" }.join("\n")
    write("app/controllers/#{plural}_controller.rb", "class #{cls} < ApplicationController\n#{body}end\n")
    actions.each do |a|
      write("app/views/#{plural}/#{a}.html.erb", "<h1>#{camelize(plural)}##{a}</h1>\n<p>Find me in app/views/#{plural}/#{a}.html.erb</p>\n")
      add_route("  get \"/#{plural}/#{a}\", to: \"#{plural}##{a}\"\n")
    end
  end

  def self.gen_scaffold(name, fields)
    gen_model(name, fields)
    sing = underscore(name)
    plural = pluralize(sing)
    cls = camelize(sing)
    attrs = fields.map { |f| f[1] == "references" ? f[0] + "_id" : f[0] }
    permit = attrs.map { |a| ":#{a}" }.join(", ")
    write("app/controllers/#{plural}_controller.rb", <<~RUBY)
      class #{camelize(plural)}Controller < ApplicationController
        before_action :set_#{sing}, only: [:show, :edit, :update, :destroy]

        def index
          @#{plural} = #{cls}.order(created_at: :desc).to_a
        end

        def show
        end

        def new
          @#{sing} = #{cls}.new
        end

        def edit
        end

        def create
          @#{sing} = #{cls}.new(#{sing}_params)
          if @#{sing}.save
            redirect_to @#{sing}, notice: "#{cls} was successfully created."
          else
            render :new, status: :unprocessable_entity
          end
        end

        def update
          if @#{sing}.update(#{sing}_params)
            redirect_to @#{sing}, notice: "#{cls} was successfully updated.", status: :see_other
          else
            render :edit, status: :unprocessable_entity
          end
        end

        def destroy
          @#{sing}.destroy
          redirect_to #{plural}_path, notice: "#{cls} was successfully destroyed.", status: :see_other
        end

        private

        def set_#{sing}
          @#{sing} = #{cls}.find(params[:id])
        end

        def #{sing}_params
          params.require(:#{sing}).permit(#{permit})
        end
      end
    RUBY
    fields_html = fields.map do |f|
      a = f[1] == "references" ? f[0] + "_id" : f[0]
      input = case f[1]
              when "text" then "f.text_area :#{a}"
              when "boolean" then "f.check_box :#{a}"
              when "integer", "float", "references" then "f.number_field :#{a}"
              else "f.text_field :#{a}"
              end
      "  <div class=\"field\">\n    <%= f.label :#{a} %>\n    <%= #{input} %>\n  </div>\n"
    end.join
    write("app/views/#{plural}/_form.html.erb",
          "<%= form_with model: form do |f| %>\n  <%= f.errors %>\n#{fields_html}  <div class=\"actions\"><%= f.submit %></div>\n<% end %>\n")
    cells = attrs.map { |a| "      <td><%= #{sing}.#{a} %></td>\n" }.join
    heads = attrs.map { |a| "      <th>#{humanize(a)}</th>\n" }.join
    write("app/views/#{plural}/index.html.erb", <<~ERB)
      <h1>#{camelize(plural)}</h1>
      <p><%= link_to "New #{sing.tr("_", " ")}", new_#{sing}_path, class: "button" %></p>
      <table>
        <thead><tr>
      #{heads}      <th></th>
        </tr></thead>
        <tbody>
        <% @#{plural}.each do |#{sing}| %>
          <tr>
      #{cells}      <td><%= link_to "Show", #{sing} %> · <%= link_to "Edit", edit_#{sing}_path(#{sing}) %></td>
          </tr>
        <% end %>
        </tbody>
      </table>
    ERB
    details = attrs.map { |a| "<p><strong>#{humanize(a)}:</strong> <%= @#{sing}.#{a} %></p>\n" }.join
    write("app/views/#{plural}/show.html.erb", <<~ERB)
      #{details}
      <p>
        <%= link_to "Edit", edit_#{sing}_path(@#{sing}) %> ·
        <%= link_to "Back", #{plural}_path %>
      </p>
      <%= button_to "Destroy", @#{sing}, method: :delete, confirm: "Are you sure?" %>
    ERB
    write("app/views/#{plural}/new.html.erb", "<h1>New #{sing.tr("_", " ")}</h1>\n<%= render \"#{plural}/form\", form: @#{sing} %>\n<p><%= link_to \"Back\", #{plural}_path %></p>\n")
    write("app/views/#{plural}/edit.html.erb", "<h1>Editing #{sing.tr("_", " ")}</h1>\n<%= render \"#{plural}/form\", form: @#{sing} %>\n<p><%= link_to \"Show\", @#{sing} %> · <%= link_to \"Back\", #{plural}_path %></p>\n")
    add_route("  resources :#{plural}\n")
  end

  def self.gen_channel(name, actions)
    base = underscore(name).delete_suffix("_channel")
    cls = camelize(base) + "Channel"
    acts = actions.map { |a| "\n  def #{a}(data)\n    Facet.broadcast(stream_name, data)\n  end\n" }.join
    write("app/channels/#{base}_channel.rb", <<~RUBY)
      class #{cls} < Facet::Channel
        def subscribed
          stream_from stream_name
        end
      #{acts}
        private

        def stream_name
          "#{base}:\#{params[:id]}"
        end
      end
    RUBY
    add_route("  cable \"/cable\"\n")
  end

  # JSON API resource: model + migration + Api:: controller + routes.
  def self.gen_api(name, fields)
    gen_model(name, fields)
    sing = underscore(name)
    plural = pluralize(sing)
    cls = camelize(sing)
    attrs = fields.map { |f| f[1] == "references" ? f[0] + "_id" : f[0] }
    permit = attrs.map { |a| ":#{a}" }.join(", ")
    write("app/controllers/api/#{plural}_controller.rb", <<~RUBY)
      module Api
      end

      class Api::#{camelize(plural)}Controller < ApplicationController
        before_action :set_#{sing}, only: [:show, :update, :destroy]

        def index
          render json: #{cls}.order(created_at: :desc).limit((params[:limit] || 100).to_i).as_json
        end

        def show
          render json: @#{sing}.as_json
        end

        def create
          #{sing} = #{cls}.new(#{sing}_params)
          if #{sing}.save
            render json: #{sing}.as_json, status: :created
          else
            render json: { errors: #{sing}.errors.to_h }, status: :unprocessable_entity
          end
        end

        def update
          if @#{sing}.update(#{sing}_params)
            render json: @#{sing}.as_json
          else
            render json: { errors: @#{sing}.errors.to_h }, status: :unprocessable_entity
          end
        end

        def destroy
          @#{sing}.destroy
          head :no_content
        end

        private

        def set_#{sing}
          @#{sing} = #{cls}.find(params[:id])
        end

        def #{sing}_params
          params.require(:#{sing}).permit(#{permit})
        end
      end
    RUBY
    src = File.read("config/routes.rb")
    if src.include?("namespace :api do\n")
      File.write("config/routes.rb", src.sub("namespace :api do\n", "namespace :api do\n    resources :#{plural}\n"))
      say "       route  api/#{plural}"
    else
      add_route("  namespace :api do\n    resources :#{plural}\n  end\n")
    end
  end

  # ---- new app -------------------------------------------------------------------------

  def self.new_app(name)
    die("#{name} already exists") if Dir.exist?(name)
    mkdir_p(name)
    Dir.chdir(name)
    write("config/routes.rb", "Facet.routes do\n  root \"pages#home\"\nend\n")
    write("config/app.rb", "# Runs before your models and controllers load.\n# Facet::DB.path = \"db/production.sqlite3\"\n")
    write("app/models/application_record.rb", "class ApplicationRecord < Facet::Record\nend\n")
    write("app/controllers/application_controller.rb",
          "class ApplicationController < Facet::Controller\n  protect_from_forgery\nend\n")
    write("app/controllers/pages_controller.rb", "class PagesController < ApplicationController\n  def home\n  end\nend\n")
    write("app/views/layouts/application.html.erb", <<~ERB)
      <!doctype html>
      <html lang="en">
      <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title><%= @title || "#{camelize(name)}" %></title>
        <%= csrf_meta_tags %>
        <%= stylesheet_link_tag "app" %>
      </head>
      <body>
        <main>
          <% if flash.notice %><p class="notice"><%= flash.notice %></p><% end %>
          <% if flash.alert %><p class="alert"><%= flash.alert %></p><% end %>
          <%= yield %>
        </main>
      </body>
      </html>
    ERB
    write("app/views/pages/home.html.erb", "<h1>Welcome to #{camelize(name)}</h1>\n<p>Edit app/views/pages/home.html.erb, or try <code>facet generate scaffold Post title:string body:text</code>.</p>\n")
    write("public/app.css", <<~CSS)
      body { font: 16px/1.5 system-ui, sans-serif; margin: 0; color: #1d1d1f; background: #fafafa; }
      main { max-width: 760px; margin: 0 auto; padding: 32px 20px; }
      a { color: #0b5cad; }
      table { border-collapse: collapse; width: 100%; }
      th, td { text-align: left; padding: 8px; border-bottom: 1px solid #e5e5e5; }
      .notice { background: #e8f5e9; padding: 8px 12px; border-radius: 6px; }
      .alert, .errors { background: #fdecea; padding: 8px 12px; border-radius: 6px; }
      .field { margin-bottom: 12px; } .field label { display: block; font-weight: 600; }
      input[type=text], input[type=email], input[type=password], input[type=number], textarea { width: 100%; padding: 8px; box-sizing: border-box; }
      button, .button { padding: 8px 14px; border-radius: 6px; border: 0; background: #0b5cad; color: #fff; text-decoration: none; cursor: pointer; }
      .button_to { display: inline; }
    CSS
    write(".gitignore", "build/\nbin/\ndb/*.sqlite3*\ntmp/\n")
    mkdir_p("db/migrate")
    mkdir_p("app/jobs")
    mkdir_p("app/mailers")
    say "\nCreated #{name}. Next:\n  cd #{name}\n  facet generate scaffold Post title:string body:text\n  facet server"
  end

  # A backend for a decoupled frontend (React, Vue, Svelte, mobile...):
  # JSON API, token auth, CORS, WebSockets, and the built SPA served from
  # public/ with client-side-routing fallback.
  def self.new_api_app(name)
    die("#{name} already exists") if Dir.exist?(name)
    mkdir_p(name)
    Dir.chdir(name)
    write("config/app.rb", <<~RUBY)
      # Runs before your models and controllers load.
      Facet.api_only!
      # The dev server of your frontend (Vite, Next, ...). "*" allows any origin.
      Facet.cors origins: ["http://localhost:5173", "http://localhost:3000"], credentials: true
    RUBY
    write("config/routes.rb", <<~RUBY)
      Facet.routes do
        namespace :api do
          post "/login", to: "sessions#create"
          delete "/logout", to: "sessions#destroy"
          get "/me", to: "sessions#show"
        end
        cable "/cable"
        spa_fallback "index.html"
      end
    RUBY
    write("app/models/application_record.rb", "class ApplicationRecord < Facet::Record\nend\n")
    write("app/models/user.rb", <<~RUBY)
      class User < ApplicationRecord
        include Facet::SecurePassword
        include Facet::HasApiTokens
        validates :email, presence: true, uniqueness: true, format: { with: /@/ }
      end
    RUBY
    uv = migration_version
    write("db/migrate/#{uv}_create_users.rb", <<~RUBY)
      Facet.migration #{uv}, "create users" do
        create_table :users do |t|
          t.string :email, null: false
          t.string :name
          t.string :password_digest
          t.timestamps
        end
        add_index :users, :email, unique: true
      end
    RUBY
    write("app/controllers/application_controller.rb", "class ApplicationController < Facet::Controller\n  skip_forgery_protection # API clients authenticate with tokens\nend\n")
    write("app/controllers/api/sessions_controller.rb", <<~RUBY)
      module Api
      end

      class Api::SessionsController < ApplicationController
        before_action :authenticate_token!, only: [:show, :destroy]
        rate_limit to: 10, within: 60, only: [:create]

        # POST /api/login {"email": "...", "password": "..."} -> {"token": "..."}
        def create
          user = User.find_by(email: params[:email].to_s)
          if user && user.authenticate(params[:password].to_s)
            render json: user.create_token("login").as_json, status: :created
          else
            render json: { error: "Invalid email or password" }, status: :unauthorized
          end
        end

        def show
          render json: token_owner.as_json
        end

        def destroy
          current_token.destroy
          head :no_content
        end
      end
    RUBY
    write("public/index.html", <<~HTML)
      <!doctype html>
      <html lang="en">
      <head><meta charset="utf-8"><title>#{camelize(name)}</title></head>
      <body>
        <h1>#{camelize(name)}</h1>
        <p>Replace public/ with your frontend's build output (Vite: <code>vite build --outDir ../#{name}/public</code>).
        Unknown paths fall back to this file, so client-side routing works.</p>
      </body>
      </html>
    HTML
    write(".gitignore", "build/\nbin/\ndb/*.sqlite3*\ntmp/\n")
    mkdir_p("app/channels")
    mkdir_p("app/jobs")
    say "\nCreated #{name} (API mode). Next:\n  cd #{name}\n  facet generate api Post title:string body:text\n  facet generate channel Chat speak\n  facet server"
  end

  def self.run_app(args, env = {})
    bin = build
    env.each { |k, v| ENV[k] = v }
    exec([bin, bin], *args)
  end

  def self.usage
    say <<~TXT
      Facet #{FACET_VERSION} -- Rails-style web apps compiled to one native binary by Spinel.

      Usage:
        facet new NAME                              create an app (HTML + JSON)
        facet new NAME --api                        API backend for any JS frontend
        facet generate api NAME field:type...       model + JSON API controller + routes
        facet generate channel NAME action...       WebSocket channel (Action Cable protocol)
        facet generate scaffold NAME field:type...  model + migration + controller + views + route
        facet generate model NAME field:type...     model + migration
        facet generate controller NAME action...    controller + views + routes
        facet build                                 compile to bin/<app>
        facet server                                build and run (development)
        facet routes                                list routes
        facet db:migrate                            apply pending migrations

      Field types: string text integer float boolean datetime references
    TXT
  end

  def self.main(argv)
    cmd = argv[0].to_s
    case cmd
    when "new"
      die("usage: facet new NAME [--api]") if argv[1].nil?
      if argv.include?("--api")
        new_api_app(argv[1].to_s)
      else
        new_app(argv[1].to_s)
      end
    when "generate", "g"
      kind = argv[1].to_s
      name = argv[2].to_s
      die("usage: facet generate scaffold|model|controller NAME ...") if name.empty?
      rest = argv[3..].to_a
      case kind
      when "scaffold" then gen_scaffold(name, parse_fields(rest))
      when "model" then gen_model(name, parse_fields(rest))
      when "controller" then gen_controller(name, rest)
      when "channel" then gen_channel(name, rest)
      when "api" then gen_api(name, parse_fields(rest))
      else die("unknown generator #{kind}")
      end
    when "build"
      build
    when "server", "s"
      run_app([], { "FACET_ENV" => ENV["FACET_ENV"] || "development" })
    when "routes"
      run_app(["routes"])
    when "db:migrate"
      run_app(["db:migrate"])
    when "version", "-v", "--version"
      say "Facet #{FACET_VERSION}"
    else
      usage
    end
  end
end

FacetCLI.main(ARGV)
