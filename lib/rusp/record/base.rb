# Rusp::Record -- the ORM, on SQLite (and PostgreSQL and MySQL).
#
#   class Post < ApplicationRecord
#     belongs_to :author, counter_cache: true
#     has_many :comments, as: :commentable, dependent: :destroy
#     has_many :tags, through: :taggings
#     enum :status, [:draft, :published]
#     scope :recent, -> { order(created_at: :desc) }
#     searchable :title, :body
#     validates :title, presence: true, length: { maximum: 120 }
#   end
#
#   Post.published.includes(:author, :tags).where(created_at: 1.week_ago..).page(2).per(20)
#
# Columns come from the table itself. `rusp build` reads the
# migrations and the models and generates real methods for attributes,
# associations, scopes and enums (Spinel cannot define methods at run
# time), in tmp/rusp/attributes.rb.
#
# The pieces live in:
#   record.rb              connection, transactions, Errors, Record (persistence, dirty tracking)
#   record_relation.rb     Relation (query building), GroupedRelation, pagination, batches
#   record_associations.rb associations, eager loading, joins, counter caches, touch
#   record_migration.rb    migrations (reversible), rollback, seeds, schema dump, db:* commands
#   record_search.rb       full-text search (SQLite FTS5)
#   validator.rb           Rusp::Validator (param validation without a model)
require_relative "../crypto/secure_random"
require_relative "adapters/sqlite"
require_relative "adapters/adapter"

require_relative "errors"

# Set in the master before it forks: the supervisor checkpoints the WAL
# (DB.master_checkpoint), so a worker's own automatic checkpoint is only a
# safety net.
$rusp_db_ckpt_master = false
$rusp_in_pass = false # an event loop's pass with group commit on (DB.batch_transaction)

