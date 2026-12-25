# What the PostgreSQL and MySQL adapters share (compiled in only with one
# of them, lib/facet/record/adapters/postgresql.rb or lib/facet/record/adapters/mysql.rb): the statement cache and
# rows as Hashes (Facet::RemoteBase), the rewriting of the framework's
# SQLite-dialect SQL (Facet::SQLText), db:schema:dump from the server's
# catalog.
require_relative "../../net/socket"

module Facet
  # What the network adapters share: the statement cache, rows as Hashes,
  # the catalog defaults. Every result goes into a Facet::SQLite::Statement
  # in remote mode, so the ORM reads rows the same way whatever the
  # database.
  class RemoteBase < RemoteDB
    attr_reader :config

    # @rbs @stmts: Hash[String, Facet::SQLite::Statement]
    # @rbs @serial_tables: Hash[String, bool]

    #: (Facet::DBConfig) -> void
    def initialize(cfg)
      @config = cfg
      @stmts = RemoteBase.stmt_table
      @serial_tables = RemoteBase.bool_table
      @changes = 0
      @last_id = 0
      @in_txn = false
      @counter = 0
      @notices = [""]
      @notices.clear
      @server_version = ""
    end

    #: () -> Hash[String, Facet::SQLite::Statement]
    def self.stmt_table
      h = { "" => SQLite::Statement.remote("", "") }
      h.delete("")
      h
    end

    #: () -> Hash[String, bool]
    def self.bool_table
      h = { "" => false }
      h.delete("")
      h
    end

    # 1 PostgreSQL, 2 MySQL.
    #: () -> Integer
    def kind
      0
    end

    def adapter_name
      "Remote"
    end

    def server_version
      @server_version
    end

    # Server messages that were not errors (PostgreSQL NOTICE/WARNING), the
    # last 100.
    def notices
      @notices
    end

    #: (String) -> void
    def add_notice(msg)
      @notices << msg
      @notices.shift if @notices.size > 100
      $stderr.write("facet db: #{msg}\n") if ENV["FACET_DB_NOTICES"] == "1"
      nil
    end

    # The cached statement for this SQL text (translated to the server's
    # dialect once).
    #: (String) -> Facet::SQLite::Statement
    def prepare(sql)
      s = @stmts[sql]
      if s
        return s unless s.busy
        return SQLite::Statement.remote(sql, translate(sql))
      end
      s = SQLite::Statement.remote(sql, translate(sql))
      @stmts[sql] = s
      s
    end

    # Done with a statement from prepare: its rows are dropped.
    #: (Facet::SQLite::Statement) -> void
    def release(st)
      st.reset
      unless @stmts[st.sql].equal?(st)
        forget_statement(st)
        st.remote_free
      end
      nil
    end

    #: (Integer) -> void
    def trim_cache(limit)
      return nil if @stmts.size <= limit
      keep = RemoteBase.stmt_table
      @stmts.each do |sql, s|
        if s.busy
          keep[sql] = s
        else
          forget_statement(s)
          s.remote_free
        end
      end
      @stmts = keep
      nil
    end

    def cached_statements
      @stmts.size
    end

    # Forgets every server-side statement (after DDL, or a reconnect).
    #: () -> void
    def clear_statements
      # (a busy one is still being read: its store goes when it is released)
      @stmts.each_value do |s|
        s.rready = false
        s.remote_free unless s.busy
      end
      @stmts = RemoteBase.stmt_table
      nil
    end

    # The server-side statement is no longer needed (subclasses deallocate it).
    #: (Facet::SQLite::Statement) -> void
    def forget_statement(st)
      nil
    end

    # Runs the statement with the binds and buffers its rows in `st`.
    #: (Facet::SQLite::Statement, Array[untyped]) -> void
    def run(st, binds)
      raise Error, "#{adapter_name}: run not implemented"
    end

    # One or more statements without binds or rows.
    #: (String) -> void
    def exec(sql)
      raise Error, "#{adapter_name}: exec not implemented"
    end

    #: (String) -> String
    def translate(sql)
      sql
    end

    # Rows as Hashes keyed by column name.
    #: (String, Array[untyped]) -> Array[Hash[String, untyped]]
    def execute(sql, binds)
      st = prepare(sql)
      st.busy = true
      out = SQLite::Database.row_list
      begin
        run(st, binds)
        names = st.columns
        n = names.size
        while st.step
          row = SQLite::Database.new_row
          i = 0
          while i < n
            row[names[i]] = st.value(i)
            i += 1
          end
          out << row
        end
      ensure
        release(st)
      end
      out
    end

    def get_first_value(sql, binds)
      st = prepare(sql)
      st.busy = true
      v = nil
      begin
        run(st, binds)
        v = st.value(0) if st.step
      ensure
        release(st)
      end
      v
    end

    #: () -> Integer
    def changes
      @changes
    end

    #: () -> Integer
    def last_insert_row_id
      @last_id
    end

    #: () -> bool
    def autocommit?
      !@in_txn
    end

    #: () -> bool
    def alive?
      false
    end

    # The socket is still open (no syscall).
    #: () -> bool
    def usable?
      false
    end

    #: () -> void
    def shut
      nil
    end

    # Drops the connection without a goodbye (a socket inherited across
    # fork still belongs to the parent's session).
    #: () -> void
    def abandon
      nil
    end

    # ---- catalog: the shapes of SQLite's PRAGMAs, from information_schema ----

    # PRAGMA table_xinfo: name, type (Facet's type names: INTEGER, REAL,
    # BOOLEAN, BLOB, varchar(n), TEXT, datetime, date, time, json), notnull,
    # dflt_value (SQL literal or nil), pk, hidden (0).
    #: (String) -> Array[Hash[String, untyped]]
    def table_xinfo(table)
      SQLite::Database.row_list
    end

    #: () -> Array[String]
    def table_names
      [""].first(0)
    end

    # [name, unique ("1"/"0"), where-clause, column, column, ...] per index
    # of the table (primary keys left out).
    #: (String) -> Array[Array[String]]
    def index_list(table)
      [[""]].first(0)
    end

    # PRAGMA foreign_key_list: from, table, to, on_delete (and name).
    #: (String) -> Array[Hash[String, untyped]]
    def foreign_keys(table)
      SQLite::Database.row_list
    end

    # [name, expression] of the table's CHECK constraints.
    #: (String) -> Array[Array[String]]
    def check_constraints(table)
      [[""]].first(0)
    end

    # Does INSERT INTO `table` get its id from a sequence/auto-increment?
    #: (String) -> bool
    def serial_table?(table)
      v = @serial_tables[table]
      return v unless v.nil?
      v = lookup_serial(table)
      @serial_tables[table] = v
      v
    end

    #: (String) -> bool
    def lookup_serial(table)
      false
    end

    #: () -> void
    def forget_tables
      @serial_tables = RemoteBase.bool_table
      nil
    end
  end

  # SQL rewriting shared by the adapters, done once per distinct SQL text
  # (the result is cached on the statement).
  module SQLText
    # The ?-placeholders of `sql` as $1, $2, ... (PostgreSQL), skipping
    # string literals, quoted identifiers and comments.
    #: (String) -> String
    def self.dollar_params(sql)
      return sql unless sql.include?("?")
      out = +""
      i = 0
      n = sql.bytesize
      k = 0
      start = 0
      while i < n
        c = sql.getbyte(i).to_i
        if c == 39 || c == 34 || c == 96 # ' " `
          j = i + 1
          while j < n
            d = sql.getbyte(j).to_i
            if d == c
              if j + 1 < n && sql.getbyte(j + 1).to_i == c
                j += 2
                next
              end
              break
            end
            j += 1
          end
          i = j + 1
        elsif c == 45 && i + 1 < n && sql.getbyte(i + 1).to_i == 45 # --
          j = sql.index("\n", i) || n
          i = j
        elsif c == 47 && i + 1 < n && sql.getbyte(i + 1).to_i == 42 # /*
          j = sql.index("*/", i + 2)
          i = j.nil? ? n : j + 2
        elsif c == 63 # ?
          k += 1
          out << sql.byteslice(start, i - start).to_s << "$" << k.to_s
          i += 1
          start = i
        else
          i += 1
        end
      end
      out << sql.byteslice(start, n - start).to_s
      out
    end

    # Rewrites the SQLite-dialect statements the framework itself issues
    # (its own tables, transactions, INSERT OR IGNORE) for `kind` (1
    # PostgreSQL, 2 MySQL). Statements already in the server's dialect pass
    # through unchanged.
    #: (String, Integer) -> String
    def self.dialect(sql, kind)
      s = sql.strip
      s = SQLText.mysql_key_column(s) if kind == 2 && s.match?(/\bkey\b/)
      head = s[0, 12].to_s.upcase
      if head.start_with?("BEGIN")
        return "BEGIN" if s.match?(/\ABEGIN(\s+(IMMEDIATE|DEFERRED|EXCLUSIVE))?(\s+TRANSACTION)?\s*;?\z/i)
      elsif head.start_with?("INSERT OR")
        if (m = s.match(/\AINSERT\s+OR\s+IGNORE\s+INTO\s+(.*)\z/im))
          return kind == 2 ? "INSERT IGNORE INTO " + m[1].to_s : SQLText.append_conflict("INSERT INTO " + m[1].to_s, " ON CONFLICT DO NOTHING")
        end
        if (m = s.match(/\AINSERT\s+OR\s+REPLACE\s+INTO\s+(.*)\z/im))
          return "REPLACE INTO " + m[1].to_s if kind == 2
          return SQLText.replace_as_upsert(m[1].to_s)
        end
      elsif head.start_with?("CREATE TABLE") || head.start_with?("ALTER TABLE")
        return SQLText.ddl_types(s, kind)
      elsif head.start_with?("CREATE INDEX") || head.start_with?("CREATE UNIQU")
        # MySQL has no CREATE INDEX IF NOT EXISTS: the adapter ignores
        # "duplicate key name" for statements marked so
        return s.sub(/\s+IF\s+NOT\s+EXISTS\s+/i, " ") + " /*facet:ifne*/" if kind == 2 && s.match?(/\sIF\s+NOT\s+EXISTS\s/i)
      elsif head.start_with?("PRAGMA")
        if (m = s.match(/\APRAGMA\s+foreign_keys\s*=\s*(\w+)/i))
          on = m[1].to_s.upcase == "ON" || m[1].to_s == "1"
          return kind == 2 ? "SET FOREIGN_KEY_CHECKS = " + (on ? "1" : "0") : "SELECT 1 WHERE false"
        end
      end
      return SQLText.mysql_upsert(s) if kind == 2 && s.include?("ON CONFLICT")
      s
    end

    # The framework's tables have a column named key, a reserved word in
    # MySQL: a bare lowercase `key` (not PRIMARY/FOREIGN/UNIQUE/DUPLICATE
    # KEY) outside quotes is quoted.
    #: (String) -> String
    def self.mysql_key_column(s)
      out = +""
      i = 0
      n = s.bytesize
      start = 0
      while i < n
        c = s.getbyte(i).to_i
        if c == 39 || c == 34 || c == 96
          j = s.index(c.chr, i + 1)
          i = j.nil? ? n : j + 1
          next
        end
        if c == 107 && s.byteslice(i, 3) == "key" && (i == 0 || !SQLText.word_byte?(s.getbyte(i - 1).to_i)) &&
           (i + 3 >= n || !SQLText.word_byte?(s.getbyte(i + 3).to_i))
          before = s.byteslice(0, i).to_s.rstrip.upcase
          unless before.end_with?("PRIMARY") || before.end_with?("FOREIGN") || before.end_with?("UNIQUE") || before.end_with?("DUPLICATE")
            out << s.byteslice(start, i - start).to_s << "\"key\""
            start = i + 3
          end
          i += 3
          next
        end
        i += 1
      end
      out << s.byteslice(start, n - start).to_s
      out
    end

    #: (Integer) -> bool
    def self.word_byte?(c)
      (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 46
    end

    # "(x)" -> "x" when the outer parentheses enclose the whole expression.
    #: (String) -> String
    def self.unwrap(s)
      return s unless s.start_with?("(") && s.end_with?(")")
      depth = 0
      i = 0
      n = s.size
      while i < n
        c = s[i]
        if c == "("
          depth += 1
        elsif c == ")"
          depth -= 1
          return s if depth == 0 && i < n - 1
        end
        i += 1
      end
      s[1, n - 2].to_s
    end

    # Puts an ON CONFLICT clause before a RETURNING clause, if any.
    #: (String, String) -> String
    def self.append_conflict(sql, clause)
      r = sql.rindex(/\sRETURNING\s/i)
      return sql + clause if r.nil?
      sql[0, r].to_s + clause + sql[r..].to_s
    end

    # SQLite's INSERT OR REPLACE as PostgreSQL's upsert on "id" (or on the
    # first column when there is no id).
    #: (String) -> String
    def self.replace_as_upsert(rest)
      m = rest.match(/\A\s*("?[\w.]+"?)\s*\(([^)]*)\)/m)
      return "INSERT INTO " + rest if m.nil?
      cols = m[2].to_s.split(",").map { |c| c.strip }
      bare = cols.map { |c| c.delete("\"") }
      key = bare.include?("id") ? "id" : bare.first.to_s
      sets = bare.reject { |c| c == key }.map { |c| "\"" + c + "\" = EXCLUDED.\"" + c + "\"" }
      upd = sets.empty? ? " ON CONFLICT (\"" + key + "\") DO NOTHING" : " ON CONFLICT (\"" + key + "\") DO UPDATE SET " + sets.join(", ")
      SQLText.append_conflict("INSERT INTO " + rest, upd)
    end

    # ON CONFLICT (...) DO UPDATE SET c = excluded.c  ->  AS excluded ON
    # DUPLICATE KEY UPDATE c = excluded.c (MySQL 8.0.19's row alias);
    # ON CONFLICT DO NOTHING -> INSERT IGNORE.
    #: (String) -> String
    def self.mysql_upsert(s)
      m = s.match(/\s+ON\s+CONFLICT\s*(\([^)]*\))?\s*DO\s+(NOTHING|UPDATE\s+SET\s+)/im)
      return s if m.nil?
      pre = s[0, m.begin(0).to_i].to_s
      post = s[m.end(0).to_i..].to_s
      if m[2].to_s.upcase == "NOTHING"
        return pre.sub(/\AINSERT\s+INTO/i, "INSERT IGNORE INTO") + post
      end
      # a WHERE on the update has no MySQL form: dropped
      post = post.sub(/\s+WHERE\s+.*\z/im, "") if post.match?(/\s+WHERE\s+/i) && !post.match?(/RETURNING/i)
      upd = post
      ret = ""
      r = post.rindex(/\sRETURNING\s/i)
      if r
        upd = post[0, r].to_s
        ret = post[r..].to_s
      end
      # RETURNING id of a one-row upsert: LAST_INSERT_ID names the updated row
      if ret.match?(/RETURNING\s+"?id"?\s*\z/i)
        t = pre.match(/\AINSERT\s+(?:IGNORE\s+)?INTO\s+("?[\w.]+"?)/i)
        q = t.nil? ? "" : t[1].to_s + "."
        upd = upd + ", " + q + "\"id\" = LAST_INSERT_ID(" + q + "\"id\")"
      end
      pre + " AS excluded ON DUPLICATE KEY UPDATE " + upd + ret
    end

    # The SQLite type names of the framework's own DDL as the server's
    # (quoted names and string literals left alone).
    #: (String, Integer) -> String
    def self.ddl_types(s, kind)
      out = +""
      i = 0
      n = s.bytesize
      start = 0
      while i < n
        c = s.getbyte(i).to_i
        if c == 39 || c == 34 || c == 96
          out << SQLText.ddl_chunk(s.byteslice(start, i - start).to_s, kind)
          j = i + 1
          while j < n
            if s.getbyte(j).to_i == c
              break unless j + 1 < n && s.getbyte(j + 1).to_i == c
              j += 1
            end
            j += 1
          end
          out << s.byteslice(i, j + 1 - i).to_s
          i = j + 1
          start = i
        else
          i += 1
        end
      end
      out << SQLText.ddl_chunk(s.byteslice(start, n - start).to_s, kind) if start < n
      out
    end

    #: (String, Integer) -> String
    def self.ddl_chunk(s, kind)
      out = s
      if kind == 1
        out = out.gsub(/\bINTEGER PRIMARY KEY AUTOINCREMENT\b/, "bigserial PRIMARY KEY")
        out = out.gsub(/\bINTEGER PRIMARY KEY\b/, "bigint PRIMARY KEY")
        out = out.gsub(/\bINTEGER\b/, "bigint")
        out = out.gsub(/\bREAL\b/, "double precision")
        out = out.gsub(/\bBLOB\b/, "bytea")
        out = out.gsub(/\bdatetime\b/, "timestamp")
      else
        out = out.gsub(/\bINTEGER PRIMARY KEY AUTOINCREMENT\b/, "bigint AUTO_INCREMENT PRIMARY KEY")
        out = out.gsub(/\bINTEGER\b/, "bigint")
        out = out.gsub(/\bREAL\b/, "double")
        out = out.gsub(/\bBLOB\b/, "longblob")
        out = out.gsub(/\bTEXT PRIMARY KEY\b/, "varchar(255) PRIMARY KEY")
        out = out.gsub(/\bTEXT( NOT NULL)? DEFAULT\b/) { |m| m.sub("TEXT", "varchar(255)") }
        out = out.gsub(/\bTEXT\b/, "longtext")
        out = out.gsub(/\bvarchar\b(?!\()/, "varchar(255)")
      end
      out
    end
  end
end

module Facet
  # db/schema.rb from a PostgreSQL or MySQL database (the SQLite form,
  # Facet.schema_rb, reads SQLite's own catalog).
  #: (String) -> String
  def self.schema_rb_remote(header)
    out = +header
    fks = +""
    first = true
    DB.table_names.each do |t|
      next if t == "schema_migrations" || t == "ar_internal_metadata" || t.start_with?("facet_")
      cols = DB.table_xinfo(t)
      out << "\n" unless first
      first = false
      pks = cols.select { |c| c["pk"].to_i > 0 }
      opts = +""
      if pks.empty?
        opts << ", id: false"
      elsif pks.size == 1 && pks[0]["name"].to_s != "id"
        opts << ", primary_key: " + pks[0]["name"].to_s.dump
      end
      out << "  create_table #{t.dump}#{opts}, force: :cascade do |t|\n"
      cols.each do |c|
        next if c["pk"].to_i > 0 && pks.size == 1
        n = c["name"].to_s
        ty = Facet.schema_type_remote(c["sql_type"].to_s)
        if c["hidden"].to_i >= 2
          out << "    t.virtual #{n.dump}, type: :#{ty[0]}, as: #{c["generated"].to_s.dump}, stored: #{c["hidden"].to_i == 3}\n"
          next
        end
        line = +"    t.#{ty[0]} #{n.dump}"
        line << ty[1]
        line << ", default: " + Facet.schema_literal(c["dflt_value"], ty[0]) unless c["dflt_value"].nil?
        line << ", null: false" if c["notnull"].to_i == 1
        out << line << "\n"
      end
      DB.index_list(t).each do |ix|
        cols_of = ix[3..] || [""].first(0)
        where = ix[2].to_s.empty? ? "" : ", where: " + ix[2].to_s.dump
        out << "    t.index [#{cols_of.map { |x| x.dump }.join(", ")}], name: #{ix[0].to_s.dump}#{ix[1] == "1" ? ", unique: true" : ""}#{where}\n"
      end
      DB.remote.check_constraints(t).each do |ch|
        out << "    t.check_constraint #{ch[1].to_s.dump}, name: #{ch[0].to_s.dump}\n"
      end
      out << "  end\n"
      DB.foreign_keys(t).each do |fk|
        line = +"  add_foreign_key #{t.dump}, #{fk["table"].to_s.dump}"
        col = fk["from"].to_s
        line << ", column: #{col.dump}" if col != Inflect.singularize(fk["table"].to_s) + "_id"
        od = fk["on_delete"].to_s
        line << ", on_delete: :cascade" if od == "CASCADE"
        line << ", on_delete: :nullify" if od == "SET NULL"
        line << ", on_delete: :restrict" if od == "RESTRICT"
        fks << line << "\n"
      end
    end
    out << "\n" << fks unless fks.empty?
    out << "end\n"
    out
  end

  # [method, options] of schema.rb for a PostgreSQL format_type / MySQL
  # COLUMN_TYPE.
  #: (String) -> Array[String]
  def self.schema_type_remote(t)
    d = t.downcase
    if (m = d.match(/\A(?:character varying|varchar)\((\d+)\)\z/))
      return ["string", DB.kind == 2 && m[1].to_s == "255" ? "" : ", limit: " + m[1].to_s]
    end
    if (m = d.match(/\A(?:numeric|decimal)\((\d+),(\d+)\)/))
      return ["decimal", ", precision: " + m[1].to_s + ", scale: " + m[2].to_s]
    end
    return ["boolean", ""] if d == "boolean" || d == "tinyint(1)"
    return ["integer", ", limit: 2"] if d.start_with?("smallint")
    return ["bigint", ""] if d.start_with?("bigint")
    return ["integer", ""] if d == "integer" || d.start_with?("int") || d.start_with?("mediumint") || d.start_with?("tinyint")
    return ["float", ""] if d == "double precision" || d == "real" || d.start_with?("double") || d.start_with?("float")
    return ["decimal", ""] if d.start_with?("numeric") || d.start_with?("decimal")
    return ["datetime", ""] if d.start_with?("timestamp") || d.start_with?("datetime")
    return ["date", ""] if d == "date"
    return ["time", ""] if d.start_with?("time")
    return ["jsonb", ""] if d == "jsonb"
    return ["json", ""] if d == "json"
    return ["binary", ""] if d == "bytea" || d.end_with?("blob") || d.include?("binary")
    return ["uuid", ""] if d == "uuid"
    return ["string", ""] if d == "character varying" || d.start_with?("char")
    ["text", ""]
  end

  # db/structure.sql for PostgreSQL / MySQL: CREATE TABLE statements built
  # from the catalog (MySQL: SHOW CREATE TABLE), then the indexes.
  #: (String) -> String
  def self.schema_dump_remote(header)
    out = +header
    DB.table_names.each do |t|
      if DB.kind == 2
        row = DB.execute("SHOW CREATE TABLE " + DB.quote_name(t)).first
        out << row["Create Table"].to_s << ";\n\n" unless row.nil?
        next
      end
      defs = [""].first(0)
      DB.table_xinfo(t).each do |c|
        d = DB.quote_name(c["name"].to_s) + " " + c["sql_type"].to_s
        d << " GENERATED ALWAYS AS (" + c["generated"].to_s + ") STORED" if c["hidden"].to_i >= 2
        d << " DEFAULT " + c["dflt_value"].to_s unless c["dflt_value"].nil?
        d << " NOT NULL" if c["notnull"].to_i == 1
        defs << d
      end
      pk = DB.table_xinfo(t).select { |c| c["pk"].to_i > 0 }.map { |c| DB.quote_name(c["name"].to_s) }
      defs << "PRIMARY KEY (" + pk.join(", ") + ")" unless pk.empty?
      DB.remote.check_constraints(t).each { |ch| defs << "CONSTRAINT " + DB.quote_name(ch[0].to_s) + " CHECK (" + ch[1].to_s + ")" }
      DB.foreign_keys(t).each do |fk|
        defs << "CONSTRAINT " + DB.quote_name(fk["name"].to_s) + " FOREIGN KEY (" + DB.quote_name(fk["from"].to_s) + ") REFERENCES " +
                DB.quote_name(fk["table"].to_s) + " (" + DB.quote_name(fk["to"].to_s) + ") ON DELETE " + fk["on_delete"].to_s
      end
      out << "CREATE TABLE " + DB.quote_name(t) + " (\n  " + defs.join(",\n  ") + "\n);\n\n"
      DB.index_list(t).each do |ix|
        cols_of = ix[3..] || [""].first(0)
        out << "CREATE " + (ix[1] == "1" ? "UNIQUE " : "") + "INDEX " + DB.quote_name(ix[0].to_s) + " ON " + DB.quote_name(t) +
               " (" + cols_of.map { |x| DB.quote_name(x) }.join(", ") + ")" + (ix[2].to_s.empty? ? "" : " WHERE " + ix[2].to_s) + ";\n"
      end
      out << "\n"
    end
    out
  end
end
