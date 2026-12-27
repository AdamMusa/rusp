# What the PostgreSQL and MySQL adapters share (compiled in only with one
# of them, gems/rusp_pg/postgresql.rb or gems/rusp_mysql/mysql.rb): the statement cache and
# rows as Hashes (Rusp::RemoteBase), the rewriting of the framework's
# SQLite-dialect SQL (Rusp::SQLText), db:schema:dump from the server's
# catalog.
require_relative "../../net/socket"

module Rusp
  # One query in flight on a pipelined connection (RemoteBase#run_pipelined):
  # its statement (where its rows go), the parked request waiting for it,
  # and what the server answered about it.
  class PipeEntry
    attr_reader :st #: Rusp::SQLite::Statement
    attr_reader :owner #: Rusp::ParkedRequest?
    attr_accessor :done #: bool
    attr_accessor :err #: Rusp::SQLiteError?
    attr_accessor :failed #: Rusp::Error?
    attr_accessor :status #: Integer
    attr_accessor :changes #: Integer
    attr_accessor :last_id #: Integer
    attr_accessor :phase #: Integer
    attr_accessor :ncols #: Integer

    #: (Rusp::SQLite::Statement, Rusp::ParkedRequest?) -> void
    def initialize(st, owner)
      @st = st
      @owner = owner
      @done = false
      @err = nil
      @failed = nil
      @status = 0
      @changes = -1
      @last_id = 0
      @phase = 0
      @ncols = 0
    end

    #: () -> Array[Rusp::PipeEntry]
    def self.list
      a = [PipeEntry.new(SQLite::Statement.remote("", ""), nil)]
      a.pop
      a
    end
  end

  # What the network adapters share: the statement cache, rows as Hashes,
  # the catalog defaults. Every result goes into a Rusp::SQLite::Statement
  # in remote mode, so the ORM reads rows the same way whatever the
  # database.
  class RemoteBase < RemoteDB
    attr_reader :config

    # @rbs @stmts: Hash[String, Rusp::SQLite::Statement]
    # @rbs @serial_tables: Hash[String, bool]

    #: (Rusp::DBConfig) -> void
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
      # The pipeline (run_pipelined): queries in flight, oldest first; the
      # parked requests waiting for a place in it (FIFO); places promised
      # to woken ones; whether the event loop watches the socket.
      @pending = PipeEntry.list
      @slot_waiters = ParkedRequest.list
      @drain_waiters = ParkedRequest.list # parked until nothing is in flight
      @granted = 0
      @watch_fd = -1 # the descriptor the event loop watches for us
      @pipe_max = 0 # queries in flight at once (0: no pipeline)
      @corked = false # queries queued for the pass's one write (cork_flush)
      @clones = RemoteBase.clone_table
    end

    #: () -> Hash[String, Array[Rusp::SQLite::Statement]]
    def self.clone_table
      h = { "" => [SQLite::Statement.remote("", "")] }
      h.delete("")
      h
    end

    #: () -> Hash[String, Rusp::SQLite::Statement]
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
      $stderr.write("rusp db: #{msg}\n") if ENV["RUSP_DB_NOTICES"] == "1"
      nil
    end

    # The cached statement for this SQL text (translated to the server's
    # dialect once).
    #: (String) -> Rusp::SQLite::Statement
    def prepare(sql)
      s = @stmts[sql]
      if s
        return s unless s.busy
        # Busy (another parked request's query is in flight with it, or
        # this is a query from inside its row loop): a copy that shares
        # the server-side statement and has a result store of its own.
        return clone_of(s) if s.rready
        return SQLite::Statement.remote(sql, translate(sql))
      end
      s = SQLite::Statement.remote(sql, translate(sql))
      @stmts[sql] = s
      s
    end

    # Done with a statement from prepare: its rows are dropped.
    #: (Rusp::SQLite::Statement) -> void
    def release(st)
      st.reset
      return nil if st.rclone # (back in its pool, store kept)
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
      drop_clones
      nil
    end

    # A free copy of the prepared statement `s` (made the first time, then
    # kept in a pool per SQL text).
    #: (Rusp::SQLite::Statement) -> Rusp::SQLite::Statement
    def clone_of(s)
      pool = @clones[s.sql]
      if pool.nil?
        pool = [s]
        pool.clear
        @clones[s.sql] = pool
      end
      pool.each do |c|
        if !c.busy && c.rready
          c.remote_clone_from(s) if c.rname != s.rname || c.rid != s.rid
          return c
        end
      end
      c = SQLite::Statement.remote(s.sql, s.rtranslated)
      c.remote_clone_from(s)
      pool << c if pool.size < 32
      c
    end

    #: () -> void
    def drop_clones
      @clones.each_value do |pool|
        pool.each do |c|
          c.rready = false
          c.remote_free unless c.busy
        end
      end
      @clones = RemoteBase.clone_table
      nil
    end

    # The server-side statement is no longer needed (subclasses deallocate it).
    #: (Rusp::SQLite::Statement) -> void
    def forget_statement(st)
      nil
    end

    # Runs the statement with the binds and buffers its rows in `st`. In
    # a parked request (lib/rusp/server/park.rb), outside a transaction,
    # a statement already prepared goes into the pipeline and the request
    # waits parked for its answer; anything else runs directly once the
    # queries in flight are answered.
    #: (Rusp::SQLite::Statement, Array[untyped]) -> void
    def run(st, binds)
      if @pipe_max > 0 && Rusp.parking? && DB.transaction_depth == 0 && !@in_txn
        # (a statement's first run prepares it on the server first: a short
        # round trip of its own, with nothing else in flight)
        ok = pipe_ok?(st, binds)
        if ok && !st.rready
          drain_pipeline unless @pending.empty?
          prepare_remote(st)
        end
        if ok && st.rready
          run_pipelined(st, binds)
          return nil
        end
      end
      drain_pipeline unless @pending.empty?
      run_direct(st, binds)
      nil
    end

    # Prepares the statement on the server (it may stay unprepared: then
    # it runs directly).
    #: (Rusp::SQLite::Statement) -> void
    def prepare_remote(st)
      nil
    end

    #: (Rusp::SQLite::Statement, Array[untyped]) -> void
    def run_direct(st, binds)
      raise Error, "#{adapter_name}: run not implemented"
    end

    # ---- the pipeline ----------------------------------------------------------
    #
    # Several parked requests' queries in flight on the one connection: each
    # is sent at once, behind the others; the server answers them in order,
    # so the answers are matched to the queries by position. The event loop
    # watches the socket while any is in flight and calls pump_ready; a
    # request whose answer is complete is woken (in the order the queries
    # were sent). Only statements the adapter allows (pipe_ok?) and only
    # outside transactions: a transaction, a statement being prepared, any
    # other use of the socket first takes every answer in flight
    # (drain_pipeline), so it never meets someone else's.

    # May this statement (already prepared) be pipelined?
    #: (Rusp::SQLite::Statement, Array[untyped]) -> bool
    def pipe_ok?(st, binds)
      false
    end

    # Writes the statement's execution to the socket (nothing read), or
    # queues it for send_queued: true when queued.
    #: (Rusp::SQLite::Statement, Array[untyped]) -> bool
    def send_pipelined(st, binds)
      false
    end

    # Reads the answer of the oldest query in flight into its statement:
    # 1 when it is complete, 0 when more input is needed and `block` is
    # false (with `block`, waits for it).
    #: (Rusp::PipeEntry, bool) -> Integer
    def pump_entry(e, block)
      1
    end

    # After the answer: the connection's state from it, its error raised.
    #: (Rusp::PipeEntry, Array[untyped]) -> void
    def finish_pipelined(e, binds)
      nil
    end

    # The socket's descriptor (-1 when closed).
    #: () -> Integer
    def socket_fd
      -1
    end

    #: () -> Integer
    def inflight
      @pending.size + @granted
    end

    #: (Rusp::SQLite::Statement, Array[untyped]) -> void
    def run_pipelined(st, binds)
      me = Rusp.park_current
      # A place in the pipeline, behind the requests already waiting for one.
      if !@slot_waiters.empty? || @pending.size + @granted >= @pipe_max
        if me
          @slot_waiters << me
          Rusp.park_wait while @slot_waiters.include?(me)
          @granted -= 1 if @granted > 0
        else
          drain_pipeline
        end
      end
      raise ConnectionNotEstablished, "the database connection is closed" if socket_fd < 0
      e = PipeEntry.new(st, me)
      st.remote_begin
      # (queued, when the adapter can: the queries the pass's parked
      # requests send go out in one write, cork_flush, as the loop gets
      # its turn back)
      if send_pipelined(st, binds)
        @corked = true
        DB.cork_note(self)
      end
      @pending << e
      watch(true)
      # (woken by pump_ready once the answer is in; a drain by another
      # request may also have read it meanwhile)
      Rusp.park_wait until e.done
      f = e.failed
      raise f if f
      finish_pipelined(e, binds)
      nil
    end

    # The event loop: the socket is readable.
    #: (Integer) -> void
    def pump_ready(fd)
      if @pending.empty?
        # readable with nothing in flight (the server closed the
        # connection, or sent a notice): out of the poller, or the loop
        # would be woken for it again and again; the next direct use reads
        # (or fails on) whatever it is
        watch(false)
        return nil
      end
      pump(false)
      nil
    end

    # Takes every answer that has arrived (with `block`, every answer in
    # flight) and wakes their requests in order.
    #: (bool) -> void
    def pump(block)
      while !@pending.empty?
        e = @pending[0]
        r = 0
        begin
          r = pump_entry(e, block)
        rescue Error => ex
          pipe_fail(ex)
          return nil
        end
        break if r == 0
        @pending.shift
        e.done = true
        o = e.owner
        Rusp.park_wake(o) unless o.nil?
        grant_slots
      end
      # (The socket stays in the loop's poller until the connection
      # closes: taking it out and putting it back cost two kevent/epoll
      # calls per pipelined query. While nothing is in flight it is quiet
      # -- a direct query reads its answer before the loop polls again --
      # and a wake-up with nothing pending takes it out: pump_ready.)
      wake_drained if @pending.empty?
      nil
    end

    # Waits for every query in flight to be answered: parked in a parked
    # request (behind the others waiting so), else reading them now.
    #: () -> void
    def park_drain
      return nil if @pending.empty?
      me = Rusp.park_current
      if me.nil?
        drain_pipeline
        return nil
      end
      @drain_waiters << me
      Rusp.park_wait while @drain_waiters.include?(me)
      nil
    end

    #: () -> void
    def wake_drained
      return nil if @drain_waiters.empty?
      w = @drain_waiters
      @drain_waiters = ParkedRequest.list
      w.each { |x| Rusp.park_wake(x) }
      nil
    end

    # Every answer in flight read (their requests woken): the socket is
    # free for a direct use.
    #: () -> void
    def drain_pipeline
      cork_flush
      pump(true) until @pending.empty?
      nil
    end

    # The queued queries out, in one write (a connection that fails fails
    # what was in flight on it).
    #: () -> void
    def cork_flush
      return nil unless @corked
      @corked = false
      begin
        send_queued
      rescue Error => ex
        pipe_fail(ex)
      end
      nil
    end

    # Writes what send_pipelined queued.
    #: () -> void
    def send_queued
      nil
    end

    # Places freed: wake the requests waiting for one, oldest first.
    #: () -> void
    def grant_slots
      while !@slot_waiters.empty? && @pending.size + @granted < @pipe_max
        w = @slot_waiters.shift
        @granted += 1
        Rusp.park_wake(w)
      end
      nil
    end

    # The connection failed with queries in flight: each of them fails.
    #: (Rusp::Error) -> void
    def pipe_fail(ex)
      list = @pending
      @pending = PipeEntry.list
      watch(false)
      list.each do |e|
        e.failed = ex
        e.done = true
        o = e.owner
        Rusp.park_wake(o) unless o.nil?
      end
      @granted = 0
      w = @slot_waiters
      @slot_waiters = ParkedRequest.list
      w.each { |x| Rusp.park_wake(x) }
      wake_drained
      nil
    end

    #: (bool) -> void
    def watch(on)
      if on
        return nil if @watch_fd >= 0
        fd = socket_fd
        return nil if fd < 0
        @watch_fd = fd
        Rusp.park_watch_fd(fd, true)
      elsif @watch_fd >= 0
        Rusp.park_watch_fd(@watch_fd, false)
        @watch_fd = -1
      end
      nil
    end

    # Before the socket closes: out of the loop's poller, and whatever was
    # in flight fails.
    #: () -> void
    def pipe_close
      pipe_fail(ConnectionNotEstablished.new("the database connection was closed")) unless @pending.empty?
      watch(false)
      nil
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

    # PRAGMA table_xinfo: name, type (Rusp's type names: INTEGER, REAL,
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
        return s.sub(/\s+IF\s+NOT\s+EXISTS\s+/i, " ") + " /*rusp:ifne*/" if kind == 2 && s.match?(/\sIF\s+NOT\s+EXISTS\s/i)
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

module Rusp
  # db/schema.rb from a PostgreSQL or MySQL database (the SQLite form,
  # Rusp.schema_rb, reads SQLite's own catalog).
  #: (String) -> String
  def self.schema_rb_remote(header)
    out = +header
    fks = +""
    first = true
    DB.table_names.each do |t|
      next if t == "schema_migrations" || t == "ar_internal_metadata" || t.start_with?("rusp_")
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
        ty = Rusp.schema_type_remote(c["sql_type"].to_s)
        if c["hidden"].to_i >= 2
          out << "    t.virtual #{n.dump}, type: :#{ty[0]}, as: #{c["generated"].to_s.dump}, stored: #{c["hidden"].to_i == 3}\n"
          next
        end
        line = +"    t.#{ty[0]} #{n.dump}"
        line << ty[1]
        line << ", default: " + Rusp.schema_literal(c["dflt_value"], ty[0]) unless c["dflt_value"].nil?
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
