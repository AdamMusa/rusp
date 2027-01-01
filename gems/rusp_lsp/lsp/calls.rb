# Calls the app makes that nothing answers: an undefined method on a model
# or another class of the app (`Blog.ne`), on a record a method has just
# loaded (`@blog = Blog.find(id)` ... `@blog.titel`), an undefined
# constant (`Blgo.new`), and the wrong number of arguments to a method the
# app defines. What Ruby would raise as NoMethodError, NameError or
# ArgumentError on the request that reaches the line, said while typing.
# Quiet when the index can't know: a superclass or mixin from a gem, a
# reopened core class, a constant close to nothing the app or Rusp has.
module RuspLsp
  module Calls
    # What every class and module answers (Class, Module, Object, Kernel).
    CLASS_BASICS = %w[new allocate name to_s inspect class superclass ancestors instance_methods public_instance_methods
                      method_defined? public_method_defined? private_method_defined? instance_method const_get const_set
                      const_defined? constants class_eval class_exec module_eval module_exec instance_eval instance_exec
                      instance_variable_get instance_variable_set instance_variables respond_to? send public_send __send__
                      is_a? kind_of? instance_of? equal? eql? hash object_id freeze frozen? dup clone tap then itself nil?
                      method methods singleton_class define_method include extend prepend included_modules include?
                      private_constant module_function private_class_method public_class_method alias_method remove_method
                      undef_method display to_json as_json present? blank? presence try in? to_param == === != <=> < > <= >=
                      singleton_methods define_singleton_method instance_variable_defined? exception subclasses descendants
                      module_parent].freeze
    # What every object answers.
    OBJECT_BASICS = %w[class inspect to_s respond_to? send public_send __send__ is_a? kind_of? instance_of? equal? eql? hash
                       object_id freeze frozen? dup clone tap then itself nil? method methods singleton_class display
                       instance_variable_get instance_variable_set instance_variables instance_variable_defined? extend
                       to_json as_json present? blank? presence try in? to_param == === != =~ !~ <=> instance_eval
                       instance_exec define_singleton_method singleton_methods public_method yield_self enum_for to_enum].freeze
    # Ruby's own constants, the standard library's and the frameworks' Rusp stands in for.
    CORE_CONSTS = %w[Object BasicObject Module Class Kernel Comparable Enumerable Enumerator Array Hash String Symbol Integer
                     Float Numeric Rational Complex Range Regexp MatchData NilClass TrueClass FalseClass Proc Method
                     UnboundMethod Time Date DateTime IO File Dir FileTest Process Signal GC ObjectSpace Math Marshal Struct
                     Data Set SortedSet Exception StandardError RuntimeError ArgumentError TypeError NameError NoMethodError
                     ZeroDivisionError FloatDomainError IndexError KeyError StopIteration RangeError IOError EOFError SystemExit
                     Interrupt SignalException ScriptError NotImplementedError LoadError SyntaxError SecurityError
                     SystemCallError Errno FrozenError EncodingError FiberError ThreadError LocalJumpError RegexpError
                     UncaughtThrowError ClosedQueueError NoMatchingPatternError NoMatchingPatternKeyError Encoding Thread
                     Mutex Queue SizedQueue ConditionVariable Fiber Random Warning ENV ARGV ARGF STDIN STDOUT STDERR DATA
                     RUBY_VERSION RUBY_PLATFORM RUBY_ENGINE RUBY_PATCHLEVEL RUBY_RELEASE_DATE RUBY_COPYRIGHT
                     RUBY_DESCRIPTION TOPLEVEL_BINDING JSON YAML Psych URI Net CGI ERB Base64 Digest OpenSSL SecureRandom
                     Benchmark Logger Pathname Tempfile FileUtils Shellwords StringIO Socket TCPServer TCPSocket UNIXSocket
                     Open3 Timeout Zlib BigDecimal Ractor Rails ActiveSupport ActiveRecord ActiveModel ActionController
                     ActionView ActionMailer ActiveJob ActionCable ActiveStorage ActionDispatch Minitest Bundler Gem RubyVM
                     TracePoint Binding Refinement PP OpenStruct Etc Coverage Ripper Monitor Singleton Forwardable
                     Delegator SimpleDelegator WeakRef Spinel Rusp IPAddr Resolv Find Abbrev Observable].freeze
    # Class methods that answer one record (or nil): what a variable they
    # are assigned to holds.
    ONE_RECORD = %w[new find find_by find_by! first first! last last! take take! sole find_sole_by create create!
                    find_or_create_by find_or_create_by! find_or_initialize_by create_or_find_by create_or_find_by!].freeze
    FINDER_PREFIXES = %w[find_by_ find_all_by_ find_or_create_by_ find_or_initialize_by_ find_last_by_ scoped_by_].freeze

    # Deprecated APIs: [pattern, the replacement (what the quick fix writes,
    # "" for none), the message]. Struck through (DiagnosticTag.Deprecated).
    DEPRECATED = [
      [/(?<![\w.:])((?:prepend_|append_|skip_)?(?:before|after|around)_filter)\b/, "", "%s was removed from Rails (5.1) and Rusp has none: use %s"],
      [/\.(update_attributes!?)(?=[\s(]|\z)/, "", "%s was removed from Rails (6.1) and Rusp has none: use %s"],
      [/\brender\s*\(?\s*(text:)/, "plain:", "render text: was removed from Rails (5.1) and Rusp has none: use render plain:"],
      [/\.(scoped)\b(?![?!(])/, "all", "Model.scoped was removed from Rails (4.1) and Rusp has none: use all"],
      [/(?<![\w.:])(attr_accessible|attr_protected)\b/, "", "%s was removed from Rails (4.0) and Rusp has none: permit the parameters in the controller (params.require(...).permit(...))"],
      [/\b(Rails\.application\.secrets)\b/, "Rails.application.credentials", "Rails.application.secrets was removed (Rails 7.2) and Rusp has none: use Rails.application.credentials"],
      [/\.(find_all_by_\w+|find_last_by_\w+|scoped_by_\w+)\b/, "", "%s was removed from Rails (4.0) and Rusp has none: use where(...)"]
    ].freeze
    # Deprecated but still working in Rusp: [pattern, replacement, message] (yellow, struck through).
    DEPRECATED_WORKING = [
      [/\A\s*enum\s+([a-z_]\w*:)\s*[\[{]/, "", "enum %s {...} (keywords) is deprecated in Rails (7.2): write enum :name, {...}"],
      [/\b(redirect_to\s*\(?\s*:back\b\)?)/, "redirect_back(fallback_location: \"/\")", "redirect_to :back was removed from Rails (5.1): use redirect_back(fallback_location: ...)"],
      [/\.(to_s|to_formatted_s)\((:\w+)\)/, "", "%s(:format) is deprecated (Rails 7.0): use to_fs(:format)"]
    ].freeze
    # What Rusp leaves out or does another way: [pattern, the message] (yellow, not struck through).
    DIFFERENT = [
      [/\b(Rails\.application\.(?:reloader|executor))\b/, "%s: Rusp has none (rusp server reloads the whole app; each request runs to completion)"],
      [/\b(ActiveSupport::Inflector\.inflections)\b/, "%s: Rusp has no inflection rules setting (it is ignored)"],
      [/\b(config\.middleware\.\w+)/, "%s: middleware is Rusp.use (rusp generate middleware)"]
    ].freeze
    FILTER_TO_ACTION = { "before_filter" => "before_action", "after_filter" => "after_action", "around_filter" => "around_action" }.freeze

    # Every diagnostic of this kind for one file.
    #: (AppIndex, String, Array[Span], Array[ClassInfo], Array[Diag]) -> void
    def self.run(index, rel, spans, classes, out)
      deprecations(spans, out)
      const_calls(index, spans, classes, out)
      unknown_consts(index, spans, classes, out)
      if rel.end_with?(".erb")
        view_record_calls(index, rel, spans, out)
        return
      end
      record_calls(index, spans, classes, out)
      own_calls(index, spans, classes, out)
      bare_calls(index, spans, classes, out)
    end

    # What a method body may call with no receiver besides its class's own
    # methods: Kernel's.
    KERNEL_CALLS = %w[puts print p pp printf sprintf format putc gets raise fail loop lambda proc sleep rand srand
                      Integer Float String Array Hash Rational Complex require require_relative load autoload catch throw
                      binding block_given? caller caller_locations exit exit! abort at_exit warn open select system spawn
                      exec fork trap freeze frozen? iterator? local_variables global_variables __method__ __dir__ __callee__
                      instance_variable_get instance_variable_set instance_variable_defined? instance_variables format
                      then yield_self tap respond_to_missing? method_missing object_id send public_send __send__ new].freeze

    # A call with no receiver, in an instance or class method of an app
    # class whose every ancestor the index knows (a model, a controller, a
    # mailer, a job...), to a method nothing in that chain defines:
    # `auth_tokn("reset")` for auth_token. Only calls Ruby cannot read as a
    # local variable: with parentheses, or with a String or Symbol argument.
    #: (AppIndex, Array[Span], Array[ClassInfo], Array[Diag]) -> void
    def self.bare_calls(index, spans, classes, out)
      classes.each do |c|
        next if c.name.empty? || c.is_module
        inst = index.instance_api(c.name)
        next if inst.empty? || inst.key?("method_missing")
        sing = index.class_api(c.name)
        next if sing.empty? || sing.key?("method_missing")
        model = index.models[c.name]
        # each span once, in the method around it (spans and methods run in line order)
        list = c.methods_list.select { |x| x.end_line > x.line }.sort_by { |x| x.line }
        mi = 0
        spans.each do |sp|
          mi += 1 while mi < list.length && list[mi].end_line <= sp.line
          break if mi >= list.length
          m = list[mi]
          next if sp.line <= m.line || sp.line >= m.end_line
          api = m.singleton ? sing : inst
          b = sp.blank
          next if !b.include?("(") && !b.include?("\"") && !b.include?("'") && !b.include?(":")
          next if guarded?(sp) || b.include?("define_method") || b.include?("eval")
          b.scan(/(?<![\w.@$:&])([a-z_]\w*[?!]?)(?:\(|[ \t]+(?=["':][\w"']))/) do
            md = Regexp.last_match
            n = md[1].to_s
            next if Checks::KEYWORDS.include?(n) || KERNEL_CALLS.include?(n) || OBJECT_BASICS.include?(n)
            next if api.key?(n) || inst.key?(n) || sing.key?(n) || n.start_with?("rusp_") || index.gem_method?(n)
            next if index.helper_defs.key?(n) || index.view_helpers.include?(n) # (a helper: quiet, wherever the app mixes it in)
            next if n.end_with?("_path") || n.end_with?("_url") # (a route's helper: the route checks judge it)
            next if m.singleton && CLASS_BASICS.include?(n)
            next if !m.params.empty? && m.params.match?(/(?<![\w])&?\*{0,2}#{Regexp.escape(n)}\b/) # (a block or proc parameter)
            next if !model.nil? && (index.derived_record_method?(c.name, n) || model.enum_words.any? { |w| n.include?(w) })
            from = md.begin(1).to_i
            d = Checks.at(sp, from, from + n.length, Diag::ERROR,
                          "undefined method '#{n}' for #{m.singleton ? "class" : "an instance of"} #{c.name}#{model.nil? ? "" : " (a model)"}", "rusp/undefined-method")
            out << suggest(d, n, ranked(api, m.singleton))
          end
        end
      end
    end

    # Deprecated APIs (warnings, struck through, with the replacement) and
    # what Rusp does another way (warnings).
    #: (Array[Span], Array[Diag]) -> void
    def self.deprecations(spans, out)
      spans.each do |sp|
        b = sp.blank
        (DEPRECATED + DEPRECATED_WORKING).each_with_index do |e, ei|
          re = e[0]
          next unless b.match?(re)
          severity = ei < DEPRECATED.length ? Diag::ERROR : Diag::WARNING
          b.scan(re) do
            md = Regexp.last_match
            name = md[1].to_s
            from = md.begin(1).to_i
            repl = e[1].to_s
            if repl.empty?
              repl = name.sub(/_filter\z/, "_action") if name.end_with?("_filter")
              repl = name.sub("update_attributes", "update") if name.start_with?("update_attributes")
              if name == "to_s" || name == "to_formatted_s"
                next if md[2].to_s.empty?
                repl = "to_fs"
              end
              repl = ":" + name.delete_suffix(":") + "," if name.end_with?(":") && e[2].to_s.start_with?("enum")
            end
            msg = e[2].to_s.sub("%s", name).sub("%s", repl.empty? ? name : repl)
            d = Checks.at(sp, from, from + name.length, severity, msg, "rusp/deprecated").tag(Diag::DEPRECATED)
            out << (repl.empty? || name.start_with?("find_") || name.start_with?("scoped_by") ? d : d.replace_with("Change to #{repl}", repl))
          end
        end
        DIFFERENT.each do |e|
          re = e[0]
          next unless b.match?(re)
          b.scan(re) do
            md = Regexp.last_match
            name = md[1].to_s
            from = md.begin(1).to_i
            out << Checks.at(sp, from, from + name.length, Diag::WARNING, e[1].to_s.sub("%s", name), "rusp/different")
          end
        end
      end
    end

    #: (Span) -> bool
    def self.guarded?(sp)
      b = sp.blank
      b.include?("respond_to?") || b.include?("defined?") || b.match?(/\brescue\b/) || b.include?(".try(") || b.include?("method_defined?")
    end

    # ---- Const.method ------------------------------------------------------------

    #: (AppIndex, Array[Span], Array[ClassInfo], Array[Diag]) -> void
    def self.const_calls(index, spans, classes, out)
      spans.each do |sp|
        b = sp.blank
        next unless b.include?(".") && b.match?(/[A-Z]/)
        next if guarded?(sp)
        b.scan(/(?<![\w:.@$])((?:::)?[A-Z]\w*(?:::[A-Z]\w*)*)\s*&?\.\s*([a-z_]\w*[?!]?)(\s*=(?![=~>]))?/) do
          md = Regexp.last_match
          const = md[1].to_s.delete_prefix("::")
          name = md[2].to_s
          from = md.begin(2).to_i
          name += "=" unless md[3].nil?
          cls = Checks.enclosing(classes, sp.line)
          scope = cls.nil? ? "" : cls.name
          full = index.resolve_const(const, scope)
          api = index.class_api(full)
          next if api.empty?
          if api.key?(name) || FINDER_PREFIXES.any? { |p| name.start_with?(p) }
            arity(index, sp, full, name, true, md.end(2).to_i, from, out)
            next
          end
          m = index.models[full]
          next if !m.nil? && m.enum_words.any? { |w| name.include?(w) }
          what = m.nil? ? "" : " (a model)"
          d = Checks.at(sp, from, from + name.length.to_i - (md[3].nil? ? 0 : 1), Diag::ERROR,
                        "undefined method '#{name}' for class #{full}#{what}", "rusp/undefined-method")
          out << suggest(d, name, ranked(api, true))
        end
      end
    end

    # The names to suggest from, the common ones first (a tie goes to them).
    #: (Hash[String, bool], bool) -> Array[String]
    def self.ranked(api, singleton)
      out = Text.strs
      common = singleton ? %w[new find find_by where all first last create create! count order exists? pluck] : %w[save update destroy id errors valid? persisted? reload]
      common.each { |k| out << k if api.key?(k) }
      api.each_key { |k| out << k unless out.include?(k) || k.start_with?("rusp_") || k.start_with?("_") }
      out
    end

    #: (Diag, String, Array[String]) -> Diag
    def self.suggest(d, name, known)
      bare = name.delete_suffix("=")
      close = Text.closest(bare, known.reject { |k| k.end_with?("=") })
      return d if close.empty?
      d.message = d.message + "; did you mean '#{close}'?"
      d.replace_with("Change to #{close}", close)
    end

    # ---- constants -------------------------------------------------------------------

    #: (AppIndex, Array[Span], Array[ClassInfo], Array[Diag]) -> void
    def self.unknown_consts(index, spans, classes, out)
      known = Text.strs
      spans.each do |sp|
        b = sp.blank
        next unless b.match?(/[A-Z]/)
        next if guarded?(sp) || b.include?("const_get") || b.include?("NameError")
        defining = b.match(/\A\s*(?:class|module)\s+(?:::)?([A-Z]\w*)/)
        b.scan(/(?<![\w:.@$])([A-Z]\w*)(?![\w:]*\s*=(?![=~>]))/) do
          md = Regexp.last_match
          n = md[1].to_s
          from = md.begin(1).to_i
          next if !defining.nil? && from == defining.begin(1).to_i
          next if from > 0 && b[from - 1] == "?" # a character literal (?A)
          next if b[from + n.length] == ":" && b[from + n.length + 1] != ":" # a `Key:` hash key
          next if from >= 2 && (b[from - 2, 2] == "<<" || b[from - 3, 3].to_s.match?(/<<[~-]/)) # a heredoc's name
          next if from >= 3 && b[from - 3, 3].to_s.match?(/\\[pP]\{/) # \p{Word} in a regexp
          next if constant_known?(index, n, classes, sp.line)
          if known.empty?
            index.classes.each_key { |k| known << k.split("::").last.to_s }
            index.app_consts.each_key { |k| known << k }
            CORE_CONSTS.each { |k| known << k }
          end
          close = Text.closest(n, known)
          next if close.empty? # maybe a gem's: quiet
          d = Checks.at(sp, from, from + n.length, Diag::ERROR, "uninitialized constant #{n}; did you mean #{close}?", "rusp/undefined-constant")
          out << d.replace_with("Replace with #{close}", close)
        end
      end
    end

    #: (AppIndex, String, Array[ClassInfo], Integer) -> bool
    def self.constant_known?(index, n, classes, line)
      return true if CORE_CONSTS.include?(n) || index.app_consts.key?(n) || index.rusp_consts.key?(n) || index.classes.key?(n)
      return true if n.match?(/\A[A-Z0-9_]+\z/) && n.length > 1 && index.rusp_consts.key?(n) # (an ALL_CAPS Rusp constant)
      suffix = "::" + n
      index.classes.each_key { |k| return true if k.end_with?(suffix) }
      cls = Checks.enclosing(classes, line)
      return true if !cls.nil? && index.resolve_const(n, cls.name) != n
      false
    end

    # ---- records a method loaded -------------------------------------------------------

    # `@blog = Blog.find(id)` (or new, find_by, first...) then `@blog.titel`
    # in the same method, until the variable is assigned something else.
    #: (AppIndex, Array[Span], Array[ClassInfo], Array[Diag]) -> void
    def self.record_calls(index, spans, classes, out)
      return if index.models.empty?
      classes.each do |c|
        ivars = class_ivar_types(index, spans, c)
        c.methods_list.each do |m|
          next if m.end_line <= m.line
          types = { "" => "" }
          types.delete("")
          ivars.each { |k, v| types[k] = v }
          spans.each do |sp|
            next if sp.line <= m.line || sp.line >= m.end_line
            b = sp.blank
            if b.include?("|")
              b.scan(/\|([^|]*)\|/).each { |x| x[0].to_s.scan(/(@?[a-z_]\w*)/).each { |y| types.delete(y[0].to_s) } }
            end
            typed_uses(index, sp, types, out)
            if (am = b.match(/\A\s*(@?[a-z_]\w*)\s*(?:\|\|)?=(?![=~>])\s*(.*)\z/))
              var = am[1].to_s
              rhs = am[2].to_s
              types.delete(var)
              model = one_record(index, rhs, c.name)
              types[var] = model unless model.empty?
            end
          end
        end
      end
    end

    # The calls on typed variables in one span.
    #: (AppIndex, Span, Hash[String, String], Array[Diag]) -> void
    def self.typed_uses(index, sp, types, out)
      return if types.empty? || guarded?(sp)
      sp.blank.scan(/(?<![\w.@$:])(@?[a-z_]\w*)\s*&?\.\s*([a-z_]\w*[?!]?)(\s*=(?![=~>]))?/) do
        md = Regexp.last_match
        var = md[1].to_s
        model = types[var]
        next if model.nil?
        name = md[2].to_s
        name += "=" unless md[3].nil?
        from = md.begin(2).to_i
        api = index.instance_api(model)
        next if api.empty?
        if api.key?(name)
          arity(index, sp, model, name, false, md.end(2).to_i, from, out)
          next
        end
        next if index.derived_record_method?(model, name)
        d = Checks.at(sp, from, from + md[2].to_s.length, Diag::ERROR,
                      "undefined method '#{name}' for an instance of #{model} (#{var} = #{model}...)", "rusp/undefined-method")
        out << suggest(d, name, ranked(api, false))
      end
    end

    # The instance variables every assignment in a class gives one record of
    # the same model (`@post = Post.find(params[:id])` in a before_action,
    # `@post = Post.new` in new): a model name per variable.
    #: (AppIndex, Array[Span], ClassInfo) -> Hash[String, String]
    def self.class_ivar_types(index, spans, c)
      seen = { "" => "" }
      seen.delete("")
      spans.each do |sp|
        next if sp.line <= c.line || sp.line >= c.end_line
        am = sp.blank.match(/\A\s*(@[a-z_]\w*)\s*(?:\|\|)?=(?![=~>])\s*(.*)\z/)
        if am.nil?
          # a multiple assignment, or one inside a condition: that variable can't be told
          sp.blank.scan(/(@[a-z_]\w*)\s*(?:\|\||&&|[-+*\/])?=(?![=~>])/).each { |x| seen[x[0].to_s] = "" } if sp.blank.include?("@")
          next
        end
        var = am[1].to_s
        model = one_record(index, sp.code[sp.code.length - am[2].to_s.length, am[2].to_s.length].to_s, c.name)
        prev = seen[var]
        seen[var] = prev.nil? || prev == model ? model : ""
      end
      out = { "" => "" }
      out.delete("")
      seen.each { |k, v| out[k] = v unless v.empty? }
      out
    end

    # In a view, `@post.titel` where the controller's actions set @post to one Post.
    #: (AppIndex, String, Array[Span], Array[Diag]) -> void
    def self.view_record_calls(index, rel, spans, out)
      key = rel.delete_prefix("app/views/").sub(/\..*\z/, "")
      return if File.basename(key).start_with?("_") || key.start_with?("layouts/")
      cname = index.controller_paths[File.dirname(key)]
      return if cname.nil?
      c = index.controllers[cname]
      return if c.nil?
      cspans = Spans.ruby(Text.lines(index.text(c.file)))
      types = class_ivar_types(index, cspans, c)
      return if types.empty?
      spans.each do |sp|
        if sp.blank.include?("|")
          sp.blank.scan(/\|([^|]*)\|/).each { |x| x[0].to_s.scan(/(@[a-z_]\w*)/).each { |y| types.delete(y[0].to_s) } }
        end
        typed_uses(index, sp, types, out)
      end
    end

    # The model whose one record `Model.find(id)` (new, find_by, first...)
    # answers, when that call is the whole right-hand side; else "".
    #: (AppIndex, String, String) -> String
    def self.one_record(index, rhs, scope)
      rm = rhs.match(/\A((?:::)?[A-Z]\w*(?:::[A-Z]\w*)*)\.([a-z_]\w*[?!]?)/)
      return "" if rm.nil? || !ONE_RECORD.include?(rm[2].to_s)
      full = index.resolve_const(rm[1].to_s.delete_prefix("::"), scope)
      return "" unless index.models.key?(full)
      b = Text.blank_strings(rhs)
      i = rm.end(0).to_i
      if b[i] == "("
        close = Checks.matching(b, i)
        return "" if close < 0
        args = Text.split_args(rhs[i + 1, close - i - 1].to_s)
        # find([1, 2]) and find(1, 2) answer a list
        return "" if rm[2].to_s.start_with?("find") && !rm[2].to_s.start_with?("find_") && (args.length != 1 || args[0].start_with?("["))
        return "" if %w[first last take].include?(rm[2].to_s.delete_suffix("!")) && !args.empty?
        i = close + 1
      end
      rest = b[i, b.length - i].to_s.strip
      return full if rest.empty? || rest.match?(/\A(if|unless|\|\||or|rescue)\b/) || rest.start_with?("||")
      ""
    end

    # ---- arguments ---------------------------------------------------------------------

    # Receiverless calls with parentheses, inside a method, to a method its
    # class (or an ancestor the app defines) has: the number of arguments.
    #: (AppIndex, Array[Span], Array[ClassInfo], Array[Diag]) -> void
    def self.own_calls(index, spans, classes, out)
      classes.each do |c|
        next if c.name.empty?
        c.methods_list.each do |m|
          spans.each do |sp|
            next if sp.line <= m.line || sp.line >= m.end_line
            b = sp.blank
            next unless b.include?("(")
            b.scan(/(?<![\w.@$:])([a-z_]\w*[?!]?)\(/) do
              md = Regexp.last_match
              n = md[1].to_s
              next if Checks::KEYWORDS.include?(n) || n == "super"
              target = app_method(index, c.name, n, m.singleton)
              next if target.nil?
              check_args(index, c.name, sp, target, (m.singleton ? "#{c.name}." : "") + n, md.end(1).to_i, md.begin(1).to_i, out)
            end
          end
        end
      end
    end

    # The nearest definition of a method in an app class's chain.
    #: (AppIndex, String, String, bool) -> MethodInfo?
    def self.app_method(index, cname, n, singleton)
      index.chain(cname).each do |c|
        c.methods_list.each { |m| return m if m.name == n && (m.singleton == singleton || c.is_module) }
      end
      nil
    end

    # Const.name(...) / record.name(...) to a method the app defines.
    #: (AppIndex, Span, String, String, bool, Integer, Integer, Array[Diag]) -> void
    def self.arity(index, sp, cname, name, singleton, after, from, out)
      target = app_method(index, cname, name, singleton)
      return if target.nil?
      check_args(index, cname, sp, target, cname + (singleton ? "." : "#") + name, after, from, out)
    end

    #: (AppIndex, String, Span, MethodInfo, String, Integer, Integer, Array[Diag]) -> void
    def self.check_args(index, cname, sp, target, label, after, from, out)
      b = sp.blank
      args = ""
      if b[after] == "("
        close = Checks.matching(b, after)
        return if close < 0
        args = sp.code[after + 1, close - after - 1].to_s
      else
        rest = b[after, b.length - after].to_s.strip
        return unless rest.empty? || rest.start_with?(".") || rest.start_with?(")") || rest.match?(/\A(if|unless|do|\{)\b/)
      end
      msg = arity_error(target.params, args)
      return if msg.empty?
      file = Checks.m_file(index, cname, target)
      where = file.empty? ? "line #{target.line + 1}" : "#{file}:#{target.line + 1}"
      out << Checks.at(sp, from, from + label.split(/[.#]/).last.to_s.length, Diag::ERROR,
                       "wrong number of arguments for #{label} (#{msg}): def #{target.name}(#{target.params.strip}) at #{where}", "rusp/wrong-arity")
    end

    # "given N, expected M" when a call's arguments can't match a def's
    # parameters, else "" (also when either side is too dynamic to count).
    #: (String, String) -> String
    def self.arity_error(params, args)
      req = 0
      opt = 0
      rest = false
      kw = false
      Text.split_args(params).each do |p0|
        p = p0.strip
        next if p.empty? || p.start_with?("&")
        return "" if p == "..."
        if p.start_with?("**") || p.match?(/\A\w+:/)
          kw = true
        elsif p.start_with?("*")
          rest = true
        elsif p.include?("=")
          opt += 1
        else
          req += 1
        end
      end
      given = 0
      hash_arg = false
      Text.split_args(args).each do |a0|
        a = a0.strip
        next if a.empty? || a.start_with?("&")
        return "" if a.start_with?("*") # a splat: can't count
        if a.match?(/\A[a-z_]\w*:(?!:)/) || a.match?(/\A("[^"]*"|'[^']*'|:\w+)\s*=>/)
          hash_arg = true
        else
          given += 1
        end
      end
      given += 1 if hash_arg && !kw
      return "" if given >= req && (rest || given <= req + opt)
      expected = rest ? "#{req}+" : (opt == 0 ? req.to_s : "#{req}..#{req + opt}")
      "given #{given}, expected #{expected}"
    end
  end
end
