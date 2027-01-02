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
    attr_accessor :enum_words #: Array[String]
    attr_accessor :rusp_mixins #: Array[String]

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
      @enum_words = Text.strs
      @rusp_mixins = Text.strs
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
    attr_reader :rusp_singletons #: Hash[String, Hash[String, bool]]
    attr_reader :rusp_instance #: Hash[String, Hash[String, bool]]
    attr_reader :rusp_parents #: Hash[String, String]
    attr_reader :rusp_mixins #: Hash[String, Array[String]]
    attr_reader :rusp_consts #: Hash[String, bool]
    attr_reader :app_consts #: Hash[String, String]
    attr_reader :rusp_aliases #: Hash[String, String]
    attr_accessor :rusp_cache #: String

    #: (String, String) -> void
    def initialize(root, rusp_home)
      @root = root
      @rusp_home = rusp_home
      @rusp_cache = "" # a folder for what load_rusp read (load_rusp_cached); "" for none
      @gem_defs = { "" => true } # the methods the Gemfile's gems define (gem_method?), read once
      @gem_defs.delete("")
      @gem_defs_read = false
      @ruby_list = Text.strs # ruby_files and view_files, as refresh_files last saw the disk
      @view_list = Text.strs
      @listed = false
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
      @rusp_singletons = { "" => { "" => true } } # Rusp class -> its class methods
      @rusp_singletons.delete("")
      @rusp_instance = { "" => { "" => true } } # Rusp class -> its instance methods
      @rusp_instance.delete("")
      @rusp_parents = { "" => "" } # Rusp class -> its superclass, resolved
      @rusp_parents.delete("")
      @rusp_mixins = { "" => Text.strs } # Rusp class -> "include X" / "extend X"
      @rusp_mixins.delete("")
      @rusp_consts = { "" => true } # Rusp's classes, modules and constants (full and last names)
      @rusp_consts.delete("")
      @app_consts = { "" => "" } # constants the app assigns (NAME = ...) -> file:line:col
      @app_consts.delete("")
      @rusp_aliases = { "" => "" } # ActiveRecord::Base -> Rusp::Record
      @rusp_aliases.delete("")
      @api_cache = { "" => { "" => true } }
      @api_cache.delete("")
      @file_consts = { "" => Text.strs } # rel -> "NAME\tline\tcol" of each NAME = ... it assigns
      @file_consts.delete("")
      @file_summaries = { "" => "" } # rel -> what other files see of it (summary_of)
      @file_summaries.delete("")
      @file_local_keys = { "" => Text.strs } # rel -> the keys its render / locals: lines pass
      @file_local_keys.delete("")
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

    # The app's Ruby files (app/, lib/, a one-file app.rb), as of the last
    # look at the disk (refresh_files).
    #: () -> Array[String]
    def ruby_files
      refresh_files unless @listed
      @ruby_list.dup
    end

    # Every file the checks look at: the app's Ruby and templates, the Ruby
    # the app runs or tests beside them that the index does not read for
    # classes (config/**/*.rb, the migrations, test/, jbuilder views), and
    # its YAML, scripts and stylesheets (lsp/files.rb).
    #: () -> Array[String]
    def check_files
      out = ruby_files
      view_files.each { |f| out << f }
      out << routes_file unless out.include?(routes_file)
      %w[config/**/*.rb db/migrate/**/*.rb db/*_migrate/**/*.rb test/**/*.rb app/views/**/*.jbuilder
         config/**/*.yml config/**/*.yaml app/javascript/**/*.js app/javascript/**/*.mjs app/assets/**/*.css].each do |pat|
        Dir.glob(File.join(@root, pat)).sort.each do |f|
          r = rel(f)
          out << r unless out.include?(r)
        end
      end
      out
    end

    # Looks at the disk again for the app's files: at startup, when a file
    # the lists don't know changes (created) or one they know is gone, and
    # on each save.
    #: () -> void
    def refresh_files
      @ruby_list.clear
      Dir.glob(File.join(@root, "app/**/*.rb")).sort.each { |f| @ruby_list << rel(f) }
      Dir.glob(File.join(@root, "lib/**/*.rb")).sort.each { |f| @ruby_list << rel(f) }
      Dir.glob(File.join(@root, "config/initializers/**/*.rb")).sort.each { |f| @ruby_list << rel(f) }
      @ruby_list << "db/seeds.rb" if File.file?(File.join(@root, "db/seeds.rb"))
      @ruby_list << "app.rb" if single_file?
      @view_list.clear
      Dir.glob(File.join(@root, "app/views/**/*.erb")).sort.each { |f| @view_list << rel(f) }
      @listed = true
    end

    # A one-file app (examples/blog): its routes, models and controllers in app.rb.
    #: () -> bool
    def single_file?
      !File.exist?(File.join(@root, "config/routes.rb")) && File.exist?(File.join(@root, "app.rb"))
    end

    #: () -> Array[String]
    def view_files
      refresh_files unless @listed
      @view_list.dup
    end

    # Everything, from scratch.
    #: () -> void
    def load_all
      load_rusp_cached if @rusp_defs.empty?
      refresh_files
      @file_classes.clear
      @file_consts.clear
      @file_summaries.clear
      ruby_files.each { |f| read_ruby(f) }
      load_config_consts
      load_routes
      load_schema
      load_views
      load_locales
      derive
    end

    # What a change to one file can alter in other files' checks.
    SCOPE_FILE = "file"   # nothing: only the file's own checks
    SCOPE_VIEWS = "views" # what reads a controller's text: the templates and the routes file
    SCOPE_ALL = "all"     # the index changed: every file

    # A file changed (saved, created, deleted or edited in the editor): the
    # index takes what it says, and answers which other files' checks may
    # differ now (a SCOPE_ constant). Only the changed file is read again.
    #: (String) -> String
    def changed(rel)
      if rel == @routes_file
        load_routes
        return SCOPE_ALL unless rel == "app.rb"
      elsif rel.start_with?("db/")
        load_schema
        return SCOPE_ALL
      elsif rel.start_with?("config/locales/")
        load_locales
        return SCOPE_ALL
      end
      if rel.end_with?(".rb") && (rel.start_with?("app/") || rel.start_with?("lib/") || rel == "app.rb")
        refresh_files if @listed && @ruby_list.include?(rel) != File.file?(abs(rel))
        moved = true
        if File.file?(abs(rel)) || @texts.key?(rel)
          moved = read_ruby(rel)
        else
          @file_classes.delete(rel)
          @file_consts.delete(rel)
          @file_summaries.delete(rel)
        end
        keys = update_local_keys(rel)
        if rel == "app.rb"
          load_routes
          moved = true
        end
        derive if moved
        return SCOPE_ALL if moved || keys
        return controller_file?(rel) ? SCOPE_VIEWS : SCOPE_FILE
      elsif rel.start_with?("app/views/")
        listed = @views.values.any? { |v| v.file == rel } || @partials.values.any? { |v| v.file == rel } || @layouts.values.any? { |v| v.file == rel }
        there = File.file?(abs(rel)) || @texts.key?(rel)
        refresh_files if @listed && @view_list.include?(rel) != File.file?(abs(rel))
        if listed != there
          load_views
          derive
          return SCOPE_ALL
        end
        return update_local_keys(rel) ? SCOPE_ALL : SCOPE_FILE
      end
      SCOPE_ALL
    end

    # Reads a Ruby file into the index; true when what other files see of it
    # (its summary) changed.
    #: (String) -> bool
    def read_ruby(rel)
      lines = Text.lines(text(rel))
      classes = Outline.scan(rel, lines)
      consts = consts_of(lines)
      sum = summary_of(classes, consts, lines)
      return false if @file_summaries[rel] == sum && @file_classes.key?(rel)
      @file_summaries[rel] = sum
      @file_classes[rel] = classes
      @file_consts[rel] = consts
      true
    end

    # What other files' checks see of a Ruby file: its outline (classes,
    # methods, class-body calls, with their positions), the constants it
    # assigns and its table_name / abstract_class lines. An edit that keeps
    # it changes no other file's diagnostics, save what reads the text of a
    # controller (controller_file?).
    #: (Array[ClassInfo], Array[String], Array[String]) -> String
    def summary_of(classes, consts, lines)
      s = +""
      classes.each do |c|
        s << "C " << c.name << " < " << c.parent << (c.is_module ? " m " : " c ") << c.line.to_s << " " << c.col.to_s << " " << c.end_line.to_s << " " << c.indent.to_s << "\n"
        c.methods_list.each do |m|
          s << " D " << m.name << " " << m.line.to_s << " " << m.col.to_s << " " << m.end_line.to_s << " " << m.visibility << (m.singleton ? " s " : " i ")
          s << m.params << "|" << m.ivars.join(",") << "|" << m.calls.join(",") << "\n"
        end
        c.macros.each { |mc| s << " M " << mc.name << " " << mc.line.to_s << " " << mc.col.to_s << " " << mc.args_col.to_s << " " << mc.args << "\n" }
      end
      consts.each { |x| s << "K " << x << "\n" }
      lines.each { |l| s << "T " << l << "\n" if l.include?("self.") && l.match?(/self\.(table_name|abstract_class)\b/) }
      s
    end

    # Does the file define a controller, or a class or module in a
    # controller's chain (its ancestors and concerns)? The checks of
    # templates and of the routes read such a file's text.
    #: (String) -> bool
    def controller_file?(rel)
      return true if rel.start_with?("app/controllers/")
      list = @file_classes[rel]
      return false if list.nil? || list.empty?
      names = Text.strs
      list.each { |c| names << c.name }
      @controllers.each_key do |n|
        chain(n).each { |k| return true if names.include?(k.name) }
      end
      false
    end

    # The constants a file assigns (`NAME = ...`, `Name = Struct.new(...)`).
    #: (Array[String]) -> Array[String]
    def consts_of(lines)
      out = Text.strs
      lines.each_with_index do |l, i|
        next unless l.include?("=")
        if (m = l.match(/\A\s*(?:[A-Z]\w*::)*([A-Z]\w*)\s*(?:\|\|)?=(?![=~>])/))
          out << m[1].to_s + "\t" + i.to_s + "\t" + l.index(m[1].to_s).to_i.to_s
        end
      end
      out
    end

    # Constants assigned in config/ (initializers, environments).
    #: () -> void
    def load_config_consts
      Dir.glob(File.join(@root, "config/**/*.rb")).sort.each do |f|
        r = rel(f)
        @file_consts[r] = consts_of(Text.lines(text(r)))
      end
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
      @file_local_keys.clear
      (view_files + ruby_files).each { |f| @file_local_keys[f] = local_keys_of(text(f)) }
      merge_local_keys
    end

    # The keys a file's render, locals: and broadcast lines pass.
    #: (String) -> Array[String]
    def local_keys_of(text)
      out = Text.strs
      text.each_line do |line|
        next unless line.match?(/\brender\b|locals:|turbo_stream\.|broadcast_\w+|\bcomponent\b/)
        line.scan(/(?<![:\w])([a-z_]\w*):(?!:)/).each { |k| out << k[0].to_s unless out.include?(k[0].to_s) }
        line.scan(/\bas:\s*:(\w+)/).each { |k| out << k[0].to_s unless out.include?(k[0].to_s) }
      end
      out
    end

    # One file's keys read again; true when the app's set changed.
    #: (String) -> bool
    def update_local_keys(rel)
      keys = File.file?(abs(rel)) || @texts.key?(rel) ? local_keys_of(text(rel)) : Text.strs
      old = @file_local_keys[rel]
      return false if (old.nil? && keys.empty?) || old == keys
      @file_local_keys[rel] = keys
      before = Text.strs
      @local_keys.each_key { |k| before << k }
      merge_local_keys
      before.size != @local_keys.size || before.any? { |k| !@local_keys.key?(k) }
    end

    #: () -> void
    def merge_local_keys
      @local_keys.clear
      @file_local_keys.each_value { |list| list.each { |k| @local_keys[k] = true } }
    end

    #: () -> void
    def load_locales
      @locale_keys.clear
      (Dir.glob(File.join(@root, "config/locales/**/*.yml")) + Dir.glob(File.join(@root, "config/locales/**/*.yaml"))).sort.each do |f|
        Locales.read(text(rel(f)), rel(f), @locale_keys)
      end
    end

    # Rusp's own API (load_rusp) from the cache folder's rusp-api.txt when
    # that was written from the same framework files (their sizes and
    # times), else read from them and written there: reading a few thousand
    # lines instead of the framework's sources makes the server's first
    # diagnostics come several times sooner.
    #: () -> void
    def load_rusp_cached
      if @rusp_cache.empty?
        load_rusp
        return
      end
      path = File.join(@rusp_cache, "rusp-api.txt")
      stamp = rusp_stamp
      if File.file?(path)
        lines = File.read(path).split("\n")
        if !lines.empty? && lines[0] == stamp
          read_rusp_api(lines)
          return
        end
      end
      load_rusp
      write_rusp_api(path, stamp)
    end

    # The framework files load_rusp reads: names, sizes and times.
    #: () -> String
    def rusp_stamp
      s = +"rusp-api 1 #{@rusp_home}"
      Dir.glob(File.join(@rusp_home, "lib/rusp/**/*.rb")).sort.each do |f|
        s << ";" << f.delete_prefix(@rusp_home) << ":" << File.size(f).to_s << ":" << File.mtime(f).to_f.to_s
      end
      s
    end

    #: (String, String) -> void
    def write_rusp_api(path, stamp)
      out = +""
      out << stamp << "\n"
      @rusp_defs.each { |k, v| out << "D\t" << k << "\t" << v << "\n" }
      @rusp_singletons.each { |k, h| h.each_key { |m| out << "S\t" << k << "\t" << m << "\n" } }
      @rusp_instance.each { |k, h| h.each_key { |m| out << "I\t" << k << "\t" << m << "\n" } }
      @rusp_parents.each { |k, v| out << "P\t" << k << "\t" << v << "\n" }
      @rusp_mixins.each { |k, list| list.each { |v| out << "M\t" << k << "\t" << v << "\n" } }
      @rusp_consts.each_key { |k| out << "C\t" << k << "\n" }
      @rusp_aliases.each { |k, v| out << "A\t" << k << "\t" << v << "\n" }
      @rusp_ivars.each_key { |k| out << "V\t" << k << "\n" }
      @view_helpers.each { |n| out << "H\t" << n << "\n" }
      Dir.mkdir(@rusp_cache) unless Dir.exist?(@rusp_cache)
      tmp = path + ".tmp-" + (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1_000_000).to_i.to_s
      File.write(tmp, out)
      File.rename(tmp, path)
    rescue StandardError
      nil
    end

    #: (Array[String]) -> void
    def read_rusp_api(lines)
      lines.each_with_index do |l, i|
        next if i == 0
        parts = l.split("\t")
        k = parts[1].to_s
        v = parts[2].to_s
        case parts[0].to_s
        when "D" then @rusp_defs[k] = v
        when "S" then (@rusp_singletons[k] ||= { v => true })[v] = true
        when "I" then (@rusp_instance[k] ||= { v => true })[v] = true
        when "P" then @rusp_parents[k] = v
        when "M" then (@rusp_mixins[k] ||= Text.strs) << v
        when "C" then @rusp_consts[k] = true
        when "A" then @rusp_aliases[k] = v
        when "V" then @rusp_ivars[k] = true
        when "H" then @view_helpers << k
        end
      end
    end

    # Rusp's own methods (any class: the framework's controller, view helpers,
    # records, Kernel extensions) and the instance variables its controller
    # and views set: names an app may call or read without defining them.
    #: () -> void
    def load_rusp
      lib = File.join(@rusp_home, "lib/rusp")
      parents_as_written = { "" => "" }
      parents_as_written.delete("")
      Dir.glob(File.join(lib, "**/*.rb")).sort.each do |f|
        r = f.delete_prefix(@rusp_home + "/")
        view = r.start_with?("lib/rusp/view/") || r.start_with?("lib/rusp/controller/")
        # the open classes (name, column) and a `class << self` column, by indentation
        names = Text.strs
        cols = [0]
        cols.pop
        sing = -1
        File.read(f).each_line.with_index do |line, ln|
          s = line.lstrip
          ind = line.length - s.length
          c0 = s[0].to_s
          if (c0 == "c" || c0 == "m") && (m = s.match(/\A(class|module)\s+([A-Z][\w:]*)(?:\s*<\s*([A-Z][\w:]*))?/))
            w = m[2].to_s
            full = names.empty? || w.start_with?("::") ? w.delete_prefix("::") : names.last + "::" + w
            @rusp_consts[full] = true
            @rusp_consts[full.split("::").last.to_s] = true
            parents_as_written[full] = m[3].to_s + "\t" + (names.empty? ? "" : names.last) if !m[3].to_s.empty? && !parents_as_written.key?(full)
            unless s.match?(/;\s*end\s*\z/)
              names << full
              cols << ind
            end
          elsif c0 == "c" && s.match?(/\Aclass\s*<<\s*self\b/)
            sing = ind
          elsif c0 == "e" && s.match?(/\Aend\b/)
            if sing == ind
              sing = -1
            elsif !cols.empty? && cols.last == ind
              cols.pop
              names.pop
            end
          elsif (c0 == "i" || c0 == "e") && !names.empty? && (m = s.match(/\A(include|extend)\s+([A-Z][\w:]*)\s*\z/))
            (@rusp_mixins[names.last] ||= Text.strs) << m[1].to_s + " " + m[2].to_s
          elsif c0.match?(/[A-Z]/) && (m = s.match(/\A([A-Z]\w*)\s*=[^=~]/))
            @rusp_consts[m[1].to_s] = true
            @rusp_consts[names.last + "::" + m[1].to_s] = true unless names.empty?
            if !names.empty? && (a = s.match(/\A[A-Z]\w*\s*=\s*(Rusp::[A-Z][\w:]*)\s*\z/))
              @rusp_aliases[names.last + "::" + m[1].to_s] = a[1].to_s
            end
          end
          if (m = line.match(/\A\s*def\s+(self\.)?([a-z_]\w*[?!=]?|\[\]=?|==|<=>)/))
            n = m[2].to_s
            unless @rusp_defs.key?(n)
              @rusp_defs[n] = r + ":" + ln.to_s + ":" + line.index(n).to_i.to_s
            end
            unless names.empty?
              table = !m[1].to_s.empty? || sing >= 0 ? @rusp_singletons : @rusp_instance
              (table[names.last] ||= { n => true })[n] = true
            end
          elsif (m = line.match(/\A\s*attr_(reader|accessor|writer)\s+(.*)\z/))
            m[2].to_s.scan(/:(\w+)/).each do |x|
              n = x[0].to_s
              @rusp_defs[n] = r + ":" + ln.to_s + ":0" unless @rusp_defs.key?(n)
              next if names.empty?
              table = sing >= 0 ? @rusp_singletons : @rusp_instance
              h = (table[names.last] ||= { n => true })
              h[n] = true unless m[1].to_s == "writer"
              h[n + "="] = true unless m[1].to_s == "reader"
            end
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
      # superclasses as written, resolved in the namespace they were written in
      parents_as_written.each do |full, v|
        w = v.split("\t")[0].to_s
        ns = v.split("\t")[1].to_s
        resolved = w
        while !ns.empty?
          if @rusp_consts.key?(ns + "::" + w) && (@rusp_singletons.key?(ns + "::" + w) || @rusp_instance.key?(ns + "::" + w))
            resolved = ns + "::" + w
            break
          end
          i = ns.rindex("::")
          ns = i ? ns[0, i].to_s : ""
        end
        @rusp_parents[full] = resolved
      end
    end

    # ---- what the files say, together -----------------------------------------

    #: () -> void
    def derive
      @classes.clear
      @api_cache.clear
      @app_consts.clear
      @file_consts.each do |file, list|
        list.each do |e|
          parts = e.split("\t")
          @app_consts[parts[0].to_s] = file + ":" + parts[1].to_s + ":" + parts[2].to_s unless @app_consts.key?(parts[0].to_s)
        end
      end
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

    # The credentials' paths and kinds ("aws" => "map", "aws.key" => "str")
    # as the last build read them (tmp/rusp/credentials_keys.txt); empty when
    # there is no such file.
    #: () -> Hash[String, String]
    def credential_kinds
      out = { "" => "" }
      out.delete("")
      p = File.join(@root, "tmp/rusp/credentials_keys.txt")
      return out unless File.file?(p)
      File.read(p).each_line do |l|
        parts = l.strip.split(" ")
        out[parts[0].to_s] = parts[1].to_s unless parts.empty?
      end
      out
    end

    # The keys under a credentials path ("" for the top).
    #: (String) -> Array[String]
    def credential_children(prefix)
      out = Text.strs
      credential_kinds.each_key do |k|
        rest = prefix.empty? ? k : (k.start_with?(prefix + ".") ? k[prefix.length + 1, k.length - prefix.length - 1].to_s : "")
        next if rest.empty? || rest.include?(".")
        out << rest
      end
      out
    end

    # Does a gem of the app's Gemfile define a method of that name? A gem
    # may reopen a Rusp class (inertia_rails adds inertia_errors to every
    # controller): a call to it is not an unknown one. The gems are looked
    # for among Rusp's own (gems/) and in RUSP_GEM_PATH's installed gems.
    #: (String) -> bool
    def gem_method?(n)
      read_gem_defs unless @gem_defs_read
      @gem_defs.key?(n)
    end

    #: () -> void
    def read_gem_defs
      @gem_defs_read = true
      gemfile = File.join(@root, "Gemfile")
      return unless File.file?(gemfile)
      roots = Text.strs
      ENV["RUSP_GEM_PATH"].to_s.split(ENV["RUSP_GEM_PATH"].to_s.include?(";") ? ";" : ":").each { |d| roots << d unless d.empty? }
      File.read(gemfile).each_line do |l|
        m = l.match(/\A\s*gem\s+["']([\w.-]+)["']/)
        next if m.nil?
        name = m[1].to_s
        dirs = Text.strs
        own = File.join(@rusp_home, "gems", name)
        dirs << own if Dir.exist?(own)
        roots.each { |r| Dir.glob(File.join(r, "gems", name + "-[0-9]*", "lib")).each { |d| dirs << d } }
        dirs.each do |d|
          Dir.glob(File.join(d, "**/*.rb")).each do |f|
            File.read(f).scan(/^\s*def\s+(?:self\.)?([a-z_]\w*[?!=]?)/).each { |x| @gem_defs[x[0].to_s] = true }
          end
        end
      end
    rescue StandardError
      nil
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
          mi.defs << n[0] + "_class" << n[0] + "_name"
          mi.class_defs << n[0] + "_types"
          Text.literal_names(kwarg_raw(args, "types")).each do |t|
            sn = Text.underscore(t.split("::").last.to_s)
            mi.defs << sn << sn + "?" << sn + "_id"
            mi.class_defs << Text.pluralize(sn)
          end
        end
      elsif mc.name == "include" || mc.name == "extend"
        mi.rusp_modules = true if mc.args.include?("Rusp::")
      elsif mc.name == "has_secure_password"
        n = Text.literal_names(first)
        base = n.empty? ? "password" : n[0]
        mi.attrs << base
        mi.attrs << base + "_confirmation"
        mi.attrs << base + "_challenge"
        mi.defs << "authenticate_" + base << base + "_salt"
        if base == "password"
          mi.defs << "authenticate" << "password_reset_token"
          mi.class_defs << "find_by_password_reset_token" << "find_by_password_reset_token!"
        end
      elsif mc.name == "has_secure_token"
        n = Text.literal_names(first)
        mi.attrs << (n.empty? ? "token" : n[0])
        mi.defs << "regenerate_" + (n.empty? ? "token" : n[0])
      elsif mc.name == "soft_deletes"
        %w[with_deleted only_deleted with_trashed only_trashed restore_all].each { |k| mi.class_defs << k }
        mi.rusp_mixins << "Rusp::SoftDeletes"
      elsif mc.name == "store"
        mc.args.scan(/accessors:\s*\[([^\]]*)\]/).each { |x| x[0].to_s.scan(/:(\w+)/).each { |y| mi.attrs << y[0].to_s } }
      elsif mc.name == "enum"
        n = Text.literal_names(first)
        mi.attrs << n[0] unless n.empty?
        mc.args.scan(/(\w+):\s*\d+/).each { |x| mi.defs << x[0].to_s + "?" }
        mc.args.scan(/([a-z_]\w*)/).each { |x| mi.enum_words << x[0].to_s if x[0].to_s.length > 1 }
        n.each { |w| mi.class_defs << (w.end_with?("us") || w.end_with?("ss") ? w + "es" : Text.pluralize(w)) }
      elsif mc.name == "scope"
        n = Text.literal_names(first)
        mi.class_defs << n[0] unless n.empty?
      else
        gem_macro_defs(mc.name, mi)
      end
    end

    # A model macro a gem declares (`macro NAME FILE` in its
    # integration.rusp): the methods FILE defines, since the build puts its
    # lines in the class in the macro's place.
    #: (String, RuspLsp::ModelInfo) -> void
    def gem_macro_defs(name, mi)
      file = gem_macro_file(name)
      return if file.empty?
      File.read(file).each_line do |l|
        if (m = l.match(/\Adef self\.([a-z_]\w*[?!=]?)/))
          mi.class_defs << m[1].to_s
        elsif (m = l.match(/\Adef ([a-z_]\w*[?!=]?)/))
          mi.defs << m[1].to_s
        elsif (m = l.match(/\Ahas_many :(\w+)/))
          mi.defs << m[1].to_s
        end
      end
    end

    # The file of the gem macro NAME ("" when no gem declares one).
    #: (String) -> String
    def gem_macro_file(name)
      found = ""
      Dir.glob(File.join(@rusp_home, "gems/*/integration.rusp")).sort.each do |f|
        File.read(f).each_line do |l|
          m = l.match(/\Amacro\s+(\w+)\s+(\S+)/)
          found = File.join(File.dirname(f), m[2].to_s) if found.empty? && m && m[1].to_s == name
        end
      end
      found
    end

    # A keyword argument's value as written ("" when absent).
    #: (Array[String], String) -> String
    def kwarg_raw(args, k)
      args.each do |a|
        m = a.match(/\A(\w+):\s*(.*)\z/m)
        return m[2].to_s if !m.nil? && m[1].to_s == k
      end
      ""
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

    # ---- what a class answers (undefined-method checks) ------------------------------

    # A Rusp class or module's methods (its own, its superclass's and its
    # mixins'): the class methods when singleton, else the instance methods.
    #: (String, bool, Hash[String, bool], Integer) -> void
    def rusp_api(name, singleton, out, depth)
      return if depth > 12
      n = @rusp_aliases[name] || name
      table = singleton ? @rusp_singletons : @rusp_instance
      t = table[n]
      t.each_key { |k| out[k] = true } unless t.nil?
      (@rusp_mixins[n] || Text.strs).each do |mx|
        kind = mx.split(" ")[0].to_s
        mod = resolve_rusp(mx.split(" ")[1].to_s, n)
        if singleton
          rusp_api(mod, false, out, depth + 1) if kind == "extend"
          rusp_api(mod, true, out, depth + 1) if kind == "include" # (a `self.included` hook may add class methods)
        elsif kind == "include"
          rusp_api(mod, false, out, depth + 1)
        end
      end
      p = @rusp_parents[n]
      rusp_api(p, singleton, out, depth + 1) unless p.nil? || p.empty?
    end

    # A constant written in a Rusp class or module, resolved against its namespaces.
    #: (String, String) -> String
    def resolve_rusp(name, scope)
      s = scope
      while !s.empty?
        full = s + "::" + name
        return full if @rusp_singletons.key?(full) || @rusp_instance.key?(full) || @rusp_aliases.key?(full)
        i = s.rindex("::")
        s = i ? s[0, i].to_s : ""
      end
      name
    end

    # Is name a Rusp class or module whose methods the index knows?
    #: (String) -> bool
    def rusp_class?(name)
      n = @rusp_aliases[name] || name
      @rusp_singletons.key?(n) || @rusp_instance.key?(n) || @rusp_parents.key?(n)
    end

    # The class methods an app class or module answers; empty when the index
    # can't tell (a superclass or mixin from a gem, a reopened core class).
    #: (String) -> Hash[String, bool]
    def class_api(name)
      key = "c:" + name
      cached = @api_cache[key]
      return cached unless cached.nil?
      h = build_api(name, true)
      @api_cache[key] = h
      h
    end

    # The instance methods a model's records answer (empty: can't tell).
    #: (String) -> Hash[String, bool]
    def instance_api(name)
      key = "i:" + name
      cached = @api_cache[key]
      return cached unless cached.nil?
      h = build_api(name, false)
      @api_cache[key] = h
      h
    end

    #: (String, bool) -> Hash[String, bool]
    def build_api(name, singleton)
      out = { "" => true }
      out.delete("")
      unknown = out.dup
      list = @classes[name]
      return unknown if list.nil? || list.empty?
      return unknown if Calls::CORE_CONSTS.include?(name) || rusp_class?(name) || @rusp_consts.key?(name)
      target = list[0]
      both = false # a mailer-like class: its instance methods are called on the class
      all_methods = target.is_module && singleton && module_function?(name)
      ancestors = chain(name)
      ancestors.each do |c|
        mixin = c.is_module && c.name != name
        rusp_api(c.name, singleton, out, 0) if rusp_class?(c.name) # (an app that reopens a Rusp class: Rusp's methods too)
        c.methods_list.each do |m|
          out[m.name] = true if mixin || all_methods || m.singleton == singleton
        end
        c.macros.each do |mc|
          if %w[attr_accessor attr_reader attr_writer cattr_accessor cattr_reader cattr_writer mattr_accessor mattr_reader mattr_writer class_attribute thread_mattr_accessor delegate].include?(mc.name)
            mc.args.sub(/\b(to|default|instance_writer|instance_reader|instance_accessor|prefix|allow_nil):.*\z/, "").scan(/:(\w+[?!]?)/).each do |x|
              out[x[0].to_s] = true
              out[x[0].to_s + "="] = true
            end
          end
          if %w[ffi_func attach_function alias_method define_method].include?(mc.name) # (a C function, an alias, a method made at load)
            fn = mc.args[/\A\s*\(?\s*:(\w+[?!=]?)/, 1].to_s
            out[fn] = true unless fn.empty?
          end
          if mc.name == "include" || mc.name == "extend" || mc.name == "prepend"
            mc.args.scan(/([A-Z][\w:]*)/).each do |x|
              mod = resolve_const(x[0].to_s, c.name)
              next if @classes.key?(mod) # an app module: in the chain already
              return unknown unless rusp_class?(mod) || mod == "Comparable" || mod == "Enumerable" || mod == "Singleton"
              rusp_api(mod, mc.name == "extend" ? false : singleton, out, 0)
              rusp_api(mod, true, out, 0) if singleton && mc.name != "extend"
            end
          end
        end
        next if c.is_module || c.parent.empty?
        p = resolve_const(c.parent, c.name)
        next if @classes.key?(p)
        # the superclass the app doesn't define: Rusp's, Ruby's, or a gem's
        if p == "Rusp::Model"
          return unknown
        elsif RECORD_BASES.include?(p) || rusp_class?(p)
          base = RECORD_BASES.include?(p) ? "Rusp::Record" : p
          rusp_api(base, singleton, out, 0)
          if singleton && base != "Rusp::Record" && !(@rusp_aliases[base] || base).end_with?("Job")
            both = true
            rusp_api(base, false, out, 0)
          end
        elsif p == "Object" || p == "BasicObject" || p.end_with?("Error") || p.end_with?("Exception")
          out["exception"] = true
        else
          return unknown
        end
      end
      if both
        ancestors.each { |c| c.methods_list.each { |m| out[m.name] = true } }
      end
      m = @models[name]
      unless m.nil?
        if singleton
          m.class_defs.each { |k| out[k] = true }
          m.assocs.each { |a| out[a.name + "_types"] = true if a.polymorphic }
        else
          schema.column_names(m.table).each { |k| out[k] = true; out[k + "="] = true; out[k + "?"] = true }
          m.attrs.each { |k| out[k] = true; out[k + "="] = true; out[k + "?"] = true }
          m.defs.each { |k| out[k] = true }
          m.assocs.each { |a| out[a.name] = true; out[a.name + "="] = true }
          m.rusp_mixins.each { |x| rusp_api(x, false, out, 0) }
        end
      end
      (singleton ? Calls::CLASS_BASICS : Calls::OBJECT_BASICS).each { |k| out[k] = true }
      Checks::KERNEL.each { |k| out[k] = true }
      rusp_api("Object", false, out, 0)
      rusp_api("Kernel", false, out, 0)
      out
    end

    # A module whose methods are all callable on it (`module_function`, `extend self`).
    #: (String) -> bool
    def module_function?(name)
      (@classes[name] || [ClassInfo.new("", "", true, "", 0, 0)].first(0)).each do |c|
        c.macros.each do |mc|
          return true if mc.name == "module_function" || (mc.name == "extend" && mc.args.strip == "self")
        end
      end
      false
    end

    # A record's derived method (title_changed?, saved_change_to_title?,
    # build_author, comment_ids...) of a column, attribute or association.
    #: (String, String) -> bool
    def derived_record_method?(model, n)
      m = @models[model]
      return false if m.nil?
      bases = Text.strs
      %w[saved_change_to_ will_save_change_to_ restore_ clear_ reset_ build_ create_ reload_ regenerate_ authenticate_].each do |pre|
        bases << n.delete_prefix(pre).delete_suffix("!").delete_suffix("?") if n.start_with?(pre)
      end
      %w[_changed? _was _change _before_last_save _previously_changed? _previously_was _in_database _will_change! _before_type_cast
         _came_from_user? _for_database _ids _ids= _attributes= _attachment _attachments _blob _blobs _type _id].each do |suf|
        bases << n.delete_suffix(suf) if n.end_with?(suf)
      end
      cols = schema.column_names(m.table)
      bases.each do |b|
        next if b.empty?
        return true if cols.include?(b) || m.attrs.include?(b) || !m.assoc(b).nil? || !m.assoc(Text.pluralize(b)).nil?
      end
      m.enum_words.each { |w| return true if n.include?(w) }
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
