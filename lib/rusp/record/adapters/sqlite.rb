# Rusp::SQLite -- Rusp's own binding to SQLite's C API.
#
# The database engine is the SQLite amalgamation vendored in
# vendor/sqlite (public domain), compiled once into
# build/sqlite/librusp_sqlite3.a by the `rusp` CLI (cli/build.sh, or the
# first `rusp build`) and linked into every database app with
# `spinel --link`. It is built with SQLITE_THREADSAFE=0 (each worker
# process is single-threaded; multi-loop workers serialize every call with
# Rusp.synchronize), FTS5, WAL with synchronous=NORMAL by default, no
# double-quoted string literals, no memory statistics and no loadable
# extensions.
#
# Why not Spinel's bundled `sqlite3` package (the gem's API):
# * it holds a Mutex (fork tracking), so every database app linked the
#   threaded Spinel runtime, whose per-frame thread bookkeeping cost ~9% of
#   request CPU;
# * it links the system libsqlite3, which on macOS calls Apple's
#   os_signpost logging -- not fork-safe: workers forked from a master
#   that had opened a database crashed in openDatabase;
# * every row came back as a Hash; here the ORM reads typed columns
#   straight off the statement into a record's slots.
#
# Handles (sqlite3 *, sqlite3_stmt *) cross into Ruby as Integers, so they
# can live in ordinary ivars and Hashes (the statement cache).
# Errors from the database, defined as ActiveRecord::StatementInvalid and
# its kinds (the names error pages, logs and `e.class.name` show):
# Rusp::SQLiteError is the same class.
module ActiveRecord
  class StatementInvalid < Rusp::Error
    attr_reader :code
    # The SQLSTATE of a PostgreSQL error ("23505"), the SQL state of a
    # MySQL one, "" for SQLite.
    attr_accessor :sql_state
    # where in the statement SQLite found the error (a statement that does
    # not prepare; -1: unknown)
    attr_accessor :sql_offset
    def initialize(msg = "SQLite error", code = 1)
      super(msg)
      @code = code
      @sql_state = ""
      @sql_offset = -1
    end
  end
end

module Rusp
  SQLiteError = ::ActiveRecord::StatementInvalid
  # A statement SQLite cannot prepare (a syntax error, an unknown table or
  # column; primary result code 1) is a StatementInvalid itself.
  SQLError = ::ActiveRecord::StatementInvalid
  # UNIQUE / NOT NULL / CHECK / FOREIGN KEY violations (SQLITE_CONSTRAINT).
  class ConstraintError < SQLiteError; end
end

# The kinds of constraint violation, by extended result code.
module ActiveRecord
  class RecordNotUnique < Rusp::ConstraintError; end
  class NotNullViolation < Rusp::ConstraintError; end
  class InvalidForeignKey < Rusp::ConstraintError; end
  class CheckViolation < Rusp::ConstraintError; end
end

