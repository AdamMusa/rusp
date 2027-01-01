# Build-time lowering of a gem's Ruby: two shapes a gem uses to wire itself
# into the framework, which Spinel cannot compile as written because the
# class graph is fixed when the program is compiled, are resolved by
# `rusp build` from the gem's source. The gem's files are not changed: the
# build compiles a copy of the gem's require paths (build/gems_lowered/
# NAME-VERSION/) where the lowered files differ, line for line (a refusal
# or a backtrace still names the gem's own line numbers).
#
# 1. Load hooks that mix a module into a framework class:
#
#      ActiveSupport.on_load(:action_controller) do
#        include MyGem::Controller             # or ActionController::Base.include M,
#      end                                      # ActionController::Base.send :include, M
#
#    The mixin line becomes `nil` and the build places
#    `ActionController::Base.include(MyGem::Controller)` at the top level,
#    just before Rails.rusp_boot runs the rest of the hook. A mixin under a
#    condition, or of a module named by an expression, is left to the hook.
#
# 2. Zeitwerk's loaders (`loader = Zeitwerk::Loader.for_gem` ... `loader.setup`):
#    the setup line requires a generated file, rusp_zeitwerk_NAME.rb beside
#    the gem's own, that defines the namespaces Zeitwerk would make from
#    directories with no file of their own and requires every file the
#    loader manages (its `ignore`d paths left out), each after the files
#    that define its superclass and the modules it mixes in. Zeitwerk itself
#    is provided by Rusp (lib/rusp/provided/zeitwerk.rb: the loader's methods
#    do nothing at run time).
module RuspCLI
  # The class a load hook's name runs on: [hook, constant].
  LOWER_HOOK_TARGETS = [["action_controller", "ActionController::Base"], ["action_controller_base", "ActionController::Base"],
                        ["action_controller_api", "ActionController::Base"], ["active_record", "ActiveRecord::Base"],
                        ["active_job", "ActiveJob::Base"], ["action_mailer", "ActionMailer::Base"]]

  # The mixins the build places (`ActionController::Base.include(M)`),
  # emitted before Rails.rusp_boot.
  $rusp_cli_hook_mixins = [""].first(0)
  # The gems' CurrentAttributes classes (reset as each request begins).
  $rusp_cli_gem_current = [""].first(0)

  #: (String) -> String
  def self.lower_hook_target(hook)
    LOWER_HOOK_TARGETS.each { |t| return t[1].to_s if t[0] == hook }
    ""
  end

  # The constants a file defines (`module A` / `class B` nesting, compact
  # `class A::B` too), each with the nesting it is written in.
  #: (Array[String]) -> Array[Array[String]]
  def self.lower_constants(lines)
    out = [["", ""]].first(0)
    stack = [["", 0]].first(0) # [full name, indent]
    lines.each do |raw|
      code = gen_strip_comment(raw.chomp)
      ind = code.length - code.lstrip.length
      if (m = code.match(/\A\s*(class|module)\s+((::)?[A-Z][\w:]*)/)) && !code.match?(/\A\s*class\s*<</) && !code.match?(/\bend\s*\z/)
        nm = m[2].to_s.delete_prefix("::")
        outer = stack.empty? ? "" : stack.last[0].to_s
        full = m[2].to_s.start_with?("::") || outer.empty? ? nm : "#{outer}::#{nm}"
        out << [full, outer]
        stack << [full, ind]
      elsif code.strip == "end" && !stack.empty? && stack.last[1].to_i == ind
        stack.pop
      end
    end
    out
  end

  # The nesting at each line: the full names of the open modules and classes.
  #: (Array[String]) -> Array[String]
  def self.lower_nesting(lines)
    out = [""].first(0)
    stack = [["", 0]].first(0)
    lines.each do |raw|
      code = gen_strip_comment(raw.chomp)
      ind = code.length - code.lstrip.length
      out << (stack.empty? ? "" : stack.last[0].to_s)
      if (m = code.match(/\A\s*(class|module)\s+((::)?[A-Z][\w:]*)/)) && !code.match?(/\A\s*class\s*<</) && !code.match?(/\bend\s*\z/)
        nm = m[2].to_s.delete_prefix("::")
        outer = stack.empty? ? "" : stack.last[0].to_s
        stack << [m[2].to_s.start_with?("::") || outer.empty? ? nm : "#{outer}::#{nm}", ind]
      elsif code.strip == "end" && !stack.empty? && stack.last[1].to_i == ind
        stack.pop
      end
    end
    out
  end

  # A constant as written at a nesting, qualified as Ruby's lexical lookup
  # would find it among the constants the gem defines (as written when none).
  #: (String, String, Array[String]) -> String
  def self.lower_qualify(name, nesting, defined)
    return name.delete_prefix("::") if name.start_with?("::")
    scope = nesting
    until scope.empty?
      cand = "#{scope}::#{name}"
      return cand if defined.include?(cand)
      i = scope.rindex("::")
      scope = i ? scope[0, i].to_s : ""
    end
    name
  end

  # The hook-mixin lowering of one file: answers the new source ("" when
  # nothing changed) and adds the placements to `placed`.
  #: (String, Array[String], Array[String]) -> String
  def self.lower_hooks(src, defined, placed)
    return "" unless src.include?("on_load") || src.include?("initializer")
    lines = src.lines
    nest = lower_nesting(lines)
    changed = false
    target = ""
    block_indent = -1
    init_indent = -1 # inside a Railtie's `initializer "..." do` block: its explicit `K.include M` are placed too
    lines.each_with_index do |raw, i|
      code = gen_strip_comment(raw.chomp)
      ind = code.length - code.lstrip.length
      if block_indent >= 0 && ind <= block_indent && code.strip.match?(/\A(end|\})\b/)
        block_indent = -1
        target = ""
        next
      end
      if block_indent < 0 && init_indent >= 0 && ind <= init_indent && code.strip.match?(/\A(end|\})\b/)
        init_indent = -1
        next
      end
      if block_indent < 0 && init_indent < 0 && code.match?(/\A\s*initializer\b.*\bdo\b\s*(\|[^|]*\|)?\s*\z/)
        init_indent = ind
        next
      end
      if (h = code.match(/ActiveSupport\.on_load\s*\(?\s*:(\w+)[^{]*?(\bdo\b|\{)(.*)\z/))
        t = lower_hook_target(h[1].to_s)
        rest = h[3].to_s
        if h[2].to_s == "{" && rest.include?("}")
          # one line: `on_load(:x) { include M }`
          inner = rest[0, rest.rindex("}").to_i].to_s.strip
          mm = inner.match(/\A(include|extend|prepend)\s+((::)?[A-Z][\w:]*)\z/)
          if !t.empty? && mm
            placed << "#{t}.#{mm[1]}(#{lower_qualify(mm[2].to_s, nest[i].to_s, defined)})"
            lines[i] = raw.sub(inner, "nil")
            changed = true
          end
          next
        end
        target = t
        block_indent = ind
        next
      end
      next if block_indent < 0 && init_indent < 0
      kind = ""
      mod = ""
      on = block_indent >= 0 ? target : ""
      if block_indent >= 0 && (m = code.match(/\A\s*(include|extend|prepend)\s+((::)?[A-Z][\w:]*)\s*\z/))
        kind = m[1].to_s
        mod = m[2].to_s
      elsif (m = code.match(/\A\s*((::)?[A-Z][\w:]*)\.(include|extend|prepend)\s*\(?\s*((::)?[A-Z][\w:]*)\s*\)?\s*(?:if\s+defined\?\(\s*\1\s*\))?\s*\z/))
        on = m[1].to_s.delete_prefix("::")
        kind = m[3].to_s
        mod = m[4].to_s
      elsif (m = code.match(/\A\s*((::)?[A-Z][\w:]*)\.send\s*\(?\s*:(include|extend|prepend)\s*,\s*((::)?[A-Z][\w:]*)\s*\)?\s*\z/))
        on = m[1].to_s.delete_prefix("::")
        kind = m[3].to_s
        mod = m[4].to_s
      end
      next if kind.empty? || on.empty?
      # (one in an initializer, outside a hook, is placed after the
      # initializers ran: the files they require define its module)
      placed << "#{block_indent >= 0 ? "" : "after:"}#{on}.#{kind}(#{lower_qualify(mod, nest[i].to_s, defined)})"
      lines[i] = (" " * ind) + "nil # placed by rusp build: #{on}.#{kind}\n"
      changed = true
    end
    changed ? lines.join : ""
  end

  # ---- Zeitwerk ---------------------------------------------------------------

  # The `inflect("cli" => "CLI")` pairs of a file.
  #: (String) -> Array[Array[String]]
  def self.lower_inflections(src)
    out = [["", ""]].first(0)
    src.scan(/["'](\w+)["']\s*=>\s*["'](\w+)["']/).each { |m| out << [m[0].to_s, m[1].to_s] }
    out
  end

  #: (String, Array[Array[String]]) -> String
  def self.lower_camelize(seg, infl)
    infl.each { |p| return p[1].to_s if p[0] == seg }
    seg.split("_").map { |w| w.capitalize }.join
  end

  # The Zeitwerk lowering of a gem's file that sets up a loader: answers
  # [new source, generated file name, generated source, the files it
  # requires, one a line] (empty when the
  # file has no loader). root: the gem's require path holding the file.
  #: (String, String, String, String) -> Array[String]
  def self.lower_zeitwerk(src, file, root, gem)
    var = src[/^\s*(\w+)\s*=\s*Zeitwerk::Loader\.for_gem(_extension)?\b/, 1].to_s
    return ["", "", "", ""] if var.empty?
    ext = src.match?(/Zeitwerk::Loader\.for_gem_extension\b/)
    dir = File.dirname(file)
    managed = ext ? File.join(dir, File.basename(file, ".rb")) : dir
    ignored = [""].first(0)
    src.scan(/#{var}\.ignore\(\s*"\#\{__dir__\}\/([^"]+)"\s*\)/).each { |m| ignored << File.join(dir, m[0].to_s) }
    infl = lower_inflections(src)
    files = Dir.glob(File.join(managed, "**/*.rb")).sort.reject do |f|
      f == file || ignored.any? { |ig| f == ig || f.start_with?(ig.chomp(".rb") + "/") || f == ig + ".rb" }
    end
    # what each file defines and needs (superclass, mixins at class level)
    defs = {} #: Hash[String, String]
    needs = {} #: Hash[String, Array[String]]
    all = [""].first(0)
    files.each do |f|
      ls = File.read(f).lines
      lower_constants(ls).each { |c| defs[c[0].to_s] = f unless defs.key?(c[0].to_s) }
    end
    defs.each_key { |k| all << k }
    files.each do |f|
      ls = File.read(f).lines
      nest = lower_nesting(ls)
      req = [""].first(0)
      ls.each_with_index do |raw, i|
        code = gen_strip_comment(raw.chomp)
        names = [""].first(0)
        sm = code.match(/\A\s*class\s+[A-Z][\w:]*\s*<\s*((::)?[A-Z][\w:]*)/)
        names << sm[1].to_s if sm
        mm = code.match(/\A\s*(include|extend|prepend)\s+((::)?[A-Z][\w:]*)\s*\z/)
        names << mm[2].to_s if mm
        names.each do |n|
          q = lower_qualify(n, nest[i].to_s, all)
          d = defs[q]
          req << d if d && d != f && !req.include?(d)
        end
      end
      needs[f] = req
    end
    order = [""].first(0)
    seen = {} #: Hash[String, bool]
    files.each { |f| lower_visit(f, needs, seen, order) }
    # namespaces from directories with no file of their own
    base = ext ? File.basename(dir) : ""
    mods = [""].first(0)
    Dir.glob(File.join(managed, "**/")).sort.each do |d|
      d = d.chomp("/")
      next if d == managed || File.exist?(d + ".rb") || ignored.any? { |ig| d == ig || d.start_with?(ig + "/") }
      rel = d.delete_prefix(dir + "/")
      segs = rel.split("/").map { |s| lower_camelize(s, infl) }
      segs.unshift(lower_camelize(base, infl)) unless base.empty?
      mods << segs.join("::") unless defs.key?(segs.join("::")) # (a class a file defines is not made a module)
    end
    gen_name = "rusp_zeitwerk_#{gem.gsub(/[^\w]/, "_")}"
    gen = +"# Generated by rusp build from #{File.basename(file)}'s Zeitwerk loader: its namespaces and files, eagerly.\n"
    mods.each do |m|
      parts = m.split("::")
      gen << parts.map { |p| "module #{p}" }.join("; ") << "; " << (["end"] * parts.size).join("; ") << "\n"
    end
    order.each { |f| gen << "require #{f.delete_prefix(root + "/").delete_suffix(".rb").dump}\n" }
    out = src.lines.map do |raw|
      code = gen_strip_comment(raw.chomp)
      if code.match?(/\A\s*#{var}\.setup\b/)
        (" " * (code.length - code.lstrip.length)) + "require #{gen_name.dump} # #{var}.setup: rusp build requires the loader's files\n"
      elsif code.match?(/\A\s*#{var}\.eager_load\b/)
        (" " * (code.length - code.lstrip.length)) + "nil # #{var}.eager_load: loaded at setup\n"
      else
        raw
      end
    end
    [out.join, gen_name + ".rb", gen, order.join("\n")]
  end

  #: (String, Hash[String, Array[String]], Hash[String, bool], Array[String]) -> void
  def self.lower_visit(f, needs, seen, order)
    return if seen[f]
    seen[f] = true
    needs[f].to_a.each { |d| lower_visit(d, needs, seen, order) }
    order << f
  end

  # Lowers the found gems' files (hook mixins, Zeitwerk loaders) into
  # build/gems_lowered/NAME-VERSION/ when any changes: the gem's -I roots
  # become the copy's (GemFound#lowered_dir). Fills $rusp_cli_hook_mixins.
  #: (Array[RuspCLI::GemFound]) -> void
  def self.lower_gems(found)
    $rusp_cli_hook_mixins = [""].first(0)
    $rusp_cli_gem_current = [""].first(0)
    # the top-level names each file of the program declares (a guarded
    # require's constant: lower_guarded_requires)
    $rusp_cli_decl_files = [["", ""]].first(0)
    $rusp_cli_named_classes = [""].first(0)
    decl_sources = [""].first(0)
    found.each do |g|
      next if g.bundled || g.dir.empty?
      # (the files the program loads: a generator's `module X` is not the program's)
      if g.paths.empty?
        g.require_paths.each { |p| Dir.glob(File.join(g.dir, p, "**/*.rb")).each { |f| decl_sources << f unless f.include?("/generators/") } }
      else
        g.paths.each { |f| decl_sources << f }
      end
    end
    Dir.glob("{app,lib,config}/**/*.rb").each { |f| decl_sources << f }
    Dir.glob(File.join(RUSP_HOME, "lib", "**/*.rb")).each { |f| decl_sources << f } # (Rusp's own, the API names it declares)
    Dir.glob("*.rb").each { |f| decl_sources << f }
    $rusp_cli_program_text = +""
    decl_sources.each do |f|
      next unless File.file?(f)
      text = File.read(f)
      text.each_line { |l| $rusp_cli_program_text << l unless l.lstrip.start_with?("#") } # (code, not its comments' examples)
      $rusp_cli_program_text << "\n"
      text.scan(/^(?:module|class)\s+(?:::)?([A-Z]\w*)/).each { |m| $rusp_cli_decl_files << [m[0].to_s, File.expand_path(f)] }
      text.scan(NAMED_DEFINE).each { |m| $rusp_cli_named_classes << m[0].to_s.split("::").last.to_s unless $rusp_cli_named_classes.include?(m[0].to_s.split("::").last.to_s) }
    end
    # (the gems' other library files: a method the program reaches through
    # an autoload is defined there; read for the lowerings' definitions)
    found.each do |g|
      next if g.bundled || g.dir.empty? || g.paths.empty?
      g.require_paths.each do |p|
        Dir.glob(File.join(g.dir, p, "**/*.rb")).each do |f|
          next if f.include?("/generators/") || g.paths.include?(f)
          File.read(f).each_line { |l| $rusp_cli_program_text << l unless l.lstrip.start_with?("#") }
          $rusp_cli_program_text << "\n"
        end
      end
    end
    found.each do |g|
      next if g.bundled || g.dir.empty?
      roots = g.require_paths.map { |p| File.join(g.dir, p) }.select { |r| Dir.exist?(r) }
      files = roots.flat_map { |r| Dir.glob(File.join(r, "**/*.rb")) }.sort
      defined = [""].first(0)
      ossl = lower_openssl?(g, files)
      edits = [["", ""]].first(0) # [file, new source]
      extra = [["", "", ""]].first(0) # [root, generated file, source]
      files.each do |f|
        # (the files the program loads: placements only for what runs; a
        # file it may reach another way -- an autoload by a computed path --
        # gets the source lowerings alone)
        runs = g.paths.empty? || g.paths.include?(f)
        next if !runs && f.include?("/generators/")
        src = File.read(f)
        blocks = lower_controller_blocks(src, cb_key(f)) # a concern's callbacks given as blocks
        blocks = lower_current_attributes(blocks, $rusp_cli_gem_current) if blocks.include?("CurrentAttributes")
        blocks = lower_mattr(blocks) if blocks.match?(/^\s*(thread_)?(mattr|cattr)_(accessor|reader|writer)\b/)
        blocks = lower_hash_keys(blocks) if blocks.include?(".keys")
        blocks = lower_try(blocks) if blocks.include?(".try(")
        # (`cookies["k"] = v` in a gem: a Rails cookie, readable by the page's
        # scripts unless the gem says otherwise; an app's own stay HttpOnly)
        blocks = blocks.gsub(/^(\s*)cookies\[([^\]\n]+)\]\s*=(?!=)\s*(?!\{)(.+?)(\s+(?:if|unless)\s.*)?$/) { "#{$1}cookies.set(#{$2}, #{$3}, httponly: false)#{$4}" } if blocks.include?("cookies[")
        # (a gem's session values: Rails keeps any JSON value there, Rusp's
        # session Strings, so a gem's reads and writes go through JSON)
        if blocks.include?("session[")
          blocks = blocks.gsub(/^(\s*)((?:[\w.]+\.)?session)\[([^\]\n]+)\]\s*\|\|=\s*(.+?)(\s+(?:if|unless)\s.*)?$/) do
            "#{$1}#{$2}.rusp_set_value(#{$3}, #{$2}.rusp_value(#{$3}) || (#{$4}))#{$5}"
          end
          blocks = blocks.gsub(/^(\s*)((?:[\w.]+\.)?session)\[([^\]\n]+)\]\s*=(?!=)\s*(.+?)(\s+(?:if|unless)\s.*)?$/) { "#{$1}#{$2}.rusp_set_value(#{$3}, #{$4})#{$5}" }
          blocks = blocks.gsub(/\bsession\[([^\]\n]+)\]/) { "session.rusp_value(#{$1})" }
        end
        # (`request.format.html?`: Rusp's request format is a Symbol)
        blocks = blocks.gsub(/(\brequest\.format)\.(\w+)\?/) { "(#{$1} == :#{$2})" } if blocks.include?("request.format.")
        # (`x.html_safe` in a gem: Rusp's safe HTML, which views emit
        # unescaped; Rusp's String#html_safe answers the String itself)
        blocks = blocks.gsub(/(&?\.)html_safe\b(?![?!])/) { "#{$1}then { |rusp_s| Rusp.raw(rusp_s) }" } if blocks.include?(".html_safe")
        # (`helper MyGem::Helper` in a controller body: a view renders with
        # the controller as its context, so the module is the controller's)
        blocks = blocks.gsub(/^(\s*)helper(\s+|\s*\(\s*)((?:::)?[A-Z][\w:]*)\s*\)?[ \t]*$/) { "#{$1}include #{$3}" } if blocks.match?(/^\s*helper\b/)
        # (a request's header by name, case aside: Rusp::Request#[] and
        # ActionDispatch::Request#[] read it; its headers Hash has lower-case names)
        blocks = blocks.gsub(/(\brequest|@request)\.headers\[([^\]\n]+)\](?!\s*=[^=])/) { "#{$1}[#{$2}]" } if blocks.include?("request.headers[")
        # (a compiled program has no source locations)
        blocks = blocks.gsub(/\.instance_method\(([^()]*)\)\.source_location\b/, " && nil") if blocks.include?(".source_location")
        blocks = lower_identity_hashes(blocks) if blocks.include?(".compare_by_identity")
        blocks = lower_openssl(blocks) if ossl
        blocks = lower_class_settings(blocks)
        blocks = lower_guarded_requires(blocks, roots) if blocks.include?("if defined?(")
        blocks = lower_named_methods(blocks) unless $rusp_cli_named_classes.empty?
        blocks = lower_eval_methods(blocks, found) if blocks.include?("class_eval <<")
        blocks = lower_param_sends(blocks) if blocks.match?(/\bsend\("[^"]*\#\{/)
        blocks = lower_config_calls(blocks) if blocks.include?("(self,")
        # (`include Rails.application.routes.url_helpers` in a controller: the
        # app's route helpers are already every controller's methods)
        blocks = blocks.gsub(/^(\s*)include\s+Rails\.application\.routes\.(url_helpers|mounted_helpers)\s*$/) { "#{$1}nil # (the app's route helpers: Rusp::Controller's own)" } if blocks.include?("application.routes.")
        # (`Mod.send(:autoload, name, path)`: the public method called by name.
        # A send naming autoload makes Spinel take every autoload call of the
        # program as possibly the program's own method, and refuse it)
        blocks = blocks.gsub(/\.(?:public_send|__send__|send)\(\s*:autoload\s*,\s*/, ".autoload(") if blocks.include?(":autoload")
        unless runs
          edits << [f, blocks] if blocks != src
          next
        end
        next unless src.include?("on_load") || src.include?("Zeitwerk::Loader") || src.include?("initializer") || blocks != src
        if defined.empty?
          files.each { |x| lower_constants(File.read(x).lines).each { |c| defined << c[0].to_s } }
        end
        cur = blocks
        hooked = lower_hooks(cur, defined, $rusp_cli_hook_mixins)
        cur = hooked unless hooked.empty?
        root = roots.find { |r| f.start_with?(r + "/") }.to_s
        z = lower_zeitwerk(cur, f, root, g.name)
        unless z[0].to_s.empty?
          cur = z[0].to_s
          extra << [root, z[1].to_s, z[2].to_s]
          # (the loader's files are the program's too: the provided API's feature files are made for their requires)
          z[3].to_s.split("\n").each { |x| g.paths << x unless x.empty? || g.paths.include?(x) }
        end
        edits << [f, cur] if cur != src
      end
      next if edits.empty? && extra.empty?
      dest = File.join(Dir.pwd, "build/gems_lowered", "#{g.name}-#{g.version}")
      system("rm", "-rf", dest)
      mkdir_p(dest)
      g.require_paths.each do |p|
        next unless Dir.exist?(File.join(g.dir, p))
        mkdir_p(File.dirname(File.join(dest, p)))
        system("cp", "-R", File.join(g.dir, p), File.join(dest, p))
      end
      edits.each { |e| File.write(File.join(dest, e[0].to_s.delete_prefix(g.dir + "/")), e[1].to_s) }
      extra.each { |x| File.write(File.join(dest, x[0].to_s.delete_prefix(g.dir + "/"), x[1].to_s), x[2].to_s) }
      g.lowered_dir = dest
    end
  end

  # ---- settings objects' names -------------------------------------------------
  #
  # The provided API's settings objects (the application's configuration,
  # a gem's config, an options object a gem makes) read and write their
  # settings by method. The provided class has no method_missing (a hook
  # there is a candidate of every send Spinel cannot type, and widens what
  # it answers): the build gives it a reader, a writer and a bang reader for
  # each name the app and its gems use on one, read from their sources.

  # Methods the settings classes have themselves (lib/rusp/provided).
  OPTIONS_OWN = %w[each to_h key? middleware after_initialize before_initialize to_prepare initialize class object_id
                   send public_send respond_to? nil? is_a? hash inspect to_s dup freeze frozen? instance_variable_get
                   delete merge merge! except slice include call presence blank? present? empty? size keys values
                   fetch dig select reject map any? to_json tap then]

  OPTIONS_KEYWORDS = %w[alias and begin break case def defined do else elsif end ensure false for if in module next nil not or
                        redo rescue retry return self super then true undef unless until when while yield]

  #: (Array[String]) -> Array[String]
  def self.lower_option_names(files)
    out = [""].first(0)
    files.each do |f|
      next unless File.file?(f)
      src = File.read(f)
      vars = ["config", "configuration"]
      src.scan(/\b([a-z_]\w*)\s*=\s*(?:::)?ActiveSupport::(?:Ordered|Inheritable)Options\.new\b/) { |m| vars << m[0].to_s }
      # (a local holding a settings object read off the configuration)
      src.scan(/^\s*([a-z_]\w*)\s*=\s*[\w:.]*\b(?:config|configuration)\.[a-z_][\w.]*\s*$/) { |m| vars << m[0].to_s }
      src.scan(/\b([a-z_]\w*(?:\.[a-z_]\w*)+)(\(|[ \t]+[:\w"'@\[])?/) do |m|
        parts = m[0].to_s.split(".")
        at = parts.index { |p| vars.include?(p) }
        next if at.nil?
        names = parts[(at + 1)..].to_a
        names.pop unless m[1].nil? # (a call with arguments: a method, not a setting)
        names.each do |n|
          next if n.empty? || OPTIONS_OWN.include?(n) || out.include?(n)
          out << n
        end
      end
    end
    out.sort
  end

  # The accessors, reopening the provided class ("" for none).
  #: (Array[String]) -> String
  def self.lower_options_code(names)
    return "" if names.empty?
    out = +"class ActiveSupport::OrderedOptions # (the settings' names the app and its gems use: cli/lowering.rb)\n"
    names.each do |n|
      next if OPTIONS_KEYWORDS.include?(n)
      # (config.x: the app's own namespace, made on first use)
      out << (n == "x" ? "  def x = (self[\"x\"] ||= ActiveSupport::OrderedOptions.new)\n" : "  def #{n} = self[#{n.dump}]\n")
      out << "  def #{n}=(v)\n    self[#{n.dump}] = v\n  end\n"
      out << "  def #{n}!\n    v = self[#{n.dump}]\n    raise KeyError, #{(":" + n + " is blank").dump} if v.nil?\n    v\n  end\n"
    end
    out << "end\n"
  end

  # The OpenSSL a gem uses, when it is all Rusp's own (lib/rusp/provided/
  # openssl.rb): its `require "openssl"` then loads that file, not Spinel's
  # openssl package (which brings a second Digest and widens the program's
  # types beside Rusp).
  OPENSSL_BY_RUSP = ["OpenSSL::Random.random_bytes"]

  #: (RuspCLI::GemFound, Array[String]) -> bool
  def self.lower_openssl?(g, files)
    req = false
    other = false
    files.each do |f|
      next unless g.paths.empty? || g.paths.include?(f)
      src = File.read(f)
      req = true if src.match?(/^\s*require\s*\(?\s*["']openssl["']/)
      src.scan(/OpenSSL(?:::\w+)*(?:\.\w+)?/).each { |m| other = true unless OPENSSL_BY_RUSP.include?(m.to_s) }
    end
    req && !other
  end

  #: (String) -> String
  def self.lower_openssl(src)
    line = "require_relative #{File.join(RUSP_HOME, "lib/rusp/provided/openssl").dump}"
    src.lines.map { |l| l.match?(/\A\s*require\s*\(?\s*["']openssl["']\s*\)?\s*\z/) ? l[/\A\s*/].to_s + line + "\n" : l }.join
  end

  # A gem's `class X < ActiveSupport::CurrentAttributes`: each `attribute
  # :a, :b` line of its body becomes, on the same line, the readers and
  # writers on the instance and on the class (the class's per-request
  # instance: ActiveSupport::CurrentAttributes.instance). Adds the class to
  # `classes`.
  #: (String, Array[String]) -> String
  # ---- a superclass named by a module setting --------------------------------
  #
  # `class BaseController < MyGem.parent_controller.constantize`: Spinel
  # needs a superclass it can name. A module setting with a literal class
  # name (`mattr_accessor :parent_controller` with `@@parent_controller =
  # "ApplicationController"`, or `default: "..."`), which the app's
  # initializers may set to another literal (`config.parent_controller =
  # "X"`), names it at build time.

  $rusp_cli_class_settings = [["", ""]].first(0) # ["MyGem.parent_controller", "ApplicationController"]

  #: (Array[String], Array[String]) -> void
  def self.lower_class_settings_read(gem_files, app_files)
    out = [["", ""]].first(0)
    gem_files.each do |f|
      next unless File.file?(f)
      mod = ""
      conf = File.read(f).match?(/^\s*class\s+Configuration\b/)
      File.read(f).each_line do |l|
        code = gen_strip_comment(l.chomp)
        if (m = code.match(/\A(module|class)\s+([A-Z]\w*)\b/))
          mod = m[2].to_s if mod.empty?
        end
        next if mod.empty?
        v = code.match(/\A\s*@@(\w+)\s*=\s*["']([A-Z][\w:]*)["']\s*\z/) || code.match(/\A\s*mattr_\w+\s+:(\w+),\s*default:\s*["']([A-Z][\w:]*)["']/)
        out << ["#{mod}.#{v[1]}", v[2].to_s] unless v.nil?
        # (a configuration object's default in its Hash literal, one a line:
        # `parent_controller: "::ApplicationController",`, read as
        # Mod.configuration.parent_controller)
        next unless conf
        c = code.match(/\A\s*(\w+):\s*["']((?:::)?[A-Z][\w:]*)["'],?\s*\z/)
        out << ["#{mod}.configuration.#{c[1]}", c[2].to_s] unless c.nil?
      end
    end
    app_files.each do |f|
      next unless File.file?(f)
      File.read(f).each_line do |l|
        m = gen_strip_comment(l.chomp).match(/\A\s*\w+\.(\w+)\s*=\s*["']([A-Z][\w:]*)["']\s*\z/)
        next if m.nil?
        out.each { |e| e[1] = m[2].to_s if e[0].end_with?(".#{m[1]}") }
      end
    end
    $rusp_cli_class_settings = out
  end

  # Methods a class is given by a name computed at run time and called by
  # that name: `K.send :define_method, name, &block` (with `K.method_defined?
  # name` / `K.send :remove_method, name` around it), then, in K,
  # `respond_to?(name) ? send(name, x) : fallback(x)`. Spinel defines methods
  # by literal names only: the blocks are K's table by name instead
  # (K::RUSP_NAMED_METHODS), the call runs the block on the instance.
  NAMED_DEFINE = /\b([A-Z][\w:]*)\.send\s*\(?\s*:define_method\s*,\s*[a-z_]\w*\s*,\s*&[a-z_]\w*/
  $rusp_cli_named_classes = [""].first(0)

  #: (String) -> String
  def self.lower_named_methods(src)
    out = src
    $rusp_cli_named_classes.each do |leaf|
      k = "(?:[A-Z]\\w*::)*" + leaf
      out = out.gsub(Regexp.new("\\b(" + k + ")\\.send\\s*\\(?\\s*:define_method\\s*,\\s*([a-z_]\\w*)\\s*,\\s*&([a-z_]\\w*)[ \\t]*\\)?")) { "#{$1}::RUSP_NAMED_METHODS[#{$2}.to_s] = #{$3}" }
      out = out.gsub(Regexp.new("\\b(" + k + ")\\.method_defined\\?\\s*\\(?\\s*([a-z_]\\w*)[ \\t]*\\)?")) { "#{$1}::RUSP_NAMED_METHODS.key?(#{$2}.to_s)" }
      out = out.gsub(Regexp.new("\\b(" + k + ")\\.send\\s*\\(?\\s*:remove_method\\s*,\\s*([a-z_]\\w*)[ \\t]*\\)?")) { "#{$1}::RUSP_NAMED_METHODS.delete(#{$2}.to_s)" }
      m = out.match(Regexp.new("^(\\s*)class\\s+" + leaf + "\\b[^\\n]*\\n"))
      next if m.nil?
      # (K itself: the table, and its calls by a computed name)
      ind = m[1].to_s
      head = out[0, m.end(0)].to_s
      body = out[m.end(0)..].to_s
      body = body.gsub(/(?<![\w.])respond_to\?\(\s*([a-z_]\w*)\s*\)/) { "RUSP_NAMED_METHODS.key?(#{$1}.to_s)" }
      body = body.gsub(/(?<![\w.])send\(\s*([a-z_]\w*)\s*,\s*([^()]*?)\)/) { "instance_exec(#{$2}, &RUSP_NAMED_METHODS[#{$1}.to_s])" }
      out = head + ind + "  RUSP_NAMED_METHODS = {} #: Hash[String, Proc]\n\n" + body
    end
    out
  end

  # `KINDS = [String, Integer].to_h { |c| [c, true] }.compare_by_identity`: a
  # Hash keyed by classes, modules or symbols looks a key up the same by
  # identity as by equality, so the call is dropped (Spinel has no identity
  # Hash) -- only where the file shows it: the constant is built from a
  # literal list of constants or symbols, and every lookup in the file
  # indexes it by `x.class`, a constant or a symbol literal. Anything else
  # stays as written, and Spinel refuses it at its line (String keys would
  # otherwise collapse equal strings into one entry).
  #: (String) -> String
  def self.lower_identity_hashes(src)
    lines = src.lines
    lines.each_with_index do |l, i|
      next unless l.include?(".compare_by_identity")
      j = i
      j -= 1 while j > 0 && j > i - 3 && !lines[j].to_s.match?(/^\s*[A-Z][A-Z0-9_]*\s*=/)
      m = lines[j].to_s.match(/^\s*([A-Z][A-Z0-9_]*)\s*=\s*(.*)$/)
      next if m.nil?
      const = m[1].to_s
      stmt = lines[j..i].to_a.join(" ")
      list = stmt.match(/=\s*(?:\[([^\]]*)\]|%i\[([^\]]*)\])/)
      next if list.nil?
      items = list[1].nil? ? list[2].to_s.split : list[1].to_s.split(",").map { |x| x.strip }
      next if items.empty? || !items.all? { |x| x.match?(/\A(?:[A-Z][\w:]*|:\w+|\w+)\z/) && (list[1].nil? || !x.match?(/\A[a-z_]/)) }
      uses = src.scan(Regexp.new("\\b" + const + "\\[([^\\]]*)\\]")).map { |x| x[0].to_s.strip }
      next unless uses.all? { |u| u.match?(/\A(?:[\w.]+\.class|[A-Z][\w:]*|:\w+)\z/) }
      next if src.match?(Regexp.new("\\b" + const + "\\[[^\\]]*\\]\\s*=[^=]"))
      lines[i] = l.sub(".compare_by_identity", "")
    end
    lines.join
  end

  # ActiveSupport's Object#try of a literal name, `x.try(:name)` or
  # `x&.try(:name)`: the call when the receiver answers it, else nil (nil
  # answers nothing). Spelled out on its line as
  # `x.then { |t| t.nil? || !t.respond_to?(:name) ? nil : t.name }`, a
  # method Spinel knows by name at build time; Object#try itself would be
  # a send of a computed name in a method of every object.
  #: (String) -> String
  def self.lower_try(src)
    src.gsub(/(&?\.)try\(\s*:(\w+[?!]?)\s*\)/) do
      n = $2.to_s
      "#{$1}then { |rusp_try| rusp_try.nil? || !rusp_try.respond_to?(:#{n}) ? nil : rusp_try.#{n} }"
    end
  end

  # `NAMES = DEFAULTS.keys.freeze` / `attr_accessor(*DEFAULTS.keys)`, where
  # DEFAULTS is a Hash literal of the same file: the keys spelled out
  # (`%i[a b]`), the literal list Spinel's define_method / attr loops take.
  #: (String) -> String
  def self.lower_hash_keys(src)
    out = src
    src.scan(/^([ \t]*)([A-Z][A-Z0-9_]*)\s*=\s*\{[ \t]*\n/).each do |d|
      ind = d[0].to_s
      const = d[1].to_s
      start = src.index(Regexp.new("^" + ind + const + "\\s*=\\s*\\{[ \\t]*\\n"))
      next if start.nil?
      body_from = src.index("\n", start).to_i + 1
      fin = src.index(Regexp.new("^" + ind + "\\}"), body_from)
      next if fin.nil?
      body = src[body_from...fin].to_s
      kind = ind + "  "
      keys = [""].first(0)
      body.each_line { |l| (km = l.match(Regexp.new("\\A" + kind + "(\\w+):\\s"))) && keys << km[1].to_s }
      next if keys.empty?
      lit = "%i[#{keys.join(" ")}]"
      out = out.gsub(Regexp.new("\\b" + const + "\\.keys(?:\\.freeze)?\\b")) { lit + ".freeze" }
      out = out.gsub(Regexp.new("attr_accessor\\(\\*" + Regexp.escape(lit) + "\\.freeze\\)")) { "attr_accessor(" + keys.map { |k| ":" + k }.join(", ") + ")" }
    end
    out
  end

  # A method that defines methods from text: `def self.add(name)` whose body
  # is `class_eval <<-RUBY ... #{name} ... RUBY`, run at boot for each value
  # the program passes it. Spinel compiles a string class_eval only in a
  # class body, over a literal list: the text moves to the body, stamped out
  # for each value the build knows the parameter takes --
  #   the literal first arguments of every call of a method of that name in
  #   the program (`add_module :lockable, ...` reaching `add_module(name)`),
  #   or, for a mapping's name (`p = p.name`), the routing macro's scopes --
  # and the method keeps the rest of its body. (No values known: as written.)
  $rusp_cli_program_text = +""

  #: (String, Array[GemFound]) -> String
  def self.lower_eval_methods(src, found)
    out = src
    pos = 0
    loop do
      m = out.match(/^([ \t]*)def self\.(\w+)\(([a-z_]\w*)\)[^\n]*\n/, pos)
      break if m.nil?
      ind = m[1].to_s
      name = m[2].to_s
      param = m[3].to_s
      fin = out.index(Regexp.new("^" + ind + "end\\b"), m.end(0))
      break if fin.nil?
      body = out[m.end(0)...fin].to_s
      h = body.match(/^([ \t]*)class_eval\s+<<[-~]([A-Z_]+)([^\n]*)\n(.*?)^[ \t]*\2[ \t]*\n/m)
      if h.nil? || !h[4].to_s.include?("\#{" + param + "}")
        pos = fin
        next
      end
      values = [""].first(0)
      if body.match?(Regexp.new("^\\s*" + param + "\\s*=\\s*" + param + "\\.name\\s*$"))
        route_macros_code(found, Dir.pwd) if $rusp_cli_auth_scopes.empty?
        $rusp_cli_auth_scopes.each { |v| values << v }
      else
        $rusp_cli_program_text.scan(Regexp.new("\\b" + name + "\\s*\\(?\\s*:(\\w+)")).each { |x| values << x[0].to_s unless values.include?(x[0].to_s) }
      end
      if values.empty?
        pos = fin
        next
      end
      hi = h[1].to_s
      text = h[4].to_s.lines.map { |l| l.start_with?(hi) ? l[hi.length..].to_s : l }.join
      const = "RUSPEVAL_" + name.upcase
      stamp = +"\n#{ind}#{const} = %w[#{values.join(" ")}].freeze\n"
      stamp << "#{ind}#{const}.each do |#{param}|\n"
      stamp << "#{ind}  class_eval <<-#{h[2]}, __FILE__, __LINE__ + 1\n"
      text.lines.each { |l| stamp << (l.strip.empty? ? "\n" : "#{ind}    #{l}") }
      stamp << "#{ind}  #{h[2]}\n#{ind}end\n"
      nbody = body[0, h.begin(0)].to_s + "#{hi}nil # (the methods: #{const}, below)\n" + body[h.end(0)..].to_s
      eol = out.index("\n", fin) || out.length
      out = out[0, m.end(0)].to_s + nbody + out[fin...eol].to_s + "\n" + stamp + out[(eol + 1)..].to_s
      pos = m.end(0) + nbody.length + (eol - fin) + stamp.length
    end
    out
  end

  # `Mod.config(self, :pepper, :stretches)` in a module body, where
  #   def self.config(mod, *accessors)
  #     class << mod; attr_accessor :available_configs; end
  #     mod.available_configs = accessors
  #     accessors.each do |accessor|
  #       mod.class_eval <<-METHOD ... #{accessor} ... METHOD
  #     end
  #   end
  # defines the accessors from text at boot: the call becomes the text
  # stamped out in the calling body over the literal list (and the list
  # setting it makes, as the body's own), as Spinel compiles it.
  #: (String) -> String
  def self.lower_config_calls(src)
    out = src
    $rusp_cli_program_text.scan(/^([ \t]*)def self\.(\w+)\(([a-z_]\w*),\s*\*([a-z_]\w*)\)[^\n]*\n([\s\S]*?)^\1end\b/).each do |d|
      name = d[1].to_s
      mod = d[2].to_s
      list = d[3].to_s
      body = d[4].to_s
      h = body.match(Regexp.new(list + "\\.each do \\|(\\w+)\\|\\s*\\n\\s*" + mod + "\\.class_eval\\s+<<[-~]([A-Z_]+)[^\\n]*\\n([\\s\\S]*?)^[ \\t]*\\2[ \\t]*\\n"))
      next if h.nil?
      setting = body.match(Regexp.new("class << " + mod + "; attr_accessor :(\\w+); end"))
      out = out.gsub(Regexp.new("^([ \\t]*)(?:[A-Z][\\w:]*\\.)?" + name + "\\(self,\\s*(:\\w+(?:,\\s*:\\w+)*)\\)[ \\t]*$")) do
        ind = $1.to_s
        syms = $2.to_s.scan(/:(\w+)/).map { |x| x[0].to_s }
        text = h[3].to_s.lines.map { |l| l.strip.empty? ? "\n" : "#{ind}    #{l.lstrip}" }.join
        st = +"#{ind}%w[#{syms.join(" ")}].each do |#{h[1]}|\n#{ind}  class_eval <<-#{h[2]}, __FILE__, __LINE__ + 1\n#{text}#{ind}  #{h[2]}\n#{ind}end"
        st << "\n#{ind}def self.#{setting[1]}\n#{ind}  #{syms.map { |x| ":" + x }.inspect.delete('"')}\n#{ind}end" unless setting.nil?
        st
      end
    end
    out
  end

  # `send("_#{kind}")` in `def run(kind, ...)`, every call of `run` in the
  # program passing a literal (`run(:after_set_user, ...)`): the send names
  # one of the methods those literals spell, chosen by a `case` on the
  # parameter. Spinel calls methods by names it knows at build time.
  # (A value no call spells: as written.)
  #: (String) -> String
  def self.lower_param_sends(src)
    out = +""
    meth = ""
    params = [""].first(0)
    src.each_line do |l|
      d = l.match(/^\s*def\s+(?:self\.)?(\w+[?!]?)\s*\(([^)]*)\)/)
      if d
        meth = d[1].to_s
        params = d[2].to_s.split(",").map { |x| x.strip.sub(/\A[*&]+/, "").sub(/\s*=.*\z/, "") }
      end
      m = l.match(/(?<![\w.])send\("(\w*)\#\{([a-z_]\w*)\}(\w*[?!]?)"((?:\s*,[^()]*)?)\)/)
      if m.nil? || meth.empty? || !params.include?(m[2].to_s)
        out << l
        next
      end
      values = [""].first(0)
      $rusp_cli_program_text.scan(Regexp.new("\\b" + Regexp.escape(meth) + "\\s*\\(?\\s*:(\\w+)")).each { |x| values << x[0].to_s unless values.include?(x[0].to_s) }
      if values.empty?
        out << l
        next
      end
      pre = m[1].to_s
      v = m[2].to_s
      suf = m[3].to_s
      args = m[4].to_s.sub(/\A\s*,\s*/, "")
      call = "(case #{v}.to_s"
      values.each { |x| call << " when #{x.dump} then #{pre}#{x}#{suf}#{args.empty? ? "" : "(#{args})"}" }
      call << " else raise NoMethodError, \"undefined method '#{pre}\#{#{v}}#{suf}'\" end)"
      out << l.sub(m[0].to_s, call)
    end
    out
  end

  # `require "x/adapters/data_mapper" if defined?(DataMapper::Resource)`:
  # the require stays only when something other than the required file
  # declares the constant's top-level name -- the file itself declaring it
  # would make Spinel's defined? true (it never folds a constant a reachable
  # require defines), where at run time the guard is false.
  $rusp_cli_decl_files = [["", ""]].first(0)

  #: (String, Array[String]) -> String
  def self.lower_guarded_requires(src, roots)
    src.lines.map do |l|
      m = gen_strip_comment(l.chomp).match(/\A(\s*)require\s*\(?\s*["']([\w\/.-]+)["']\s*\)?\s+if\s+defined\?\(\s*(?:::)?([A-Z]\w*)(?:::\w+)*\s*\)\s*\z/)
      next l if m.nil?
      target = ""
      roots.each do |r|
        f = File.expand_path(File.join(r, m[2].to_s + ".rb"))
        target = f if target.empty? && File.file?(f)
      end
      next l if target.empty?
      top = m[3].to_s
      elsewhere = $rusp_cli_decl_files.any? { |d| d[0] == top && d[1] != target }
      elsewhere ? l : "#{m[1]}nil # (#{l.strip}: nothing else in the program declares #{top})\n"
    end.join
  end

  # The superclass of each `class X < Mod.setting.constantize` line, named.
  #: (String) -> String
  def self.lower_class_settings(src)
    return src if $rusp_cli_class_settings.empty? || !src.include?("constantize")
    src.lines.map do |l|
      m = l.match(/\A(\s*class\s+[\w:]+\s*<\s*)([A-Z][\w:]*(?:\.\w+)+?)\.(?:rusp_)?constantize\b(.*)\z/m)
      next l if m.nil?
      e = $rusp_cli_class_settings.find { |x| x[0] == m[2].to_s }
      e.nil? ? l : "#{m[1]}#{e[1]}#{m[3]}"
    end.join
  end

  # `mattr_accessor :a, :b` (and mattr_reader / mattr_writer, cattr_*, with
  # `default:`) in a module or class body: on the same line, the class
  # variables and their readers and writers -- on the module and, unless
  # `instance_reader: false` / `instance_writer: false` (or instance_accessor:
  # false), on its instances (defined by name at run time, they would be
  # define_method calls Spinel cannot follow).
  #: (String) -> String
  def self.lower_mattr(src)
    out = +""
    src.each_line do |raw|
      code = gen_strip_comment(raw.chomp)
      m = code.match(/\A(\s*)(?:thread_)?(mattr|cattr)_(accessor|reader|writer)\s*\(?\s*(.*?)\)?\s*\z/)
      if m.nil? || code.include?(" do") || code.include?("{")
        out << raw
        next
      end
      ind = m[1].to_s
      kind = m[3].to_s
      args = m[4].to_s
      names = args.scan(/(?:\A|,)\s*:(\w+)/).map { |x| x[0].to_s }
      if names.empty?
        out << raw
        next
      end
      default = args[/\bdefault:\s*(.+?)\s*(?:,\s*\w+:|\z)/, 1]
      no_ir = args.match?(/\binstance_(reader|accessor):\s*false/)
      no_iw = args.match?(/\binstance_(writer|accessor):\s*false/)
      parts = [""].first(0)
      names.each do |n|
        parts << "@@#{n} = #{default.nil? ? "nil" : default}"
        if kind != "writer"
          parts << "def self.#{n} = @@#{n}"
          parts << "def #{n} = @@#{n}" unless no_ir
        end
        if kind != "reader"
          parts << "def self.#{n}=(v); @@#{n} = v; end"
          parts << "def #{n}=(v); @@#{n} = v; end" unless no_iw
        end
      end
      out << ind << parts.join("; ") << "\n"
    end
    out
  end

  def self.lower_current_attributes(src, classes)
    lines = src.lines
    nest = lower_nesting(lines)
    cur = ""
    cur_ind = -1
    out = +""
    lines.each_with_index do |raw, i|
      code = gen_strip_comment(raw.chomp)
      ind = code.length - code.lstrip.length
      if (m = code.match(/\A\s*class\s+([A-Z][\w:]*)\s*<\s*(::)?ActiveSupport::CurrentAttributes\b/))
        outer = nest[i].to_s
        cur = outer.empty? ? m[1].to_s : "#{outer}::#{m[1]}"
        cur_ind = ind
        classes << cur unless classes.include?(cur)
      elsif cur_ind >= 0 && ind == cur_ind && code.strip == "end"
        cur_ind = -1
      elsif cur_ind >= 0 && (am = code.match(/\A\s*attribute\s+((?::\w+\s*,\s*)*:\w+)\s*(?:,\s*default:.*)?\z/))
        defs = am[1].to_s.scan(/:(\w+)/).map do |x|
          a = x[0].to_s
          "def #{a}; @#{a}; end; def #{a}=(v); @#{a} = v; end; def self.#{a}; instance.#{a}; end; def self.#{a}=(v); instance.#{a} = v; end"
        end
        raw = (" " * ind) + defs.join("; ") + "\n"
      end
      out << raw
    end
    out
  end

  # What the generated program runs to boot the gems: the hooks' placements,
  # Rails.rusp_boot (initializers, load hooks), then the initializers'
  # own placements; the controller callbacks all of these declared on the
  # controller base are then the app's (rusp_callbacks_to_app, in the
  # provided package).
  #: () -> String
  def self.lower_boot_lines
    out = "Rails.rusp_callbacks_mark\n" + lower_mixin_lines + "Rails.rusp_boot\n"
    $rusp_cli_hook_mixins.uniq.each do |l|
      next unless l.start_with?("after:")
      out << lower_placement(l.delete_prefix("after:"))
    end
    roots = $rusp_cli_ctrl_roots
    out << "Rails.rusp_callbacks_to_app(#{roots.inspect})\n" unless roots.empty?
    out
  end

  # The app's controller classes on the framework's base (their chains
  # take a gem's base callbacks: lower_boot_lines), from its sources.
  $rusp_cli_ctrl_roots = [""].first(0)

  #: (Array[String]) -> Array[String]
  def self.lower_controller_roots(files)
    out = [""].first(0)
    files.each do |f|
      File.read(f).scan(/^\s*class\s+([A-Z][\w:]*)\s*<\s*(?:::)?(?:ActionController::(?:Base|API)|Rusp::Controller)\b/) do |m|
        out << m[0].to_s unless out.include?(m[0].to_s)
      end
    end
    out
  end

  # The placements' lines (guarded where the class may not be in the app),
  # and the reset of the gems' CurrentAttributes classes.
  #: () -> String
  def self.lower_mixin_lines
    out = +""
    unless $rusp_cli_gem_current.empty?
      # each request starts with them empty (Rusp.request_begin runs first)
      out << "module Rusp\n  class << self\n    alias_method :rusp_request_begin_own, :request_begin\n  end\n\n"
      out << "  def self.request_begin(get)\n"
      $rusp_cli_gem_current.each { |c| out << "    #{c}.reset\n" }
      out << "    rusp_request_begin_own(get)\n  end\nend\n"
    end
    $rusp_cli_hook_mixins.uniq.each do |l|
      out << lower_placement(l) unless l.start_with?("after:")
    end
    out
  end

  # The framework classes the API's names stand for: a mixin statement
  # names the class itself (Spinel reopens a class it is given by name, not
  # through a constant that holds it).
  LOWER_CLASS_NAMES = { "ActionController::Base" => "Rusp::Controller", "ActionController::API" => "Rusp::Controller",
                        "ActiveRecord::Base" => "Rusp::Record", "ActionMailer::Base" => "Rusp::Mailer",
                        "ActiveJob::Base" => "Rusp::Job" }

  # One placement `K.include M` as the program runs it: on the class K
  # stands for, guarded where K may not be in the app.
  #: (String) -> String
  def self.lower_placement(l)
    on = l[/\A[\w:]+/].to_s
    real = LOWER_CLASS_NAMES[on.delete_prefix("::")]
    line = real.nil? ? l : real + l[on.length..].to_s
    out = on == "ActionController::Base" ? "#{line}\n" : "#{line} if defined?(#{on})\n"
    # (a controller's request is a Rusp::Request; ActionDispatch::Request is
    # the one a middleware makes from the env: a gem's request mixin is both's)
    out << "Rusp::Request#{l[on.length..]}\n" if on.delete_prefix("::") == "ActionDispatch::Request"
    # (a controller module that redefines one of Rusp::Controller's own
    # methods -- redirect_to, render, default_render -- is prepended too: in
    # Rails those live in modules the gem's comes after, so its version,
    # calling super, is the one that runs)
    if real == "Rusp::Controller" && (m = l.match(/\.include\(((?:::)?[A-Z][\w:]*)\)\z/)) && lower_overrides_controller?(m[1].to_s)
      out << "Rusp::Controller.prepend(#{m[1]})\n"
    end
    out
  end

  # Rusp::Controller's own instance methods, by name (read from its sources once).
  $rusp_cli_ctrl_methods = [""].first(0)

  # Does the gem module `mod` (its file: the one that opens `module Last`
  # under its namespace) define a method Rusp::Controller defines itself?
  #: (String) -> bool
  def self.lower_overrides_controller?(mod)
    if $rusp_cli_ctrl_methods.empty?
      Dir.glob(File.join(RUSP_HOME, "lib/rusp/controller/*.rb")).sort.each do |f|
        File.read(f).scan(/^    def ([a-z_]\w*[?!]?)/).each { |x| $rusp_cli_ctrl_methods << x[0].to_s }
      end
    end
    last = mod.split("::").last.to_s
    dispatch_gem_files.each do |f|
      src = File.read(f)
      next unless src.match?(Regexp.new("^\\s*module\\s+" + Regexp.escape(last) + "\\b"))
      return true if src.scan(/^\s*def ([a-z_]\w*[?!]?)/).any? { |x| $rusp_cli_ctrl_methods.include?(x[0].to_s) }
    end
    false
  end
end

module RuspCLI
  # ---- controller blocks as methods ---------------------------------------------
  #
  # A controller's (or a concern's) callbacks, handlers and ETag parts
  # given as blocks become methods the generated dispatch calls by name,
  # on the same line, so line numbers stay:
  #
  #   before_action(only: :show) do |c|       before_action :rusp_cb_1a2b3c_1, only: :show; def rusp_cb_1a2b3c_1; c = self
  #     ...                              ->     ...
  #   end                                     end
  #   after_action :log, if: -> { ok? }      after_action :rusp_cb_1a2b3c_2; def rusp_cb_1a2b3c_2; return unless (ok?); log; end
  #   around_action { |c, a| t { a.call } }   around_action :rusp_cb_1a2b3c_3; def rusp_cb_1a2b3c_3; c = self; a = proc { yield }; t { a.call }; end
  #   rescue_from E do |e| ... end           rescue_from E, with: :rusp_rescue_1a2b3c_4; def rusp_rescue_1a2b3c_4(e)
  #   rescue_from E, with: ->(e) { x }        rescue_from E, with: :rusp_rescue_1a2b3c_5; def rusp_rescue_1a2b3c_5(e) = (x)
  #   etag { current_user&.id }               def rusp_etag_1a2b3c_6 = (current_user&.id)
  #
  # if:/unless: take a Symbol or a block without parameters (or with the
  # controller as its one); a declaration this cannot read is left as written.
  CB_WORDS = %w[before_action after_action around_action prepend_before_action append_before_action prepend_after_action
                append_after_action prepend_around_action append_around_action]

  # The condition of an if:/unless: value as Ruby, "" when it is not one this reads.
  #: (String) -> String
  def self.cb_condition(v)
    v = v.strip
    return v.delete_prefix(":") if v.match?(/\A:[a-z_]\w*[?!]?\z/)
    if (m = v.match(/\A(?:->|proc|lambda)\s*(?:\(\s*(\w*)\s*\)|\{\s*\|\s*(\w*)\s*\|)?\s*\{?\s*(.*?)\s*\}\z/))
      body = m[3].to_s
      prm = m[1].to_s.empty? ? m[2].to_s : m[1].to_s
      return "" if body.empty?
      return prm.empty? ? "(#{body})" : "(#{prm} = self; #{body})"
    end
    ""
  end

  # [the options kept, the guard] of a declaration's options; nil guard when unreadable.
  #: (String) -> Array[String]
  def self.cb_options(opts)
    keep = [""].first(0)
    guard = [""].first(0)
    gems_split_args(opts).each do |o|
      if (m = o.match(/\A(if|unless):\s*(.+)\z/))
        c = cb_condition(m[2].to_s)
        return ["", "?"] if c.empty?
        guard << (m[1].to_s == "if" ? c : "!#{c}")
      else
        keep << o
      end
    end
    [keep.join(", "), guard.join(" && ")]
  end

  # The parameter bindings a block's params get: the controller, then (around) the rest of the chain.
  #: (String, bool) -> String
  def self.cb_binds(params, around)
    ps = params.split(",").map { |p| p.strip }.reject { |p| p.empty? }
    out = +""
    out << "#{ps[0]} = self; " if ps.size > 0
    out << "#{ps[1]} = proc { yield }; " if around && ps.size > 1
    out
  end

  #: (String, String) -> String
  def self.lower_controller_blocks(src, key)
    return src unless src.match?(/_action\b|rescue_from|^\s*etag\b/)
    words = CB_WORDS.join("|")
    n = 0
    out = +""
    body_of = -1     # inside a lowered do-block's body: the block's indentation
    body_indent = -1 # ...and its statements' (a `next` there leaves the method: `return`)
    def_at = [0].first(0) # the indentations of the multi-line defs being read
    src.each_line do |raw|
      line = raw
      code = gen_strip_comment(raw.chomp)
      ind = " " * (code.length - code.lstrip.length)
      if body_of >= 0
        if ind.length == body_of && code.strip.match?(/\Aend\b/)
          body_of = -1
        elsif !code.strip.empty?
          body_indent = ind.length if body_indent < 0
          line = raw.sub(/\bnext\b/, "return") if ind.length == body_indent && code.match?(/\A\s*next\b/)
        end
        out << line
        next
      end
      if code.match?(/\A\s*def\s/) && !code.match?(/\A\s*def\s+[\w.?!]+(\([^)]*\))?\s*=(?!=)/) && !code.match?(/\bend\s*\z/)
        def_at << ind.length
      elsif !def_at.empty? && ind.length == def_at.last && code.strip.match?(/\Aend\b/)
        def_at.pop
      end
      # (a callback block inside a method -- a gem's macro -- closes over the
      # method's locals: left as written, the provided API keeps it as a Proc)
      unless def_at.empty?
        out << line
        next
      end
      if (m = code.match(/\A\s*(#{words})\b\s*(?:\(\s*([^()]*?)\s*\)|([^{(]*?))\s*(do|\{)\s*(?:\|([^|]*)\|)?(.*)\z/)) &&
         (m[4].to_s == "do" ? m[6].to_s.strip.empty? : m[6].to_s.rstrip.end_with?("}"))
        word = m[1].to_s
        o = cb_options((m[2].to_s.empty? ? m[3].to_s : m[2].to_s).strip.delete_suffix(","))
        if o[1] != "?"
          n += 1
          name = "rusp_cb_#{key}_#{n}"
          around = word.include?("around")
          guard = o[1].empty? ? "" : (around ? "return yield unless #{o[1]}; " : "return unless #{o[1]}; ")
          head = "#{ind}#{word} :#{name}#{o[0].empty? ? "" : ", " + o[0]}; def #{name}; #{guard}#{cb_binds(m[5].to_s, around)}"
          if m[4].to_s == "do"
            line = head.rstrip.delete_suffix(";") + "\n"
            body_of = ind.length
            body_indent = -1
          else
            body = m[6].to_s.rstrip.delete_suffix("}").strip
            line = "#{head}#{body}; end\n"
          end
        end
      elsif (m = code.match(/\A\s*(#{words})\s+((?::[a-z_]\w*[?!]?\s*,\s*)+)(.*\b(?:if|unless):.*)\z/))
        word = m[1].to_s
        names = m[2].to_s.scan(/:([a-z_]\w*[?!]?)/).map { |x| x[0].to_s }
        o = cb_options(m[3].to_s)
        if o[1] != "?" && !o[1].empty? && (!word.include?("around") || names.size == 1)
          n += 1
          name = "rusp_cb_#{key}_#{n}"
          body = word.include?("around") ? "return yield unless #{o[1]}; #{names[0]} { yield }" : "return unless #{o[1]}; #{names.join("; ")}"
          line = "#{ind}#{word} :#{name}#{o[0].empty? ? "" : ", " + o[0]}; def #{name}; #{body}; end\n"
        end
      elsif (m = code.match(/\A\s*rescue_from\s+([^{]*?)\s*(?:do\s*(?:\|\s*(\w*)\s*\|)?\s*\z|\{\s*(?:\|\s*(\w*)\s*\|)?(.*)\}\s*\z)/)) && !m[1].to_s.include?("with:")
        n += 1
        name = "rusp_rescue_#{key}_#{n}"
        prm = m[2].to_s.empty? ? m[3].to_s : m[2].to_s
        prm = "rusp_error" if prm.empty?
        klasses = m[1].to_s.strip.delete_suffix(",")
        if code.match?(/\{/) && !code.match?(/\bdo\b\s*(\|[^|]*\|)?\s*\z/)
          line = "#{ind}rescue_from #{klasses}, with: :#{name}; def #{name}(#{prm}) = (#{m[4].to_s.strip})\n"
        else
          line = "#{ind}rescue_from #{klasses}, with: :#{name}; def #{name}(#{prm})\n"
        end
      elsif (m = code.match(/\A\s*rescue_from\s+(.*?),\s*with:\s*(?:->|proc|lambda)\s*(?:\(\s*(\w*)\s*\))?\s*\{\s*(?:\|\s*(\w*)\s*\|)?(.*)\}\s*\z/))
        n += 1
        name = "rusp_rescue_#{key}_#{n}"
        prm = m[2].to_s.empty? ? m[3].to_s : m[2].to_s
        prm = "rusp_error" if prm.empty?
        line = "#{ind}rescue_from #{m[1]}, with: :#{name}; def #{name}(#{prm}) = (#{m[4].to_s.strip})\n"
      elsif (m = code.match(/\A\s*etag\s*(?:\{\s*(.*)\}\s*|do\s*)\z/))
        n += 1
        name = "rusp_etag_#{key}_#{n}"
        line = m[1].nil? || code.match?(/\bdo\s*\z/) ? "#{ind}def #{name}\n" : "#{ind}def #{name} = (#{m[1].to_s.strip})\n"
      end
      out << line
    end
    out
  end

  # The key a file's generated names carry (stable: the dispatch's scan and
  # the compiled copy name the same methods).
  #: (String) -> String
  def self.cb_key(file)
    Rusp::Digest::SHA256.hexdigest(file.sub(/\A#{Regexp.escape(Dir.pwd)}\//, ""))[0, 6]
  end

  # ---- routing macros a gem adds to the router --------------------------------
  #
  # `devise_for :users, path: "accounts"` in config/routes.rb: the macro the
  # authentication gem adds to the router builds its routes at boot from the
  # model's module list, through names it computes. The build reads the same
  # facts -- the model's `<macro> :mod, ...` list, the gem's module table
  # (`add_module :name, controller: :c, route: { kind: ... }`), the call's
  # literal options -- and writes build/route_macros.rb: the macro on
  # Rusp::Router with each resource's routes as literal route calls, the
  # gem's own add_mapping with the call's options, and a constraint that
  # puts the resource's mapping in the request's env (as the gem's scope
  # does). The scopes (singular names) are kept for the session lowering.
  $rusp_cli_auth_scopes = [""].first(0)

  # The option `key: "text"` of an options source ("" when absent).
  #: (String, String) -> String
  def self.macro_opt(src, key)
    m = src.match(Regexp.new("(?<![\\w])" + key + ":\\s*(?:[\"']([^\"']*)[\"']|:(\\w+))"))
    return "" if m.nil?
    m[1].nil? ? m[2].to_s : m[1].to_s
  end

  # The option `key: :a` / `key: [:a, :b]` as names.
  #: (String, String) -> Array[String]
  def self.macro_opt_list(src, key)
    out = [""].first(0)
    m = src.match(Regexp.new("(?<![\\w])" + key + ":\\s*(?::(\\w+)|\\[([^\\]]*)\\])"))
    return out if m.nil?
    if m[1].nil?
      m[2].to_s.scan(/:(\w+)/).each { |x| out << x[0].to_s }
    else
      out << m[1].to_s
    end
    out
  end

  # The option `key: { a: "x", b: "y" }` as pairs.
  #: (String, String) -> Hash[String, String]
  def self.macro_opt_pairs(src, key)
    out = { "" => "" }
    out.delete("")
    m = src.match(Regexp.new("(?<![\\w])" + key + ":\\s*\\{([^}]*)\\}"))
    return out if m.nil?
    m[1].to_s.scan(/(\w+):\s*["']([^"']*)["']/).each { |x| out[x[0].to_s] = x[1].to_s }
    out
  end

  # Each statement of src that starts with `word ` (continued while a line
  # ends with a comma), comments dropped.
  #: (String, String) -> Array[String]
  def self.macro_statements(src, word)
    out = [""].first(0)
    cur = ""
    open = false
    src.lines.each do |l|
      t = gen_strip_comment(l.chomp).strip
      if open
        cur = cur + " " + t
      elsif t.start_with?(word + " ") || t.start_with?(word + "(")
        cur = t
        open = true
      end
      next unless open
      next if cur.end_with?(",")
      out << cur
      open = false
    end
    out
  end

  # A path segment of the macro's resource: path_names: renames it.
  #: (Hash[String, String], String) -> String
  def self.macro_seg(pn, key)
    v = pn[key]
    v.nil? ? key : v
  end

  # The gem's module table, in its order: [module, controller, route kind].
  #: (String) -> Array[Array[String]]
  def self.auth_module_table(gem_dir)
    out = [["", "", ""]].first(0)
    f = File.join(gem_dir, "lib", File.basename(gem_dir).sub(/-[\d.]+\z/, ""), "modules.rb")
    return out unless File.file?(f)
    File.read(f).lines.each do |l|
      m = l.match(/\badd_module\s+:(\w+)(.*)$/)
      next if m.nil?
      rest = m[2].to_s
      c = rest.match(/controller:\s*:(\w+)/)
      r = rest.match(/route:\s*(?:\{\s*(\w+):|:(\w+))/)
      kind = r.nil? ? "" : (r[1].nil? ? r[2].to_s : r[1].to_s)
      out << [m[1].to_s, c.nil? ? "" : c[1].to_s, kind]
    end
    out
  end

  #: (Array[GemFound], String) -> String
  def self.route_macros_code(found, root)
    $rusp_cli_auth_scopes = [""].first(0)
    routes = File.join(root, "config/routes.rb")
    return "" unless File.file?(routes)
    rsrc = File.read(routes)
    return "" unless rsrc.match?(/^\s*devise_for\b/)
    gem = found.find { |g| g.name == "devise" && !g.dir.empty? }
    return "" if gem.nil?
    table = auth_module_table(gem.dir)
    return "" if table.empty?
    out = +"# Generated by `rusp build` from config/routes.rb and the models. Do not edit.\n"
    out << "module Rusp\n"
    out << "  # (the resource's mapping in the request's env, as the macro's scope puts it)\n"
    out << "  class AuthMappingConstraint < RouteConstraint\n"
    out << "    def initialize(name)\n      @name = name\n    end\n\n"
    out << "    def matches?(request)\n      request.env[\"devise.mapping\"] = Devise.mappings[@name]\n      true\n    end\n\n"
    out << "    def describe\n      \"mapping \#{@name}\"\n    end\n  end\n\n"
    out << "  class Router\n"
    out << "    def devise_for(*resources, **options)\n"
    out << "      resources.each do |r|\n"
    out << "        n = r.to_s\n"
    via_default = ""
    Dir.glob(File.join(root, "config/initializers/*.rb")).sort.each do |f|
      v = File.read(f).match(/^\s*\w+\.sign_out_via\s*=\s*:(\w+)/)
      via_default = v[1].to_s unless v.nil?
    end
    via_default = "delete" if via_default.empty?
    macro_statements(rsrc, "devise_for").each do |st|
      body = st.sub(/\Adevise_for\s*\(?\s*/, "").sub(/\)\s*\z/, "")
      names = [""].first(0)
      rest = body
      loop do
        m = rest.match(/\A:(\w+)\s*,?\s*/)
        break if m.nil?
        names << m[1].to_s
        rest = rest[m[0].length..].to_s
      end
      opts = rest.strip
      names.each do |name|
        cls = macro_opt(opts, "class_name")
        cls = camelize(singularize(name)) if cls.empty?
        sing = macro_opt(opts, "singular")
        sing = singularize(name) if sing.empty?
        path = macro_opt(opts, "path")
        path = name if path.empty?
        mod = macro_opt(opts, "module")
        mod = "devise" if mod.empty?
        via = macro_opt(opts, "sign_out_via")
        via = via_default if via.empty?
        pn = macro_opt_pairs(opts, "path_names")
        ctrls = macro_opt_pairs(opts, "controllers")
        skip = macro_opt_list(opts, "skip").map { |x| singularize(x) }
        only = macro_opt_list(opts, "only").map { |x| singularize(x) }
        model = File.join(root, "app/models", underscore(cls) + ".rb")
        mods = [""].first(0)
        if File.file?(model)
          macro_statements(File.read(model), "devise").each { |d| d.scan(/(?<![\w:]):(\w+)/).each { |x| mods << x[0].to_s } }
        end
        kinds = [["", ""]].first(0) # [route kind, controller key]
        table.each do |t|
          next unless mods.include?(t[0]) && !t[2].empty?
          next if kinds.any? { |k| k[0] == t[2] }
          next if skip.include?("all") || skip.include?(t[2])
          next if !only.empty? && !only.include?(t[2])
          kinds << [t[2], t[1]]
        end
        $rusp_cli_auth_scopes << sing unless $rusp_cli_auth_scopes.include?(sing)
        out << "        if n == #{name.dump}\n"
        out << "          Devise.add_mapping(:#{name}, {#{opts}})\n"
        out << "          constraints(AuthMappingConstraint.new(:#{sing})) do\n"
        base = "/" + path
        kinds.each do |k|
          ctrl = ctrls[k[1]]
          ctrl = "#{mod}/#{k[1]}" if ctrl.nil?
          case k[0]
          when "session"
            si = base + "/" + macro_seg(pn, "sign_in")
            out << "            get #{si.dump}, to: #{(ctrl + "#new").dump}, as: #{"new_#{sing}_session".dump}\n"
            out << "            post #{si.dump}, to: #{(ctrl + "#create").dump}, as: #{"#{sing}_session".dump}\n"
            out << "            match #{(base + "/" + macro_seg(pn, "sign_out")).dump}, to: #{(ctrl + "#destroy").dump}, via: [:#{via}], as: #{"destroy_#{sing}_session".dump}\n"
          when "password", "confirmation", "unlock"
            b = base + "/" + macro_seg(pn, k[0])
            out << "            get #{(b + "/new").dump}, to: #{(ctrl + "#new").dump}, as: #{"new_#{sing}_#{k[0]}".dump}\n"
            if k[0] == "password"
              out << "            get #{(b + "/edit").dump}, to: #{(ctrl + "#edit").dump}, as: #{"edit_#{sing}_password".dump}\n"
              out << "            patch #{b.dump}, to: #{(ctrl + "#update").dump}, as: #{"#{sing}_password".dump}\n"
              out << "            put #{b.dump}, to: #{(ctrl + "#update").dump}\n"
              out << "            post #{b.dump}, to: #{(ctrl + "#create").dump}\n"
            else
              out << "            get #{b.dump}, to: #{(ctrl + "#show").dump}, as: #{"#{sing}_#{k[0]}".dump}\n"
              out << "            post #{b.dump}, to: #{(ctrl + "#create").dump}\n"
            end
          when "registration"
            r = pn["registration"]
            b = r.nil? || r.empty? ? base : base + "/" + r
            out << "            get #{(b + "/" + macro_seg(pn, "cancel")).dump}, to: #{(ctrl + "#cancel").dump}, as: #{"cancel_#{sing}_registration".dump}\n"
            out << "            get #{(b + "/" + macro_seg(pn, "sign_up")).dump}, to: #{(ctrl + "#new").dump}, as: #{"new_#{sing}_registration".dump}\n"
            out << "            get #{(b + "/" + macro_seg(pn, "edit")).dump}, to: #{(ctrl + "#edit").dump}, as: #{"edit_#{sing}_registration".dump}\n"
            out << "            patch #{b.dump}, to: #{(ctrl + "#update").dump}, as: #{"#{sing}_registration".dump}\n"
            out << "            put #{b.dump}, to: #{(ctrl + "#update").dump}\n"
            out << "            delete #{b.dump}, to: #{(ctrl + "#destroy").dump}\n"
            out << "            post #{b.dump}, to: #{(ctrl + "#create").dump}\n"
          else
            status("warning", "#{name}: the #{k[0]} routes of the routing macro are not generated (add them to config/routes.rb)")
          end
        end
        out << "          end\n        end\n"
      end
    end
    out << "      end\n      nil\n    end\n  end\nend\n"
    out
  end
end
