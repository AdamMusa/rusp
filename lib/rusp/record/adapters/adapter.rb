# What the database adapters share: the connection settings
# (config/database.yml, compiled by `rusp build`, and DATABASE_URL), the
# base class of the network adapters, the errors they raise and the SQL
# rewriting that lets the framework's SQLite-dialect SQL run on PostgreSQL
# and MySQL.
#
# Adapter selection is plain code: Rusp::DB keeps one SQLite connection or
# one Rusp::RemoteDB (Rusp::PG::Connection, Rusp::MySQL::Connection) per
# process and branches on DB.kind once per statement, never per row. The
# network adapters are compiled into an app only when its Gemfile names
# their gem (or RUSP_DB_ADAPTERS does at build time): gems/rusp_pg/postgresql.rb
# and gems/rusp_mysql/mysql.rb replace the open_* stubs below.

module Rusp
  # Several statements in one SQL string are run only from a migration's
  # `execute` or `connection.execute` (raw SQL the app wrote), never from a
  # query a Relation built: a fragment injected into it cannot append a
  # second statement (PostgreSQL's simple protocol and MySQL's
  # CLIENT_MULTI_STATEMENTS would run it).
  $rusp_sql_multi = false

  # The connection to the database server failed or was lost (the network
  # adapters reconnect between requests: see Rusp::DB.remote).
  class ConnectionNotEstablished < Error; end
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

    # adapter://user:password@host:port/database?key=value, the form of
    # DATABASE_URL: postgres(ql)://, mysql2://, mysql://, trilogy://,
    # sqlite3:path. Values given in the URL win over the entry's.
    #: (Rusp::DBConfig, String) -> void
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

  # The interface Rusp::DB calls on a PostgreSQL or MySQL connection
  # (Rusp::PG::Connection, Rusp::MySQL::Connection, both RemoteBase
  # subclasses in lib/rusp/record/adapters/remote.rb, compiled in only with an
  # adapter). A SQLite app never makes one.
  class RemoteDB
    #: () -> Integer
    def kind
      0
    end

    def adapter_name
      "none"
    end

    #: () -> String
    def server_version
      ""
    end

    #: () -> Array[String]
    def notices
      [""].first(0)
    end

    #: (String) -> Rusp::SQLite::Statement
    def prepare(sql)
      raise ConnectionNotEstablished, "no database adapter compiled in"
    end

    #: (Rusp::SQLite::Statement) -> void
    def release(st)
      nil
    end

    #: (Integer) -> void
    def trim_cache(limit)
      nil
    end

    #: () -> Integer
    def cached_statements
      0
    end

    #: (Rusp::SQLite::Statement, Array[untyped]) -> void
    def run(st, binds)
      raise ConnectionNotEstablished, "no database adapter compiled in"
    end

    #: (String) -> void
    def exec(sql)
      raise ConnectionNotEstablished, "no database adapter compiled in"
    end

    #: (String, Array[untyped]) -> Array[Hash[String, untyped]]
    def execute(sql, binds)
      raise ConnectionNotEstablished, "no database adapter compiled in"
    end

    def get_first_value(sql, binds)
      nil
    end

    #: () -> Integer
    def changes
      0
    end

    #: () -> Integer
    def last_insert_row_id
      0
    end

    #: () -> bool
    def autocommit?
      true
    end

    # Its socket, watched by the event loop for parked requests, is
    # readable (lib/rusp/server/park.rb): read what arrived and wake the
    # requests whose results are complete.
    #: (Integer) -> void
    def pump_ready(fd)
      nil
    end

    # Queries in flight (pipelined) on it.
    #: () -> Integer
    def inflight
      0
    end

    # Its socket's descriptor (-1: none).
    #: () -> Integer
    def socket_fd
      -1
    end

    # Before a transaction: the queries in flight answered (in a parked
    # request, waiting parked).
    #: () -> void
    def park_drain
      nil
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

    # PRAGMA table_xinfo's shape: name, type (Rusp's type names: INTEGER,
    # REAL, BOOLEAN, BLOB, varchar(n), TEXT, datetime, date, time, json),
    # sql_type (the server's), notnull, dflt_value (SQL literal or nil),
    # pk, hidden (0; 2/3 generated), generated (its expression).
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

    # PRAGMA foreign_key_list's shape: from, table, to, on_delete, name.
    #: (String) -> Array[Hash[String, untyped]]
    def foreign_keys(table)
      SQLite::Database.row_list
    end

    # [name, expression] of the table's CHECK constraints.
    #: (String) -> Array[Array[String]]
    def check_constraints(table)
      [[""]].first(0)
    end
  end


  module DB
    @@kind = -1
    @@config = nil
    @@local = -1
    @@remote = nil
    @@remote_pid = 0
    @@remote_used = 0

    # How long a connection may sit unused before it is checked (one poll,
    # no round trip) for a server that went away.
    IDLE_CHECK_MS = 1000

    # The configuration of this process's database: DATABASE_URL, else the
    # environment's entry of config/database.yml (compiled in by rusp
    # build), else SQLite at DATABASE_PATH or db/<env>.sqlite3.
    #: () -> Rusp::DBConfig
    def self.config
      c = @@config
      return c if c
      env = ENV["RUSP_ENV"] || "development"
      c = DB.compiled_config(env)
      url = ENV["DATABASE_URL"].to_s
      DBConfig.merge_url(c, url) unless url.empty?
      @@config = c
      @@kind = c.kind
      c
    end

    # Sets the configuration (tests, scripts); disconnects.
    #: (Rusp::DBConfig) -> void
    def self.config=(c)
      DB.disconnect!
      @@config = c
      @@kind = c.kind
      nil
    end

    # Generated by rusp build from config/database.yml.
    #: (String) -> Rusp::DBConfig
    def self.compiled_config(env)
      DBConfig.new
    end

    # The server database runs on this machine (RUSP_DB_LOCAL=1/0 says so
    # when its address cannot: a local proxy in front of a remote one);
    # asked once a process. Decides the worker count (default_workers)
    # and whether queries park (park_requests?).
    #: () -> bool
    def self.on_this_machine?
      v = @@local
      return v == 1 if v >= 0
      w = ENV["RUSP_DB_LOCAL"].to_s
      l = w.empty? ? DB.server_local? : w == "1"
      @@local = l ? 1 : 0
      l
    end

    # Does the server database run on this machine? (remote.rb answers for
    # PostgreSQL/MySQL: a Unix socket, localhost, a loopback address or one
    # of this machine's interfaces.)
    #: () -> bool
    def self.server_local?
      true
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

    # The type of a references column (bigint).
    def self.fk_type
      DB.kind == 0 ? "INTEGER" : "bigint"
    end

    # A migration column type as PostgreSQL's or MySQL's.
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
    #: () -> Rusp::RemoteDB
    def self.remote
      r = @@remote
      pid = Native.rusp_getpid
      if r
        if @@remote_pid == pid
          now = Native.rusp_now_ms
          # a socket closed by an error is replaced at once; an idle one
          # is checked (one poll) for a server that went away meanwhile
          if r.usable? && (now - @@remote_used < IDLE_CHECK_MS || DB.transaction_depth > 0 || r.alive?)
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
      @@remote_used = Native.rusp_now_ms
      DB.reset_depth
      r
    end

    # More connections for the reads of parked requests (RUSP_DB_POOL,
    # connections per worker in all, default 1): a parked request's SELECT
    # outside a transaction goes to the connection of this worker with the
    # fewest queries in flight, so the server runs several of the worker's
    # queries at once (one connection runs its pipelined queries one after
    # another). Writes, transactions and everything else use DB.remote, so
    # changes, insert ids and transactions stay on one connection.
    @@pool = [RemoteDB.new]
    @@pool.clear
    @@pool_pid = 0
    POOL_SIZE = (ENV["RUSP_DB_POOL"] || "1").to_i

    # The connection a parked request's read goes to (DB.remote when there
    # is no pool or this is not such a read).
    #: () -> Rusp::RemoteDB
    def self.remote_read
      r = DB.remote
      return r if POOL_SIZE <= 1
      pid = Native.rusp_getpid
      if @@pool_pid != pid
        @@pool.each { |x| x.abandon }
        @@pool.clear
        @@pool_pid = pid
      end
      best = r
      n = r.inflight
      return r if n == 0
      @@pool.each do |x|
        next unless x.usable?
        k = x.inflight
        if k < n
          best = x
          n = k
        end
      end
      if n > 0 && @@pool.size < POOL_SIZE - 1
        c = DB.config
        x = c.kind == 1 ? DB.open_postgresql(c) : DB.open_mysql(c)
        @@pool << x
        return x
      end
      best
    end

    # Model loads outside a transaction while queries block (no parking;
    # counts and raw SQL stay on the first): the worker's turn_size
    # connections in turn, so each server backend runs a
    # share of the worker's queries. On this machine the backends share the
    # cores with the workers, and the scheduler likely leaves a busy thread
    # less of them once the machine is full: one backend per worker, busy with
    # all its queries, made the slowest 0.1% wait for it (p99.9 245 ms
    # against 198 with three, the room page under load 135-215,
    # docs/performance-http.md Part 10). Writes, transactions and
    # everything else stay on DB.remote.
    @@turn = 0
    TURN_LOCAL = 3
    @@turn_n = -1

    # RUSP_DB_POOL when set; else TURN_LOCAL on a database on this
    # machine, 1 on a remote one (asked once a process); 1 from the moment
    # raw SQL changed the first connection's session (turn_note).
    #: () -> Integer
    def self.turn_size
      n = @@turn_n
      return n if n >= 0
      w = ENV["RUSP_DB_POOL"].to_s
      n = !w.empty? ? w.to_i : (DB.on_this_machine? ? TURN_LOCAL : 1)
      n = 1 if n < 1
      @@turn_n = n
      n
    end
    #: () -> Rusp::RemoteDB
    def self.remote_turn
      r = DB.remote
      size = DB.turn_size
      return r if size <= 1
      pid = Native.rusp_getpid
      if @@pool_pid != pid
        @@pool.each { |x| x.abandon }
        @@pool.clear
        @@pool_pid = pid
      end
      if @@pool.size < size - 1
        c = DB.config
        x = c.kind == 1 ? DB.open_postgresql(c) : DB.open_mysql(c)
        @@pool << x
        return x
      end
      @@turn = (@@turn + 1) % size
      return r if @@turn == 0 || @@turn > @@pool.size
      x = @@pool[@@turn - 1]
      x.usable? ? x : r
    end

    # Raw SQL (connection.execute, select_value, ...) runs on the first
    # connection. One that leaves state in its session -- SET (search_path,
    # time zone, ...), RESET, a temporary table, a cursor, a prepared
    # statement, LISTEN, USE, set_config() -- would not be seen by reads on
    # the others, so from then on this process's reads stay on the first
    # (the others' connect-time settings, database.yml's variables and
    # schema_search_path, are the same on every connection). Advisory
    # locks, currval() and LAST_INSERT_ID() are raw SQL too: they stay on
    # the first connection whatever this says.
    #: (String) -> void
    def self.turn_note(sql)
      return nil if @@turn_n == 1
      head = sql.lstrip[0, 32].to_s.upcase
      sticky = head.start_with?("SET ") || head.start_with?("RESET") || head.start_with?("DECLARE") ||
               head.start_with?("PREPARE") || head.start_with?("LISTEN") || head.start_with?("USE ") ||
               head.start_with?("DISCARD") || head.start_with?("LOCK") ||
               (head.start_with?("CREATE") && head.include?("TEMP")) || sql.downcase.include?("set_config")
      @@turn_n = 1 if sticky
      nil
    end

    # A pooled connection failed: forgotten (the next read opens another).
    #: (Rusp::RemoteDB) -> void
    def self.drop_pooled(r)
      return nil if r.equal?(@@remote)
      list = [RemoteDB.new]
      list.clear
      @@pool.each { |x| list << x unless x.equal?(r) }
      @@pool = list
      r.shut
      nil
    end

    # The event loop's call when a remote connection's socket is readable
    # while parked requests wait on it (Rusp.park_fd_ready).
    #: (Integer) -> void
    def self.remote_fd_ready(fd)
      pid = Native.rusp_getpid
      r = @@remote
      if r && @@remote_pid == pid && r.socket_fd == fd
        r.pump_ready(fd)
        return nil
      end
      return nil unless @@pool_pid == pid
      @@pool.each do |x|
        if x.socket_fd == fd
          x.pump_ready(fd)
          return nil
        end
      end
      nil
    end

    # Forgets the remote connection (closing it when it is this process's).
    def self.disconnect_remote
      r = @@remote
      mine = @@remote_pid == Native.rusp_getpid
      if r
        if mine
          r.shut
        else
          r.abandon
        end
      end
      @@remote = nil
      @@remote_pid = 0
      mine_pool = @@pool_pid == Native.rusp_getpid
      @@pool.each { |x| mine_pool ? x.shut : x.abandon }
      @@pool.clear
      @@pool_pid = 0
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

    # (Under DB.synchronize, like every SQLite call: multi-loop workers
    # share the connection.)
    #: (String, Array[untyped]) -> Array[Hash[String, untyped]]
    def self.remote_execute(sql, binds)
      DB.synchronize do
        begin
          DB.remote.execute(sql, binds)
        rescue ConnectionNotEstablished
          raise unless DB.retryable?(sql)
          DB.disconnect_remote
          DB.remote.execute(sql, binds)
        end
      end
    end

    def self.remote_value(sql, binds)
      DB.synchronize do
        begin
          DB.remote.get_first_value(sql, binds)
        rescue ConnectionNotEstablished
          raise unless DB.retryable?(sql)
          DB.disconnect_remote
          DB.remote.get_first_value(sql, binds)
        end
      end
    end

    # A transaction statement on SQLite (c) or the remote server (c nil).
    #: (Rusp::SQLite::Database?, String) -> void
    def self.exec_on(c, sql)
      t0 = $rusp_rl_sqlon ? Native.rusp_now_us : 0
      if c
        c.exec_cached(sql) # BEGIN IMMEDIATE, COMMIT, SAVEPOINT ...: parsed once
      else
        DB.remote.exec(sql)
      end
      DB.tx_seen(sql, t0) if $rusp_rl_sqlon
      nil
    end

    # ROLLBACK of the outermost transaction on SQLite (one SQLite has not
    # rolled back already), seen in the log and the events.
    #: (Rusp::SQLite::Database) -> void
    def self.tx_rollback(c)
      return nil if c.autocommit?
      t0 = $rusp_rl_sqlon ? Native.rusp_now_us : 0
      c.exec("ROLLBACK")
      DB.tx_seen("ROLLBACK", t0) if $rusp_rl_sqlon
      nil
    end

    # A transaction statement for the log and sql.active_record, in the
    # words of the database's own driver: SQLite's BEGIN immediate
    # TRANSACTION / COMMIT TRANSACTION, the server databases' BEGIN / COMMIT.
    #: (String, Integer) -> void
    def self.tx_seen(sql, t0)
      text = sql
      if DB.kind == 0
        text = "BEGIN immediate TRANSACTION" if sql == "BEGIN IMMEDIATE"
        text = "COMMIT TRANSACTION" if sql == "COMMIT"
        text = "ROLLBACK TRANSACTION" if sql == "ROLLBACK"
      elsif sql == "BEGIN IMMEDIATE"
        text = "BEGIN"
      end
      RequestLog.sql(text, [], t0)
      nil
    end

    # ROLLBACK of the outermost transaction, on a remote server: a
    # connection lost meanwhile has rolled back already.
    def self.remote_rollback
      r = @@remote
      return nil if r.nil?
      begin
        unless r.autocommit?
          t0 = $rusp_rl_sqlon ? Native.rusp_now_us : 0
          r.exec("ROLLBACK")
          DB.tx_seen("ROLLBACK", t0) if $rusp_rl_sqlon
        end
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
      DB.route_table(table) if $rusp_multi_db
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
      DB.route_table(table) if $rusp_multi_db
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
      DB.route_table(table) if $rusp_multi_db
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
    #: (Rusp::DBConfig) -> Rusp::DBConfig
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
      # the authentication choices (docs/security.md) carry over
      %w[get_server_public_key allow_cleartext_password].each do |k|
        v = c.variables[k]
        a.variables[k] = v if v
      end
      a
    end

    # Replaced by gems/rusp_pg/postgresql.rb when the app is built with the PostgreSQL
    # adapter (gem "rusp_pg").
    #: (Rusp::DBConfig) -> Rusp::RemoteDB
    def self.open_postgresql(cfg)
      raise ConnectionNotEstablished, "the PostgreSQL adapter is not compiled into this app: add gem \"rusp_pg\" to the Gemfile " \
                                      "or set RUSP_DB_ADAPTERS=postgresql when running rusp build"
    end

    # Replaced by gems/rusp_mysql/mysql.rb.
    #: (Rusp::DBConfig) -> Rusp::RemoteDB
    def self.open_mysql(cfg)
      raise ConnectionNotEstablished, "the MySQL adapter is not compiled into this app: add gem \"rusp_mysql\" to the Gemfile " \
                                      "or set RUSP_DB_ADAPTERS=mysql2 when running rusp build"
    end
  end
