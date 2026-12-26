# The tables and columns of an app: db/schema.rb when there is one, else
# what the migrations build (the same reading `rusp build` does), with the
# file and line that declares each column.
module RuspLsp
  class ColumnInfo
    attr_accessor :name #: String
    attr_accessor :type #: String
    attr_accessor :file #: String
    attr_accessor :line #: Integer

    #: (String, String, String, Integer) -> void
    def initialize(name, type, file, line)
      @name = name
      @type = type
      @file = file
      @line = line
    end
  end

  class Schema
    attr_reader :tables #: Hash[String, Array[ColumnInfo]]
    attr_reader :table_at #: Hash[String, String]

    #: () -> void
    def initialize
      @tables = { "" => [ColumnInfo.new("", "", "", 0)] }
      @tables.delete("")
      @table_at = { "" => "" } # table -> "file:line" of its create_table
      @table_at.delete("")
    end

    #: (String) -> Array[String]
    def column_names(table)
      cols = @tables[table]
      return Text.strs if cols.nil?
      cols.map { |c| c.name }
    end

    #: (String, String) -> ColumnInfo?
    def column(table, name)
      cols = @tables[table]
      return nil if cols.nil?
      cols.each { |c| return c if c.name == name }
      nil
    end

    # Reads db/schema.rb, or else every migration in order (root: the app).
    #: (String) -> void
    def load(root)
      schema = File.join(root, "db/schema.rb")
      if File.exist?(schema)
        read_file(schema, root)
        return
      end
      files = Dir.glob(File.join(root, "db/migrate/*.rb")).sort
      Dir.glob(File.join(root, "db/*_migrate")).sort.each { |d| files.concat(Dir.glob(File.join(d, "*.rb")).sort) }
      files.each { |f| read_file(f, root) }
    end

    #: (String, String, String, String, Integer) -> void
    def add(table, name, type, file, line)
      unless @tables.key?(table)
        @tables[table] = [ColumnInfo.new("id", "integer", file, line)]
        @table_at[table] = file + ":" + line.to_s
      end
      list = @tables[table]
      return if list.any? { |c| c.name == name }
      list << ColumnInfo.new(name, type, file, line)
    end

    #: (String, String) -> void
    def remove(table, name)
      list = @tables[table]
      list.reject! { |c| c.name == name } unless list.nil?
    end

    #: (String, String, String) -> void
    def rename(table, from, to)
      list = @tables[table]
      return if list.nil?
      list.each { |c| c.name = to if c.name == from }
    end

    #: (String) -> Array[String]
    def symbols(rest)
      out = Text.strs
      rest.split(",").each do |part|
        p = part.strip
        m = p.match(/\A:(\w+)\z/) || p.match(/\A"(\w+)"\z/)
        break unless m
        out << m[1].to_s
      end
      out
    end

    # One migration (or schema.rb): `down` blocks and methods are skipped.
    #: (String, String) -> void
    def read_file(path, root)
      file = path.delete_prefix(root + "/")
      lines = Text.code_lines(Text.lines(File.read(path)))
      current = ""
      changing = false
      cur_indent = -1
      skip = -1
      lines.each_with_index do |line, ln|
        stripped = line.strip
        next if stripped.empty?
        ind = Text.indent(line)
        if skip >= 0
          skip = -1 if ind == skip && stripped.match?(/\Aend\b/)
          next
        end
        if stripped.match?(/\A(\w+\.)?down\s*(do\b|\{)/) || stripped.match?(/\Adef\s+down\b/) || stripped.match?(/\Arevert\s*(do\b|\{)/)
          skip = ind unless stripped.include?("}") || stripped.match?(/\bend\z/)
          next
        end
        unless current.empty?
          if ind == cur_indent && stripped.match?(/\Aend\b/)
            current = ""
            changing = false
            next
          end
          m = stripped.match(/\A\w+\.(\w+)\s*\(?\s*(.*)\z/)
          next unless m
          type = m[1].to_s
          rest = m[2].to_s
          if type == "timestamps"
            add(current, "created_at", "datetime", file, ln)
            add(current, "updated_at", "datetime", file, ln)
          elsif type == "references" || type == "belongs_to"
            symbols(rest).each do |n|
              add(current, n + "_type", "string", file, ln) if rest.include?("polymorphic: true")
              add(current, n + "_id", "integer", file, ln)
            end
          elsif type == "column"
            cm = rest.match(/\A[:"](\w+)"?\s*,\s*[:"](\w+)/)
            add(current, cm[1].to_s, cm[2].to_s, file, ln) if cm
          elsif type == "virtual"
            vm = rest.match(/\A[:"](\w+)"?.*type:\s*:(\w+)/)
            add(current, vm[1].to_s, vm[2].to_s, file, ln) if vm
          elsif changing && type == "remove"
            symbols(rest).each { |n| remove(current, n) }
          elsif changing && type == "rename"
            rm = rest.match(/\A[:"](\w+)"?\s*,\s*[:"](\w+)/)
            rename(current, rm[1].to_s, rm[2].to_s) if rm
          elsif changing && (type == "remove_references" || type == "remove_belongs_to")
            symbols(rest).each do |n|
              remove(current, n + "_id")
              remove(current, n + "_type")
            end
          elsif changing && type == "remove_timestamps"
            remove(current, "created_at")
            remove(current, "updated_at")
          elsif !%w[index check_constraint remove_index remove_check_constraint change change_default change_null rename_index].include?(type)
            symbols(rest).each { |n| add(current, n, type, file, ln) }
          end
          next
        end
        if (m = stripped.match(/\Acreate_table\s*\(?\s*[:"](\w+)"?(.*)\z/))
          current = m[1].to_s
          opts = m[2].to_s
          pk = "id"
          pkm = opts.match(/primary_key:\s*[:"](\w+)/)
          pk = pkm[1].to_s if pkm
          list = [ColumnInfo.new(pk, "integer", file, ln)]
          list.pop if opts.include?("id: false")
          @tables[current] = list
          @table_at[current] = file + ":" + ln.to_s
          cur_indent = ind
          changing = false
          current = "" unless opts.match?(/\bdo\b/) && !stripped.match?(/\bend\z/)
        elsif (m = stripped.match(/\Achange_table\s*\(?\s*[:"](\w+)"?(.*)\z/))
          current = m[1].to_s
          cur_indent = ind
          changing = true
          current = "" unless m[2].to_s.match?(/\bdo\b/)
        elsif (m = stripped.match(/\Acreate_join_table\s*\(?\s*:(\w+),\s*:(\w+)(.*)\z/))
          a = m[1].to_s
          b = m[2].to_s
          tn = m[3].to_s.match(/table_name:\s*[:"](\w+)/)
          jt = tn ? tn[1].to_s : [a, b].sort.join("_")
          @tables[jt] = [ColumnInfo.new("", "", file, ln)]
          @tables[jt].pop
          @table_at[jt] = file + ":" + ln.to_s
          add(jt, Text.singularize(a) + "_id", "integer", file, ln)
          add(jt, Text.singularize(b) + "_id", "integer", file, ln)
        elsif (m = stripped.match(/\Adrop_table\s*\(?\s*[:"](\w+)/))
          @tables.delete(m[1].to_s)
        elsif (m = stripped.match(/\Arename_table\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)/))
          list = @tables.delete(m[1].to_s)
          @tables[m[2].to_s] = list unless list.nil?
        elsif (m = stripped.match(/\Aadd_column\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)"?,\s*:(\w+)/))
          add(m[1].to_s, m[2].to_s, m[3].to_s, file, ln)
        elsif (m = stripped.match(/\Aremove_column\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)/))
          remove(m[1].to_s, m[2].to_s)
        elsif (m = stripped.match(/\Aremove_columns\s*\(?\s*[:"](\w+)"?,(.*)\z/))
          m[2].to_s.sub(/,?\s*type:.*\z/, "").scan(/:(\w+)/).each { |x| remove(m[1].to_s, x[0].to_s) }
        elsif (m = stripped.match(/\Arename_column\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)"?,\s*[:"](\w+)/))
          rename(m[1].to_s, m[2].to_s, m[3].to_s)
        elsif (m = stripped.match(/\Aadd_(?:reference|belongs_to)\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)"?(.*)\z/))
          add(m[1].to_s, m[2].to_s + "_type", "string", file, ln) if m[3].to_s.include?("polymorphic: true")
          add(m[1].to_s, m[2].to_s + "_id", "integer", file, ln)
        elsif (m = stripped.match(/\Aremove_(?:reference|belongs_to)\s*\(?\s*[:"](\w+)"?,\s*[:"](\w+)/))
          remove(m[1].to_s, m[2].to_s + "_id")
          remove(m[1].to_s, m[2].to_s + "_type")
        elsif (m = stripped.match(/\Aadd_timestamps\s*\(?\s*[:"](\w+)/))
          add(m[1].to_s, "created_at", "datetime", file, ln)
          add(m[1].to_s, "updated_at", "datetime", file, ln)
        elsif (m = stripped.match(/\Aremove_timestamps\s*\(?\s*[:"](\w+)/))
          remove(m[1].to_s, "created_at")
          remove(m[1].to_s, "updated_at")
        end
      end
    end
  end
end
