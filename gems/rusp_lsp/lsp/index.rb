# The index of an app the server keeps: routes, schema, models,
# controllers, views, helpers and locale keys, read from the files (or the
# editor's unsaved text of an open file) and updated per changed file.
module RuspLsp
  class Loc
    attr_accessor :file #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer

    #: (String, Integer, Integer) -> void
    def initialize(file, line, col)
      @file = file
      @line = line
      @col = col
    end

    #: (String) -> Loc
    def self.parse(s)
      parts = s.split(":")
      Loc.new(parts[0].to_s, parts[1].to_s.to_i, parts[2].to_s.to_i)
    end
  end

  class AssocInfo
    attr_accessor :kind #: String
    attr_accessor :name #: String
    attr_accessor :target #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :polymorphic #: bool
    attr_accessor :explicit #: bool
    attr_accessor :file #: String

    #: (String, String, String, String, Integer, Integer) -> void
    def initialize(kind, name, target, file, line, col)
      @kind = kind
      @name = name
      @target = target
      @file = file
      @line = line
      @col = col
      @polymorphic = false
      @explicit = false
    end
  end

  class ModelInfo
    attr_accessor :name #: String
    attr_accessor :klass #: ClassInfo
    attr_accessor :table #: String
    attr_accessor :abstract #: bool
    attr_accessor :assocs #: Array[AssocInfo]
    attr_accessor :attrs #: Array[String]
    attr_accessor :defs #: Array[String]
    attr_accessor :class_defs #: Array[String]
    attr_accessor :rusp_modules #: bool

    #: (String, ClassInfo) -> void
    def initialize(name, klass)
      @name = name
      @klass = klass
      @table = ""
      @abstract = false
      @assocs = [AssocInfo.new("", "", "", "", 0, 0)]
      @assocs.pop
      @attrs = Text.strs
      @defs = Text.strs
      @class_defs = Text.strs
      @rusp_modules = false
    end

    #: (String) -> AssocInfo?
    def assoc(n)
      @assocs.each { |a| return a if a.name == n }
      nil
    end
  end

  class ViewInfo
    attr_accessor :key #: String
    attr_accessor :kind #: String
    attr_accessor :format #: String
    attr_accessor :file #: String

    #: (String, String, String, String) -> void
    def initialize(key, kind, format, file)
      @key = key
      @kind = kind
      @format = format
      @file = file
    end
  end

  class AppIndex
    RECORD_BASES = %w[ApplicationRecord Rusp::Record ActiveRecord::Base Rusp::Model].freeze
    CONTROLLER_BASES = %w[ApplicationController Rusp::Controller ActionController::Base ActionController::API].freeze
    ASSOC_MACROS = %w[has_many has_one belongs_to has_and_belongs_to_many].freeze

    attr_reader :root #: String
    attr_reader :rusp_home #: String
    attr_reader :file_classes #: Hash[String, Array[ClassInfo]]
    attr_reader :classes #: Hash[String, Array[ClassInfo]]
    attr_reader :models #: Hash[String, ModelInfo]
    attr_reader :controllers #: Hash[String, ClassInfo]
    attr_reader :controller_paths #: Hash[String, String]
    attr_reader :routes #: Array[RouteEntry]
    attr_reader :route_names #: Hash[String, RouteEntry]
    attr_reader :routes_file #: String
    attr_reader :schema #: Schema
    attr_reader :views #: Hash[String, ViewInfo]
    attr_reader :partials #: Hash[String, ViewInfo]
    attr_reader :layouts #: Hash[String, ViewInfo]
    attr_reader :helper_defs #: Hash[String, String]
    attr_reader :app_defs #: Hash[String, String]
    attr_reader :rusp_defs #: Hash[String, String]
    attr_reader :rusp_ivars #: Hash[String, bool]
    attr_reader :helper_ivars #: Hash[String, bool]
    attr_reader :locale_keys #: Hash[String, String]
    attr_reader :local_keys #: Hash[String, bool]
    attr_reader :view_helpers #: Array[String]

    #: (String, String) -> void
    def initialize(root, rusp_home)
      @root = root
      @rusp_home = rusp_home
      @texts = { "" => "" } # open documents: rel -> unsaved text
      @texts.delete("")
      @file_classes = { "" => [ClassInfo.new("", "", true, "", 0, 0)] }
      @file_classes.delete("")
      @classes = { "" => [ClassInfo.new("", "", true, "", 0, 0)] }
      @classes.delete("")
      @models = { "" => ModelInfo.new("", ClassInfo.new("", "", true, "", 0, 0)) }
      @models.delete("")
      @controllers = { "" => ClassInfo.new("", "", true, "", 0, 0) }
      @controllers.delete("")
      @controller_paths = { "" => "" }
      @controller_paths.delete("")
      @routes = [RouteEntry.new("", "", "", "", "", 0, 0, 0, "")]
      @routes.pop
      @route_names = { "" => RouteEntry.new("", "", "", "", "", 0, 0, 0, "") }
      @route_names.delete("")
      @routes_file = "config/routes.rb"
      @schema = Schema.new
      @views = { "" => ViewInfo.new("", "", "", "") }
      @views.delete("")
      @partials = { "" => ViewInfo.new("", "", "", "") }
      @partials.delete("")
      @layouts = { "" => ViewInfo.new("", "", "", "") }
      @layouts.delete("")
      @helper_defs = { "" => "" }
      @helper_defs.delete("")
      @app_defs = { "" => "" }
      @app_defs.delete("")
      @rusp_defs = { "" => "" }
      @rusp_defs.delete("")
      @rusp_ivars = { "" => true }
      @rusp_ivars.delete("")
      @helper_ivars = { "" => true }
      @helper_ivars.delete("")
      @locale_keys = { "" => "" }
      @locale_keys.delete("")
      @local_keys = { "" => true }
      @local_keys.delete("")
      @view_helpers = Text.strs
    end

    # ---- reading ----------------------------------------------------------------

    #: (String) -> String
    def rel(path)
      path.start_with?(@root + "/") ? path.delete_prefix(@root + "/") : path
    end

    #: (String) -> String
    def abs(rel)
      rel.start_with?("/") ? rel : File.join(@root, rel)
    end

    # A file's text: the editor's when open, else the file's.
    #: (String) -> String
    def text(rel)
      t = @texts[rel]
      return t unless t.nil?
      p = abs(rel)
      File.file?(p) ? File.read(p) : ""
    end

    #: (String, String) -> void
    def set_text(rel, text)
      @texts[rel] = text
    end

    #: (String) -> void
    def forget_text(rel)
      @texts.delete(rel)
    end

    #: () -> Array[String]
    def ruby_files
      out = Text.strs
      Dir.glob(File.join(@root, "app/**/*.rb")).sort.each { |f| out << rel(f) }
      Dir.glob(File.join(@root, "lib/**/*.rb")).sort.each { |f| out << rel(f) }
      out << "app.rb" if single_file?
      out
    end

    # A one-file app (examples/blog): its routes, models and controllers in app.rb.
    #: () -> bool
    def single_file?
      !File.exist?(File.join(@root, "config/routes.rb")) && File.exist?(File.join(@root, "app.rb"))
    end

    #: () -> Array[String]
    def view_files
      out = Text.strs
      Dir.glob(File.join(@root, "app/views/**/*.erb")).sort.each { |f| out << rel(f) }
      out
    end

    # Everything, from scratch.
    #: () -> void
    def load_all
      load_rusp if @rusp_defs.empty?
      @file_classes.clear
      ruby_files.each { |f| read_ruby(f) }
      load_routes
      load_schema
      load_views
      load_locales
      derive
    end

    # A file changed (saved, created, deleted or edited in the editor).
    #: (String) -> void
    def changed(rel)
      if rel == @routes_file
        load_routes
      elsif rel.start_with?("db/")
        load_schema
        return
      elsif rel.start_with?("config/locales/")
        load_locales
        return
      end
      if rel.end_with?(".rb") && (rel.start_with?("app/") || rel.start_with?("lib/") || rel == "app.rb")
        if File.file?(abs(rel)) || @texts.key?(rel)
          read_ruby(rel)
        else
          @file_classes.delete(rel)
        end
        load_routes if rel == "app.rb"
        derive
      elsif rel.start_with?("app/views/")
        load_views
        derive
      end
    end

    #: (String) -> void
    def read_ruby(rel)
      @file_classes[rel] = Outline.scan(rel, Text.lines(text(rel)))
    end

    #: () -> void
    def load_routes
      p = RoutesParser.new
      @routes_file = single_file? ? "app.rb" : "config/routes.rb"
      p.parse(Text.lines(text(@routes_file)))
      @routes = p.routes
      @route_names = p.names
    end

    #: () -> void
    def load_schema
      @schema = Schema.new
      @schema.load(@root)
    end

    #: () -> void
    def load_views
      @views.clear
      @partials.clear
      @layouts.clear
      view_files.each do |f|
        r = f.delete_prefix("app/views/")
        format = "html"
        if r.end_with?(".html.erb") then r = r.delete_suffix(".html.erb")
        elsif r.end_with?(".text.erb")
          r = r.delete_suffix(".text.erb")
          format = "text"
        elsif r.end_with?(".turbo_stream.erb")
          r = r.delete_suffix(".turbo_stream.erb")
          format = "turbo_stream"
        else
          next
        end
        dir = File.dirname(r)
        base = File.basename(r)
        if dir == "layouts"
          @layouts[base] = ViewInfo.new(base, "layout", format, f) unless @layouts.key?(base) && format != "html"
        elsif base.start_with?("_")
          key = (dir == "." ? "" : dir + "/") + base[1..].to_s
          @partials[key] = ViewInfo.new(key, "partial", format, f) unless @partials.key?(key) && format != "html"
        else
          @views[r] = ViewInfo.new(r, "view", format, f) unless @views.key?(r) && format != "html"
        end
      end
      # every key a render, locals: or broadcast passes: partials read them as locals
      @local_keys.clear
      (view_files + ruby_files).each do |f|
        text(f).each_line do |line|
          next unless line.match?(/\brender\b|locals:|turbo_stream\.|broadcast_\w+|\bcomponent\b/)
          line.scan(/(?<![:\w])([a-z_]\w*):(?!:)/).each { |k| @local_keys[k[0].to_s] = true }
          line.scan(/\bas:\s*:(\w+)/).each { |k| @local_keys[k[0].to_s] = true }
        end
      end
    end

    #: () -> void
    def load_locales
      @locale_keys.clear
      (Dir.glob(File.join(@root, "config/locales/**/*.yml")) + Dir.glob(File.join(@root, "config/locales/**/*.yaml"))).sort.each do |f|
        Locales.read(text(rel(f)), rel(f), @locale_keys)
      end
    end

    # Rusp's own methods (any class: the framework's controller, view helpers,
    # records, Kernel extensions) and the instance variables its controller
    # and views set: names an app may call or read without defining them.
    #: () -> void
    def load_rusp
      lib = File.join(@rusp_home, "lib/rusp")
      Dir.glob(File.join(lib, "**/*.rb")).sort.each do |f|
        r = f.delete_prefix(@rusp_home + "/")
        view = r.start_with?("lib/rusp/view/") || r.start_with?("lib/rusp/controller/")
        File.read(f).each_line.with_index do |line, ln|
          if (m = line.match(/\A\s*def\s+(?:self\.)?([a-z_]\w*[?!=]?)/))
            n = m[1].to_s
            unless @rusp_defs.key?(n)
              @rusp_defs[n] = r + ":" + ln.to_s + ":" + line.index(n).to_i.to_s
            end
          elsif (m = line.match(/\A\s*attr_(?:reader|accessor)\s+(.*)\z/))
            m[1].to_s.scan(/:(\w+)/).each { |x| @rusp_defs[x[0].to_s] = r + ":" + ln.to_s + ":0" unless @rusp_defs.key?(x[0].to_s) }
          end
          next unless view
          line.scan(/@(\w+)\s*(?:\|\|)?=(?!=)/).each { |x| @rusp_ivars[x[0].to_s] = true }
        end
        next unless view
        # the public methods of Rusp::Controller: what a template can call
        Outline.scan(r, Text.lines(File.read(f))).each do |c|
          next unless c.name == "Rusp::Controller"
          c.methods_list.each do |m|
            n = m.name
            next if m.singleton || m.visibility != "public" || n.start_with?("rusp_") || n.start_with?("_") || n.end_with?("=") || n.end_with?("_block")
            @view_helpers << n unless @view_helpers.include?(n)
          end
        end
      end
    end

    # ---- what the files say, together -----------------------------------------

    #: () -> void
    def derive
      @classes.clear
      @app_defs.clear
      @helper_defs.clear
      @helper_ivars.clear
      @file_classes.each do |file, list|
        list.each do |c|
          (@classes[c.name] ||= [c]).push(c) unless @classes.key?(c.name) && @classes[c.name].include?(c)
          c.methods_list.each do |m|
            loc = file + ":" + m.line.to_s + ":" + m.col.to_s
            @app_defs[m.name] = loc unless @app_defs.key?(m.name)
            next unless file.start_with?("app/helpers/")
            @helper_defs[m.name] = loc unless @helper_defs.key?(m.name)
            m.ivars.each { |v| @helper_ivars[v] = true }
          end
          c.macros.each do |mc|
            if mc.name.start_with?("attr_")
              mc.args.scan(/:(\w+)/).each do |x|
                loc = file + ":" + mc.line.to_s + ":" + mc.col.to_s
                @app_defs[x[0].to_s] = loc unless @app_defs.key?(x[0].to_s)
              end
            elsif mc.name == "helper_method"
              mc.args.scan(/:(\w+[?!]?)/).each do |x|
                @helper_defs[x[0].to_s] = file + ":" + mc.line.to_s + ":" + mc.col.to_s unless @helper_defs.key?(x[0].to_s)
              end
            elsif mc.name == "delegate"
              mc.args.sub(/\bto:.*\z/, "").scan(/:(\w+[?!]?)/).each do |x|
                @app_defs[x[0].to_s] = file + ":" + mc.line.to_s + ":" + mc.col.to_s unless @app_defs.key?(x[0].to_s)
              end
            end
          end
        end
      end
      @classes.each { |_n, l| l.uniq! }
      derive_models
      derive_controllers
    end

    # The first definition of a class or module named n.
    #: (String) -> ClassInfo?
    def class_named(n)
      l = @classes[n.delete_prefix("::")]
      l.nil? || l.empty? ? nil : l[0]
    end

    # A constant as written in `scope` (a class name): its full name when
    # the app defines it nested there, else as written.
    #: (String, String) -> String
    def resolve_const(name, scope)
      s = scope
      while !s.empty?
        full = s + "::" + name
        return full if @classes.key?(full)
        i = s.rindex("::")
        s = i ? s[0, i].to_s : ""
      end
      name
    end

    # The class and its ancestors the app defines, nearest first, with the
    # modules each includes (concerns) after it.
    #: (String) -> Array[ClassInfo]
    def chain(name)
      out = [ClassInfo.new("", "", true, "", 0, 0)]
      out.pop
      n = name
      guard = 0
      while !n.empty? && guard < 20
        guard += 1
        list = @classes[n]
        break if list.nil?
        parent = ""
        list.each do |c|
          out << c unless out.include?(c)
          parent = resolve_const(c.parent, c.name) if parent.empty? && !c.parent.empty?
          c.macros.each do |mc|
            next unless mc.name == "include" || mc.name == "extend"
            mc.args.scan(/([A-Z][\w:]*)/).each do |x|
              mod = resolve_const(x[0].to_s, c.name)
              (@classes[mod] || [c]).each { |mm| out << mm unless out.include?(mm) || mm == c }
            end
          end
        end
        n = parent
      end
      out
    end

    #: (String) -> bool
    def record_class?(name)
      n = name
      guard = 0
      while guard < 20
        guard += 1
        return true if RECORD_BASES.include?(n)
        c = class_named(n)
        return false if c.nil? || c.parent.empty?
        n = resolve_const(c.parent, c.name)
      end
      false
    end

    #: () -> void
    def derive_models
      @models.clear
      @classes.each do |name, list|
        next if list.empty? || list[0].is_module || RECORD_BASES.include?(name)
        next unless record_class?(name)
        mi = ModelInfo.new(name, list[0])
        # single-table inheritance: a subclass of a concrete model shares its table
        root = name
        p = resolve_const(list[0].parent, name)
        while !RECORD_BASES.include?(p) && record_class?(p) && !abstract_class?(p)
          root = p
          pc = class_named(p)
          break if pc.nil?
          p = resolve_const(pc.parent, pc.name)
        end
        mi.abstract = abstract_class?(name)
        mi.table = table_name(root)
        chain(name).each do |c|
          c.methods_list.each { |m| (m.singleton ? mi.class_defs : mi.defs) << m.name }
          c.macros.each { |mc| model_macro(mi, c, mc) }
        end
        @models[name] = mi
      end
    end

    #: (String) -> bool
    def abstract_class?(name)
      return true if RECORD_BASES.include?(name)
      (@classes[name] || [ClassInfo.new("", "", true, "", 0, 0)]).each do |c|
        c.macros.each { |mc| return true if mc.name == "self.abstract_class" || (mc.name == "self" && mc.args.include?("abstract_class")) }
      end
      t = text_of_class(name)
      t.match?(/self\.abstract_class\s*=\s*true/)
    end

    #: (String) -> String
    def text_of_class(name)
      c = class_named(name)
      return "" if c.nil?
      lines = Text.lines(text(c.file))
      lines[c.line, c.end_line - c.line + 1].to_a.join("\n")
    end

    #: (String) -> String
    def table_name(root)
      t = text_of_class(root)
      if (m = t.match(/self\.table_name\s*=\s*["':](\w+)/))
        return m[1].to_s
      end
      last = root.split("::").last.to_s
      Text.pluralize(Text.underscore(last))
    end

    #: (ModelInfo, ClassInfo, MacroInfo) -> void
    def model_macro(mi, c, mc)
      args = Text.split_args(mc.args)
      first = args.empty? ? "" : args[0]
      if ASSOC_MACROS.include?(mc.name)
        name = Text.literal_names(first)
        return if name.length != 1
        a = AssocInfo.new(mc.name, name[0], "", c.file, mc.line, mc.args_col)
        cn = kwarg(args, "class_name")
        if !cn.empty?
          a.target = cn.delete_prefix("::")
          a.explicit = true
        elsif mc.name == "has_many" || mc.name == "has_and_belongs_to_many"
          a.target = Text.camelize(Text.singularize(name[0]))
        else
          a.target = Text.camelize(name[0])
        end
        a.polymorphic = mc.args.include?("polymorphic:")
        a.explicit = true if mc.args.include?("through:") || mc.args.include?("source:")
        mi.assocs << a
        mi.attrs << name[0] + "_id" if mc.name == "belongs_to"
      elsif mc.name.start_with?("attr_") || %w[attribute store_accessor serialize encrypts normalizes has_one_attached has_many_attached has_rich_text delegate alias_attribute].include?(mc.name)
        args.each do |x|
          break if x.match?(/\A\w+:/)
          Text.literal_names(x).each { |n| mi.attrs << n }
        end
      elsif mc.name == "validates_acceptance_of" || (mc.name == "validates" && mc.args.include?("acceptance:"))
        args.each do |x|
          break if x.match?(/\A\w+:/)
          Text.literal_names(x).each { |n| mi.attrs << n }
        end
      elsif mc.name == "accepts_nested_attributes_for"
        args.each do |x|
          break if x.match?(/\A\w+:/)
          Text.literal_names(x).each { |n| mi.attrs << n + "_attributes" }
        end
      elsif mc.name == "delegated_type"
        n = Text.literal_names(first)
        unless n.empty?
          a = AssocInfo.new("belongs_to", n[0], "", c.file, mc.line, mc.args_col)
          a.polymorphic = true
          mi.assocs << a
          mi.attrs << n[0] + "_type" << n[0] + "_id"
        end
      elsif mc.name == "include" || mc.name == "extend"
        mi.rusp_modules = true if mc.args.include?("Rusp::")
      elsif mc.name == "has_secure_password"
        n = Text.literal_names(first)
        base = n.empty? ? "password" : n[0]
        mi.attrs << base
        mi.attrs << base + "_confirmation"
        mi.attrs << base + "_challenge"
      elsif mc.name == "has_secure_token"
        n = Text.literal_names(first)
        mi.attrs << (n.empty? ? "token" : n[0])
      elsif mc.name == "store"
        mc.args.scan(/accessors:\s*\[([^\]]*)\]/).each { |x| x[0].to_s.scan(/:(\w+)/).each { |y| mi.attrs << y[0].to_s } }
      elsif mc.name == "enum"
        n = Text.literal_names(first)
        mi.attrs << n[0] unless n.empty?
        mc.args.scan(/(\w+):\s*\d+/).each { |x| mi.defs << x[0].to_s + "?" }
      elsif mc.name == "scope"
        n = Text.literal_names(first)
        mi.class_defs << n[0] unless n.empty?
      end
    end

    #: (Array[String], String) -> String
    def kwarg(args, k)
      args.each do |a|
        if (m = a.match(/\A(\w+):\s*(.*)\z/)) && m[1].to_s == k
          v = Text.literal_names(m[2].to_s)
          return v.length == 1 ? v[0] : m[2].to_s
        end
      end
      ""
    end

    #: (String) -> bool
    def controller_class?(name)
      n = name
      guard = 0
      while guard < 20
        guard += 1
        return true if CONTROLLER_BASES.include?(n)
        c = class_named(n)
        return false if c.nil? || c.parent.empty?
        n = resolve_const(c.parent, c.name)
      end
      false
    end

    #: () -> void
    def derive_controllers
      @controllers.clear
      @controller_paths.clear
      @classes.each do |name, list|
        next if list.empty? || list[0].is_module || !name.end_with?("Controller") || CONTROLLER_BASES.include?(name)
        next unless controller_class?(name) || list[0].file.start_with?("app/controllers/")
        @controllers[name] = list[0]
        path = Text.underscore(name.delete_suffix("Controller"))
        @controller_paths[path] = name
      end
    end

    # ---- questions the checks and completion ask --------------------------------

    # The model a constant names (written in scope), or nil.
    #: (String, String) -> ModelInfo?
    def model(name, scope)
      @models[resolve_const(name, scope)] || @models[name]
    end

    #: (String) -> ModelInfo?
    def model_for_file(rel)
      list = @file_classes[rel]
      return nil if list.nil?
      list.each { |c| return @models[c.name] if @models.key?(c.name) }
      nil
    end

    #: (String) -> ClassInfo?
    def controller_for_file(rel)
      list = @file_classes[rel]
      return nil if list.nil?
      list.each { |c| return c if @controllers.key?(c.name) }
      nil
    end

    # The methods a controller can call: its own, its ancestors' and its concerns'.
    #: (String) -> Hash[String, MethodInfo]
    def controller_methods(name)
      out = { "" => MethodInfo.new("", 0, 0) }
      out.delete("")
      chain(name).each do |c|
        c.methods_list.each { |m| out[m.name] = m unless out.key?(m.name) || m.singleton }
      end
      out
    end

    # The actions of a controller: public, no-argument methods (its own and inherited).
    #: (String) -> Array[MethodInfo]
    def actions(name)
      out = [MethodInfo.new("", 0, 0)]
      out.pop
      seen = Text.strs
      chain(name).each do |c|
        next if c.is_module && !c.file.start_with?("app/controllers/concerns/")
        c.methods_list.each do |m|
          next if m.singleton || seen.include?(m.name)
          seen << m.name
          next unless m.visibility == "public" && no_arg?(m.params) && !m.name.end_with?("=") && !m.name.start_with?("rusp_")
          out << m
        end
      end
      out
    end

    #: (String) -> bool
    def no_arg?(params)
      p = params.strip
      return true if p.empty?
      p.split(",").all? { |a| x = a.strip; x.include?("=") || x.start_with?("*") || x.start_with?("&") || x.match?(/\A\w+:\s*\S/) }
    end

    # Is a `*_path` / `*_url` name callable: a route the routes file names,
    # or a method the app or Rusp defines?
    #: (String) -> bool
    def route_helper?(n)
      base = n.sub(/_(path|url)\z/, "")
      @route_names.key?(base) || @app_defs.key?(n) || @rusp_defs.key?(n)
    end

    #: () -> Array[String]
    def route_helper_names
      out = Text.strs
      @route_names.each_key { |k| out << k + "_path" << k + "_url" }
      out
    end

    # Does a template exist (any format)?
    #: (String) -> bool
    def view?(key)
      @views.key?(key)
    end

    #: (String) -> bool
    def partial?(key)
      @partials.key?(key)
    end

    # The partial a `render "name"` in a template of directory dir names.
    #: (String, String) -> String
    def partial_key(name, dir)
      return name if name.include?("/")
      full = dir.empty? || dir == "." ? name : dir + "/" + name
      return full if @partials.key?(full)
      alt = "application/" + name
      @partials.key?(alt) ? alt : full
    end

    # Is name a locale key (or the prefix of one)?
    #: (String) -> bool
    def locale_key?(key)
      return true if @locale_keys.key?(key)
      pre = key + "."
      @locale_keys.each_key { |k| return true if k.start_with?(pre) }
      false
    end

    #: () -> Array[String]
    def model_names
      out = Text.strs
      @models.each_key { |k| out << k }
      out
    end
  end
end