end

module Rusp
  # db/schema.rb and db/structure.sql from a PostgreSQL or MySQL database:
  # lib/rusp/record/adapters/remote.rb replaces these (SQLite has its own, in
  # record_migration.rb).
  #: (String) -> String
  def self.schema_rb_remote(header)
    header + "end\n"
  end

  #: (String) -> String
  def self.schema_dump_remote(header)
    header
  end
end

module Rusp
  # Do a server database's queries park and pipeline? RUSP_DB_PARK=1 / =0,
  # else where the database is (on another machine: yes). Decided once;
  # the adapters' pipelining reads it per query (RemoteBase#run).
  #: () -> bool
  def self.db_park?
    return $rusp_db_park if $rusp_db_park_known
    v = ENV["RUSP_DB_PARK"].to_s
    $rusp_db_park = v.empty? ? !DB.on_this_machine? : v == "1"
    $rusp_db_park_known = true
    $rusp_db_park
  end

  # Parked requests (lib/rusp/server/park.rb): with a PostgreSQL or MySQL
  # database every request runs parkable -- a query waits for its answer
  # parked, so the worker serves its other connections meanwhile, and
  # several requests' queries share the worker's one connection
  # (RemoteBase#run_pipelined). By default where the database is
  # (DB.on_this_machine?): on this machine queries block -- its backends
  # need the cores the parked requests would wait for, and a parked request
  # can neither move to another worker nor make its worker look held up,
  # so the requests parked behind one connection shared its tail (a quarter
  # of the p99 blocking); on another machine they park and pipeline, one
  # connection overlapping the round trips of many requests (3.3 times
  # Go's rate at a third of its p99 through a 1 ms proxy). RUSP_DB_PARK=1 /
  # =0 decides instead (performance-http.md, Part 9). RUSP_PARK=1 runs
  # every request on a coroutine for its other waits (long polls,
  # Rusp.sleep_ms, tasks).
  #: () -> bool
  #
  # With SQLite, a request that may write (not GET/HEAD) is parked by
  # retrying when its first write meets another worker's lock or waits
  # for its turn on the writers' queue (Rusp::DB.park_wait, park_turn,
  # Rusp::WriteBusy); RUSP_PARK_WRITES=0 turns it off.
  #: () -> bool
  def self.db_blocks?
    DB.kind > 0 && !Rusp.park_requests?
  end

  def self.park_requests?
    return true if $rusp_park_all
    return Rusp.db_park? if DB.kind > 0
    !DB.readonly? && ENV["RUSP_PARK_WRITES"] != "0"
  end

  #: (bool) -> bool
  def self.park_request?(get)
    DB.kind > 0 || !get || $rusp_park_all
  end

  #: () -> bool
  def self.park_by_retry?
    DB.kind == 0
  end

  # (a transaction holds the worker's one connection: no other request
  # runs on it before it ends)
  #: () -> bool
  def self.preempt_ok?
    DB.transaction_depth == 0
  end

  #: (Integer) -> bool
  def self.park_ticket_ready?(t)
    SQLite.rusp_sq_wready(DB.path + "-wlock", t) != 0 # (1: its turn; -1: lost, a new ticket when it runs)
  end

  #: (Integer) -> void
  def self.park_ticket_drop(t)
    SQLite.rusp_sq_wdrop(DB.path + "-wlock", t)
    nil
  end

  #: (Integer) -> void
  def self.park_fd_ready(fd)
    DB.remote_fd_ready(fd)
  end
end

module Rusp
  module RequestLog
    # SQLite's statements are logged with their values written in.
    #: () -> bool
    def self.sql_inline?
      DB.kind == 0
    end
  end
end
