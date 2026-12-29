# Rusp::Admin -- a built-in admin panel: resource tables with search, filters, scopes, sorting,
# pagination, bulk actions and CSV export; show pages with associated
# records; forms built on Rusp::FormBuilder with validation errors,
# belongs_to selects and file uploads; a dashboard, a global search and an
# audit log. See docs/admin.md.
#
#   # app/admin/book_admin.rb
#   class BookAdmin < Rusp::Admin::Resource
#     columns :id, :title, :author, :status, :created_at
#     search :title, :summary
#     filters :status, :author
#     form :title, :summary, :author, :status, :cover
#     action :publish, label: "Publish"
#
#     def publish(book)
#       book.published!
#       "Published."
#     end
#   end
#
#   # config/admin.rb
#   Rusp::Admin.authorize { |request, user| !user.nil? && user.admin? }
#
# No reflection at run time. The class-body calls above are no-ops when
# the program runs: `rusp build` reads them (and the schema and models)
# and writes build/admin.rb, which holds the resources as data, a `case`
# per model for reading and writing fields by name, the scope / action
# dispatch per resource, the admin controller and its routes.
module Rusp
  class CreateRuspAdminAudit < Migration
    def change
      create_table :rusp_admin_audit do |t|
        t.string :user_id
        t.string :user_label
        t.string :action, null: false
        t.string :resource, null: false
        t.string :record_id
        t.string :record_label
        t.text :changes
        t.string :ip
        t.datetime :created_at
      end
      add_index :rusp_admin_audit, [:resource, :record_id]
      add_index :rusp_admin_audit, :created_at
    end
  end
  MIGRATIONS << CreateRuspAdminAudit.new(130, "create rusp_admin_audit")

  # Hooks `rusp build` overrides per model (build/admin.rb). The defaults
  # answer for models that have no admin resource.
  class Record
    # The value of a column (or enum label) as text.
    def rusp_admin_text(name)
      ""
    end

    # Assigns a form value to a column the resource lets the form write.
    # Answers false for any other name (mass assignment is closed).
    def rusp_admin_assign(name, value)
      false
    end

    # Attaches an upload to a has_one_attached / has_many_attached field.
    def rusp_admin_attach(name, file)
      false
    end

    # [[filename, url, content_type, byte_size], ...] of an attachment field.
    def rusp_admin_files(name)
      Admin.rows
    end

    # A has_many association as a relation (nil when unknown).
    def rusp_admin_children(name)
      nil
    end

    # The model's policy (app/policies), when it has one.
    def rusp_admin_policy(user, query)
      true
    end

    # A committed write: its after_commit callbacks, then the open admin
    # pages hear of it (Admin.record_changed). Redefined here, so an app
    # without the admin compiles the record layer unchanged.
    def run_commit_callbacks(kind)
      run_callbacks("after_commit", kind)
      Admin.record_changed(kind)
    end
  end

  module Admin
    # A record was created, updated or destroyed: every open admin page
    # renders again (Rusp::ToolLive), in every worker. Nothing is sent when
    # no admin page is open, nor for what a page's own render wrote
    # ($rusp_tool_quiet_writes: a session touched while it loads), nor in
    # a program without the live tools (the db: tasks load the admin for its
    # tables only).
    def self.record_changed(kind)
      return nil if $rusp_tool_live_loaded != true || $rusp_tool_quiet_writes || !ToolLive.heard?("admin")
      ToolLive.changed("admin", kind)
    end
    RESERVED_SLUGS = %w[audit search assets groups login logout]
    BUILTIN_ACTIONS = %w[index show new edit destroy export]

    class Config
      attr_accessor :path, :brand, :audit, :basic_user, :basic_password, :sign_in, :sign_out, :per_page, :max_export

      def initialize
        @path = "/admin"
        @brand = "Admin"
        @audit = true
        @basic_user = ""
        @basic_password = ""
        @sign_in = ""
        @sign_out = ""
        @per_page = 25
        @max_export = 100_000
      end

      def basic?
        !@basic_password.empty?
      end
    end

    CONFIG = Config.new
    AUTH = []
    METRIC_LABELS = [""]
    METRIC_LABELS.clear
    METRICS = []
    LIST_LABELS = [""]
    LIST_LABELS.clear
    LISTS = []
    RESOURCES = []

    # ---- configuration (config/admin.rb) -------------------------------------------

    def self.config
      CONFIG
    end

    # Rusp::Admin.mount "/backoffice"   (default /admin)
    def self.mount(path)
      p = path.to_s
      p = "/" + p unless p.start_with?("/")
      p = p[0, p.length - 1].to_s while p.length > 1 && p.end_with?("/")
      CONFIG.path = p
    end

    def self.path
      CONFIG.path
    end

    def self.brand(name)
      CONFIG.brand = name.to_s
    end

    # Rusp::Admin.authorize { |request, user| !user.nil? && user.admin? }
    # `user` is the controller's current_user (the authentication
    # generator's, or the app's own). Without a rule (and without
    # http_basic) the panel refuses everyone.
    def self.authorize(&block)
      AUTH << block
    end

    # Rusp::Admin.http_basic "admin", ENV["ADMIN_PASSWORD"]
    # HTTP Basic credentials for the panel (with authorize too, both must pass).
    def self.http_basic(user, password)
      CONFIG.basic_user = user.to_s
      CONFIG.basic_password = password.to_s
    end

    # Where signed-out visitors are sent (the authentication generator's
    # /sign_in is found by `rusp build`).
    def self.sign_in_path(path)
      CONFIG.sign_in = path.to_s
    end

    def self.sign_out_path(path)
      CONFIG.sign_out = path.to_s
    end

    def self.audit(on)
      CONFIG.audit = on ? true : false
    end

    def self.per_page(n)
      CONFIG.per_page = n.to_i
    end

    # Dashboard widgets:
    #   Rusp::Admin.metric("Revenue") { Order.sum(:total) }
    #   Rusp::Admin.list("Newest users") { User.order(id: :desc).limit(5).map { |u| [u.email, "/admin/users/#{u.id}"] } }
    def self.metric(label, &block)
      METRIC_LABELS << label.to_s
      METRICS << block
    end

    def self.list(label, &block)
      LIST_LABELS << label.to_s
      LISTS << block
    end

    # ---- registry (build/admin.rb registers every resource) --------------------------

    def self.register(res)
      RESOURCES << res
      res
    end

    def self.resources
      RESOURCES
    end

    def self.find_resource(slug)
      RESOURCES.each { |r| return r if r.slug == slug }
      nil
    end

    # ---- small typed helpers ---------------------------------------------------------

    def self.strs
      a = [""]
      a.clear
      a
    end

    def self.rows
      a = [[""]]
      a.clear
      a
    end

    def self.table
      t = { "" => "" }
      t.delete("")
      t
    end

    def self.ints
      a = [0]
      a.clear
      a
    end

    def self.h(v)
      Rusp.escape_html(v.to_s)
    end

    def self.url(*parts)
      s = CONFIG.path.dup
      parts.each do |p|
        x = p.to_s
        s << "/" << Params.escape(x) unless x.empty?
      end
      s
    end

    def self.basic_ok?(user, password)
      c = CONFIG
      u = Rusp.secure_compare(Digest::SHA256.hexdigest(user), Digest::SHA256.hexdigest(c.basic_user))
      pw = Rusp.secure_compare(Digest::SHA256.hexdigest(password), Digest::SHA256.hexdigest(c.basic_password))
      u && pw
    end

    # The policy query for an admin action (index?, show?, create?, ...).
    def self.policy_query(action)
      case action
      when "index", "export" then "index?"
      when "show" then "show?"
      when "new", "create" then "create?"
      when "edit", "update", "toggle" then "update?"
      when "destroy" then "destroy?"
      else action + "?"
      end
    end

    # The built-in action an admin action counts as (for `actions :index, ...`).
    def self.builtin_for(action)
      case action
      when "create" then "new"
      when "update", "toggle" then "edit"
      else action
      end
    end

    SENSITIVE = /password|digest|token|secret|otp|api_key|nonce/

    def self.sensitive?(name)
      name.match?(SENSITIVE)
    end

    # A JSON string literal.
    def self.json_str(s)
      out = +"\""
      s.each_char do |ch|
        case ch
        when "\"" then out << "\\\""
        when "\\" then out << "\\\\"
        when "\n" then out << "\\n"
        when "\r" then out << "\\r"
        when "\t" then out << "\\t"
        else
          if ch.ord < 32
            out << format("\\u%04x", ch.ord)
          else
            out << ch
          end
        end
      end
      out << "\""
      out
    end

    def self.json_value(v)
      return "null" if v.nil?
      json_str(v.to_s)
    end

    # rec.changes ({"title" => [old, new]}) -> JSON text, secrets filtered.
    def self.changes_json(changes)
      parts = strs
      changes.each do |k, pair|
        key = k.to_s
        next if key == "updated_at" || key == "lock_version"
        if sensitive?(key)
          parts << json_str(key) + ":[\"[FILTERED]\",\"[FILTERED]\"]"
        else
          parts << json_str(key) + ":[" + json_value(pair[0]) + "," + json_value(pair[1]) + "]"
        end
      end
      "{" + parts.join(",") + "}"
    end

    # A changes table from extra pairs ([[field, old, new], ...]).
    def self.pairs_json(pairs)
      parts = strs
      pairs.each do |p|
        key = p[0].to_s
        if sensitive?(key)
          parts << json_str(key) + ":[\"[FILTERED]\",\"[FILTERED]\"]"
        else
          parts << json_str(key) + ":[" + json_str(p[1].to_s) + "," + json_str(p[2].to_s) + "]"
        end
      end
      "{" + parts.join(",") + "}"
    end

    def self.merge_json(a, b)
      return b if a == "{}"
      return a if b == "{}"
      a[0, a.length - 1].to_s + "," + b[1..].to_s
    end

    # [[field, before, after], ...] of a stored changes document.
    def self.parse_changes(text)
      out = rows
      return out if text.to_s.empty?
      data = begin
        JSON.parse(text.to_s)
      rescue JSON::ParserError
        nil
      end
      return out unless data.is_a?(Hash)
      data.each do |k, v|
        if v.is_a?(Array)
          a = v[0]
          b = v[1]
          out << [k.to_s, a.nil? ? "" : a.to_s, b.nil? ? "" : b.to_s, a.nil? ? "1" : "", b.nil? ? "1" : ""]
        end
      end
      out
    end

    # ---- audit log (table rusp_admin_audit) ----------------------------------------

    def self.audit!(user_id, user_label, action, resource, record_id, record_label, changes, ip)
      return unless CONFIG.audit
      DB.execute("INSERT INTO rusp_admin_audit (user_id, user_label, action, resource, record_id, record_label, changes, ip, created_at) " \
                 "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                 [user_id, user_label, action, resource, record_id, record_label[0, 200].to_s, changes, ip, Record.now(false)])
    rescue => e
      Rusp.log_error(e, "admin audit")
    end

    # Audit rows, newest first: [{ "id", "user_label", ... }]
    def self.audit_rows(resource, record_id, action, user, page, per)
      sql = +"SELECT id, user_id, user_label, action, resource, record_id, record_label, changes, ip, created_at FROM rusp_admin_audit"
      conds = strs
      binds = strs
      unless resource.empty?
        conds << "resource = ?"
        binds << resource
      end
      unless record_id.empty?
        conds << "record_id = ?"
        binds << record_id
      end
      unless action.empty?
        conds << "action = ?"
        binds << action
      end
      unless user.empty?
        conds << "(user_label LIKE ? OR user_id = ?)"
        binds << "%" + user + "%"
        binds << user
      end
      sql << " WHERE " << conds.join(" AND ") unless conds.empty?
      sql << " ORDER BY id DESC LIMIT " << per.to_s << " OFFSET " << ((page - 1) * per).to_s
      out = []
      DB.execute(sql, binds).each do |r|
        t = table
        %w[id user_id user_label action resource record_id record_label changes ip created_at].each do |k|
          v = r[k]
          t[k] = v.nil? ? "" : v.to_s
        end
        out << t
      end
      out
    rescue => e
      Rusp.log_error(e, "admin audit")
      []
    end

    def self.audit_count(resource, action, user)
      sql = +"SELECT COUNT(*) AS n FROM rusp_admin_audit"
      conds = strs
      binds = strs
      unless resource.empty?
        conds << "resource = ?"
        binds << resource
      end
      unless action.empty?
        conds << "action = ?"
        binds << action
      end
      unless user.empty?
        conds << "(user_label LIKE ? OR user_id = ?)"
        binds << "%" + user + "%"
        binds << user
      end
      sql << " WHERE " << conds.join(" AND ") unless conds.empty?
      DB.execute(sql, binds)[0]["n"].to_i
    rescue => e
      Rusp.log_error(e, "admin audit")
      0
    end

    def self.audit_entry(id)
      DB.execute("SELECT id, user_id, user_label, action, resource, record_id, record_label, changes, ip, created_at " \
                 "FROM rusp_admin_audit WHERE id = ?", [id.to_i]).each do |r|
        t = table
        %w[id user_id user_label action resource record_id record_label changes ip created_at].each do |k|
          v = r[k]
          t[k] = v.nil? ? "" : v.to_s
        end
        return t
      end
      nil
    rescue => e
      Rusp.log_error(e, "admin audit")
      nil
    end

    # ---- CSV ----------------------------------------------------------------------------

    # One CSV cell (RFC 4180). Cells a spreadsheet would run as a formula
    # (=, +, -, @, tab, CR) get a leading apostrophe.
    def self.csv_cell(v)
      s = v.to_s
      s = "'" + s if s.start_with?("=") || s.start_with?("+") || s.start_with?("-") || s.start_with?("@") ||
                     s.start_with?("\t") || s.start_with?("\r")
      if s.include?(",") || s.include?("\"") || s.include?("\n") || s.include?("\r")
        "\"" + s.gsub("\"", "\"\"") + "\""
      else
        s
      end
    end

    # ---- resources ------------------------------------------------------------------------

    # A field of a resource: a column, a belongs_to association, an
    # attachment, a virtual attribute (password) or a computed column (a
    # method of the resource).
    class Field
      # (read_only and enum_values, not readonly and values: see Query#sort_column)
      attr_accessor :name, :label, :type, :widget, :column, :read_only, :required, :help, :target,
                    :choices, :enum_values, :placeholder, :rows, :sortable

      #   type: string text integer float boolean date datetime enum belongs_to
      #         attachment attachments password computed
      # widget: text textarea number toggle date datetime select belongs_to file
      #         files email url password color hidden readonly
      def initialize(name, label, type, widget, column)
        @name = name
        @label = label
        @type = type
        @widget = widget
        @column = column
        @read_only = false
        @required = false
        @help = ""
        @target = ""
        @choices = Admin.strs
        @enum_values = Admin.strs
        @placeholder = ""
        @rows = 6
        @sortable = type != "computed" && type != "attachment" && type != "attachments" && type != "password"
      end

      def computed?
        @type == "computed"
      end

      def file?
        @type == "attachment" || @type == "attachments"
      end

      def belongs_to?
        @type == "belongs_to"
      end

      def boolean?
        @type == "boolean"
      end

      def enum?
        @type == "enum"
      end

      def date?
        @type == "date" || @type == "datetime"
      end

      def numeric?
        @type == "integer" || @type == "float"
      end

      # The enum's stored value for a label (or the label itself for a
      # plain select).
      def value_for(label)
        i = @choices.index(label)
        return "" if i.nil?
        v = @enum_values[i]
        v.nil? ? label : v.to_s
      end
    end

    # A custom action (`action :publish` / `bulk_action :feature`).
    class Action
      attr_reader :name, :label, :confirm, :bulk

      def initialize(name, label, confirm, bulk)
        @name = name
        @label = label
        @confirm = confirm
        @bulk = bulk
      end
    end

    # A has_many association shown on the show page.
    class Child
      attr_reader :name, :label, :target, :fk

      def initialize(name, label, target, fk)
        @name = name
        @label = label
        @target = target
        @fk = fk
      end
    end

    # The base class of app/admin resources. The class-level DSL records
    # nothing at run time: `rusp build` reads it from the source.
    class Resource
      # ---- DSL (read by `rusp build`) ----
      def self.model(klass); nil; end
      def self.label(plural, singular: nil); nil; end
      def self.title_field(name); nil; end
      def self.menu(group); nil; end
      def self.per_page(n); nil; end
      def self.sort(field, dir = :asc); nil; end
      def self.columns(*names); nil; end
      def self.search(*names); nil; end
      def self.filters(*names); nil; end
      def self.scopes(*names); nil; end
      def self.form(*names); nil; end
      def self.show(*names); nil; end
      def self.readonly(*names); nil; end
      def self.export(*names); nil; end
      def self.has_many(*names); nil; end
      def self.actions(*names); nil; end
      def self.field(name, as: nil, label: nil, help: nil, choices: nil, placeholder: nil, rows: nil, required: nil); nil; end
      def self.action(name, label: nil, confirm: nil); nil; end
      def self.bulk_action(name, label: nil, confirm: nil); nil; end

      attr_accessor :slug, :model_name, :table, :label, :singular, :param_key, :title_field, :per_page,
                    :sort_field, :sort_dir, :menu_group, :fts, :lock_version, :recent_field
      attr_accessor :columns, :form_fields, :show_fields, :search_fields, :filter_fields, :scope_names,
                    :export_fields, :allowed
      attr_reader :fields, :member_actions, :bulk_actions, :children

      def initialize
        @slug = ""
        @model_name = ""
        @table = ""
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
        @fields = [Field.new("id", "ID", "integer", "readonly", "id")]
        @fields.clear
        @columns = Admin.strs
        @form_fields = Admin.strs
        @show_fields = Admin.strs
        @search_fields = Admin.strs
        @filter_fields = Admin.strs
        @scope_names = Admin.strs
        @export_fields = Admin.strs
        @allowed = Admin.strs
        @member_actions = [Action.new("", "", "", false)]
        @member_actions.clear
        @bulk_actions = [Action.new("", "", "", true)]
        @bulk_actions.clear
        @children = [Child.new("", "", "", "")]
        @children.clear
      end

      def setup(slug, model_name, table, label, singular, param_key)
        @slug = slug
        @model_name = model_name
        @table = table
        @label = label
        @singular = singular
        @param_key = param_key
      end

      def add_field(name, label, type, widget, column)
        f = Field.new(name, label, type, widget, column)
        @fields << f
        f
      end

      def add_action(name, label, confirm, bulk)
        a = Action.new(name, label, confirm, bulk)
        (bulk ? @bulk_actions : @member_actions) << a
        a
      end

      def add_child(name, label, target, fk)
        @children << Child.new(name, label, target, fk)
      end

      def field(name)
        @fields.each { |f| return f if f.name == name }
        nil
      end

      def field_by_column(col)
        @fields.each { |f| return f if f.column == col }
        nil
      end

      def fields_for(names)
        out = [Field.new("id", "ID", "integer", "readonly", "id")]
        out.clear
        names.each do |n|
          f = field(n)
          out << f if f
        end
        out
      end

      def allows?(action)
        @allowed.include?(Admin.builtin_for(action))
      end

      def member_action(name)
        @member_actions.each { |a| return a if a.name == name }
        nil
      end

      def bulk_action(name)
        @bulk_actions.each { |a| return a if a.name == name }
        nil
      end

      def page_size
        @per_page > 0 ? @per_page : Admin.config.per_page
      end

      def qcol(col)
        "\"" + @table + "\".\"" + col + "\""
      end

      # The record's name in links, selects and breadcrumbs.
      def title_of(rec)
        t = rec.rusp_admin_text(@title_field)
        t.empty? ? @singular + " #" + rec.id.to_s : t
      end

      # Per-resource authorization; override in the resource:
      #   def authorize?(user, action, record)
      #     action != "destroy" || user.admin?
      #   end
      def authorize?(user, action, record)
        true
      end

      # ---- generated per resource (build/admin.rb) ----
      def rusp_relation
        raise Error, "#{self.class.name}: run rusp build"
      end

      def rusp_find(id)
        raise Error, "#{self.class.name}: run rusp build"
      end

      def rusp_new_record
        raise Error, "#{self.class.name}: run rusp build"
      end

      def rusp_scope(rel, name)
        rel
      end

      def rusp_member_action(name, rec)
        nil
      end

      def rusp_bulk_action(name, recs)
        nil
      end

      def rusp_computed(name, rec)
        ""
      end
    end

    # What a custom action answered -> [ok, message].
    def self.action_result(v, label)
      if v == false
        [false, label + " failed."]
      elsif v.is_a?(String)
        [true, v]
      else
        [true, label + " done."]
      end
    end

    # ---- index queries ---------------------------------------------------------------

    # The records an index page (or a CSV export) shows: scope, search,
    # filters, sort and page from the query string. Column names come from
    # the resource definition, never from the request.
    class Query
      attr_reader :rel, :total, :pages, :dir, :q, :scope, :active

      # (page_number, per_page and sort_column, not page, per and sort: an
      # accessor named like a query method joins every untyped call of that
      # name in an app -- `results.sort` would dispatch here too and get a
      # String; see test_no_query_method_names_outside_the_record_layer)
      #: () -> Integer
      def page_number; @page; end
      #: () -> Integer
      def per_page; @per; end
      #: () -> String
      def sort_column; @sort; end

      def initialize(res, params, paginate = true)
        rel = res.rusp_relation
        @scope = params["scope"].to_s
        @scope = "" unless res.scope_names.include?(@scope)
        rel = res.rusp_scope(rel, @scope) unless @scope.empty?
        @q = params["q"].to_s.strip
        @q = @q[0, 200].to_s
        ranked = false
        if !@q.empty? && !res.search_fields.empty?
          if res.fts
            rel = rel.search(@q, prefix: true)
            ranked = true
          else
            pat = "%" + Admin.like_escape(@q) + "%"
            conds = Admin.strs
            binds = Admin.strs
            res.search_fields.each do |n|
              f = res.field(n)
              next if f.nil? || f.computed? || f.file?
              conds << res.qcol(f.column) + " " + DB.like_op + " ? ESCAPE '\\'"
              binds << pat
            end
            rel = rel.where(conds.join(" OR "), *binds) unless conds.empty?
          end
        end
        @active = Admin.table
        res.fields.each do |f|
          next unless res.filter_fields.include?(f.name) || f.belongs_to?
          key = "f[" + f.name + "]"
          v = params[key].to_s.strip
          if f.date?
            from = params["f[" + f.name + "_from]"].to_s.strip
            to = params["f[" + f.name + "_to]"].to_s.strip
            if from.match?(/\A\d{4}-\d\d-\d\d\z/)
              rel = rel.where(res.qcol(f.column) + " >= ?", from)
              @active[f.name + "_from"] = from
            end
            if to.match?(/\A\d{4}-\d\d-\d\d\z/)
              rel = rel.where(res.qcol(f.column) + " <= ?", to + " 23:59:59.999999") # (timestamps carry microseconds)
              @active[f.name + "_to"] = to
            end
            next
          end
          next if v.empty?
          col = res.qcol(f.column)
          if f.boolean?
            next unless v == "1" || v == "0"
            rel = rel.where(col + (v == "1" ? " = 1" : " = 0 OR " + col + " IS NULL"))
          elsif f.enum?
            stored = f.value_for(v)
            next if stored.empty?
            rel = rel.where(col + " = ?", stored.to_i)
          elsif f.belongs_to? || f.type == "integer"
            next unless v.match?(/\A-?\d+\z/)
            rel = rel.where(col + " = ?", v.to_i)
          elsif f.type == "float"
            next unless v.match?(/\A-?\d+(\.\d+)?\z/)
            rel = rel.where(col + " = ?", v.to_f)
          elsif !f.choices.empty?
            next unless f.choices.include?(v)
            rel = rel.where(col + " = ?", v)
          else
            rel = rel.where(col + " " + DB.like_op + " ? ESCAPE '\\'", "%" + Admin.like_escape(v) + "%")
          end
          @active[f.name] = v
        end
        @total = rel.count
        @sort = params["sort"].to_s
        sf = @sort.empty? ? nil : res.field(@sort)
        @sort = "" if sf.nil? || !sf.sortable || !(res.columns.include?(@sort) || @sort == "id")
        @dir = params["dir"].to_s == "asc" ? "asc" : (params["dir"].to_s == "desc" ? "desc" : "")
        if !@sort.empty? && sf
          @dir = "asc" if @dir.empty?
          rel = rel.reorder(Rusp.sql(res.qcol(sf.column) + (@dir == "desc" ? " DESC" : " ASC") + ", " + res.qcol("id") + " DESC"))
        elsif !ranked
          d = res.sort_dir == "asc" ? " ASC" : " DESC"
          dflt = res.field(res.sort_field)
          scol = dflt.nil? ? res.sort_field : dflt.column
          rel = rel.reorder(Rusp.sql(res.qcol(scol) + d + (scol == "id" ? "" : ", " + res.qcol("id") + d)))
        end
        @per = res.page_size
        pp = params["per"].to_s
        @per = pp.to_i if pp.match?(/\A\d+\z/) && pp.to_i > 0 && pp.to_i <= 500
        @pages = @total == 0 ? 1 : (@total + @per - 1) / @per
        @page = params["page"].to_s.to_i
        @page = 1 if @page < 1
        @page = @pages if @page > @pages
        @rel = paginate ? rel.limit(@per).offset((@page - 1) * @per) : rel.limit(Admin.config.max_export)
      end

      # The query string of this listing with some keys replaced.
      def query_string(changes)
        t = Admin.table
        t["q"] = @q unless @q.empty?
        t["scope"] = @scope unless @scope.empty?
        t["sort"] = @sort unless @sort.empty?
        t["dir"] = @dir unless @dir.empty? || @sort.empty?
        t["page"] = @page.to_s if @page > 1
        @active.each { |k, v| t["f[" + k + "]"] = v }
        changes.each do |k, v|
          if v.empty?
            t.delete(k)
          else
            t[k] = v
          end
        end
        Admin.encode_query(t)
      end
    end

    # A LIKE pattern's literal part (ESCAPE '\\').
    def self.like_escape(s)
      out = +""
      s.each_char do |ch|
        out << "\\" if ch == "\\" || ch == "%" || ch == "_"
        out << ch
      end
      out
    end

    def self.encode_query(t)
      return "" if t.empty?
      "?" + t.map { |k, v| Params.escape(k) + "=" + Params.escape(v) }.join("&")
    end

    # id -> title of the records a page's belongs_to columns point at, in one
    # query per association.
    def self.belongs_to_titles(res, records, field)
      out = Admin.table
      target = find_resource(field.target)
      return out if target.nil?
      ids = ints
      records.each do |r|
        v = r.rusp_admin_text(field.column)
        ids << v.to_i if v.match?(/\A\d+\z/) && !ids.include?(v.to_i)
      end
      return out if ids.empty?
      target.rusp_relation.where(id: ids).to_a.each { |t| out[t.id.to_s] = target.title_of(t) }
      out
    end

    # [[label, id], ...] for a belongs_to select (the current value included).
    def self.choices_for(field, current)
      out = rows
      target = find_resource(field.target)
      return out if target.nil?
      seen = false
      tf = target.field(target.title_field)
      order_col = tf.nil? || tf.computed? ? "id" : tf.column
      target.rusp_relation.reorder(Rusp.sql(target.qcol(order_col) + " ASC")).limit(200).to_a.each do |t|
        id = t.id.to_s
        seen = true if id == current
        out << [target.title_of(t), id]
      end
      if !seen && current.match?(/\A\d+\z/)
        t = target.rusp_find(current.to_i)
        out.unshift([target.title_of(t), current]) unless t.nil?
      end
      out
    end

    # One resource's matches in the global search.
    class Hit
      attr_reader :resource, :found

      def initialize(resource, found)
        @resource = resource
        @found = found
      end
    end

    # Global search: one Hit per resource with matches ([[title, id], ...]).
    def self.global_search(q, limit)
      hits = [Hit.new(nil, rows)]
      hits.clear
      RESOURCES.each do |res|
        next if res.search_fields.empty?
        t = table
        t["q"] = q
        list = Query.new(res, Params.wrap(t)).rel.limit(limit).to_a
        next if list.empty?
        found = rows
        list.each { |r| found << [res.title_of(r), r.id.to_s] }
        hits << Hit.new(res, found)
      end
      hits
    end
  end
end

require_relative "views"
require_relative "controller"
require_relative "access"
require_relative "../routing/mounts"
