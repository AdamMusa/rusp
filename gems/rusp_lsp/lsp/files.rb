# The app's files that are not Ruby or templates, checked as the app reads
# them: YAML under config/ (what would not load), scripts and stylesheets
# (a bracket, string or comment left open), the import map's pins (a file
# that is not there), and what templates and stylesheets load (a Stimulus
# controller, an image or a font that is not there).
module RuspLsp
  module FileChecks
    # config/database.yml's settings (a connection's keys).
    DATABASE_KEYS = %w[adapter database pool timeout host port username password encoding url socket sslmode sslcert sslkey
                       sslrootcert reconnect schema_search_path variables prepared_statements advisory_locks checkout_timeout
                       idle_timeout min_messages migrations_paths replica collation charset reaping_frequency connect_timeout
                       read_timeout write_timeout statement_limit schema_dump database_tasks journal_mode synchronous
                       busy_timeout pragmas flags strict extensions default_transaction_mode max_connections min_connections
                       keepalive_idle_timeout query_cache].freeze

    # What a file that is neither Ruby nor a template gets.
    #: (AppIndex, String, String, Array[Diag]) -> void
    def self.run(index, rel, text, out)
      if rel.start_with?("config/") && (rel.end_with?(".yml") || rel.end_with?(".yaml"))
        yaml(text, rel == "config/database.yml", out)
      elsif rel.start_with?("app/javascript/") && (rel.end_with?(".js") || rel.end_with?(".mjs"))
        balance(text, true, out)
      elsif rel.start_with?("app/assets/") && rel.end_with?(".css")
        balance(text, false, out)
        css_urls(index, rel, text, out)
      end
    end

    #: (Integer, Integer, Integer, Integer, String, String) -> Diag
    def self.diag(line, col, width, severity, message, code)
      Diag.new(line, col, line, col + (width < 1 ? 1 : width), severity, message, code)
    end

    # ---- YAML ------------------------------------------------------------------------

    # The mistakes that stop a YAML file from loading, line by line: a tab
    # in the indentation, a line that is neither `key: value` nor `- item`,
    # a mapping under a key that already has a value, an indentation no
    # open level has, a quote left open. Lines with ERB (<% %>) and block
    # scalars' text are skipped. In database.yml, a misspelt connection
    # setting (`adpter`) is one too.
    #: (String, bool, Array[Diag]) -> void
    def self.yaml(text, database, out)
      levels = [0] # the indentations of the open mappings, outermost first
      depth_keys = Text.strs # the key that opened each level after the first
      pending = false # the last key opened a block: the next deeper line starts its level
      block = -1 # inside a block scalar (| >): its key's indentation
      scalar_ind = -1 # the last key had a value at this indentation: a deeper line continues it
      flow = 0 # inside [ ] or { } spread over lines
      Text.lines(text).each_with_index do |raw, ln|
        s = raw.strip
        next if s.empty? || s.start_with?("#")
        ind = Text.indent(raw)
        if block >= 0
          next if ind > block
          block = -1
        end
        if raw.include?("<%")
          scalar_ind = -1
          next
        end
        if raw[0, ind + 1].to_s.include?("\t")
          out << diag(ln, 0, ind + 1, Diag::ERROR, "a tab in the indentation: YAML indents with spaces only", "rusp/yaml")
          next
        end
        if flow > 0
          flow += s.count("[{") - s.count("]}")
          flow = 0 if flow < 0
          next
        end
        next if s == "---" || s == "..." || s.start_with?("%YAML") || s.start_with?("%TAG")
        if scalar_ind >= 0 && ind > scalar_ind
          # (a plain value continued on the next line; a key there is a mapping under a value)
          if s.match?(/\A[^\s'"#-][^:#]*:(\s|\z)/)
            out << diag(ln, ind, s.length, Diag::ERROR, "a mapping under a key that already has a value (the line above): indent it less, or remove that value", "rusp/yaml")
          end
          next
        end
        scalar_ind = -1
        body = s
        col = ind
        if body == "-" || body.start_with?("- ")
          body = body[1, body.length - 1].to_s.strip
          col = ind + 2
          while levels.length > 1 && levels.last > ind
            levels.pop
            depth_keys.pop
          end
          pending = false
          next if body.empty?
          # an item that is a mapping: its keys are a level of their own
          if body.match?(/\A[^\s'"#\[{][^:#]*:(\s|\z)/) && levels.last < col
            levels << col
            depth_keys << "-"
          end
        else
          if ind > levels.last
            unless pending
              out << diag(ln, ind, s.length, Diag::ERROR, "this line is indented more than the lines above it allow: YAML reads it as part of no key", "rusp/yaml")
              next
            end
            levels << ind
          else
            while levels.length > 1 && levels.last > ind
              levels.pop
              depth_keys.pop
            end
            if levels.last != ind
              out << diag(ln, ind, s.length, Diag::ERROR, "this indentation matches no level above it", "rusp/yaml")
              next
            end
          end
          pending = false
        end
        m = body.match(/\A(?:"((?:[^"\\]|\\.)*)"|'([^']*)'|([^\s'"#\[{&*!|>][^:#]*?|[&*!][^:#\s]+))\s*:(?:\s+(.*)|\z)/)
        if m.nil?
          next if col != ind # (an item: a scalar, a flow collection...)
          if body.start_with?("[") || body.start_with?("{")
            flow = body.count("[{") - body.count("]}")
            flow = 0 if flow < 0
            next
          end
          out << diag(ln, ind, s.length, Diag::ERROR, "this line is neither `key: value` nor `- item`", "rusp/yaml")
          next
        end
        key = m[1] ? m[1].to_s : (m[2] ? m[2].to_s : m[3].to_s)
        value = m[4].to_s.strip
        value = value.sub(/\s+#.*\z/, "") unless value.start_with?("\"") || value.start_with?("'")
        if value.empty? || (value.start_with?("&") && !value.include?(" ")) || value.start_with?("!")
          pending = true # (a mapping or a list follows)
          scalar_ind = -1
          next
        end
        if value.start_with?("|") || value.start_with?(">")
          block = col
          next
        end
        if value.start_with?("[") || value.start_with?("{")
          flow = value.count("[{") - value.count("]}")
          flow = 0 if flow < 0
          next
        end
        q = value[0].to_s
        if (q == "\"" || q == "'") && !closed_quote?(value, q)
          out << diag(ln, ind, s.length, Diag::ERROR, "a quoted value left open: close it with #{q}", "rusp/yaml")
          next
        end
        if database && levels.length >= 2 && !DATABASE_KEYS.include?(key) && !key.start_with?("<<")
          close = Text.closest(key, DATABASE_KEYS) # (a driver's own options pass; a misspelt setting does not)
          out << diag(ln, col, key.length, Diag::ERROR, "#{key}: not a database setting; did you mean '#{close}'?", "rusp/yaml-key") unless close.empty?
        end
        scalar_ind = col
      end
    end

    #: (String, String) -> bool
    def self.closed_quote?(value, q)
      i = 1
      while i < value.length
        c = value[i].to_s
        if q == "\"" && c == "\\"
          i += 2
          next
        end
        if c == q
          return true unless q == "'" && value[i + 1].to_s == "'"
          i += 2
          next
        end
        i += 1
      end
      false
    end

    # ---- scripts and stylesheets ----------------------------------------------------

    # Brackets, strings and comments that are never closed, or a closing
    # bracket with nothing open: what stops the browser from running the
    # script or applying the rest of the stylesheet.
    #: (String, bool, Array[Diag]) -> void
    def self.balance(text, js, out)
      stack = Text.strs # the open brackets
      lines = [0]
      lines.pop
      cols = [0]
      cols.pop
      line = 0
      col = 0
      i = 0
      n = text.length
      prev = "" # the last character that is not a space (a regexp follows an operator)
      while i < n
        c = text[i].to_s
        nx = text[i + 1].to_s
        if c == "\n"
          line += 1
          col = 0
          i += 1
          next
        end
        if c == "/" && nx == "*"
          j = text.index("*/", i + 2)
          if j.nil?
            out << diag(line, col, 2, Diag::ERROR, "a comment opened here is never closed (*/)", js ? "rusp/js" : "rusp/css")
            return
          end
          seg = text[i, j + 2 - i].to_s
          nl = seg.count("\n")
          if nl > 0
            line += nl
            col = seg.length - seg.rindex("\n").to_i - 1
          else
            col += seg.length
          end
          i = j + 2
          next
        end
        if js && c == "/" && nx == "/"
          j = text.index("\n", i)
          j = n if j.nil?
          col += j - i
          i = j
          next
        end
        if c == "\"" || c == "'" || (js && c == "`")
          j = i + 1
          ok = false
          while j < n
            d = text[j].to_s
            if d == "\\"
              j += 2
              next
            end
            if d == c
              ok = true
              break
            end
            break if d == "\n" && c != "`"
            j += 1
          end
          unless ok
            out << diag(line, col, 1, Diag::ERROR, "a string opened here is never closed (#{c})", js ? "rusp/js" : "rusp/css")
            return
          end
          seg = text[i, j + 1 - i].to_s
          nl = seg.count("\n")
          if nl > 0
            line += nl
            col = seg.length - seg.rindex("\n").to_i - 1
          else
            col += seg.length
          end
          i = j + 1
          prev = c
          next
        end
        if js && c == "/" && (prev.empty? || "(,=:[!&|?{};+-*%<>~^".include?(prev))
          j = i + 1
          cls = false
          while j < n
            d = text[j].to_s
            break if d == "\n"
            if d == "\\"
              j += 2
              next
            end
            if cls
              cls = false if d == "]"
            elsif d == "["
              cls = true
            elsif d == "/"
              break
            end
            j += 1
          end
          if j < n && text[j].to_s == "/"
            col += j + 1 - i
            i = j + 1
            prev = "/"
            next
          end
        end
        if c == "(" || c == "[" || c == "{"
          stack << c
          lines << line
          cols << col
        elsif c == ")" || c == "]" || c == "}"
          want = c == ")" ? "(" : (c == "]" ? "[" : "{")
          if stack.empty? || stack.last != want
            what = stack.empty? ? "nothing is open" : "#{stack.last} (line #{lines.last + 1}) is open"
            out << diag(line, col, 1, Diag::ERROR, "#{c} closes nothing: #{what}", js ? "rusp/js" : "rusp/css")
            return
          end
          stack.pop
          lines.pop
          cols.pop
        end
        prev = c unless c == " " || c == "\t" || c == "\r"
        col += 1
        i += 1
      end
      return if stack.empty?
      close = stack.last == "(" ? ")" : (stack.last == "[" ? "]" : "}")
      out << diag(lines.last, cols.last, 1, Diag::ERROR, "#{stack.last} opened here is never closed (#{close})", js ? "rusp/js" : "rusp/css")
    end

    # ---- what pages load ------------------------------------------------------------

    # The file a URL of the app's pages reads in development: /assets/x ->
    # app/assets/<kind>/x, /x -> public/x; "" when none (an outside URL, or
    # a file that is not there).
    #: (AppIndex, String) -> String
    def self.asset_file(index, url)
      u = url.sub(/[?#].*\z/, "")
      return "" if u.empty? || u.include?("..")
      if u.start_with?("/assets/")
        name = u.delete_prefix("/assets/")
        Dir.glob(File.join(index.root, "app/assets/*/")).sort.each do |d|
          return d + name if File.file?(d + name)
        end
      end
      f = File.join(index.root, "public" + u)
      File.file?(f) ? f : ""
    end

    #: (String) -> bool
    def self.outside_url?(u)
      u.empty? || u.start_with?("http:") || u.start_with?("https:") || u.start_with?("//") || u.start_with?("data:") ||
        u.start_with?("#") || u.start_with?("about:") || u.start_with?("blob:") || u.include?('#{') || u.include?("<%") ||
        u.start_with?("var(") || u.start_with?("%")
    end

    # url(...) in a stylesheet: the image or font must be there.
    #: (AppIndex, String, String, Array[Diag]) -> void
    def self.css_urls(index, rel, text, out)
      # the stylesheet's own URL: app/assets/<kind>/a/b.css -> /assets/a/b.css
      parts = rel.split("/")
      base = "/assets/" + parts[3, parts.length - 3].to_a.join("/")
      dir = base[0, base.rindex("/").to_i + 1].to_s
      Text.lines(text).each_with_index do |l, ln|
        next unless l.include?("url(")
        l.scan(/url\(\s*(["']?)([^"')]+)\1\s*\)/) do
          md = Regexp.last_match
          u = md[2].to_s.strip
          next if outside_url?(u)
          path = u.start_with?("/") ? u : resolve(dir, u)
          next unless asset_file(index, path).empty?
          out << diag(ln, md.begin(2).to_i, u.length, Diag::ERROR, "#{u}: no such file (#{path} is app/assets/<kind>/... or public/...)", "rusp/missing-asset")
        end
      end
    end

    # A relative URL against a directory URL ("/assets/", "../images/a.png").
    #: (String, String) -> String
    def self.resolve(dir, u)
      segs = Text.strs
      (dir + u).split("/").each do |s|
        next if s.empty? || s == "."
        if s == ".."
          segs.pop
        else
          segs << s
        end
      end
      "/" + segs.join("/")
    end

    # In a template: an image or icon it loads that is not there, and a
    # Stimulus controller it names that the app doesn't have.
    #: (AppIndex, String, Array[Span], Array[Diag]) -> void
    def self.view_refs(index, rel, spans, text, out)
      spans.each do |sp|
        b = sp.code
        next unless b.include?("image_tag") || b.include?("asset_path") || b.include?("image_path") || b.include?("favicon_link_tag")
        b.scan(/\b(image_tag|asset_path|image_path|favicon_link_tag)\s*\(?\s*["']([^"'#]+)["']/) do
          md = Regexp.last_match
          name = md[2].to_s
          next if outside_url?(name)
          url = name.start_with?("/") ? name : "/" + name
          next unless asset_file(index, url).empty? && asset_file(index, "/assets" + url).empty?
          out << Checks.at(sp, md.begin(2).to_i, md.begin(2).to_i + name.length, Diag::ERROR,
                           "#{name}: no such file in app/assets/ or public/", "rusp/missing-asset")
        end
      end
      controllers = File.join(index.root, "app/javascript/controllers")
      return unless Dir.exist?(controllers)
      known = ""
      ["app/javascript/controllers/index.js", "app/javascript/application.js", "config/importmap.rb"].each do |f|
        p = File.join(index.root, f)
        known += File.read(p) if File.file?(p)
      end
      Text.lines(text).each_with_index do |l, ln|
        next unless l.include?("controller")
        l.scan(/(?:data-controller\s*=\s*|controller:\s*|"controller"\s*=>\s*)["']([^"'<\#{}]+)["']/) do
          md = Regexp.last_match
          md[1].to_s.split(" ").each do |name|
            next if name.empty?
            file = name.gsub("--", "/").tr("-", "_") + "_controller"
            next if File.file?(File.join(controllers, file + ".js")) || File.file?(File.join(controllers, file + ".ts"))
            next if known.include?("\"#{name}\"") || known.include?("'#{name}'")
            out << diag(ln, md.begin(1).to_i, md[1].to_s.length, Diag::ERROR,
                        "Stimulus controller \"#{name}\" is not in app/javascript/controllers (#{file}.js)", "rusp/missing-controller")
          end
        end
      end
    end

    # What the credentials store answers besides its keys.
    CREDENTIAL_METHODS = %w[fetch dig key? keys to_h each config empty? present? blank? inspect to_s merge secret_key_base
                            include? has_key? values].freeze

    # Rusp.credentials.a.b (Rails.application.credentials too): a key the
    # credentials don't have, held against tmp/rusp/credentials_keys.txt (the
    # paths and kinds the last build read, never a value; no file: quiet).
    #: (AppIndex, Array[Span], Array[Diag]) -> void
    def self.credential_reads(index, spans, out)
      kinds = index.credential_kinds
      return if kinds.empty?
      spans.each do |sp|
        b = sp.blank
        next unless b.include?("credentials.")
        b.scan(/(?:\bRusp|\bRails\.application|\bApplication)\.credentials((?:\s*&?\.\s*[a-z_]\w*[?!]?)+)/) do
          md = Regexp.last_match
          chain = md[1].to_s
          at = md.begin(1).to_i
          path = ""
          chain.scan(/&?\.\s*([a-z_]\w*[?!]?)/) do
            seg = Regexp.last_match
            name = seg[1].to_s
            break if CREDENTIAL_METHODS.include?(name) || name.end_with?("?") || name.end_with?("!")
            path = path.empty? ? name : path + "." + name
            kind = kinds[path]
            if kind.nil?
              from = at + seg.begin(1).to_i
              d = Checks.at(sp, from, from + name.length, Diag::ERROR, "the credentials have no #{path} (rusp credentials:edit adds it)", "rusp/missing-credential")
              close = Text.closest(name, index.credential_children(path[0, path.length - name.length].to_s.delete_suffix(".")))
              d.message = d.message + "; did you mean '#{close}'?" unless close.empty?
              out << d
              break
            end
            break unless kind == "map"
          end
        end
      end
    end

    # config/importmap.rb: a pin's file must be there.
    #: (AppIndex, String, Array[Diag]) -> void
    def self.importmap(index, text, out)
      Text.lines(text).each_with_index do |l, ln|
        s = l.strip
        next if s.start_with?("#")
        if (m = s.match(/\Apin\s+["']([^"']+)["'](?:\s*,\s*to:\s*["']([^"']+)["'])?/))
          name = m[1].to_s
          to = m[2].to_s
          next if outside_url?(to) && !to.empty?
          file = to.empty? ? name + ".js" : to
          next if file.start_with?("http") || file.start_with?("/")
          found = ["app/javascript/", "vendor/javascript/"].any? { |d| File.file?(File.join(index.root, d + file)) }
          found ||= File.file?(File.join(index.rusp_home, "lib/rusp/assets", File.basename(file))) # (vendored with Rusp: Turbo, Stimulus)
          found ||= Dir.exist?(File.join(index.root, "node_modules", name))
          next if found
          col = l.index(to.empty? ? name : to).to_i
          out << diag(ln, col, (to.empty? ? name : to).length, Diag::ERROR, "pin #{name.dump}: #{file} is in neither app/javascript/ nor vendor/javascript/", "rusp/missing-pin")
        elsif (m = s.match(/\Apin_all_from\s+["']([^"']+)["']/))
          dir = m[1].to_s
          next if Dir.exist?(File.join(index.root, dir))
          out << diag(ln, l.index(dir).to_i, dir.length, Diag::ERROR, "pin_all_from #{dir.dump}: no such folder", "rusp/missing-pin")
        end
      end
    end
  end
end
