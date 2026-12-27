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
    return "" unless src.include?("on_load")
    lines = src.lines
    nest = lower_nesting(lines)
    changed = false
    target = ""
    block_indent = -1
    lines.each_with_index do |raw, i|
      code = gen_strip_comment(raw.chomp)
      ind = code.length - code.lstrip.length
      if block_indent >= 0 && ind <= block_indent && code.strip.match?(/\A(end|\})\b/)
        block_indent = -1
        target = ""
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
      next if block_indent < 0
      kind = ""
      mod = ""
      on = target
      if (m = code.match(/\A\s*(include|extend|prepend)\s+((::)?[A-Z][\w:]*)\s*\z/))
        kind = m[1].to_s
        mod = m[2].to_s
      elsif (m = code.match(/\A\s*((::)?[A-Z][\w:]*)\.(include|extend|prepend)\s*\(?\s*((::)?[A-Z][\w:]*)\s*\)?\s*\z/))
        on = m[1].to_s.delete_prefix("::")
        kind = m[3].to_s
        mod = m[4].to_s
      elsif (m = code.match(/\A\s*((::)?[A-Z][\w:]*)\.send\s*\(?\s*:(include|extend|prepend)\s*,\s*((::)?[A-Z][\w:]*)\s*\)?\s*\z/))
        on = m[1].to_s.delete_prefix("::")
        kind = m[3].to_s
        mod = m[4].to_s
      end
      next if kind.empty? || on.empty?
      placed << "#{on}.#{kind}(#{lower_qualify(mod, nest[i].to_s, defined)})"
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
    found.each do |g|
      next if g.bundled || g.dir.empty?
      roots = g.require_paths.map { |p| File.join(g.dir, p) }.select { |r| Dir.exist?(r) }
      files = roots.flat_map { |r| Dir.glob(File.join(r, "**/*.rb")) }.sort
      defined = [""].first(0)
      edits = [["", ""]].first(0) # [file, new source]
      extra = [["", "", ""]].first(0) # [root, generated file, source]
      files.each do |f|
        # (the files the program loads: placements only for what runs)
        next unless g.paths.empty? || g.paths.include?(f)
        src = File.read(f)
        next unless src.include?("on_load") || src.include?("Zeitwerk::Loader")
        if defined.empty?
          files.each { |x| lower_constants(File.read(x).lines).each { |c| defined << c[0].to_s } }
        end
        cur = src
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

  # The placements' lines (guarded where the class may not be in the app).
  #: () -> String
  def self.lower_mixin_lines
    out = +""
    $rusp_cli_hook_mixins.uniq.each do |l|
      on = l[/\A[\w:]+/].to_s
      out << (on == "ActionController::Base" ? "#{l}\n" : "#{l} if defined?(#{on})\n")
    end
    out
  end
end
