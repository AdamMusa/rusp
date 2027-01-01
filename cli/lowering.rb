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
  # The app's own (app/models/current.rb), lowered the same way.
  $rusp_cli_app_current = [""].first(0)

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
    found.each do |g|
      next if g.bundled || g.dir.empty?
      roots = g.require_paths.map { |p| File.join(g.dir, p) }.select { |r| Dir.exist?(r) }
      files = roots.flat_map { |r| Dir.glob(File.join(r, "**/*.rb")) }.sort
      defined = [""].first(0)
      ossl = lower_openssl?(g, files)
      edits = [["", ""]].first(0) # [file, new source]
      extra = [["", "", ""]].first(0) # [root, generated file, source]
      files.each do |f|
        # (the files the program loads: placements only for what runs)
        next unless g.paths.empty? || g.paths.include?(f)
        src = File.read(f)
        blocks = lower_controller_blocks(src, cb_key(f)) # a concern's callbacks given as blocks
        blocks = lower_current_attributes(blocks, $rusp_cli_gem_current) if blocks.include?("CurrentAttributes")
        blocks = lower_openssl(blocks) if ossl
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

  # config_vars: also the names read off a configuration (config.x.y), as
  # a gem's Railtie reads them; false for the app's own settings objects
  # alone (ActiveSupport::OrderedOptions.new), its configuration being Rusp's.
  #: (Array[String], ?bool) -> Array[String]
  def self.lower_option_names(files, config_vars = true)
    out = [""].first(0)
    files.each do |f|
      next unless File.file?(f)
      src = File.read(f)
      vars = config_vars ? ["config", "configuration"] : [""].first(0)
      src.scan(/\b([a-z_]\w*)\s*=\s*(?:::)?ActiveSupport::(?:Ordered|Inheritable)Options\.new\b/) { |m| vars << m[0].to_s }
      # (a local holding a settings object read off the configuration)
      src.scan(/^\s*([a-z_]\w*)\s*=\s*[\w:.]*\b(?:config|configuration)\.[a-z_][\w.]*\s*$/) { |m| vars << m[0].to_s } if config_vars
      # (a name may be upper-case: options.GITHUB_CLIENT_ID = ...)
      src.scan(/\b([a-z_]\w*(?:\.[A-Za-z_]\w*)+)(\(|[ \t]+[:\w"'@\[])?/) do |m|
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
      elsif cur_ind >= 0 && (dm = code.match(/\A\s*delegate\s+((?::\w+[?!]?\s*,\s*)+)to:\s*:(\w+)(.*)\z/))
        # delegate :user, to: :session, allow_nil: true: on the instance and the class
        to = dm[2].to_s
        nil_ok = dm[3].to_s.match?(/allow_nil:\s*true/)
        defs = dm[1].to_s.scan(/:(\w+[?!]?)/).map do |x|
          a = x[0].to_s
          body = nil_ok ? "t = #{to}; t.nil? ? nil : t.#{a}" : "#{to}.#{a}"
          "def #{a}; #{body}; end; def self.#{a}; instance.#{a}; end"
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
    out << lower_current_reset_lines($rusp_cli_gem_current + $rusp_cli_app_current)
    $rusp_cli_hook_mixins.uniq.each do |l|
      out << lower_placement(l) unless l.start_with?("after:")
    end
    out
  end

  # Each request starts with the CurrentAttributes classes empty
  # (Rusp.request_begin runs first); "" for none.
  #: (Array[String]) -> String
  def self.lower_current_reset_lines(classes)
    return "" if classes.empty?
    out = +"module Rusp\n  class << self\n    alias_method :rusp_request_begin_own, :request_begin\n  end\n\n"
    out << "  def self.request_begin(get)\n"
    classes.uniq.each { |c| out << "    #{c}.reset\n" }
    out << "    rusp_request_begin_own(get)\n  end\nend\n"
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
    on == "ActionController::Base" ? "#{line}\n" : "#{line} if defined?(#{on})\n"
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
    return src unless src.match?(/_action\b|rescue_from|^\s*etag\b|^\s*rate_limit\b/)
    rl_names = [""].first(0) # the file's rate_limit with: handlers (rusp_rate_limit_with)
    words = CB_WORDS.join("|")
    n = 0
    out = +""
    body_of = -1     # inside a lowered do-block's body: the block's indentation
    body_indent = -1 # ...and its statements' (a `next` there leaves the method: `return`)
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
      elsif (m = code.match(/\A\s*rate_limit\b\s*\(?(.*?),\s*with:\s*(?:->|proc|lambda)\s*(?:\(\s*\))?\s*\{(.*)\}\s*(,.*?)?\)?\s*\z/))
        # rate_limit to: 10, within: 3.minutes, with: -> { redirect_to ... }: the
        # handler a method, run by name over the limit (Controller#rusp_rate_limit_with)
        n += 1
        name = "rusp_rl_#{key}_#{n}"
        rl_names << name
        cases = rl_names.map { |x| "h == #{x.dump} ? (#{x}; true) : " }.join
        line = "#{ind}rate_limit #{m[1]}, with: :#{name}#{m[3]}; def #{name}; #{m[2].to_s.strip}; end; " \
               "def rusp_rate_limit_with(h) = (#{cases}super)\n"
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

  # x.try(:name) / x.try(:name, arg) / x.try!(:name) (Object#try
  # Object#try, a send of the name) with a literal name: x&.name(arg).
  # (A receiver without the method raises instead of answering nil.)
  #: (String) -> String
  def self.lower_try(src)
    return src unless src.include?(".try")
    # (x&.try(:name) too: one safe navigation, not `&&.`)
    src.gsub(/&?\.try!?\(\s*:(\w+[?!]?)\s*\)/) { "&.#{$1}" }
       .gsub(/&?\.try!?\(\s*:(\w+[?!]?)\s*,\s*/) { "&.#{$1}(" }
       .gsub(/&?\.try!?\s+:(\w+[?!]?)\b/) { "&.#{$1}" }
  end

  # `delegate :name, :email, to: :author, prefix: true, allow_nil: true`
  # (Module#delegate) in any class: the methods written out,
  # on the same line (a call over several lines: its other lines blank).
  #: (String) -> String
  def self.lower_delegate(src)
    return src unless src.match?(/^\s*delegate\s+:/)
    lines = src.lines
    out = lines.map { |l| l }
    i = 0
    while i < lines.size
      code = gen_strip_comment(lines[i].chomp)
      m = code.match(/\A(\s*)delegate\s+(.*)\z/)
      if m.nil? || !m[2].to_s.start_with?(":")
        i += 1
        next
      end
      stmt = m[2].to_s
      j = i
      while stmt.rstrip.end_with?(",") && j + 1 < lines.size
        j += 1
        stmt = stmt + " " + gen_strip_comment(lines[j].chomp).strip
      end
      to = stmt[/\bto:\s*:?(@?@?\w+[?!]?)/, 1].to_s
      if to.empty?
        i = j + 1
        next
      end
      pm = stmt.match(/\bprefix:\s*(true|false|:(\w+)|"(\w+)")/)
      pre = ""
      unless pm.nil? || pm[1].to_s == "false"
        pre = (pm[1].to_s == "true" ? to.delete_prefix("@").delete_prefix("@") : (pm[2] || pm[3]).to_s) + "_"
      end
      nil_ok = stmt.match?(/\ballow_nil:\s*true/)
      priv = stmt.match?(/\bprivate:\s*true/)
      names = stmt.sub(/,\s*\w+:.*\z/, "").scan(/:(\w+[?!=]?)/).map { |x| x[0].to_s }
      defs = names.map do |n|
        target = nil_ok ? "(t = #{to}; t.nil? ? nil : t.#{n}(*rusp_a, **rusp_k, &rusp_b))" : "#{to}.#{n}(*rusp_a, **rusp_k, &rusp_b)"
        if n.end_with?("=")
          "def #{pre}#{n}(v); #{nil_ok ? "t = #{to}; t.nil? ? nil : t.#{n.delete_suffix("=")} = v" : "#{to}.#{n.delete_suffix("=")} = v"}; end"
        else
          "def #{pre}#{n}(*rusp_a, **rusp_k, &rusp_b); #{target}; end"
        end
      end
      line = m[1].to_s + defs.join("; ")
      line += "; private " + names.map { |n| ":#{pre}#{n}" }.join(", ") if priv && !names.empty?
      out[i] = line + "\n"
      ((i + 1)..j).each { |x| out[x] = "\n" }
      i = j + 1
    end
    out.join
  end

  # The model modules a plain class mixes in to act like a model
  # (form objects, searches): Rusp::Record has what they give.
  ACTIVE_MODEL_MIXINS = %w[Model API Validations Validations::Callbacks Attributes AttributeAssignment Conversion Naming
                           Dirty Serializers::JSON Serialization Translation]

  # A plain class of app/models that includes ActiveModel::Model (or API,
  # Validations, Attributes) becomes a model without a table: `class Contact`
  # is written `class Contact < ApplicationRecord`, so validations, errors,
  # callbacks, attribute assignment, `attribute :x, :integer` and
  # model_name work as a model's do, and its mixin lines become blank. A class
  # that defines its own `initialize` sets the model up first (the
  # initialize needs no super call). Line for line.
  #: (String, String) -> String
  def self.lower_active_model(src, base)
    return src unless src.match?(/^\s*(include|extend)\s+(::)?ActiveModel::(Model|API|Validations|Attributes)\b/)
    out = +""
    depth_class = -1
    src.each_line do |line|
      code = gen_strip_comment(line.chomp)
      ind = code.length - code.lstrip.length
      if depth_class < 0 && (m = code.match(/\A(\s*)class\s+([A-Z][\w:]*)\s*\z/))
        out << "#{m[1]}class #{m[2]} < #{base}\n"
        depth_class = ind
        next
      end
      if (m = code.match(/\A\s*(include|extend)\s+(::)?ActiveModel::([\w:]+)\s*\z/)) && ACTIVE_MODEL_MIXINS.include?(m[3].to_s)
        out << "\n"
        next
      end
      if depth_class >= 0 && ind == depth_class + 2 && code.match?(/\A\s*def\s+initialize\b/) && !code.match?(/;|\bend\s*\z/) && code.count("(") == code.count(")")
        out << line.chomp << "; rusp_model_setup\n"
        next
      end
      out << line
    end
    out
  end

  # request.headers[NAME] in the app's code: a request's headers answer a name
  # in any spelling ("Authorization", "authorization", "HTTP_AUTHORIZATION",
  # "CONTENT_TYPE"); Rusp's request keeps each header under its lower-case
  # name. A literal name is written as that key; any other expression goes
  # through Rusp::Request.header_key at run time.
  #: (String) -> String
  def self.lower_request_headers(src)
    return src unless src.include?("headers[")
    out = +""
    src.each_line do |line|
      code = gen_strip_comment(line.chomp)
      unless code.include?("request.headers[")
        out << line
        next
      end
      l = line.gsub(/\b(request\.headers\s*\[\s*)(["'])([A-Za-z0-9_-]+)\2(\s*\])/) { "#{$1}#{$2}#{lower_header_key($3.to_s)}#{$2}#{$4}" }
      res = +""
      pos = 0
      while (i = l.index(/\brequest\.headers\s*\[(?!\s*["'][A-Za-z0-9_-]*["']\s*\])/, pos))
        open = l.index("[", i).to_i
        depth = 0
        j = open
        while j < l.length
          c = l[j].to_s
          depth += 1 if c == "[" || c == "("
          depth -= 1 if c == "]" || c == ")"
          break if depth == 0
          j += 1
        end
        break if j >= l.length # (an expression across lines: left as it is)
        res << l[pos...open].to_s << "[Rusp::Request.header_key(" << l[(open + 1)...j].to_s << ")]"
        pos = j + 1
      end
      res << l[pos..].to_s
      out << res
    end
    out
  end

  # A header name as Rusp::Request keys it (Rusp::Request.header_key at build time).
  #: (String) -> String
  def self.lower_header_key(n)
    return n.delete_prefix("HTTP_").downcase.tr("_", "-") if n.start_with?("HTTP_")
    return n.downcase.tr("_", "-") if n == "CONTENT_TYPE" || n == "CONTENT_LENGTH"
    n.downcase
  end
end

module RuspCLI
  # `STATUSES.each { |s| define_method(:"#{s}?") { status == s } }` (and the
  # do ... end form, a Hash's each with two names) over a literal constant
  # of the same file (%w[...], %i[...], ["a", :b], { a: :b }): one def per
  # element, with the element written in, which Spinel compiles. A loop of
  # another shape is left as it is (the metaprogramming check lists it).
  #: (String) -> String
  def self.lower_define_method_loops(src)
    return src unless (src.include?("define_method") || src.include?("define_singleton_method")) && src.include?(".each")
    consts = { "" => [["", ""]] }
    consts.delete("")
    all = src.lines
    all.each_with_index do |l, li|
      code = gen_strip_comment(l.chomp)
      m = code.match(/\A\s*([A-Z][A-Z0-9_]*)\s*=\s*(%[wi]\[[^\]]*\]|\[[^\]]*\]|\{[^}]*\})(?:\.freeze)?\s*\z/)
      if m
        vals = dm_literal_elements(m[2].to_s)
        consts[m[1].to_s] = vals unless vals.nil?
        next
      end
      # a Hash over several lines: its keys (the values are not read)
      hm = code.match(/\A(\s*)([A-Z][A-Z0-9_]*)\s*=\s*\{\s*\z/)
      next if hm.nil?
      keys = [["", ""]].first(0)
      k = li + 1
      inner = hm[1].to_s + "  "
      while k < all.size && !all[k].chomp.match?(/\A#{hm[1]}\}/)
        t = all[k].chomp
        if t.start_with?(inner) && !t.start_with?(inner + " ")
          km = t.strip.match(/\A(?:"([^"#\\]+)"\s*=>|'([^'\\]+)'\s*=>|(\w+):\s|:(\w+)\s*=>)/)
          if km
            keys << (km[1] || km[2] ? [(km[1] || km[2]).to_s, "s", "", "?"] : [(km[3] || km[4]).to_s, "y", "", "?"])
          end
        end
        k += 1
      end
      consts[hm[2].to_s] = keys unless keys.empty?
    end
    return src if consts.empty?
    lines = src.lines
    out = [""].first(0)
    i = 0
    while i < lines.size
      line = lines[i]
      code = gen_strip_comment(line.chomp)
      hm = code.match(/\A(\s*)([A-Z][A-Z0-9_]*)\.each(?:_pair)?\s*(\{|do)\s*\|\s*(\w+)\s*(?:,\s*(\w+)\s*)?\|\s*(.*)\z/)
      vals = hm.nil? ? nil : consts[hm[2].to_s]
      if vals.nil?
        out << line
        i += 1
        next
      end
      ind = hm[1].to_s
      a = hm[4].to_s
      b = hm[5].to_s
      if hm[3].to_s == "{"
        dm = hm[6].to_s.match(/\Adefine_(singleton_)?method\(\s*(.+?)\s*\)\s*\{\s*(?:\|([^|]*)\|)?\s*(.*?)\s*\}\s*\}\s*\z/)
        defs = dm.nil? ? nil : dm_defs(vals, a, b, dm[2].to_s, dm[3].to_s, [dm[4].to_s], !dm[1].nil?)
        if defs.nil?
          out << line
        else
          out << ind + defs.map { |d| d.join("; ") }.join("; ") + "\n"
        end
        i += 1
        next
      end
      # CONST.each do |x| / define_method(NAME) do |params| (or { ... }) / ... / end / end
      j = i + 1
      j += 1 while j < lines.size && lines[j].strip.empty?
      inner = j < lines.size ? gen_strip_comment(lines[j].chomp) : ""
      one = inner.match(/\A(\s*)define_(?:singleton_)?method\(\s*(.+?)\s*\)\s*\{\s*(?:\|([^|]*)\|)?\s*(.*?)\s*\}\s*\z/)
      blk = inner.match(/\A(\s*)define_(?:singleton_)?method\(\s*(.+?)\s*\)\s*do\s*(?:\|([^|]*)\|)?\s*\z/)
      singleton = inner.include?("define_singleton_method")
      body = [""].first(0)
      k = -1
      if one
        k = j + 1
        body << one[4].to_s
        name_expr = one[2].to_s
        params = one[3].to_s
      elsif blk
        dind = blk[1].to_s
        k = j + 1
        while k < lines.size && !(lines[k].chomp.start_with?(dind + "end") && lines[k].strip.match?(/\Aend\b/) && lines[k].length - lines[k].lstrip.length == dind.length)
          body << lines[k].chomp.delete_prefix(dind + "  ")
          k += 1
        end
        k += 1
        name_expr = blk[2].to_s
        params = blk[3].to_s
      end
      k += 1 while k >= 0 && k < lines.size && lines[k].strip.empty?
      closes = k >= 0 && k < lines.size && lines[k].strip == "end" && lines[k].length - lines[k].lstrip.length == ind.length
      defs = closes ? dm_defs(vals, a, b, name_expr.to_s, params.to_s, body, singleton) : nil
      if defs.nil?
        out << line
        i += 1
        next
      end
      defs.each do |d|
        out << ind + d[0] + "\n"
        d[1..-2].to_a.each { |bl| out << (bl.strip.empty? ? "\n" : ind + "  " + bl.strip + "\n") }
        out << ind + "end\n"
      end
      i = k + 1
    end
    out.join
  end

  # The elements of a literal: [[text, kind]] ("s" a String, "y" a
  # Symbol; a Hash: [[key, kind, value, kind]]), or nil for anything else.
  #: (String) -> Array[Array[String]]?
  def self.dm_literal_elements(lit)
    if (m = lit.match(/\A%([wi])\[(.*)\]\z/))
      return m[2].to_s.split.map { |w| [w, m[1].to_s == "w" ? "s" : "y"] }
    end
    inner = lit[1..-2].to_s.strip
    return [] if inner.empty?
    items = inner.split(",").map(&:strip)
    if lit.start_with?("[")
      out = [["", ""]].first(0)
      items.each do |it|
        e = dm_scalar(it)
        return nil if e.nil?
        out << e
      end
      return out
    end
    out = [["", ""]].first(0)
    items.each do |it|
      km = it.match(/\A(?::?(\w+):|:(\w+)\s*=>)\s*(.+)\z/)
      return nil if km.nil?
      v = dm_scalar(km[3].to_s)
      return nil if v.nil?
      out << [(km[1] || km[2]).to_s, "y", v[0].to_s, v[1].to_s]
    end
    out
  end

  #: (String) -> Array[String]?
  def self.dm_scalar(t)
    return [t[1..].to_s, "y"] if t.match?(/\A:\w+[?!]?\z/)
    return [t[1..-2].to_s, "s"] if t.match?(/\A"[^"\\#]*"\z/) || t.match?(/\A'[^'\\]*'\z/)
    nil
  end

  # One def per element: [["def name(params)", body lines..., "end"]], or
  # nil when the name is not a literal's or the body is not plain.
  #: (Array[Array[String]], String, String, String, String, Array[String], ?bool) -> Array[Array[String]]?
  def self.dm_defs(vals, a, b, name_expr, params, body, singleton = false)
    out = [[""]].first(0)
    vals.each do |v|
      subs = [[a, v[0].to_s, v[1].to_s]]
      if !b.empty? && v[3].to_s == "?"
        # (a Hash over several lines: its values are not known here)
        return nil if name_expr.include?(b) || body.any? { |l| l.match?(/(?<![\w@$.:])#{b}(?![\w?!:])/) }
      elsif !b.empty?
        subs << [b, v[2].to_s, v[3].to_s]
      end
      name = ""
      if subs.any? { |s| name_expr == s[0] }
        name = subs.find { |s| name_expr == s[0] }.to_a[1].to_s
      elsif (nm = name_expr.match(/\A:?"(.*)"\z/))
        name = nm[1].to_s
        subs.each { |s| name = name.gsub("\#{#{s[0]}}", s[1].to_s) }
      end
      return nil unless name.match?(/\A[a-z_]\w*[?!=]?\z/)
      lines = body.map do |l|
        t = l
        subs.each do |s|
          next if s[0].empty?
          t = t.gsub("\#{#{s[0]}}", s[1].to_s)
          lit = s[2] == "y" ? ":" + s[1].to_s : s[1].to_s.dump
          t = t.gsub(/(?<![\w@$.:])#{s[0]}(?![\w?!:])/, lit)
        end
        t
      end
      head = (singleton ? "def self." : "def ") + (params.strip.empty? ? name : "#{name}(#{params.strip})")
      out << [head] + lines + ["end"]
    end
    out
  end
end

module RuspCLI
  # `Turbo::Streams::TagBuilder.prepend(CustomActions)` (or include, or
  # send(:include, ...)), as apps add their own stream actions: the
  # module's methods join Rusp's stream builder (new actions, so include
  # does what prepend does).
  #: (String) -> String
  def self.lower_turbo_tag_builder(src)
    return src unless src.include?("TagBuilder")
    src.gsub(/^(\s*)(?:::)?Turbo::Streams::TagBuilder\.(?:prepend|include|send\(\s*:include\s*,)\s*\(?\s*([A-Z][\w:]*)\s*\)?\s*$/) do
      "#{$1}class Rusp::TurboStreams; include #{$2}; end"
    end
  end
end

module RuspCLI
  # Rails.root.join(...).exist? / .read / .file? / .directory? / .readlines /
  # .binread (a Pathname's methods): File.exist?(Rails.root.join(...)) and
  # the others, the path being a String in Rusp.
  PATHNAME_FILE_METHODS = %w[exist? read file? directory? readlines binread size]

  #: (String) -> String
  def self.lower_rails_root_path(src)
    return src unless src.include?("Rails.root.join(")
    out = +""
    i = 0
    while (j = src.index("Rails.root.join(", i))
      k = j + "Rails.root.join(".length
      depth = 1
      quote = ""
      while k < src.length && depth > 0
        c = src[k]
        if !quote.empty?
          quote = "" if c == quote && src[k - 1] != "\\"
        elsif c == "\"" || c == "'"
          quote = c
        elsif c == "("
          depth += 1
        elsif c == ")"
          depth -= 1
        end
        k += 1
      end
      call = src[j...k].to_s
      m = src[k..].to_s.match(/\A\.(exist\?|read|file\?|directory\?|readlines|binread|size)(?![\w?!])/)
      out << src[i...j].to_s
      if depth == 0 && m
        out << "File.#{m[1]}(#{call})"
        i = k + m[0].length
      else
        out << call
        i = k
      end
    end
    out << src[i..].to_s
    out
  end
end
