# Build-time halves of framework features that need no dispatch of their
# own in the main build (see cli/rusp.rb's `build`):
#
#   soft_deletes (models)    the line becomes a default scope; tmp/rusp/soft_deletes.rb
#                            includes Rusp::SoftDeletes and adds the class methods
#   Rusp.openapi (config)   tmp/rusp/openapi.rb: model schemas from the migrations,
#                            request bodies from strong parameters, security
#   rusp down / up          maintenance mode from the app directory
module RuspCLI
  # `soft_deletes` / `soft_deletes column: :discarded_at` -> the column name
  # (nil when the line is something else).
  #: (String) -> String?
  def self.soft_deletes_column(line)
    m = line.match(/\A\s*soft_deletes(?:\s*\(?\s*column:\s*:?["']?(\w+)["']?\s*\)?)?\s*(#.*)?\z/)
    return nil if m.nil?
    c = m[1].to_s
    c.empty? ? "deleted_at" : c
  end

  # The authentication gem's model macro (`<macro> :database_authenticatable, :recoverable, authentication_keys: [:email]`)
  # in a model: the authentication gem's macro picks its modules by name at
  # boot (const_get, an extend and include per name, a writer per option,
  # each by a computed name). The build spells out what it does, on the
  # macro's line: the base modules, then each module the gem's table names
  # in its order (its ClassMethods extended first, when it has them), the
  # list of modules, and a writer per option.
  #: (String) -> String
  def self.expand_auth_macro(src)
    gem = $rusp_cli_gem_found.find { |g| g.name == "devise" && !g.dir.empty? }
    return src if gem.nil?
    table = auth_module_table(gem.dir)
    models = File.join(gem.dir, "lib/devise/models")
    out = +""
    lines = src.lines
    k = 0
    while k < lines.size
      line = lines[k]
      unless gen_strip_comment(line.chomp).strip.match?(/\Adevise[\s(]/)
        out << line
        k += 1
        next
      end
      st = gen_strip_comment(line.chomp).strip
      cont = 0
      while st.end_with?(",") && k + cont + 1 < lines.size
        cont += 1
        st = st + " " + gen_strip_comment(lines[k + cont].chomp).strip
      end
      ind = line[/\A\s*/].to_s
      body = st.sub(/\Adevise\s*\(?\s*/, "").sub(/\)\s*\z/, "")
      names = [""].first(0)
      loop do
        m = body.match(/\A:(\w+)\s*,?\s*/)
        break if m.nil?
        names << m[1].to_s
        body = body[m[0].length..].to_s
      end
      sel = table.map { |t| t[0].to_s }.select { |m| names.include?(m) }
      code = ["include Devise::Orm", "include Devise::Models::Authenticatable"]
      sel.each do |m|
        cm = camelize(m)
        f = File.join(models, m + ".rb")
        code << "extend Devise::Models::#{cm}::ClassMethods" if File.file?(f) && File.read(f).include?("module ClassMethods")
        code << "include Devise::Models::#{cm}"
      end
      code << "self.devise_modules |= [#{sel.map { |m| ":" + m }.join(", ")}]"
      body.split(/,\s*(?=\w+:)/).each do |o|
        kv = o.strip.match(/\A(\w+):\s*(.+)\z/m)
        code << "self.#{kv[1]} = #{kv[2].to_s.strip.delete_suffix(",")}" unless kv.nil?
      end
      out << ind << code.join("; ") << "\n"
      cont.times { out << "\n" } # (the macro's other lines: blank, so lines keep their numbers)
      k += cont + 1
    end
    out
  end

  $rusp_cli_model_macros ||= [["", ""]].first(0) # [regex, method]: a tool gem's model macro (gems/rusp_auth/cli.rb: `auth`)

  # Model macros expanded before the model rewrite, one line for one line
  # (so file:line messages stay right): `soft_deletes` -> a default scope;
  # the model broadcasts, broadcasts_to / broadcasts (model_broadcasts_line), and the
  # broadcast_*_to methods it gives every model (include Rusp::Broadcasts).
  #: (String) -> String
  def self.expand_model_macros(src)
    src = expand_auth_macro(src) if src.match?(/^\s*devise\s+:/)
    $rusp_cli_model_macros.each { |mm| src = send(mm[1].to_s, src) if src.match?(Regexp.new(mm[0].to_s)) }
    turbo = src.match?(/^\s*[^#\n]*\bbroadcast(s|s_to|s_refreshes(_to)?|_\w+)\b/) && !src.include?("Rusp::Broadcasts")
    return src unless src.include?("soft_deletes") || src.include?("has_rich_text") || turbo
    out = +""
    n = 0
    src.each_line do |line|
      col = soft_deletes_column(line.chomp)
      rt = line.match(/\A(\s*)has_rich_text\s+:(\w+)\s*(#.*)?\z/)
      bc = turbo ? model_broadcasts_line(line.chomp, n) : ""
      n += 1 unless bc.empty?
      if turbo && line.match?(/\A\s*class\s+[A-Z][\w:]*\s*<\s*[\w:]+\s*(#.*)?\z/)
        # every model gets the broadcast_*_to methods
        out << line.chomp.sub(/\s*#.*\z/, "") << "; include Rusp::Broadcasts\n"
      elsif !bc.empty?
        out << bc << "\n"
      elsif rt
        # has_rich_text :body -- the column keeps HTML, sanitized on assignment
        # (Rusp::RichText; the editor is f.rich_text_area)
        out << "#{rt[1]}normalizes :#{rt[2]}, with: ->(html) { Rusp::RichText.sanitize(html) }\n"
      elsif col.nil?
        out << line
      else
        indent = line[/\A\s*/].to_s
        out << "#{indent}default_scope { where(#{col}: nil) }\n"
      end
    end
    out
  end

  # The model broadcast macros, on one line (callbacks and the stream's
  # method), or "" for any other line:
  #   broadcasts_to ->(product) { [product.store, "products"] }, inserts_by: :prepend, target: "list"
  #   broadcasts_to :room                 (a method of the record: its stream)
  #   broadcasts / broadcasts "products"  (created: to that stream, "plural" by default; changed: to the record's own)
  #   broadcasts_refreshes / broadcasts_refreshes_to :room
  # Each create appends (inserts_by:) the record's partial to the target
  # (the table name by default), an update replaces it, a destroy removes it.
  #: (String, Integer) -> String
  def self.model_broadcasts_line(line, n)
    m = line.match(/\A(\s*)(broadcasts_to|broadcasts_refreshes_to|broadcasts_refreshes|broadcasts)\b\s*(.*?)\s*\z/)
    return "" if m.nil?
    ind = m[1].to_s
    kind = m[2].to_s
    rest = m[3].to_s.sub(/\A\(/, "").sub(/\)\z/, "")
    stream = ""
    opts = rest
    if (lm = rest.match(/\A(?:->\s*(?:\(\s*(\w+)\s*\)|(\w+))?\s*\{(.*)\}|lambda\s*\{\s*(?:\|\s*(\w+)\s*\|)?(.*)\})\s*(?:,\s*(.*))?\z/))
      var = (lm[1] || lm[2] || lm[4]).to_s
      body = (lm[3] || lm[5]).to_s.strip
      stream = var.empty? ? body : "#{var} = self; #{body}"
      opts = lm[6].to_s
    elsif (sm = rest.match(/\A:(\w+[?!]?)\s*(?:,\s*(.*))?\z/))
      stream = sm[1].to_s
      opts = sm[2].to_s
    elsif (qm = rest.match(/\A("[^"]*"|'[^']*')\s*(?:,\s*(.*))?\z/))
      stream = qm[1].to_s
      opts = qm[2].to_s
    elsif rest.match?(/\A\w+:/) || rest.empty?
      opts = rest
    else
      return ""
    end
    action = opts[/\binserts_by:\s*:(\w+)/, 1].to_s
    action = "append" if action.empty?
    target = opts[/\btarget:\s*("[^"]*"|'[^']*'|:\w+)/, 1].to_s
    target = target.start_with?(":") ? target[1..].to_s.dump : target
    m_stream = "rusp_broadcasts_stream_#{n}"
    tgt = target.empty? ? "" : ", target: #{target}"
    # One line that starts with `after_commit :name` (the model rewrite and
    # the callbacks' dispatch read a callback at the start of a line), then
    # the methods it names: which broadcast by what the commit did.
    cb = "rusp_broadcasts_#{n}"
    head = "#{ind}after_commit :#{cb}; def #{m_stream}; #{stream}; end; def #{cb}; "
    case kind
    when "broadcasts_to"
      "#{head}if destroyed? then broadcast_remove_to(#{m_stream}) elsif previously_new_record? then broadcast_#{action}_to(#{m_stream}#{tgt}) " \
        "else broadcast_replace_to(#{m_stream}) end; end"
    when "broadcasts"
      stream = "self.class.table_name.to_s" if stream.empty?
      "#{ind}after_commit :#{cb}; def #{m_stream}; #{stream}; end; def #{cb}; if destroyed? then broadcast_remove_to(self) " \
        "elsif previously_new_record? then broadcast_#{action}_to(#{m_stream}#{tgt}) else broadcast_replace_to(self) end; end"
    when "broadcasts_refreshes_to"
      "#{head}broadcast_refresh_to(#{m_stream}); end"
    else
      "#{ind}after_commit :#{cb}; def #{cb}; previously_new_record? && !destroyed? ? broadcast_refresh_to(self.class.table_name.to_s) : broadcast_refresh_to(self); end"
    end
  end

  # tmp/rusp/soft_deletes.rb for every model with `soft_deletes`, and the
  # require lines of the manifest ("" when no model has it).
  def self.compile_soft_deletes(lib, root)
    code = +"# Generated by `rusp build` from app/models (soft_deletes). Do not edit.\n"
    any = false
    app_glob("app/models/**/*.rb").sort.each do |f|
      src = File.read(f)
      next unless src.include?("soft_deletes")
      cm = src.match(/class\s+([A-Z][\w:]*)/)
      next unless cm
      col = nil
      src.each_line { |l| col ||= soft_deletes_column(l.chomp) }
      next if col.nil?
      any = true
      cls = cm[1].to_s
      code << "class #{cls}\n  include Rusp::SoftDeletes\n\n" \
              "  def soft_delete_column\n    #{col.dump}\n  end\n\n" \
              "  def self.with_deleted\n    unscoped\n  end\n\n" \
              "  def self.only_deleted\n    unscoped.where.not(#{col}: nil)\n  end\n\n" \
              "  def self.with_trashed\n    unscoped\n  end\n\n" \
              "  def self.only_trashed\n    only_deleted\n  end\n\n" \
              "  def self.restore_all\n    only_deleted.update_all(#{col}: nil)\n  end\n" \
              "end\n\n"
    end
    return "" unless any
    File.write("#{gen_dir}/soft_deletes.rb", code)
    "require_relative #{File.join(lib, "rusp/record/soft_deletes").dump}\n" \
      "require_relative #{File.join(root, "#{gen_dir}/soft_deletes").dump}\n"
  end

  # rusp down [--retry N] [--secret S] [--message M] [--allow /prefix]... / rusp up:
  # writes or removes tmp/maintenance.json in the app directory (the file
  # `bin/<app> down` writes; running workers pick it up within a second).
  def self.maintenance(argv)
    path = ENV["RUSP_MAINTENANCE_FILE"].to_s
    path = "tmp/maintenance.json" if path.empty?
    if argv[0].to_s == "up"
      File.delete(path) if File.exist?(path)
      say "Application is now live."
      return
    end
    retry_after = 0
    secret = ""
    message = ""
    allow = []
    i = 1
    while i < argv.size
      k = argv[i].to_s
      v = argv[i + 1].to_s
      case k
      when "--retry" then retry_after = v.to_i
      when "--secret" then secret = v
      when "--message" then message = v
      when "--allow" then allow << (v.start_with?("/") ? v : "/" + v)
      else i -= 1
      end
      i += 2
    end
    dir = File.dirname(path)
    mkdir_p(dir) unless dir.empty? || dir == "."
    json = "{\"retry\":#{retry_after},\"secret\":#{secret.dump},\"message\":#{message.dump}," \
           "\"allow\":[#{allow.map(&:dump).join(",")}],\"since\":#{Time.now.to_i}}"
    File.write(path + ".tmp", json)
    File.rename(path + ".tmp", path)
    say "Application is now in maintenance mode (#{path})."
    say "Bypass: visit /#{secret} to set the bypass cookie." unless secret.empty?
  end

  # ---- OpenAPI ---------------------------------------------------------------

  #: (String) -> String
  def self.openapi_type(t)
    case t
    when "integer", "references", "bigint", "belongs_to" then "{\"type\":\"integer\"}"
    when "float", "decimal" then "{\"type\":\"number\"}"
    when "boolean" then "{\"type\":\"boolean\"}"
    when "datetime", "timestamp", "timestamptz" then "{\"type\":\"string\",\"format\":\"date-time\"}"
    when "date" then "{\"type\":\"string\",\"format\":\"date\"}"
    when "json", "jsonb" then "{\"type\":\"object\"}"
    else "{\"type\":\"string\"}"
    end
  end

  # Columns an API never shows (as_json leaves digests out too).
  #: (String) -> bool
  def self.openapi_hidden?(col)
    col.include?("digest") || col.include?("password") || col.include?("secret") || col.start_with?("otp_") ||
      col == "token" || col.end_with?("_token")
  end

  # tmp/rusp/openapi.rb (and the manifest line), when config/app.rb calls
  # Rusp.openapi; "" otherwise.
  def self.compile_openapi(root)
    cfg = Dir.glob("config/*.rb").map { |f| File.read(f).lines.reject { |l| l.lstrip.start_with?("#") }.join }.join
    return "" unless cfg.include?("Rusp.openapi")
    tables = gen_typed_table
    order = gen_strings
    gen_parse_migrations(tables, order)
    code = +"# Generated by `rusp build` (Rusp.openapi). Do not edit.\n"
    model_cols = gen_typed_table # model -> ["name:type"]
    app_glob("app/models/**/*.rb").sort.each do |f|
      src = File.read(f)
      src.scan(/^\s*class\s+([A-Z]\w*)\s*<\s*(\w[\w:]*)/).each do |x|
        cls = x[0].to_s
        next if cls == "ApplicationRecord"
        tm = src.match(/self\.table_name\s*=\s*["':](\w+)/)
        table = tm ? tm[1].to_s : pluralize(underscore(cls))
        cols = tables[table]
        next if cols.nil?
        model_cols[cls] = cols
        props = cols.reject { |c| openapi_hidden?(c.split(":")[0].to_s) }
                    .map { |c| c.split(":")[0].to_s.dump + ":" + openapi_type(c.split(":")[1].to_s) }
        json = "{\"type\":\"object\",\"properties\":{#{props.join(",")}}}"
        code << "Rusp::OpenAPI.schema(#{cls.dump}, #{json.dump})\n"
      end
    end
    app_glob("app/controllers/**/*_controller.rb").sort.each do |f|
      src = File.read(f)
      cm = src.match(/class\s+([A-Z][\w:]*)Controller\s*</)
      next if cm.nil?
      cpath = cm[1].to_s.split("::").map { |x| underscore(x) }.join("/")
      model = camelize(singularize(cpath.split("/").last.to_s))
      model = "" unless model_cols.key?(model)
      # public actions: defs before the first `private`/`protected`
      pub = src.split(/^\s*(?:private|protected)\s*$/).first.to_s
      actions = pub.scan(/^\s*def\s+([a-z_]\w*[?!]?)/).map { |x| x[0].to_s }.reject { |a| a.start_with?("self") }
      body = ""
      pm = src.match(/params\.require\(:(\w+)\)\.permit\(([^)]*)\)/)
      if pm
        key = pm[1].to_s
        attrs = pm[2].to_s.scan(/:(\w+)/).map { |x| x[0].to_s }
        cols = model_cols[camelize(key)] || model_cols[model] || gen_strings
        props = attrs.map do |a|
          c = cols.find { |x| x.split(":")[0].to_s == a }
          a.dump + ":" + openapi_type(c.nil? ? "string" : c.split(":")[1].to_s)
        end
        body = "{\"type\":\"object\",\"required\":[#{key.dump}],\"properties\":{#{key.dump}:{\"type\":\"object\",\"properties\":{#{props.join(",")}}}}}"
      end
      secured_all = false
      secured_only = gen_strings
      secured_except = gen_strings
      src.each_line do |line|
        next unless line.match?(/before_action\s+:authenticate_token!/)
        if (o = line.match(/only:\s*\[([^\]]*)\]/))
          o[1].to_s.scan(/:(\w+)/).each { |x| secured_only << x[0].to_s }
        elsif (e = line.match(/except:\s*\[([^\]]*)\]/))
          secured_all = true
          e[1].to_s.scan(/:(\w+)/).each { |x| secured_except << x[0].to_s }
        else
          secured_all = true
        end
      end
      actions.each do |a|
        sec = (secured_all && !secured_except.include?(a)) || secured_only.include?(a) ||
              pub.match?(/def\s+#{a}\b[^\n]*\n(?:(?!^\s*def\s).)*authenticate_token!/m)
        b = %w[create update].include?(a) ? body : ""
        code << "Rusp::OpenAPI.action(#{(cpath + "#" + a).dump}, model: #{model.dump}, body: #{b.dump}, secured: #{(sec ? "1" : "").dump})\n"
      end
    end
    File.write("#{gen_dir}/openapi.rb", code)
    "require_relative #{File.join(root, "#{gen_dir}/openapi").dump}\n"
  end

  # ---- factories (rusp test) --------------------------------------------------
  #
  #   # test/factories.rb (or test/factories/*.rb)
  #   Rusp.factory :user do
  #     email { |n| "user#{n}@example.com" }      # n counts per factory: 1, 2, ...
  #     password "password123"
  #     admin false
  #   end
  #   Rusp.factory :admin, class: "User", parent: :user do
  #     admin true
  #   end
  #   Rusp.factory :post do
  #     title { "Hello" }
  #     user                                        # association: create(:user) unless given
  #     association :editor, factory: :admin
  #   end
  #
  # Tests call build(:user, email: "x"), create(:post), create_list(:post, 3),
  # attributes_for(:user); `rusp test` rewrites those calls to the typed
  # methods it generates here (build_user, create_post, ...), so each one
  # returns its own model class.

  # [[name, class, parent, [[kind, attr, expr]]]] kind: "attr" / "assoc"
  def self.parse_factories
    files = Dir.glob("test/factories.rb") + Dir.glob("test/factories/**/*.rb").sort
    # (and spec/factories' FactoryBot.define blocks, read as Rusp.factory: cli/rspec.rb)
    sources = files.map { |f| [f, File.read(f)] } + rspec_factory_sources
    out = []
    sources.each do |f, text|
      cur = nil
      indent = -1
      text.each_line.with_index do |raw, i|
        line = raw.chomp
        st = line.strip
        next if st.empty? || st.start_with?("#")
        if cur.nil?
          m = st.match(/\ARusp\.factory\s*\(?\s*:(\w+)(.*?)\)?\s+do\s*\z/)
          die("#{f}:#{i + 1}: expected `Rusp.factory :name do`") if m.nil?
          opts = m[2].to_s
          cm = opts.match(/class:\s*["']?([A-Z][\w:]*)["']?/)
          pm = opts.match(/parent:\s*:(\w+)/)
          cur = [m[1].to_s, cm ? cm[1].to_s : "", pm ? pm[1].to_s : "", []]
          indent = line.length - line.lstrip.length
          next
        end
        if st == "end" && line.length - line.lstrip.length == indent
          out << cur
          cur = nil
          next
        end
        if (a = st.match(/\Aassociation\s+:(\w+)(?:\s*,\s*factory:\s*:(\w+))?\s*\z/))
          cur[3] << ["assoc", a[1].to_s, (a[2] || a[1]).to_s]
        elsif (b = st.match(/\A(\w+)\s*\{\s*(?:\|\s*n\s*\|)?(.*)\}\s*\z/))
          cur[3] << ["attr", b[1].to_s, b[2].to_s.strip]
        elsif (v = st.match(/\A(\w+)\s+(.+)\z/))
          cur[3] << ["attr", v[1].to_s, v[2].to_s.strip]
        elsif (w = st.match(/\A(\w+)\z/))
          cur[3] << ["assoc", w[1].to_s, w[1].to_s]
        else
          die("#{f}:#{i + 1}: can't read this factory line: #{st}")
        end
      end
      die("#{f}: a Rusp.factory block is not closed") unless cur.nil?
    end
    out
  end

  # tmp/rusp/test_factories.rb ("" when the app has no factories).
  def self.compile_factories
    facts = parse_factories
    return "" if facts.empty?
    by = {}
    facts.each { |fa| by[fa[0]] = fa }
    code = +"# Generated by `rusp test` from test/factories. Do not edit.\nclass Rusp::TestCase\n"
    code << "  def rusp_factory_next(name)\n    $rusp_factory_seq ||= {}\n    n = ($rusp_factory_seq[name] || 0) + 1\n" \
            "    $rusp_factory_seq[name] = n\n    n\n  end\n\n"
    facts.each do |fa|
      name = fa[0]
      # the parent's lines first, then this factory's (a later line wins)
      lines = []
      chain = [fa]
      p = fa[2]
      while !p.empty?
        pa = by[p]
        die("factory #{name}: no parent factory #{p}") if pa.nil?
        chain.unshift(pa)
        p = pa[2]
      end
      klass = ""
      chain.each do |c|
        klass = c[1] unless c[1].empty?
        c[3].each do |l|
          lines.reject! { |x| x[1] == l[1] }
          lines << l
        end
      end
      klass = camelize(chain[0][0]) if klass.empty?
      code << "  def build_#{name}(**o)\n    n = rusp_factory_next(#{name.dump})\n    r = #{klass}.new\n"
      declared = []
      lines.each do |l|
        attr = l[1]
        declared << attr
        if l[0] == "assoc"
          declared << attr + "_id"
          code << "    if o.key?(:#{attr}_id)\n      r.#{attr}_id = o[:#{attr}_id]\n" \
                  "    else\n      r.#{attr} = o.key?(:#{attr}) ? o[:#{attr}] : create_#{l[2]}\n    end\n"
        else
          code << "    r.#{attr} = o.key?(:#{attr}) ? o[:#{attr}] : (#{l[2]})\n"
        end
      end
      code << "    rest = o.reject { |k, _v| [#{declared.map(&:dump).join(", ")}].include?(k.to_s) }\n" \
              "    r.assign_attributes(rest) unless rest.empty?\n    r\n  end\n\n"
      code << "  def create_#{name}(**o)\n    r = build_#{name}(**o)\n    r.save!\n    r\n  end\n\n"
      code << "  def create_#{name}_list(count, **o)\n    (1..count).map { create_#{name}(**o) }\n  end\n\n"
      code << "  def build_#{name}_list(count, **o)\n    (1..count).map { build_#{name}(**o) }\n  end\n\n"
      code << "  def attributes_for_#{name}(**o)\n    n = rusp_factory_next(#{name.dump})\n    h = {}\n"
      lines.each do |l|
        next if l[0] == "assoc"
        code << "    h[#{l[1].dump}] = o.key?(:#{l[1]}) ? o[:#{l[1]}] : (#{l[2]})\n"
      end
      code << "    h\n  end\n\n"
    end
    code << "end\n"
    File.write("#{gen_dir}/test_factories.rb", code)
    "require_relative #{File.join(Dir.pwd, "#{gen_dir}/test_factories").dump}\n"
  end

  # create(:user, x: 1) -> create_user(x: 1); create_list(:post, 3) -> create_post_list(3)
  #: (String) -> String
  def self.rewrite_factory_calls(line)
    return line unless line.match?(/\b(build|create|build_list|create_list|attributes_for)\(\s*:/)
    l = line.gsub(/\b(create|build)_list\(\s*:(\w+)\s*,\s*/) { $1.to_s + "_" + $2.to_s + "_list(" }
    l.gsub(/\b(build|create|attributes_for)\(\s*:(\w+)\s*(,\s*)?/) { $1.to_s + "_" + $2.to_s + "(" }
  end
end
