# The outline of a Ruby file: its classes and modules, their methods
# (visibility, the instance variables each assigns, the names each calls)
# and their class-body calls (has_many, validates, before_action...).
# Nesting follows indentation, as Rusp's generators and the build's own
# scanner read it: a `class`/`def` ends at the `end` in its column.
module RuspLsp
  class MethodInfo
    attr_accessor :name #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :end_line #: Integer
    attr_accessor :visibility #: String
    attr_accessor :singleton #: bool
    attr_accessor :params #: String
    attr_accessor :ivars #: Array[String]
    attr_accessor :calls #: Array[String]

    #: (String, Integer, Integer) -> void
    def initialize(name, line, col)
      @name = name
      @line = line
      @col = col
      @end_line = line
      @visibility = "public"
      @singleton = false
      @params = ""
      @ivars = Text.strs
      @calls = Text.strs
    end
  end

  # A call in a class body: `has_many :comments, dependent: :destroy`
  # (name "has_many", args ":comments, dependent: :destroy"; continued
  # lines joined).
  class MacroInfo
    attr_accessor :name #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :args #: String
    attr_accessor :args_col #: Integer

    #: (String, Integer, Integer, String, Integer) -> void
    def initialize(name, line, col, args, args_col)
      @name = name
      @line = line
      @col = col
      @args = args
      @args_col = args_col
    end
  end

  class ClassInfo
    attr_accessor :name #: String
    attr_accessor :parent #: String
    attr_accessor :is_module #: bool
    attr_accessor :file #: String
    attr_accessor :line #: Integer
    attr_accessor :col #: Integer
    attr_accessor :end_line #: Integer
    attr_accessor :indent #: Integer
    attr_accessor :methods_list #: Array[MethodInfo]
    attr_accessor :macros #: Array[MacroInfo]

    #: (String, String, bool, String, Integer, Integer) -> void
    def initialize(name, parent, is_module, file, line, col)
      @name = name
      @parent = parent
      @is_module = is_module
      @file = file
      @line = line
      @col = col
      @end_line = line
      @indent = col
      @methods_list = [MethodInfo.new("", 0, 0)]
      @methods_list.pop
      @macros = [MacroInfo.new("", 0, 0, "", 0)]
      @macros.pop
    end

    #: (String) -> MethodInfo?
    def method_named(n)
      @methods_list.each { |m| return m if m.name == n && !m.singleton }
      nil
    end

    #: (String) -> Array[MacroInfo]
    def macros_named(n)
      @macros.select { |m| m.name == n }
    end

    #: () -> String
    def short_name
      i = @name.rindex("::")
      i ? @name[(i + 2)..].to_s : @name
    end
  end

  module Outline
    KEYWORDS = %w[if unless else elsif end do while until for in and or not then case when begin rescue ensure
                  return yield self nil true false def class module super next break redo retry defined? alias undef
                  lambda proc loop raise puts p require require_relative include extend private public protected
                  attr_reader attr_writer attr_accessor new].freeze

    # The classes and modules of a Ruby source.
    #: (String, Array[String]) -> Array[ClassInfo]
    def self.scan(file, lines)
      code = Text.code_lines(lines)
      found = [ClassInfo.new("", "", true, "", 0, 0)]
      found.pop
      stack = [ClassInfo.new("", "", true, "", 0, 0)]
      stack.pop
      vis = Text.strs # the visibility in each open class
      singleton_at = [-1] # `class << self` columns
      singleton_at.pop
      cur = MethodInfo.new("", 0, 0)
      def_indent = -1
      i = 0
      n = code.length
      while i < n
        c = code[i]
        s = c.strip
        if s.empty?
          i += 1
          next
        end
        ind = Text.indent(c)
        if def_indent >= 0
          if ind == def_indent && s.match?(/\Aend\b/)
            cur.end_line = i
            def_indent = -1
          else
            body_facts(c, cur)
          end
          i += 1
          next
        end
        if (m = s.match(/\A(class|module)\s+([A-Z][\w:]*)(?:\s*<\s*([A-Z][\w:]*(?:\.\w+)?))?/))
          name = m[2].to_s
          name = stack.last.name + "::" + name if !stack.empty? && !name.start_with?("::")
          info = ClassInfo.new(name.delete_prefix("::"), m[3].to_s, m[1].to_s == "module", file, i, ind)
          found << info
          if s.match?(/;\s*end\s*\z/) || s.match?(/\bend\z/) && s.include?(";")
            info.end_line = i
          else
            stack << info
            vis << "public"
          end
        elsif s.match?(/\Aclass\s*<<\s*self\b/)
          singleton_at << ind
        elsif s.match?(/\Aend\b/)
          if !singleton_at.empty? && singleton_at.last == ind
            singleton_at.pop
          elsif !stack.empty? && stack.last.indent == ind
            stack.last.end_line = i
            stack.pop
            vis.pop
          end
        elsif !stack.empty? && (m = s.match(/\A(private|protected|public)\s*\z/))
          vis[vis.length - 1] = m[1].to_s
        elsif (m = s.match(/\A(?:(private|protected|public)\s+)?def\s+(self\.)?([a-zA-Z_]\w*[?!=]?|\[\]=?|[+\-*\/%<>=!~^&|]+)\s*(\(([^)]*)\)?)?(.*)\z/))
          mi = MethodInfo.new(m[3].to_s, i, ind + s.index(m[3].to_s).to_i)
          mi.singleton = !m[2].to_s.empty? || !singleton_at.empty?
          mi.visibility = m[1].to_s.empty? ? (vis.empty? ? "public" : vis.last) : m[1].to_s
          mi.params = m[5].to_s
          rest = m[6].to_s.strip
          if !stack.empty?
            stack.last.methods_list << mi
          else
            top = ClassInfo.new("", "", true, file, i, 0)
            top.methods_list << mi
            found << top
          end
          if rest.match?(/\A=[^=~>]/) || rest.match?(/\A=\z/) || (s.include?(";") && s.match?(/\bend\s*\z/))
            body_facts(rest, mi)
          else
            cur = mi
            def_indent = ind
          end
        elsif !stack.empty? && (m = s.match(/\A(private|protected|public)\s+(:\w.*)\z/))
          names = m[2].to_s.scan(/:(\w+[?!=]?)/).map { |x| x[0].to_s }
          stack.last.methods_list.each { |mm| mm.visibility = m[1].to_s if names.include?(mm.name) }
        elsif !stack.empty? && (m = s.match(/\A([a-z_]\w*[?!]?)(\s*\(?\s*)(.*)\z/))
          args = m[3].to_s
          first = i
          # a call continued on the next lines (a trailing comma, operator or open bracket)
          while (args.rstrip.end_with?(",") || args.rstrip.end_with?("\\") || open_brackets(args) > 0) && i + 1 < n
            i += 1
            args = args.rstrip.delete_suffix("\\") + " " + code[i].strip
          end
          args = args.rstrip
          args = args[0, args.length - 1].to_s if m[2].to_s.include?("(") && args.end_with?(")") && open_brackets(args) < 0
          stack.last.macros << MacroInfo.new(m[1].to_s, first, ind, args, ind + m[1].to_s.length + m[2].to_s.length)
        end
        i += 1
      end
      found
    end

    # Net open brackets of code (strings blanked).
    #: (String) -> Integer
    def self.open_brackets(code)
      b = Text.blank_strings(code)
      b.count("([{") - b.count(")]}")
    end

    # The instance variables a method body line assigns and the names it calls.
    #: (String, MethodInfo) -> void
    def self.body_facts(code, mi)
      b = Text.blank_strings(code)
      b.scan(/@(\w+)\s*(?:\|\||&&|[-+*\/])?=(?![=~>])/).each do |x|
        mi.ivars << x[0].to_s unless mi.ivars.include?(x[0].to_s)
      end
      if (mm = b.match(/\A\s*(@\w+(?:\s*,\s*@?\w+)+)\s*=[^=]/))
        mm[1].to_s.scan(/@(\w+)/).each { |x| mi.ivars << x[0].to_s unless mi.ivars.include?(x[0].to_s) }
      end
      b.scan(/(?<![\w.@$:])([a-z_]\w*[?!]?)/).each do |x|
        w = x[0].to_s
        mi.calls << w unless mi.calls.include?(w) || KEYWORDS.include?(w)
      end
      # symbols handed to callbacks from inside a method (send-free code still names them)
      b.scan(/(?<![\w:]):([a-z_]\w*[?!]?)/).each do |x|
        w = x[0].to_s
        mi.calls << w unless mi.calls.include?(w)
      end
    end
  end
end