module Rusp
  RecordNotUnique = ::ActiveRecord::RecordNotUnique
  NotNullViolation = ::ActiveRecord::NotNullViolation
  InvalidForeignKey = ::ActiveRecord::InvalidForeignKey
  CheckViolation = ::ActiveRecord::CheckViolation
  # The database is locked by another connection (SQLITE_BUSY / SQLITE_LOCKED)
  # for longer than the busy timeout.
  class BusyError < SQLiteError; end
  # A database file that cannot be opened (SQLITE_CANTOPEN), or is not one.
  class CantOpenError < SQLiteError; end

  module SQLite
    ffi_lib "rusp_sqlite3"
    ffi_source <<-C
      #include <stdint.h>
      #include <string.h>
      #include <stdlib.h>
      #include <unistd.h>
      /* The parts of sqlite3.h this binding uses, declared here so the
         generated program needs no include path (vendor/sqlite/sqlite3.h
         is the reference). */
      typedef struct sqlite3 sqlite3;
      typedef struct sqlite3_stmt sqlite3_stmt;
      typedef long long rusp_sq_i64;
      extern int sqlite3_open_v2(const char *, sqlite3 **, int, const char *);
      extern int sqlite3_close_v2(sqlite3 *);
      extern int sqlite3_extended_result_codes(sqlite3 *, int);
      extern int sqlite3_busy_timeout(sqlite3 *, int);
      extern int sqlite3_busy_handler(sqlite3 *, int (*)(void *, int), void *);
      extern int sqlite3_exec(sqlite3 *, const char *, int (*)(void *, int, char **, char **), void *, char **);
      extern int sqlite3_prepare_v3(sqlite3 *, const char *, int, unsigned int, sqlite3_stmt **, const char **);
      extern int sqlite3_step(sqlite3_stmt *);
      extern int sqlite3_reset(sqlite3_stmt *);
      extern int sqlite3_clear_bindings(sqlite3_stmt *);
      extern int sqlite3_finalize(sqlite3_stmt *);
      extern int sqlite3_bind_int64(sqlite3_stmt *, int, rusp_sq_i64);
      extern int sqlite3_bind_double(sqlite3_stmt *, int, double);
      extern int sqlite3_bind_text(sqlite3_stmt *, int, const char *, int, void (*)(void *));
      extern int sqlite3_bind_blob(sqlite3_stmt *, int, const void *, int, void (*)(void *));
      extern int sqlite3_bind_null(sqlite3_stmt *, int);
      extern int sqlite3_bind_parameter_count(sqlite3_stmt *);
      extern int sqlite3_column_count(sqlite3_stmt *);
      extern int sqlite3_column_type(sqlite3_stmt *, int);
      extern rusp_sq_i64 sqlite3_column_int64(sqlite3_stmt *, int);
      extern double sqlite3_column_double(sqlite3_stmt *, int);
      extern const unsigned char *sqlite3_column_text(sqlite3_stmt *, int);
      extern const void *sqlite3_column_blob(sqlite3_stmt *, int);
      extern int sqlite3_column_bytes(sqlite3_stmt *, int);
      extern const char *sqlite3_column_name(sqlite3_stmt *, int);
      extern const char *sqlite3_column_decltype(sqlite3_stmt *, int);
      extern int sqlite3_stmt_readonly(sqlite3_stmt *);
      extern int sqlite3_changes(sqlite3 *);
      extern rusp_sq_i64 sqlite3_total_changes64(sqlite3 *);
      extern rusp_sq_i64 sqlite3_last_insert_rowid(sqlite3 *);
      extern int sqlite3_errcode(sqlite3 *);
      extern int sqlite3_extended_errcode(sqlite3 *);
      extern const char *sqlite3_errmsg(sqlite3 *);
      /* weak: SQLite 3.38+; an older one linked in (the interpreter's) has none */
      extern int sqlite3_error_offset(sqlite3 *) __attribute__((weak));
      extern int sqlite3_get_autocommit(sqlite3 *);
      extern const char *sqlite3_libversion(void);
      extern int sqlite3_threadsafe(void);
      extern int sqlite3_compileoption_used(const char *);

      #define RUSP_SQ_TRANSIENT ((void (*)(void *))-1)
      #define RUSP_SQ_DB(h) ((sqlite3 *)(intptr_t)(h))
      #define RUSP_SQ_ST(h) ((sqlite3_stmt *)(intptr_t)(h))

      /* Opens a database; answers the handle, or 0 when SQLite could not
         even allocate one. A failed open still answers a handle: the caller
         reads the error from it, then closes it. */
      intptr_t rusp_sq_open(const char *path, intptr_t flags) {
        sqlite3 *db = NULL;
        sqlite3_open_v2(path, &db, (int)flags, NULL);
        if (db) sqlite3_extended_result_codes(db, 1);
        return (intptr_t)(intptr_t)db;
      }
      intptr_t rusp_sq_close(intptr_t db) { return sqlite3_close_v2(RUSP_SQ_DB(db)); }
      /* Waiting for a lock another connection holds (another worker's
         write): SQLite's own handler sleeps 1, 2, 5, 10, ... ms, so a write
         that meets another one waits milliseconds for a lock that is free
         again within tens of microseconds, and the worker's other
         connections wait with it. This one sleeps 25 us, doubling up to
         1 ms, until the timeout (`arg`, in ms) has passed. */
      static int rusp_sq_busy_wait(void *arg, int count) {
        intptr_t limit = (intptr_t)(intptr_t)arg * 1000;
        intptr_t spent = count < 6 ? ((intptr_t)25) * ((((intptr_t)1) << count) - 1) : ((intptr_t)1575) + (intptr_t)(count - 6) * ((intptr_t)1000);
        intptr_t d = count < 6 ? (((intptr_t)25) << count) : ((intptr_t)1000);
        if (spent >= limit) return 0;
        if (spent + d > limit) d = limit - spent;
        usleep((useconds_t)d);
        return 1;
      }
      intptr_t rusp_sq_busy_timeout(intptr_t db, intptr_t ms) {
        if (ms <= 0) return sqlite3_busy_timeout(RUSP_SQ_DB(db), 0);
        return sqlite3_busy_handler(RUSP_SQ_DB(db), rusp_sq_busy_wait, (void *)(intptr_t)ms);
      }
      intptr_t rusp_sq_exec(intptr_t db, const char *sql) { return sqlite3_exec(RUSP_SQ_DB(db), sql, NULL, NULL, NULL); }
      intptr_t rusp_sq_errcode(intptr_t db) { return sqlite3_extended_errcode(RUSP_SQ_DB(db)); }
      const char *rusp_sq_errmsg(intptr_t db) { return sqlite3_errmsg(RUSP_SQ_DB(db)); }
      /* where in the statement the last error is (-1: unknown) */
      intptr_t rusp_sq_error_offset(intptr_t db) { return sqlite3_error_offset ? sqlite3_error_offset(RUSP_SQ_DB(db)) : -1; }
      intptr_t rusp_sq_changes(intptr_t db) { return sqlite3_changes(RUSP_SQ_DB(db)); }
      /* The writers' queue (DB.transaction, RUSP_WRITE_QUEUE=1): a FIFO
         ticket lock in a small shared file beside the database (PATH,
         mapped once per process: a forked worker maps its own). Waiters are
         served in the order they came; each polls its own turn (no herd
         wakes when the lock frees). A turn whose process is gone (killed
         while waiting or holding) is skipped. on=1 takes a ticket and waits
         for it, 0 hands the lock to the next.
         A request the event loop can park does not wait here: it takes a
         ticket (rusp_sq_wticket), the loop asks whether its turn has come
         (rusp_sq_wready / rusp_sq_wturn) between its other work, and a
         ticket given up unserved is marked (rusp_sq_wdrop: pid -1) so its
         turn is skipped at once. */
      #include <fcntl.h>
      #include <errno.h>
      #include <signal.h>
      #include <sched.h>
      #include <time.h>
      #include <sys/mman.h>
      #include <sys/stat.h>
      #define RUSP_WQ_SLOTS 1024
      typedef struct { intptr_t next; intptr_t serving; intptr_t pids[RUSP_WQ_SLOTS]; } rusp_wq_t;
      static rusp_wq_t *rusp_wq = NULL;
      static intptr_t rusp_wq_pid = 0;
      static intptr_t rusp_wq_mine = -1;
      static rusp_wq_t *rusp_wq_map(const char *path) {
        intptr_t pid = (intptr_t)getpid();
        if (rusp_wq && rusp_wq_pid == pid) return rusp_wq;
        int fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
        if (fd < 0) return NULL;
        struct stat sb;
        if (fstat(fd, &sb) != 0) { close(fd); return NULL; }
        if (sb.st_size < (off_t)sizeof(rusp_wq_t) && ftruncate(fd, (off_t)sizeof(rusp_wq_t)) != 0) { close(fd); return NULL; }
        void *m = mmap(NULL, sizeof(rusp_wq_t), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        close(fd);
        if (m == MAP_FAILED) return NULL;
        rusp_wq = (rusp_wq_t *)m;
        rusp_wq_pid = pid;
        rusp_wq_mine = -1;
        return rusp_wq;
      }
      static int rusp_wq_gone(intptr_t owner) {
        if (owner == -1) return 1; /* given up unserved (rusp_sq_wdrop) */
        return owner > 0 && kill((pid_t)owner, 0) != 0 && errno == ESRCH;
      }
      /* This process's tickets held by parked requests (their turn not
         come yet), and those of them whose turn a blocking writer of this
         process took over (below). */
      #define RUSP_WQ_OUT 1024
      static intptr_t rusp_wq_out[RUSP_WQ_OUT];
      static intptr_t rusp_wq_nout = 0;
      static intptr_t rusp_wq_lost[RUSP_WQ_OUT];
      static intptr_t rusp_wq_nlost = 0;
      static int rusp_wq_del(intptr_t *a, intptr_t *n, intptr_t t) {
        for (intptr_t i = 0; i < *n; i++) if (a[i] == t) { a[i] = a[--*n]; return 1; }
        return 0;
      }
      intptr_t rusp_sq_wticket(const char *path) {
        rusp_wq_t *q = rusp_wq_map(path);
        if (!q || rusp_wq_nout >= RUSP_WQ_OUT) return -1;
        intptr_t t = __atomic_fetch_add(&q->next, 1, __ATOMIC_ACQ_REL);
        __atomic_store_n(&q->pids[t % RUSP_WQ_SLOTS], (intptr_t)getpid(), __ATOMIC_RELEASE);
        rusp_wq_out[rusp_wq_nout++] = t;
        return t;
      }
      /* 1 when ticket t's turn has come (the lock is this process's now:
         rusp_sq_wlock(path, 0) hands it on), 0 not yet (dead turns ahead
         are skipped), -1 when the turn was lost to a blocking writer of
         this process (give it up with rusp_sq_wdrop, take a new one). */
      intptr_t rusp_sq_wturn(const char *path, intptr_t t) {
        rusp_wq_t *q = rusp_wq_map(path);
        if (!q) return 1;
        for (intptr_t i = 0; i < rusp_wq_nlost; i++) if (rusp_wq_lost[i] == t) return -1; /* (until rusp_sq_wdrop) */
        for (;;) {
          intptr_t sv = __atomic_load_n(&q->serving, __ATOMIC_ACQUIRE);
          if (sv >= t) { rusp_wq_mine = t; rusp_wq_del(rusp_wq_out, &rusp_wq_nout, t); return 1; }
          intptr_t owner = __atomic_load_n(&q->pids[sv % RUSP_WQ_SLOTS], __ATOMIC_ACQUIRE);
          if (!rusp_wq_gone(owner)) return 0;
          __atomic_compare_exchange_n(&q->serving, &sv, sv + 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
        }
      }
      /* rusp_sq_wturn without taking the turn: 1 it has come, 0 not
         yet, -1 lost (the loop's look before it runs the request again;
         the ticket stays this process's parked one until then). */
      intptr_t rusp_sq_wready(const char *path, intptr_t t) {
        rusp_wq_t *q = rusp_wq_map(path);
        if (!q) return 1;
        for (intptr_t i = 0; i < rusp_wq_nlost; i++) if (rusp_wq_lost[i] == t) return -1;
        for (;;) {
          intptr_t sv = __atomic_load_n(&q->serving, __ATOMIC_ACQUIRE);
          if (sv >= t) return 1;
          intptr_t owner = __atomic_load_n(&q->pids[sv % RUSP_WQ_SLOTS], __ATOMIC_ACQUIRE);
          if (!rusp_wq_gone(owner)) return 0;
          __atomic_compare_exchange_n(&q->serving, &sv, sv + 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
        }
      }
      /* Ticket t is given up before its turn: skipped when it comes. */
      intptr_t rusp_sq_wdrop(const char *path, intptr_t t) {
        rusp_wq_t *q = rusp_wq_map(path);
        if (!q || t < 0) return -1;
        rusp_wq_del(rusp_wq_lost, &rusp_wq_nlost, t);
        if (!rusp_wq_del(rusp_wq_out, &rusp_wq_nout, t)) return 0; /* (served or lost already) */
        __atomic_store_n(&q->pids[t % RUSP_WQ_SLOTS], -((intptr_t)1), __ATOMIC_RELEASE);
        intptr_t sv = t;
        __atomic_compare_exchange_n(&q->serving, &sv, t + 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
        return 0;
      }
      static intptr_t rusp_sq_wwait_q(rusp_wq_t *q, intptr_t t);
      /* Waits for ticket t's turn (the loop's last attempt). */
      intptr_t rusp_sq_wwait(const char *path, intptr_t t) {
        rusp_wq_t *q = rusp_wq_map(path);
        if (!q) return -1;
        return rusp_sq_wwait_q(q, t);
      }
      intptr_t rusp_sq_wlock(const char *path, intptr_t on) {
        rusp_wq_t *q = rusp_wq_map(path);
        if (!q) return -1;
        if (!on) {
          if (rusp_wq_mine < 0) return -1;
          q->pids[rusp_wq_mine % RUSP_WQ_SLOTS] = 0;
          __atomic_store_n(&q->serving, rusp_wq_mine + 1, __ATOMIC_RELEASE);
          rusp_wq_mine = -1;
          return 0;
        }
        intptr_t t = __atomic_fetch_add(&q->next, 1, __ATOMIC_ACQ_REL);
        __atomic_store_n(&q->pids[t % RUSP_WQ_SLOTS], (intptr_t)getpid(), __ATOMIC_RELEASE);
        return rusp_sq_wwait_q(q, t);
      }
      static intptr_t rusp_sq_wwait_q(rusp_wq_t *q, intptr_t t) {
        /* The next in line stays awake (sched_yield), so the lock does not
           sit idle while a sleeping successor wakes; the others sleep in
           proportion to their place (20 us per turn ahead, at most 200 us).
           Whether the turn being served belongs to a dead process is checked
           only once the queue has not moved for 10 ms. (Opt-in,
           RUSP_WRITE_QUEUE=1: on a busy machine any FIFO hand-off still
           waits for the successor to be scheduled -- DB.write_queue?.) */
        intptr_t last_sv = -1, iter = 0;
        struct timespec moved;
        clock_gettime(CLOCK_MONOTONIC, &moved);
        for (;;) {
          intptr_t sv = __atomic_load_n(&q->serving, __ATOMIC_ACQUIRE);
          if (sv >= t) { rusp_wq_mine = t; return 0; } /* (sv > t: skipped past, as a dead turn's successor) */
          /* The turn of a ticket this process's parked request holds: it
             cannot come back while this process waits here (one loop), so
             this writer takes the turn over and the parked request takes
             a new ticket when it runs again (rusp_sq_wturn: -1). */
          if (rusp_wq_nout > 0 && rusp_wq_del(rusp_wq_out, &rusp_wq_nout, sv)) {
            if (rusp_wq_nlost < RUSP_WQ_OUT) rusp_wq_lost[rusp_wq_nlost++] = sv;
            __atomic_store_n(&q->pids[sv % RUSP_WQ_SLOTS], -((intptr_t)1), __ATOMIC_RELEASE);
            __atomic_compare_exchange_n(&q->serving, &sv, sv + 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
            continue;
          }
          if (sv != last_sv) { last_sv = sv; clock_gettime(CLOCK_MONOTONIC, &moved); iter = 0; }
          else if ((++iter & 255) == 0) {
            struct timespec now;
            clock_gettime(CLOCK_MONOTONIC, &now);
            intptr_t stalled_us = (intptr_t)(now.tv_sec - moved.tv_sec) * 1000000 + (intptr_t)(now.tv_nsec - moved.tv_nsec) / 1000;
            intptr_t owner = __atomic_load_n(&q->pids[sv % RUSP_WQ_SLOTS], __ATOMIC_ACQUIRE);
            if (stalled_us > 10000 && (rusp_wq_gone(owner) || (owner == 0 && stalled_us > 5000000))) {
              /* that turn's process is gone (or never wrote its pid): next */
              __atomic_compare_exchange_n(&q->serving, &sv, sv + 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
              continue;
            }
          }
          intptr_t ahead = t - sv;
          if (ahead <= 1) { sched_yield(); continue; }
          intptr_t nap = 20 * (ahead - 1);
          usleep((useconds_t)(nap > 200 ? 200 : nap));
        }
      }
      /* The database's version now: PRAGMA data_version (it changes when
         another connection -- another worker, another program -- commits;
         one cached statement, one step) and this connection's own row
         changes (sqlite3_total_changes64). Equal values mean the content is
         what it was. */
      static _Thread_local sqlite3 *rusp_sq_dv_db = NULL;
      static _Thread_local sqlite3_stmt *rusp_sq_dv_st = NULL;
      intptr_t rusp_sq_version(intptr_t db) {
        sqlite3 *d = RUSP_SQ_DB(db);
        if (rusp_sq_dv_db != d || rusp_sq_dv_st == NULL) {
          if (rusp_sq_dv_st && rusp_sq_dv_db == d) sqlite3_finalize(rusp_sq_dv_st);
          rusp_sq_dv_st = NULL;
          if (sqlite3_prepare_v3(d, "PRAGMA data_version", -1, 1, &rusp_sq_dv_st, NULL) != 0) return -1;
          rusp_sq_dv_db = d;
        }
        intptr_t dv = 0;
        if (sqlite3_step(rusp_sq_dv_st) == 100) dv = (intptr_t)sqlite3_column_int64(rusp_sq_dv_st, 0);
        sqlite3_reset(rusp_sq_dv_st);
        return (intptr_t)(((uintptr_t)dv << 40) ^ (uintptr_t)sqlite3_total_changes64(d));
      }
      intptr_t rusp_sq_last_insert_rowid(intptr_t db) { return (intptr_t)sqlite3_last_insert_rowid(RUSP_SQ_DB(db)); }
      intptr_t rusp_sq_autocommit(intptr_t db) { return sqlite3_get_autocommit(RUSP_SQ_DB(db)); }

      /* A persistent prepared statement (it is cached for the life of the
         connection), or 0; *tail is not needed: one statement per call. */
      intptr_t rusp_sq_prepare(intptr_t db, const char *sql, intptr_t len) {
        sqlite3_stmt *st = NULL;
        int rc = sqlite3_prepare_v3(RUSP_SQ_DB(db), sql, (int)len, 0x01 /* SQLITE_PREPARE_PERSISTENT */, &st, NULL);
        if (rc != 0 || !st) { if (st) sqlite3_finalize(st); return 0; }
        return (intptr_t)(intptr_t)st;
      }
      intptr_t rusp_sq_step(intptr_t st) { return sqlite3_step(RUSP_SQ_ST(st)); }
      /* Ready for the next execution: reset, and bindings cleared. */
      intptr_t rusp_sq_reset(intptr_t st) {
        int rc = sqlite3_reset(RUSP_SQ_ST(st));
        sqlite3_clear_bindings(RUSP_SQ_ST(st));
        return rc;
      }
      intptr_t rusp_sq_finalize(intptr_t st) { return sqlite3_finalize(RUSP_SQ_ST(st)); }
      intptr_t rusp_sq_bind_int(intptr_t st, intptr_t i, intptr_t v) { return sqlite3_bind_int64(RUSP_SQ_ST(st), (int)i, (rusp_sq_i64)v); }
      intptr_t rusp_sq_bind_double(intptr_t st, intptr_t i, double v) { return sqlite3_bind_double(RUSP_SQ_ST(st), (int)i, v); }
      intptr_t rusp_sq_bind_text(intptr_t st, intptr_t i, const char *s, intptr_t n) {
        return sqlite3_bind_text(RUSP_SQ_ST(st), (int)i, s, (int)n, RUSP_SQ_TRANSIENT);
      }
      intptr_t rusp_sq_bind_blob(intptr_t st, intptr_t i, const char *s, intptr_t n) {
        return sqlite3_bind_blob(RUSP_SQ_ST(st), (int)i, s, (int)n, RUSP_SQ_TRANSIENT);
      }
      intptr_t rusp_sq_bind_null(intptr_t st, intptr_t i) { return sqlite3_bind_null(RUSP_SQ_ST(st), (int)i); }
      intptr_t rusp_sq_param_count(intptr_t st) { return sqlite3_bind_parameter_count(RUSP_SQ_ST(st)); }
      intptr_t rusp_sq_column_count(intptr_t st) { return sqlite3_column_count(RUSP_SQ_ST(st)); }
      intptr_t rusp_sq_readonly(intptr_t st) { return sqlite3_stmt_readonly(RUSP_SQ_ST(st)); }
      const char *rusp_sq_column_name(intptr_t st, intptr_t i) {
        const char *n = sqlite3_column_name(RUSP_SQ_ST(st), (int)i);
        return n ? n : "";
      }
      const char *rusp_sq_column_decltype(intptr_t st, intptr_t i) {
        const char *n = sqlite3_column_decltype(RUSP_SQ_ST(st), (int)i);
        return n ? n : "";
      }
      /* 1 INTEGER, 2 FLOAT, 3 TEXT, 4 BLOB, 5 NULL */
      intptr_t rusp_sq_column_type(intptr_t st, intptr_t i) { return sqlite3_column_type(RUSP_SQ_ST(st), (int)i); }
      intptr_t rusp_sq_column_int(intptr_t st, intptr_t i) { return (intptr_t)sqlite3_column_int64(RUSP_SQ_ST(st), (int)i); }
      double rusp_sq_column_double(intptr_t st, intptr_t i) { return sqlite3_column_double(RUSP_SQ_ST(st), (int)i); }
      /* TEXT is NUL-terminated and UTF-8: a :str return copies it. */
      const char *rusp_sq_column_text(intptr_t st, intptr_t i) {
        const unsigned char *p = sqlite3_column_text(RUSP_SQ_ST(st), (int)i);
        return p ? (const char *)p : "";
      }
      /* A BLOB, binary-safe (its length rides sp_ffi_bin_len). */
      const char *rusp_sq_column_blob(intptr_t st, intptr_t i) {
        const void *p = sqlite3_column_blob(RUSP_SQ_ST(st), (int)i);
        int n = sqlite3_column_bytes(RUSP_SQ_ST(st), (int)i);
        sp_ffi_bin_len = p ? n : 0;
        return p ? (const char *)p : "";
      }
      /* ---- remote results (the PostgreSQL and MySQL adapters) ----------
         A statement in remote mode keeps its buffered result here, in C:
         the cells' bytes in one buffer and a table of cells (type, an
         integer or a double decoded in place, or an offset and length into
         the bytes). The adapters' row parsers (PGNative, MyNative) append
         to it straight from the socket buffer, so a row costs no Ruby
         String per cell; the statement's readers and the output writers
         below read it as they read a SQLite statement. Its handle is the
         struct's address with the low bit set (a sqlite3_stmt pointer's is
         clear), so the writers tell the two apart. */
      typedef struct { int64_t v; int64_t off; int32_t len; uint8_t type; uint8_t num; } rusp_rr_cell;
      /* num: 0 the cell is its bytes, 1 v is its integer, 2 v holds a double's bits */
      typedef struct {
        rusp_rr_cell *cells; intptr_t n, cap;
        char *data; intptr_t dlen, dcap;
        intptr_t nrows, row, base, ncols;
        int64_t *kind; int64_t *aux; intptr_t nkind;
        char *names; intptr_t nlen, ncap; /* MySQL: the column names last seen, each NUL-terminated */
        char *tmp; intptr_t tlen, tcap;
      } rusp_rr;
      #define RUSP_RR(h) ((rusp_rr *)(intptr_t)((h) & ~((intptr_t)1)))
      intptr_t rusp_rr_new(void) {
        rusp_rr *r = (rusp_rr *)calloc(1, sizeof *r);
        if (!r) return 0;
        r->row = -1;
        return (intptr_t)(intptr_t)r | ((intptr_t)1);
      }
      intptr_t rusp_rr_free(intptr_t h) {
        rusp_rr *r = RUSP_RR(h);
        if (!r) return 0;
        free(r->cells); free(r->data); free(r->kind); free(r->aux); free(r->names); free(r->tmp); free(r);
        return 0;
      }
      intptr_t rusp_rr_begin(intptr_t h) {
        rusp_rr *r = RUSP_RR(h);
        if (!r) return 0;
        r->n = 0; r->dlen = 0; r->nrows = 0; r->row = -1; r->base = 0;
        return 0;
      }
      intptr_t rusp_rr_set_ncols(intptr_t h, intptr_t n) { rusp_rr *r = RUSP_RR(h); if (r) r->ncols = n; return 0; }
      intptr_t rusp_rr_ncols(intptr_t h) { rusp_rr *r = RUSP_RR(h); return r ? r->ncols : 0; }
      /* The adapter's per-column decoding (PostgreSQL: a kind from the
         type OID; MySQL: type | flags << 8, and the charset in aux). */
      intptr_t rusp_rr_set_kind(intptr_t h, intptr_t i, intptr_t k, intptr_t aux) {
        rusp_rr *r = RUSP_RR(h);
        if (!r || i < 0 || i > 65535) return -1;
        if (i >= r->nkind) {
          intptr_t m = i + 8;
          int64_t *nk = (int64_t *)realloc(r->kind, sizeof(int64_t) * (size_t)m);
          if (!nk) return -1;
          r->kind = nk;
          int64_t *na = (int64_t *)realloc(r->aux, sizeof(int64_t) * (size_t)m);
          if (!na) return -1;
          r->aux = na;
          for (intptr_t j = r->nkind; j < m; j++) { r->kind[j] = 0; r->aux[j] = 0; }
          r->nkind = m;
        }
        r->kind[i] = k; r->aux[i] = aux;
        return 0;
      }
      /* A new cell (NULL when memory runs out). */
      rusp_rr_cell *rusp_rr_push(intptr_t h) {
        rusp_rr *r = RUSP_RR(h);
        if (!r) return NULL;
        if (r->n == r->cap) {
          intptr_t m = r->cap ? r->cap * 2 : 64;
          rusp_rr_cell *nc = (rusp_rr_cell *)realloc(r->cells, sizeof(rusp_rr_cell) * (size_t)m);
          if (!nc) return NULL;
          r->cells = nc; r->cap = m;
        }
        rusp_rr_cell *c = &r->cells[r->n++];
        c->v = 0; c->off = 0; c->len = 0; c->type = 5; c->num = 1;
        return c;
      }
      /* A cell of `len` bytes of type t: answers where to write them. */
      char *rusp_rr_bytes(intptr_t h, intptr_t len, int t) {
        rusp_rr *r = RUSP_RR(h);
        if (!r || len < 0 || len > ((intptr_t)0x7fffffff)) return NULL;
        if (r->dlen + len + 1 > r->dcap) {
          intptr_t m = r->dcap ? r->dcap : 4096;
          while (m < r->dlen + len + 1) m *= 2;
          char *nd = (char *)realloc(r->data, (size_t)m);
          if (!nd) return NULL;
          r->data = nd; r->dcap = m;
        }
        rusp_rr_cell *c = rusp_rr_push(h);
        if (!c) return NULL;
        c->type = (uint8_t)t; c->num = 0; c->off = r->dlen; c->len = (int32_t)len;
        char *w = r->data + r->dlen;
        r->dlen += len;
        return w;
      }
      intptr_t rusp_rr_add_text(intptr_t h, const char *s, intptr_t len, intptr_t t) {
        char *w = rusp_rr_bytes(h, len, (int)t);
        if (!w) return -1;
        if (len > 0) memcpy(w, s, (size_t)len);
        return 0;
      }
      intptr_t rusp_rr_add_int(intptr_t h, intptr_t v) {
        rusp_rr_cell *c = rusp_rr_push(h);
        if (!c) return -1;
        c->type = 1; c->num = 1; c->v = v;
        return 0;
      }
      intptr_t rusp_rr_add_dbl(intptr_t h, double d) {
        rusp_rr_cell *c = rusp_rr_push(h);
        if (!c) return -1;
        c->type = 2; c->num = 2; memcpy(&c->v, &d, sizeof d);
        return 0;
      }
      intptr_t rusp_rr_add_null(intptr_t h) {
        rusp_rr_cell *c = rusp_rr_push(h);
        if (!c) return -1;
        c->type = 5; c->num = 1;
        return 0;
      }
      intptr_t rusp_rr_row_done(intptr_t h) { rusp_rr *r = RUSP_RR(h); if (r) r->nrows++; return 0; }
      intptr_t rusp_rr_rows(intptr_t h) { rusp_rr *r = RUSP_RR(h); return r ? r->nrows : 0; }
      intptr_t rusp_rr_step(intptr_t h) {
        rusp_rr *r = RUSP_RR(h);
        if (!r) return 0;
        intptr_t nr = r->row + 1;
        if (nr >= r->nrows) { r->row = r->nrows; return 0; }
        r->row = nr; r->base = nr * r->ncols;
        return 1;
      }
      static rusp_rr_cell *rusp_rr_at(intptr_t h, intptr_t i) {
        rusp_rr *r = RUSP_RR(h);
        if (!r || i < 0) return NULL;
        intptr_t k = r->base + i;
        return k < r->n ? &r->cells[k] : NULL;
      }
      intptr_t rusp_rr_type(intptr_t h, intptr_t i) { rusp_rr_cell *c = rusp_rr_at(h, i); return c ? c->type : 5; }
      intptr_t rusp_rr_num(intptr_t h, intptr_t i) { rusp_rr_cell *c = rusp_rr_at(h, i); return c ? c->num : 1; }
      intptr_t rusp_rr_int(intptr_t h, intptr_t i) { rusp_rr_cell *c = rusp_rr_at(h, i); return c && c->num == 1 ? (intptr_t)c->v : 0; }
      double rusp_rr_dbl(intptr_t h, intptr_t i) {
        rusp_rr_cell *c = rusp_rr_at(h, i);
        double d = 0.0;
        if (c && c->num == 2) memcpy(&d, &c->v, sizeof d);
        return d;
      }
      /* A cell's bytes (binary-safe, :binstr). */
      const char *rusp_rr_text(intptr_t h, intptr_t i) {
        rusp_rr_cell *c = rusp_rr_at(h, i);
        if (!c || c->num != 0) { sp_ffi_bin_len = 0; return ""; }
        sp_ffi_bin_len = (int)c->len;
        return RUSP_RR(h)->data + c->off;
      }
      /* The per-column kinds (and aux values) for the adapters' parsers. */
      const int64_t *rusp_rr_kinds(intptr_t h, intptr_t *n) {
        rusp_rr *r = RUSP_RR(h);
        if (!r) { *n = 0; return NULL; }
        *n = r->nkind;
        return r->kind;
      }
      const int64_t *rusp_rr_auxs(intptr_t h) { rusp_rr *r = RUSP_RR(h); return r ? r->aux : NULL; }
      intptr_t rusp_rr_kind(intptr_t h, intptr_t i) { rusp_rr *r = RUSP_RR(h); return r && i >= 0 && i < r->nkind ? (intptr_t)r->kind[i] : 0; }
      intptr_t rusp_rr_aux(intptr_t h, intptr_t i) { rusp_rr *r = RUSP_RR(h); return r && i >= 0 && i < r->nkind ? (intptr_t)r->aux[i] : 0; }
      /* The query cache's rows (Record.rusp_rows_of): the current row of a
         statement -- a SQLite one, or a remote one's store (a tagged
         handle) -- appended to the store h as cells. h owns copies of the
         bytes; the statement is only read. A TEXT cell keeps the bytes a
         :str read of it would answer (up to its first NUL). The first row
         sets h's column count; a row with another count is refused.
         0, or -1 (memory, a bad handle, no current row). */
      intptr_t rusp_rr_capture(intptr_t h, intptr_t st) {
        rusp_rr *r = RUSP_RR(h);
        if (!r || st == 0 || st == h) return -1;
        intptr_t n;
        rusp_rr *src = NULL;
        if (st & ((intptr_t)1)) {
          src = RUSP_RR(st);
          if (src->row < 0 || src->row >= src->nrows) return -1;
          n = src->ncols;
        } else {
          n = sqlite3_column_count(RUSP_SQ_ST(st));
        }
        if (n < 0 || n > 65535) return -1;
        if (r->nrows == 0) r->ncols = n;
        else if (r->ncols != n) return -1;
        intptr_t mark = r->n, dmark = r->dlen;
        for (intptr_t i = 0; i < n; i++) {
          intptr_t rc = 0;
          if (src) {
            rusp_rr_cell *c = rusp_rr_at(st, i);
            if (!c) rc = rusp_rr_add_null(h);
            else if (c->num == 0) {
              if (c->off < 0 || c->len < 0 || c->off + (intptr_t)c->len > src->dlen) rc = -1;
              else rc = rusp_rr_add_text(h, src->data + c->off, c->len, c->type);
            } else {
              rusp_rr_cell *d = rusp_rr_push(h);
              if (!d) rc = -1;
              else { d->v = c->v; d->type = c->type; d->num = c->num; }
            }
          } else {
            sqlite3_stmt *q = RUSP_SQ_ST(st);
            switch (sqlite3_column_type(q, (int)i)) {
              case 1: rc = rusp_rr_add_int(h, (intptr_t)sqlite3_column_int64(q, (int)i)); break;
              case 2: rc = rusp_rr_add_dbl(h, sqlite3_column_double(q, (int)i)); break;
              case 3: {
                const unsigned char *p = sqlite3_column_text(q, (int)i);
                int len = sqlite3_column_bytes(q, (int)i);
                intptr_t k = 0;
                if (p && len > 0) {
                  const void *z = memchr(p, 0, (size_t)len);
                  k = z ? (intptr_t)((const unsigned char *)z - p) : (intptr_t)len;
                }
                rc = rusp_rr_add_text(h, p ? (const char *)p : "", k, 3);
                break;
              }
              case 4: {
                const void *p = sqlite3_column_blob(q, (int)i);
                int len = sqlite3_column_bytes(q, (int)i);
                rc = rusp_rr_add_text(h, p ? (const char *)p : "", p && len > 0 ? (intptr_t)len : 0, 4);
                break;
              }
              default: rc = rusp_rr_add_null(h); break;
            }
          }
          if (rc < 0) { r->n = mark; r->dlen = dmark; return -1; }
        }
        r->nrows++;
        return 0;
      }
      /* Reads the store from its first row again (rusp_rr_step). */
      intptr_t rusp_rr_rewind(intptr_t h) {
        rusp_rr *r = RUSP_RR(h);
        if (!r) return -1;
        r->row = -1; r->base = 0;
        return 0;
      }
      /* MySQL sends the column definitions with every execution: their
         names are kept here (each NUL-terminated), and an execution whose
         names are the same needs no Strings made for them. The parser
         pushes the names it reads into tmp; names_end answers 1 when they
         are the ones kept, else keeps them and answers 0. */
      static int rusp_rr_grow(char **p, intptr_t *cap, intptr_t need) {
        if (need <= *cap) return 1;
        intptr_t m = *cap ? *cap : 256;
        while (m < need) m *= 2;
        char *n = (char *)realloc(*p, (size_t)m);
        if (!n) return 0;
        *p = n; *cap = m;
        return 1;
      }
      intptr_t rusp_rr_names_begin(intptr_t h) { rusp_rr *r = RUSP_RR(h); if (r) r->tlen = 0; return 0; }
      intptr_t rusp_rr_names_push(intptr_t h, const char *s, intptr_t len) {
        rusp_rr *r = RUSP_RR(h);
        if (!r || len < 0 || memchr(s, 0, (size_t)len)) return -1;
        if (!rusp_rr_grow(&r->tmp, &r->tcap, r->tlen + len + 1)) return -1;
        if (len > 0) memcpy(r->tmp + r->tlen, s, (size_t)len);
        r->tmp[r->tlen + len] = 0;
        r->tlen += len + 1;
        return 0;
      }
      intptr_t rusp_rr_names_end(intptr_t h) {
        rusp_rr *r = RUSP_RR(h);
        if (!r) return 0;
        if (r->tlen == r->nlen && (r->nlen == 0 || memcmp(r->tmp, r->names, (size_t)r->nlen) == 0)) return 1;
        char *x = r->names; intptr_t xc = r->ncap;
        r->names = r->tmp; r->ncap = r->tcap; r->nlen = r->tlen;
        r->tmp = x; r->tcap = xc; r->tlen = 0;
        return 0;
      }
      /* Name i of the names kept (binary-safe). */
      const char *rusp_rr_name(intptr_t h, intptr_t i) {
        rusp_rr *r = RUSP_RR(h);
        intptr_t p = 0;
        sp_ffi_bin_len = 0;
        if (!r) return "";
        while (i > 0 && p < r->nlen) { p += (intptr_t)strlen(r->names + p) + 1; i--; }
        if (p >= r->nlen) return "";
        sp_ffi_bin_len = (int)strlen(r->names + p);
        return r->names + p;
      }
      /* Cells appended straight to an output buffer (Rusp::Escape's
         writers, in the same program): the column's text is read in place,
         no String is made. -1 when the cell needs the generic path (a FLOAT
         or BLOB, a buffer that is not live) or under an interpreter. */
      #ifdef SP_RUNTIME_H
      extern intptr_t rusp_html_append(const char *dst, const char *src, intptr_t n);
      extern intptr_t rusp_json_str_append(const char *dst, const char *src, intptr_t n);
      extern intptr_t rusp_int_append(const char *dst, intptr_t v);
      extern intptr_t rusp_raw_append(const char *dst, const char *src, intptr_t n);
      /* TEXT as a :str return would read it: up to the first NUL. */
      static intptr_t rusp_sq_text_len(const unsigned char *p, int n) {
        const void *z = n > 0 ? memchr(p, 0, (size_t)n) : NULL;
        return z ? (intptr_t)((const unsigned char *)z - p) : (intptr_t)n;
      }
      /* A remote cell as the writers take it: 3 TEXT (*p, *n), 1 an
         integer (*iv), 5 NULL, 0 anything else (a FLOAT, a BLOB, an
         integer kept as its text: the generic path). */
      static int rusp_rr_cellp(intptr_t st, intptr_t col, const char **p, intptr_t *n, intptr_t *iv) {
        rusp_rr_cell *c = rusp_rr_at(st, col);
        if (!c) return 0;
        if (c->type == 5) return 5;
        if (c->type == 1 && c->num == 1) { *iv = (intptr_t)c->v; return 1; }
        if (c->type == 3 && c->num == 0) { *p = RUSP_RR(st)->data + c->off; *n = c->len; return 3; }
        return 0;
      }
      #define RUSP_SQ_REMOTE(st) (((st) & ((intptr_t)1)) != 0 || (st) == 0)
      /* As Rusp.json_value_into(out, value(i)). */
      intptr_t rusp_sq_json_col(const char *dst, intptr_t st, intptr_t i) {
        if (RUSP_SQ_REMOTE(st)) {
          const char *p = NULL; intptr_t n = 0, iv = 0;
          switch (rusp_rr_cellp(st, i, &p, &n, &iv)) {
            case 1: return rusp_int_append(dst, iv);
            case 3: return rusp_json_str_append(dst, p, n);
            case 5: return rusp_raw_append(dst, "null", 4);
            default: return -1;
          }
        }
        sqlite3_stmt *s = RUSP_SQ_ST(st);
        switch (sqlite3_column_type(s, (int)i)) {
          case 1: return rusp_int_append(dst, (intptr_t)sqlite3_column_int64(s, (int)i));
          case 3: {
            const unsigned char *p = sqlite3_column_text(s, (int)i);
            int n = sqlite3_column_bytes(s, (int)i);
            if (!p) return rusp_json_str_append(dst, "", 0);
            return rusp_json_str_append(dst, (const char *)p, rusp_sq_text_len(p, n));
          }
          case 5: return rusp_raw_append(dst, "null", 4);
          default: return -1;
        }
      }
      extern void *rusp_out_handle(const char *dst);
      extern const char *rusp_str_bytes(void *h, intptr_t *len);
      /* JSON cells of one row in one call (Record.json_cells_into, a
         streamed to_json_with row): desc is a list of "KKK<key>CCCt" --
         the key's length in three digits, the key (raw: its comma, quotes
         and colon), the column (from o) in three digits, and t:
           p  the cell as it is (an integer, text or null)
           b  a boolean (an integer: 0 false, else true; or null)
           t  a datetime: text "YYYY-MM-DD HH:MM:SS[.ffffff]" as ISO 8601
              with milliseconds ("YYYY-MM-DDTHH:MM:SS.mmmZ"); other text
              as it is; null
           o  an included record: the key, then "null" when the column (its
              id) is NULL -- everything up to the matching 'e' is skipped --
              else "{"
           e  "}" (the end of an 'o')
           r  the key alone (literal text)
         Every cell that would be written is checked first: -1 with nothing
         written when one needs the generic path (a FLOAT or BLOB, a boolean
         that is not an integer) or a buffer is not live; -2 when a buffer
         stopped growing part way. */
      static intptr_t rusp_sq_d3(const char *p) { return (p[0] - '0') * 100 + (p[1] - '0') * 10 + (p[2] - '0'); }
      extern char *rusp_out_at(void *h);
      extern char *rusp_out_need(void *h, char *w, intptr_t more);
      extern void rusp_out_done(void *h, char *end);
      extern char *rusp_out_json(void *h, char *w, const char *src, intptr_t n);
      /* "YYYY-MM-DD HH:MM:SS" with an optional ".digits" and nothing else. */
      static int rusp_sq_db_time(const unsigned char *p, intptr_t n) {
        if (n < 19 || p[4] != '-' || p[7] != '-' || p[13] != ':' || p[16] != ':' || (p[10] != ' ' && p[10] != 'T')) return 0;
        if (n == 19) return 1;
        if (p[19] != '.' || n == 20) return 0;
        for (intptr_t i = 20; i < n; i++) if (p[i] < '0' || p[i] > '9') return 0;
        return 1;
      }
      static char *rusp_sq_raw_at(void *h, char *w, const char *src, intptr_t n) {
        if (!(w = rusp_out_need(h, w, n))) return NULL;
        memcpy(w, src, (size_t)n);
        return w + n;
      }
      intptr_t rusp_sq_json_cells(const char *dst, intptr_t st, intptr_t o, const char *desc) {
        sqlite3_stmt *s = RUSP_SQ_ST(st);
        void *dh = rusp_out_handle(desc);
        void *h = rusp_out_handle(dst);
        if (!dh || !h) return -1;
        intptr_t n = 0;
        const char *d = rusp_str_bytes(dh, &n);
        /* written at w, counted only at the end: a cell that needs the
           generic path abandons the row with nothing written */
        char *w = rusp_out_at(h);
        intptr_t i = 0;
        int skip = 0; /* depth inside a NULL 'o' */
        while (i + 7 <= n) {
          intptr_t kl = rusp_sq_d3(d + i);
          if (i + 3 + kl + 4 > n) return -1;
          const char *key = d + i + 3;
          int col = (int)(o + rusp_sq_d3(d + i + 3 + kl));
          char t = d[i + 3 + kl + 3];
          i += 3 + kl + 4;
          if (skip) {
            if (t == 'o') skip++;
            else if (t == 'e') skip--;
            continue;
          }
          if (kl > 0 && !(w = rusp_sq_raw_at(h, w, key, kl))) return -1;
          int ty = (t == 'r' || t == 'e') ? 0 : sqlite3_column_type(s, col);
          switch (t) {
            case 'p':
            case 'b':
              if (ty == 5) {
                if (!(w = rusp_sq_raw_at(h, w, "null", 4))) return -1;
              } else if (ty == 1) {
                intptr_t v = (intptr_t)sqlite3_column_int64(s, col);
                if (t == 'b') {
                  if (!(w = rusp_sq_raw_at(h, w, v ? "true" : "false", v ? 4 : 5))) return -1;
                } else {
                  if (!(w = rusp_out_need(h, w, 24))) return -1;
                  char tmp[24]; int k = 0;
                  uintptr_t u = v < 0 ? ((uintptr_t)0) - (uintptr_t)v : (uintptr_t)v;
                  do { tmp[k++] = (char)('0' + u % 10); u /= 10; } while (u);
                  if (v < 0) tmp[k++] = '-';
                  while (k) *w++ = tmp[--k];
                }
              } else if (ty == 3 && t == 'p') {
                const unsigned char *p = sqlite3_column_text(s, col);
                intptr_t len = p ? rusp_sq_text_len(p, sqlite3_column_bytes(s, col)) : 0;
                if (!(w = rusp_out_json(h, w, p ? (const char *)p : "", len))) return -1;
              } else {
                return -1; /* a FLOAT or BLOB, a boolean that is not an integer */
              }
              break;
            case 't':
              if (ty == 5) {
                if (!(w = rusp_sq_raw_at(h, w, "null", 4))) return -1;
              } else if (ty == 3) {
                const unsigned char *p = sqlite3_column_text(s, col);
                intptr_t len = p ? rusp_sq_text_len(p, sqlite3_column_bytes(s, col)) : 0;
                if (p && rusp_sq_db_time(p, len)) {
                  if (!(w = rusp_out_need(h, w, 26))) return -1;
                  *w++ = '"';
                  memcpy(w, p, 10); w += 10;
                  *w++ = 'T';
                  memcpy(w, p + 11, 8); w += 8;
                  *w++ = '.';
                  for (intptr_t k = 20; k < 23; k++) *w++ = k < len ? (char)p[k] : '0';
                  *w++ = 'Z';
                  *w++ = '"';
                } else if (!(w = rusp_out_json(h, w, p ? (const char *)p : "", len))) return -1;
              } else {
                return -1; /* (an integer or a float in a datetime column: the generic path) */
              }
              break;
            case 'o':
              if (ty == 5) {
                if (!(w = rusp_sq_raw_at(h, w, "null", 4))) return -1;
                skip = 1;
              } else if (!(w = rusp_sq_raw_at(h, w, "{", 1))) return -1;
              break;
            case 'e':
              if (!(w = rusp_sq_raw_at(h, w, "}", 1))) return -1;
              break;
            default:
              break;
          }
        }
        rusp_out_done(h, w);
        return 0;
      }
      /* key (raw) then the column as JSON; -2 when the key is written but
         the cell needs the generic path, -1 when nothing was written. */
      intptr_t rusp_sq_json_kv(const char *dst, intptr_t st, intptr_t i, const char *key, intptr_t klen) {
        if (klen > 0 && rusp_raw_append(dst, key, klen) < 0) return -1;
        intptr_t r = rusp_sq_json_col(dst, st, i);
        return r < 0 ? -2 : r;
      }
      /* As Rusp.out_into(out, value(i)): HTML-escaped text, an integer in
         decimal, nothing for NULL. */
      intptr_t rusp_sq_html_col(const char *dst, intptr_t st, intptr_t i) {
        if (RUSP_SQ_REMOTE(st)) {
          const char *p = NULL; intptr_t n = 0, iv = 0;
          switch (rusp_rr_cellp(st, i, &p, &n, &iv)) {
            case 1: return rusp_int_append(dst, iv);
            case 3: return rusp_html_append(dst, p, n);
            case 5: return 0;
            default: return -1;
          }
        }
        sqlite3_stmt *s = RUSP_SQ_ST(st);
        switch (sqlite3_column_type(s, (int)i)) {
          case 1: return rusp_int_append(dst, (intptr_t)sqlite3_column_int64(s, (int)i));
          case 3: {
            const unsigned char *p = sqlite3_column_text(s, (int)i);
            int n = sqlite3_column_bytes(s, (int)i);
            if (!p) return 0;
            return rusp_html_append(dst, (const char *)p, rusp_sq_text_len(p, n));
          }
          case 5: return 0;
          default: return -1;
        }
      }
      /* As `<%= value(i).to_s[a, b] %>` for a TEXT cell whose first a + b
         bytes are ASCII (characters are bytes there); -1 for anything else
         (the caller takes the generic path). */
      intptr_t rusp_sq_html_slice(const char *dst, intptr_t st, intptr_t i, intptr_t a, intptr_t b) {
        if (RUSP_SQ_REMOTE(st)) {
          const char *rp = NULL; intptr_t rn = 0, iv = 0;
          if (a < 0 || b < 0 || rusp_rr_cellp(st, i, &rp, &rn, &iv) != 3) return -1;
          intptr_t rend = a + b < rn ? a + b : rn;
          for (intptr_t k = 0; k < rend; k++) if ((unsigned char)rp[k] >= 0x80) return -1;
          if (a >= rn) return 0;
          return rusp_html_append(dst, rp + a, rend - a);
        }
        sqlite3_stmt *s = RUSP_SQ_ST(st);
        if (a < 0 || b < 0 || sqlite3_column_type(s, (int)i) != 3) return -1;
        const unsigned char *p = sqlite3_column_text(s, (int)i);
        if (!p) return -1;
        intptr_t n = rusp_sq_text_len(p, sqlite3_column_bytes(s, (int)i));
        intptr_t end = a + b < n ? a + b : n;
        for (intptr_t k = 0; k < end; k++) if (p[k] >= 0x80) return -1;
        if (a >= n) return 0; /* nil or "": nothing written */
        return rusp_html_append(dst, (const char *)p + a, end - a);
      }
      extern void *rusp_out_handle(const char *dst);
      extern char *rusp_out_at(void *h);
      extern char *rusp_out_need(void *h, char *w, intptr_t more);
      extern void rusp_out_done(void *h, char *end);
      extern char *rusp_out_html(void *h, char *w, const char *src, intptr_t n);
      /* Pieces of a compiled streamed row (`rusp build` writes one C
         function per run of a template loop: literals, cells): each
         answers the new write position, or NULL when the cell needs the
         generic path (a FLOAT or BLOB, a slice it cannot take in place)
         or the buffer cannot grow; the row is then abandoned unwritten. */
      char *rusp_row_cell(void *h, char *w, intptr_t st, int col) {
        intptr_t iv = 0;
        if (RUSP_SQ_REMOTE(st)) {
          const char *rp = NULL; intptr_t rn = 0;
          int rt = rusp_rr_cellp(st, col, &rp, &rn, &iv);
          if (rt == 3) return rusp_out_html(h, w, rp, rn);
          if (rt == 5) return w;
          if (rt != 1) return NULL;
        }
        sqlite3_stmt *s = RUSP_SQ_ST(st);
        int t = RUSP_SQ_REMOTE(st) ? 1 : sqlite3_column_type(s, col);
        if (t == 3) {
          const unsigned char *p = sqlite3_column_text(s, col);
          if (!p) return w;
          return rusp_out_html(h, w, (const char *)p, rusp_sq_text_len(p, sqlite3_column_bytes(s, col)));
        }
        if (t == 1) {
          if (!(w = rusp_out_need(h, w, 24))) return NULL;
          intptr_t v = RUSP_SQ_REMOTE(st) ? iv : (intptr_t)sqlite3_column_int64(s, col);
          char tmp[24]; int k = 0;
          uintptr_t u = v < 0 ? ((uintptr_t)0) - (uintptr_t)v : (uintptr_t)v;
          do { tmp[k++] = (char)('0' + u % 10); u /= 10; } while (u);
          if (v < 0) tmp[k++] = '-';
          while (k) *w++ = tmp[--k];
          return w;
        }
        if (t == 5) return w;
        return NULL;
      }
      char *rusp_row_slice(void *h, char *w, intptr_t st, int col, intptr_t a, intptr_t b) {
        if (RUSP_SQ_REMOTE(st)) {
          const char *rp = NULL; intptr_t rn = 0, iv = 0;
          if (rusp_rr_cellp(st, col, &rp, &rn, &iv) != 3) return NULL;
          intptr_t rend = a + b < rn ? a + b : rn;
          for (intptr_t k = 0; k < rend; k++) if ((unsigned char)rp[k] >= 0x80) return NULL;
          if (a >= rn) return w;
          return rusp_out_html(h, w, rp + a, rend - a);
        }
        sqlite3_stmt *s = RUSP_SQ_ST(st);
        if (sqlite3_column_type(s, col) != 3) return NULL;
        const unsigned char *p = sqlite3_column_text(s, col);
        if (!p) return NULL;
        intptr_t n = rusp_sq_text_len(p, sqlite3_column_bytes(s, col));
        intptr_t end = a + b < n ? a + b : n;
        for (intptr_t k = 0; k < end; k++) if (p[k] >= 0x80) return NULL;
        if (a >= n) return w;
        return rusp_out_html(h, w, (const char *)p + a, end - a);
      }
      /* A joined association's row is there (its id column is not NULL). */
      int rusp_row_has(intptr_t st, int idcol) {
        if (RUSP_SQ_REMOTE(st)) return rusp_rr_type(st, idcol) != 5;
        return sqlite3_column_type(RUSP_SQ_ST(st), idcol) != 5;
      }
      #else
      intptr_t rusp_sq_html_slice(const char *dst, intptr_t st, intptr_t i, intptr_t a, intptr_t b) { (void)dst; (void)st; (void)i; (void)a; (void)b; return -1; }
      intptr_t rusp_sq_json_col(const char *dst, intptr_t st, intptr_t i) { (void)dst; (void)st; (void)i; return -1; }
      intptr_t rusp_sq_html_col(const char *dst, intptr_t st, intptr_t i) { (void)dst; (void)st; (void)i; return -1; }
      intptr_t rusp_sq_json_kv(const char *dst, intptr_t st, intptr_t i, const char *key, intptr_t klen) { (void)dst; (void)st; (void)i; (void)key; (void)klen; return -1; }
      intptr_t rusp_sq_json_cells(const char *dst, intptr_t st, intptr_t o, const char *desc) { (void)dst; (void)st; (void)o; (void)desc; return -1; }
      #endif
      const char *rusp_sq_libversion(void) { return sqlite3_libversion(); }
      intptr_t rusp_sq_threadsafe(void) { return sqlite3_threadsafe(); }
      intptr_t rusp_sq_option(const char *name) { return sqlite3_compileoption_used(name); }
    C

    ffi_func :rusp_sq_open, [:str, :long], :long
    ffi_func :rusp_sq_close, [:long], :long
    ffi_func :rusp_sq_busy_timeout, [:long, :long], :long
    ffi_func :rusp_sq_exec, [:long, :str], :long
    ffi_func :rusp_sq_errcode, [:long], :long
    ffi_func :rusp_sq_errmsg, [:long], :str
    ffi_func :rusp_sq_error_offset, [:long], :long
    ffi_func :rusp_sq_changes, [:long], :long
    ffi_func :rusp_sq_wlock, [:str, :long], :long
    ffi_func :rusp_sq_wticket, [:str], :long
    ffi_func :rusp_sq_wturn, [:str, :long], :long
    ffi_func :rusp_sq_wready, [:str, :long], :long
    ffi_func :rusp_sq_wdrop, [:str, :long], :long
    ffi_func :rusp_sq_wwait, [:str, :long], :long
    ffi_func :rusp_sq_version, [:long], :long
    ffi_func :rusp_sq_last_insert_rowid, [:long], :long
    ffi_func :rusp_sq_autocommit, [:long], :long
    ffi_func :rusp_sq_prepare, [:long, :str, :long], :long
    ffi_func :rusp_sq_step, [:long], :long
    ffi_func :rusp_sq_reset, [:long], :long
    ffi_func :rusp_sq_finalize, [:long], :long
    ffi_func :rusp_sq_bind_int, [:long, :long, :long], :long
    ffi_func :rusp_sq_bind_double, [:long, :long, :double], :long
    ffi_func :rusp_sq_bind_text, [:long, :long, :str, :long], :long
    ffi_func :rusp_sq_bind_blob, [:long, :long, :str, :long], :long
    ffi_func :rusp_sq_bind_null, [:long, :long], :long
    ffi_func :rusp_sq_param_count, [:long], :long
    ffi_func :rusp_sq_column_count, [:long], :long
    ffi_func :rusp_sq_readonly, [:long], :long
    ffi_func :rusp_sq_column_name, [:long, :long], :str
    ffi_func :rusp_sq_column_decltype, [:long, :long], :str
    ffi_func :rusp_sq_column_type, [:long, :long], :long
    ffi_func :rusp_sq_column_int, [:long, :long], :long
    ffi_func :rusp_sq_column_double, [:long, :long], :double
    ffi_func :rusp_sq_column_text, [:long, :long], :str
    ffi_func :rusp_sq_column_blob, [:long, :long], :binstr
    ffi_func :rusp_sq_json_col, [:ptr, :long, :long], :long
    ffi_func :rusp_sq_html_col, [:ptr, :long, :long], :long
    ffi_func :rusp_sq_json_kv, [:ptr, :long, :long, :ptr, :long], :long
    ffi_func :rusp_sq_json_cells, [:ptr, :long, :long, :ptr], :long
    ffi_func :rusp_sq_html_slice, [:ptr, :long, :long, :long, :long], :long
    ffi_func :rusp_rr_new, [], :long
    ffi_func :rusp_rr_free, [:long], :long
    ffi_func :rusp_rr_begin, [:long], :long
    ffi_func :rusp_rr_set_ncols, [:long, :long], :long
    ffi_func :rusp_rr_ncols, [:long], :long
    ffi_func :rusp_rr_set_kind, [:long, :long, :long, :long], :long
    ffi_func :rusp_rr_add_text, [:long, :str, :long, :long], :long
    ffi_func :rusp_rr_add_int, [:long, :long], :long
    ffi_func :rusp_rr_add_dbl, [:long, :double], :long
    ffi_func :rusp_rr_add_null, [:long], :long
    ffi_func :rusp_rr_row_done, [:long], :long
    ffi_func :rusp_rr_rows, [:long], :long
    ffi_func :rusp_rr_step, [:long], :long
    ffi_func :rusp_rr_type, [:long, :long], :long
    ffi_func :rusp_rr_num, [:long, :long], :long
    ffi_func :rusp_rr_int, [:long, :long], :long
    ffi_func :rusp_rr_dbl, [:long, :long], :double
    ffi_func :rusp_rr_text, [:long, :long], :binstr
    ffi_func :rusp_rr_name, [:long, :long], :binstr
    ffi_func :rusp_rr_kind, [:long, :long], :long
    ffi_func :rusp_rr_aux, [:long, :long], :long
    ffi_func :rusp_rr_capture, [:long, :long], :long
    ffi_func :rusp_rr_rewind, [:long], :long
    ffi_func :rusp_sq_libversion, [], :str
    ffi_func :rusp_sq_threadsafe, [], :long
    ffi_func :rusp_sq_option, [:str], :long

    OK = 0
    ROW = 100
    DONE = 101
    # sqlite3_open_v2 flags
    OPEN_READONLY = 0x01
    OPEN_READWRITE = 0x02
    OPEN_CREATE = 0x04
    OPEN_URI = 0x40
    OPEN_NOMUTEX = 0x8000
    OPEN_EXRESCODE = 0x02000000
    # column types
    INTEGER = 1
    FLOAT = 2
    TEXT = 3
    BLOB = 4
    NULL = 5

    def self.version
      SQLite.rusp_sq_libversion
    end

    # The Rusp exception for a result code (primary code = low byte).
    #: (Integer, String) -> ActiveRecord::StatementInvalid
    def self.error_for(code, msg)
      case code & 0xff
      when 19
        case code
        when 2067, 1555 then RecordNotUnique.new(msg, code)   # SQLITE_CONSTRAINT_UNIQUE / _PRIMARYKEY
        when 1299 then NotNullViolation.new(msg, code)        # SQLITE_CONSTRAINT_NOTNULL
        when 787 then InvalidForeignKey.new(msg, code)        # SQLITE_CONSTRAINT_FOREIGNKEY
        when 275 then CheckViolation.new(msg, code)           # SQLITE_CONSTRAINT_CHECK
        else ConstraintError.new(msg, code)
        end
      when 5, 6 then BusyError.new(msg, code)
      when 14, 26 then CantOpenError.new(msg, code)
      when 1 then SQLError.new(msg, code)
      else SQLiteError.new(msg, code)
      end
    end

    # One prepared statement, cached by its connection for the connection's
    # life. Not re-entrant: a statement is stepped to the end (or reset)
    # before it runs again; Database#prepare hands out a fresh one while the
    # cached one is busy (a query run from inside another's row loop).
    class Statement
      attr_reader :handle, :sql, :db
      attr_accessor :busy
      # What the ORM worked out about this statement's columns, for the
      # model (by its TableInfo serial) that last loaded rows from it.
      attr_accessor :load_key, :load_map, :load_full
      # Record.load_joined's column segments for this statement's rows.
      attr_accessor :join_segs # Rusp::JoinSeg list (a boxed array: Record.load_joined sets and reads it)

      # @rbs @names: Array[String]?
      # @rbs @load_map: Array[Integer]?
      # @rbs @db: Rusp::SQLite::Database?

      #: (Rusp::SQLite::Database?, Integer, String) -> void
      def initialize(db, handle, sql)
        @db = db
        @handle = handle
        @sql = sql
        @busy = false
        @ncols = -1
        @names = nil
        @load_key = -1
        @load_map = nil
        @load_full = false
        @join_segs = Record.join_seg_list
        @remote = false
      end

      #: () -> Integer
      def column_count
        n = @ncols
        if n < 0
          n = SQLite.rusp_sq_column_count(@handle)
          @ncols = n
        end
        n
      end

      # Column names (as the result set has them), read once.
      #: () -> Array[String]
      def columns
        l = @names
        return l if l
        out = [""]
        out.clear
        n = column_count
        i = 0
        while i < n
          out << SQLite.rusp_sq_column_name(@handle, i)
          i += 1
        end
        @names = out
        out
      end

      def readonly?
        SQLite.rusp_sq_readonly(@handle) != 0
      end

      # Binds positional values (1-based in SQLite): Integer, Float, String
      # (an ASCII-8BIT String binds as a BLOB), true/false (1/0), nil, or
      # anything else as its to_s.
      def bind_all(values)
        h = @handle
        i = 0
        n = values.size
        while i < n
          bind(i + 1, values[i])
          i += 1
        end
        nil
      end

      def bind(i, v)
        h = @handle
        rc = 0
        if v.nil?
          rc = SQLite.rusp_sq_bind_null(h, i)
        elsif v.is_a?(Integer)
          rc = SQLite.rusp_sq_bind_int(h, i, v)
        elsif v.is_a?(String)
          # A NUL inside a String: TEXT is read back up to the first NUL
          # ("admin\0x" would come back as "admin" -- past a uniqueness
          # check), so such a value is stored as a BLOB, read back whole.
          rc = if (v.encoding == Encoding::BINARY && !v.ascii_only?) || !v.index("\0").nil?
                 SQLite.rusp_sq_bind_blob(h, i, v, v.bytesize)
               else
                 SQLite.rusp_sq_bind_text(h, i, v, v.bytesize)
               end
        elsif v.is_a?(Float)
          rc = SQLite.rusp_sq_bind_double(h, i, v)
        elsif v == true
          rc = SQLite.rusp_sq_bind_int(h, i, 1)
        elsif v == false
          rc = SQLite.rusp_sq_bind_int(h, i, 0)
        else
          s = v.to_s
          rc = SQLite.rusp_sq_bind_text(h, i, s, s.bytesize)
        end
        @db.check(rc) if rc != 0
        nil
      end

      # Advances to the next row: true for a row, false when done; raises
      # the mapped ActiveRecord::StatementInvalid on failure (the statement is reset).
      #: () -> bool
      def step
        return remote_step if @remote
        rc = SQLite.rusp_sq_step(@handle)
        return true if rc == ROW
        return false if rc == DONE
        SQLite.rusp_sq_reset(@handle)
        @busy = false
        raise @db.error(rc)
      end

      def reset
        @busy = false
        return remote_done if @remote
        SQLite.rusp_sq_reset(@handle)
        nil
      end

      #: (Integer) -> Integer
      def type(i)
        return SQLite.rusp_rr_type(@handle, i) if @remote
        SQLite.rusp_sq_column_type(@handle, i)
      end

      #: (Integer) -> Integer
      def int(i)
        return remote_int(i) if @remote
        SQLite.rusp_sq_column_int(@handle, i)
      end

      #: (Integer) -> Float
      def float(i)
        return remote_float(i) if @remote
        SQLite.rusp_sq_column_double(@handle, i)
      end

      #: (Integer) -> String
      def text(i)
        return remote_text(i) if @remote
        SQLite.rusp_sq_column_text(@handle, i)
      end

      #: (Integer) -> String
      def blob(i)
        return remote_text(i) if @remote
        SQLite.rusp_sq_column_blob(@handle, i)
      end

      # The column as the Ruby value SQLite's type says it is.
      #: (Integer) -> untyped
      def value(i)
        return remote_value(i) if @remote
        case SQLite.rusp_sq_column_type(@handle, i)
        when INTEGER then SQLite.rusp_sq_column_int(@handle, i)
        when FLOAT then SQLite.rusp_sq_column_double(@handle, i)
        when TEXT then SQLite.rusp_sq_column_text(@handle, i)
        when BLOB then SQLite.rusp_sq_column_blob(@handle, i)
        else nil
        end
      end

      # Appends the column as Rusp.json_value_into(out, value(i)) would,
      # without making a String of it (Relation#rusp_stream_json). (The C
      # writers read a remote statement's store too: its handle is tagged.)
      #: (String, Integer) -> void
      def json_into(out, i)
        if Native::INTERPRETED || SQLite.rusp_sq_json_col(out, @handle, i) < 0 # (an interpreter passes no String to C)
          Rusp.json_value_into(out, value(i))
        end
        nil
      end

      # A row's run of JSON cells in one call (Record.json_cells_into):
      # 0, -1 when nothing was written (take the generic path), -2 when a
      # buffer stopped growing part way (an error, as a failed append is).
      #: (String, Integer, String) -> Integer
      def json_cells_into(out, o, desc)
        return -1 if @remote || Native::INTERPRETED
        SQLite.rusp_sq_json_cells(out, @handle, o, desc)
      end

      # out << key, then the column as json_into writes it (one call).
      #: (String, String, Integer) -> void
      def json_kv_into(out, key, i)
        r = Native::INTERPRETED ? -1 : SQLite.rusp_sq_json_kv(out, @handle, i, key, key.bytesize)
        if r == -1
          out << key
          Rusp.json_value_into(out, value(i))
        elsif r == -2
          Rusp.json_value_into(out, value(i))
        end
        nil
      end

      # Appends the column as `<%= value(i) %>` would (Rusp.out_into),
      # without making a String of it (a streamed template loop).
      #: (String, Integer) -> void
      def html_into(out, i)
        if Native::INTERPRETED || SQLite.rusp_sq_html_col(out, @handle, i) < 0
          Rusp.out_into(out, value(i))
        end
        nil
      end

      # Appends `<%= value(i).to_s[a, b] %>` (Rusp.out_into), reading an
      # ASCII TEXT cell in place.
      #: (String, Integer, Integer, Integer) -> void
      def html_slice_into(out, i, a, b)
        if Native::INTERPRETED || SQLite.rusp_sq_html_slice(out, @handle, i, a, b) < 0
          Rusp.out_into(out, str_at(i)[a, b])
        end
        nil
      end

      # value(i).to_s, typed (a TEXT cell is read as it is).
      #: (Integer) -> String
      def str_at(i)
        return value(i).to_s if @remote
        t = SQLite.rusp_sq_column_type(@handle, i)
        return SQLite.rusp_sq_column_text(@handle, i) if t == TEXT
        return "" if t == NULL
        value(i).to_s
      end

      # Integer column, nil for NULL (a TEXT holding digits is converted).
      #: (Integer) -> Integer?
      def int_or_nil(i)
        t = type(i)
        return nil if t == NULL
        int(i)
      end

      # TEXT column (or anything as its text), nil for NULL.
      #: (Integer) -> String?
      def text_or_nil(i)
        t = type(i)
        return nil if t == NULL
        text(i)
      end

      def finalize
        SQLite.rusp_sq_finalize(@handle) unless @remote
        @handle = 0
        nil
      end

      # ---- remote mode: a statement of the PostgreSQL or MySQL adapter ----
      #
      # The same object the ORM reads rows from, so record loading stays one
      # monomorphic loop for every adapter: the adapter runs the statement
      # and buffers the whole result in the C store this statement's handle
      # names (rusp_rr_* above: the cells' bytes, and per cell a SQLite
      # type code -- INTEGER, FLOAT, TEXT, BLOB or NULL -- with integers and
      # doubles decoded), and step/type/value read it back. The output
      # writers (html_into, json_kv_into, a compiled streamed row) read a
      # cell's bytes in place, as they read SQLite's. On SQLite every reader
      # costs one extra test of a boolean ivar.

      # @rbs @rparams: Array[Integer]
      # @rbs @rctypes: Array[Integer]
      # @rbs @rcflags: Array[Integer]

      # Protocol state the adapter keeps on its cached statement: the
      # server-side statement (PostgreSQL name / MySQL id), parameter types,
      # column types and flags (OIDs, or MySQL type codes and flags).
      attr_accessor :rname, :rid, :rnparams, :rready, :rtranslated, :rcount
      # PostgreSQL: the start of the statement's Bind message (made once).
      attr_accessor :rhead
      # A copy sharing another statement's server-side statement
      # (RemoteBase#clone_of); may it be pipelined (-1 not known yet, 0, 1).
      attr_accessor :rclone, :rpipe
      attr_reader :rparams, :rctypes, :rcflags

      #: (String, String) -> Rusp::SQLite::Statement
      def self.remote(sql, translated)
        st = Statement.new(nil, 0, sql)
        st.remote_init(translated)
        st
      end

      #: (String) -> void
      def remote_init(translated)
        @remote = true
        @rtranslated = translated
        @rname = ""
        @rhead = "".b
        @rclone = false
        @rpipe = -1
        @rid = 0
        @rnparams = -1
        @rready = false
        @rcount = 0
        @rparams = [0]
        @rparams.clear
        @rctypes = [0]
        @rctypes.clear
        @rcflags = [0]
        @rcflags.clear
        @handle = SQLite.rusp_rr_new
        raise Error, "out of memory for a database result" if @handle == 0
        @ncols = 0
        @names = [""].first(0)
        nil
      end

      #: () -> bool
      def remote?
        @remote
      end

      # Becomes a copy of `s`, a prepared statement of the same SQL: the same
      # server-side statement, its own result store.
      #: (Rusp::SQLite::Statement) -> void
      def remote_clone_from(s)
        @rclone = true
        @rname = s.rname
        @rhead = s.rhead
        @rid = s.rid
        @rnparams = s.rnparams
        @rpipe = s.rpipe
        p = @rparams
        p.clear
        s.rparams.each { |x| p << x }
        t = @rctypes
        t.clear
        s.rctypes.each { |x| t << x }
        k = @rcflags
        k.clear
        s.rcflags.each { |x| k << x }
        remote_columns(s.columns)
        i = 0
        while i < k.size
          remote_kind(i, k[i], 0)
          i += 1
        end
        @rready = s.rready
        nil
      end

      # The current row, appended to the C row store `h` (the query cache):
      # false when it could not be.
      #: (Integer) -> bool
      def capture_into(h)
        SQLite.rusp_rr_capture(h, @handle) == 0
      end

      # Becomes a reader of the rows kept in the C row store `h`, with the
      # columns `names` (the query cache's answer, read by the same row
      # loop as a fresh result). The store stays its owner's: reset or
      # free is never called on it through this statement.
      #: (Integer, Array[String]) -> void
      def read_rows(h, names)
        @remote = true
        @handle = h
        @names = names
        @ncols = names.size
        @load_key = -1
        @load_map = nil
        @load_full = false
        SQLite.rusp_rr_rewind(h)
        nil
      end

      # The result store is no longer needed (a statement dropped from its
      # connection's cache).
      #: () -> void
      def remote_free
        return nil unless @remote
        SQLite.rusp_rr_free(@handle)
        @handle = 0 # (a new store is made if the statement runs again)
        nil
      end

      # The C store, made again after remote_free.
      #: () -> Integer
      def remote_store
        h = @handle
        return h if h != 0
        h = SQLite.rusp_rr_new
        raise Error, "out of memory for a database result" if h == 0
        SQLite.rusp_rr_set_ncols(h, @ncols)
        @handle = h
        h
      end

      # The result's columns (names), as the adapter describes them; types
      # and flags go to rctypes/rcflags.
      #: (Array[String]) -> void
      def remote_columns(names)
        # MySQL sends the columns with every execution: the same ones keep
        # the ORM's column map
        cur = @names
        return nil if !cur.nil? && @ncols == names.size && cur == names
        @names = names
        @ncols = names.size
        @load_key = -1
        @load_map = nil
        SQLite.rusp_rr_set_ncols(remote_store, names.size)
        nil
      end

      # Column i is decoded by the adapter's `kind` (and `aux`): kept in the
      # C store for the adapters' row parsers.
      #: (Integer, Integer, Integer) -> void
      def remote_kind(i, kind, aux)
        SQLite.rusp_rr_set_kind(remote_store, i, kind, aux)
        nil
      end

      # A fresh result: no rows yet.
      #: () -> void
      def remote_begin
        SQLite.rusp_rr_begin(remote_store)
        nil
      end

      # One cell of the row being added (type: INTEGER, FLOAT, TEXT, BLOB, NULL).
      #: (String, Integer) -> void
      def remote_cell(v, t)
        raise Error, "out of memory for a database result" if SQLite.rusp_rr_add_text(@handle, v, v.bytesize, t) < 0
        nil
      end

      # An INTEGER cell the adapter has decoded: kept as the Integer (no
      # String made, none parsed when it is read).
      #: (Integer) -> void
      def remote_int_cell(n)
        raise Error, "out of memory for a database result" if SQLite.rusp_rr_add_int(@handle, n) < 0
        nil
      end

      # A FLOAT cell the adapter has decoded.
      #: (Float) -> void
      def remote_float_cell(f)
        raise Error, "out of memory for a database result" if SQLite.rusp_rr_add_dbl(@handle, f) < 0
        nil
      end

      # A NULL cell.
      #: () -> void
      def remote_null_cell
        raise Error, "out of memory for a database result" if SQLite.rusp_rr_add_null(@handle) < 0
        nil
      end

      #: () -> void
      def remote_row_done
        SQLite.rusp_rr_row_done(@handle)
        nil
      end

      #: () -> Integer
      def remote_rows
        SQLite.rusp_rr_rows(@handle)
      end

      #: () -> bool
      def remote_step
        SQLite.rusp_rr_step(@handle) == 1
      end

      #: () -> void
      def remote_done
        SQLite.rusp_rr_begin(@handle)
        nil
      end

      # The bytes of a cell kept as its text, as a String of its type's
      # encoding (TEXT UTF-8, anything else binary).
      #: (Integer, Integer) -> String
      def remote_bytes(i, t)
        s = SQLite.rusp_rr_text(@handle, i)
        t == BLOB ? s : s.force_encoding(Encoding::UTF_8)
      end

      #: (Integer) -> Integer
      def remote_int(i)
        h = @handle
        t = SQLite.rusp_rr_type(h, i)
        return 0 if t == NULL
        num = SQLite.rusp_rr_num(h, i)
        return SQLite.rusp_rr_int(h, i) if num == 1
        return SQLite.rusp_rr_dbl(h, i).to_i if num == 2
        t == FLOAT ? remote_bytes(i, t).to_f.to_i : remote_bytes(i, t).to_i
      end

      #: (Integer) -> Float
      def remote_float(i)
        h = @handle
        t = SQLite.rusp_rr_type(h, i)
        return 0.0 if t == NULL
        num = SQLite.rusp_rr_num(h, i)
        return SQLite.rusp_rr_int(h, i).to_f if num == 1
        return SQLite.rusp_rr_dbl(h, i) if num == 2
        remote_bytes(i, t).to_f
      end

      # A cell's text (an INTEGER kept as an Integer, in decimal; NULL "").
      #: (Integer) -> String
      def remote_text(i)
        h = @handle
        t = SQLite.rusp_rr_type(h, i)
        return "" if t == NULL
        num = SQLite.rusp_rr_num(h, i)
        return SQLite.rusp_rr_int(h, i).to_s if num == 1
        return SQLite.rusp_rr_dbl(h, i).to_s if num == 2
        remote_bytes(i, t)
      end

      def remote_value(i)
        h = @handle
        t = SQLite.rusp_rr_type(h, i)
        case t
        when INTEGER
          SQLite.rusp_rr_num(h, i) == 1 ? SQLite.rusp_rr_int(h, i) : remote_bytes(i, t).to_i
        when FLOAT
          SQLite.rusp_rr_num(h, i) == 2 ? SQLite.rusp_rr_dbl(h, i) : remote_bytes(i, t).to_f
        when TEXT, BLOB then remote_bytes(i, t)
        else nil
        end
      end
    end

    # A connection. Statements are prepared once per distinct SQL text and
    # kept (SQLITE_PREPARE_PERSISTENT) until the connection closes.
    class Database
      attr_reader :path, :handle

      # readonly: opens without write access (the file must exist).
      def initialize(path, readonly: false, busy_timeout: 5000, wal: true, foreign_keys: true)
        @path = path
        @stmts = Database.stmt_table
        flags = readonly ? OPEN_READONLY : (OPEN_READWRITE | OPEN_CREATE)
        flags |= OPEN_URI if path.start_with?("file:")
        h = SQLite.rusp_sq_open(path, flags)
        raise CantOpenError.new("out of memory opening #{path}", 7) if h == 0
        @handle = h
        rc = SQLite.rusp_sq_errcode(h)
        if rc != 0
          e = SQLite.error_for(rc, "unable to open database file #{path}: " + SQLite.rusp_sq_errmsg(h))
          SQLite.rusp_sq_close(h)
          @handle = 0
          raise e
        end
        SQLite.rusp_sq_busy_timeout(h, busy_timeout)
        @busy_ms = busy_timeout
        unless readonly
          exec("PRAGMA journal_mode = WAL") if wal
          exec("PRAGMA synchronous = NORMAL")
        end
        # The supervisor checkpoints (Rusp::DB.master_checkpoint): the
        # automatic checkpoint is the safety net for a log it cannot keep
        # short (~40 MB at 4 KB pages).
        exec("PRAGMA wal_autocheckpoint = 10000") if !readonly && $rusp_db_ckpt_master
        # Group commit (RUSP_WRITE_BATCH=1) runs each transaction of a batch
        # in a savepoint; SQLite keeps what a savepoint may need to undo in a
        # sub-journal, which spills to a temporary file past 64 KB unless temp
        # files live in memory (a 64-post batch: 91 -> 32 us per post).
        exec("PRAGMA temp_store = MEMORY") if !readonly && ENV["RUSP_WRITE_BATCH"] == "1"
        exec("PRAGMA foreign_keys = ON") if foreign_keys
      end

      #: () -> Hash[String, Rusp::SQLite::Statement]
      def self.stmt_table
        {}
      end

      def closed?
        @handle == 0
      end

      # Finalizes every cached statement and closes the connection.
      def close
        return nil if @handle == 0
        @stmts.each_value { |s| s.finalize }
        @stmts.clear
        SQLite.rusp_sq_close(@handle)
        @handle = 0
        nil
      end

      # The cached statement for `sql` (prepared on first use). A statement
      # still being stepped (nested use of the same SQL) gets a one-off
      # copy, which `release` finalizes.
      #: (String) -> Rusp::SQLite::Statement
      def prepare(sql)
        s = @stmts[sql]
        if s
          return s unless s.busy
          return Statement.new(self, prepare_handle(sql), sql)
        end
        s = Statement.new(self, prepare_handle(sql), sql)
        @stmts[sql] = s
        s
      end

      # Done with a statement from prepare: reset (cached) or finalized (one-off).
      def release(st)
        if @stmts[st.sql].equal?(st)
          st.reset
        else
          st.finalize
        end
        nil
      end

      # Finalizes the cached statements (those not being stepped) once the
      # cache holds more than `limit`.
      def trim_cache(limit)
        return nil if @stmts.size <= limit
        keep = Database.stmt_table
        @stmts.each do |sql, s|
          if s.busy
            keep[sql] = s
          else
            s.finalize
          end
        end
        @stmts = keep
        nil
      end

      def cached_statements
        @stmts.size
      end

      #: (String) -> Integer
      def prepare_handle(sql)
        raise SQLiteError.new("database is closed", 21) if @handle == 0
        h = SQLite.rusp_sq_prepare(@handle, sql, sql.bytesize)
        if h == 0
          e = error(SQLite.rusp_sq_errcode(@handle))
          e.sql_offset = SQLite.rusp_sq_error_offset(@handle)
          raise e
        end
        h
      end

      # Wait for a lock another connection holds up to ms (0: not at all;
      # -1: the connection's busy timeout), as a write the event loop can
      # park does.
      def busy_wait_ms(ms)
        SQLite.rusp_sq_busy_timeout(@handle, ms < 0 ? @busy_ms : ms)
        nil
      end

      # One statement with no binds and no rows, through the statement
      # cache (BEGIN IMMEDIATE, COMMIT: parsed once per connection).
      def exec_cached(sql)
        st = prepare(sql)
        st.busy = true
        begin
          st.step
        ensure
          release(st)
        end
        nil
      end

      # Runs one or more statements (no binds, no rows).
      def exec(sql)
        rc = SQLite.rusp_sq_exec(@handle, sql)
        raise error(rc) if rc != 0
        nil
      end

      # The SQLite exception for `rc` with this connection's message.
      #: (Integer) -> ActiveRecord::StatementInvalid
      def error(rc)
        code = SQLite.rusp_sq_errcode(@handle)
        code = rc if code == 0
        SQLite.error_for(code, SQLite.rusp_sq_errmsg(@handle))
      end

      def check(rc)
        raise error(rc) if rc != 0
        nil
      end

      def changes
        SQLite.rusp_sq_changes(@handle)
      end

      def version
        SQLite.rusp_sq_version(@handle)
      end

      def last_insert_row_id
        SQLite.rusp_sq_last_insert_rowid(@handle)
      end

      # Not inside an explicit transaction.
      def autocommit?
        SQLite.rusp_sq_autocommit(@handle) != 0
      end

      # Rows as Hashes keyed by column name (the generic, slower form; the
      # ORM reads statements directly).
      #: (String, ?Array[untyped]) -> Array[Hash[String, untyped]]
      def execute(sql, binds = [])
        st = prepare(sql)
        st.busy = true
        out = Database.row_list
        begin
          st.bind_all(binds) unless binds.empty?
          names = st.columns
          n = names.size
          while st.step
            row = Database.new_row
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

      #: () -> Array[Hash[String, untyped]]
      def self.row_list
        l = [new_row]
        l.clear
        l
      end

      #: () -> Hash[String, untyped]
      def self.new_row
        h = { "" => nil }
        h.delete("")
        h
      end

      # The first column of the first row (or nil).
      def get_first_value(sql, binds = [])
        st = prepare(sql)
        st.busy = true
        v = nil
        begin
          st.bind_all(binds) unless binds.empty?
          v = st.value(0) if st.step
        ensure
          release(st)
        end
        v
      end
    end
  end
end