module Rusp
  # One SQLite connection per process (Rusp::SQLite, the vendored
  # engine), opened lazily (so it is never shared across a fork) and guarded
  # by Rusp.synchronize for multi-loop workers. Statements are prepared
  # once per SQL text and cached for the life of the connection.
  # Several databases (config/database.yml with named entries,
  # connects_to): rusp/record/multi_db routes each statement to its
  # database and sets this. A one-database app pays one global test per
  # statement.
  $rusp_multi_db = false

  module DB
    @@conn = nil
    @@pid = 0
    @@path = ""
    @@queries = 0
    @@txns = 0 # top-level transactions begun (DB.transaction_count)
    @@depth = 0
    @@commit_records = []
    @@commit_kinds = []

    # Cached statements before the cache is flushed (IN lists of every
    # length and literal values would otherwise grow it without bound).
    STATEMENT_CACHE_LIMIT = 1000

    def self.path
      return @@path unless @@path.empty?
      e = ENV["DATABASE_PATH"]
      return e if e && !e.empty?
      d = DB.config.database
      DB.config.kind == 0 && !d.empty? ? d : "db/#{ENV["RUSP_ENV"] || "development"}.sqlite3"
    end

    def self.path=(p)
      @@path = p
    end

    @@readonly = false

    # A read-only database (opened without write access; never migrated).
    # Also DATABASE_READONLY=1.
    def self.readonly=(v)
      @@readonly = v ? true : false
    end

    def self.readonly?
      @@readonly || ENV["DATABASE_READONLY"] == "1"
    end

    #: () -> Rusp::SQLite::Database
    def self.conn
      c = @@conn
      return c if c && @@pid == Native.rusp_getpid
      if DB.kind > 0
        raise ConnectionNotEstablished, "DB.conn is the SQLite connection; this app uses #{DB.config.adapter} (use DB.execute / DB.remote)"
      end
      p = path
      dir = File.dirname(p)
      Dir.mkdir(dir) if !dir.empty? && dir != "." && !Dir.exist?(dir) && !p.start_with?("file:")
      c = SQLite::Database.new(p, readonly: readonly?, busy_timeout: 5000)
      @@conn = c
      @@pid = Native.rusp_getpid
      @@depth = 0
      c
    end

    def self.synchronize(&block)
      Rusp.synchronize(&block)
    end

    # ---- checkpoints off the request path --------------------------------
    # In WAL mode SQLite copies the log back into the database file (a
    # checkpoint: page writes and two fsyncs) in whichever connection's
    # COMMIT crosses wal_autocheckpoint pages -- on a worker, that stalls
    # every connection of its event loop. Under the supervisor the master
    # runs a PASSIVE checkpoint (it never waits for a lock and never blocks
    # a reader or a writer) every checkpoint_interval_ms, and workers keep
    # a large wal_autocheckpoint only as a safety net. 0 turns it off (each
    # worker checkpoints itself, SQLite's default). Also RUSP_DB_CHECKPOINT_MS.
    @@ckpt_interval = -1
    @@ckpt_next = 0

    def self.checkpoint_interval_ms=(ms)
      @@ckpt_interval = ms.to_i < 0 ? 0 : ms.to_i
    end

    def self.checkpoint_interval_ms
      return @@ckpt_interval if @@ckpt_interval >= 0
      e = ENV["RUSP_DB_CHECKPOINT_MS"].to_s
      e.empty? ? 200 : e.to_i
    end

    # The master checkpoints this app's database.
    def self.master_checkpoints?
      DB.kind == 0 && !readonly? && checkpoint_interval_ms > 0
    end

    # In the master, before each fork (after its own connection is closed).
    def self.checkpointer_forking
      $rusp_db_ckpt_master = master_checkpoints?
      nil
    end

    # In the master, on each turn of the supervision loop.
    def self.master_checkpoint(now_ms)
      return nil if now_ms < @@ckpt_next || !$rusp_db_ckpt_master
      @@ckpt_next = now_ms + checkpoint_interval_ms
      # no log, nothing to copy (and no database to open yet)
      return nil unless File.exist?(path + "-wal")
      begin
        conn.exec("PRAGMA wal_checkpoint(PASSIVE)")
      rescue StandardError => e
        # a busy or locked database: the next tick tries again
        nil
      end
      nil
    end

    # A solo process (lib/rusp/server/lean_master.rb): no master, no
    # checkpointer process; it checkpoints itself, on a quiet tick of its
    # event loop (no connection, nothing served since the last tick), at
    # most every checkpoint_interval_ms, and only when its connection has
    # written since (SQLite's automatic checkpoint in a COMMIT stays at its
    # default, the net for a solo process that is never quiet: it hands
    # over to the master before that matters).
    @@solo_seen = 0

    def self.solo_checkpoint(now_ms)
      c = @@conn
      return nil if c.nil? || now_ms < @@ckpt_next || !master_checkpoints? || @@pid != Native.rusp_getpid
      @@ckpt_next = now_ms + checkpoint_interval_ms
      v = c.version
      return nil if v == @@solo_seen
      begin
        c.exec("PRAGMA wal_checkpoint(PASSIVE)")
        @@solo_seen = v
      rescue StandardError => e
        # a busy or locked database: the next quiet tick tries again
        nil
      end
      nil
    end

    def self.disconnect!
      c = @@conn
      # A connection inherited across fork belongs to the parent: forget it
      # without closing (closing would touch the parent's WAL locks).
      c.close if c && @@pid == Native.rusp_getpid
      @@conn = nil
      @@pid = 0
      @@depth = 0
      @@read_txn = false
      $rusp_read_open = false
      DB.disconnect_remote
    end

    $rusp_rl_db = true # (request logs: the Completed line names the database's time)

    # Rows as Hashes keyed by column name (migrations, framework tables,
    # raw SQL). Models load through `query`, straight off the statement.
    #: (String, ?Array[untyped]) -> Array[Hash[String, untyped]]
    def self.execute(sql, binds = [])
      return execute_unwatched(sql, binds) unless $rusp_sql_watched
      t0 = Native.rusp_now_us
      rows = execute_unwatched(sql, binds)
      sql_ran(sql, t0, rows.size)
      RequestLog.sql(sql, binds, t0) if $rusp_rl_sqlon
      rows
    end

    #: (String, Array[untyped]) -> Array[Hash[String, untyped]]
    def self.execute_unwatched(sql, binds)
      DB.route(sql, binds) if $rusp_multi_db
      DB.qc_write(sql) if $rusp_qc_on # (raw SQL may write)
      @@queries += 1
      if DB.kind > 0
        DB.turn_note(sql) # (raw SQL may leave state in the first connection's session)
        return DB.remote_execute(sql, binds)
      end
      DB.end_read if @@read_txn # (it may write)
      begin
        synchronize { conn.execute(sql, binds) }
      rescue SQLError => e
        raise DB.statement_error(e, sql, binds, 0)
      end
    end

    # A statement SQLite refused, reported with what it needs to be fixed: an unknown column or a
    # syntax error as "SQLite3::SQLException: no such column: posts.nope:",
    # the statement with its values and a caret under where SQLite stopped;
    # a constraint as "SQLite3::ConstraintException: NOT NULL constraint
    # failed: posts.created_at" (its class kept: NotNullViolation, ...). The
    # statement is in the log and the events, as one that ran. (A busy
    # database is left as it is: the caller parks and runs it again.)
    #: (ActiveRecord::StatementInvalid, String, Array[untyped], Integer) -> ActiveRecord::StatementInvalid
    def self.statement_error(e, sql, binds, t0)
      return e if DB.kind > 0 || e.message.start_with?("SQLite3::")
      prim = e.code & 0xff
      return e if prim == 5 || prim == 6
      msg = e.message
      if prim == 1
        msg = "SQLite3::SQLException: " + msg + ":\n" + RequestLog.inline_sql(sql, binds)
        off = e.sql_offset
        if off >= 0 && off <= sql.bytesize
          col = RequestLog.inline_sql(sql.byteslice(0, off).to_s, binds).length
          msg += "\n" + " " * col + "^"
        end
      elsif prim == 19
        msg = "SQLite3::ConstraintException: " + msg
      else
        msg = "SQLite3::Exception: " + msg
      end
      out = SQLite.error_for(e.code, msg)
      out.sql_offset = e.sql_offset
      RequestLog.sql(sql, binds, t0 > 0 ? t0 : Native.rusp_now_us) if $rusp_rl_sqlon
      out
    end

    # ---- one read snapshot per request, or per event-loop pass ---------
    # The reads of one GET (Rusp.request_begin .. request_done, from the
    # controller) share one SQLite read transaction, BEGIN at the first
    # one: in WAL mode every transaction takes and drops a read lock on
    # the shared-memory index, two fcntl calls on a file every worker
    # locks (with one connection per process none of them is absorbed in
    # process, as threads sharing a process would). A write, a
    # transaction or execute ends it first, so writes run as before. (Not
    # for other methods: a POST's reads are mostly around its write, and
    # BEGIN/COMMIT around them cost more than the locks they save: CRUD
    # mix +2.5% instructions when every request had one.)
    # Inside an event loop's pass ($rusp_read_pass, single-threaded
    # workers) the snapshot outlives the request: the requests that came
    # in the same read from a socket (pipelined) share it. The loop ends it
    # (Rusp.read_end) before it reads a socket again -- so a request never
    # runs on a snapshot older than its own arrival, and sees every write
    # committed before it, another worker's included -- and when the pass
    # ends, before it waits.
    @@read_txn = false
    @@in_request = false

    # Does the snapshot stay open after a request (see above)?
    #: () -> bool
    def self.pass_scoped?
      $rusp_read_pass && !Rusp.threaded?
    end

    def self.request_begin(get)
      DB.end_read if @@read_txn && !DB.pass_scoped?
      DB.qc_clear # (also what an action that raised left behind)
      $rusp_qc_on = $rusp_qc_default
      @@in_request = get && DB.kind == 0
      @@req_active = true
      @@wrote = false
      @@batch_req_txn = false
      @@batch_reqs += 1
      if @@batch_reqs >= BATCH_WINDOW
        # (group commit's load estimate, renewed every BATCH_WINDOW requests)
        @@batch_heavy = @@batch_txns * 2 >= @@batch_reqs
        @@batch_reqs = 0
        @@batch_txns = 0
      end
      nil
    end

    def self.request_done
      DB.end_read if @@read_txn && !DB.pass_scoped?
      DB.qc_clear if $rusp_qc_on
      $rusp_qc_on = false
      @@in_request = false
      @@req_active = false
      nil
    end

    # ---- the query cache of a controller action -------------------------
    # While an action runs, a model query (Record.rusp_rows_of: find, find_by,
    # where(...).to_a, associations) that is the same SQL with the same
    # binds as an earlier one of the same request is answered from that
    # earlier result: fresh records made from the rows read then, so
    # changing one never changes another. The rows are kept in C, in a row
    # store per query (SQLite::Statement#capture_into: the cells' bytes,
    # no Ruby objects), and an answer from the cache is read by the same
    # row loop as a fresh result. Any write -- execute, write, a
    # transaction, a query that is not a SELECT -- empties it, and it is
    # emptied and off again when the action ends (App#dispatch turns it off
    # when the action raised, and the next action empties it before use):
    # nothing crosses requests.
    # Outside actions it is off (one global test per query). Writes by
    # other processes during the action are not seen.
    # RUSP_QUERY_CACHE=0 turns it off.
    # The entries are parallel arrays, newest last, looked up from the
    # newest back: no key String built and hashed per query (an action runs
    # a few queries; at most QC_MAX are compared).
    QC_SQL = [""] # each entry's SQL (a copy: never the caller's String)
    QC_SQL.clear
    QC_BINDS = [] #: Array[Array[untyped]]
    QC_ROWS = [0] # ... the C row store of its rows
    QC_ROWS.clear
    QC_NAMES = [[""]] # ... and their column names
    QC_NAMES.clear
    QC_MAX = 256 # entries per action, then it starts over
    @@qc_reader = nil
    $rusp_qc_default = ENV["RUSP_QUERY_CACHE"] != "0"

    # The entry for `sql` with `binds`, or -1.
    #: (String, Array[untyped]) -> Integer
    def self.qc_find(sql, binds)
      i = QC_SQL.size - 1
      n = sql.bytesize
      while i >= 0
        s = QC_SQL[i]
        return i if s.bytesize == n && s == sql && DB.qc_same_binds(QC_BINDS[i], binds)
        i -= 1
      end
      -1
    end

    # The same binds: nil, Integers and Strings by value and kind (5 is not
    # "5"), anything else by class and to_s.
    #: (Array[untyped], Array[untyped]) -> bool
    def self.qc_same_binds(a, b)
      n = a.size
      return false unless n == b.size
      i = 0
      while i < n
        x = a[i]
        y = b[i]
        if x.nil? || y.nil?
          return false unless x.nil? && y.nil?
        elsif x.is_a?(Integer)
          return false unless y.is_a?(Integer) && x.to_i == y.to_i
        elsif x.is_a?(String)
          return false unless y.is_a?(String) && x.to_s == y.to_s
        else
          return false if y.is_a?(Integer) || y.is_a?(String)
          return false unless x.class.to_s == y.class.to_s && x.to_s == y.to_s
        end
        i += 1
      end
      true
    end

    # A statement reading the rows kept for `sql` with `binds`, or nil (one
    # reader, reused: the row loop reads it to the end before anything
    # else runs).
    #: (String, Array[untyped]) -> Rusp::SQLite::Statement?
    def self.qc_get(sql, binds)
      return nil if QC_SQL.empty?
      i = DB.qc_find(sql, binds)
      return nil if i < 0
      r = @@qc_reader
      if r.nil?
        r = SQLite::Statement.new(nil, 0, "")
        @@qc_reader = r
      end
      r.read_rows(QC_ROWS[i], QC_NAMES[i])
      r
    end

    # A new C row store for a query's rows (0 when memory ran out).
    #: () -> Integer
    def self.qc_rows
      SQLite.rusp_rr_new
    end

    # Keeps the rows of `sql` with `binds` (the store `h` is the cache's
    # from now on; it follows a miss, and were the same entry there twice
    # the newer answers and both are freed). The SQL and String binds are
    # copied: a caller that changes its own afterwards changes nothing here.
    #: (String, Array[untyped], Integer, Array[String]) -> void
    def self.qc_put(sql, binds, h, names)
      DB.qc_clear if QC_SQL.size >= QC_MAX
      kb = [] #: Array[untyped]
      binds.each { |b| kb << (b.is_a?(String) ? b.to_s.dup : b) }
      QC_SQL << (sql.frozen? ? sql : sql.dup)
      QC_BINDS << kb
      QC_ROWS << h
      QC_NAMES << names
      nil
    end

    #: (Integer) -> void
    def self.qc_drop(h)
      SQLite.rusp_rr_free(h) if h != 0
      nil
    end

    def self.qc_clear
      n = QC_ROWS.size
      return nil if n == 0
      i = 0
      while i < n
        SQLite.rusp_rr_free(QC_ROWS[i])
        i += 1
      end
      QC_SQL.clear
      QC_BINDS.clear
      QC_ROWS.clear
      QC_NAMES.clear
      nil
    end

    # A statement that may write, or change what the next reads see (not
    # SELECT / SHOW / WITH: SET search_path, SET time zone, ... do): the
    # cache goes.
    #: (String) -> void
    def self.qc_write(sql)
      return unless $rusp_qc_on
      t = sql
      c = t.getbyte(0).to_i
      if c == 32 || c == 10 || c == 9 || c == 40
        t = sql.lstrip
        c = t.getbyte(0).to_i
      end
      return if c == 87 || c == 119 # W w
      if c == 83 || c == 115 # S s: SELECT or SHOW, not SET or SAVEPOINT
        c2 = t.getbyte(2).to_i | 32
        return if c2 == 108 || c2 == 111 # l o
      end
      DB.qc_clear
    end

    # ---- parking a write that waits for SQLite's lock -----------------
    # SQLite has one writer at a time; a worker whose write meets another
    # worker's lock used to wait for it in the busy handler (sleeping, so
    # every other connection of that event loop waited too). When the
    # event loop can set a request aside ($rusp_park_wait_ms, set by it
    # for the request it dispatches), the request's first write -- outside
    # a transaction, before anything else was written -- waits for the
    # lock only as long as the loop allows (at first not at all); if
    # another connection still holds it, nothing has been written, and
    # Rusp::WriteBusy unwinds the request (App#dispatch answers
    # App::PARKED): the loop retries the whole request a moment later and
    # serves its other connections meanwhile. (The event loop's side --
    # setting a request aside and resuming it -- is the shared request
    # parking mechanism; until it sets $rusp_park_wait_ms nothing parks.) A
    # second write of the same request or a write inside a transaction
    # waits in the busy handler as before; the loop's last attempt, once
    # the busy timeout has passed, fails with the BusyError.
    @@req_active = false
    @@wrote = false

    # The wait the loop allows this write ($rusp_park_wait_ms: ms, or -2
    # for its last attempt -- no wait, the BusyError stands), or -1 when the
    # write cannot be parked (it waits up to the busy timeout).
    def self.park_wait
      w = $rusp_park_wait_ms
      return -1 if w == -1 || !@@req_active || @@wrote || @@depth != 0 || DB.kind != 0
      w
    end

    def self.parkable?
      DB.park_wait != -1
    end

    # A parkable write's turn on the writers' queue (DB.write_queue?):
    # it takes a ticket the first time (kept by the event loop across the
    # request's attempts in $rusp_park_ticket) and, until its turn comes,
    # unwinds with Rusp::WriteBusy instead of waiting -- the loop checks
    # the turn between its other work (Rusp.park_ticket_ready?) and runs
    # the request again then. True when the turn has come: the queue's
    # lock is this process's, handed on with rusp_sq_wlock(lock, 0). (The
    # loop's last attempt, park -2, waits for the turn.)
    #: (Integer) -> bool
    def self.park_turn(park)
      lock = DB.path + "-wlock"
      t = $rusp_park_ticket
      if t < 0
        t = SQLite.rusp_sq_wticket(lock)
        return false if t < 0 # (no queue file: SQLite's lock alone)
        $rusp_park_ticket = t
      end
      r = SQLite.rusp_sq_wturn(lock, t)
      if r < 0 # (its turn went to a blocking writer of this process: a new ticket)
        SQLite.rusp_sq_wdrop(lock, t)
        t = SQLite.rusp_sq_wticket(lock)
        $rusp_park_ticket = t
        return false if t < 0
        r = SQLite.rusp_sq_wturn(lock, t)
      end
      if r != 1
        raise WriteBusy.new("waiting for the writers' queue: park this request") if park >= 0
        SQLite.rusp_sq_wwait(lock, t)
      end
      $rusp_park_ticket = -1
      true
    end

    # A write of this request committed (nothing to park after it).
    def self.wrote!
      @@wrote = true
      nil
    end

    def self.end_read
      @@read_txn = false
      $rusp_read_open = false
      c = @@conn
      c.exec_cached("COMMIT") if c && @@pid == Native.rusp_getpid && !c.autocommit?
      nil
    end

    # Schema lookups (PRAGMA, sqlite_master): not counted in query_count.
    #: (String, ?Array[untyped]) -> Array[Hash[String, untyped]]
    def self.schema_query(sql, binds = [])
      DB.route(sql, binds) if $rusp_multi_db
      return DB.remote_execute(sql, binds) if DB.kind > 0
      synchronize { conn.execute(sql, binds) }
    end

    # Runs `sql` with `binds` and yields the bound, prepared statement for
    # the caller to step and read; the statement is reset afterwards.
    def self.query(sql, binds)
      DB.route(sql, binds) if $rusp_multi_db
      DB.qc_write(sql) if $rusp_qc_on
      @@queries += 1
      t0 = $rusp_sql_watched ? Native.rusp_now_us : 0
      synchronize do
        if DB.kind > 0
          # PostgreSQL / MySQL: the adapter runs the statement and buffers
          # its rows in the same Statement class the loop below reads
          # (a parked request's read may go to another of the worker's
          # connections, DB.remote_read; a blocking read takes them in
          # turn, DB.remote_turn)
          r = DB.remote
          if @@depth == 0 && sql.start_with?("SELECT")
            if Rusp.parking?
              r = DB.remote_read if DB::POOL_SIZE > 1
            elsif DB.turn_size > 1
              r = DB.remote_turn # (queries block: the worker's connections in turn)
            end
          end
          st = r.prepare(sql)
          st.busy = true
          begin
            begin
              r.run(st, binds)
            rescue ConnectionNotEstablished
              # the server went away: a read outside a transaction is
              # simply sent again on a new connection
              raise unless DB.retryable?(sql)
              if r.equal?(DB.remote)
                DB.disconnect_remote
              else
                DB.drop_pooled(r)
              end
              r = DB.remote
              st = r.prepare(sql)
              st.busy = true
              r.run(st, binds)
            end
            yield st
          ensure
            r.release(st)
          end
          r.trim_cache(STATEMENT_CACHE_LIMIT)
        else
          c = conn
          if @@in_request && !@@read_txn && @@depth == 0 && !@@batch_open
            c.exec_cached("BEGIN")
            @@read_txn = true
            $rusp_read_open = true
          end
          st = begin
                 c.prepare(sql)
               rescue SQLError => e
                 raise DB.statement_error(e, sql, binds, t0)
               end
          st.busy = true
          begin
            st.bind_all(binds) unless binds.empty?
            yield st
          rescue SQLError => e
            raise DB.statement_error(e, sql, binds, t0)
          ensure
            c.release(st)
          end
          c.trim_cache(STATEMENT_CACHE_LIMIT)
        end
      end
      if $rusp_sql_watched
        DB.sql_done(sql, t0)
        RequestLog.sql(sql, binds, t0) if $rusp_rl_sqlon
      end
      nil
    end

    # An INSERT/UPDATE/DELETE whose rows (none) are not read: on SQLite
    # stepped once off the cached statement, no row list; elsewhere as
    # execute.
    def self.write(sql, binds)
      DB.qc_clear if $rusp_qc_on
      if DB.kind > 0
        DB.execute(sql, binds)
        return nil
      end
      DB.end_read if @@read_txn
      inr = @@in_request
      @@in_request = false # (no read snapshot for the write itself)
      w = DB.park_wait
      if w != -1
        c = conn
        c.busy_wait_ms(w < 0 ? 0 : w)
        begin
          DB.query(sql, binds) { |st| st.step }
        rescue BusyError => e
          raise e if w < 0 # (the loop's last attempt: the busy timeout has passed)
          raise WriteBusy.new("the database is locked: park this request")
        ensure
          c.busy_wait_ms(-1)
          @@in_request = inr
        end
      else
        begin
          DB.query(sql, binds) { |st| st.step }
        ensure
          @@in_request = inr
        end
      end
      @@wrote = true
      nil
    end

    # A write whose rows are read (INSERT ... RETURNING): as `write`, the
    # statement yielded to the block, which steps it.
    def self.write_rows(sql, binds)
      DB.qc_clear if $rusp_qc_on
      if DB.kind > 0
        DB.query(sql, binds) { |st| yield st }
        return nil
      end
      DB.end_read if @@read_txn
      inr = @@in_request
      @@in_request = false # (no read snapshot for the write itself)
      w = DB.park_wait
      if w != -1
        c = conn
        c.busy_wait_ms(w < 0 ? 0 : w)
        begin
          DB.query(sql, binds) { |st| yield st }
        rescue BusyError => e
          raise e if w < 0 # (the loop's last attempt: the busy timeout has passed)
          raise WriteBusy.new("the database is locked: park this request")
        ensure
          c.busy_wait_ms(-1)
          @@in_request = inr
        end
      else
        begin
          DB.query(sql, binds) { |st| yield st }
        ensure
          @@in_request = inr
        end
      end
      @@wrote = true
      nil
    end

    # The first column of the first row, or nil.
    def self.value(sql, binds = [])
      DB.route(sql, binds) if $rusp_multi_db
      DB.qc_write(sql) if $rusp_qc_on
      @@queries += 1
      t0 = $rusp_sql_watched ? Native.rusp_now_us : 0
      DB.turn_note(sql) if DB.kind > 0
      v = begin
            DB.kind > 0 ? DB.remote_value(sql, binds) : synchronize { conn.get_first_value(sql, binds) }
          rescue SQLError => e
            raise DB.statement_error(e, sql, binds, t0)
          end
      if $rusp_sql_watched
        DB.sql_done(sql, t0)
        RequestLog.sql(sql, binds, t0) if $rusp_rl_sqlon
      end
      v
    end

    # A query has run (`query`, `value`, when $rusp_sql_watched); t0 is
    # Native.rusp_now_us when it started.
    #: (String, Integer) -> void
    def self.sql_done(sql, t0)
      sql_ran(sql, t0, 0)
    end

    # A statement has run: rusp/events (sql.query events) and telemetry
    # (statement timings) each redefine their hook, no-ops here. Plain
    # redefinitions, not alias chains: an alias reads the order the files
    # load in, which a program with a run-time require leaves open.
    #: (String, Integer, Integer) -> void
    def self.sql_ran(sql, t0, rows)
      events_sql(sql, t0)
      telemetry_sql(sql, t0, rows)
      nil
    end

    def self.events_sql(sql, t0)
      nil
    end

    def self.telemetry_sql(sql, t0, rows)
      nil
    end

    # Statements run by this process so far, schema lookups aside (tests
    # use it to catch N+1s).
    def self.query_count
      @@queries
    end

    # Top-level transactions this process has begun (BEGIN ... COMMIT or
    # ROLLBACK; a lone write is its statement's own and not counted).
    def self.transaction_count
      @@txns
    end

    # The rows as Arrays of their values by position (columns that share a
    # name stay apart): pluck's and grouped calculations' rows.
    #: (String, Array[untyped]) -> Array[Array[untyped]]
    def self.value_rows(sql, binds)
      out = [[nil]]
      out.clear
      DB.query(sql, binds) do |st|
        n = st.column_count
        while st.step
          row = [nil]
          row.clear
          i = 0
          while i < n
            row << st.value(i)
            i += 1
          end
          out << row
        end
      end
      out
    end

    # The database's version (SQLite), read now: it changes
    # when any connection -- another worker, another program -- commits, and
    # when this one changes a row. Read after a query, it tells whether what
    # that query saw is still current: response and fragment caches key on it
    # (Rusp::PageCache). 0 for PostgreSQL and MySQL (no such counter).
    def self.version
      return 0 if DB.kind > 0
      synchronize { conn.version }
    end

    # Rows changed by the last INSERT/UPDATE/DELETE.
    def self.changes
      return remote.changes if DB.kind > 0
      synchronize { conn.changes }
    end

    def self.last_insert_row_id
      return remote.last_insert_row_id if DB.kind > 0
      synchronize { conn.last_insert_row_id }
    end

    def self.columns(table)
      table_xinfo(table.to_s).select { |r| r["hidden"].to_i != 1 }.map { |r| r["name"].to_s }
    end

    def self.table_exists?(table)
      DB.route_table(table.to_s) if $rusp_multi_db
      return table_names.include?(table.to_s) if DB.kind > 0
      !schema_query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", [table.to_s]).empty?
    end

    def self.transaction_depth
      @@depth
    end

    def self.reset_depth
      @@depth = 0
    end

    def self.in_transaction?
      @@depth > 0
    end

    # Runs the block in a transaction: committed when it returns, rolled
    # back when it raises (the exception propagates, except
    # ActiveRecord::Rollback, which only rolls back). Nested calls use
    # savepoints, so an inner failure undoes only the inner block. (This
    # is the framework's own form; Record.transaction / Rusp.transaction
    # differ: a nested call joins the outer transaction
    # unless requires_new: true.)
    def self.transaction(&block)
      DB.qc_clear if $rusp_qc_on
      synchronize do
        slot = DB.slot_index # (several databases: statements in the block may route elsewhere)
        c = DB.kind > 0 ? nil : conn
        # (a transaction on a server database first waits, parked, for the
        # other requests' queries in flight on the connection: RemoteBase#park_drain)
        DB.remote.park_drain if DB.kind > 0 && @@depth == 0
        DB.end_read if @@read_txn && @@depth == 0
        # (one database: with several, statements of a batch could route to
        # another connection than the one its COMMIT goes to)
        DB.batch_count_txn if @@depth == 0
        return DB.batch_transaction(c, block) if @@depth == 0 && !c.nil? && $rusp_in_pass && (@@batch_heavy || @@batch_open) && !$rusp_multi_db && DB.batchable?
        if @@depth == 0 && !c.nil?
          # A write the event loop can park (DB.parkable?) waits for its
          # turn on the writers' queue and for SQLite's lock parked, the
          # loop serving its other connections meanwhile (DB.park_turn).
          w = DB.park_wait
          if w != -1
            return DB.transaction_body(c, 0, block, true, slot, w) unless DB.write_queue?
            # its turn on the writers' queue first, parked until it comes
            locked = DB.park_turn(w)
            lock = DB.path + "-wlock"
            committed = false
            result = nil
            begin
              result = DB.transaction_body(c, 0, block, false, slot, w)
              committed = true
            ensure
              SQLite.rusp_sq_wlock(lock, 0) if locked
            end
            run_commit_callbacks if committed
            return result
          end
        end
        if @@depth == 0 && !c.nil? && DB.write_queue?
          # RUSP_WRITE_QUEUE=1: writers of every worker queue in arrival
          # order on a ticket lock beside the database (rusp_sq_wlock)
          # instead of competing for SQLite's lock in its busy handler.
          # (After-commit callbacks run once the lock is free again.)
          lock = DB.path + "-wlock"
          locked = SQLite.rusp_sq_wlock(lock, 1) == 0
          committed = false
          result = nil
          begin
            result = DB.transaction_body(c, 0, block, false, slot, -1)
            committed = true
          ensure
            SQLite.rusp_sq_wlock(lock, 0) if locked
          end
          run_commit_callbacks if committed
          return result
        end
        DB.transaction_body(c, @@depth, block, true, slot, -1)
      end
    end

    # A database file on disk (not :memory: or a URI), opened for writing:
    # group commit can apply to it (RUSP_WRITE_BATCH=1, in the loop).
    def self.batchable?
      p = DB.path
      !(p.empty? || p.start_with?(":") || p.start_with?("file:") || readonly?)
    end

    # Do its writers queue in arrival order on DB.path + "-wlock"? Only with
    # RUSP_WRITE_QUEUE=1. By default they compete for SQLite's own lock in
    # its busy handler: a FIFO hand-off waits for the next writer in line to
    # be scheduled, and with the machine busy the lock sat idle between
    # writers -- the CRUD mix ran 4.0k req/s with the queue against 21.2k
    # without it, a chat app posting messages 0.5k against 1.5k at 256
    # clients (load 120-200).
    def self.write_queue?
      batchable? && ENV["RUSP_WRITE_QUEUE"] == "1"
    end

    # ---- group commit (opt-in: RUSP_WRITE_BATCH=1) ----------------------
    # Off by default: on a busy machine a batch, which holds SQLite's write
    # lock to the end of the pass, left the lock idle between batches while
    # the other workers slept in the busy handler -- a write-heavy posting
    # benchmark at load 160-200 ran 685-831 req/s with it against
    # 1,074-1,235 without (docs/performance-data.md).
    # The transactions an event loop runs in one pass over its ready
    # connections share one SQLite transaction: the first takes the writers'
    # lock and BEGINs, each runs in a savepoint of it (a failure undoes only
    # its own), and the loop COMMITs at the end of the pass, before it sends
    # any response written meanwhile (EventLoop#batch_release). One commit
    # writes a page the pass's transactions share (the table's last leaf,
    # a shared parent row, the full-text segment) once instead of once each, and the
    # lock changes hands once per pass. After-commit callbacks wait for the
    # real commit; if it fails, the pass's held connections are closed
    # unanswered. At most RUSP_WRITE_BATCH_MAX (64) transactions per commit.
    @@batch_open = false
    @@batch_locked = false
    @@batch_count = 0
    @@batch_failed = false
    @@batch_max = 0
    # Group commit is for write-heavy load: a batch holds SQLite's write
    # lock to the end of the pass, and the other workers' writers wait for
    # it while the pass also answers its reads. Over each window of
    # BATCH_WINDOW requests this worker counts its transactions; a pass
    # batches only when, in the last window, at least half the requests
    # ran one (a chat app posting: every request; the CRUD mix's 15% writes:
    # never, so its writers hold the lock only for their own transaction).
    BATCH_WINDOW = 32
    @@batch_reqs = 0
    @@batch_txns = 0
    @@batch_req_txn = false # this request's transaction is counted
    @@batch_heavy = false
    @@batch_must_commit = false # a record with after_commit callbacks joined the batch

    def self.batch_open?
      @@batch_open
    end

    # A lone write (Record#rusp_lone_write?: one statement, its own
    # transaction) asks this first. Under write-heavy load it joins the
    # pass's group commit instead (true: the caller runs it in
    # Rusp.transaction, which counts and batches it); otherwise it counts
    # toward the load estimate as the transaction it is. (Lone writes were
    # never counted, so a model whose saves are all lone -- no callbacks,
    # no autosave -- never reached group commit however many of them a
    # pass made: one WAL commit each.)
    #: () -> bool
    def self.lone_write_batched?
      return true if $rusp_in_pass && (@@batch_heavy || @@batch_open) && !$rusp_multi_db && DB.kind == 0 && DB.batchable?
      DB.batch_count_txn if @@depth == 0
      false
    end

    # The request runs a transaction: counted once per request, as the
    # estimate asks (at least half the requests of a window ran one), not
    # once per transaction (a request that saves five records is one).
    def self.batch_count_txn
      return if @@batch_req_txn
      @@batch_txns += 1
      @@batch_req_txn = @@req_active
    end

    def self.batch_transaction(c, block)
      unless @@batch_open
        if @@batch_max == 0
          m = ENV["RUSP_WRITE_BATCH_MAX"].to_s.to_i
          @@batch_max = m > 0 ? m : 64
        end
        lock = DB.path + "-wlock"
        park = DB.park_wait
        if park != -1
          # The request opening the batch can be parked (DB.parkable?): it
          # waits for its turn on the writers' queue parked (DB.park_turn),
          # then for SQLite's lock in the busy handler only as long as the
          # loop allows; while either is taken nothing has been written,
          # and the request unwinds and runs again (as the parkable path
          # of DB.transaction).
          @@batch_locked = DB.write_queue? && DB.park_turn(park)
          c.busy_wait_ms(park < 0 ? 0 : park)
          begin
            t0 = $rusp_rl_sqlon ? Native.rusp_now_us : 0
            c.exec_cached("BEGIN IMMEDIATE")
            DB.tx_seen("BEGIN IMMEDIATE", t0) if $rusp_rl_sqlon
          rescue BusyError => e
            SQLite.rusp_sq_wlock(lock, 0) if @@batch_locked
            @@batch_locked = false
            raise e if park < 0 # (the loop's last attempt)
            raise WriteBusy.new("the database is locked: park this request")
          ensure
            c.busy_wait_ms(-1)
          end
        else
          @@batch_locked = DB.write_queue? && SQLite.rusp_sq_wlock(lock, 1) == 0
        end
        begin
          DB.exec_on(c, "BEGIN IMMEDIATE") if park == -1
        rescue StandardError => e
          SQLite.rusp_sq_wlock(lock, 0) if @@batch_locked
          @@batch_locked = false
          raise e
        end
        @@batch_open = true
        @@batch_count = 0
      end
      mark = @@commit_records.size
      DB.exec_on(c, "SAVEPOINT rusp_batch")
      @@depth = 1
      result = nil
      begin
        result = block.call
      rescue Rollback
        @@depth = 0
        DB.batch_undo(c, mark)
        return nil
      rescue StandardError => e
        @@depth = 0
        DB.batch_undo(c, mark)
        raise e
      end
      @@depth = 0
      DB.exec_on(c, "RELEASE SAVEPOINT rusp_batch")
      @@batch_count += 1
      # a record of this transaction has after_commit callbacks: commit now,
      # so they have run when the transaction block returns (as without
      # group commit); the batch so far commits with it
      DB.batch_commit if @@batch_count >= @@batch_max || @@batch_must_commit
      result
    end

    # One transaction of the batch failed: back to its savepoint (or, if
    # SQLite already rolled the whole batch back, the batch is lost).
    def self.batch_undo(c, mark)
      begin
        DB.exec_on(c, "ROLLBACK TO SAVEPOINT rusp_batch")
        DB.exec_on(c, "RELEASE SAVEPOINT rusp_batch")
      rescue StandardError => e
        Rusp.log_error(e, "group commit: the batch was rolled back")
        begin
          DB.tx_rollback(c)
        rescue StandardError
          nil
        end
        DB.batch_end(false)
        return nil
      end
      while @@commit_records.size > mark
        rec = @@commit_records.pop
        kind = @@commit_kinds.pop
        rec.rusp_rolled_back(kind)
      end
      nil
    end

    # COMMITs the open batch (from the event loop at the end of its pass, or
    # when it is full); false if that failed.
    def self.batch_commit
      return true unless @@batch_open
      c = @@conn
      ok = true
      begin
        DB.exec_on(c, "COMMIT")
      rescue StandardError => e
        Rusp.log_error(e, "group commit failed: the connections it answered are closed")
        ok = false
        begin
          DB.tx_rollback(c)
        rescue StandardError
          nil
        end
      end
      DB.batch_end(ok)
      ok
    end

    def self.batch_end(ok)
      @@batch_open = false
      @@batch_must_commit = false
      @@batch_count = 0
      SQLite.rusp_sq_wlock(DB.path + "-wlock", 0) if @@batch_locked
      @@batch_locked = false
      if ok
        run_commit_callbacks
      else
        @@batch_failed = true
        run_rollback_callbacks
      end
    end

    # Did a batch of this pass fail? (Read once by the event loop.)
    def self.batch_take_failed
      f = @@batch_failed
      @@batch_failed = false
      f
    end

    # slot: the database the transaction began on (several databases);
    # park: the wait a parkable write allows (DB.park_wait), -1 for none.
    def self.transaction_body(c, depth, block, callbacks, slot, park)
        @@txns += 1 if depth == 0
        if depth == 0 && park != -1
          c.busy_wait_ms(park < 0 ? 0 : park)
          begin
            t0 = $rusp_rl_sqlon ? Native.rusp_now_us : 0
            c.exec_cached("BEGIN IMMEDIATE")
            DB.tx_seen("BEGIN IMMEDIATE", t0) if $rusp_rl_sqlon
          rescue BusyError => e
            raise e if park < 0 # (the loop's last attempt)
            raise WriteBusy.new("the database is locked: park this request")
          ensure
            c.busy_wait_ms(-1)
          end
        elsif depth == 0
          DB.exec_on(c, "BEGIN IMMEDIATE")
        else
          DB.exec_on(c, "SAVEPOINT active_record_" + depth.to_s)
        end
        @@depth = depth + 1
        result = nil
        begin
          result = block.call
        rescue Rollback
          DB.swap_to(slot) if $rusp_multi_db
          @@depth = depth
          rollback_level(c, depth)
          return nil
        rescue StandardError
          DB.swap_to(slot) if $rusp_multi_db
          @@depth = depth
          rollback_level(c, depth)
          raise
        end
        DB.swap_to(slot) if $rusp_multi_db
        @@depth = depth
        if depth == 0
          DB.exec_on(c, "COMMIT")
          @@wrote = true
          run_commit_callbacks if callbacks
        else
          DB.exec_on(c, "RELEASE SAVEPOINT active_record_" + depth.to_s)
        end
        result
    end

    def self.rollback_level(c, depth)
      if depth == 0
        if c
          DB.tx_rollback(c)
        else
          DB.remote_rollback
        end
        run_rollback_callbacks
      else
        DB.exec_on(c, "ROLLBACK TO SAVEPOINT active_record_" + depth.to_s)
        DB.exec_on(c, "RELEASE SAVEPOINT active_record_" + depth.to_s)
      end
    end

    # after_commit callbacks wait for the outermost transaction.
    def self.after_commit(rec, kind)
      if @@depth > 0 || @@batch_open
        @@commit_records << rec
        @@commit_kinds << kind
        if @@batch_open && rec.rusp_commit_callbacks?
          # group commit must not delay a callback the code after the write
          # can observe: a lone write (depth 0) commits the batch now, a
          # transaction when its block returns (DB.batch_transaction)
          @@batch_must_commit = true
          DB.batch_commit if @@depth == 0
        end
      else
        rec.run_commit_callbacks(kind)
      end
    end

    def self.run_commit_callbacks
      return if @@commit_records.empty?
      recs = @@commit_records.dup
      kinds = @@commit_kinds.dup
      @@commit_records.clear
      @@commit_kinds.clear
      i = 0
      while i < recs.size
        recs[i].run_commit_callbacks(kinds[i])
        i += 1
      end
    end

    # The outermost transaction rolled back: the records it saved get
    # their after_rollback callbacks (and created ones are new again).
    def self.run_rollback_callbacks
      return if @@commit_records.empty?
      recs = @@commit_records.dup
      kinds = @@commit_kinds.dup
      @@commit_records.clear
      @@commit_kinds.clear
      i = 0
      while i < recs.size
        recs[i].rusp_rolled_back(kinds[i])
        i += 1
      end
    end

    def self.quote_name(n)
      # (a String as it is; anything else through interpolation, a String
      # whatever n is: n.to_s on a value of no known class has every
      # class's to_s as a candidate, and an untyped answer)
      s = n.is_a?(String) ? n : "#{n}"
      "\"" + s.gsub("\"", "\"\"") + "\""
    end

    # Routing between databases: rusp/record/multi_db replaces these.
    #: (String, Array[untyped]) -> void
    def self.route(sql, binds)
      nil
    end

    #: (String) -> void
    def self.route_table(table)
      nil
    end

    # Before a transaction: the database it belongs to (a model's, the one
    # connected_to names, else the primary).
    def self.route_tx
      nil
    end

    def self.route_model(klass)
      nil
    end

    #: () -> Integer
    def self.slot_index
      0
    end

    #: (Integer) -> void
    def self.swap_to(i)
      nil
    end

    def self.quote(v)
      if v.nil? then "NULL"
      elsif v == true then DB.kind == 1 ? "TRUE" : "1"
      elsif v == false then DB.kind == 1 ? "FALSE" : "0"
      elsif v.is_a?(Integer) || v.is_a?(Float) then v.to_s
      else "'" + v.to_s.gsub("'", "''") + "'"
      end
    end
  end

  # The model-level transaction: a nested call joins the enclosing
  # transaction (raising ActiveRecord::Rollback in it is swallowed there and
  # rolls nothing back), unless requires_new: true makes it a savepoint.
  def self.transaction(requires_new: false, joinable: true, isolation: nil, &block)
    DB.route_tx if $rusp_multi_db
    if DB.in_transaction? && !requires_new
      begin
        return block.call
      rescue Rollback
        return nil
      end
    end
    DB.transaction(&block)
  end

  # What a model's table looks like, read once per process from PRAGMA
  # table_info, and how its records lay their values out.
  #
  # A record keeps its column values in one Array of slots (no Hash per
  # row). For a model compiled by `rusp build` the slots are the columns
  # in the order the migrations create them (`rusp_columns`, generated),
  # so its generated readers index the Array directly; columns the
  # database has beyond those get slots after them. Framework models take
  # the database's order.
  class TableInfo
    attr_reader :names, :columns, :types, :defaults, :bools, :lock, :created_at, :updated_at, :serial, :id_slot,
                :find_sql, :by_ids_sql

    # @rbs @bool_at: Array[bool]
    # @rbs @present: Array[bool]

    @@serials = 0

    attr_reader :compiled_count, :fast_fill, :generated, :type_slot
    # The model's default_scope (the name of the method rusp build made
    # from it, "" for none), set by Record.table_info.
    attr_accessor :default_scope_fn

    # The table's `type` column is not single-table inheritance.
    def no_sti
      @type_slot = -1
    end

    # Whether rows of `klass` (this table's only class: no STI) need
    # rusp_after_load, worked out on the first load.
    def load_hooks(klass)
      h = @load_hooks
      if h < 0
        h = Record.load_hooks?(klass) ? 1 : 0
        @load_hooks = h
      end
      h == 1
    end

    #: (String, Array[String], Array[Integer]) -> void
    def initialize(table, compiled, compiled_bools)
      @names = [""]   # slot names
      @names.clear
      @columns = [""] # the table's columns, in the database's order
      @columns.clear
      @types = [""]   # per slot: "INTEGER", "TEXT", ... ("" when not in the table)
      @types.clear
      @defaults = []  # per slot
      @bool_at = [false]
      @bool_at.clear
      @present = [false]
      @present.clear
      @time_at = [false] # per slot: a datetime/timestamp column
      @time_at.clear
      @usec_at = [false] # ... whose precision keeps microseconds
      @usec_at.clear
      @bools = [""]
      @bools.clear
      @index = TableInfo.index_table
      @generated = [""]
      @generated.clear
      @default_scope_fn = ""
      @load_hooks = -1
      @qnames = [""]
      @qnames.clear
      @qcols = { "" => "" }
      @qcols.clear
      @ins_names = nil
      @ins_sql = ""
      @insr_names = nil
      @insr_sql = ""
      @db_computed = false
      @expr_defaults = [""] # columns whose default is an expression (CURRENT_TIMESTAMP, ...)
      @expr_defaults.clear
      @upd_names = nil
      @upd_sql = ""
      @del_sql = ""
      compiled.each { |n| add_slot(n) }
      # table_xinfo: also the generated columns (hidden 2 virtual, 3 stored),
      # which are read but never written
      DB.table_xinfo(table).each do |r|
        hid = r["hidden"].to_i
        next if hid == 1
        # (interpolated: a String, where .to_s of the row's untyped value
        # answered untyped and widened @columns, @names and every caller)
        n = "#{r["name"]}"
        @generated << n if hid >= 2
        t = "#{r["type"]}".upcase
        s = @index[n] || add_slot(n)
        @columns << n
        @types[s] = t
        @present[s] = true
        if t.start_with?("DATETIME") || t.start_with?("TIMESTAMP")
          @time_at[s] = true
          st = r["sql_type"]
          @usec_at[s] = TableInfo.usec_type?(st.nil? ? r["type"].to_s : st.to_s)
        end
        if t == "BOOLEAN"
          @bools << n
          @bool_at[s] = true
        end
        d = TableInfo.parse_default(r["dflt_value"])
        if d.nil? && !r["dflt_value"].nil? # (CURRENT_TIMESTAMP, an expression)
          @db_computed = true
          @expr_defaults << n
        end
        d = Record.truthy?(d) if t == "BOOLEAN" && !d.nil?
        @defaults[s] = d
      end
      @db_computed = true unless @generated.empty?
      @lock = @index.key?("lock_version") && present?("lock_version")
      @created_at = present?("created_at")
      @updated_at = present?("updated_at")
      @id_slot = @index["id"] || -1
      @type_slot = present?("type") ? (@index["type"] || -1) : -1
      @@serials += 1
      @serial = @@serials
      q = DB.quote_name(table)
      @find_sql = ("SELECT " + q + ".* FROM " + q + " WHERE " + q + ".\"id\" = ? LIMIT 1").freeze # (frozen: the query cache keeps it without a copy)
      @by_ids_sql = case DB.kind
                    when 1 then "SELECT " + q + ".* FROM " + q + " WHERE " + q + ".\"id\" IN (SELECT (jsonb_array_elements_text(?::jsonb))::bigint)"
                    when 2 then "SELECT " + q + ".* FROM JSON_TABLE(?, '$[*]' COLUMNS (value BIGINT PATH '$')) AS rusp_ids JOIN " + q + " ON " + q + ".\"id\" = rusp_ids.value"
                    else "SELECT " + q + ".* FROM json_each(?) AS rusp_ids CROSS JOIN " + q + " ON " + q + ".\"id\" = rusp_ids.value"
                    end
      n = @names.size
      @full_mask = n >= 62 ? -1 : (1 << n) - 1
      @compiled_count = compiled.size
      # The generated fill (rusp_fill_cols) reads columns by position and
      # casts the booleans the migrations declare: usable when the table is
      # exactly what the migrations made.
      ok = !compiled.empty? && @columns == compiled
      if ok
        i = 0
        while i < n
          ok = false if @bool_at[i] != compiled_bools.include?(i)
          i += 1
        end
      end
      @fast_fill = ok
    end

    #: () -> Hash[String, Integer]
    def self.index_table
      t = { "" => 0 }
      t.delete("")
      t
    end

    # The columns, quoted for SQL (made on first use).
    #: () -> Array[String]
    def quoted_columns
      q = @qnames
      if q.size != @columns.size
        q.clear
        @columns.each { |c| q << DB.quote_name(c) }
      end
      q
    end

    #: (String) -> String
    def delete_sql(qtable)
      d = @del_sql
      return d unless d.empty?
      d = "DELETE FROM " + qtable + " WHERE " + qtable + ".\"id\" = ?"
      @del_sql = d
      d
    end

    # The INSERT for these columns (the last one made is kept: a model's
    # saves usually write the same columns).
    #: (String, Array[String]) -> String
    def insert_sql(qtable, names)
      l = @ins_names
      return @ins_sql if !l.nil? && l == names
      sql = "INSERT INTO " + qtable + " (" + names.map { |c| DB.quote_name(c) }.join(", ") + ") VALUES (" + names.map { "?" }.join(", ") + ")"
      @ins_names = names
      @ins_sql = sql
      sql
    end

    # The same INSERT, the row it made returned (RETURNING *; no columns:
    # DEFAULT VALUES).
    #: (String, Array[String]) -> String
    def insert_returning_sql(qtable, names)
      l = @insr_names
      return @insr_sql if !l.nil? && l == names
      # RETURNING the id and what the database fills in: the generated
      # columns and those whose default is an expression the INSERT left out
      ret = [DB.quote_name("id")]
      @generated.each { |c| ret << DB.quote_name(c) }
      @expr_defaults.each { |c| ret << DB.quote_name(c) unless names.include?(c) }
      r = " RETURNING " + ret.join(", ")
      sql = names.empty? ? "INSERT INTO " + qtable + " DEFAULT VALUES" + r : insert_sql(qtable, names) + r
      @insr_names = names
      @insr_sql = sql
      sql
    end

    # Does the database fill in values the record cannot know (a generated
    # column, a default that is an expression)?
    def db_computed?
      @db_computed
    end

    # Is the column's default an expression the database works out?
    #: (String) -> bool
    def expr_default?(c)
      @expr_defaults.include?(c)
    end

    # "UPDATE ... SET a = ?, b = ?" for these columns (the last one kept).
    #: (String, Array[String]) -> String
    def update_sql(qtable, names)
      l = @upd_names
      return @upd_sql if !l.nil? && l == names
      sql = "UPDATE " + qtable + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ")
      @upd_names = names
      @upd_sql = sql
      sql
    end

    # `"table"."col"` for a column name of this table's relations
    # (Relation#qcol), made once per name (bounded).
    #: (String, String) -> String
    def qualified(qtable, c)
      q = @qcols[c]
      return q unless q.nil?
      q = qtable + "." + DB.quote_name(c)
      @qcols[c] = q if @qcols.size < 256
      q
    end

    #: (String) -> Integer
    def add_slot(n)
      s = @names.size
      @names << n
      @types << ""
      @defaults << nil
      @bool_at << false
      @present << false
      @time_at << false
      @usec_at << false
      @index[n] = s
      s
    end

    def slot_count
      @names.size
    end

    # The slot of a column, or -1.
    #: (String) -> Integer
    def slot(n)
      @index[n] || -1
    end

    #: (String) -> bool
    def present?(n)
      s = @index[n]
      s.nil? ? false : @present[s]
    end

    #: (Integer) -> bool
    def bool_at?(s)
      @bool_at[s]
    end

    # A datetime/timestamp column (shown without its fraction; ISO 8601 in JSON).
    #: (Integer) -> bool
    def time_at?(s)
      s >= 0 && @time_at[s]
    end

    # Does the column `n` keep microseconds? A precision above 0, as
    # declared (datetime(6), timestamp(6)); PostgreSQL's timestamp keeps
    # them by default; a datetime with no precision (an older schema, a
    # precision 0 column) stores whole seconds.
    #: (String) -> bool
    def usec?(n)
      s = @index[n]
      s.nil? ? false : @usec_at[s]
    end

    # Do the table's automatic timestamps keep microseconds (updated_at's
    # precision, else created_at's)?
    def usec_stamps?
      @updated_at ? usec?("updated_at") : usec?("created_at")
    end

    #: (String) -> bool
    def self.usec_type?(decl)
      d = decl.downcase
      i = d.index("(")
      return d.start_with?("timestamp") && DB.kind == 1 if i.nil?
      d[i + 1, 2].to_s.to_i > 0
    end

    #: (Integer) -> String
    def type_at(s)
      @types[s]
    end

    # The bit of every slot (a record loaded with SELECT *).
    def full_mask
      @full_mask
    end

    # The bit of slot s in a record's loaded-slots mask (-1 when the table
    # has too many columns to track: everything counts as loaded).
    #: (Integer) -> Integer
    def bit(s)
      s >= 62 ? -1 : 1 << s
    end

    # Per result column of `st`: its slot, or -1 for a value that is not
    # one of the table's columns (an alias, a joined table's column). Worked
    # out once per statement and model.
    #: (Rusp::SQLite::Statement) -> Array[Integer]
    def load_map(st)
      m = st.load_map
      return m if m && st.load_key == @serial
      m = [0]
      m.clear
      names = st.columns
      seen = 0
      st.load_full = @fast_fill && names == @columns
      names.each do |n|
        s = @index[n] || -1
        # A column name that appears twice (SELECT *, joined.*) loads the first.
        if s >= 0 && s < 62
          b = 1 << s
          s = -1 if (seen & b) != 0
          seen |= b
        end
        m << s
      end
      st.load_map = m
      st.load_key = @serial
      m
    end

    def self.parse_default(v)
      return nil if v.nil?
      s = v.to_s
      if s.match?(/\A-?\d+\z/) then s.to_i
      elsif s.match?(/\A-?\d+\.\d+\z/) then s.to_f
      elsif s.start_with?("'") && s.end_with?("'") && s.length >= 2 then s[1, s.length - 2].to_s.gsub("''", "'")
      elsif s.start_with?("\"") && s.end_with?("\"") && s.length >= 2 then s[1, s.length - 2].to_s
      else nil
      end
    end
  end

  # Enum declarations: enum :status, [:draft, :published] (integers) or
  # enum :status, { draft: "draft", live: "live" } (strings).
  class EnumDef
    attr_reader :owner, :attr, :names, :values, :strings
    attr_accessor :validate

    def initialize(owner, attr)
      @owner = owner
      @attr = attr
      @names = [""]
      @names.clear
      @values = [0]
      @values.clear
      @svalues = [""]
      @svalues.clear
      @strings = false
      @validate = false
    end

    def add(name, value)
      @names << name
      @values << value
    end

    def add_string(name, value)
      @strings = true
      @names << name
      @svalues << value
    end

    # A label, symbol, numeric string or integer -> the stored value.
    def value_for(v)
      return nil if v.nil?
      s = v.to_s
      i = @names.index(s)
      if @strings
        return @svalues[i] if i
        return s if @svalues.include?(s)
      else
        return @values[i] if i
        return v if v.is_a?(Integer) && @values.include?(v)
        return s.to_i if s.match?(/\A-?\d+\z/) && @values.include?(s.to_i)
      end
      return nil if s.empty?
      return s if @validate
      raise ArgumentError, "'#{s}' is not a valid #{@attr}"
    end

    # Is v one of the enum's labels or values?
    def valid_value?(v)
      return true if v.nil?
      s = v.to_s
      return true if @names.include?(s)
      @strings ? @svalues.include?(s) : (s.match?(/\A-?\d+\z/) && @values.include?(s.to_i))
    end

    def label_for(v)
      return nil if v.nil?
      if @strings
        i = @svalues.index(v.to_s)
        return i ? @names[i] : v.to_s
      end
      if !v.is_a?(Integer) && !v.to_s.match?(/\A-?\d+\z/)
        return @validate ? v.to_s : nil
      end
      i = @values.index(v.is_a?(Integer) ? v : v.to_s.to_i)
      i ? @names[i] : nil
    end

    def to_h
      h = {}
      @names.each_with_index { |n, i| h[n] = @strings ? @svalues[i] : @values[i] }
      h
    end
  end

  # "No argument given" for optional positional parameters (a String, not
  # a Symbol: a framework method of the same name may declare a String).
  NO_ARG = "\0rusp:no-argument"
  # table name -> its quoted form (Record.quoted_table)
  QUOTED_TABLES = { "" => "" }
  QUOTED_TABLES.clear
  # (The tables below start with one typed entry, then empty: Spinel
  # types a constant from its value, and an empty literal would leave its
  # keys and values untyped, and every read of them boxed.)
  TABLE_NAMES = { "" => "" }
  TABLE_NAMES.clear
  TABLE_INFO = { "" => TableInfo.allocate }
  TABLE_INFO.clear
  ENUMS = [EnumDef.allocate]
  ENUMS.clear
  SCOPE_NAMES = [""]
  SCOPE_NAMES.clear
  PER_PAGE = { "" => 0 }
  PER_PAGE.clear
  CHAINS = { "" => [""] }
  CHAINS.clear
  MODEL_CLASSES = {}
  NO_COLUMNS = [""]
  NO_COLUMNS.clear
  NO_INDEXES = [0]
  NO_INDEXES.clear
  # The slot Array of a record whose columns all live in generated ivars.
  NO_SLOTS = [nil]
  NO_SLOTS.clear

  class Record
    # ---- class-level DSL ----------------------------------------------------

    def self.table_name
      n = TABLE_NAMES[name.to_s]
      return n if n
      b = base_class
      if b.name.to_s != name.to_s
        n = b.table_name
      else
        n = Inflect.pluralize(Record.underscore(name.to_s.split("::").last.to_s))
      end
      TABLE_NAMES[name.to_s] = n
      n
    end

    def self.table_name=(n)
      TABLE_NAMES[name.to_s] = n.to_s
    end

    def self.quoted_table
      t = table_name
      q = QUOTED_TABLES[t]
      return q unless q.nil?
      q = DB.quote_name(t)
      QUOTED_TABLES[t] = q
      q
    end

    # The class at the top of a single-table-inheritance hierarchy (rusp
    # build generates it for subclasses of a model); the model itself otherwise.
    def self.base_class
      self
    end

    def self.primary_key
      "id"
    end

    def self.inheritance_column
      NO_STI.include?(name.to_s) ? "" : "type"
    end

    # self.inheritance_column = nil (or :_type_disabled): a `type` column
    # that is not single-table inheritance.
    def self.inheritance_column=(v)
      NO_STI << name.to_s if v.nil? || v.to_s.start_with?("_") || v.to_s.empty?
      nil
    end

    # What the type column holds for this class.
    def self.sti_name
      name.to_s
    end

    def self.descends_from_active_record?
      base_class.name.to_s == name.to_s
    end

    # `primary_abstract_class` / `self.abstract_class = true` (the
    # build reads them; nothing to do at run time).
    def self.primary_abstract_class
      ABSTRACT_CLASSES << name.to_s
      nil
    end

    def self.abstract_class=(v)
      ABSTRACT_CLASSES << name.to_s if v
    end

    def self.abstract_class?
      ABSTRACT_CLASSES.include?(name.to_s) || name.to_s == "ApplicationRecord" || name.to_s == "Rusp::Record"
    end

    # The model's TableInfo (kept once the table exists). Subclasses of a
    # single-table-inheritance hierarchy share their base class's.
    def self.table_info
      Record.rusp_info_for(self)
    end

    # table_info for a model class given as a value. The class methods
    # that every model inherits pass `self` to a method of Record like this
    # one instead of calling the model's own generated methods
    # (rusp_columns, table_name, new, rusp_blank) on an implicit self:
    # Spinel compiles an inherited class method once per model when its
    # body does that, and once for all models when it does not.
    #: (singleton(Rusp::Record)) -> Rusp::TableInfo
    def self.rusp_info_for(klass)
      k = klass.name.to_s
      i = TABLE_INFO[k]
      return i if i
      i = TableInfo.new(klass.table_name, klass.rusp_columns, klass.rusp_bool_slots)
      i.default_scope_fn = Record.default_scope_name(klass)
      i.no_sti if NO_STI.include?(k)
      TABLE_INFO[k] = i unless i.columns.empty?
      i
    end

    # The columns `rusp build` read from the migrations, in order (it
    # generates this method per model); a model it did not compile lays its
    # slots out in the database's order.
    def self.rusp_columns
      NO_COLUMNS
    end

    # The slots (indexes into rusp_columns) of its boolean columns
    # (generated too: the generated fill casts them).
    def self.rusp_bool_slots
      NO_INDEXES
    end

    def self.boolean_columns
      table_info.bools
    end

    def self.column_names
      table_info.columns
    end

    def self.attribute_names
      out = table_info.columns.dup
      attr_specs_of(self).each { |s| out << s.name if s.virtual && !out.include?(s.name) }
      out
    end

    def self.has_attribute?(n)
      attribute_names.include?(resolve_alias(self, n.to_s))
    end

    # { "title" => #<Column name="title" type=:string null=false default=nil>, ... }
    def self.columns_hash
      Record.rusp_columns_hash_of(self)
    end

    #: (singleton(Rusp::Record)) -> Hash[String, Rusp::Column]
    def self.rusp_columns_hash_of(klass)
      h = { "" => Column.new("", "", true, nil, false) }
      h.clear
      DB.table_xinfo(klass.table_name).each do |r|
        next if r["hidden"].to_i == 1
        c = Column.new(r["name"].to_s, r["type"].to_s, r["notnull"].to_i == 0, TableInfo.parse_default(r["dflt_value"]), r["pk"].to_i > 0)
        h[c.name] = c
      end
      h
    end

    def self.columns
      columns_hash.values
    end

    def self.column_for_attribute(n)
      columns_hash[n.to_s]
    end

    def self.reset_column_information
      Record.reset_table_infos
    end

    @@ti_gen = 0

    # Forgets every model's TableInfo (the schema changed).
    def self.reset_table_infos
      TABLE_INFO.clear
      @@ti_gen += 1
      nil
    end

    def self.ti_gen
      @@ti_gen
    end

    def self.table_exists?
      DB.table_exists?(table_name)
    end

    # scope :published, -> { where(published: true) }
    # The scope's methods (Post.published, relation.published) are
    # generated by `rusp build` from this line; at run time it only
    # registers the name.
    def self.scope(scope_name, body = nil)
      SCOPE_NAMES << name.to_s + "." + scope_name.to_s
      nil
    end

    # default_scope { where(deleted_at: nil) } (rusp build passes the
    # block as rusp_fn:, a method of ActiveRecord::Relation).
    def self.default_scope(scope = nil, rusp_fn: nil, all_queries: nil, &blk)
      fn = rusp_fn.nil? ? scope : rusp_fn
      raise Error, "#{name}.default_scope needs `rusp build` (its block becomes a method)" unless fn.is_a?(FnRef)
      DEFAULT_SCOPES << [name.to_s, Record.fn_name(fn)]
      Record.reset_table_infos
      nil
    end

    # The generated relation method of a class's default scope ("" for none).
    def self.default_scope_name(klass)
      return "" if DEFAULT_SCOPES.empty?
      chain = Record.chain(klass)
      found = ""
      DEFAULT_SCOPES.each { |d| found = d[1] if chain.include?(d[0]) }
      found
    end

    # enum :status, [:draft, :published]          (stored as 0, 1)
    # enum :status, { draft: 0, published: 10 }, prefix: true, scopes: false, default: :draft, validate: true
    # enum :state, { open: "open", closed: "closed" }  (string column)
    # enum status: [:draft, :published]           (older form)
    # `rusp build` generates post.published?, post.published!,
    # Post.published / Post.not_published and Post.statuses.
    def self.enum(attr = nil, values = nil, prefix: nil, suffix: nil, default: nil, validate: nil, scopes: nil,
                  instance_methods: nil, _prefix: nil, _suffix: nil, _default: nil, **kw)
      if attr.nil?
        kw.each { |k, v| Record.register_enum(self, k.to_s, v, default.nil? ? _default : default, validate) }
      else
        Record.register_enum(self, attr.to_s, values, default, validate)
      end
      nil
    end

    def self.register_enum(klass, attr, values, default, validate)
      owner = klass.name.to_s
      e = EnumDef.new(owner, attr)
      if values.is_a?(Hash)
        values.each do |k, v|
          if v.is_a?(String)
            e.add_string(k.to_s, v)
          else
            e.add(k.to_s, v.to_i)
          end
        end
      elsif values.is_a?(Array)
        values.each_with_index { |k, i| e.add(k.to_s, i) }
      end
      e.validate = validate ? true : false
      ENUMS << e
      unless default.nil?
        s = klass.attr_spec!(attr)
        s.has_default = true
        s.default = e.value_for(default)
      end
      if validate
        o = validate.is_a?(Hash) ? validate : {}
        klass.add_validation(attr, "enum", {}, o)
      end
      e
    end

    #: (untyped, untyped) -> Rusp::EnumDef?
    def self.enum_for(klass, attr)
      return nil if ENUMS.empty?
      chain = Record.chain(klass)
      ENUMS.find { |e| e.attr == attr && chain.include?(e.owner) }
    end

    def self.enum_label(owner, attr, value)
      e = ENUMS.find { |x| x.owner == owner && x.attr == attr }
      e ? e.label_for(value) : value
    end

    def self.enum_mapping(owner, attr)
      e = ENUMS.find { |x| x.owner == owner && x.attr == attr }
      e ? e.to_h : EnumDef.new(owner, attr).to_h
    end

    # paginates_per 10  (the default for .page is 25)
    def self.paginates_per(n)
      PER_PAGE[name.to_s] = n.to_i
    end

    def self.default_per_page
      PER_PAGE[name.to_s] || 25
    end

    # attr_readonly :slug -- set on create, never written by an update.
    def self.attr_readonly(*names)
      names.each { |n| READONLY_ATTRS << name.to_s + "." + n.to_s }
      nil
    end

    def self.readonly_attributes
      out = [""]
      out.clear
      chain(self).each do |c|
        READONLY_ATTRS.each { |x| out << x[(c.length + 1)..].to_s if x.start_with?(c + ".") }
      end
      out
    end

    # self.strict_loading_by_default = true
    def self.strict_loading_by_default=(v)
      STRICT_CLASSES << name.to_s if v
    end

    def self.strict_loading_by_default
      chain(self).any? { |c| STRICT_CLASSES.include?(c) }
    end

    # self.ignored_columns = [...] and other class settings Rusp does not need.
    def self.ignored_columns=(_v); nil; end
    def self.record_timestamps=(_v); nil; end

    # ActiveModel::Name-like: Post.model_name.human, .param_key, .route_key ...
    def self.model_name
      ModelName.new(self)
    end

    # The connection (ActiveRecord::Base.connection.execute(sql) and friends).
    def self.connection
      DatabaseConnection.new
    end

    def self.lease_connection
      DatabaseConnection.new
    end

    # ---- class-level queries ----------------------------------------------------

    # The relation every query starts from: inside a scope body called on
    # a relation (Post.where(x).published) or a scoping/unscoped block,
    # that relation; else the model's default scope.
    def self.all
      s = Record.current_scope(self)
      return s unless s.nil?
      Record.scoped_relation(self)
    end

    # A fresh relation with the default scope applied (no scoping block).
    #: (singleton(Rusp::Record)) -> ActiveRecord::Relation
    def self.scoped_relation(klass)
      info = klass.table_info
      r = info.type_slot < 0 ? Relation.new(klass) : Record.base_relation(klass)
      fn = info.default_scope_fn
      fn.empty? ? r : r.rusp_rcall(fn, nil)
    end

    # Without the default scope; with a block, every query of this model
    # inside it is unscoped.
    def self.unscoped
      r = Record.base_relation(self)
      return r unless block_given?
      Record.push_scope(r)
      begin
        yield
      ensure
        Record.pop_scope
      end
    end

    def self.none;                        all.none; end
    def self.where(cond = nil, *b, **kw); all.where(cond, *b, **kw); end
    def self.rewhere(cond = nil, **kw);   all.rewhere(cond, **kw); end
    def self.excluding(*recs);            all.excluding(*recs); end
    def self.without(*recs);              all.excluding(*recs); end
    def self.invert_where;                all.invert_where; end
    def self.order(*specs, **kw);         all.order(*specs, **kw); end
    def self.reorder(*specs, **kw);       all.reorder(*specs, **kw); end
    def self.in_order_of(col, values, filter: true); all.in_order_of(col, values, filter: filter); end
    def self.limit(n);                    all.limit(n); end
    def self.offset(n);                   all.offset(n); end
    def self.select(*cols, &b);           all.select(*cols, &b); end
    def self.reselect(*cols);             all.reselect(*cols); end
    def self.distinct(on = true);         all.distinct(on); end
    def self.joins(*a, **kw);             all.joins(*a, **kw); end
    def self.left_joins(*a, **kw);        all.left_joins(*a, **kw); end
    def self.left_outer_joins(*a, **kw);  all.left_joins(*a, **kw); end
    def self.includes(*a, **kw);          all.includes(*a, **kw); end
    def self.preload(*a, **kw);           all.preload(*a, **kw); end
    def self.eager_load(*a, **kw);        all.eager_load(*a, **kw); end
    def self.references(*a);              all.references(*a); end
    def self.group(*cols);                all.group(*cols); end
    def self.regroup(*cols);              all.group(*cols); end
    def self.having(cond, *b);            all.having(cond, *b); end
    def self.unscope(*a, **kw);           all.unscope(*a, **kw); end
    def self.only(*a);                    all.only(*a); end
    def self.annotate(*c);                all.annotate(*c); end
    def self.optimizer_hints(*_h);        all; end
    def self.readonly(v = true);          all.readonly(v); end
    def self.strict_loading(v = true);    all.strict_loading(v); end
    def self.lock(v = true);              all.lock(v); end
    def self.create_with(attrs);          all.create_with(attrs); end
    def self.from(src, name = nil);       all.from(src, name); end
    def self.with(**ctes);                all.with(**ctes); end
    def self.with_recursive(**ctes);      all.with_recursive(**ctes); end
    def self.missing(*a);                 all.missing(*a); end
    def self.associated(*a);              all.associated(*a); end
    def self.merge(other);                all.merge(other); end
    def self.and(other);                  all.and(other); end
    def self.or(other);                   all.or(other); end
    def self.extending(*_m)
      raise NotSupported, "extending adds methods to a relation at run time, which Spinel cannot compile (write a scope or class method)"
    end
    def self.page(n = 1);                 all.page(n); end
    def self.paginate(page: 1, per_page: nil); all.paginate(page: page, per_page: per_page); end
    def self.first(n = nil);              all.first(n); end
    def self.first!;                      all.first!; end
    def self.second;                      all.second; end
    def self.second!;                     all.second!; end
    def self.third;                       all.third; end
    def self.fourth;                      all.fourth; end
    def self.fifth;                       all.fifth; end
    def self.forty_two;                   all.forty_two; end
    def self.second_to_last;              all.second_to_last; end
    def self.third_to_last;               all.third_to_last; end
    def self.last(n = nil);               all.last(n); end
    def self.last!;                       all.last!; end
    def self.take(n = nil);               all.take(n); end
    def self.take!;                       all.take!; end
    def self.sole;                        all.sole; end
    def self.find_sole_by(cond = nil, **kw); all.find_sole_by(cond, **kw); end
    def self.count(col = nil, &b);        all.count(col, &b); end
    def self.sum(col = nil, &b);          all.sum(col, &b); end
    def self.average(col);                all.average(col); end
    def self.minimum(col);                all.minimum(col); end
    def self.maximum(col);                all.maximum(col); end
    def self.calculate(op, col = nil);    all.calculate(op, col); end
    def self.pluck(*cols);                all.pluck(*cols); end
    def self.pick(*cols);                 all.pick(*cols); end
    def self.ids;                         all.ids; end
    def self.any?;                        all.any?; end
    def self.many?;                       all.many?; end
    def self.none?;                       all.none?; end
    def self.one?;                        all.one?; end
    def self.empty?;                      all.empty?; end
    def self.find_by(cond = nil, *b, **kw); all.find_by(cond, *b, **kw); end
    def self.delete_all;                  all.delete_all; end
    def self.destroy_all;                 all.destroy_all; end
    def self.update_all(sets = nil, *b, **kw); all.update_all(sets, *b, **kw); end
    def self.touch_all(*cols, time: nil); all.touch_all(*cols, time: time); end
    def self.delete_by(cond = nil, **kw); all.delete_by(cond, **kw); end
    def self.destroy_by(cond = nil, **kw); all.destroy_by(cond, **kw); end
    def self.explain;                     all.explain; end
    def self.load_async;                  all.load; end
    def self.find_each(batch_size: 1000, start: nil, finish: nil, order: :asc, &b)
      all.find_each(batch_size: batch_size, start: start, finish: finish, order: order, &b)
    end
    def self.find_in_batches(batch_size: 1000, start: nil, finish: nil, order: :asc, &b)
      all.find_in_batches(batch_size: batch_size, start: start, finish: finish, order: order, &b)
    end
    def self.in_batches(of: 1000, start: nil, finish: nil, order: :asc, &b)
      all.in_batches(of: of, start: start, finish: finish, order: order, &b)
    end
    def self.find_or_create_by(attrs = nil, **kw, &b);  all.find_or_create_by(attrs, **kw, &b); end
    def self.find_or_create_by!(attrs = nil, **kw, &b); all.find_or_create_by!(attrs, **kw, &b); end
    def self.find_or_initialize_by(attrs = nil, **kw, &b); all.find_or_initialize_by(attrs, **kw, &b); end
    def self.create_or_find_by(attrs = nil, **kw, &b);  all.create_or_find_by(attrs, **kw, &b); end
    def self.create_or_find_by!(attrs = nil, **kw, &b); all.create_or_find_by!(attrs, **kw, &b); end
    def self.first_or_create(attrs = nil, **kw, &b);    all.first_or_create(attrs, **kw, &b); end
    def self.first_or_create!(attrs = nil, **kw, &b);   all.first_or_create!(attrs, **kw, &b); end
    def self.first_or_initialize(attrs = nil, **kw, &b); all.first_or_initialize(attrs, **kw, &b); end

    # Post.exists?(5) / exists?(title: "x") / exists?(["pages > ?", 100]) / exists?
    def self.exists?(cond = NO_ARG, **kw)
      all.exists?(cond, **kw)
    end

    # Post.find(5) / find("5-slug") -> a record; find(1, 2) / find([1, 2]) -> an Array
    def self.find(id = nil, *more)
      Record.rusp_find_in(self, id, more)
    end

    def self.rusp_find_in(klass, id, more)
      if more.empty? && !id.is_a?(Array)
        return klass.all.find(id) unless SCOPE_STACK.empty? && Record.rusp_info_for(klass).default_scope_fn.empty?
        return Record.rusp_find_one_in(klass, id)
      end
      klass.all.find(id, *more)
    end

    # find(id) with nothing to scope it: one cached statement, no Relation.
    def self.find_one(id)
      Record.rusp_find_one_in(self, id)
    end

    #: (singleton(Rusp::Record), untyped) -> Rusp::Record
    def self.rusp_find_one_in(klass, id)
      raise RecordNotFound, "Couldn't find #{klass.name} without an ID" if id.nil?
      found = Record.rusp_load_records_of(klass, klass.table_info.find_sql, [Record.id_value(id)])
      raise RecordNotFound, "Couldn't find #{klass.name} with 'id'=#{id}" if found.empty?
      found[0]
    end

    # An id as given (5, "5", "5-dune", a record) -> what the id column holds.
    def self.id_value(id)
      return id.id if id.is_a?(Record)
      return id if id.is_a?(Integer)
      s = id.to_s
      # (a leading integer, as /\A-?\d+/ finds it: "5", "-5", "5-dune";
      # bytes, not the regexp VM, on every find)
      i = s.getbyte(0) == 45 ? 1 : 0
      c = s.getbyte(i)
      return s.to_i if !c.nil? && c >= 48 && c <= 57
      s
    end

    def self.find_by!(cond = nil, *b, **kw)
      all.find_by!(cond, *b, **kw)
    end

    # Post.find_by_sql("SELECT * FROM posts WHERE ...", [binds])
    def self.find_by_sql(sql, binds = [])
      Record.rusp_load_records_of(self, sql, binds)
    end

    def self.count_by_sql(sql, binds = [])
      DB.value(sql, binds).to_i
    end

    # Runs a query and builds a record from each row (after_find and
    # after_initialize run, serialized/encrypted/typed attributes are read).
    def self.load_records(sql, binds)
      Record.rusp_load_records_of(self, sql, binds)
    end

    #: (singleton(Rusp::Record), String, Array[untyped]) -> Array[Rusp::Record]
    def self.rusp_load_records_of(klass, sql, binds)
      info = klass.table_info
      out = Record.rusp_rows_of(klass, info, sql, binds)
      if info.type_slot >= 0
        out.each { |r| r.rusp_after_load if Record.load_hooks?(r.class) }
      elsif info.load_hooks(klass)
        out.each { |r| r.rusp_after_load }
      end
      out
    end

    # The rows as records, the columns read straight off the statement into
    # the records' slots (nothing else runs).
    def self.load_rows(sql, binds)
      Record.rusp_rows_of(self, table_info, sql, binds)
    end

    # The row loop of every model: the query cache, single-table
    # inheritance, and the record of each row made by the model's own
    # rusp_blank and filled by its generated rusp_fill_cols (or by the
    # column map, for a statement whose columns are not exactly the
    # table's). What differs between models comes from `info` and from
    # those two per-model methods, so this loop is compiled once.
    #: (singleton(Rusp::Record), Rusp::TableInfo, String, Array[untyped]) -> Array[Rusp::Record]
    def self.rusp_rows_of(klass, info, sql, binds)
      out = Record.record_list
      cache = $rusp_qc_on && info.type_slot < 0
      if cache
        hit = DB.qc_get(sql, binds)
        unless hit.nil?
          Record.rusp_read_rows(klass, info, hit, out, 0)
          RequestLog.sql_cached(klass.name.to_s, sql, binds) if $rusp_rl_sqlon
          return out
        end
      end
      $rusp_rl_load = klass.name.to_s if $rusp_rl_sqlon # (the request log names the query by its model)
      DB.query(sql, binds) do |st|
        keep = cache ? DB.qc_rows : 0
        kept = false
        begin
          kept = Record.rusp_read_rows(klass, info, st, out, keep)
        ensure
          # (the store is the cache's once put; otherwise -- the rows could
          # not be kept, or reading them raised -- it is freed here)
          if kept && keep != 0
            DB.qc_put(sql, binds, keep, st.columns)
          else
            DB.qc_drop(keep)
          end
        end
      end
      out
    end

    # Steps `st` to its end, a record of each row into `out`, and each row
    # into the C row store `keep` too unless it is 0. False when the rows
    # cannot be kept (a column that is not the model's -- a preload's
    # owner key, a computed column -- is held outside the slots).
    #: (singleton(Rusp::Record), Rusp::TableInfo, Rusp::SQLite::Statement, Array[Rusp::Record], Integer) -> bool
    def self.rusp_read_rows(klass, info, st, out, keep)
      map = info.load_map(st)
      # (one loop over the map: a block given to each/any? here cost an
      # iterator object and its GC roots on every query)
      mask = 0
      outside = false
      j = 0
      mn = map.size
      while j < mn
        s = map[j]
        if s >= 0
          mask |= info.bit(s)
        else
          outside = true
        end
        j += 1
      end
      kept = keep != 0 && !outside
      full = st.load_full
      ts = info.type_slot
      me = ts >= 0 ? klass.name.to_s : ""
      while st.step
        rec = Record.rusp_blank_of(klass, info)
        if full
          # SELECT * of a compiled model whose table matches its migrations
          rec.rusp_fill_cols(st, 0)
          rec.rusp_loaded(mask)
        else
          rec.rusp_fill(st, map, 0, mask, info)
        end
        kept = st.capture_into(keep) if kept
        if ts >= 0
          # single-table inheritance: each row as the class its type names
          t = rec.read_slot(ts)
          rec = Record.sti_convert(klass, rec, t.to_s) unless t.nil? || t.to_s.empty? || t.to_s == me
        end
        out << rec
      end
      kept
    end

    # A blank record of `klass` (its own rusp_blank), as a Record.
    #: (singleton(Rusp::Record), Rusp::TableInfo) -> Rusp::Record
    def self.rusp_blank_of(klass, info)
      klass.rusp_blank(info)
    end

    # Relation.new, plus the type condition of an STI subclass
    # (Car.all: WHERE type IN ('Car', 'SportsCar')).
    #: (singleton(Rusp::Record)) -> ActiveRecord::Relation
    def self.base_relation(klass)
      r = Relation.new(klass)
      return r if klass.table_info.type_slot < 0 || klass.base_class.name.to_s == klass.name.to_s
      r.where(klass.inheritance_column => Record.sti_names(klass))
    end

    # A row read as the base class, as the subclass its type column names.
    #: (singleton(Rusp::Record), Rusp::Record, String) -> Rusp::Record
    def self.sti_convert(klass, rec, t)
      k = Record.sti_class(klass, t)
      r = Record.rusp_blank_of(k, rec.table_info)
      r.rusp_copy_loaded(rec)
      r
    end

    # The class a row's type column names (a descendant of `klass`), or klass.
    #: (singleton(Rusp::Record), String?) -> singleton(Rusp::Record)
    def self.sti_class(klass, t)
      return klass if t.nil? || t.empty? || t == klass.name.to_s
      k = MODEL_CLASSES[t]
      raise Error, "The single-table inheritance mechanism failed to locate the subclass: '#{t}' (is it in app/models?)" if k.nil?
      k
    end

    # The names of a class and every model class below it (STI queries).
    def self.sti_names(klass)
      me = klass.name.to_s
      out = [me]
      MODEL_CLASSES.each_value do |k|
        n = k.name.to_s
        out << n if n != me && Record.chain(k).include?(me)
      end
      out
    end

    #: () -> Array[Rusp::Record]
    def self.record_list
      []
    end

    # A boolean column's value as a row holds it (0/1) -> true/false.
    def self.bool_cell(v)
      v.nil? ? nil : Record.truthy?(v)
    end

    # A value the association cache holds, as the record (or nil) it is.
    #: (untyped) -> Rusp::Record?
    def self.as_record(v)
      v
    end

    # A record to fill from a row: no defaults, no attribute assignment
    # (and no `initialize`, which takes options a row does not need).
    def self.rusp_blank(info)
      rec = allocate
      rec.rusp_init(info)
      rec
    end

    # Post.create(title: "x") / create([{...}, {...}]) / create(title: "x") { |p| ... }
    def self.create(attrs = nil, **kw, &blk)
      Record.rusp_create_in(self, attrs, kw, blk, false)
    end

    def self.create!(attrs = nil, **kw, &blk)
      Record.rusp_create_in(self, attrs, kw, blk, true)
    end

    # create / create!: save, or save! when `bang`.
    def self.rusp_create_in(klass, attrs, kw, blk, bang)
      if attrs.is_a?(Array)
        return attrs.map { |a| Record.rusp_create_in(klass, a, Record.rusp_no_kw, blk, bang) }
      end
      rec = Record.rusp_new_of(klass, attrs, kw)
      blk.call(rec) if blk
      if bang
        rec.save!
      else
        rec.save
      end
      rec
    end

    # klass.new(attrs, **kw), as a Record, through the model's own
    # rusp_new (`new` called on a class value is dispatched over every
    # class of the program, not only the models).
    #: (singleton(Rusp::Record), untyped, Hash[Symbol, untyped]) -> Rusp::Record
    def self.rusp_new_of(klass, attrs, kw)
      klass.rusp_new(attrs, kw)
    end

    # new(attrs, **kw) (compiled once per model, as rusp_blank is).
    def self.rusp_new(attrs, kw)
      new(attrs, **kw)
    end

    #: () -> Hash[Symbol, untyped]
    def self.rusp_no_kw
      h = { a: nil }
      h.clear
      h
    end

    def self.build(attrs = nil, **kw)
      return attrs.map { |a| new(a) } if attrs.is_a?(Array)
      new(attrs, **kw)
    end

    # Post.update(5, title: "x") / update([1, 2], [{...}, {...}]) -- through
    # save, with validations and callbacks; answers the record(s).
    def self.update(id = NO_ARG, attrs = nil, **kw)
      Record.rusp_update_in(self, id, attrs, kw, false)
    end

    def self.update!(id = NO_ARG, attrs = nil, **kw)
      Record.rusp_update_in(self, id, attrs, kw, true)
    end

    # update / update!: through save, or save! when `bang`.
    def self.rusp_update_in(klass, id, attrs, kw, bang)
      if id.is_a?(Array) && !bang
        return id.each_with_index.map { |x, i| Record.rusp_update_in(klass, x, attrs.is_a?(Array) ? attrs[i] : attrs, Record.rusp_no_kw, false) }
      end
      if id.is_a?(String) && id == NO_ARG
        return bang ? klass.all.update!(attrs, **kw) : klass.all.update(attrs, **kw)
      end
      rec = Record.rusp_find_in(klass, id, Record.rusp_no_more)
      if bang
        rec.update!(attrs, **kw)
      else
        rec.update(attrs, **kw)
      end
      rec
    end

    def self.rusp_no_more
      []
    end

    # Post.destroy(5) / destroy([1, 2]): loads and destroys (callbacks run).
    def self.destroy(id)
      Record.rusp_destroy_in(self, id)
    end

    def self.rusp_destroy_in(klass, id)
      return id.map { |x| Record.rusp_destroy_in(klass, x) } if id.is_a?(Array)
      Record.rusp_find_in(klass, id, Record.rusp_no_more).destroy
    end

    # Post.delete(5) / delete([1, 2]): one DELETE, no callbacks; answers the row count.
    def self.delete(id)
      ids = id.is_a?(Array) ? id : [id]
      unscoped.where(id: ids).delete_all
    end

    # Writes straight to the table (no validations or callbacks):
    # Post.update_counters(5, comments_count: 1, touch: true)
    def self.update_counters(id, counters = nil, touch: nil, **kw)
      h = { "" => 0 }
      h.clear
      counters.each { |k, v| h[k.to_s] = Record.rusp_counter_by(v) } unless counters.nil?
      kw.each { |k, v| h[k.to_s] = Record.rusp_counter_by(v) }
      Record.apply_counters(self, id, h, touch)
    end

    # { column => step }, its types fixed whatever callers pass for the
    # step (an Integer, a String, nil): a Hash literal of an untyped value
    # would take whatever type the whole program gives that value.
    #: (String, untyped) -> Hash[String, Integer]
    def self.rusp_counter_step(n, by)
      h = { "" => 0 }
      h.clear
      h[n] = Record.rusp_counter_by(by)
      h
    end

    #: (untyped) -> Integer
    def self.rusp_counter_by(by)
      by.to_i
    end

    #: (untyped, untyped, Hash[String, Integer], untyped) -> Integer
    def self.apply_counters(klass, id, counters, touch)
      qt = klass.quoted_table
      sets = counters.map { |k, v| DB.quote_name(k) + " = COALESCE(" + qt + "." + DB.quote_name(k) + ", 0) " + (v < 0 ? "- " + (-v).to_s : "+ " + v.to_s) }
      binds = []
      if touch
        cols = touch == true ? [""].first(0) : Record.names_of(touch)
        cols << "updated_at" if klass.table_info.updated_at && touch == true
        cols.each do |c|
          sets << DB.quote_name(c) + " = ?"
          binds << Record.now_for(klass.table_info, c)
        end
      end
      ids = id.is_a?(Array) ? id : [id]
      cond = ids.size == 1 ? " = ?" : " IN (" + ids.map { "?" }.join(", ") + ")"
      DB.execute("UPDATE " + qt + " SET " + sets.join(", ") + " WHERE " + qt + ".\"id\"" + cond, binds + ids)
      DB.changes
    end

    def self.increment_counter(col, id, by: 1, touch: nil)
      Record.apply_counters(self, id, Record.rusp_counter_step(col.to_s, by), touch)
    end

    def self.decrement_counter(col, id, by: 1, touch: nil)
      increment_counter(col, id, by: -by.to_i, touch: touch)
    end

    def self.transaction(requires_new: false, joinable: true, isolation: nil, &block)
      DB.route_model(self) if $rusp_multi_db
      Rusp.transaction(requires_new: requires_new, &block)
    end

    # A record from a row Hash (DB.execute's form): only the row's columns
    # (select(:id, :title) gives records with those two).
    def self.instantiate(row)
      rec = Record.rusp_blank_of(self, Record.rusp_info_for(self))
      rec.load_row(row)
      rec.rusp_after_load if Record.load_hooks?(self)
      rec
    end

    # ---- inserts without models (insert_all / upsert_all) -----------------------------

    # Post.insert_all([{ title: "a" }, ...], unique_by: :slug, returning: [:id], record_timestamps: true)
    # One INSERT, no validations or callbacks; rows that would violate a
    # unique index are skipped (ON CONFLICT DO NOTHING).
    def self.insert_all(rows, returning: nil, unique_by: nil, record_timestamps: true)
      Record.bulk_insert(self, rows, "skip", returning, unique_by, record_timestamps, nil)
    end

    # Raises ActiveRecord::RecordNotUnique on a duplicate instead of skipping it.
    def self.insert_all!(rows, returning: nil, record_timestamps: true)
      Record.bulk_insert(self, rows, "raise", returning, nil, record_timestamps, nil)
    end

    def self.insert(row, returning: nil, unique_by: nil, record_timestamps: true)
      insert_all([row], returning: returning, unique_by: unique_by, record_timestamps: record_timestamps)
    end

    def self.insert!(row, returning: nil, record_timestamps: true)
      insert_all!([row], returning: returning, record_timestamps: record_timestamps)
    end

    # Inserts, or updates the row that conflicts (on unique_by, default the
    # primary key): ON CONFLICT (...) DO UPDATE SET col = excluded.col.
    def self.upsert_all(rows, returning: nil, unique_by: nil, update_only: nil, on_duplicate: nil, record_timestamps: true)
      Record.bulk_insert(self, rows, "update", returning, unique_by, record_timestamps, update_only)
    end

    def self.upsert(row, returning: nil, unique_by: nil, update_only: nil, record_timestamps: true)
      upsert_all([row], returning: returning, unique_by: unique_by, update_only: update_only, record_timestamps: record_timestamps)
    end

    def self.bulk_insert(klass, rows, mode, returning, unique_by, record_timestamps, update_only)
      return Result.empty if rows.empty?
      info = klass.table_info
      cols = [""]
      cols.clear
      rows.each do |r|
        r.each_key do |k|
          c = Record.resolve_alias(klass, k.to_s)
          cols << c unless cols.include?(c)
        end
      end
      stamp = record_timestamps ? Record.now(info.usec_stamps?) : nil
      ts = [""]
      ts.clear
      if record_timestamps
        ts << "created_at" if info.created_at && !cols.include?("created_at")
        ts << "updated_at" if info.updated_at && !cols.include?("updated_at")
      end
      all_cols = cols + ts
      binds = []
      groups = [""]
      groups.clear
      rows.each do |r|
        vals = {}
        r.each { |k, v| vals[Record.resolve_alias(klass, k.to_s)] = v }
        cols.each do |c|
          v = vals[c]
          e = ENUMS.empty? ? nil : Record.enum_for(klass, c)
          v = e.value_for(v) if e
          s = Record.attr_spec_for(klass, c)
          v = Record.serialize_spec(klass, s, Record.cast_spec(s, v)) if s && s.save_hook?
          binds << Record.to_db(v)
        end
        ts.each { binds << stamp }
        groups << "(" + all_cols.map { "?" }.join(", ") + ")"
      end
      sql = +"INSERT INTO " + klass.quoted_table + " (" + all_cols.map { |c| DB.quote_name(c) }.join(",") + ") VALUES " + groups.join(", ")
      target = unique_by.nil? ? [""].first(0) : Record.names_of(unique_by)
      case mode
      when "skip"
        sql << " ON CONFLICT  DO NOTHING"
      when "update"
        target = ["id"] if target.empty?
        upd = update_only.nil? ? cols.reject { |c| target.include?(c) || c == "created_at" } : Record.names_of(update_only)
        sets = upd.map { |c| DB.quote_name(c) + " = excluded." + DB.quote_name(c) }
        sets << "\"updated_at\" = excluded.\"updated_at\"" if record_timestamps && info.updated_at && !upd.include?("updated_at")
        sql << " ON CONFLICT (" + target.map { |c| DB.quote_name(c) }.join(", ") + ")"
        sql << (sets.empty? ? " DO NOTHING" : " DO UPDATE SET " + sets.join(", "))
      end
      ret = returning.nil? ? ["id"] : (returning == false ? [""].first(0) : Record.names_of(returning))
      sql << " RETURNING " + ret.map { |c| DB.quote_name(c) }.join(", ") unless ret.empty?
      Result.new(ret, DB.execute(sql, binds))
    end

    # ---- scoping (used by generated scope methods) -------------------------------

    #: (singleton(Rusp::Record)) -> ActiveRecord::Relation?
    def self.current_scope(klass)
      return nil if SCOPE_STACK.empty?
      i = SCOPE_STACK.size - 1
      while i >= 0
        r = SCOPE_STACK[i]
        return r if r.klass == klass
        i -= 1
      end
      nil
    end

    #: (ActiveRecord::Relation) -> void
    def self.push_scope(rel)
      SCOPE_STACK << rel
      nil
    end

    def self.pop_scope
      SCOPE_STACK.pop
      nil
    end

    # ---- instance --------------------------------------------------------------
    #
    # Column values live in @vals, one slot per column (TableInfo), with
    # @mask saying which slots hold a loaded or assigned value; values that
    # are not columns (a joined column, a SELECT alias, password_confirmation)
    # go to @extra. Everything else a record may need (errors, dirty
    # tracking, the association cache) is made on first use, so loading a
    # row allocates the record and its slot Array, nothing more.

    # @rbs @info: Rusp::TableInfo
    # @rbs @vals: Array[untyped]
    # @rbs @extra: Hash[String, untyped]?
    # @rbs @errors: Rusp::Errors?
    # @rbs @changed: Array[String]?
    # @rbs @original: Hash[String, untyped]?
    # @rbs @previous_changes: Hash[String, untyped]?
    # @rbs @prev_flat: Array[untyped]?
    # @rbs @assoc_cache: Array[untyped]?
    # @rbs @assoc1_name: String?
    # @rbs @rusp_more: Rusp::RecordMore?

    # Post.new(title: "x") / Post.new(post_params) / Post.new { |p| p.title = "x" }
    def initialize(attrs = nil, **kw)
      info = self.class.table_info
      rusp_init(info)
      rusp_defaults(info)
      rusp_spec_defaults unless ATTR_SPECS.empty?
      rusp_scope_defaults unless info.default_scope_fn.empty?
      if info.type_slot >= 0 && self.class.base_class.name.to_s != self.class.name.to_s
        write_attribute(self.class.inheritance_column, self.class.sti_name)
      end
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
      rusp_set_flag(F_STRICT, true) if !STRICT_CLASSES.empty? && self.class.strict_loading_by_default
      rusp_secure_tokens("initialize") unless SECURE_TOKENS.empty?
      yield self if block_given?
      run_callbacks("after_initialize", "initialize") unless CALLBACKS.empty?
    end

    # The equality conditions of the default scope, on a new record
    # (default_scope { where(published: true) } -> Post.new.published).
    def rusp_scope_defaults
      d = Record.scoped_relation(self.class).eq_defaults
      d.each { |pair| write_attribute(pair[0], pair[1]) } if d
    end

    # The state a new record starts with, for a model without a table
    # whose class defines its own initialize (a plain class with
    # ActiveModel::Model: rusp build calls this first in it).
    def rusp_model_setup
      info = self.class.table_info
      rusp_init(info)
      rusp_defaults(info)
      rusp_spec_defaults unless ATTR_SPECS.empty?
    end

    # Every ivar a record has, nothing assigned (Record.rusp_blank and
    # initialize).
    #: (Rusp::TableInfo) -> void
    def rusp_init(info)
      @info = info
      # A model `rusp build` compiled keeps its columns in ivars (its
      # generated read_slot/slot_set); the Array holds only the slots past
      # those (columns the database has beyond the migrations), or all of
      # them for a model it did not compile.
      @vals = info.compiled_count >= info.slot_count ? NO_SLOTS : Record.new_slots(info.slot_count)
      @mask = 0
      @extra = nil
      @persisted = false
      @destroyed = false
      @errors = nil
      @changed = nil
      @original = nil
      @previous_changes = nil
      @prev_flat = nil
      clear_assoc_cache
      @snapshot = nil
      @snap_mask = 0
      @snap_extra = nil
      @snap_changed = nil
      @snap_original = nil
    end

    # The columns' defaults, as a new record starts.
    #: (Rusp::TableInfo) -> void
    def rusp_defaults(info)
      d = info.defaults
      cols = info.columns
      i = 0
      n = cols.size
      while i < n
        s = info.slot(cols[i])
        slot_set(s, d[s])
        @mask |= info.bit(s)
        i += 1
      end
    end

    # Slot s's value. `rusp build` generates both of these per model,
    # with a `case` over the slots it keeps in ivars.
    #: (Integer) -> untyped
    def read_slot(s)
      @vals[s]
    end

    def slot_set(s, v)
      @vals[s] = v
    end

    # The whole row in the table's column order, straight into the
    # generated ivars (Record.rusp_rows_of uses it when the statement's
    # columns are exactly the model's), from result column `o` on (a row of
    # a JOIN holds several records). Generated per model.
    #: (Rusp::SQLite::Statement, Integer) -> void
    def rusp_fill_cols(st, o)
      nil
    end

    # Takes a freshly loaded record's row (same table).
    #: (Rusp::Record) -> void
    def rusp_copy_loaded(other)
      copy_slots_from(other)
      @mask = other.loaded_mask
      @persisted = true
    end

    # Marks a record as loaded from a row (after rusp_fill_cols).
    #: (Integer) -> void
    def rusp_loaded(mask)
      @mask = mask
      @persisted = true
    end

    #: (Integer) -> Array[untyped]
    def self.new_slots(n)
      Array.new(n)
    end

    #: () -> Hash[String, untyped]
    def self.new_table
      h = { "" => nil }
      h.delete("")
      h
    end

    # Fills the record from the current row of a statement (Record.rusp_rows_of):
    # map[i] is the slot of result column o + i.
    #: (Rusp::SQLite::Statement, Array[Integer], Integer, Integer, Rusp::TableInfo) -> void
    def rusp_fill(st, map, o, mask, info)
      i = 0
      n = map.size
      while i < n
        s = map[i]
        if s >= 0
          v = st.value(o + i)
          v = Record.truthy?(v) if !v.nil? && info.bool_at?(s)
          slot_set(s, v)
        else
          extra_table[st.columns[o + i]] = st.value(o + i)
        end
        i += 1
      end
      @mask = mask
      @persisted = true
    end

    # From a row Hash (Record.instantiate).
    def load_row(row)
      info = @info
      i = 0
      n = info.slot_count
      while i < n
        slot_set(i, nil)
        i += 1
      end
      @mask = 0
      @extra = nil
      row.each do |k, v|
        next unless k.is_a?(String)
        s = info.slot(k)
        if s >= 0
          slot_set(s, !v.nil? && info.bool_at?(s) ? Record.truthy?(v) : v)
          @mask |= info.bit(s)
        else
          extra_table[k] = v
        end
      end
      @persisted = true
      @changed = nil
      @original = nil
      clear_assoc_cache
    end

    #: () -> Hash[String, untyped]
    def extra_table
      e = @extra
      return e if e
      e = Record.new_table
      @extra = e
      e
    end

    def table_info
      @info
    end

    # Slot s holds a loaded or assigned value.
    #: (Integer) -> bool
    def slot_present?(s)
      m = @info.bit(s)
      m == -1 || (@mask & m) != 0
    end

    # assign_attributes(title: "x", author: a, comments_attributes: [...]).
    # A model's own writer (`password=`, a virtual attribute, an association
    # writer, nested attributes) wins (rusp build generates
    # rusp_assign_virtual with a `case` over them); a key that is neither
    # raises ActiveModel::UnknownAttributeError.
    def assign_attributes(attrs)
      return self if attrs.nil?
      if attrs.is_a?(Params) && !attrs.permitted?
        raise ForbiddenAttributesError, "unpermitted parameters for #{self.class.name}: use params.require(...).permit(...)"
      end
      # (two loops, each over one kind of table: a local holding either
      # was untyped, and its each the generic iterator)
      if attrs.is_a?(Params)
        attrs.table.each { |k, raw| rusp_assign_one(k, raw) }
      else
        attrs.each { |k, raw| rusp_assign_one(k.to_s, raw) }
      end
      self
    end

    #: (String, untyped) -> void
    def rusp_assign_one(key, raw)
      v = Params.null?(raw) ? nil : raw # JSON null in a request body
      return if rusp_assign_virtual(key, v)
      if @info.slot(key) >= 0 || key.end_with?("_confirmation")
        write_attribute(key, v)
      else
        e = @extra
        col = Record.resolve_alias(self.class, key)
        if col == key && (e.nil? || !e.key?(key)) && !@info.columns.empty?
          raise UnknownAttributeError, "unknown attribute '#{key}' for #{self.class.name}."
        end
        write_attribute(col, v)
      end
      nil
    end
    alias attributes= assign_attributes

    # Generated per model by `rusp build`: a `case` over the model's own
    # writers (virtual attributes, belongs_to writers, has_secure_password).
    # A model it did not compile has none.
    def rusp_assign_virtual(key, v)
      false
    end

    def read_attribute(name)
      n = name.to_s
      s = @info.slot(n)
      if s >= 0
        m = @rusp_more
        return m.typed_get(n) if !m.nil? && m.typed_key?(n)
        return @info.time_at?(s) ? Record.display_time(read_slot(s)) : read_slot(s)
      end
      e = @extra
      return e[n] if !e.nil? && e.key?(n)
      a = Record.resolve_alias(self.class, n)
      return read_attribute(a) if a != n
      nil
    end
    alias [] read_attribute
    alias _read_attribute read_attribute

    # Casts the value to the column's type (as a form would send "42" for
    # an integer column), maps enum labels to their integers, and tracks
    # the change.
    def write_attribute(name, value)
      n = name.to_s
      s = @info.slot(n)
      if s < 0 && !ATTR_ALIASES.empty?
        a = Record.resolve_alias(self.class, n)
        return write_attribute(a, value) if a != n
      end
      write_slot(s, n, value)
    end
    alias []= write_attribute
    alias _write_attribute write_attribute

    # write_attribute with the slot already known (generated writers pass it).
    def write_slot(s, n, value)
      raise FrozenError, "can't modify frozen #{self.class.name}: #<#{self.class.name} id: #{id}>" if !@rusp_more.nil? && rusp_flag?(F_FROZEN)
      v = value
      unless ENUMS.empty?
        e = Record.enum_for(self.class, n)
        v = e.value_for(value) if e
      end
      unless READONLY_ATTRS.empty?
        if persisted? && Record.readonly_attribute?(self.class, n)
          raise ReadonlyAttributeError, n
        end
      end
      unless ATTR_SPECS.empty?
        sp = Record.attr_spec_for(self.class, n)
        unless sp.nil?
          return rusp_write_typed(s, sp, n, v) if s >= 0
          v = rusp_write_spec(sp, v)
        end
      end
      typed = false
      if s >= 0
        t = @info.type_at(s)
        unless t.empty?
          cv = Record.cast(t, v)
          raw_cast_table[n] = value if !cv.equal?(v) && cv != value && !value.nil?
          v = cv
          typed = true
        end
      end
      present = s >= 0 ? slot_present?(s) : (!@extra.nil? && extra_table.key?(n))
      old = s >= 0 ? read_slot(s) : (@extra.nil? ? nil : extra_table[n])
      ch = @changed
      if !ch.nil? && ch.include?(n)
        o = original_table
        if o[n] == v && present
          ch.delete(n)
          o.delete(n)
        end
      elsif !present || old != v || v.nil? && !typed # (a slot not yet set is a change: no comparison)
        original_table[n] = old
        changed_list << n
      end
      if s >= 0
        slot_set(s, v)
        @mask |= @info.bit(s)
      else
        extra_table[n] = v
      end
      v
    end

    #: () -> Hash[String, untyped]
    def raw_cast_table
      rusp_more.bct
    end

    # Record flags (@rusp_flags).
    F_READONLY = 1
    F_STRICT = 2
    F_FROZEN = 4
    F_PREVIOUSLY_NEW = 8
    F_MARKED = 16
    F_NO_TOUCH = 32

    #: () -> Rusp::RecordMore
    def rusp_more
      m = @rusp_more
      return m if m
      m = RecordMore.new
      @rusp_more = m
      m
    end

    def rusp_flag?(f)
      m = @rusp_more
      !m.nil? && (m.flags & f) != 0
    end

    def rusp_set_flag(f, on)
      m = @rusp_more
      return if m.nil? && !on
      m = rusp_more
      m.flags = on ? (m.flags | f) : (m.flags & ~f)
    end

    def self.readonly_attribute?(klass, n)
      chain(klass).any? { |c| READONLY_ATTRS.include?(c + "." + n) }
    end

    #: () -> Array[String]
    def changed_list
      c = @changed
      return c if c
      c = [""]
      c.clear
      @changed = c
      c
    end

    #: () -> Hash[String, untyped]
    def original_table
      o = @original
      return o if o
      o = Record.new_table
      @original = o
      o
    end

    # { "id" => 1, "title" => "x", ... }: the loaded columns, then any
    # other values the record holds (a fresh Hash each call).
    def attributes
      h = Record.new_table
      info = @info
      names = info.names
      i = 0
      n = names.size
      while i < n
        h[names[i]] = (info.time_at?(i) ? Record.display_time(read_slot(i)) : read_slot(i)) if slot_present?(i)
        i += 1
      end
      e = @extra
      e.each { |k, v| h[k] = v } if e
      m = @rusp_more
      m.typed_names.each { |k| h[k] = m.typed_get(k) if h.key?(k) } unless m.nil?
      # (a record of select(:title) still has its id, nil)
      h["id"] = nil if !h.key?("id") && info.slot("id") >= 0
      h
    end

    # The value as it was assigned, before the column's cast ("12abc" for an
    # integer column).
    def attribute_before_type_cast(n)
      k = n.to_s
      m = @rusp_more
      r = m.nil? ? nil : m.bct
      return r[k] if !r.nil? && r.key?(k)
      sl = @info.slot(k)
      return read_slot(sl) if @info.time_at?(sl) # (a datetime as stored, fraction included)
      read_attribute(k)
    end
    alias read_attribute_before_type_cast attribute_before_type_cast

    def attributes_before_type_cast
      h = attributes
      m = @rusp_more
      r = m.nil? ? nil : m.bct
      r.each { |k, v| h[k] = v } if r
      h
    end

    # The value the database holds (before unsaved changes).
    def attribute_in_database(n)
      attribute_was(n)
    end

    def attributes_in_database
      h = attributes
      c = @changed
      c.each { |n| h[n] = rusp_original(n) } if c
      h
    end

    # post.slice(:id, :title) -> { "id" => 1, "title" => "x" }
    def slice(*names)
      h = Record.new_table
      names.flatten.each { |n| h[n.to_s] = rusp_public_value(n.to_s) }
      h
    end

    def values_at(*names)
      names.flatten.map { |n| rusp_public_value(n.to_s) }
    end

    # What the attribute's reader answers (an enum's label).
    def rusp_public_value(n)
      v = read_attribute(n)
      return v if ENUMS.empty?
      e = Record.enum_for(self.class, n)
      e.nil? ? v : e.label_for(v)
    end

    def id
      s = @info.id_slot
      s >= 0 ? read_slot(s) : read_attribute("id")
    end

    def id=(v)
      write_attribute("id", v)
    end

    def id?
      !id.nil?
    end

    def id_was
      attribute_was("id")
    end

    def id_in_database
      attribute_was("id")
    end

    # "5" for a saved record, nil for a new one.
    def to_param
      return nil unless persisted?
      id.to_s
    end

    # [5] (nil for a record without an id).
    def to_key
      i = id
      i.nil? ? nil : [i]
    end

    def to_model
      self
    end

    def model_name
      self.class.model_name
    end

    def persisted?;     @persisted && !@destroyed; end
    def new_record?;    !@persisted; end
    def destroyed?;     @destroyed; end
    def previously_new_record?; rusp_flag?(F_PREVIOUSLY_NEW); end
    def previously_persisted?;  !@persisted && @destroyed; end

    # Destroyed (or deleted) records are frozen.
    def frozen?
      rusp_flag?(F_FROZEN)
    end

    def readonly?
      rusp_flag?(F_READONLY)
    end

    def readonly!
      rusp_set_flag(F_READONLY, true)
      self
    end

    def strict_loading?
      rusp_flag?(F_STRICT)
    end

    def strict_loading!(v = true, mode: :all)
      rusp_set_flag(F_STRICT, v ? true : false)
      self
    end

    def mark_for_destruction
      rusp_set_flag(F_MARKED, true)
    end

    def marked_for_destruction?
      rusp_flag?(F_MARKED)
    end

    def destroyed_by_association
      nil
    end

    def errors
      e = @errors
      return e if e
      e = Errors.new(self)
      @errors = e
      e
    end

    def has_attribute?(n)
      k = n.to_s
      s = @info.slot(k)
      return slot_present?(s) if s >= 0
      e = @extra
      return true if !e.nil? && e.key?(k)
      a = Record.resolve_alias(self.class, k)
      a != k && has_attribute?(a)
    end

    # The attribute holds something (not nil, not blank).
    def attribute_present?(n)
      !Record.blank?(read_attribute(n.to_s))
    end

    def attribute_names
      attributes.keys
    end

    def attribute_for_inspect(n)
      read_attribute(n.to_s).inspect
    end

    # ---- caching keys ---------------------------------------------------------------

    # "posts/5" ("posts/new" for a new record).
    def cache_key
      t = self.class.model_name.cache_key_base
      i = id
      persisted? && !i.nil? ? t + "/" + i.to_s : t + "/new"
    end

    # updated_at as "%Y%m%d%H%M%S%6N" (nil without updated_at): the stored
    # fraction is kept (a value stored to the second reads as .000000).
    def cache_version
      u = updated_at_raw
      return nil if u.nil?
      s = u.to_s
      out = String.new(capacity: 20)
      i = 0
      n = s.bytesize
      while i < n && out.bytesize < 20
        c = s.getbyte(i).to_i
        out << c if c >= 48 && c <= 57
        i += 1
      end
      out << 48 while out.bytesize < 20
      out
    end

    # An attribute as JSON shows it: a datetime as ISO 8601 (see
    # Rusp.json_time_format), anything else as read_attribute answers.
    def rusp_json_attribute(n)
      s = @info.slot(n.to_s)
      m = @rusp_more
      return Record.json_time(read_slot(s)) if @info.time_at?(s) && (m.nil? || !m.typed_key?(n.to_s))
      read_attribute(n)
    end

    # updated_at as stored, fraction included (read_attribute shows it to
    # the second).
    def updated_at_raw
      info = @info
      info.updated_at ? read_slot(info.slot("updated_at")) : nil
    end

    def cache_key_with_version
      v = cache_version
      v.nil? ? cache_key : cache_key + "-" + v
    end

    # ---- dirty tracking ------------------------------------------------------------

    def changed?
      rusp_detect_inplace_changes if persisted? && !ATTR_SPECS.empty?
      c = @changed
      !c.nil? && !c.empty?
    end
    alias has_changes_to_save? changed?

    def changed
      rusp_detect_inplace_changes if persisted? && !ATTR_SPECS.empty?
      c = @changed
      c.nil? ? [""].first(0) : c.dup
    end
    alias changed_attribute_names_to_save changed

    # { "title" => ["old", "new"] }
    def changes
      h = Record.new_table
      c = @changed
      return h if c.nil?
      c.each { |n| h[n] = [rusp_original(n), read_attribute(n)] }
      h
    end
    alias changes_to_save changes

    # The value before the unsaved change of n.
    def rusp_original(n)
      m = @rusp_more
      return m.orig_get(n) if !m.nil? && m.orig_key?(n)
      o = @original
      o.nil? ? nil : o[n]
    end

    # { "title" => "old" }
    def changed_attributes
      h = Record.new_table
      c = @changed
      return h if c.nil?
      c.each { |n| h[n] = rusp_original(n) }
      h
    end

    # attribute_changed?(:title) / attribute_changed?(:title, from: "a", to: "b")
    # attribute_changed?(n) without its from:/to: (the insert's own test).
    #: (String) -> bool
    def rusp_changed?(n)
      c = @changed
      !c.nil? && c.include?(n)
    end

    # read_attribute(n).nil?, reading the slot itself when nothing typed
    # stands in for it (no time conversion for display).
    #: (String) -> bool
    def rusp_unset?(n)
      s = @info.slot(n)
      m = @rusp_more
      return read_slot(s).nil? if s >= 0 && (m.nil? || !m.typed_key?(n))
      read_attribute(n).nil?
    end

    def attribute_changed?(n, from: :rusp_any, to: :rusp_any)
      k = n.to_s
      c = @changed
      return false if c.nil? || !c.include?(k)
      return false if from != :rusp_any && rusp_original(k) != from
      return false if to != :rusp_any && read_attribute(k) != to
      true
    end
    alias will_save_change_to_attribute? attribute_changed?

    def attribute_was(n)
      k = n.to_s
      c = @changed
      !c.nil? && c.include?(k) ? rusp_original(k) : read_attribute(k)
    end

    def attribute_change(n)
      k = n.to_s
      attribute_changed?(k) ? [rusp_original(k), read_attribute(k)] : nil
    end
    alias attribute_change_to_be_saved attribute_change

    # What the last save wrote: { "title" => ["old", "new"] }
    def previous_changes
      p = rusp_prev
      return p if p
      p = Record.new_table
      @previous_changes = p
      p
    end
    alias saved_changes previous_changes

    def saved_changes?
      return true unless @prev_flat.nil? # (kept only when the save changed something)
      p = @previous_changes
      !p.nil? && !p.empty?
    end

    # What a save wrote is kept flat (rusp_keep_previous): the name, old
    # and new value of each change in turn. The Hash of pairs is made on
    # first use, not on every save.
    #: () -> Hash[String, untyped]?
    def rusp_prev
      p = @previous_changes
      return p if p
      f = @prev_flat
      return nil if f.nil?
      h = Record.new_table
      i = 0
      n = f.size
      while i < n
        h[f[i].to_s] = [f[i + 1], f[i + 2]]
        i += 3
      end
      @previous_changes = h
      @prev_flat = nil
      h
    end

    # Keeps what this save changed (see rusp_prev), before the change list goes.
    def rusp_keep_previous
      @previous_changes = nil
      @prev_flat = nil
      c0 = @changed
      return if c0.nil? || c0.empty?
      c = changed_list # (the same Array, typed non-nil: an index loop, not the generic iterator)
      f = [] #: Array[untyped]
      i = 0
      k = c.size
      while i < k
        n = c[i]
        f << n
        f << rusp_original(n)
        f << read_attribute(n)
        i += 1
      end
      @prev_flat = f
    end

    def saved_change_to_attribute?(n, from: :rusp_any, to: :rusp_any)
      p = rusp_prev
      return false if p.nil? || !p.key?(n.to_s)
      ch = p[n.to_s]
      return false if from != :rusp_any && ch[0] != from
      return false if to != :rusp_any && ch[1] != to
      true
    end
    alias attribute_previously_changed? saved_change_to_attribute?

    def saved_change_to_attribute(n)
      p = rusp_prev
      p.nil? ? nil : p[n.to_s]
    end
    alias attribute_previous_change saved_change_to_attribute

    def attribute_before_last_save(n)
      p = rusp_prev
      c = p.nil? ? nil : p[n.to_s]
      c ? c[0] : read_attribute(n.to_s)
    end
    alias attribute_previously_was attribute_before_last_save

    def restore_attributes(names = nil)
      c = @changed
      if c
        o = original_table
        list = names.nil? ? c.dup : names.map(&:to_s)
        list.each do |n|
          next unless c.include?(n)
          if rusp_typed_attr?(n)
            rusp_restore_typed(n)
          else
            restore_value(n, o[n])
          end
          c.delete(n)
          o.delete(n)
        end
      end
      self
    end

    def clear_attribute_changes(names)
      c = @changed
      return if c.nil?
      names.each do |x|
        n = x.to_s
        c.delete(n)
        original_table.delete(n)
      end
    end

    def clear_changes_information
      @changed = nil
      @original = nil
      @previous_changes = nil
      @prev_flat = nil
    end

    def changes_applied
      rusp_keep_previous
      @changed = nil
      @original = nil
    end

    # Puts a value back without tracking it as a change.
    def restore_value(n, v)
      s = @info.slot(n)
      if s >= 0
        slot_set(s, v)
      else
        extra_table[n] = v
      end
    end

    # Sets a value as loaded from the database (no dirty tracking, no cast).
    def set_loaded_value(n, v)
      s = @info.slot(n)
      if s >= 0
        slot_set(s, v)
        @mask |= @info.bit(s)
      else
        extra_table[n] = v
      end
    end

    # Same class and id (or the same object, for new records).
    def ==(other)
      return true if equal?(other)
      other.is_a?(Record) && other.class == self.class && !id.nil? && other.id == id
    end

    def eql?(other)
      self == other
    end

    def hash
      i = id
      return object_id.hash if i.nil?
      (self.class.name.to_s + "#" + i.to_s).hash
    end

    def <=>(other)
      a = id
      b = other.id
      return 0 if a == b
      return -1 if a.nil?
      return 1 if b.nil?
      a.to_s.to_i <=> b.to_s.to_i
    end

    # ---- persistence ---------------------------------------------------------------

    # Validations, then before_* callbacks, the INSERT/UPDATE, counter
    # caches and touches, after_* callbacks -- all in one transaction, so
    # an exception in an after_save undoes the write (and re-raises). A
    # before_* callback halts the save with `throw :abort`.
    def save(validate: true, context: nil, touch: true, **_o)
      raise ReadOnlyRecord, "#{self.class.name} is marked as readonly" if readonly?
      creating = new_record?
      return false if validate && !valid?(context.nil? ? (creating ? "create" : "update") : context.to_s)
      take_snapshot
      ok = false
      rusp_set_flag(F_NO_TOUCH, !touch)
      begin
        if rusp_lone_write? && !DB.lone_write_batched?
          # one statement: its own transaction (see Record.lone_writes?)
          ok = create_or_update(creating)
        else
          Rusp.transaction do
            ok = create_or_update(creating)
            raise Rollback unless ok
          end
        end
      rescue StandardError
        restore_snapshot(creating)
        run_callbacks("after_rollback", creating ? "create" : "update")
        raise
      end
      unless ok
        restore_snapshot(creating)
        return false
      end
      @snapshot = nil
      rusp_set_flag(F_PREVIOUSLY_NEW, creating)
      DB.after_commit(self, creating ? "create" : "update")
      true
    end

    def save!(validate: true, context: nil, touch: true, **_o)
      raise RecordInvalid.new(self) if validate && !valid?(context.nil? ? (new_record? ? "create" : "update") : context.to_s)
      raise RecordNotSaved.new("Failed to save the record", self) unless save(validate: false, touch: touch)
      true
    end

    def update(attrs = nil, **kw)
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
      save
    end
    alias update_attributes update

    def update!(attrs = nil, **kw)
      assign_attributes(attrs) unless attrs.nil?
      assign_attributes(kw) unless kw.empty?
      save!
    end

    # Saves one attribute, skipping validations (callbacks still run).
    def update_attribute(name, value)
      write_attribute(name.to_s, value)
      save(validate: false)
    end

    def update_attribute!(name, value)
      write_attribute(name.to_s, value)
      save!(validate: false)
    end

    # Writes columns straight to the database: no validations, callbacks
    # or updated_at.
    def update_columns(attrs = nil, **kw)
      raise Error, "can't update a new record" if new_record?
      raise ReadOnlyRecord, "#{self.class.name} is marked as readonly" if readonly?
      pairs = Record.new_table
      attrs.each { |k, v| pairs[Record.resolve_alias(self.class, k.to_s)] = v } unless attrs.nil?
      kw.each { |k, v| pairs[Record.resolve_alias(self.class, k.to_s)] = v }
      return true if pairs.empty?
      names = [""]
      names.clear
      vals = []
      pairs.each do |k, v|
        write_attribute(k, v)
        names << k
        vals << db_value(k)
        c = @changed
        c.delete(k) if c
        o = @original
        o.delete(k) if o
      end
      DB.execute("UPDATE " + self.class.quoted_table + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ") + " WHERE " + self.class.quoted_table + ".\"id\" = ?", vals + [id])
      true
    end

    def update_column(name, value)
      h = Record.new_table
      h[name.to_s] = value
      update_columns(h)
    end

    # post.increment!(:views) / increment!(:views, 5, touch: true): an atomic
    # UPDATE ... SET views = views + 5 (no validations or callbacks).
    def increment!(attr, by = 1, touch: nil)
      n = Record.resolve_alias(self.class, attr.to_s)
      step = Record.rusp_counter_by(by)
      Record.apply_counters(self.class, id, Record.rusp_counter_step(n, step), touch)
      set_loaded_value(n, read_attribute(n).to_i + step)
      c = @changed
      c.delete(n) if c
      if touch && self.class.table_info.updated_at
        set_loaded_value("updated_at", Record.now_for(self.class.table_info, "updated_at"))
      end
      self
    end

    def decrement!(attr, by = 1, touch: nil)
      increment!(attr, -by.to_i, touch: touch)
    end

    def increment(attr, by = 1)
      write_attribute(attr.to_s, read_attribute(attr.to_s).to_i + by.to_i)
      self
    end

    def decrement(attr, by = 1)
      increment(attr, -by.to_i)
    end

    def toggle(attr)
      write_attribute(attr.to_s, !Record.truthy?(read_attribute(attr.to_s)))
      self
    end

    # Flips a boolean and saves it, skipping validations.
    def toggle!(attr)
      toggle(attr)
      save(validate: false)
    end

    # Sets updated_at (and any given timestamp columns) to now without
    # validations or save callbacks; runs after_touch and touches the
    # belongs_to parents declared with touch: true.
    def touch(*cols, time: nil)
      raise Error, "cannot touch on a new or destroyed record object" if new_record? || destroyed?
      now = time.nil? ? Record.now(self.class.table_info.usec_stamps?) : Record.to_db(time)
      names = [""]
      names.clear
      names << "updated_at" if self.class.table_info.updated_at
      cols.each { |c| names << Record.resolve_alias(self.class, c.to_s) }
      return false if names.empty?
      names.each do |c|
        set_loaded_value(c, now)
        ch = @changed
        ch.delete(c) if ch
      end
      Rusp.transaction do
        DB.execute("UPDATE " + self.class.quoted_table + " SET " + names.map { |c| DB.quote_name(c) + " = ?" }.join(", ") + " WHERE " + self.class.quoted_table + ".\"id\" = ?",
                   names.map { now } + [id])
        touch_parents
        run_callbacks("after_touch", "touch")
      end
      true
    end

    def destroy
      raise ReadOnlyRecord, "#{self.class.name} is marked as readonly" if readonly?
      ok = false
      begin
        if rusp_lone_write? && Record.lone_destroys?(self.class) && !DB.lone_write_batched?
          ok = destroy_row
        else
          Rusp.transaction do
            ok = destroy_row
            raise Rollback unless ok
          end
        end
      rescue StandardError
        @destroyed = false
        run_callbacks("after_rollback", "destroy")
        raise
      end
      return false unless ok
      rusp_set_flag(F_FROZEN, true)
      DB.after_commit(self, "destroy")
      self
    end

    def destroy!
      raise RecordNotDestroyed.new("Failed to destroy #{self.class.name} with id=#{id}", self) if destroy == false
      self
    end

    # DELETE without callbacks or dependents.
    def delete
      raise ReadOnlyRecord, "#{self.class.name} is marked as readonly" if readonly?
      DB.execute("DELETE FROM " + self.class.quoted_table + " WHERE " + self.class.quoted_table + ".\"id\" = ?", [id]) if persisted?
      @destroyed = true
      rusp_set_flag(F_FROZEN, true)
      self
    end

    def reload(**_o)
      found = self.class.unscoped.where(id: id).limit(1).to_a
      raise RecordNotFound, "Couldn't find #{self.class.name} with 'id'=#{id}" if found.empty?
      copy_row_from(found[0])
      m = @rusp_more
      unless m.nil?
        m.typed_clear
        m.orig_clear
      end
      rusp_deserialize(false) unless ATTR_SPECS.empty?
      self
    end


    # SQLite takes the write lock when a transaction begins (BEGIN
    # IMMEDIATE), so lock! is a reload inside it (no SELECT ... FOR UPDATE).
    # PostgreSQL and MySQL reload with SELECT ... FOR UPDATE (or the clause
    # given: lock!("FOR SHARE")).
    def lock!(lock = true)
      return self unless persisted?
      return reload if DB.kind == 0
      found = self.class.unscoped.where(id: id).limit(1).lock(lock).to_a
      raise RecordNotFound, "Couldn't find #{self.class.name} with 'id'=#{id}" if found.empty?
      copy_row_from(found[0])
      m = @rusp_more
      unless m.nil?
        m.typed_clear
        m.orig_clear
      end
      rusp_deserialize(false) unless ATTR_SPECS.empty?
      self
    end

    # with_lock { ... }: a transaction that reloads the record first.
    def with_lock(*_a, requires_new: false)
      Rusp.transaction(requires_new: requires_new) do
        lock!
        yield
      end
    end

    # The same row as another class (STI): post.becomes(Article).
    def becomes(klass)
      r = klass.rusp_blank(klass.table_info)
      r.rusp_take_state(self)
      r
    end

    # becomes, and sets the type column to the new class's name.
    def becomes!(klass)
      r = becomes(klass)
      r.write_attribute(klass.inheritance_column, klass.sti_name)
      r
    end

    def rusp_take_state(other)
      oi = other.table_info
      oi.names.each_with_index do |k, i|
        next unless other.slot_present?(i)
        s = @info.slot(k)
        if s >= 0
          slot_set(s, other.read_slot(i))
          @mask |= @info.bit(s)
        end
      end
      oe = other.extra_or_nil
      oe.each { |k, v| extra_table[k] = v } unless oe.nil?
      om = other.rusp_more_or_nil
      om.typed_names.each { |k| rusp_more.typed_set(k, om.typed_get(k)) } unless om.nil?
      @persisted = !other.new_record?
      @destroyed = other.destroyed?
      @errors = other.errors
      oc = other.changed
      oc.each do |n|
        changed_list << n
        oo = other.original_or_nil
        original_table[n] = oo[n] if !oo.nil? && oo.key?(n)
      end
    end

    #: () -> Hash[String, untyped]?
    def extra_or_nil; @extra; end
    #: () -> Hash[String, untyped]?
    def original_or_nil; @original; end
    #: () -> Rusp::RecordMore?
    def rusp_more_or_nil
      @rusp_more
    end

    # A new record with this one's attributes (no id; the timestamps are kept).
    def dup
      r = self.class.new
      @info.columns.each do |c|
        next if c == "id"
        s = @info.slot(c)
        next unless s >= 0 && slot_present?(s)
        if rusp_typed_attr?(c)
          r.write_attribute(c, read_attribute(c))
        else
          r.write_slot(s, c, read_slot(s))
        end
      end
      r
    end

    # The same record, as another object (same id, persisted).
    def clone
      r = self.class.rusp_blank(@info)
      r.rusp_take_state(self)
      r
    end

    # The record was saved in a transaction that rolled back.
    def rusp_rolled_back(kind)
      if kind == "create"
        @persisted = false
        set_loaded_value("id", nil)
      elsif kind == "destroy"
        @destroyed = false
        rusp_set_flag(F_FROZEN, false)
      end
      run_callbacks("after_rollback", kind)
    end

    # Takes another record's loaded values (reload).
    def copy_row_from(other)
      copy_slots_from(other)
      @mask = other.loaded_mask
      @extra = nil
      @persisted = true
      @changed = nil
      @original = nil
      clear_assoc_cache
    end

    # The other record's slot values (same model) into this one's.
    def copy_slots_from(other)
      i = 0
      n = @info.slot_count
      while i < n
        slot_set(i, other.read_slot(i))
        i += 1
      end
    end

    #: () -> Array[untyped]
    def slot_values
      out = []
      i = 0
      n = @info.slot_count
      while i < n
        out << read_slot(i)
        i += 1
      end
      out
    end

    def restore_slot_values(list)
      i = 0
      while i < list.size
        slot_set(i, list[i])
        i += 1
      end
    end

    # Removes and answers a non-column value (an alias a query added).
    def take_extra(n)
      e = @extra
      e.nil? ? nil : e.delete(n)
    end
    def loaded_mask; @mask; end

    # Marks a record loaded by a readonly / strict_loading relation.
    def rusp_flags(readonly, strict)
      rusp_set_flag(F_READONLY, true) if readonly
      rusp_set_flag(F_STRICT, true) if strict
    end

    def serializable_hash(only: nil, except: nil, include: nil, methods: nil)
      h = as_json(only: only, except: except, include: include)
      Record.names_of(methods).each { |m| h[m] = rusp_call(m) } unless methods.nil?
      h
    end

    def as_json(only: nil, except: nil, include: nil, methods: nil, **_o)
      h = Record.new_table
      attributes.each do |k, v|
        next if only && !Record.names_of(only).include?(k)
        next if except && Record.names_of(except).include?(k)
        next if k.end_with?("_digest")
        s = @info.slot(k)
        h[k] = @info.time_at?(s) ? Record.json_time(read_slot(s)) : v
      end
      unless ENUMS.empty?
        chain = Record.chain(self.class)
        ENUMS.each do |e|
          h[e.attr] = e.label_for(read_attribute(e.attr)) if chain.include?(e.owner) && h.key?(e.attr)
        end
      end
      include_json(h, include) unless include.nil?
      Record.names_of(methods).each { |m| h[m] = rusp_call(m) } unless methods.nil?
      h
    end

    # An attribute's value as JSON shows it: a datetime column in ISO 8601
    # with milliseconds (as as_json), else `value`, what its reader
    # returned. Jbuilder's extract! reads attributes through it. (Not
    # rusp_json_attribute(n), the resources' reader above: one name with two
    # arities is one method in Ruby, the later one.)
    def rusp_json_attribute_value(name, value)
      s = @info.slot(name)
      return value if s < 0 || !@info.time_at?(s)
      Record.json_time(read_slot(s))
    end

    # #<Post id: 1, title: "Hello", created_at: "2026-12-29 22:41:32.368044000 +0000">,
    # each attribute as the console shows it: a time to the nanosecond
    # with its zone, a String past 50 characters cut with "...".
    def inspect
      info = @info
      parts = attributes.map do |k, v|
        sl = info.slot(k)
        if !v.nil? && sl >= 0 && info.time_at?(sl)
          k + ": " + Record.inspect_time(read_slot(sl))
        elsif v.is_a?(String) && v.length > 50
          k + ": " + (v[0, 50].to_s + "...").inspect
        else
          k + ": " + v.inspect
        end
      end
      "#<#{self.class.name} " + parts.join(", ") + ">"
    end

    # A stored time as inspect shows it: "2026-12-29 22:41:32.368044000 +0000".
    def self.inspect_time(raw)
      s = raw.to_s
      return s.inspect unless Record.db_time?(s) # (db_time?: digits after the ".", nothing else)
      frac = s.bytesize > 20 ? s.byteslice(20, 9).to_s : ""
      "\"" + s.byteslice(0, 10).to_s + " " + s.byteslice(11, 8).to_s + "." + frac + "000000000".byteslice(0, 9 - frac.bytesize).to_s + " +0000\""
    end

    # ---- internals ---------------------------------------------------------------

    def take_snapshot
      @snapshot = slot_values
      @snap_mask = @mask
      e = @extra
      @snap_extra = e.nil? ? nil : e.dup
      c = @changed
      @snap_changed = c.nil? ? nil : c.dup
      o = @original
      @snap_original = o.nil? ? nil : o.dup
    end

    def restore_snapshot(creating)
      s = @snapshot
      if s
        restore_slot_values(s)
        @mask = @snap_mask
        @extra = @snap_extra
        @changed = @snap_changed
        @original = @snap_original
      end
      @persisted = false if creating
      @snapshot = nil
    end

    # A save (or destroy) of this record is one INSERT/UPDATE/DELETE and
    # nothing else: no transaction is open, the model has no callbacks, no
    # counter caches or touches to write, no associated records to save
    # with it. It then runs without BEGIN IMMEDIATE ... COMMIT, as the
    # statement's own transaction: the same atomicity, and SQLite's write
    # lock is held for the statement alone instead of across the Ruby code
    # between BEGIN and COMMIT (the re-read of an inserted row runs after
    # it, under a read lock), so concurrent writers from other workers wait
    # less. A parent it holds (belongs_to, loaded by the presence
    # validation or assigned) is saved with it only when it is new: a
    # persisted one leaves it a lone write. (Every CRUD create and update
    # of an article with its author had run in a transaction: BEGIN
    # IMMEDIATE and COMMIT around the INSERT, the lock held across the
    # read-back and the Ruby between.)
    def rusp_lone_write?
      DB.transaction_depth == 0 && pending_names_or_nil.nil? && Record.lone_writes?(self.class) && (@assoc1_name.nil? || rusp_parents_saved?)
    end

    # Every belongs_to parent this record holds is already saved (on a
    # model of lone writes, which has no autosave, nothing else of them is
    # written with it).
    def rusp_parents_saved?
      Record.associations_of(self.class).each do |a|
        next unless a.kind == "belongs_to" && association_cached?(a.name)
        p = Record.as_record(assoc_cached_value(a.name))
        return false if !p.nil? && p.new_record?
      end
      true
    end

    LONE_WRITES = { "" => true }
    LONE_WRITES.clear
    LONE_DESTROYS = { "" => true }
    LONE_DESTROYS.clear

    # The model's saves write one row and nothing else.
    def self.lone_writes?(klass)
      k = klass.name.to_s
      v = LONE_WRITES[k]
      return v unless v.nil?
      ok = Record.no_callbacks?(klass)
      Record.associations_of(klass).each do |a|
        ok = false if a.kind == "belongs_to" && (!a.counter_cache.empty? || a.touch || a.autosave)
        ok = false if a.nested || a.autosave
      end
      LONE_WRITES[k] = ok
      ok
    end

    # ... and so do its destroys (no dependents, join rows or parents to touch).
    def self.lone_destroys?(klass)
      k = klass.name.to_s
      v = LONE_DESTROYS[k]
      return v unless v.nil?
      ok = Record.lone_writes?(klass)
      Record.associations_of(klass).each do |a|
        ok = false if a.kind == "habtm" || !a.dependent.empty?
      end
      LONE_DESTROYS[k] = ok
      ok
    end

    def create_or_update(creating)
      kind = creating ? "create" : "update"
      rusp_autosave_parents
      rusp_detect_inplace_changes if !creating && !ATTR_SPECS.empty?
      rusp_callback_chain("save", kind) do
        rusp_callback_chain(kind, kind) do
          if creating
            rusp_secure_tokens("create") unless SECURE_TOKENS.empty?
            insert_row
          else
            update_row
          end
          rusp_keep_previous
          @changed = nil
          @original = nil
          after_write_associations(creating)
          true
        end
      end
    end

    def insert_row
      info = @info
      now = Record.now(info.usec_stamps?)
      if !rusp_flag?(F_NO_TOUCH)
        write_attribute("updated_at", now) if info.updated_at && rusp_unset?("updated_at")
        write_attribute("created_at", now) if info.created_at && rusp_unset?("created_at")
      end
      write_attribute("lock_version", 0) if info.lock && rusp_unset?("lock_version")
      gen = info.generated
      # every column (each holds its value or its default): one statement
      # per model, whatever was set; one whose default is an expression only when assigned
      names = info.columns.select { |c| c != "id" && !gen.include?(c) && (rusp_changed?(c) || !info.expr_default?(c)) }
      names << "id" if rusp_changed?("id") && !read_attribute("id").nil?
      # One statement: the row comes back from the INSERT (RETURNING) with
      # what the database filled in -- the id, expression defaults, generated columns.
      # MySQL has no RETURNING: the id is last_insert_id, and the row is read
      # back only when the database computes values the record lacks.
      found = false
      if DB.kind != 2
        found = rusp_read_back(info, info.insert_returning_sql(self.class.quoted_table, names), names.map { |c| db_value(c) }, true)
      else
        if names.empty?
          DB.execute("INSERT INTO " + self.class.quoted_table + " DEFAULT VALUES")
        else
          DB.write(info.insert_sql(self.class.quoted_table, names), names.map { |c| db_value(c) })
        end
        new_id = DB.last_insert_row_id
        if info.db_computed?
          found = rusp_read_back(info, info.find_sql, [new_id], false)
        else
          unless attribute_changed?("id")
            slot_set(info.id_slot, new_id)
            @mask |= info.bit(info.id_slot)
            changed_list << "id"
          end
        end
      end
      if found
        rusp_deserialize(true) unless ATTR_SPECS.empty?
        changed_list << "id" unless attribute_changed?("id")
      end
      @persisted = true
    end

    # Reads the row a write made (INSERT ... RETURNING, or a SELECT of it
    # when `written` is false) straight into this record's slots. The
    # change list stays (previous_changes), and the slots it filled join
    # those already loaded or assigned. False when no row came back.
    #: (Rusp::TableInfo, String, Array[untyped], bool) -> bool
    def rusp_read_back(info, sql, binds, written)
      got = false
      if written
        DB.write_rows(sql, binds) { |st| got = rusp_read_first(st, info) }
      else
        DB.query(sql, binds) { |st| got = rusp_read_first(st, info) }
      end
      got
    end

    # The first row of `st` into the slots (the statement is stepped to
    # its end: a write is done once it is).
    #: (Rusp::SQLite::Statement, Rusp::TableInfo) -> bool
    def rusp_read_first(st, info)
      map = info.load_map(st)
      mask = 0
      map.each { |s| mask |= info.bit(s) if s >= 0 }
      got = false
      while st.step
        next if got
        had = @mask
        rusp_fill(st, map, 0, mask, info)
        @mask |= had
        got = true
      end
      got
    end

    def update_row
      info = @info
      gen = info.generated
      names = info.columns.select { |c| c != "id" && c != "lock_version" && attribute_changed?(c) && !gen.include?(c) }
      unless READONLY_ATTRS.empty?
        names = names.reject { |c| Record.readonly_attribute?(self.class, c) }
      end
      return if names.empty?
      if info.updated_at && !attribute_changed?("updated_at") && !rusp_flag?(F_NO_TOUCH)
        write_attribute("updated_at", Record.now_for(info, "updated_at"))
        names << "updated_at"
      end
      vals = names.map { |c| db_value(c) }
      sql = info.update_sql(self.class.quoted_table, names)
      if info.lock
        # Optimistic locking: the row must still have the version this
        # record was read with (or the one assigned, as a form sends it).
        expected = read_attribute("lock_version").to_i
        sql += ", \"lock_version\" = ? WHERE " + self.class.quoted_table + ".\"id\" = ? AND \"lock_version\" = ?"
        DB.execute(sql, vals + [expected + 1, id, expected])
        raise StaleObjectError.new("Attempted to update a stale object: #{self.class.name}.", self, "update") if DB.changes == 0
        unless attribute_changed?("lock_version")
          original_table["lock_version"] = expected
          changed_list << "lock_version"
        end
        set_loaded_value("lock_version", expected + 1)
      else
        vals << id
        DB.write(sql + " WHERE " + self.class.quoted_table + ".\"id\" = ?", vals)
      end
      gen.each { |g| reload_generated(g) } unless gen.empty?
    end

    # A stored generated column after an update.
    def reload_generated(col)
      set_loaded_value(col, DB.value("SELECT " + DB.quote_name(col) + " FROM " + self.class.quoted_table + " WHERE " + self.class.quoted_table + ".\"id\" = ?", [id]))
    end

    def destroy_row
      rusp_callback_chain("destroy", "destroy") do
        if !destroy_dependents
          false
        else
          info = @info
          if info.lock
            DB.execute("DELETE FROM " + self.class.quoted_table + " WHERE " + self.class.quoted_table + ".\"id\" = ? AND \"lock_version\" = ?", [id, read_attribute("lock_version").to_i])
            raise StaleObjectError.new("Attempted to destroy a stale object: #{self.class.name}.", self, "destroy") if DB.changes == 0
          else
            DB.write(info.delete_sql(self.class.quoted_table), [id])
          end
          @destroyed = true
          after_destroy_associations
          true
        end
      end
    end

    # The class names a model inherits callbacks, validations and
    # associations from (["Post", "ApplicationRecord", "Rusp::Record", ...]),
    # computed once per class.
    #: (untyped) -> Array[String]
    def self.chain(klass)
      key = klass.name.to_s
      cached = CHAINS[key]
      return cached if cached
      out = [""]
      out.clear
      c = klass
      while c
        out << c.name.to_s
        c = c.superclass
      end
      CHAINS[key] = out
      out
    end

    # Model classes by name. `rusp build` writes the registry as literal
    # assignments (Rusp::MODEL_CLASSES["Post"] = Post), so polymorphic
    # associations and lazily resolved class names need no const_get.
    #: (untyped) -> singleton(Rusp::Record)
    def self.model_class(n)
      k = MODEL_CLASSES[n.to_s]
      raise Error, "unknown model #{n} (is it in app/models? run rusp build)" if k.nil?
      k
    end

    # A datetime as shown (readers, read_attribute, views): to the second,
    # as a Time prints. The stored value keeps its fraction (cache_version,
    # ordering, JSON's milliseconds). A value with no fraction is returned
    # as it is.
    def self.display_time(v)
      return v unless v.is_a?(String) && v.bytesize > 19 && v.getbyte(19) == 46
      v.byteslice(0, 19).to_s
    end

    # The automatic timestamps (created_at, updated_at, touch), UTC, to the
    # microsecond when the column keeps them: two saves within one second
    # still give the record two cache versions (fragment keys, ETags).
    def self.now(usec = true)
      usec ? Time.now.utc.strftime("%Y-%m-%d %H:%M:%S.%6N") : Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    end

    # The automatic timestamp for column `col` of a table: to the
    # microsecond when the column keeps them (see TableInfo#usec?).
    #: (Rusp::TableInfo, String) -> String
    def self.now_for(info, col)
      Record.now(info.usec?(col))
    end

    def self.to_db(v)
      if v == true then 1
      elsif v == false then 0
      elsif v.is_a?(Symbol) then v.to_s
      elsif v.is_a?(Time) then v.utc.strftime("%Y-%m-%d %H:%M:%S")
      elsif v.is_a?(Record) then v.id
      else v
      end
    end

    # A value as the column of type `t` (from PRAGMA table_info) holds it.
    # An optional sign and ASCII digits, as /\A[+-]?\d+\z/ (bytes, not the
    # regexp VM, on every assignment of a form's or a JSON body's number).
    #: (String) -> bool
    def self.int_text?(s)
      n = s.bytesize
      i = 0
      c = s.getbyte(0).to_i
      i = 1 if c == 43 || c == 45
      return false if i >= n
      while i < n
        c = s.getbyte(i).to_i
        return false if c < 48 || c > 57
        i += 1
      end
      true
    end

    def self.cast(t, v)
      return v if v.nil?
      case t
      when "INTEGER"
        if v.is_a?(String)
          s = v.strip
          return nil if s.empty?
          return s.to_i if Record.int_text?(s)
        elsif v == true
          return 1
        elsif v == false
          return 0
        elsif v.is_a?(Float)
          return v.to_i if v == v.floor
        end
        v
      when "REAL"
        if v.is_a?(String)
          s = v.strip
          return nil if s.empty?
          return s.to_f if s.match?(/\A[+-]?(\d+\.?\d*|\.\d+)([eE][+-]?\d+)?\z/)
        elsif v.is_a?(Integer)
          return v.to_f
        end
        v
      when "BOOLEAN"
        return nil if v.is_a?(String) && v.strip.empty?
        Record.truthy?(v)
      else
        v.is_a?(Symbol) ? v.to_s : (v.is_a?(Time) ? Record.to_db(v) : v)
      end
    end
  end

  NO_STI = [""]
  NO_STI.clear
  ABSTRACT_CLASSES = [""]
  ABSTRACT_CLASSES.clear
  DEFAULT_SCOPES = [[""]]
  DEFAULT_SCOPES.clear
  READONLY_ATTRS = [""]
  READONLY_ATTRS.clear
  STRICT_CLASSES = [""]
  STRICT_CLASSES.clear

  # What a record needs only sometimes (kept off the record itself, so a
  # row read from the database stays small): the stored text of its
  # serialized attributes, the values as assigned before the column's cast,
  # the records built through its associations, the validation context.
  class RecordMore
    # (each table is made by its own object on first use and never
    # replaced: a typed Array or Hash assigned across objects can be copied
    # by Spinel. Made on first use: a save sets a flag and the validation
    # context here, and needs none of them.)
    attr_accessor :validation_context, :flags

    # @rbs @typed: Hash[String, Rusp::AttrBox]?
    # @rbs @typed_orig: Hash[String, Rusp::AttrBox]?
    # @rbs @bct: Hash[String, untyped]?
    # @rbs @pend_names: Array[String]?
    # @rbs @pend_recs: Array[Rusp::Record]?

    def initialize
      @flags = 0
      @typed = nil
      @typed_orig = nil
      @bct = nil
      @pend_names = nil
      @pend_recs = nil
      @validation_context = nil
    end

    #: () -> Hash[String, untyped]
    def bct
      t = @bct
      return t unless t.nil?
      t = Record.new_table
      @bct = t
      t
    end

    #: () -> Array[String]
    def pend_names
      l = @pend_names
      return l unless l.nil?
      l = [""]
      l.clear
      @pend_names = l
      l
    end

    #: () -> Array[Rusp::Record]
    def pend_recs
      l = @pend_recs
      return l unless l.nil?
      l = Record.record_list
      @pend_recs = l
      l
    end

    #: () -> Hash[String, Rusp::AttrBox]
    def typed_table
      t = @typed
      return t unless t.nil?
      t = RecordMore.box_table
      @typed = t
      t
    end

    #: () -> Hash[String, Rusp::AttrBox]
    def orig_table
      t = @typed_orig
      return t unless t.nil?
      t = RecordMore.box_table
      @typed_orig = t
      t
    end
  end

  # One typed attribute value (values of any class, held in one-class
  # tables so no store is ever converted).
  class AttrBox
    attr_accessor :value
    def initialize(v)
      @value = v
    end
  end

  class RecordMore
    #: () -> Hash[String, Rusp::AttrBox]
    def self.box_table
      h = { "" => AttrBox.new(nil) }
      h.delete("")
      h
    end

    def typed_key?(n); t = @typed; !t.nil? && t.key?(n); end
    def typed_get(n); t = @typed; return nil if t.nil?; b = t[n]; b.is_a?(AttrBox) ? b.value : nil; end # (is_a?: no other class's #value a candidate)
    def typed_set(n, v); typed_table[n] = AttrBox.new(v); v; end
    def typed_clear; t = @typed; t.clear unless t.nil?; end
    def typed_empty?; t = @typed; t.nil? || t.empty?; end
    def typed_names; typed_table.keys; end
    def orig_key?(n); t = @typed_orig; !t.nil? && t.key?(n); end
    def orig_get(n); t = @typed_orig; return nil if t.nil?; b = t[n]; b.is_a?(AttrBox) ? b.value : nil; end
    def orig_set(n, v); orig_table[n] = AttrBox.new(v); v; end
    def orig_delete(n); t = @typed_orig; t.delete(n) unless t.nil?; nil; end
    def orig_clear; t = @typed_orig; t.clear unless t.nil?; end
  end

  # A column, as Post.columns_hash describes it.
  class Column
    attr_reader :name, :sql_type, :null, :default
    def initialize(name, sql_type, null, default, primary)
      @name = name
      @sql_type = sql_type
      @null = null
      @default = default
      @primary = primary
    end

    def type
      case @sql_type.upcase
      when "INTEGER" then :integer
      when "REAL" then :float
      when "BOOLEAN" then :boolean
      when "BLOB" then :binary
      else :string
      end
    end

    def primary?; @primary; end
  end

  # Post.model_name: the names derived from a class (singular, plural,
  # param_key, route_key, i18n_key, ...).
  class ModelName
    attr_reader :name, :singular, :plural, :element, :collection, :param_key, :route_key, :singular_route_key, :i18n_key

    def initialize(klass)
      @klass = klass
      @name = klass.name.to_s
      u = Record.underscore(@name)
      @element = u.split("/").last.to_s
      @singular = u.tr("/", "_")
      @plural = Inflect.pluralize(@singular)
      @collection = Inflect.pluralize(u)
      @param_key = @singular
      @route_key = @plural
      @singular_route_key = @singular
      @i18n_key = u
    end

    def human(**_o)
      Record.human_name_of(@klass)
    end

    def cache_key_base
      @collection
    end

  end

  # What insert_all/upsert_all (and connection.exec_query) answer:
  # ActiveRecord::Result.
  class Result
    include Enumerable
    attr_reader :columns, :hashes

    def initialize(columns, hashes)
      @columns = columns
      @hashes = hashes
    end

    def self.empty
      Result.new([""].first(0), Rusp::SQLite::Database.row_list)
    end

    def rows
      @hashes.map { |h| @columns.map { |c| h[c] } }
    end

    def to_a; @hashes; end
    def each(&block); @hashes.each(&block); self; end
    def length; @hashes.size; end
    alias size length
    def empty?; @hashes.empty?; end
    def first; @hashes.first; end
  end

  # ActiveRecord::Base.connection: the SQL-level calls app code uses.
  class DatabaseConnection
    # Raw SQL the app wrote: several statements are allowed here, unlike
    # in the queries a Relation builds.
    def execute(sql, binds = [])
      prev = $rusp_sql_multi
      $rusp_sql_multi = true
      begin
        DB.execute(sql, binds)
      ensure
        $rusp_sql_multi = prev
      end
    end

    def exec_query(sql, name = nil, binds = [])
      rows = DB.execute(sql, binds)
      cols = rows.empty? ? [""].first(0) : rows[0].keys
      Result.new(cols, rows)
    end
    alias select_all exec_query

    def select_value(sql, name = nil, binds = [])
      DB.value(sql, binds)
    end

    def select_values(sql, name = nil, binds = [])
      DB.execute(sql, binds).map { |r| r.values.first }
    end

    def select_rows(sql, name = nil, binds = [])
      DB.execute(sql, binds).map { |r| r.values }
    end

    def select_one(sql, name = nil, binds = [])
      DB.execute(sql, binds).first
    end

    def quote(v)
      DB.quote(Record.to_db(v))
    end

    def quote_column_name(n)
      DB.quote_name(n.to_s)
    end
    alias quote_table_name quote_column_name

    def table_exists?(t)
      DB.table_exists?(t.to_s)
    end

    def tables
      DB.table_names
    end

    def columns(t)
      DB.columns(t.to_s)
    end

    def transaction(requires_new: false, **_o, &block)
      Rusp.transaction(requires_new: requires_new, &block)
    end

    def transaction_open?
      DB.in_transaction?
    end

    def adapter_name
      DB.adapter_name
    end
  end

  # has_secure_password lives in rusp/bcrypt (bcrypt digests, with
  # verification of older pbkdf2 ones), in C, required below so the module
  # exists before any model includes it. It replaces an OpenSSL-based
  # version: Spinel's openssl package pulls in the threaded runtime.
