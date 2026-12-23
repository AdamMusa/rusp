# What the database adapters share: the connection settings
# (config/database.yml, compiled by `facet build`, and DATABASE_URL), the
# base class of the network adapters, the errors they raise and the SQL
# rewriting that lets the framework's SQLite-dialect SQL run on PostgreSQL
# and MySQL.
#
# Adapter selection is plain code: Facet::DB keeps one SQLite connection or
# one Facet::RemoteDB (Facet::PG::Connection, Facet::MySQL::Connection) per
# process and branches on DB.kind once per statement, never per row. The
# network adapters are compiled into an app only when its database.yml (or
# FACET_DB_ADAPTERS at build time) names them: lib/facet/pg.rb and
# lib/facet/mysql.rb replace the open_* stubs below.
require_relative "db_net"

module Facet
  # The database named in the configuration does not exist.
  class NoDatabaseError < ConnectionNotEstablished; end
  # Deadlocks, lock wait timeouts and serialization failures (the
  # transaction can be retried).
  class Deadlocked < SQLiteError; end
  class LockWaitTimeout < SQLiteError; end
  class SerializationFailure < SQLiteError; end
  # A value too long for its column, out of range, or not valid for its type.
  class ValueTooLong < SQLiteError; end
  class ValueOutOfRange < SQLiteError; end
  class QueryCanceled < SQLiteError; end

  # One configuration (an environment of config/database.yml, or a URL).
  class DBConfig
    attr_accessor :adapter, :database, :host, :port, :username, :password, :socket, :encoding, :sslmode,
                  :connect_timeout, :read_timeout, :variables

    # @rbs @variables: Hash[String, String]

    def initialize
      @adapter = "sqlite3"
      @database = ""
      @host = ""
      @port = 0
      @username = ""
      @password = ""
      @socket = ""
      @encoding = ""
      @sslmode = ""
      @connect_timeout = 5
      @read_timeout = 30
      @variables = DBConfig.str_table
    end

    #: () -> Hash[String, String]
    def self.str_table
      h = { "" => "" }
      h.delete("")
      h
    end

    # "postgresql" / "postgres" / "postgis" -> 1, "mysql2" / "mysql" /
    # "trilogy" -> 2, anything else (sqlite3) -> 0.
    #: () -> Integer
    def kind
      case @adapter
      when "postgresql", "postgres", "pg", "postgis" then 1
      when "mysql2", "mysql", "trilogy", "mariadb" then 2
      else 0
      end
    end

    # One key of a database.yml entry (all values arrive as Strings).
    #: (String, String) -> void
    def set(key, v)
      case key
      when "adapter" then @adapter = v
      when "database" then @database = v
      when "host" then @host = v
      when "port" then @port = v.to_i
      when "username", "user" then @username = v
      when "password" then @password = v
      when "socket" then @socket = v
      when "encoding" then @encoding = v
      when "sslmode", "ssl_mode" then @sslmode = v
      when "connect_timeout" then @connect_timeout = v.to_i
      when "read_timeout", "timeout_seconds" then @read_timeout = v.to_i
      when "url" then DBConfig.merge_url(self, v)
      else @variables[key] = v
      end
      nil
    end

    # adapter://user:password@host:port/database?key=value, as Rails reads
    # DATABASE_URL: postgres(ql)://, mysql2://, mysql://, trilogy://,
    # sqlite3:path. Values given in the URL win over the entry's.
    #: (Facet::DBConfig, String) -> void
    def self.merge_url(cfg, url)
      return nil if url.empty?
      m = url.match(/\A([a-z0-9+.\-]+):(.*)\z/i)
      raise ArgumentError, "not a database URL: #{url[0, 40]}" if m.nil?
      scheme = m[1].to_s.downcase
      rest = m[2].to_s
      cfg.adapter = case scheme
                    when "postgres", "postgresql", "pg" then "postgresql"
                    when "mysql", "mysql2", "trilogy", "mariadb" then "mysql2"
                    when "sqlite", "sqlite3" then "sqlite3"
                    else scheme
                    end
      if cfg.kind == 0
        path = rest.sub(/\A\/\//, "")
        path = path.split("?").first.to_s
        cfg.database = path unless path.empty?
        return nil
      end
      rest = rest.sub(/\A\/\//, "")
      query = ""
      q = rest.index("?")
      if q
        query = rest[(q + 1)..].to_s
        rest = rest[0, q].to_s
      end
      at = rest.rindex("@")
      if at
        cred = rest[0, at].to_s
        rest = rest[(at + 1)..].to_s
        c = cred.index(":")
        if c
          cfg.username = DBConfig.unescape(cred[0, c].to_s)
          cfg.password = DBConfig.unescape(cred[(c + 1)..].to_s)
        else
          cfg.username = DBConfig.unescape(cred)
        end
      end
      slash = rest.index("/")
      hostport = slash ? rest[0, slash].to_s : rest
      db = slash ? rest[(slash + 1)..].to_s : ""
      cfg.database = DBConfig.unescape(db) unless db.empty?
      unless hostport.empty?
        if hostport.start_with?("[")
          e = hostport.index("]") || hostport.size
          cfg.host = hostport[1, e - 1].to_s
          tail = hostport[(e + 1)..].to_s
          cfg.port = tail[1..].to_s.to_i if tail.start_with?(":")
        else
          c = hostport.rindex(":")
          if c
            cfg.host = DBConfig.unescape(hostport[0, c].to_s)
            cfg.port = hostport[(c + 1)..].to_s.to_i
          else
            cfg.host = DBConfig.unescape(hostport)
          end
        end
      end
      query.split("&").each do |pair|
        next if pair.empty?
        e = pair.index("=")
        k = e ? pair[0, e].to_s : pair
        v = e ? DBConfig.unescape(pair[(e + 1)..].to_s) : ""
        # libpq's host=/path selects a Unix socket directory
        if k == "host" && v.start_with?("/")
          cfg.socket = v
        else
          cfg.set(k, v)
        end
      end
      nil
    end

    #: (String) -> String
    def self.unescape(s)
      return s unless s.include?("%")
      out = "".b
      i = 0
      n = s.bytesize
      while i < n
        c = s.getbyte(i).to_i
        if c == 37 && i + 2 < n
          out << s.byteslice(i + 1, 2).to_s.to_i(16).chr
          i += 3
        else
          out << c.chr
          i += 1
        end
      end
      out.force_encoding(Encoding::UTF_8)
    end

    # For error messages: the URL without the password.
    #: () -> String
    def describe
      return "sqlite3:" + @database if kind == 0
      where = @socket.empty? ? "#{@host.empty? ? "localhost" : @host}:#{@port}" : @socket
      "#{@adapter}://#{@username.empty? ? "" : @username + "@"}#{where}/#{@database}"
    end
  end

  # The base of the network adapters (the methods Facet::DB calls). Every
  # result goes into a Facet::SQLite::Statement in remote mode, so the ORM
  # reads rows the same way whatever the database.
  class RemoteDB
    attr_reader :config

    # @rbs @stmts: Hash[String, Facet::SQLite::Statement]
    # @rbs @serial_tables: Hash[String, bool]

    #: (Facet::DBConfig) -> void
    def initialize(cfg)
      @config = cfg
      @stmts = RemoteDB.stmt_table
      @serial_tables = RemoteDB.bool_table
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
      end
      nil
    end

    #: (Integer) -> void
    def trim_cache(limit)
      return nil if @stmts.size <= limit
      keep = RemoteDB.stmt_table
      @stmts.each do |sql, s|
        if s.busy
          keep[sql] = s
        else
          forget_statement(s)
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
      @stmts.each_value { |s| s.rready = false }
      @stmts = RemoteDB.stmt_table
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
      @serial_tables = RemoteDB.bool_table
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
        return s.sub(/\s+IF\s+NOT\s+EXISTS\s+/i, " ") if kind == 2
      elsif head.start_with?("PRAGMA")
        if (m = s.match(/\APRAGMA\s+foreign_keys\s*=\s*(\w+)/i))
          on = m[1].to_s.upcase == "ON" || m[1].to_s == "1"
          return kind == 2 ? "SET FOREIGN_KEY_CHECKS = " + (on ? "1" : "0") : "SELECT 1 WHERE false"
        end
      end
      if kind == 2 && s.include?("ON CONFLICT")
        return SQLText.mysql_upsert(s)
      end
      s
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
      pre + " AS excluded ON DUPLICATE KEY UPDATE " + post.gsub(/\bexcluded\./i, "excluded.")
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

  module DB
    @@kind = -1
    @@config = nil
    @@remote = nil
    @@remote_pid = 0
    @@remote_used = 0

    # How long a connection may sit unused before it is checked (one poll,
    # no round trip) for a server that went away.
    IDLE_CHECK_MS = 1000

    # The configuration of this process's database: DATABASE_URL, else the
    # environment's entry of config/database.yml (compiled in by facet
    # build), else SQLite at DATABASE_PATH or db/<env>.sqlite3.
    #: () -> Facet::DBConfig
    def self.config
      c = @@config
      return c if c
      env = ENV["FACET_ENV"] || "development"
      c = DB.compiled_config(env)
      url = ENV["DATABASE_URL"].to_s
      DBConfig.merge_url(c, url) unless url.empty?
      @@config = c
      @@kind = c.kind
      c
    end

    # Sets the configuration (tests, scripts); disconnects.
    #: (Facet::DBConfig) -> void
    def self.config=(c)
      DB.disconnect!
      @@config = c
      @@kind = c.kind
      nil
    end

    # Generated by facet build from config/database.yml.
    #: (String) -> Facet::DBConfig
    def self.compiled_config(env)
      DBConfig.new
    end

    # 0 SQLite, 1 PostgreSQL, 2 MySQL.
    #: () -> Integer
    def self.kind
      k = @@kind
      return k if k >= 0
      DB.config.kind
    end

    def self.sqlite?
      DB.kind == 0
    end

    def self.postgresql?
      DB.kind == 1
    end

    def self.mysql?
      DB.kind == 2
    end

    # ---- DDL in the server's dialect (migrations) ----

    # The default primary key column's type and constraint.
    def self.pk_sql
      case DB.kind
      when 1 then "bigserial PRIMARY KEY"
      when 2 then "bigint NOT NULL AUTO_INCREMENT PRIMARY KEY"
      else "INTEGER PRIMARY KEY AUTOINCREMENT"
      end
    end

    # The type of a references column (bigint, as Rails).
    def self.fk_type
      DB.kind == 0 ? "INTEGER" : "bigint"
    end

    # A migration column type as PostgreSQL's or MySQL's (Rails' choices).
    #: (String, untyped, untyped, untyped) -> String
    def self.native_type(t, limit, precision, scale)
      pg = DB.kind == 1
      case t
      when "boolean" then pg ? "boolean" : "tinyint(1)"
      when "integer"
        l = limit.to_i
        return "bigint" if l > 4
        return "smallint" if l > 0 && l <= 2
        pg ? "integer" : "int"
      when "bigint", "references", "primary_key" then "bigint"
      when "float" then pg ? "double precision" : "double"
      when "decimal", "numeric"
        if precision.nil?
          pg ? "numeric" : "decimal(10,0)"
        else
          (pg ? "numeric(" : "decimal(") + precision.to_i.to_s + "," + scale.to_i.to_s + ")"
        end
      when "binary", "blob" then pg ? "bytea" : "blob"
      when "string" then pg ? (limit.nil? ? "character varying" : "character varying(" + limit.to_i.to_s + ")") : "varchar(" + (limit.nil? ? 255 : limit.to_i).to_s + ")"
      when "uuid" then pg ? "uuid" : "varchar(36)"
      when "datetime", "timestamp" then (pg ? "timestamp(" : "datetime(") + (precision.nil? ? 6 : precision.to_i).to_s + ")"
      when "date" then "date"
      when "time" then pg ? "time" : "time"
      when "json" then "json"
      when "jsonb" then pg ? "jsonb" : "json"
      else pg ? "text" : (limit.to_i > 65535 ? "longtext" : "text")
      end
    end

    # An OFFSET without a LIMIT.
    def self.no_limit_sql
      case DB.kind
      when 1 then " LIMIT ALL"
      when 2 then " LIMIT 18446744073709551615"
      else " LIMIT -1"
      end
    end

    # LIKE that ignores case (admin search): PostgreSQL's LIKE does not.
    def self.like_op
      DB.kind == 1 ? "ILIKE" : "LIKE"
    end

    def self.adapter_name
      case DB.kind
      when 1 then "PostgreSQL"
      when 2 then "Mysql2"
      else "SQLite"
      end
    end

    # This process's connection to the PostgreSQL/MySQL server, opened on
    # first use (so never shared across a fork) and reopened when the
    # server dropped it while it sat idle.
    #: () -> Facet::RemoteDB
    def self.remote
      r = @@remote
      pid = Native.facet_getpid
      if r
        if @@remote_pid == pid
          now = Native.facet_now_ms
          if now - @@remote_used < IDLE_CHECK_MS || DB.transaction_depth > 0 || r.alive?
            @@remote_used = now
            return r
          end
          r.shut
        else
          # inherited across fork: the parent's socket, not ours to talk on
          r.abandon
        end
        @@remote = nil
      end
      c = DB.config
      r = c.kind == 1 ? DB.open_postgresql(c) : DB.open_mysql(c)
      @@remote = r
      @@remote_pid = pid
      @@remote_used = Native.facet_now_ms
      DB.reset_depth
      r
    end

    # Forgets the remote connection (closing it when it is this process's).
    def self.disconnect_remote
      r = @@remote
      if r
        if @@remote_pid == Native.facet_getpid
          r.shut
        else
          r.abandon
        end
      end
      @@remote = nil
      @@remote_pid = 0
      nil
    end

    # Can `sql` be sent again after the connection was lost mid-flight?
    # (reads outside a transaction)
    #: (String) -> bool
    def self.retryable?(sql)
      return false if DB.transaction_depth > 0
      h = sql.lstrip[0, 6].to_s.upcase
      h == "SELECT" || h.start_with?("WITH") || h.start_with?("SHOW") || h.start_with?("PRAGMA")
    end

    #: (String, Array[untyped]) -> Array[Hash[String, untyped]]
    def self.remote_execute(sql, binds)
      t0 = $facet_sql_watched ? Time.now.to_f : 0.0
      rows = begin
        DB.remote.execute(sql, binds)
      rescue ConnectionNotEstablished
        raise unless DB.retryable?(sql)
        DB.disconnect_remote
        DB.remote.execute(sql, binds)
      end
      rows
    end

    def self.remote_value(sql, binds)
      begin
        DB.remote.get_first_value(sql, binds)
      rescue ConnectionNotEstablished
        raise unless DB.retryable?(sql)
        DB.disconnect_remote
        DB.remote.get_first_value(sql, binds)
      end
    end

    # A transaction statement on SQLite (c) or the remote server (c nil).
    #: (Facet::SQLite::Database?, String) -> void
    def self.exec_on(c, sql)
      if c
        c.exec(sql)
      else
        DB.remote.exec(sql)
      end
      nil
    end

    # ROLLBACK of the outermost transaction, on a remote server: a
    # connection lost meanwhile has rolled back already.
    def self.remote_rollback
      r = @@remote
      return nil if r.nil?
      begin
        r.exec("ROLLBACK") unless r.autocommit?
      rescue ConnectionNotEstablished
        DB.disconnect_remote
      end
      nil
    end

    # Server-side notices (PostgreSQL NOTICE/WARNING) of this connection.
    def self.notices
      r = @@remote
      r.nil? ? [""].first(0) : r.notices
    end

    # ---- catalog, in the shapes of SQLite's PRAGMAs, for every adapter ----

    # PRAGMA table_xinfo rows: name, type, notnull, dflt_value, pk, hidden.
    #: (String) -> Array[Hash[String, untyped]]
    def self.table_xinfo(table)
      return DB.remote.table_xinfo(table) if DB.kind > 0
      DB.schema_query("PRAGMA table_xinfo(#{DB.quote_name(table)})")
    end

    # The tables of the database (SQLite's internal ones left out).
    #: () -> Array[String]
    def self.table_names
      return DB.remote.table_names if DB.kind > 0
      DB.schema_query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name").map { |r| r["name"].to_s }
    end

    # [name, unique "1"/"0", where, columns...] per index of the table.
    #: (String) -> Array[Array[String]]
    def self.index_list(table)
      return DB.remote.index_list(table) if DB.kind > 0
      out = [[""]].first(0)
      DB.schema_query("PRAGMA index_list(#{DB.quote_name(table)})").each do |ix|
        name = ix["name"].to_s
        next if name.start_with?("sqlite_autoindex_")
        row = DB.schema_query("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?", [name]).first
        sql = row.nil? ? "" : row["sql"].to_s
        w = sql.match(/\sWHERE\s+(.*)\z/im)
        l = [name, ix["unique"].to_i == 1 ? "1" : "0", w ? w[1].to_s : ""]
        DB.schema_query("PRAGMA index_info(#{DB.quote_name(name)})").each { |r| l << r["name"].to_s }
        out << l
      end
      out
    end

    # PRAGMA foreign_key_list rows: from, table, to, on_delete.
    #: (String) -> Array[Hash[String, untyped]]
    def self.foreign_keys(table)
      return DB.remote.foreign_keys(table) if DB.kind > 0
      DB.schema_query("PRAGMA foreign_key_list(#{DB.quote_name(table)})")
    end

    # Creates the configured database on the server (db:create).
    def self.create_database!
      c = DB.config
      return nil if c.kind == 0
      name = c.database
      admin = DB.admin_config(c)
      r = admin.kind == 1 ? DB.open_postgresql(admin) : DB.open_mysql(admin)
      begin
        if admin.kind == 1
          exists = !r.execute("SELECT 1 AS x FROM pg_database WHERE datname = ?", [name]).empty?
          r.exec("CREATE DATABASE " + DB.quote_name(name) + " ENCODING 'UTF8'") unless exists
        else
          r.exec("CREATE DATABASE IF NOT EXISTS " + DB.quote_name(name) + " CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci")
        end
      ensure
        r.shut
      end
      nil
    end

    # Drops the configured database (db:drop).
    def self.drop_database!
      c = DB.config
      return nil if c.kind == 0
      DB.disconnect_remote
      admin = DB.admin_config(c)
      r = admin.kind == 1 ? DB.open_postgresql(admin) : DB.open_mysql(admin)
      begin
        r.exec("DROP DATABASE IF EXISTS " + DB.quote_name(c.database))
      ensure
        r.shut
      end
      nil
    end

    # The same server, its maintenance database (postgres / none).
    #: (Facet::DBConfig) -> Facet::DBConfig
    def self.admin_config(c)
      a = DBConfig.new
      a.adapter = c.adapter
      a.host = c.host
      a.port = c.port
      a.username = c.username
      a.password = c.password
      a.socket = c.socket
      a.sslmode = c.sslmode
      a.connect_timeout = c.connect_timeout
      a.read_timeout = c.read_timeout
      a.database = c.kind == 1 ? "postgres" : ""
      a
    end

    # Replaced by lib/facet/pg.rb when the app is built with the PostgreSQL
    # adapter.
    #: (Facet::DBConfig) -> Facet::RemoteDB
    def self.open_postgresql(cfg)
      raise ConnectionNotEstablished, "the PostgreSQL adapter is not compiled into this app: name it in config/database.yml " \
                                      "(adapter: postgresql) or set FACET_DB_ADAPTERS=postgresql when running facet build"
    end

    # Replaced by lib/facet/mysql.rb.
    #: (Facet::DBConfig) -> Facet::RemoteDB
    def self.open_mysql(cfg)
      raise ConnectionNotEstablished, "the MySQL adapter is not compiled into this app: name it in config/database.yml " \
                                      "(adapter: mysql2) or set FACET_DB_ADAPTERS=mysql2 when running facet build"
    end
  end
end
