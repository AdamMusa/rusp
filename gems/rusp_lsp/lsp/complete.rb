# Completion: what fits at the cursor, from the index. Partial and
# template names in render, locale keys in t(), controller#action in the
# routes file, columns in where/order/validates, a model's attributes and
# associations after `record.`, route and view helpers, and the Rusp DSL.
module RuspLsp
  class Item
    attr_accessor :label #: String
    attr_accessor :kind #: Integer
    attr_accessor :detail #: String
    attr_accessor :insert #: String
    attr_accessor :from #: Integer

    #: (String, Integer, String) -> void
    def initialize(label, kind, detail)
      @label = label
      @kind = kind
      @detail = detail
      @insert = label
      @from = -1
    end
  end

  module Complete
    METHOD = 2
    FUNCTION = 3
    FIELD = 5
    VARIABLE = 6
    CLASS = 7
    PROPERTY = 10
    KEYWORD = 14
    FILE = 17
    REFERENCE = 18
    CONSTANT = 21

    MODEL_DSL = {
      "validates" => "validates :attr, presence: true", "validate" => "validate :method",
      "has_many" => "has_many :records, dependent: :destroy", "has_one" => "has_one :record",
      "belongs_to" => "belongs_to :record", "has_and_belongs_to_many" => "has_and_belongs_to_many :records",
      "scope" => "scope :name, -> { where(...) }", "enum" => "enum :status, { draft: 0, published: 1 }",
      "before_validation" => "callback", "before_save" => "callback", "after_save" => "callback",
      "before_create" => "callback", "after_create" => "callback", "before_update" => "callback",
      "after_update" => "callback", "before_destroy" => "callback", "after_destroy" => "callback",
      "after_commit" => "callback", "after_create_commit" => "callback", "attribute" => "attribute :name, :string",
      "has_secure_password" => "password + password_confirmation", "has_secure_token" => "has_secure_token :token",
      "normalizes" => "normalizes :email, with: ->(e) { e.strip }", "store_accessor" => "store_accessor :settings, :key",
      "delegate" => "delegate :name, to: :record", "accepts_nested_attributes_for" => "accepts_nested_attributes_for :records",
      "has_one_attached" => "has_one_attached :file", "has_many_attached" => "has_many_attached :files",
      "has_rich_text" => "has_rich_text :body", "serialize" => "serialize :data", "encrypts" => "encrypts :secret"
    }
    CONTROLLER_DSL = {
      "before_action" => "before_action :method, only: [...]", "after_action" => "after_action :method",
      "around_action" => "around_action :method", "skip_before_action" => "skip_before_action :method",
      "layout" => "layout \"name\"", "helper_method" => "helper_method :method",
      "rescue_from" => "rescue_from Error, with: :method", "protect_from_forgery" => "protect_from_forgery with: :exception",
      "render" => "render :template / partial: / json: / plain:", "redirect_to" => "redirect_to path, notice: \"...\"",
      "redirect_back" => "redirect_back fallback_location: path", "head" => "head :no_content", "params" => "request parameters",
      "session" => "the signed session", "cookies" => "request cookies", "flash" => "flash messages",
      "request" => "the request", "response" => "the response", "respond_to" => "respond_to do |format| ... end",
      "send_data" => "send_data bytes, filename: \"x\"", "send_file" => "send_file path"
    }
    RECORD_CLASS_API = %w[all where find find_by find_by! first last count exists? order pluck create create! new
                          limit offset includes joins group distinct sum maximum minimum average find_each
                          find_or_create_by find_or_initialize_by update_all delete_all destroy_all none ids pick
                          transaction].freeze
    RECORD_API = %w[save save! update update! destroy reload valid? invalid? errors persisted? new_record?
                    attributes changed? to_param id created_at updated_at].freeze

    #: (AppIndex, String, String, Integer, Integer) -> Array[Item]
    def self.items(index, rel, text, line, ch)
      out = [Item.new("", 0, "")]
      out.pop
      lines = Text.lines(text)
      l = lines[line].to_s
      pre = l[0, ch].to_s
      # strings first: render "...", layout "...", t("..."), to: "..."
      if (m = pre.match(/\brender\s*\(?\s*(?:(partial|layout|template):\s*)?["']([\w\/.]*)\z/))
        render_names(index, rel, m[1].to_s, m[2].to_s, ch - m[2].to_s.length, out)
        return out
      end
      if (m = pre.match(/\blayout\s*\(?\s*["']([\w\/]*)\z/))
        index.layouts.each_key { |k| add(out, k, FILE, index.layouts[k].file, ch - m[1].to_s.length) }
        return out
      end
      if (m = pre.match(/(?<![\w.])(?:t|translate|I18n\.t)\s*\(?\s*["']([\w.\-]*)\z/))
        locale_names(index, rel, m[1].to_s, ch - m[1].to_s.length, out)
        return out
      end
      if rel == index.routes_file && (m = pre.match(/\bto:\s*["']([\w\/#]*)\z/))
        route_targets(index, m[1].to_s, ch - m[1].to_s.length, out)
        return out
      end
      if (m = pre.match(/\bclass_name:\s*["']([\w:]*)\z/))
        index.models.each_key { |k| add(out, k, CLASS, "model", ch - m[1].to_s.length) }
        return out
      end
      return out if in_string?(pre)
      # columns in a query or validates
      cols = column_context(index, rel, pre)
      unless cols.empty?
        cols.each { |it| out << it }
        return out
      end
      # controller declarations: before_action :x, only: [:y]
      if (c = index.controller_for_file(rel)) && (m = pre.match(/\A\s*(\w+)\b.*?:(\w*)\z/))
        decl = m[1].to_s
        if Checks::CONTROLLER_CALLBACKS.include?(decl) || decl == "helper_method" || decl == "rescue_from"
          word = m[2].to_s
          if pre.match?(/\b(only|except):\s*(\[[^\]]*)?:\w*\z/)
            index.actions(c.name).each { |a| add(out, a.name, METHOD, "action", ch - word.length) }
          else
            index.controller_methods(c.name).each { |n, mi| add(out, n, METHOD, mi.visibility + " method", ch - word.length) }
          end
          return out
        end
      end
      # receiver.
      if (m = pre.match(/(@?[a-z_]\w*|[A-Z][\w:]*)\.(\w*)\z/))
        member_names(index, rel, m[1].to_s, m[2].to_s, ch - m[2].to_s.length, out)
        return out
      end
      if rel.end_with?(".erb") && (m = pre.match(/@(\w*)\z/))
        view_ivar_names(index, rel, m[1].to_s, ch - m[1].to_s.length - 1, out)
        return out
      end
      wm = pre.match(/([A-Za-z_]\w*)\z/)
      word = wm.nil? ? "" : wm[1].to_s
      return out if word.empty? && !pre.match?(/(\A|[\s(,=])\z/)
      bare_names(index, rel, lines, line, word, ch - word.length, out)
      out
    end

    #: (Array[Item], String, Integer, String, Integer) -> void
    def self.add(out, label, kind, detail, from)
      it = Item.new(label, kind, detail)
      it.from = from
      out << it
    end

    #: (String) -> bool
    def self.in_string?(pre)
      Text.blank_strings(pre).count("\"").odd? || Text.blank_strings(pre).count("'").odd?
    end

    #: (AppIndex, String, String, String, Integer, Array[Item]) -> void
    def self.render_names(index, rel, kw, typed, from, out)
      if kw == "layout" && !rel.end_with?(".erb")
        index.layouts.each { |k, v| add(out, k, FILE, v.file, from) }
        return
      end
      dir = ""
      partial = true
      if rel.start_with?("app/views/")
        dir = File.dirname(rel.delete_prefix("app/views/"))
      elsif (c = index.controller_for_file(rel))
        dir = Text.underscore(c.name.delete_suffix("Controller"))
        partial = kw == "partial"
      end
      if partial
        index.partials.each do |k, v|
          if !dir.empty? && File.dirname(k) == dir
            add(out, File.basename(k), FILE, v.file, from)
          elsif File.dirname(k) == "application"
            add(out, File.basename(k), FILE, v.file, from)
          end
          add(out, k, FILE, v.file, from)
        end
      else
        index.views.each do |k, v|
          add(out, File.basename(k), FILE, v.file, from) if File.dirname(k) == dir
          add(out, k, FILE, v.file, from)
        end
      end
    end

    #: (AppIndex, String, String, Integer, Array[Item]) -> void
    def self.locale_names(index, rel, typed, from, out)
      scope = ""
      if typed.start_with?(".") && rel.start_with?("app/views/")
        r = rel.delete_prefix("app/views/").sub(/\..*\z/, "")
        d = File.dirname(r)
        scope = (d == "." ? "" : d.tr("/", ".") + ".") + File.basename(r).delete_prefix("_")
      end
      index.locale_keys.each do |k, loc|
        if scope.empty?
          add(out, k, CONSTANT, loc, from) if k.start_with?(typed)
        elsif k.start_with?(scope + ".")
          add(out, k.delete_prefix(scope), CONSTANT, loc, from)
        end
      end
    end

    #: (AppIndex, String, Integer, Array[Item]) -> void
    def self.route_targets(index, typed, from, out)
      if (h = typed.index("#"))
        path = typed[0, h].to_s
        cname = index.controller_paths[path]
        return if cname.nil?
        index.actions(cname).each { |a| add(out, path + "#" + a.name, METHOD, cname + "#" + a.name, from) }
        return
      end
      index.controller_paths.each do |path, cname|
        index.actions(cname).each { |a| add(out, path + "#" + a.name, METHOD, cname + "#" + a.name, from) }
      end
    end

    # Column names where the cursor is inside where(...)/order(...)/validates.
    #: (AppIndex, String, String) -> Array[Item]
    def self.column_context(index, rel, pre)
      out = [Item.new("", 0, "")]
      out.pop
      calls = (Checks::ATTRIBUTE_KEY_CALLS + Checks::COLUMN_CALLS).map { |x| Regexp.escape(x) }.join("|")
      m = pre.match(/(?:([A-Z][\w:]*)(?:\.\w+[?!]?(?:\([^()]*\))?)*\.|(?<![\w.]))(#{calls})\(([^()]*)\z/)
      model = nil
      call = ""
      args = ""
      if m
        call = m[2].to_s
        args = m[3].to_s
        own = index.model_for_file(rel)
        model = m[1].to_s.empty? ? own : index.model(m[1].to_s, own.nil? ? "" : own.name)
      elsif (vm = pre.match(/\A\s*(validates\w*)\s+(.*)\z/)) && Checks::VALIDATES.include?(vm[1].to_s)
        model = index.model_for_file(rel)
        call = "validates"
        args = vm[2].to_s
      end
      return out if model.nil?
      cols = index.schema.tables[model.table]
      return out if cols.nil?
      wm = args.match(/:?(\w*)\z/)
      word = wm.nil? ? "" : wm[1].to_s
      from = pre.length - word.length
      symbol = args.match?(/:\w*\z/)
      cols.each do |c|
        label = Checks::COLUMN_CALLS.include?(call) || call == "validates" || symbol ? c.name : c.name + ": "
        add(out, label, FIELD, "#{model.table}.#{c.name} #{c.type}", from)
      end
      if call == "validates" || Checks::ATTRIBUTE_KEY_CALLS.include?(call)
        model.attrs.each { |a| add(out, call == "validates" ? a : a + ": ", PROPERTY, "attribute", from) }
        model.assocs.each { |a| add(out, call == "validates" ? a.name : a.name + ": ", REFERENCE, "#{a.kind} #{a.target}", from) } unless call == "validates"
      end
      out
    end

    #: (AppIndex, String, String, String, Integer, Array[Item]) -> void
    def self.member_names(index, rel, recv, typed, from, out)
      if recv.match?(/\A[A-Z]/)
        own = index.model_for_file(rel)
        m = index.model(recv, own.nil? ? "" : own.name)
        return if m.nil?
        m.class_defs.each { |d| add(out, d, METHOD, "#{m.name}.#{d}", from) }
        RECORD_CLASS_API.each { |d| add(out, d, METHOD, "Rusp::Record.#{d}", from) }
        return
      end
      name = recv.delete_prefix("@")
      m = guess_model(index, name)
      return if m.nil?
      plural = Text.singularize(name) != name
      if plural
        RECORD_CLASS_API.each { |d| add(out, d, METHOD, "#{m.name} records", from) }
        %w[each map size empty? any? to_a].each { |d| add(out, d, METHOD, "collection", from) }
        return
      end
      model_members(index, m, from, out)
      RECORD_API.each { |d| add(out, d, METHOD, "Rusp::Record##{d}", from) }
    end

    #: (AppIndex, ModelInfo, Integer, Array[Item]) -> void
    def self.model_members(index, m, from, out)
      (index.schema.tables[m.table] || [ColumnInfo.new("", "", "", 0)].first(0)).each do |c|
        add(out, c.name, FIELD, "#{c.type} (#{m.table}.#{c.name})", from)
      end
      m.assocs.each { |a| add(out, a.name, REFERENCE, "#{a.kind} #{a.target}", from) }
      m.attrs.each { |a| add(out, a, PROPERTY, "attribute", from) }
      m.defs.each { |d| add(out, d, METHOD, "#{m.name}##{d}", from) unless d.end_with?("=") }
    end

    # The model a variable name suggests: note, @note, notes, current_user -> User.
    #: (AppIndex, String) -> ModelInfo?
    def self.guess_model(index, name)
      n = name.sub(/\A(current|new|old|the|other|my)_/, "")
      cand = Text.camelize(Text.singularize(n))
      m = index.models[cand]
      return m unless m.nil?
      index.models.each { |k, v| return v if k.end_with?("::" + cand) }
      nil
    end

    #: (AppIndex, String, String, Integer, Array[Item]) -> void
    def self.view_ivar_names(index, rel, typed, from, out)
      key = rel.delete_prefix("app/views/").sub(/\..*\z/, "")
      dir = File.dirname(key)
      cname = index.controller_paths[dir]
      return if cname.nil?
      set = Checks.ivars_for_view(index, cname, dir, File.basename(key))
      return if set.nil?
      set.each_key { |v| add(out, "@" + v, VARIABLE, "set by #{cname}##{File.basename(key)}", from) }
    end

    #: (AppIndex, String, Array[String], Integer, String, Integer, Array[Item]) -> void
    def self.bare_names(index, rel, lines, line, word, from, out)
      erb = rel.end_with?(".erb")
      ctrl = index.controller_for_file(rel)
      model = index.model_for_file(rel)
      in_def = inside_def?(lines, line)
      if model && !erb
        if in_def
          model_members(index, model, from, out)
        else
          MODEL_DSL.each { |k, v| add(out, k, KEYWORD, v, from) }
        end
        return
      end
      if ctrl && !erb
        if in_def
          %w[render redirect_to redirect_back head params session cookies flash request response respond_to send_data send_file].each do |k|
            add(out, k, KEYWORD, CONTROLLER_DSL[k].to_s, from)
          end
          index.controller_methods(ctrl.name).each { |n, mi| add(out, n, METHOD, "#{mi.visibility} method", from) }
        else
          CONTROLLER_DSL.each { |k, v| add(out, k, KEYWORD, v, from) if %w[before_action after_action around_action skip_before_action layout helper_method rescue_from protect_from_forgery].include?(k) }
        end
      end
      if erb || ctrl || rel.start_with?("app/helpers/") || rel.start_with?("app/components/")
        index.route_names.each do |k, r|
          add(out, k + "_path", FUNCTION, "#{r.verb} #{r.pattern} -> #{r.target}", from)
          add(out, k + "_url", FUNCTION, "#{r.verb} #{r.pattern} -> #{r.target} (full URL)", from)
        end
        index.helper_defs.each { |k, loc| add(out, k, FUNCTION, "helper (#{loc.split(":")[0]})", from) }
        index.view_helpers.each { |k| add(out, k, FUNCTION, "Rusp view helper", from) } if erb || rel.start_with?("app/helpers/")
        add(out, "render", KEYWORD, "render partial / template", from) if erb
      end
      index.models.each_key { |k| add(out, k, CLASS, "model", from) } if word.match?(/\A[A-Z]/) || word.empty?
    end

    # Is the line inside a `def` (by indentation)?
    #: (Array[String], Integer) -> bool
    def self.inside_def?(lines, line)
      ind = Text.indent(lines[line].to_s)
      i = line - 1
      while i >= 0
        l = lines[i].to_s
        unless l.strip.empty?
          li = Text.indent(l)
          if li < ind || (li <= ind && l.strip.start_with?("def "))
            return true if l.strip.match?(/\A(?:(?:private|protected|public)\s+)?def\s/)
            return false if l.strip.match?(/\A(class|module)\s/)
            ind = li
          end
        end
        i -= 1
      end
      false
    end
  end
end
