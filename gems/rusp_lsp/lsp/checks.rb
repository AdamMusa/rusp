# The checks only Rusp can make, from the index and one file's text: what
# names a view, a route, a column, a model, a method, a layout or a locale
# key that the app doesn't have. Pure and fast: they run on every keystroke.
module RuspLsp
  # One edit of a quick fix: text in place of a range of a file (file "":
  # the diagnostic's own; an empty range inserts).
  class FixEdit
    attr_accessor :file #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :end_line #: Integer
    attr_accessor :end_col #: Integer
    attr_accessor :text #: String

    #: (String, Integer, Integer, Integer, Integer, String) -> void
    def initialize(file, line, col, end_line, end_col, text)
      @file = file
      @line = line
      @col = col
      @end_line = end_line
      @end_col = end_col
      @text = text
    end
  end

  # A quick fix: a file it creates (with its text), and edits.
  class Fix
    attr_accessor :title #: String
    attr_accessor :create_file #: String
    attr_accessor :create_text #: String
    attr_accessor :edits #: Array[FixEdit]

    #: (String) -> void
    def initialize(title)
      @title = title
      @create_file = ""
      @create_text = ""
      @edits = [FixEdit.new("", 0, 0, 0, 0, "")]
      @edits.pop
    end

    # A file to create, with its text.
    #: (String, String) -> Fix
    def creating(file, text)
      @create_file = file
      @create_text = text
      self
    end

    # An edit (file "": the diagnostic's own).
    #: (String, Integer, Integer, Integer, Integer, String) -> Fix
    def editing(file, line, col, end_line, end_col, text)
      @edits << FixEdit.new(file, line, col, end_line, end_col, text)
      self
    end
  end

  class Diag
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :end_line #: Integer
    attr_accessor :end_col #: Integer
    attr_accessor :severity #: Integer
    attr_accessor :message #: String
    attr_accessor :code #: String
    attr_accessor :source #: String
    attr_accessor :fix_title #: String
    attr_accessor :fix_text #: String
    attr_accessor :fix_file #: String
    attr_accessor :fix_file_text #: String
    attr_accessor :fix_edit_file #: String
    attr_accessor :fix_edit_line #: Integer
    attr_accessor :fix_edit_text #: String
    attr_accessor :tags #: Array[Integer]
    attr_accessor :fixes #: Array[Fix]

    ERROR = 1
    WARNING = 2
    INFO = 3
    HINT = 4
    # DiagnosticTag: editors fade unnecessary code and strike deprecated code through
    UNNECESSARY = 1
    DEPRECATED = 2

    #: (Integer, Integer, Integer, Integer, Integer, String, String) -> void
    def initialize(line, col, end_line, end_col, severity, message, code)
      @line = line
      @col = col
      @end_line = end_line
      @end_col = end_col
      @severity = severity
      @message = message
      @code = code
      @source = "rusp"
      @fix_title = ""
      @fix_text = ""
      @fix_file = ""
      @fix_file_text = ""
      @fix_edit_file = ""
      @fix_edit_line = -1
      @fix_edit_text = ""
      @tags = [0]
      @tags.pop
      @fixes = [Fix.new("")]
      @fixes.pop
    end

    # The quick fix (it replaces the one set before; `also` adds others).
    #: (Fix) -> Diag
    def fix(f)
      @fixes.clear
      @fixes << f
      self
    end

    # Another quick fix, offered after the first.
    #: (Fix) -> Diag
    def also(f)
      @fixes << f
      self
    end

    # A file to create with this text (a view from the generator's template).
    #: (String, String, String) -> Diag
    def create_with(title, file, text)
      @fix_title = title
      @fix_file = file
      @fix_file_text = text
      fix(Fix.new(title).creating(file, text))
    end

    # Text to insert at the start of a line of another file (an action stub).
    #: (String, String, Integer, String) -> Diag
    def insert_into(title, file, line, text)
      @fix_title = title
      @fix_edit_file = file
      @fix_edit_line = line
      @fix_edit_text = text
      fix(Fix.new(title).editing(file, line, 0, line, 0, text))
    end

    #: (Integer) -> Diag
    def tag(t)
      @tags << t unless @tags.include?(t)
      self
    end

    # A replacement of the diagnostic's range ("did you mean").
    #: (String, String) -> Diag
    def replace_with(title, text)
      @fix_title = title
      @fix_text = text
      fix(Fix.new(title).editing("", @line, @col, @end_line, @end_col, text))
    end

    # A file to create (a missing view, partial or layout).
    #: (String, String) -> Diag
    def create(title, file)
      @fix_title = title
      @fix_file = file
      fix(Fix.new(title).creating(file, ""))
    end
  end

  module Checks
    KERNEL = %w[puts print p pp format sprintf printf raise fail loop lambda proc rand srand sleep require require_relative
                catch throw block_given? binding caller exit abort at_exit freeze frozen? Integer Float String Array Hash
                Rational Complex gets warn system spawn fork trap open select sprintf method methods respond_to? send
                public_send instance_variable_get instance_variable_set is_a? kind_of? instance_of? nil? tap then dup clone
                yield_self itself object_id hash class inspect to_s to_a to_h display autoload defined? __method__ __dir__
                fixme block local_variables attr_reader attr_writer attr_accessor include extend prepend private public
                protected module_function define_method alias_method new allocate initialize super].freeze
    KEYWORDS = %w[if unless else elsif end do while until for in and or not then case when begin rescue ensure return
                  yield self nil true false def class module super next break redo retry defined? alias undef
                  __o __content locals local_assigns __FILE__ __LINE__ __method__ BEGIN END].freeze
    RENDER_OPTIONS = %w[partial collection locals object as layout status content_type json html plain body location
                        spacer_template formats template cached target targets method inline js xml turbo_stream].freeze
    ATTRIBUTE_KEY_CALLS = %w[where not rewhere find_by find_by! find_or_create_by find_or_create_by! find_or_initialize_by
                             create_or_find_by create_or_find_by! exists? new create create! build update_all].freeze
    COLUMN_CALLS = %w[order reorder pluck pick group maximum minimum sum average in_order_of].freeze
    CHAIN_STOPS = %w[joins includes left_joins left_outer_joins eager_load preload from merge unscope extending select
                     group_by map each find_each find_in_batches sort_by to_a].freeze
    VALIDATES = %w[validates validates_presence_of validates_uniqueness_of validates_length_of validates_format_of
                   validates_numericality_of validates_inclusion_of validates_exclusion_of validates_acceptance_of
                   validates_confirmation_of validates_associated validates_absence_of validates_comparison_of].freeze
    MODEL_CALLBACKS = %w[validate before_validation after_validation before_save after_save around_save before_create
                         after_create around_create before_update after_update around_update before_destroy after_destroy
                         around_destroy after_commit after_create_commit after_update_commit after_destroy_commit
                         after_save_commit after_rollback after_initialize after_find after_touch].freeze
    CONTROLLER_CALLBACKS = %w[before_action after_action around_action prepend_before_action append_before_action
                              prepend_after_action append_after_action prepend_around_action append_around_action
                              skip_before_action skip_after_action skip_around_action].freeze
    LOCALE_BUILTIN = %w[date. time. datetime. number. errors. activerecord. activemodel. helpers. support.].freeze

    # Every diagnostic for one file (rel: its path in the app).
    #: (AppIndex, String, String) -> Array[Diag]
    def self.run(index, rel, text)
      out = [Diag.new(0, 0, 0, 0, 0, "", "")]
      out.pop
      lines = Text.lines(text)
      unless rel.end_with?(".erb") || rel.end_with?(".rb") || rel.end_with?(".jbuilder")
        FileChecks.run(index, rel, text, out) # (YAML, scripts, stylesheets: lsp/files.rb)
        return out
      end
      if rel.end_with?(".erb")
        return out unless rel.start_with?("app/views/")
        spans = Spans.erb(lines)
        FileChecks.view_refs(index, rel, spans, text, out) # (images and Stimulus controllers it loads)
        FileChecks.credential_reads(index, spans, out)
        locals = template_locals(index, rel, spans, text)
        view_renders(index, rel, spans, out)
        route_helpers(index, spans, locals, out)
        locale_keys(index, rel, spans, out)
        column_refs(index, spans, "", out)
        view_ivars(index, rel, spans, out)
        unknown_helpers(index, rel, spans, locals, out)
        Calls.run(index, rel, spans, [ClassInfo.new("", "", true, "", 0, 0)].first(0), out)
        return out
      end
      jbuilder = rel.end_with?(".jbuilder") && rel.start_with?("app/views/")
      return out unless rel.end_with?(".rb") || jbuilder
      routes_checks(index, out) if rel == index.routes_file
      FileChecks.importmap(index, text, out) if rel == "config/importmap.rb"
      app = (rel.start_with?("app/") && !jbuilder) || rel == "app.rb"
      # lib/, config/ (the routes, the application, environments,
      # initializers, the import map), the migrations, the seeds, the tests
      # and jbuilder views: the calls they make (Post.ne, an unknown
      # constant, a removed API), not the model or controller checks
      return out unless app || jbuilder || rel.start_with?("lib/") || rel.start_with?("config/") || rel.start_with?("db/") || rel.start_with?("test/")
      spans = Spans.ruby(lines)
      classes = Outline.scan(rel, lines)
      FileChecks.credential_reads(index, spans, out)
      unless app
        Calls.run(index, rel, spans, classes, out)
        return merge_deprecated(out)
      end
      locals = file_locals(text)
      controller_renders(index, rel, classes, spans, out)
      route_helpers(index, spans, locals, out) unless rel == index.routes_file && rel != "app.rb"
      locale_keys(index, rel, spans, out)
      classes.each do |c|
        if index.models.key?(c.name)
          model_checks(index, c, spans, out)
        elsif index.controllers.key?(c.name) || (c.is_module && rel.start_with?("app/controllers/"))
          controller_checks(index, c, out)
        end
      end
      column_refs(index, spans, rel, out)
      Calls.run(index, rel, spans, classes, out)
      merge_deprecated(out)
    end

    # A removed API the app still calls is an error that will fail (undefined
    # method) and a deprecation: one diagnostic, the error, struck through,
    # with the replacement as its fix.
    #: (Array[Diag]) -> Array[Diag]
    def self.merge_deprecated(out)
      deps = out.select { |d| d.code == "rusp/deprecated" }
      return out if deps.empty?
      keep = out.first(0)
      out.each do |d|
        dep = d.code == "rusp/undefined-method" ? deps.find { |x| x.line == d.line && x.col == d.col } : nil
        unless dep.nil?
          d.message = d.message.sub(/; did you mean .*\z/, "") + " (" + dep.message + ")"
          d.replace_with(dep.fix_title, dep.fix_text) unless dep.fix_title.empty?
          d.tag(Diag::DEPRECATED)
        end
        keep << d
      end
      keep.reject { |d| d.code == "rusp/deprecated" && keep.any? { |x| x.code == "rusp/undefined-method" && x.line == d.line && x.col == d.col } }
    end

    # ---- shared ------------------------------------------------------------------

    #: (Span, Integer, Integer, Integer, String, String) -> Diag
    def self.at(span, from, to, severity, message, code)
      Diag.new(span.line, span.col + from, span.line, span.col + to, severity, message, code)
    end

    # The names a file assigns or takes as parameters (local variables).
    #: (String) -> Hash[String, bool]
    def self.file_locals(text)
      out = { "" => true }
      out.delete("")
      Text.blank_strings(text).each_line do |b|
        if b.include?("=")
          b.scan(/(?<![\w.@$:])([a-z_]\w*)\s*(?:\|\||&&|[-+*\/])?=(?![=~>])/).each { |x| out[x[0].to_s] = true }
          b.scan(/\brescue\b[^=]*=>\s*([a-z_]\w*)/).each { |x| out[x[0].to_s] = true } if b.include?("rescue")
        end
        if b.include?("|")
          b.scan(/\|([^|]*)\|/).each { |x| x[0].to_s.scan(/([a-z_]\w*)/).each { |y| out[y[0].to_s] = true } }
        end
        if b.include?("def ")
          if (m = b.match(/\bdef\s+(?:self\.)?[\w?!=]+\s*\(([^)]*)\)/)) || (m = b.match(/\bdef\s+(?:self\.)?[\w?!=]+\s+([a-z_].*)$/))
            m[1].to_s.scan(/([a-z_]\w*)/).each { |y| out[y[0].to_s] = true }
          end
        end
        if b.include?("->")
          b.scan(/->\s*\(([^)]*)\)/).each { |x| x[0].to_s.scan(/([a-z_]\w*)/).each { |y| out[y[0].to_s] = true } }
        end
        if b.include?("for ")
          b.scan(/\bfor\s+([a-z_]\w*)\s+in\b/).each { |x| out[x[0].to_s] = true }
        end
      end
      out
    end

    # A template's locals: what it assigns, its block parameters and, in a
    # partial, every key a render passes (the build gives partials those).
    #: (AppIndex, String, Array[Span], String) -> Hash[String, bool]
    def self.template_locals(index, rel, spans, text)
      out = { "" => true }
      out.delete("")
      code = spans.map { |s| s.code }.join("\n")
      file_locals(code).each_key { |k| out[k] = true }
      base = File.basename(rel).sub(/\..*\z/, "")
      if base.start_with?("_")
        nm = base[1..].to_s
        out[nm] = true
        out[nm + "_counter"] = true
        index.local_keys.each_key { |k| out[k] = true; out[k + "_counter"] = true }
        if (m = text.match(/<%#\s*locals:\s*\((.*?)\)\s*-?%>/m))
          m[1].to_s.split(",").each { |part| k = part.split(":")[0].to_s.strip; out[k] = true unless k.empty? }
        end
      end
      out
    end

    # The literal in s at i (a "string", 'string' or :symbol): [start, end, text], or [].
    #: (String, Integer) -> Array[String]
    def self.literal_at(s, i)
      j = i
      j += 1 while j < s.length && s[j] == " "
      c = s[j].to_s
      if c == "\"" || c == "'"
        k = s.index(c, j + 1)
        return Text.strs if k.nil?
        body = s[j + 1, k - j - 1].to_s
        return Text.strs if body.include?("\#{")
        out = Text.strs
        out << (j + 1).to_s << k.to_s << body
        return out
      elsif c == ":" && s[j + 1].to_s.match?(/[a-z_]/)
        k = j + 1
        k += 1 while k < s.length && Text.word_char?(s[k].to_s)
        k += 1 if k < s.length && (s[k] == "?" || s[k] == "!")
        out = Text.strs
        out << (j + 1).to_s << k.to_s << s[j + 1, k - j - 1].to_s
        return out
      end
      Text.strs
    end

    LAYOUT_STUB = "<!DOCTYPE html>\n<html>\n  <head>\n    <title><%= content_for(:title) || \"App\" %></title>\n    <%= csrf_meta_tags %>\n  </head>\n  <body>\n    <%= yield %>\n  </body>\n</html>\n"

    # What `rusp generate controller` writes into a new view (a partial: a comment).
    #: (String) -> String
    def self.view_stub(file)
      RuspStubs.view(file)
    end

    # ---- render --------------------------------------------------------------------

    # `render` calls in a template: partials (and layout:).
    #: (AppIndex, String, Array[Span], Array[Diag]) -> void
    def self.view_renders(index, rel, spans, out)
      dir = File.dirname(rel.delete_prefix("app/views/"))
      shared = File.basename(rel).start_with?("_") || dir == "layouts"
      spans.each do |sp|
        each_render(sp) do |kind, from, to, name|
          next if kind == "template"
          # (a template's `render layout: "x" do` wraps its block in the partial _x)
          key = index.partial_key(name, dir)
          next if index.partial?(key)
          next if shared && !name.include?("/") && any_partial_named?(index, name)
          file = partial_file(key)
          out << at(sp, from, to, Diag::WARNING, "missing partial #{key}: #{file} doesn't exist", "rusp/missing-partial")
                 .create_with("Create partial #{file}", file, view_stub(file))
        end
      end
    end

    #: (AppIndex, String) -> bool
    def self.any_partial_named?(index, name)
      index.partials.each_key { |k| return true if k == name || k.end_with?("/" + name) }
      false
    end

    #: (String) -> String
    def self.partial_file(key)
      d = File.dirname(key)
      "app/views/" + (d == "." ? "" : d + "/") + "_" + File.basename(key) + ".html.erb"
    end

    #: (AppIndex, Span, Integer, Integer, String, Array[Diag]) -> void
    def self.check_layout(index, sp, from, to, name, out)
      return if index.layouts.key?(name)
      file = "app/views/layouts/#{name}.html.erb"
      d = at(sp, from, to, Diag::WARNING, "missing layout #{name}: #{file} doesn't exist", "rusp/missing-layout")
      close = Text.closest(name, index.layouts.keys)
      out << (close.empty? ? d.create_with("Create layout #{file}", file, LAYOUT_STUB) : d.replace_with("Use layout \"#{close}\"", close))
    end

    # Yields (kind, from, to, name) per literal a `render` on the span names:
    # kind "first" (its first argument, a String or Symbol), "partial",
    # "template" or "layout".
    #: (Span) { (String, Integer, Integer, String) -> void } -> void
    def self.each_render(sp)
      b = sp.blank
      pos = 0
      while (i = b.index(/(?<![\w.:@])render\b/, pos))
        pos = i + 6
        rest_at = pos
        rest_at += 1 while rest_at < b.length && (b[rest_at] == " " || b[rest_at] == "(")
        lit = literal_at(sp.code, rest_at)
        has_kw = false
        if !lit.empty?
          kw_part = sp.code[lit[1].to_i + 1, sp.code.length].to_s
          has_kw = kw_part.match?(/\A["']?\s*,\s*(?!(status|layout|content_type|formats|location):)\w+:/)
          yield(has_kw && sp.code[rest_at] != ":" ? "partial" : "first", lit[0].to_i, lit[1].to_i, lit[2])
        end
        seg = b[rest_at, b.length - rest_at].to_s
        %w[partial template layout].each do |k|
          m = seg.match(/(?<![\w])#{k}:\s*/)
          next if m.nil?
          at_i = rest_at + m.begin(0).to_i + m[0].to_s.length
          l2 = literal_at(sp.code, at_i)
          yield(k, l2[0].to_i, l2[1].to_i, l2[2]) unless l2.empty?
        end
      end
    end

    # `render` in controllers (templates of the controller's folder), helpers
    # and components (partials); `layout` declarations are checked with the
    # controller.
    #: (AppIndex, String, Array[ClassInfo], Array[Span], Array[Diag]) -> void
    def self.controller_renders(index, rel, classes, spans, out)
      spans.each do |sp|
        next unless sp.blank.include?("render")
        cls = enclosing(classes, sp.line)
        cpath = ""
        cpath = Text.underscore(cls.name.delete_suffix("Controller")) if !cls.nil? && cls.name.end_with?("Controller")
        each_render(sp) do |kind, from, to, name|
          if kind == "layout"
            check_layout(index, sp, from, to, name, out)
          elsif kind == "partial" || (kind == "first" && cpath.empty?)
            next if cpath.empty? && !name.include?("/") && any_partial_named?(index, name)
            key = index.partial_key(name, cpath)
            next if index.partial?(key)
            file = partial_file(key)
            out << at(sp, from, to, Diag::WARNING, "missing partial #{key}: #{file} doesn't exist", "rusp/missing-partial")
                   .create_with("Create partial #{file}", file, view_stub(file))
          else
            next if cpath.empty? && !name.include?("/")
            key = name.include?("/") ? name : cpath + "/" + name
            next if index.view?(key)
            file = "app/views/#{key}.html.erb"
            d = at(sp, from, to, Diag::WARNING, "missing template #{key}: #{file} doesn't exist", "rusp/missing-template")
            out << d.create_with("Create view #{file}", file, view_stub(file))
          end
        end
      end
    end

    #: (Array[ClassInfo], Integer) -> ClassInfo?
    def self.enclosing(classes, line)
      best = nil
      classes.each do |c|
        next if c.name.empty?
        best = c if c.line <= line && line <= c.end_line && (best.nil? || c.line >= best.line)
      end
      best
    end

    # ---- route helpers ---------------------------------------------------------------

    #: (AppIndex, Array[Span], Hash[String, bool], Array[Diag]) -> void
    def self.route_helpers(index, spans, locals, out)
      names = Text.strs
      spans.each do |sp|
        sp.blank.scan(/(?<![\w.@$:])([a-z][a-z0-9_]*_(?:path|url))\b(?![?!]|:[^:]|\s*=[^=>~])/) do
          n = Regexp.last_match(1).to_s
          from = Regexp.last_match.begin(1).to_i
          next if index.route_helper?(n) || locals.key?(n)
          names = index.route_helper_names if names.empty?
          d = at(sp, from, from + n.length, Diag::WARNING,
                 "undefined route helper #{n}: #{index.routes_file} defines no route named #{n.sub(/_(path|url)\z/, "")}",
                 "rusp/unknown-route-helper")
          close = Text.closest(n, names)
          out << (close.empty? ? d : d.replace_with("Change to #{close}", close))
        end
      end
    end

    # ---- locale keys -------------------------------------------------------------------

    #: (AppIndex, String, Array[Span], Array[Diag]) -> void
    def self.locale_keys(index, rel, spans, out)
      return if index.locale_keys.empty?
      scope = ""
      if rel.start_with?("app/views/")
        r = rel.delete_prefix("app/views/").sub(/\..*\z/, "")
        d = File.dirname(r)
        b = File.basename(r).delete_prefix("_")
        scope = (d == "." ? "" : d.tr("/", ".") + ".") + b
      end
      keys = Text.strs
      spans.each do |sp|
        next if sp.code.include?("default:")
        sp.code.scan(/(?<![\w.:])(?:t|translate|I18n\.t|I18n\.translate)\s*\(?\s*(["'])([\w.\-]+)\1/) do
          key = Regexp.last_match(2).to_s
          from = Regexp.last_match.begin(2).to_i
          full = key
          if key.start_with?(".")
            next if scope.empty?
            full = scope + key
          end
          next if index.locale_key?(full) || LOCALE_BUILTIN.any? { |p| full.start_with?(p) }
          keys = index.locale_keys.keys if keys.empty?
          d = at(sp, from, from + key.length, Diag::WARNING, "missing translation #{full}: no config/locales file has it", "rusp/missing-translation")
          close = key.start_with?(".") ? "" : Text.closest(full, keys)
          out << (close.empty? ? d : d.replace_with("Change to #{close}", close))
        end
      end
    end

    # ---- columns -------------------------------------------------------------------------

    # Model.where(col: ...) / .order(:col) / .pluck(:col)... chains, and bare
    # where/order/... in a model's own file.
    #: (AppIndex, Array[Span], String, Array[Diag]) -> void
    def self.column_refs(index, spans, rel, out)
      own = rel.empty? ? nil : index.model_for_file(rel)
      spans.each do |sp|
        b = sp.blank
        next if b.match?(/\brescue\b/) # code that expects the error
        b.scan(/(?<![\w:.@$])([A-Z]\w*(?:::[A-Z]\w*)*)(?=\.\w)/) do
          const = Regexp.last_match(1).to_s
          start = Regexp.last_match.end(1).to_i
          m = index.model(const, own.nil? ? "" : own.name)
          walk_chain(index, m, sp, start, out) unless m.nil?
        end
        next if own.nil?
        b.scan(/(?<![\w.:@$])(?=(?:#{(ATTRIBUTE_KEY_CALLS + COLUMN_CALLS).map { |x| Regexp.escape(x) }.join("|")})\()/) do
          walk_chain(index, own, sp, Regexp.last_match.begin(0).to_i - 1, out)
        end
      end
    end

    # The calls of a chain from b[start] (a "." or, for a bare call, the
    # character before it), checked against model m's table.
    #: (AppIndex, ModelInfo, Span, Integer, Array[Diag]) -> void
    def self.walk_chain(index, m, sp, start, out)
      cols = index.schema.column_names(m.table)
      return if cols.empty?
      b = sp.blank
      i = start
      while i < b.length
        i += 1 if b[i] == "."
        mm = b[i, b.length - i].to_s.match(/\A([a-z_]\w*[?!]?)/)
        break if mm.nil?
        name = mm[1].to_s
        i += name.length
        break if CHAIN_STOPS.include?(name)
        args_from = -1
        args = ""
        if b[i] == "("
          close = matching(b, i)
          break if close < 0
          args_from = i + 1
          args = sp.code[i + 1, close - i - 1].to_s
          i = close + 1
        elsif b[i] == " " && b[i + 1].to_s.match?(/[:a-z]/) && (ATTRIBUTE_KEY_CALLS + COLUMN_CALLS).include?(name)
          args_from = i + 1
          args = sp.code[i + 1, sp.code.length - i - 1].to_s
          i = b.length
        end
        if args_from >= 0
          if ATTRIBUTE_KEY_CALLS.include?(name)
            attribute_keys(index, m, cols, sp, args, args_from, name, out)
          elsif COLUMN_CALLS.include?(name)
            column_args(m, cols, sp, args, args_from, name, out)
          end
        end
        break unless b[i] == "."
      end
    end

    #: (String, Integer) -> Integer
    def self.matching(b, i)
      depth = 0
      j = i
      while j < b.length
        c = b[j]
        depth += 1 if c == "(" || c == "[" || c == "{"
        depth -= 1 if c == ")" || c == "]" || c == "}"
        return j if depth == 0
        j += 1
      end
      -1
    end

    # `key:` arguments of where/find_by/create...: columns, associations or attributes.
    #: (AppIndex, ModelInfo, Array[String], Span, String, Integer, String, Array[Diag]) -> void
    def self.attribute_keys(index, m, cols, sp, args, from, call, out)
      off = 0
      list = Text.split_args(args)
      return if !list.empty? && !list[0].match?(/\A[a-z_]\w*:\s/) # where("sql", binds) / where(hash_var)
      list.each do |a|
        at_i = args.index(a, off).to_i
        off = at_i + a.length
        km = a.match(/\A([a-z_]\w*):\s*(.*)\z/m)
        next if km.nil?
        key = km[1].to_s
        next if km[2].to_s.start_with?("{") # a joined table's conditions
        next if cols.include?(key) || !m.assoc(key).nil? || m.attrs.include?(key)
        next if (call == "new" || call.start_with?("create") || call == "build") && (m.defs.include?(key + "=") || m.defs.include?(key))
        next if m.rusp_modules && index.rusp_defs.key?(key + "=")
        s = from + at_i
        out << column_diag(m, cols, sp, s, s + key.length, key)
      end
    end

    # `:col` and `col: :desc` arguments of order/pluck/group...: columns.
    #: (ModelInfo, Array[String], Span, String, Integer, String, Array[Diag]) -> void
    def self.column_args(m, cols, sp, args, from, call, out)
      off = 0
      Text.split_args(args).each_with_index do |a, k|
        at_i = args.index(a, off).to_i
        off = at_i + a.length
        break if call == "in_order_of" && k > 0
        key = ""
        s = 0
        if (sm = a.match(/\A:([a-z_]\w*)\z/))
          key = sm[1].to_s
          s = from + at_i + 1
        elsif (km = a.match(/\A([a-z_]\w*):\s*:?\w+\z/))
          key = km[1].to_s
          s = from + at_i
        end
        next if key.empty? || key == "all" || cols.include?(key)
        out << column_diag(m, cols, sp, s, s + key.length, key)
      end
    end

    #: (ModelInfo, Array[String], Span, Integer, Integer, String) -> Diag
    def self.column_diag(m, cols, sp, from, to, key)
      d = at(sp, from, to, Diag::ERROR, "#{m.name} has no column #{key} (#{m.table}: #{cols.join(", ")})", "rusp/unknown-column")
      close = Text.closest(key, cols)
      close.empty? ? d : d.replace_with("Change to #{close}", close)
    end

    # ---- models ------------------------------------------------------------------------

    #: (AppIndex, ClassInfo, Array[Span], Array[Diag]) -> void
    def self.model_checks(index, c, spans, out)
      m = index.models[c.name]
      return if m.nil?
      cols = index.schema.column_names(m.table)
      readers = Text.strs
      cols.each { |x| readers << x }
      m.attrs.each { |x| readers << x }
      m.defs.each { |x| readers << x }
      m.assocs.each { |a| readers << a.name }
      c.macros.each do |mc|
        sp = Span.new(mc.args, mc.line, mc.args_col, false)
        if VALIDATES.include?(mc.name)
          next if cols.empty? || mc.name == "validates_acceptance_of" || mc.args.match?(/\bacceptance:/)
          symbol_args(mc.args).each do |pair|
            key = pair[0]
            next if readers.include?(key)
            s = pair[1].to_i
            d = at(sp, s, s + key.length, Diag::ERROR, "validates #{key}: #{m.name} has no column or attribute #{key} (#{m.table}: #{cols.join(", ")})", "rusp/unknown-column")
            close = Text.closest(key, readers)
            out << (close.empty? ? d : d.replace_with("Change to #{close}", close))
          end
        elsif MODEL_CALLBACKS.include?(mc.name)
          symbol_args(mc.args).each do |pair|
            key = pair[0]
            next if m.defs.include?(key) || index.app_defs.key?(key) || index.rusp_defs.key?(key)
            s = pair[1].to_i
            out << at(sp, s, s + key.length, Diag::ERROR, "#{mc.name} :#{key}: #{m.name} defines no method #{key}", "rusp/missing-method")
          end
        elsif AppIndex::ASSOC_MACROS.include?(mc.name)
          a = m.assoc(Text.literal_names(Text.split_args(mc.args)[0].to_s)[0].to_s)
          next if a.nil? || a.polymorphic || a.target.start_with?("Rusp::")
          target = index.resolve_const(a.target, c.name)
          next if index.classes.key?(target) || index.classes.key?(a.target)
          s = mc.args.index(a.name).to_i
          file = "app/models/#{Text.underscore(a.target)}.rb"
          msg = "#{mc.name} :#{a.name}: no model #{a.target} (#{file})"
          d = at(sp, s, s + a.name.length, Diag::ERROR, msg, "rusp/missing-model")
          out << d
        end
      end
    end

    # The leading Symbol arguments of a call, before its keywords: [name, offset].
    #: (String) -> Array[Array[String]]
    def self.symbol_args(args)
      out = [Text.strs]
      out.pop
      off = 0
      Text.split_args(args).each do |a|
        at_i = args.index(a, off).to_i
        off = at_i + a.length
        break unless a.start_with?(":") || a.start_with?("\"") || a.start_with?("'")
        names = Text.literal_names(a)
        break if names.length != 1
        pair = Text.strs
        pair << names[0] << (at_i + 1).to_s
        out << pair
      end
      out
    end

    # ---- controllers ----------------------------------------------------------------------

    #: (AppIndex, ClassInfo, Array[Diag]) -> void
    def self.controller_checks(index, c, out)
      methods = index.controller_methods(c.name)
      actions = index.actions(c.name).map { |m| m.name }
      c.macros.each do |mc|
        sp = Span.new(mc.args, mc.line, mc.args_col, false)
        if CONTROLLER_CALLBACKS.include?(mc.name)
          symbol_args(mc.args).each do |pair|
            key = pair[0]
            next if methods.key?(key) || index.rusp_defs.key?(key)
            next if c.is_module && index.app_defs.key?(key)
            s = pair[1].to_i
            d = at(sp, s, s + key.length, Diag::ERROR, "#{mc.name} :#{key}: #{c.name} defines no method #{key}", "rusp/missing-method")
            known = Text.strs
            methods.each_key { |k| known << k }
            close = Text.closest(key, known)
            out << (close.empty? ? d : d.replace_with("Change to :#{close}", close))
          end
          next if c.is_module
          %w[only except].each do |k|
            mm = mc.args.match(/\b#{k}:\s*/)
            next if mm.nil?
            vstart = mm.end(0).to_i
            val = mc.args[vstart, mc.args.length - vstart].to_s
            val = Text.split_args(val)[0].to_s
            off = vstart
            Text.literal_names(val).each do |a|
              p = mc.args.index(a, off).to_i
              off = p + a.length
              next if actions.include?(a) || methods.key?(a) || index.view?(Text.underscore(c.name.delete_suffix("Controller")) + "/" + a)
              out << at(sp, p, p + a.length, Diag::WARNING, "#{k}: :#{a}: #{c.name} has no action #{a}", "rusp/unknown-action")
            end
          end
        elsif mc.name == "layout"
          l = literal_at(mc.args, 0)
          check_layout(index, sp, l[0].to_i, l[1].to_i, l[2], out) if !l.empty? && mc.args.strip.start_with?("\"", "'")
        elsif mc.name == "rescue_from"
          mm = mc.args.match(/\bwith:\s*:(\w+[?!]?)/)
          next if mm.nil?
          key = mm[1].to_s
          next if methods.key?(key) || index.rusp_defs.key?(key) || (c.is_module && index.app_defs.key?(key))
          s = mm.begin(1).to_i
          out << at(sp, s, s + key.length, Diag::ERROR, "rescue_from with: :#{key}: #{c.name} defines no method #{key}", "rusp/missing-method")
        end
      end
      return if c.is_module
      action_routes(index, c, out)
      missing_views(index, c, out)
      unused_privates(index, c, out)
    end

    # What answers a request without a template of the action's name.
    RESPONDERS = %w[render redirect_to redirect_back redirect_back_or_to head respond_to respond_with send_data send_file
                    render_to_string stream turbo_stream response raise fail].freeze

    # A routed action with no template of its name (any format, its
    # controller's folder or an ancestor's) that doesn't render, redirect or
    # head itself (nor through the methods it calls): warnings on its def.
    #: (AppIndex, ClassInfo, Array[Diag]) -> void
    def self.missing_views(index, c, out)
      return if c.name == "ApplicationController"
      path = Text.underscore(c.name.delete_suffix("Controller"))
      routed = Text.strs
      index.routes.each { |r| routed << r.action if r.controller == path }
      return if routed.empty?
      methods = index.controller_methods(c.name)
      callbacks = Text.strs # every callback (before, around, after): one may answer for the action
      index.chain(c.name).each do |k|
        k.macros.each { |mc| symbol_args(mc.args).each { |pr| callbacks << pr[0] } if CONTROLLER_CALLBACKS.include?(mc.name) && !mc.name.start_with?("skip_") }
      end
      folders = Text.strs
      index.chain(c.name).each { |k| folders << Text.underscore(k.name.delete_suffix("Controller")) if !k.is_module && k.name.end_with?("Controller") }
      c.methods_list.each do |m|
        next if m.singleton || m.visibility != "public" || !index.no_arg?(m.params) || m.name.end_with?("=")
        next unless routed.include?(m.name)
        # respond_to with a bare format.html / format.turbo_stream: each renders its own template
        src = Text.lines(index.text(c.file))[m.line, m.end_line - m.line + 1].to_a.join("\n")
        bare = Text.strs
        src.scan(/\bformat\.(html|turbo_stream)[ \t]*(?:#[^\n]*)?$/).each { |x| bare << x[0].to_s unless bare.include?(x[0].to_s) }
        unless bare.empty?
          files = Text.strs
          bare.each do |fmt|
            next if folders.any? { |f| File.exist?(File.join(index.root, "app/views", f, "#{m.name}.#{fmt}.erb")) }
            files << "app/views/#{path}/#{m.name}.#{fmt}.erb"
          end
          next if files.empty?
          d = Diag.new(m.line, m.col, m.line, m.col + m.name.length, Diag::WARNING,
                       "#{c.name}##{m.name} answers #{bare.map { |f| "format." + f }.join(", ")} with #{bare.length == 1 ? "its template" : "their templates"}, " \
                       "but #{files.join(", ")} #{files.length == 1 ? "doesn't" : "don't"} exist", "rusp/missing-view")
          files.each_with_index do |file, i|
            f = Fix.new("Create view #{file}").creating(file, view_stub(file))
            i == 0 ? d.fix(f) : d.also(f)
          end
          out << d
          next
        end
        next if folders.any? { |f| index.view?(f + "/" + m.name) || !Dir.glob(File.join(index.root, "app/views", f, m.name + ".*")).empty? }
        next if responds?(methods, m)
        next if callbacks.any? { |n| !methods[n].nil? && responds?(methods, methods[n]) }
        next if src.match?(/\b(raise|fail)\b/)
        file = "app/views/#{path}/#{m.name}.html.erb"
        d = Diag.new(m.line, m.col, m.line, m.col + m.name.length, Diag::WARNING,
                     "#{c.name}##{m.name} has no view: #{file} doesn't exist, and the action doesn't render, redirect or head",
                     "rusp/missing-view").create_with("Create view #{file}", file, view_stub(file))
        out << d
      end
    end

    # Does a method (or one it calls) render, redirect or head?
    #: (Hash[String, MethodInfo], MethodInfo) -> bool
    def self.responds?(methods, m)
      todo = [m]
      seen = Text.strs
      while (x = todo.shift)
        next if seen.include?(x.name)
        seen << x.name
        x.calls.each do |n|
          return true if RESPONDERS.include?(n) || n.start_with?("render_") || n.start_with?("inertia")
          y = methods[n]
          todo << y unless y.nil? || seen.include?(n)
        end
      end
      false
    end

    # Private methods of a class nothing in it, its subclasses or its
    # callbacks names: faded (hint, Unnecessary).
    #: (AppIndex, ClassInfo, Array[Diag]) -> void
    def self.unused_privates(index, c, out)
      privates = c.methods_list.select { |m| !m.singleton && m.visibility == "private" }
      return if privates.empty?
      used = { "" => true }
      used.delete("")
      users = [c]
      index.classes.each do |_n, list|
        list.each { |k| users << k if !users.include?(k) && index.resolve_const(k.parent, k.name) == c.name }
      end
      users.each do |k|
        k.methods_list.each { |m| m.calls.each { |n| used[n] = true } }
        k.macros.each { |mc| mc.args.scan(/:(\w+[?!=]?)/).each { |x| used[x[0].to_s] = true } }
      end
      privates.each do |m|
        next if used.key?(m.name) || m.name.start_with?("rusp_") || m.name == "initialize" || index.helper_defs.key?(m.name)
        d = Diag.new(m.line, m.col, m.line, m.col + m.name.length, Diag::HINT,
                     "#{c.name}##{m.name} is private and nothing calls it", "rusp/unused-method")
        out << d.tag(Diag::UNNECESSARY)
      end
    end

    # Public methods of a controller no route reaches (warnings).
    #: (AppIndex, ClassInfo, Array[Diag]) -> void
    def self.action_routes(index, c, out)
      return if c.name == "ApplicationController"
      path = Text.underscore(c.name.delete_suffix("Controller"))
      routed = Text.strs
      index.routes.each { |r| routed << r.action if r.controller == path }
      # a base class other controllers inherit from: its actions are theirs
      if routed.empty?
        index.controllers.each do |_n, k|
          return if index.resolve_const(k.parent, k.name) == c.name
        end
      end
      used = Text.strs
      index.chain(c.name).each do |k|
        k.macros.each do |mc|
          next unless CONTROLLER_CALLBACKS.include?(mc.name) || mc.name == "helper_method" || mc.name == "rescue_from"
          mc.args.scan(/:(\w+[?!]?)/).each { |x| used << x[0].to_s }
        end
      end
      c.methods_list.each do |m|
        next if m.singleton || m.visibility != "public" || !index.no_arg?(m.params) || m.name.end_with?("=")
        next if m.name.start_with?("rusp_") || routed.include?(m.name) || used.include?(m.name)
        d = Diag.new(m.line, m.col, m.line, m.col + m.name.length, Diag::WARNING,
                     "#{c.name}##{m.name} has no route (#{index.routes_file} sends no request to #{path}##{m.name}); make it private if it isn't an action",
                     "rusp/unrouted-action")
        route_fix = add_route_fix(index, path, m.name)
        d.fix(route_fix) unless route_fix.nil?
        d.also(private_fix(index, c, m))
        out << d
      end
    end

    # "Add route": the action added to the `only:` of the controller's
    # `resources` when it is one of resources' seven, else a GET line (what
    # `rusp generate controller` writes) above the routes' last `end`.
    #: (AppIndex, String, String) -> Fix?
    def self.add_route_fix(index, path, action)
      rf = index.routes_file
      return nil if rf == "app.rb"
      lines = Text.lines(index.text(rf))
      rest = %w[index show new create edit update destroy]
      if rest.include?(action)
        lines.each_with_index do |l, i|
          m = l.match(/\A(\s*resources?\s+:#{path.split("/").last}\b.*?\bonly:\s*(?:\[|%i\[))([^\]]*)\]/)
          next if m.nil?
          inside = m[2].to_s
          at = m[1].to_s.length + inside.length
          sym = m[1].to_s.end_with?("%i[") ? action : ":" + action
          text = inside.strip.empty? ? sym : (m[1].to_s.end_with?("%i[") ? " " : ", ") + sym
          return Fix.new("Add route: #{action} to the only: of #{l.strip.split(",").first}").editing(rf, i, at, i, at, text)
        end
      end
      last = -1
      lines.each_with_index { |l, i| last = i if l.match?(/\Aend\b/) }
      return nil if last < 0
      line = RuspStubs.route(path, action)
      Fix.new("Add route #{line.strip}").editing(rf, last, 0, last, 0, line)
    end

    # "Make <action> private": the method moved below the class's
    # `private` (a `private` line added before the class's end when it has
    # none).
    #: (AppIndex, ClassInfo, MethodInfo) -> Fix
    def self.private_fix(index, c, m)
      lines = Text.lines(index.text(c.file))
      from = m.line
      to = m.end_line + 1
      to += 1 if lines[to].to_s.strip.empty? && to < c.end_line # the blank line after it
      body = lines[m.line, m.end_line - m.line + 1].to_a.join("\n") + "\n"
      priv = -1
      (c.line..c.end_line).each { |i| priv = i if priv < 0 && lines[i].to_s.strip == "private" }
      f = Fix.new("Make #{m.name} private")
      if priv > m.end_line
        f.editing("", from, 0, to, 0, "")
        f.editing("", priv + 1, 0, priv + 1, 0, "\n" + body)
      else
        pad = " " * (c.indent + 2)
        f.editing("", from, 0, to, 0, "")
        f.editing("", c.end_line, 0, c.end_line, 0, "\n#{pad}private\n\n" + body)
      end
      f
    end

    # Routes whose controller or action the app doesn't have (warnings, on
    # the routes file; one per declaration).
    #: (AppIndex, Array[Diag]) -> void
    def self.routes_checks(index, out)
      done = Text.strs
      index.routes.each do |r|
        next if r.controller.start_with?("rusp/")
        key = r.line.to_s + "|" + r.controller
        next if done.include?(key)
        done << key
        cname = index.controller_paths[r.controller]
        if cname.nil?
          want = RuspStubs.camelize(r.controller) + "Controller"
          file = "app/controllers/#{r.controller}_controller.rb"
          acts = Text.strs # every action the routes send to it
          index.routes.each { |x| acts << x.action if x.controller == r.controller && !acts.include?(x.action) }
          out << Diag.new(r.line, r.col, r.line, r.col + r.len, Diag::WARNING,
                          "#{r.verb} #{r.pattern} goes to #{r.target}, but there is no #{want} (#{file})", "rusp/missing-controller")
                 .create_with("Create controller #{file}", file, RuspStubs.controller(want, acts))
          next
        end
        acts = index.controller_methods(cname)
        missing = Text.strs
        first = r
        index.routes.each do |x|
          next unless x.line == r.line && x.controller == r.controller
          next if acts.key?(x.action) || index.view?(x.controller + "/" + x.action) || missing.include?(x.action)
          first = x if missing.empty?
          missing << x.action
        end
        next if missing.empty?
        msg = if missing.length == 1
                "#{first.verb} #{first.pattern} goes to #{first.target}, but #{cname} has no action #{missing[0]}"
              else
                "#{cname} has no actions #{missing.join(", ")}, which this declaration routes to"
              end
        if r.decl.start_with?("resources", "resource ")
          msg += " (add only: or except: to #{r.decl.sub(/\s+do\s*(\|[^|]*\|)?\s*\z/, "")})"
        end
        d = Diag.new(r.line, r.col, r.line, r.col + r.len, Diag::WARNING, msg, "rusp/missing-action")
        k = index.controllers[cname]
        unless k.nil?
          pad = " " * (k.indent + 2)
          at_line = k.end_line
          lines = Text.lines(index.text(k.file))
          (k.line..k.end_line).each do |i|
            if lines[i].to_s.strip.match?(/\A(private|protected)\z/)
              at_line = i
              break
            end
          end
          stubs = missing.map { |a| RuspStubs.action(a, pad) + "\n" }.join
          d.insert_into("Add #{missing.map { |a| cname + "#" + a }.join(", ")}", k.file, at_line, stubs)
        end
        out << d
      end
    end

    # ---- templates --------------------------------------------------------------------------

    # Instance variables a view reads that no action rendering it sets (warnings).
    #: (AppIndex, String, Array[Span], Array[Diag]) -> void
    def self.view_ivars(index, rel, spans, out)
      key = rel.delete_prefix("app/views/").sub(/\..*\z/, "")
      base = File.basename(key)
      return if base.start_with?("_") || key.start_with?("layouts/")
      dir = File.dirname(key)
      cname = index.controller_paths[dir]
      return if cname.nil?
      set = ivars_for_view(index, cname, dir, base)
      return if set.nil?
      spans.each do |sp|
        sp.blank.scan(/@([a-z_]\w*)\s*(?:\|\||&&|[-+*\/])?=(?![=~>])/) { set[Regexp.last_match(1).to_s] = true }
      end
      index.helper_ivars.each_key { |k| set[k] = true }
      index.rusp_ivars.each_key { |k| set[k] = true }
      warned = Text.strs
      spans.each do |sp|
        sp.blank.scan(/(?<![\w@])@([a-z_]\w*)/) do
          v = Regexp.last_match(1).to_s
          from = Regexp.last_match.begin(0).to_i
          next if set.key?(v) || warned.include?(v)
          warned << v
          d = at(sp, from, from + v.length + 1, Diag::WARNING,
                 "@#{v} is never set by #{cname}##{base} (nor its callbacks or the methods they call): it is nil here",
                 "rusp/unset-ivar")
          known = Text.strs
          set.each_key { |k| known << k }
          close = Text.closest(v, known)
          out << (close.empty? ? d : d.replace_with("Change to @#{close}", "@" + close))
        end
      end
    end

    # What the actions that render a view set: the action named like the
    # view, and any action that renders it by name; nil when none is found.
    #: (AppIndex, String, String, String) -> Hash[String, bool]?
    def self.ivars_for_view(index, cname, dir, base)
      methods = index.controller_methods(cname)
      renderers = Text.strs
      renderers << base if methods.key?(base)
      methods.each do |n, m|
        next if n == base
        src = index.text(m_file(index, cname, m)).split("\n")[m.line, m.end_line - m.line + 1].to_a.join("\n")
        renderers << n if src.match?(/\brender\s*\(?\s*(:#{base}\b|["']#{base}["']|["']#{dir}\/#{base}["'])/)
      end
      return nil if renderers.empty?
      set = { "" => true }
      set.delete("")
      callbacks = callbacks_of(index, cname)
      renderers.each do |a|
        todo = Text.strs
        todo << a
        callbacks.each do |cb|
          next if !cb[1].empty? && !cb[1].split(",").include?(a)
          next if !cb[2].empty? && cb[2].split(",").include?(a)
          todo << cb[0]
        end
        done = Text.strs
        while (n = todo.shift)
          next if done.include?(n)
          done << n
          m = methods[n]
          next if m.nil?
          m.ivars.each { |v| set[v] = true }
          m.calls.each { |cn| todo << cn if methods.key?(cn) && !done.include?(cn) }
        end
      end
      set
    end

    #: (AppIndex, String, MethodInfo) -> String
    def self.m_file(index, cname, m)
      index.chain(cname).each { |c| return c.file if c.methods_list.include?(m) }
      ""
    end

    # The callbacks of a controller and its ancestors: [name, only, except]
    # (only/except comma-joined, "" for none).
    #: (AppIndex, String) -> Array[Array[String]]
    def self.callbacks_of(index, cname)
      out = [Text.strs]
      out.pop
      index.chain(cname).each do |c|
        c.macros.each do |mc|
          next unless mc.name.end_with?("before_action") || mc.name.end_with?("around_action") || mc.name == "before_filter"
          only = ""
          except = ""
          if (m = mc.args.match(/\bonly:\s*(\[[^\]]*\]|%i\[[^\]]*\]|:\w+)/))
            only = Text.literal_names(m[1].to_s).join(",")
          end
          if (m = mc.args.match(/\bexcept:\s*(\[[^\]]*\]|%i\[[^\]]*\]|:\w+)/))
            except = Text.literal_names(m[1].to_s).join(",")
          end
          symbol_args(mc.args).each do |pair|
            e = Text.strs
            e << pair[0] << only << except
            out << e
          end
        end
      end
      out
    end

    # Receiverless calls in a template that nothing defines (Spinel stops on them).
    #: (AppIndex, String, Array[Span], Hash[String, bool], Array[Diag]) -> void
    def self.unknown_helpers(index, rel, spans, locals, out)
      known = Text.strs
      spans.each do |sp|
        b = sp.blank
        b.scan(/(?<![\w.@$:&%])([a-z_]\w*[?!]?)(?=\(|\s+[:"'@\[]|\s+[a-z_]\w*(?![\w(]*\s*[=:]))/) do
          n = Regexp.last_match(1).to_s
          from = Regexp.last_match.begin(1).to_i
          nxt = b[from + n.length, 30].to_s
          next if KEYWORDS.include?(n) || KERNEL.include?(n) || locals.key?(n)
          if (w = nxt.match(/\A\s+([a-z_]\w*)/)) && nxt[0] != "("
            next if KEYWORDS.include?(w[1].to_s) || %w[if unless do and or then rescue in].include?(w[1].to_s)
          end
          next if index.helper_defs.key?(n) || index.app_defs.key?(n) || index.rusp_defs.key?(n)
          next if n.end_with?("_path", "_url") # the route helper check reports these
          next if index.route_names.key?(n)
          if known.empty?
            index.helper_defs.each_key { |k| known << k }
            index.view_helpers.each { |k| known << k }
          end
          d = at(sp, from, from + n.length, Diag::ERROR, "undefined method #{n}: no helper (app/helpers), controller method or Rusp helper has this name", "rusp/unknown-helper")
          close = Text.closest(n, known)
          out << (close.empty? ? d : d.replace_with("Change to #{close}", close))
        end
      end
    end
  end
end
