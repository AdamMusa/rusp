# Model.sanitize_sql_like / sanitize_sql_array / sanitize_sql_for_conditions /
# sanitize_sql: loaded only for an app (or a gem) that calls one (cli/rusp.rb).
module Rusp
  class Record
    # ---- sanitizing SQL fragments ------------------------------------------

    # A user's text for a LIKE pattern, its wildcards taken literally:
    #   where("title LIKE ?", "%" + sanitize_sql_like(params[:q]) + "%")
    # The escape character (a backslash unless given) and % and _ get the
    # escape character in front; pair the pattern with ESCAPE where the
    # database does not take a backslash by default.
    #: (String, ?String) -> String
    def self.sanitize_sql_like(string, escape_character = "\\")
      out = +""
      string.to_s.each_char do |ch|
        out << escape_character if ch == escape_character || ch == "%" || ch == "_"
        out << ch
      end
      out
    end

    # ["name = ? AND age > ?", name, 18] or ["name = :name", { name: x }]:
    # the fragment with each bind quoted (an Array as a comma list).
    #: (Array[untyped]) -> String
    def self.sanitize_sql_array(ary)
      sql = ary[0].to_s
      binds = ary[1..] || []
      if binds.length == 1 && binds[0].is_a?(Hash)
        named = binds[0]
        out = +""
        i = 0
        while i < sql.length
          ch = sql[i]
          if ch == ":" && sql[i + 1] == ":"
            out << "::"
            i += 2
          elsif ch == ":" && i + 1 < sql.length && sql[i + 1].to_s.match?(/[a-z_]/i)
            j = i + 1
            j += 1 while j < sql.length && sql[j].to_s.match?(/\w/)
            key = sql[(i + 1)...j].to_s
            found = false
            v = nil
            named.each do |k, val|
              next if found || k.to_s != key
              found = true
              v = val
            end
            raise ArgumentError, "missing value for :#{key} in #{sql}" unless found
            out << Record.sanitize_bind(v)
            i = j
          else
            out << ch
            i += 1
          end
        end
        return out
      end
      out = +""
      n = 0
      sql.each_char do |ch|
        if ch == "?"
          raise ArgumentError, "wrong number of bind variables (#{binds.length} for #{sql.count("?")}) in: #{sql}" if n >= binds.length
          out << Record.sanitize_bind(binds[n])
          n += 1
        else
          out << ch
        end
      end
      raise ArgumentError, "wrong number of bind variables (#{binds.length} for #{n}) in: #{sql}" if n != binds.length
      out
    end

    # A condition as where() takes it: an Array is sanitized
    # (sanitize_sql_array), a String is kept, nil or "" is nil.
    def self.sanitize_sql_for_conditions(condition)
      return nil if condition.nil? || (condition.is_a?(String) && condition.empty?)
      condition.is_a?(Array) ? sanitize_sql_array(condition) : condition.to_s
    end

    def self.sanitize_sql(condition)
      sanitize_sql_for_conditions(condition)
    end

    # One bind of sanitize_sql_array: quoted, an Array as a comma list
    # ("NULL" for an empty one).
    def self.sanitize_bind(v)
      if v.is_a?(Array)
        return "NULL" if v.empty?
        v.map { |x| DB.quote(x) }.join(",")
      else
        DB.quote(v)
      end
    end
  end
end
