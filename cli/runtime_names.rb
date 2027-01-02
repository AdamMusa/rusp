# Names the app computes at run time, compiled as tables of the names the
# program has (tmp/rusp/runtime_names.rb), so no call site makes the whole
# program dispatch by name:
#
#   "Admin::#{kind}Policy".constantize      -> String#rusp_constantize: a `case` over the app's classes
#   x.safe_constantize                      -> String#rusp_safe_constantize (nil for an unknown name)
#   Object.const_get(name)                  -> Rusp.rusp_const_lookup(name)
#   mailer.public_send(kind)                -> mailer.rusp_dyn_3(kind): a `case` over the methods
#                                              the receiver's class has (generated per site)
#   role.to_sym                             -> role.rusp_to_sym: a `case` over the program's Symbols
#
# Each app file that uses one is compiled from a rewritten copy (tmp/rusp/...),
# line for line: only the method name changes. An unknown name raises
# NameError or NoMethodError as the runtime lookup would; a String no
# Symbol of the program spells raises ArgumentError from rusp_to_sym.
#
# A computed send's candidates, by what precedes it:
#   - no receiver, or self: the enclosing class's instance methods (its
#     class methods in `def self.`), with a model's columns as readers and
#     writers and `<column>_before_type_cast`;
#   - a constant (`Report.public_send(n)`): that class's class methods;
#   - a constant's `.new`/`.with`/`.find`... (`Mailer.with(...).public_send(k)`):
#     its instance methods;
#   - anything else: every method the app defines, on any object.
module RuspCLI
  RT_INSTANCE_FROM = %w[new with find find_by find_by! first last take create create! build]

  $rusp_cli_rt_sites = [["", "", "", ""]].first(0) # [dispatcher, owner ("" = any object), side, file:line]
  $rusp_cli_rt_used = [false, false, false]        # constantize/const_get, send, to_sym
  $rusp_cli_rt_ivars = [""].first(0)               # the classes whose code reads or writes an ivar by a computed name

  # The app's classes and modules: [full name, "class"/"module"], and the
  # methods each defines: name => [instance methods, class methods].
  #: (Array[String]) -> Array[untyped]
  def self.rt_index(files)
    kinds = {} #: Hash[String, String]
    supers = {} #: Hash[String, String]
    inst = {} #: Hash[String, Array[String]]
    cls = {} #: Hash[String, Array[String]]
    files.each do |f|
      lines = File.read(f).lines
      nest = lower_nesting(lines)
      sclass_indent = -1
      lines.each_with_index do |raw, i|
        code = gen_strip_comment(raw.chomp)
        ind = code.length - code.lstrip.length
        if (m = code.match(/\A\s*(class|module)\s+((::)?[A-Z][\w:]*)/)) && !code.match?(/\A\s*class\s*<</)
          outer = nest[i].to_s
          nm = m[2].to_s.delete_prefix("::")
          full = m[2].to_s.start_with?("::") || outer.empty? ? nm : "#{outer}::#{nm}"
          kinds[full] = m[1].to_s unless kinds.key?(full)
          sup = code[/\A\s*class\s+[\w:]+\s*<\s*((::)?[A-Z][\w:]*)/, 1].to_s
          supers[full] = sup.delete_prefix("::") unless sup.empty?
          next
        end
        if code.match?(/\A\s*class\s*<<\s*self\b/)
          sclass_indent = ind
          next
        end
        sclass_indent = -1 if sclass_indent >= 0 && ind <= sclass_indent && code.strip == "end"
        dm = code.match(/\A\s*def\s+(self\.)?([a-z_]\w*[?!=]?)/)
        next unless dm
        owner = nest[i].to_s
        next if owner.empty?
        on_class = !dm[1].to_s.empty? || sclass_indent >= 0
        tbl = on_class ? cls : inst
        (tbl[owner] ||= [""].first(0)) << dm[2].to_s unless tbl[owner].to_a.include?(dm[2].to_s)
      end
    end
    [kinds, inst, cls, supers]
  end

  # Is the class a model (its superclasses reach the data layer's base)?
  #: (String, Hash[String, String]) -> bool
  def self.rt_model?(name, supers)
    k = name
    10.times do
      s = supers[k].to_s
      return true if s == "ApplicationRecord" || s == "ActiveRecord::Base" || s == "Rusp::Record"
      return false if s.empty?
      k = s
    end
    false
  end

  # The columns of each table in db/schema.rb (or tmp/rusp/schema.rb's source).
  #: () -> Hash[String, Array[String]]
  def self.rt_columns
    out = {} #: Hash[String, Array[String]]
    table = ""
    Dir.glob("db/*schema.rb").sort.map { |f| File.read(f) }.join("\n").each_line do |l|
      if (m = l.match(/create_table\s+["'](\w+)["']/))
        table = m[1].to_s
        out[table] = ["id"]
      elsif !table.empty? && (m = l.match(/\A\s*t\.\w+\s+["'](\w+)["']/))
        out[table] << m[1].to_s
      end
    end
    out
  end

  # The Symbols the program spells: literals in the app's Ruby, %i[] words,
  # and the columns.
  #: (Array[String]) -> Array[String]
  def self.rt_symbols(files)
    out = [""].first(0)
    files.each do |f|
      File.read(f).each_line do |raw|
        code = gen_strip_comment(raw.chomp)
        code.scan(/(?<![:\w]):([a-z_]\w*[?!]?)/).each { |m| out << m[0].to_s }
        code.scan(/%i[\[(]([^\])]*)[\])]/).each { |m| m[0].to_s.split(" ").each { |w| out << w } }
        code.scan(/\b([a-z_]\w*):\s/).each { |m| out << m[0].to_s } # keyword arguments and Hash keys
      end
    end
    rt_columns.each_value { |cols| cols.each { |c| out << c } }
    out.uniq.sort
  end

  # The receiver text in front of `.public_send(` in a line ("" when none).
  #: (String) -> String
  def self.rt_receiver(prefix)
    m = prefix.match(/((?:::)?[A-Za-z_@][\w:@]*(?:\([^()]*\))?(?:\.[A-Za-z_]\w*[?!]?(?:\([^()]*\))?)*)\z/)
    m ? m[1].to_s : ""
  end

  # One app file's lines with the run-time names rewritten (the same
  # source when it has none). Records the sites.
  #: (String, String) -> String
  # A line with its String literals masked, each to the same length: the
  # text as "_", an interpolation's code kept (a send in it is rewritten too).
  #: (String) -> String
  def self.rt_mask_strings(code)
    code.gsub(/"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/) do |q|
      if q.start_with?("\"") && q.include?("\#{")
        out = +"\""
        depth = 0
        i = 1
        while i < q.length - 1
          c = q[i].to_s
          if depth == 0 && c == "#" && q[i + 1] == "{"
            out << "\#{"
            depth = 1
            i += 2
            next
          end
          if depth > 0
            depth += 1 if c == "{"
            depth -= 1 if c == "}"
            out << c
          else
            out << "_"
          end
          i += 1
        end
        out << "\""
      else
        "\"" + ("_" * (q.length - 2)) + "\""
      end
    end
  end

  def self.rt_rewrite(src, file)
    return src unless src.match?(/constantize|const_get|public_send|\bsend\b|__send__|to_sym|\.intern\b|instance_variable_[gs]et/)
    lines = src.lines
    nest = lower_nesting(lines)
    in_cdef = false
    out = +""
    lines.each_with_index do |raw, i|
      line = raw
      code = rt_mask_strings(gen_strip_comment(raw.chomp))
      dm = code.match(/\A\s*def\s+(self\.)?[a-z_]/)
      in_cdef = !dm[1].to_s.empty? if dm
      if code.match?(/\.(safe_)?constantize\b/)
        line = line.gsub(/\.safe_constantize\b/, ".rusp_safe_constantize").gsub(/\.constantize\b/, ".rusp_constantize")
        code = code.gsub(/\.safe_constantize\b/, ".rusp_safe_constantize").gsub(/\.constantize\b/, ".rusp_constantize")
        $rusp_cli_rt_used[0] = true
      end
      if code.match?(/\b(Object|Module|Kernel)\.const_get\(/)
        line = line.gsub(/\b(Object|Module|Kernel)\.const_get\(/, "Rusp.rusp_const_lookup(")
        code = code.gsub(/\b(Object|Module|Kernel)\.const_get\(/, "Rusp.rusp_const_lookup(")
        $rusp_cli_rt_used[0] = true
      end
      if code.match?(/\.(to_sym|intern)\b/) && !code.match?(/["']\.(to_sym|intern)\b/)
        line = line.gsub(/\.(to_sym|intern)\b(?![?!(])/, ".rusp_to_sym")
        code = code.gsub(/\.(to_sym|intern)\b(?![?!(])/, ".rusp_to_sym")
        $rusp_cli_rt_used[2] = true
      end
      # an instance variable by a computed name (instance_variable_get(:"@#{x}")):
      # the class's table of its ivars, the rest in a Hash of its own
      if code.match?(/(\A|[^\w.]|\bself\.)instance_variable_(get|set)\s*\(\s*(?!:@\w+\s*[,)])/)
        line = line.gsub(/(\bself\.)?\binstance_variable_(get|set)\s*\((?!\s*:@\w+\s*[,)])/) { |mm| mm.include?("_get") ? "rusp_ivar_get(" : "rusp_ivar_set(" }
        code = code.gsub(/(\bself\.)?\binstance_variable_(get|set)\s*\((?!\s*:@\w+\s*[,)])/) { |mm| mm.include?("_get") ? "rusp_ivar_get(" : "rusp_ivar_set(" }
        owner = nest[i].to_s
        $rusp_cli_rt_ivars << owner unless owner.empty? || $rusp_cli_rt_ivars.include?(owner)
      end
      # computed sends: the first argument is not a literal Symbol
      pos = 0
      while (m = code.match(/(\.|(?<![\w.]))(public_send|__send__|send)\s*\(\s*(?!:[\w?!]+\s*[,)]|"_*"\s*[,)])/, pos))
        n = $rusp_cli_rt_sites.size + 1
        name = "rusp_dyn_#{n}"
        recv = m[1].to_s == "." ? rt_receiver(code[0, m.begin(0)].to_s) : ""
        owner = ""
        side = "instance"
        if recv.empty? || recv == "self"
          owner = nest[i].to_s
          side = in_cdef ? "class" : "instance"
        elsif recv.match?(/\A(::)?[A-Z][\w:]*\z/)
          owner = recv.delete_prefix("::")
          side = "class"
        elsif (cm = recv.match(/\A(::)?([A-Z][\w:]*)\.(\w+[?!]?)/)) && RT_INSTANCE_FROM.include?(cm[3].to_s)
          owner = cm[2].to_s
        elsif recv.match?(/(rusp_)?(safe_)?constantize\z|rusp_const_lookup\([^()]*\)\z/)
          # a class the run names: each class answers with its own class methods
          owner = "*"
          side = "class"
        end
        $rusp_cli_rt_sites << [name, owner, side, "#{file}:#{i + 1}"]
        $rusp_cli_rt_used[1] = true
        # replace this occurrence (same offset in line and code: strings kept their length)
        start = m.begin(2)
        line = line[0, start].to_s + name + line[(start + m[2].to_s.length)..].to_s
        code = code[0, start].to_s + name + code[(start + m[2].to_s.length)..].to_s
        pos = start + name.length
      end
      out << line
    end
    out
  end

  # tmp/rusp/runtime_names.rb: the tables the rewritten files call ("" when
  # no app file computes a name). sym_files: the files whose Symbols
  # String#rusp_to_sym knows (a test build's tests too:
  # { "a" => 1 }.symbolize_keys == { a: 1 } in a test).
  #: (Array[String], ?Array[String]) -> String
  def self.rt_generate(files, sym_files = files)
    return "" unless $rusp_cli_rt_used.any? { |u| u } || !$rusp_cli_rt_ivars.empty?
    idx = rt_index(files)
    kinds = idx[0]
    inst = idx[1]
    cls = idx[2]
    supers = idx[3]
    cols = rt_columns
    out = +"# Generated by `rusp build`: the run-time names of the app's code as tables (cli/runtime_names.rb).\n"
    if $rusp_cli_rt_used[0]
      out << "module Rusp\n  def self.rusp_const_lookup(name)\n    case name.to_s.delete_prefix(\"::\")\n"
      kinds.keys.sort.each { |k| out << "    when #{k.dump} then #{k}\n" }
      out << "    else raise NameError, \"uninitialized constant \#{name}\"\n    end\n  end\nend\n\n"
      out << "class String\n  def rusp_constantize\n    Rusp.rusp_const_lookup(self)\n  end\n\n"
      out << "  def rusp_safe_constantize\n    Rusp.rusp_const_lookup(self)\n  rescue NameError\n    nil\n  end\nend\n\n"
    end
    if $rusp_cli_rt_used[2]
      out << "class String\n  def rusp_to_sym\n    case self\n"
      rt_symbols(sym_files).each { |sym| out << "    when #{sym.dump} then :#{sym}\n" }
      out << "    else raise ArgumentError, \"\#{inspect}.to_sym: no Symbol of that name in the program (rusp build compiles the Symbols the app spells)\"\n    end\n  end\nend\n\n"
    end
    all = [""].first(0)
    inst.each_value { |l| l.each { |x| all << x } }
    cls.each_value { |l| l.each { |x| all << x } }
    all = all.uniq.sort
    $rusp_cli_rt_sites.each do |site|
      name = site[0].to_s
      owner = site[1].to_s
      side = site[2].to_s
      if owner == "*"
        out << "# #{site[3]}: on a class the run names, each class with its own class methods\n"
        kinds.keys.sort.each do |k|
          body = +"    case name.to_s\n"
          cls[k].to_a.each { |c| body << "    when #{c.dump} then #{RuspCLI.self_call(c + "(*args, &blk)")}\n" }
          body << "    else\n      raise NoMethodError, \"undefined method '\#{name}' for \#{inspect}\"\n    end\n"
          out << "#{kinds[k]} #{k}\n  def self.#{name}(name, *args, &blk)\n#{body}  end\nend\n\n"
        end
        next
      end
      known = owner.empty? ? false : kinds.key?(owner)
      cands = if !known
                all
              elsif side == "class"
                cls[owner].to_a
              else
                inst[owner].to_a
              end
      table = ""
      if known && side == "instance"
        tn = ActiveSupportLike.tableize(owner)
        table = tn if cols.key?(tn)
      end
      columns = table.empty? ? [""].first(0) : cols[table].to_a
      body = +"    case name.to_s\n"
      cands.each { |c| body << "    when #{c.dump} then #{RuspCLI.self_call(c + "(*args, &blk)")}\n" }
      columns.each do |c|
        body << "    when #{c.dump} then #{c}\n" unless cands.include?(c)
        body << "    when #{(c + "=").dump} then self.#{c} = args[0]\n" unless cands.include?(c + "=")
      end
      body << "    else\n"
      # a model's attributes by name: the readers and writers the build generates
      attrs = +"      n = name.to_s\n"
      attrs << "      return attribute_before_type_cast(n.delete_suffix(\"_before_type_cast\")) if n.end_with?(\"_before_type_cast\")\n"
      attrs << "      return read_attribute(n) if args.empty? && has_attribute?(n)\n"
      attrs << "      return write_attribute(n.chomp(\"=\"), args[0]) if n.end_with?(\"=\") && args.size == 1 && has_attribute?(n.chomp(\"=\"))\n"
      raise_line = "      raise NoMethodError, \"undefined method '\#{name}' for \#{inspect}\"\n    end\n"
      out << "# #{site[3]}\n"
      if known
        body << attrs if side == "instance" && rt_model?(owner, supers)
        body << raise_line
        out << "#{kinds[owner]} #{owner}\n  def #{side == "class" ? "self." : ""}#{name}(name, *args, &blk)\n#{body}  end\nend\n\n"
      else
        out << "class Object\n  def #{name}(name, *args, &blk)\n#{body}#{raise_line}  end\nend\n\n"
        # (a receiver of no known class may be a record: its attributes answer too)
        models = kinds.keys.select { |k| rt_model?(k, supers) }
        unless models.empty?
          rbody = +"    case name.to_s\n"
          models.flat_map { |k| inst[k].to_a }.uniq.sort.each { |c| rbody << "    when #{c.dump} then #{RuspCLI.self_call(c + "(*args, &blk)")}\n" }
          out << "class Rusp::Record\n  def #{name}(name, *args, &blk)\n#{rbody}    else\n#{attrs}#{raise_line}  end\nend\n\n"
        end
      end
    end
    $rusp_cli_rt_ivars.each do |owner|
      # the ivars the class's files write by name
      known = [""].first(0)
      files.each do |f|
        src = File.read(f)
        last = owner.split("::").last.to_s
        next unless src.each_line.any? { |l| (l.lstrip.start_with?("class #{last}") || l.lstrip.start_with?("class #{owner}")) }
        src.scan(/@([a-z_]\w*)\s*(?:\|\|)?=(?!=)/).each { |m| known << m[0].to_s unless known.include?(m[0].to_s) || m[0].to_s.start_with?("rusp_") }
      end
      out << "# #{owner}: its instance variables by a computed name\n"
      get_rest = "h = @rusp_ivars\nh.nil? ? nil : h[n]\n"
      set_rest = "h = @rusp_ivars\nif h.nil?\n  h = {}\n  @rusp_ivars = h\nend\nh[n] = v\n"
      out << "class #{owner}\n  def rusp_ivar_get(name)\n    n = name.to_s\n"
      # (a class that assigns none by name: the Hash alone, no `case` without a `when`)
      if known.empty?
        get_rest.each_line { |l| out << "    " << l }
      else
        out << "    case n\n"
        known.sort.each { |k| out << "    when \"@#{k}\" then @#{k}\n" }
        out << "    else\n"
        get_rest.each_line { |l| out << "      " << l }
        out << "    end\n"
      end
      out << "  end\n\n  def rusp_ivar_set(name, v)\n    n = name.to_s\n"
      if known.empty?
        set_rest.each_line { |l| out << "    " << l }
      else
        out << "    case n\n"
        known.sort.each { |k| out << "    when \"@#{k}\" then @#{k} = v\n" }
        out << "    else\n"
        set_rest.each_line { |l| out << "      " << l }
        out << "    end\n"
      end
      out << "  end\nend\n\n"
    end
    out
  end

  # Table names as the data layer derives them (Post -> posts, Admin::User -> users).
  module ActiveSupportLike
    #: (String) -> String
    def self.tableize(class_name)
      base = class_name.split("::").last.to_s
      RuspCLI.pluralize(RuspCLI.underscore(base))
    end
  end
end
