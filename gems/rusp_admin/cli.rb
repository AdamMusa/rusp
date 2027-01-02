# The admin panel's build-time half (gem rusp_admin; the library is admin.rb here, docs/admin.md):
#
#   rusp generate admin [Model]   app/admin/<model>_admin.rb (+ config/initializers/admin.rb)
#   rusp destroy admin Model
#   rusp build                    app/admin/*.rb -> tmp/rusp/admin.rb
#
# A resource's class body is a small declarative DSL. Nothing in it runs
# at build time: this file reads it as text (one call per line; a call may
# continue on the next line after a comma or an open bracket), together
# with the schema (db/migrate) and the models (associations, enums,
# attachments, searchable, validations, scopes) and app/policies, and
# writes plain Ruby: the resources as data, per-model `case` tables that
# read and write fields by name, per-resource scope/action dispatch, the
# admin controller and its routes. The app never looks anything up by a
# computed name.
module RuspCLI
  # What the models tell the admin about one model.
  class AdminModel
    attr_accessor :cls, :table, :cols, :belongs, :has_many, :enums, :searchable, :ones, :manys,
                  :secure_password, :required, :scopes, :enum_scopes, :file, :policy, :policy_queries

    def initialize(cls)
      @cls = cls
      @table = ""
      @cols = RuspCLI.gen_strings            # "name:type"
      @belongs = RuspCLI.gen_rows            # [assoc, fk, target class, "optional"/"", "poly"/""]
      @has_many = RuspCLI.gen_rows           # [name, target class, fk ("" when not a plain fk)]
      @enums = RuspCLI.gen_rows              # [attr, "label:value,..."]
      @searchable = RuspCLI.gen_strings
      @ones = RuspCLI.gen_strings
      @manys = RuspCLI.gen_strings
      @secure_password = false
      @required = RuspCLI.gen_strings
      @scopes = RuspCLI.gen_strings          # zero-argument scopes that filter (not just order)
      @enum_scopes = RuspCLI.gen_strings
      @file = ""
      @policy = ""
      @policy_queries = RuspCLI.gen_strings
    end

    def col_type(name)
      @cols.each do |c|
        parts = c.split(":")
        return parts[1].to_s if parts[0].to_s == name
      end
      ""
    end

    def column?(name)
      !col_type(name).empty?
    end

    def enum_pairs(attr)
      @enums.each { |e| return e[1].to_s if e[0].to_s == attr }
      ""
    end
  end

  class AdminField
    attr_accessor :name, :label, :type, :widget, :column, :readonly, :required, :help, :target, :choices, :values,
                  :placeholder, :rows, :sensitive, :target_cls

    def initialize(name, type, widget, column)
      @name = name
      @label = RuspCLI.admin_label(name)
      @type = type
      @widget = widget
      @column = column
      @readonly = false
      @required = false
      @help = ""
      @target = ""
      @target_cls = ""
      @choices = RuspCLI.gen_strings
      @values = RuspCLI.gen_strings
      @placeholder = ""
      @rows = 0
      @sensitive = false
    end
  end

  # One app/admin resource: the DSL calls as written, then the full config.
  class AdminResource
    attr_accessor :cls, :file, :model, :calls, :methods, :slug, :label, :singular, :param_key, :title_field, :per_page,
                  :sort_field, :sort_dir, :menu_group, :fts, :lock_version, :recent_field, :fields, :columns, :form,
                  :show, :search, :filters, :scopes, :export, :allowed, :actions, :children, :computed, :info

    def initialize(cls, file)
      @cls = cls
      @file = file
      @model = ""
      @calls = RuspCLI.gen_rows            # [line, name, args...]
      @methods = RuspCLI.gen_strings
      @slug = ""
      @label = ""
      @singular = ""
      @param_key = ""
      @title_field = "id"
      @per_page = 0
      @sort_field = "id"
      @sort_dir = "desc"
      @menu_group = ""
      @fts = false
      @lock_version = false
      @recent_field = "id"
      @fields = [AdminField.new("id", "integer", "readonly", "id")]
      @fields.clear
      @columns = RuspCLI.gen_strings
      @form = RuspCLI.gen_strings
      @show = RuspCLI.gen_strings
      @search = RuspCLI.gen_strings
      @filters = RuspCLI.gen_strings
      @scopes = RuspCLI.gen_strings
      @export = RuspCLI.gen_strings
      @allowed = RuspCLI.gen_strings
      @actions = RuspCLI.gen_rows          # [name, label, confirm, "bulk"/""]
      @children = RuspCLI.gen_rows         # [name, label, target slug, fk]
      @computed = RuspCLI.gen_strings
      @info = nil
    end

    def field(name)
      @fields.each { |f| return f if f.name == name }
      nil
    end
  end

  ADMIN_BUILTIN = %w[index show new edit destroy export]
  ADMIN_DSL = %w[model label title_field menu per_page sort columns search filters scopes form show readonly export
                 has_many actions field action bulk_action]
  ADMIN_TITLE_NAMES = %w[name title label full_name display_name email subject username slug code number]

  def self.gen_rows
    a = [[""]]
    a.clear
    a
  end

  def self.admin_label(name)
    s = name.delete_suffix("_id").tr("_", " ")
    s = s[0].to_s.upcase + s[1..].to_s unless s.empty?
    s = "ID" if name == "id"
    s = s.sub(/\bUrl\b/, "URL").sub(/\bIp\b/, "IP")
    s
  end

  def self.admin_sensitive?(name)
    name.match?(/password|digest|token|secret|otp|api_key|nonce/)
  end

  # The admin is compiled in when config/routes.rb mounts it; an app that
  # mounts no tool (cli/modules.rb) has it whenever app/admin has resources.
  def self.admin_used?
    return tool_mounted?("admin") if tools_app?
    !Dir.glob("app/admin/**/*.rb").empty? || !Dir.glob("app/avo/resources/**/*.rb").empty?
  end

  # ---- reading the models ------------------------------------------------------------

  # Model classes (descendants of ApplicationRecord) with what the admin
  # needs to know about each.
  def self.admin_models
    tables = gen_typed_table
    order = gen_strings
    gen_parse_migrations(tables, order)
    names = gen_strings
    supers = gen_strings
    bodies = gen_strings
    files = gen_strings
    Dir.glob("app/models/**/*.rb").sort.each do |f|
      cur = -1
      File.read(f).each_line do |line|
        if (m = line.match(/\A\s*class\s+([A-Z][\w:]*)\s*<\s*([\w:]+)/))
          names << m[1].to_s
          supers << m[2].to_s
          bodies << ""
          files << f
          cur = bodies.size - 1
        elsif cur >= 0
          bodies[cur] = bodies[cur] + line
        end
      end
    end
    models = gen_strings
    changed = true
    while changed
      changed = false
      names.each_with_index do |n, i|
        next if models.include?(n)
        s = supers[i]
        if s == "ApplicationRecord" || s == "Rusp::Record" || models.include?(s)
          models << n
          changed = true
        end
      end
    end
    policies = admin_policies
    out = [AdminModel.new("")]
    out.clear
    names.each_with_index do |cls, i|
      next unless models.include?(cls)
      body = bodies[i]
      next if cls == "ApplicationRecord" || body.match?(/self\.abstract_class\s*=\s*true/)
      info = AdminModel.new(cls)
      info.file = files[i]
      tm = body.match(/self\.table_name\s*=\s*["':](\w+)/)
      info.table = tm ? tm[1].to_s : pluralize(underscore(cls.split("::").last.to_s))
      cols = tables[info.table]
      info.cols = cols.nil? ? gen_strings : cols
      body.each_line do |line|
        if (m = line.match(/\A\s*belongs_to\s+:(\w+)(.*)$/))
          a = m[1].to_s
          rest = m[2].to_s
          cn = rest.match(/class_name:\s*["']([\w:]+)["']/)
          fk = rest.match(/foreign_key:\s*[:"'](\w+)/)
          target = cn ? cn[1].to_s : camelize(a)
          info.belongs << [a, fk ? fk[1].to_s : a + "_id", target, rest.include?("optional: true") ? "optional" : "",
                           rest.include?("polymorphic: true") ? "poly" : ""]
        elsif (m = line.match(/\A\s*(has_many|has_and_belongs_to_many)\s+:(\w+)(.*)$/))
          a = m[2].to_s
          rest = m[3].to_s
          cn = rest.match(/class_name:\s*["']([\w:]+)["']/)
          target = cn ? cn[1].to_s : camelize(singularize(a))
          fk = ""
          if m[1].to_s == "has_many" && !rest.include?("through:") && !rest.include?("as:")
            fm = rest.match(/foreign_key:\s*[:"'](\w+)/)
            fk = fm ? fm[1].to_s : underscore(cls.split("::").last.to_s) + "_id"
          end
          info.has_many << [a, target, fk]
        elsif (m = line.match(/\A\s*has_one_attached\s+:(\w+)/))
          info.ones << m[1].to_s
        elsif (m = line.match(/\A\s*has_many_attached\s+:(\w+)/))
          info.manys << m[1].to_s
        elsif (m = line.match(/\A\s*searchable\s+(.*)$/))
          m[1].to_s.scan(/:(\w+)/).each { |x| info.searchable << x[0].to_s unless x[0].to_s == "tokenize" }
        elsif (m = line.match(/\A\s*validates\s+(.*)$/))
          rest = m[1].to_s
          if rest.match?(/presence:\s*true/)
            rest.split(/\w+:/)[0].to_s.scan(/:(\w+)/).each { |x| info.required << x[0].to_s }
          end
        elsif line.match?(/\A\s*enum\s/)
          e = gen_parse_enum(line)
          unless e.empty?
            info.enums << [e[0], e[1]]
            if e[2].empty? && e[3].empty?
              e[1].split(",").each { |p| info.enum_scopes << p.split(":")[0].to_s }
            end
          end
        end
      end
      info.secure_password = body.include?("Rusp::SecurePassword") || body.include?("has_secure_password")
      lines = body.lines
      lines.each_with_index do |line, li|
        sm = line.match(/\A\s*scope\s+:(\w+)/)
        next unless sm
        lam = gen_scope_lambda(lines, li)
        next if lam.empty? || !lam[0].to_s.strip.empty?
        b = lam[1].to_s
        next if b.match?(/\A\s*(order|reorder|limit|includes|preload)\(/) # ordering, not a subset
        info.scopes << sm[1].to_s
      end
      pol = policies[cls + "Policy"]
      if pol
        info.policy = cls + "Policy"
        info.policy_queries = pol
      end
      out << info
    end
    out
  end

  # "XPolicy" => [query, ...] (its own `...?` methods plus ApplicationPolicy's).
  def self.admin_policies
    t = gen_typed_table
    base = gen_strings
    Dir.glob("app/policies/**/*.rb").sort.each do |f|
      cls = ""
      priv = false
      File.read(f).each_line do |line|
        if (m = line.match(/^\s*class\s+([A-Z][\w:]*)/))
          cls = m[1].to_s
          priv = false
          t[cls] = gen_strings unless t.key?(cls)
        elsif line.match?(/^\s*(private|protected)\s*$/)
          priv = true
        elsif !cls.empty? && !priv && (m = line.match(/^\s*def\s+([a-z_]\w*\?)/))
          t[cls] << m[1].to_s unless t[cls].include?(m[1].to_s)
          base << m[1].to_s if cls == "ApplicationPolicy" && !base.include?(m[1].to_s)
        end
      end
    end
    t.each { |_k, v| base.each { |q| v << q unless v.include?(q) } }
    t
  end

  # ---- reading app/admin ---------------------------------------------------------------

  # Top-level arguments of a call ("a, :b, c: [1, 2]" -> ["a", ":b", "c: [1, 2]"]).
  def self.admin_split_args(s)
    parts = gen_strings
    cur = +""
    depth = 0
    quote = ""
    i = 0
    while i < s.length
      ch = s[i].to_s
      if !quote.empty?
        cur << ch
        if ch == "\\"
          cur << s[i + 1].to_s
          i += 2
          next
        end
        quote = "" if ch == quote
      elsif ch == "\"" || ch == "'"
        quote = ch
        cur << ch
      elsif ch == "(" || ch == "[" || ch == "{"
        depth += 1
        cur << ch
      elsif ch == ")" || ch == "]" || ch == "}"
        depth -= 1
        cur << ch
      elsif ch == "," && depth == 0
        parts << cur.strip
        cur = +""
      else
        cur << ch
      end
      i += 1
    end
    parts << cur.strip unless cur.strip.empty?
    parts
  end

  # A literal as text: :sym / "str" / 'str' / 12 / true / Const; arrays
  # (%w[a b], [:a, :b]) as their elements joined by "\x1f".
  def self.admin_value(v)
    x = v.strip
    if (m = x.match(/\A%[wi][\[(](.*)[\])]\z/m))
      return m[1].to_s.split(/\s+/).reject(&:empty?).join("\x1f")
    end
    if x.start_with?("[") && x.end_with?("]")
      return admin_split_args(x[1, x.length - 2].to_s).map { |e| admin_value(e) }.join("\x1f")
    end
    return x[1..].to_s if x.match?(/\A:\w+[?!]?\z/)
    return x[2, x.length - 3].to_s if x.match?(/\A:"[^"]*"\z/)
    if (x.start_with?("\"") && x.end_with?("\"")) || (x.start_with?("'") && x.end_with?("'"))
      return x[1, x.length - 2].to_s.gsub("\\\"", "\"").gsub("\\'", "'")
    end
    x
  end

  def self.admin_die(res, line, msg)
    die("#{res.file}:#{line}: #{msg}")
  end

  # app/admin/*.rb -> resources with their DSL calls and method names.
  def self.admin_read_resources
    out = [AdminResource.new("", "")]
    out.clear
    Dir.glob("app/admin/**/*.rb").sort.each do |f|
      lines = File.read(f).lines
      res = nil
      body_indent = -1
      skip_until = -1
      i = 0
      while i < lines.size
        raw = lines[i].chomp
        stripped = raw.strip
        ind = raw.length - raw.lstrip.length
        lineno = i + 1
        i += 1
        if skip_until >= 0
          skip_until = -1 if ind == skip_until && stripped.match?(/\Aend\b/)
          next
        end
        next if stripped.empty? || stripped.start_with?("#")
        if (m = stripped.match(/\Aclass\s+([A-Z][\w:]*)\s*<\s*([\w:]+)/))
          sup = m[2].to_s
          if sup == "Rusp::Admin::Resource" || sup == "Admin::Resource"
            res = AdminResource.new(m[1].to_s, f)
            out << res
            body_indent = -1
          end
          next
        end
        next if res.nil?
        if body_indent < 0
          body_indent = ind
        end
        if ind < body_indent
          res = nil if stripped.match?(/\Aend\b/)
          next
        end
        next if ind > body_indent
        if (m = stripped.match(/\Adef\s+(self\.)?([a-z_]\w*[?!]?)/))
          res.methods << m[2].to_s if m[1].to_s.empty?
          skip_until = ind unless stripped.match?(/\bend\s*\z/) || stripped.include?(";")
          next
        end
        next if stripped.match?(/\A(private|protected|public|include|extend|attr_\w+|[A-Z]\w*\s*=)\b/)
        cm = stripped.match(/\A([a-z_]\w*)\s*\(?\s*(.*)\z/)
        admin_die(res, lineno, "cannot read `#{stripped}`") if cm.nil?
        name = cm[1].to_s
        admin_die(res, lineno, "unknown admin declaration `#{name}` (#{ADMIN_DSL.join(", ")})") unless ADMIN_DSL.include?(name)
        text = cm[2].to_s
        # continuation lines: trailing comma or unbalanced brackets
        while i < lines.size && (text.rstrip.end_with?(",") || text.count("([{") > text.count(")]}"))
          text = text + " " + lines[i].strip
          i += 1
        end
        text = text.strip
        text = text[0, text.length - 1].to_s if stripped.include?("(") && text.end_with?(")") && text.count("(") < text.count(")")
        text = text.sub(/\s+#.*\z/, "") unless text.include?("\"") || text.include?("'")
        row = [lineno.to_s, name]
        admin_split_args(text).each { |a| row << a }
        res.calls << row
      end
    end
    Dir.glob("app/avo/resources/**/*.rb").sort.each do |f|
      r = admin_read_avo(f)
      out << r unless r.nil? || out.any? { |x| admin_declared_model(x) == r.calls[0][2].to_s }
    end
    out
  end

  # The model an app/admin resource is for, as admin_resolve reads it: its
  # `model` line, else its class name without "Admin".
  #: (RuspCLI::AdminResource) -> String
  def self.admin_declared_model(res)
    m = res.cls.delete_suffix("Admin")
    res.calls.each { |c| m = c[2].to_s.strip if c[1] == "model" }
    m
  end

  # Avo's fields as the admin's columns, form and show (field :body, as: :textarea).
  AVO_LIST_TYPES = %w[id text number date_time date boolean select belongs_to badge status country]
  AVO_SKIP_TYPES = %w[has_many has_one has_and_belongs_to_many heading tags key_value trix markdown]

  # An Avo resource (app/avo/resources: `class Avo::Resources::Post <
  # Avo::BaseResource` with `def fields; field :title, as: :text; ...; end`)
  # as an admin resource of the same model: its fields are the columns, the
  # form and the show page, its has_many fields the associated lists, its
  # title the title field. Fields the model has no column or association
  # for (computed ones) are left out; nil when the model is not one.
  #: (String) -> RuspCLI::AdminResource?
  def self.admin_read_avo(f)
    src = File.read(f)
    m = src.match(/^\s*class\s+(?:::)?Avo::Resources::([\w:]+)\s*<\s*(?:::)?Avo::BaseResource\b/)
    return nil if m.nil?
    model = m[1].to_s
    mc = src.match(/^\s*self\.model_class\s*=\s*:*"?([A-Z][\w:]*)"?/)
    model = mc[1].to_s unless mc.nil?
    info = admin_find_model(admin_models, model)
    return nil if info.nil?
    # (a belongs_to whose column the table lacks is no field: the model
    # and its schema disagree, and the admin leaves it out)
    assoc = info.belongs.select { |b| b[4].to_s == "poly" || info.column?(b[1].to_s) }.map { |b| b[0].to_s } +
            info.has_many.map { |h| h[0].to_s } + info.ones + info.manys
    res = AdminResource.new("RuspAvo" + model.gsub("::", "") + "Admin", f)
    res.calls << ["1", "model", model]
    cols = gen_strings
    form = gen_strings
    show = gen_strings
    kids = gen_strings
    src.lines.each_with_index do |raw, i|
      code = gen_strip_comment(raw.chomp).strip
      if (tm = code.match(/\Aself\.title\s*=\s*:(\w+)/)) && (info.column?(tm[1].to_s))
        res.calls << [(i + 1).to_s, "title_field", ":" + tm[1].to_s]
        next
      end
      fm = code.match(/\Afield\s+:(\w+)(?:\s*,\s*as:\s*:(\w+))?/)
      next if fm.nil?
      name = fm[1].to_s
      type = fm[2].to_s
      if %w[has_many has_and_belongs_to_many].include?(type)
        kids << name if info.has_many.any? { |h| h[0].to_s == name }
        next
      end
      next if AVO_SKIP_TYPES.include?(type)
      next unless info.column?(name) || assoc.include?(name)
      cols << name if type.empty? || AVO_LIST_TYPES.include?(type)
      form << name unless type == "id" || name == "id" || %w[created_at updated_at].include?(name)
      show << name
      res.calls << [(i + 1).to_s, "field", ":" + name, "as: :textarea"] if %w[textarea code].include?(type)
    end
    cols.unshift("id") unless cols.include?("id")
    res.calls << ["1", "columns"] + cols.map { |c| ":" + c }
    res.calls << ["1", "form"] + form.map { |c| ":" + c } unless form.empty?
    res.calls << ["1", "show"] + show.map { |c| ":" + c } unless show.empty?
    res.calls << ["1", "has_many"] + kids.map { |c| ":" + c } unless kids.empty?
    res
  end

  # ---- inference -------------------------------------------------------------------------

  def self.admin_find_model(models, cls)
    models.each { |m| return m if m.cls == cls }
    nil
  end

  # Every field a model offers, with types and widgets from the schema.
  def self.admin_model_fields(info)
    fields = [AdminField.new("id", "integer", "readonly", "id")]
    fields.clear
    fks = gen_strings
    polys = gen_strings
    info.belongs.each do |b|
      if b[4].to_s == "poly"
        polys << b[0].to_s + "_id"
        polys << b[0].to_s + "_type"
      else
        fks << b[1].to_s
      end
    end
    info.cols.each do |c|
      name = c.split(":")[0].to_s
      type = c.split(":")[1].to_s
      next if name == "lock_version"
      if fks.include?(name)
        b = info.belongs.find { |x| x[1].to_s == name }
        f = AdminField.new(b[0].to_s, "belongs_to", "belongs_to", name)
        f.target_cls = b[2].to_s
        f.required = b[3].to_s != "optional"
        fields << f
        next
      end
      pairs = info.enum_pairs(name)
      f = if !pairs.empty?
            e = AdminField.new(name, "enum", "select", name)
            pairs.split(",").each do |p|
              e.choices << p.split(":")[0].to_s
              e.values << p.split(":")[1].to_s
            end
            e
          else
            case type
            when "text" then AdminField.new(name, "text", "textarea", name)
            when "boolean" then AdminField.new(name, "boolean", "toggle", name)
            when "integer", "bigint" then AdminField.new(name, "integer", "number", name)
            when "float", "decimal", "real" then AdminField.new(name, "float", "number", name)
            when "date" then AdminField.new(name, "date", "date", name)
            when "datetime", "timestamp", "time" then AdminField.new(name, "datetime", "datetime", name)
            else
              w = if name.include?("email") then "email"
                  elsif name == "url" || name.end_with?("_url") || name == "website" then "url"
                  elsif name == "color" || name.end_with?("_color") then "color"
                  else "text"
                  end
              AdminField.new(name, "string", w, name)
            end
          end
      f.readonly = true if name == "id" || name == "created_at" || name == "updated_at" || polys.include?(name) ||
                           (name.end_with?("_count") && f.type == "integer")
      f.widget = "readonly" if name == "id"
      f.sensitive = admin_sensitive?(name)
      f.required = true if info.required.include?(name)
      fields << f
    end
    info.ones.each { |n| fields << AdminField.new(n, "attachment", "file", n) }
    info.manys.each { |n| fields << AdminField.new(n, "attachments", "files", n) }
    if info.secure_password
      f = AdminField.new("password", "password", "password", "password")
      f.sensitive = false
      fields << f
    end
    fields
  end

  # Resolves the resource: the model's fields, defaults from the schema,
  # then the DSL's declarations on top.
  def self.admin_resolve(res, models, all)
    res.model = res.cls.delete_suffix("Admin")
    res.calls.each { |c| res.model = c[2].to_s.strip if c[1] == "model" }
    info = admin_find_model(models, res.model)
    die("#{res.file}: #{res.cls} is for #{res.model}, which is not a model in app/models (declare `model ClassName`)") if info.nil?
    res.info = info
    res.slug = info.table
    die("#{res.file}: the resource slug `#{res.slug}` is reserved (audit, search, assets)") if %w[audit search assets].include?(res.slug)
    res.singular = admin_label(underscore(res.model.split("::").last.to_s)).tr("_", " ")
    res.label = admin_label(info.table)
    res.param_key = underscore(res.model.split("::").last.to_s)
    res.fts = !info.searchable.empty?
    res.lock_version = info.column?("lock_version")
    res.recent_field = info.column?("created_at") ? "created_at" : "id"
    res.fields = admin_model_fields(info)
    res.allowed = ADMIN_BUILTIN.dup
    # defaults
    titles = ADMIN_TITLE_NAMES.select { |n| info.column?(n) && !admin_sensitive?(n) }
    if titles.empty?
      sc = res.fields.find { |f| f.type == "string" && !f.sensitive }
      res.title_field = sc.nil? ? "id" : sc.name
    else
      res.title_field = titles[0].to_s
    end
    if info.column?("created_at")
      res.sort_field = "created_at"
    end
    plain = res.fields.reject { |f| f.sensitive || f.type == "password" }
    cols = gen_strings
    cols << "id"
    cols << res.title_field unless res.title_field == "id"
    plain.each do |f|
      next if cols.size >= 7 || cols.include?(f.name)
      next if f.type == "text" || f.type == "attachments" || f.name == "updated_at" || f.name == "created_at" || f.readonly
      cols << f.name
    end
    cols << "created_at" if info.column?("created_at") && cols.size < 8
    res.columns = cols
    res.show = plain.map(&:name)
    res.form = res.fields.reject { |f| f.readonly || f.sensitive || f.name == "id" }.map(&:name)
    if res.fts
      res.search = info.searchable.select { |c| !res.field(c).nil? }
      res.search = info.searchable.dup if res.search.empty?
    else
      res.search = plain.select { |f| f.type == "string" && f.widget != "color" }.map(&:name).first(3)
    end
    res.filters = plain.select { |f| f.type == "enum" || f.type == "boolean" || f.type == "belongs_to" || f.type == "date" }.map(&:name)
    res.filters << "created_at" if info.column?("created_at")
    res.scopes = info.scopes.dup
    res.export = plain.reject { |f| f.type == "attachment" || f.type == "attachments" }.map(&:name)
    info.has_many.each do |h|
      target = admin_find_model(models, h[1].to_s)
      next if target.nil?
      res.children << [h[0].to_s, admin_label(h[0].to_s), target.table, h[2].to_s]
    end
    # declarations
    res.calls.each do |c|
      line = c[0].to_s.to_i
      name = c[1].to_s
      args = c[2..].to_a
      pos = args.reject { |a| a.match?(/\A\w+:\s/) && !a.start_with?("::") }.map { |a| admin_value(a) }
      kw = gen_typed_table
      args.each do |a|
        km = a.match(/\A(\w+):\s+(.*)\z/m)
        kw[km[1].to_s] = [admin_value(km[2].to_s)] if km
      end
      case name
      when "model" then nil
      when "label"
        res.label = pos[0].to_s
        res.singular = admin_kw(kw, "singular") unless admin_kw(kw, "singular").empty?
      when "title_field" then res.title_field = pos[0].to_s
      when "menu" then res.menu_group = pos[0].to_s
      when "per_page" then res.per_page = pos[0].to_s.to_i
      when "sort"
        res.sort_field = pos[0].to_s
        res.sort_dir = pos[1].to_s == "asc" ? "asc" : "desc"
      when "columns" then res.columns = admin_names(pos)
      when "search" then res.search = admin_names(pos)
      when "filters" then res.filters = admin_names(pos)
      when "scopes" then res.scopes = admin_names(pos)
      when "form" then res.form = admin_names(pos)
      when "show" then res.show = admin_names(pos)
      when "export" then res.export = admin_names(pos)
      when "has_many"
        keep = admin_names(pos)
        res.children = res.children.select { |ch| keep.include?(ch[0].to_s) }
      when "actions"
        list = admin_names(pos)
        list.each { |a| admin_die(res, line, "unknown built-in action :#{a} (#{ADMIN_BUILTIN.join(", ")})") unless ADMIN_BUILTIN.include?(a) }
        res.allowed = list
      when "readonly"
        admin_names(pos).each do |n|
          f = admin_field_or_computed(res, n, line)
          f.readonly = true
        end
      when "field"
        f = admin_field_or_computed(res, pos[0].to_s, line)
        as = admin_kw(kw, "as")
        unless as.empty?
          ok = %w[text textarea number toggle date datetime select belongs_to file files email url password color hidden readonly]
          admin_die(res, line, "unknown widget as: :#{as} (#{ok.join(", ")})") unless ok.include?(as)
          f.widget = as
          f.readonly = true if as == "readonly"
        end
        f.label = admin_kw(kw, "label") unless admin_kw(kw, "label").empty?
        f.help = admin_kw(kw, "help") unless admin_kw(kw, "help").empty?
        f.placeholder = admin_kw(kw, "placeholder") unless admin_kw(kw, "placeholder").empty?
        f.rows = admin_kw(kw, "rows").to_i unless admin_kw(kw, "rows").empty?
        f.required = admin_kw(kw, "required") == "true" unless admin_kw(kw, "required").empty?
        unless admin_kw(kw, "choices").empty?
          f.choices = admin_kw(kw, "choices").split("\x1f")
          f.values = gen_strings
          f.widget = "select" if as.empty?
        end
      when "action", "bulk_action"
        an = pos[0].to_s
        admin_die(res, line, "#{name} :#{an} needs a method `def #{an}(#{name == "action" ? "record" : "records"})` in #{res.cls}") unless res.methods.include?(an)
        label = admin_kw(kw, "label").empty? ? admin_label(an) : admin_kw(kw, "label")
        res.actions << [an, label, admin_kw(kw, "confirm"), name == "bulk_action" ? "bulk" : ""]
      end
    end
    # every listed name must be a field (or a computed method of the resource)
    [res.columns, res.form, res.show, res.search, res.filters, res.export].each do |list|
      list.each { |n| admin_field_or_computed(res, n, 0) }
    end
    admin_field_or_computed(res, res.title_field, 0) unless res.title_field == "id"
    res.search.each do |n|
      f = res.field(n)
      die("#{res.file}: search :#{n} is not a text column of #{res.model}") if f.nil? || f.type == "computed" || f.type == "attachment" || f.type == "attachments"
    end
    res.scopes.each do |s|
      next if info.scopes.include?(s) || info.enum_scopes.include?(s)
      next if info.cols.empty?
      die("#{res.file}: scopes :#{s} -- #{res.model} has no zero-argument scope or enum value named #{s}")
    end
    if res.fts && !res.search.all? { |n| info.searchable.include?(n) }
      res.fts = false # searching columns outside the FTS index: plain LIKE
    end
    res
  end

  def self.admin_kw(kw, k)
    v = kw[k]
    v.nil? ? "" : v[0].to_s
  end

  def self.admin_names(pos)
    out = gen_strings
    pos.each { |p| p.split("\x1f").each { |x| out << x unless x.empty? } }
    out
  end

  def self.admin_field_or_computed(res, name, line)
    f = res.field(name)
    return f unless f.nil?
    # belongs_to by its column name (author_id -> author)
    res.fields.each { |x| return x if x.column == name && x.type == "belongs_to" }
    if res.methods.include?(name)
      c = AdminField.new(name, "computed", "readonly", name)
      c.readonly = true
      res.fields << c
      res.computed << name
      return c
    end
    where = line > 0 ? "#{res.file}:#{line}" : res.file
    die("#{where}: #{res.model} has no field :#{name} (columns, belongs_to associations, attachments; or define `def #{name}(record)` in #{res.cls})")
  end

  # ---- code generation --------------------------------------------------------------------

  def self.admin_list_lit(list)
    return "Rusp::Admin.strs" if list.empty?
    "[" + list.map(&:dump).join(", ") + "]"
  end

  def self.compile_admin(lib, root)
    models = admin_models
    resources = admin_read_resources
    seen = gen_strings
    resources.each do |r|
      admin_resolve(r, models, resources)
      die("#{r.file}: a second resource for #{r.model} (one resource per model)") if seen.include?(r.model)
      seen << r.model
    end
    by_model = gen_typed_table
    resources.each { |r| by_model[r.model] = [r.slug] }
    # belongs_to targets: only models that have a resource
    resources.each do |r|
      r.fields.each do |f|
        next unless f.type == "belongs_to"
        t = by_model[f.target_cls]
        if t.nil?
          f.type = "integer"
          f.widget = f.widget == "belongs_to" ? "number" : f.widget
          f.name = f.column unless r.field(f.column)
        else
          f.target = t[0].to_s
        end
      end
      r.children = r.children.select { |ch| resources.any? { |x| x.slug == ch[2].to_s } }
    end
    code = +"# Generated by `rusp build` from app/admin. Do not edit.\n"
    # per model: fields by name
    resources.each do |r|
      info = r.info
      code << "class #{r.model}\n"
      code << "  def rusp_admin_text(__name)\n    case __name\n"
      code << "    when \"id\" then self.id.to_s\n"
      info.cols.each do |c|
        n = c.split(":")[0].to_s
        next if n == "id"
        code << "    when #{n.dump} then self.#{n}.to_s\n"
      end
      code << "    else \"\"\n    end\n  end\n\n"
      writable = [AdminField.new("id", "integer", "readonly", "id")]
      writable.clear
      files = [AdminField.new("id", "integer", "readonly", "id")]
      files.clear
      r.form.each do |n|
        f = r.field(n)
        next if f.nil? || f.readonly || f.type == "computed" || f.widget == "readonly"
        if f.type == "attachment" || f.type == "attachments"
          files << f
        else
          writable << f
        end
      end
      code << "  def rusp_admin_assign(__name, __value)\n    case __name\n"
      writable.each { |f| code << "    when #{f.column.dump} then self.#{f.column} = __value\n" }
      code << "    when \"lock_version\" then self.lock_version = __value\n" if r.lock_version
      code << "    else return false\n    end\n    true\n  end\n\n"
      unless files.empty?
        code << "  def rusp_admin_attach(__name, __file)\n    case __name\n"
        files.each { |f| code << "    when #{f.name.dump} then self.#{f.name}.attach(__file)\n" }
        code << "    else return false\n    end\n    true\n  end\n\n"
      end
      unless info.ones.empty? && info.manys.empty?
        code << "  def rusp_admin_files(__name)\n    __out = Rusp::Admin.rows\n    case __name\n"
        info.ones.each do |n|
          code << "    when #{n.dump}\n      __a = self.#{n}\n      __out << [__a.filename.to_s, __a.url, __a.content_type.to_s, __a.byte_size.to_s] if __a.attached?\n"
        end
        info.manys.each do |n|
          code << "    when #{n.dump}\n      self.#{n}.each { |__b| __out << [__b.filename.to_s, __b.url, __b.content_type.to_s, __b.byte_size.to_s] }\n"
        end
        code << "    end\n    __out\n  end\n\n"
      end
      unless r.children.empty?
        code << "  def rusp_admin_children(__name)\n    case __name\n"
        r.children.each { |ch| code << "    when #{ch[0].to_s.dump} then self.#{ch[0]}\n" }
        code << "    end\n  end\n\n"
      end
      unless info.policy.empty?
        code << "  RUSP_ADMIN_QUERIES = #{admin_list_lit((%w[index? show? create? new? update? edit? destroy?] + info.policy_queries).uniq)}\n\n"
        code << "  def rusp_admin_policy(__user, __query)\n    #{info.policy}.new(__user, self).rusp_query(RUSP_ADMIN_QUERIES.include?(__query) ? __query : \"update?\") ? true : false\n  end\n"
      end
      code << "end\n\n"
    end
    # per resource: data and dispatch
    resources.each do |r|
      code << "class #{r.cls} < Rusp::Admin::Resource\nend\n\n" if r.file.start_with?("app/avo/") # (an Avo resource: admin_read_avo)
      code << "class #{r.cls}\n"
      code << "  def rusp_relation\n    #{r.model}.all\n  end\n\n"
      code << "  def rusp_find(id)\n    #{r.model}.find_by(id: id)\n  end\n\n"
      code << "  def rusp_new_record\n    #{r.model}.new\n  end\n\n"
      unless r.scopes.empty?
        code << "  def rusp_scope(__rel, __name)\n    case __name\n"
        r.scopes.each { |s| code << "    when #{s.dump} then __rel.#{s}\n" }
        code << "    else __rel\n    end\n  end\n\n"
      end
      members = r.actions.reject { |a| a[3].to_s == "bulk" }
      bulks = r.actions.select { |a| a[3].to_s == "bulk" }
      unless members.empty?
        code << "  def rusp_member_action(__name, __rec)\n    case __name\n"
        members.each { |a| code << "    when #{a[0].to_s.dump} then self.#{a[0]}(__rec)\n" }
        code << "    end\n  end\n\n"
      end
      unless bulks.empty?
        code << "  def rusp_bulk_action(__name, __recs)\n    case __name\n"
        bulks.each { |a| code << "    when #{a[0].to_s.dump} then self.#{a[0]}(__recs)\n" }
        code << "    end\n  end\n\n"
      end
      unless r.computed.empty?
        code << "  def rusp_computed(__name, __rec)\n    case __name\n"
        r.computed.each { |n| code << "    when #{n.dump} then self.#{n}(__rec).to_s\n" }
        code << "    else \"\"\n    end\n  end\n"
      end
      code << "end\n\n"
    end
    code << "module Rusp\n  module Admin\n    def self.rusp_register_resources\n"
    resources.each do |r|
      code << "      r = #{r.cls}.new\n"
      code << "      r.setup(#{r.slug.dump}, #{r.model.dump}, #{r.info.table.dump}, #{r.label.dump}, #{r.singular.dump}, #{r.param_key.dump})\n"
      code << "      r.title_field = #{r.title_field.dump}\n"
      code << "      r.per_page = #{r.per_page}\n" if r.per_page > 0
      code << "      r.sort_field = #{r.sort_field.dump}\n      r.sort_dir = #{r.sort_dir.dump}\n"
      code << "      r.menu_group = #{r.menu_group.dump}\n" unless r.menu_group.empty?
      code << "      r.fts = true\n" if r.fts
      code << "      r.lock_version = true\n" if r.lock_version
      code << "      r.recent_field = #{r.recent_field.dump}\n"
      r.fields.each do |f|
        code << "      f = r.add_field(#{f.name.dump}, #{f.label.dump}, #{f.type.dump}, #{f.widget.dump}, #{f.column.dump})\n"
        code << "      f.read_only = true\n" if f.readonly
        code << "      f.required = true\n" if f.required
        code << "      f.help = #{f.help.dump}\n" unless f.help.empty?
        code << "      f.placeholder = #{f.placeholder.dump}\n" unless f.placeholder.empty?
        code << "      f.rows = #{f.rows}\n" if f.rows > 0
        code << "      f.target = #{f.target.dump}\n" unless f.target.empty?
        code << "      f.choices = #{admin_list_lit(f.choices)}\n" unless f.choices.empty?
        code << "      f.enum_values = #{admin_list_lit(f.values)}\n" unless f.values.empty?
      end
      code << "      r.columns = #{admin_list_lit(r.columns)}\n"
      code << "      r.form_fields = #{admin_list_lit(r.form)}\n"
      code << "      r.show_fields = #{admin_list_lit(r.show)}\n"
      code << "      r.search_fields = #{admin_list_lit(r.search)}\n"
      code << "      r.filter_fields = #{admin_list_lit(r.filters)}\n"
      code << "      r.scope_names = #{admin_list_lit(r.scopes)}\n"
      code << "      r.export_fields = #{admin_list_lit(r.export)}\n"
      code << "      r.allowed = #{admin_list_lit(r.allowed)}\n"
      r.actions.each { |a| code << "      r.add_action(#{a[0].to_s.dump}, #{a[1].to_s.dump}, #{a[2].to_s.dump}, #{a[3].to_s == "bulk"})\n" }
      r.children.each { |ch| code << "      r.add_child(#{ch[0].to_s.dump}, #{ch[1].to_s.dump}, #{ch[2].to_s.dump}, #{ch[3].to_s.dump})\n" }
      code << "      Rusp::Admin.register(r)\n"
    end
    code << "      nil\n    end\n  end\nend\n\n"
    code << "Rusp::Admin.rusp_register_resources\n\n"
    if admin_routes_from_mount? # custom actions are permissions too ("products.publish")
      resources.each do |r|
        r.actions.each { |a| code << "Rusp::Authorization.permission #{(r.slug + "." + a[0].to_s).dump}, #{("Can " + a[1].to_s.downcase + " " + r.label.downcase).dump}\n" }
      end
    end
    # the controller
    ctrl_src = Dir.glob("app/controllers/**/*.rb").map { |f| File.read(f) }.join("\n")
    has_user = ctrl_src.include?("def current_user") || ctrl_src.include?("include Authentication") || current_user_provided?
    users = admin_find_model(models, "User")
    label_expr = "u.id.to_s"
    if users
      if users.column?("email") then label_expr = "u.email.to_s"
      elsif users.column?("name") then label_expr = "u.name.to_s"
      end
    end
    if admin_app_controller? # app/controllers/admin/application_controller.rb decides who may use it
      code << "class RuspAdminController < Admin::ApplicationController\n"
      code << "  def rusp_admin_session_check?\n    true\n  end\n\n" if has_user
    else
      parent = File.exist?("app/controllers/application_controller.rb") ? "ApplicationController" : "Rusp::Controller"
      code << "class RuspAdminController < #{parent}\n"
      code << "  include Rusp::Admin::Views\n  include Rusp::Admin::Actions\n  protect_from_forgery\n"
      code << "  before_action :rusp_admin_guard\n\n"
      # (a sign_in_with hook that starts the app's session: a login that started none is refused)
      hooks_src = File.exist?(admin_config_file) ? File.read(admin_config_file) : ""
      code << "  def rusp_admin_session_check?\n    true\n  end\n\n" if has_user && hooks_src.include?("start_new_session_for")
    end
    if has_user
      code << "  def rusp_admin_user\n    current_user\n  end\n\n"
      code << "  def rusp_admin_user_id\n    u = rusp_admin_user\n    u.nil? ? @rusp_admin_basic.to_s : u.id.to_s\n  end\n\n"
      code << "  def rusp_admin_user_label\n    u = rusp_admin_user\n    u.nil? ? @rusp_admin_basic.to_s : #{label_expr}\n  end\n\n"
    else
      code << "  def rusp_admin_user\n    nil\n  end\n\n"
      code << "  def rusp_admin_user_id\n    @rusp_admin_basic.to_s\n  end\n\n"
      code << "  def rusp_admin_user_label\n    @rusp_admin_basic.to_s\n  end\n\n"
    end
    [%w[home home], %w[search search], %w[audit audit], %w[audit_entry audit_show], %w[index index], %w[export export],
     %w[lookup lookup], %w[new new], %w[create create], %w[bulk bulk], %w[show show], %w[edit edit], %w[update update],
     %w[confirm_destroy confirm_destroy], %w[destroy destroy], %w[run_action member_action], %w[toggle toggle]].each do |pair|
      code << "  def #{pair[0]}\n    admin_#{pair[1]}\n  end\n\n"
    end
    mounted = admin_routes_from_mount?
    if mounted
      code << "  rate_limit to: 10, within: 180, only: [:login_create]\n\n" if has_user
      code << admin_mount_code(true, has_user) # login, logout, groups, permissions (cli/modules.rb)
    end
    code << "end\n\n"
    # the app's Admin::ApplicationController has the login form's sign-in
    code << "Rusp::Admin.controller_login!\n" if admin_app_controller? && File.read(ADMIN_APP_CONTROLLER).match?(/^\s*def\s+sign_in_admin\b/)
    routes = File.exist?("config/routes.rb") ? File.read("config/routes.rb") : ""
    if routes.include?("\"/sign_in\"")
      code << "Rusp::Admin.sign_in_path \"/sign_in\" if Rusp::Admin.config.sign_in.empty?\n"
    end
    if routes.match?(/delete\s+"\/sign_out"/)
      code << "Rusp::Admin.sign_out_path \"/sign_out\" if Rusp::Admin.config.sign_out.empty?\n"
    end
    unless mounted # (mounted: Rusp::Admin.rusp_mount draws them where config/routes.rb says)
      code << "\nRusp.routes do\n  cable Rusp::Admin.path + \"/cable\"\n" # the panel's live view (Rusp::ToolLive)
      [["get", "", "home"], ["get", "/search", "search"], ["get", "/audit", "audit"], ["get", "/audit/:id", "audit_entry"],
       ["get", "/:resource", "index"], ["post", "/:resource", "create"], ["get", "/:resource/new", "new"],
       ["get", "/:resource/export", "export"], ["get", "/:resource/lookup", "lookup"], ["post", "/:resource/bulk", "bulk"],
       ["get", "/:resource/:id", "show"], ["get", "/:resource/:id/edit", "edit"], ["get", "/:resource/:id/delete", "confirm_destroy"],
       ["patch", "/:resource/:id", "update"], ["put", "/:resource/:id", "update"], ["delete", "/:resource/:id", "destroy"],
       ["post", "/:resource/:id/actions/:name", "run_action"], ["patch", "/:resource/:id/toggle/:field", "toggle"]].each do |rt|
        code << "  #{rt[0]} Rusp::Admin.path + #{rt[1].to_s.dump}, to: \"rusp_admin##{rt[2]}\"\n"
      end
      code << "end\n"
    end
    File.write("#{gen_dir}/admin.rb", code)
    resources.size
  end

  # The admin's access, as a controller of the app (rusp new writes it):
  # `class Admin::ApplicationController < Rusp::Admin::Controller`.
  ADMIN_APP_CONTROLLER = "app/controllers/admin/application_controller.rb"

  # The panel's settings (brand, widgets, HTTP Basic): config/initializers/admin.rb,
  # loaded with the admin (after app/admin) and left out of a build without it;
  # the older config/admin.rb is still read, with a warning.
  ADMIN_CONFIG = "config/initializers/admin.rb"
  ($rusp_cli_claimed_initializers ||= [""].first(0)) << ADMIN_CONFIG

  #: () -> String
  def self.admin_config_file
    return ADMIN_CONFIG if File.exist?(ADMIN_CONFIG) || !File.exist?("config/admin.rb")
    deprecated_path("config/admin.rb", ADMIN_CONFIG)
  end

  def self.admin_app_controller?
    File.exist?(ADMIN_APP_CONTROLLER) && admin_used?
  end

  # The app's files that belong to the admin (app/admin, config/initializers/admin.rb or config/admin.rb,
  # its controller): left out of every part of a build that does not
  # compile the admin in, so deleting the mount line (and the gem) builds
  # the program of an app that never had them.
  #: (String) -> bool
  def self.admin_file?(f)
    f.start_with?("app/admin/") || f == "config/admin.rb" || f == ADMIN_CONFIG || f == ADMIN_APP_CONTROLLER
  end

  # files without the admin's when the admin is not compiled in.
  #: (Array[String]) -> Array[String]
  def self.without_admin_files(files)
    return files if admin_used? || files.none? { |f| admin_file?(f) }
    files.reject { |f| admin_file?(f) }
  end

  # The app's controllers in load order. With the admin's controller,
  # tmp/rusp/admin_controller.rb (Rusp::Admin::Controller, a subclass of the
  # app's ApplicationController) comes after ApplicationController and
  # before it; without the admin in this build, it is left out.
  #: (Array[String], bool) -> Array[String]
  def self.admin_controller_order(files, uses_db)
    return files.reject { |f| f == ADMIN_APP_CONTROLLER } unless uses_db && admin_app_controller?
    app = "app/controllers/application_controller.rb"
    parent = files.include?(app) ? "ApplicationController" : "Rusp::Controller"
    mkdir_p(gen_dir)
    File.write("#{gen_dir}/admin_controller.rb", "# Generated by `rusp build`: the admin panel's base controller (gem rusp_admin, controller.rb). Do not edit.\n" \
                                            "class Rusp::Admin::Controller < #{parent}\n  include Rusp::Admin::Views\n  include Rusp::Admin::Actions\n" \
                                            "  protect_from_forgery\n  before_action :rusp_admin_mark\nend\n")
    rest = files.reject { |f| f == ADMIN_APP_CONTROLLER || f == app }
    (files.include?(app) ? [app] : []) + ["#{gen_dir}/admin_controller.rb", ADMIN_APP_CONTROLLER] + rest
  end

  # Manifest lines: the library before config/app.rb ...
  # (the db: tasks: only the audit table's migration)
  def self.admin_requires(m, lib, db = false)
    return unless admin_used?
    m << tool_gem_require("rusp_admin", db ? "audit_migration" : "admin")
  end

  # ... and, after the models and controllers, app/admin, config/initializers/admin.rb
  # and the generated tmp/rusp/admin.rb.
  def self.admin_app(m, lib, root)
    File.delete("#{gen_dir}/admin.rb") if !admin_used? && File.exist?("#{gen_dir}/admin.rb") # (no trace of a removed admin)
    return unless admin_used?
    ruby_files("app/admin").each { |f| m << "require_relative #{app_abs(root, f).dump}\n" }
    m << "require_relative #{File.join(root, admin_config_file.delete_suffix(".rb")).dump}\n" if File.exist?(admin_config_file)
    compile_admin(lib, root)
    m << "require_relative #{File.join(root, "#{gen_dir}/admin").dump}\n"
  end

  # ---- rusp generate admin / rusp destroy admin ------------------------------------------

  def self.admin_sym_list(list)
    list.map { |n| ":" + n }.join(", ")
  end

  def self.gen_admin(name)
    need_app!
    models = admin_models
    die("no models in app/models (rusp generate model Post title:string first)") if models.empty?
    picked = models
    if !name.empty?
      cls = camelize(name)
      m = admin_find_model(models, cls)
      die("no model #{cls} in app/models") if m.nil?
      picked = [m]
    else
      picked = models.reject { |m| m.cls == "Session" } # sign-in tokens are not for browsing
    end
    picked.each do |info|
      file = "app/admin/#{underscore(info.cls.split("::").last.to_s)}_admin.rb"
      # (every model: one that has its resource already keeps it -- rusp new
      # writes app/admin/user_admin.rb -- rather than stopping as a conflict;
      # `rusp generate admin User` asks for that file, so it is one)
      if name.empty? && File.exist?(file) && !$rusp_gen_force
        status("skip", "#{file} (exists)")
        next
      end
      res = AdminResource.new(info.cls + "Admin", file)
      admin_resolve(res, models, [res])
      targets = models.map { |x| x.cls }
      body = +"# The admin resource for #{info.cls} (#{admin_label(info.table)} at /admin/#{info.table}).\n"
      body << "# `rusp build` reads these declarations; see docs/admin.md in Rusp.\n"
      body << "class #{info.cls}Admin < Rusp::Admin::Resource\n"
      body << "  title_field :#{res.title_field}\n"
      body << "  columns #{admin_sym_list(res.columns)}\n"
      body << "  search #{admin_sym_list(res.search)}\n" unless res.search.empty?
      body << "  filters #{admin_sym_list(res.filters)}\n" unless res.filters.empty?
      body << "  scopes #{admin_sym_list(res.scopes)}\n" unless res.scopes.empty?
      body << "  form #{admin_sym_list(res.form)}\n"
      body << "  sort :#{res.sort_field}, :#{res.sort_dir}\n"
      body << "  per_page 25\n"
      res.fields.each do |f|
        next unless res.form.include?(f.name)
        if f.type == "belongs_to" && targets.include?(f.target_cls)
          body << "  # #{f.name}: a select of #{f.target_cls} records (searchable)\n"
        end
      end
      body << "\n  # show :id, :title, ...                     (default: every field)\n"
      body << "  # readonly :slug\n"
      body << "  # field :summary, as: :textarea, help: \"Shown on the public page\"\n"
      body << "  # field :kind, choices: %w[physical digital]\n"
      body << "  # action :publish, label: \"Publish\", confirm: \"Publish it?\"\n"
      body << "  # bulk_action :archive, label: \"Archive\"\n"
      body << "  #\n  # def publish(record)          # a member action: answer a notice, or false\n"
      body << "  #   record.update(published: true) && \"Published.\"\n  # end\n"
      body << "end\n"
      write(file, body)
    end
    unless File.exist?(admin_config_file)
      example = picked.empty? ? models[0] : picked[0]
      users = admin_find_model(models, "User")
      auth = File.exist?("app/controllers/concerns/authentication.rb") || current_user_provided?
      access = ""
      if auth && users && !File.exist?(ADMIN_APP_CONTROLLER)
        # who may use it: a controller of the app (its sign-in over the app's authentication)
        model_src = Dir.glob("app/models/user.rb").map { |f| File.read(f) }.join
        two_factor = model_src.include?("def two_factor_enabled?") || model_src.match?(/^  auth\b/) # (a gem model macro defines it)
        sign_in = session_methods_provided? && users.column?("email") ? admin_sign_in_code(two_factor) : nil
        rule = if users.column?("admin") || users.column?("is_admin")
                 col = users.column?("admin") ? "admin" : "is_admin"
                 "  # Who may use the panel: users whose #{col} column is true.\n  def authorize_admin(user)\n    user.#{col}?\n  end\n"
               elsif users.column?("email")
                 "  # Admins by email address (RUSP_ADMIN_EMAILS=ann@example.com,bob@example.com).\n  def authorize_admin(user)\n" \
                   "    ENV[\"RUSP_ADMIN_EMAILS\"].to_s.split(\",\").map(&:strip).include?(user.email.to_s)\n  end\n"
               else
                 "  # Who may use the panel (no admin column yet: nobody).\n  def authorize_admin(user)\n    false\n  end\n"
               end
        write(ADMIN_APP_CONTROLLER, admin_controller_source(sign_in, rule, "/sign_in"))
        access = "# Who may use it, and its login: app/controllers/admin/application_controller.rb.\n"
      elsif !auth || users.nil?
        access = "# HTTP Basic until the app has users (rusp generate authentication).\n" \
                 "# Without RUSP_ADMIN_PASSWORD the panel stays locked.\n" \
                 "Rusp::Admin.http_basic ENV[\"RUSP_ADMIN_USER\"] || \"admin\", ENV[\"RUSP_ADMIN_PASSWORD\"].to_s\n"
      end
      write(ADMIN_CONFIG, "# The admin panel's settings (docs/admin.md in Rusp).\n#{access}" \
                               "Rusp::Admin.brand #{(camelize(app_name.tr("-", "_")) + " admin").dump}\n\n" \
                               "# Dashboard widgets:\n# Rusp::Admin.metric(\"#{admin_label(example.table)} today\") { #{example.cls}.where(\"created_at >= ?\", Time.now.utc.strftime(\"%Y-%m-%d\")).count }\n" \
                               "# Rusp::Admin.list(\"Newest\") { #{example.cls}.order(id: :desc).limit(5).map { |r| [r.id.to_s, \"/admin/#{example.table}/\#{r.id}\"] } }\n")
    end
    say "\nAdmin resources are in app/admin. `rusp build`, then open /admin." unless picked.empty? || $rusp_auth_quiet
  end

  def self.destroy_admin(name)
    file = "app/admin/#{underscore(name)}_admin.rb"
    die("no #{file}") unless File.exist?(file)
    remove(file)
  end

  # `rusp doctor`: the admin's state.
  def self.doctor_admin
    return unless admin_used?
    files = Dir.glob("app/admin/**/*.rb")
    names = files.map { |f| File.basename(f, ".rb") }
    check(true, "admin", "#{files.size} resource file(s): #{names.join(", ")[0, 120]}")
    conf = File.exist?(admin_config_file) ? File.read(admin_config_file) : ""
    conf += File.exist?(app_config_file) ? File.read(app_config_file) : ""
    active = conf.lines.reject { |l| l.strip.start_with?("#") }.join
    if File.exist?(ADMIN_APP_CONTROLLER)
      check(true, "admin access", ADMIN_APP_CONTROLLER)
    elsif active.match?(/Rusp::Admin\.(authorize|http_basic|authenticate_with)\b/)
      check(true, "admin access", "Rusp::Admin.authorize/http_basic configured")
    else
      warn_line("admin access", "no #{ADMIN_APP_CONTROLLER} (and no Rusp::Admin.http_basic in #{ADMIN_CONFIG}): the panel refuses everyone")
    end
    models = admin_models.map { |x| x.cls }
    files.each do |f|
      src = File.read(f)
      cm = src.match(/class\s+([A-Z]\w*)Admin\s*<\s*Rusp::Admin::Resource/)
      next if cm.nil?
      mm = src.match(/^\s*model\s+([A-Z][\w:]*)/)
      mdl = mm ? mm[1].to_s : cm[1].to_s
      warn_line("admin #{File.basename(f)}", "no model #{mdl} in app/models") unless models.include?(mdl)
    end
  end
end

# ---- code tmp/rusp/modules.rb and tmp/rusp/admin.rb take from the admin (cli/modules.rb) ----
module RuspCLI
  ($rusp_cli_tools ||= [[""]].first(0)).unshift(["Rusp::Admin", "admin", "rusp_admin", ->(_mode, _dev, uses_db) { uses_db }, "", ""])

  # bin/<app> admin:create EMAIL [--password PW] (rusp admin:create): makes
  # (or promotes) a superuser. The password: --password, else
  # RUSP_ADMIN_CREATE_PASSWORD.
  ADMIN_CREATE_CODE = <<~'RUBY'
    module Rusp
      module Admin
        def self.dispatch_command(argv)
          return unless argv[0].to_s == "admin:create"
          email = ""
          password = ENV["RUSP_ADMIN_CREATE_PASSWORD"].to_s
          i = 1
          while i < argv.size
            a = argv[i].to_s
            if a == "--password" || a == "-p"
              password = argv[i + 1].to_s
              i += 1
            elsif a.start_with?("--password=")
              password = a[11, a.length - 11].to_s
            elsif !a.start_with?("-")
              email = a.strip.downcase
            end
            i += 1
          end
          if email.empty? || !email.include?("@")
            $stderr.puts "usage: admin:create EMAIL [--password PW] (or RUSP_ADMIN_CREATE_PASSWORD)"
            exit(1)
          end
          Rusp.migrate!
          user = User.find_by(email: email)
          created = user.nil?
          user = User.new(email: email) if user.nil?
          if created && password.empty?
            $stderr.puts "admin:create: a new user needs a password (--password PW, or RUSP_ADMIN_CREATE_PASSWORD)"
            exit(1)
          end
          user.password = password unless password.empty?
          user.admin = true
          if user.save
            puts(created ? "Created admin #{email}." : "#{email} is now an admin.")
            exit(0)
          end
          $stderr.puts "admin:create: #{user.errors.full_messages.join(", ")}"
          exit(1)
        end
      end
    end
  RUBY

  # The admin controller's extra actions and permission check when the
end