end

require_relative "../crypto/bcrypt"

require_relative "callbacks"
require_relative "validations"
require_relative "attributes"
require_relative "relation"
require_relative "associations"
require_relative "migration"
require_relative "search"
require_relative "json"
require_relative "stream"
require_relative "validator"
require_relative "active_record"
require_relative "../support/gzip"
require_relative "../controller/page_cache" # whole-response cache keyed by DB.version

module Rusp
  # The event loop's group-commit hooks (defaults in rusp/server/server.rb).
  def self.write_batch_open?
    DB.batch_open?
  end

  # The event loop ends the read snapshot of its pass (default in
  # lib/rusp.rb; see DB.pass_scoped?).
  def self.read_end
    DB.end_read
  end

  def self.write_batch_commit
    DB.batch_commit
  end

  def self.write_batch_failed?
    DB.batch_take_failed
  end

  # A mailer call's arguments as text (a record as Class/id): what
  # `UserMailer.welcome(user)` records on its message, for
  # assert_enqueued_email_with's args: (tmp/rusp/mailers.rb).
  #: (Array[untyped]) -> String
  def self.mailer_args_key(list)
    list.map { |a| a.is_a?(Record) ? a.class.name.to_s + "/" + a.id.to_s : a.to_s }.join("\u001f")
  end
end
