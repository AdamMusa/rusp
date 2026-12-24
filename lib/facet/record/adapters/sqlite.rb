# Facet::SQLite -- Facet's own binding to SQLite's C API.
#
# The database engine is the SQLite amalgamation vendored in
# vendor/sqlite (public domain), compiled once into
# build/sqlite/libfacet_sqlite3.a by the `facet` CLI (cli/build.sh, or the
# first `facet build`) and linked into every database app with
# `spinel --link`. It is built with SQLITE_THREADSAFE=0 (each worker
# process is single-threaded; multi-loop workers serialize every call with
# Facet.synchronize), FTS5, WAL with synchronous=NORMAL by default, no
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
module Facet
  # Errors from SQLite, by primary result code.
  class SQLiteError < Error
    attr_reader :code
    # The SQLSTATE of a PostgreSQL error ("23505"), the SQL state of a
    # MySQL one, "" for SQLite.
    attr_accessor :sql_state
    def initialize(msg = "SQLite error", code = 1)
      super(msg)
      @code = code
      @sql_state = ""
    end
  end
  # UNIQUE / NOT NULL / CHECK / FOREIGN KEY violations (SQLITE_CONSTRAINT).
  class ConstraintError < SQLiteError; end
  # The kinds of constraint violation, by extended result code (Active
  # Record's names: ActiveRecord::RecordNotUnique is Facet::RecordNotUnique).
  class RecordNotUnique < ConstraintError; end
  class NotNullViolation < ConstraintError; end
  class InvalidForeignKey < ConstraintError; end
  class CheckViolation < ConstraintError; end
  # The database is locked by another connection (SQLITE_BUSY / SQLITE_LOCKED)
  # for longer than the busy timeout.
  class BusyError < SQLiteError; end
  # A statement SQLite cannot prepare: a syntax error, an unknown table or column.
  class SQLError < SQLiteError; end
  # A database file that cannot be opened (SQLITE_CANTOPEN), or is not one.
  class CantOpenError < SQLiteError; end

  module SQLite
    ffi_lib "facet_sqlite3"
    ffi_source <<~C
      #include <stdint.h>
      #include <string.h>
      #include <stdlib.h>
      #include <unistd.h>
      /* The parts of sqlite3.h this binding uses, declared here so the
         generated program needs no include path (vendor/sqlite/sqlite3.h
         is the reference). */
      typedef struct sqlite3 sqlite3;
      typedef struct sqlite3_stmt sqlite3_stmt;
      typedef long long facet_sq_i64;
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
      extern int sqlite3_bind_int64(sqlite3_stmt *, int, facet_sq_i64);
      extern int sqlite3_bind_double(sqlite3_stmt *, int, double);
      extern int sqlite3_bind_text(sqlite3_stmt *, int, const char *, int, void (*)(void *));
      extern int sqlite3_bind_blob(sqlite3_stmt *, int, const void *, int, void (*)(void *));
      extern int sqlite3_bind_null(sqlite3_stmt *, int);
      extern int sqlite3_bind_parameter_count(sqlite3_stmt *);
      extern int sqlite3_column_count(sqlite3_stmt *);
      extern int sqlite3_column_type(sqlite3_stmt *, int);
      extern facet_sq_i64 sqlite3_column_int64(sqlite3_stmt *, int);
      extern double sqlite3_column_double(sqlite3_stmt *, int);
      extern const unsigned char *sqlite3_column_text(sqlite3_stmt *, int);
      extern const void *sqlite3_column_blob(sqlite3_stmt *, int);
      extern int sqlite3_column_bytes(sqlite3_stmt *, int);
      extern const char *sqlite3_column_name(sqlite3_stmt *, int);
      extern const char *sqlite3_column_decltype(sqlite3_stmt *, int);
      extern int sqlite3_stmt_readonly(sqlite3_stmt *);
      extern int sqlite3_changes(sqlite3 *);
      extern facet_sq_i64 sqlite3_total_changes64(sqlite3 *);
      extern facet_sq_i64 sqlite3_last_insert_rowid(sqlite3 *);
      extern int sqlite3_errcode(sqlite3 *);
      extern int sqlite3_extended_errcode(sqlite3 *);
      extern const char *sqlite3_errmsg(sqlite3 *);
      extern int sqlite3_get_autocommit(sqlite3 *);
      extern const char *sqlite3_libversion(void);
      extern int sqlite3_threadsafe(void);
      extern int sqlite3_compileoption_used(const char *);

      #define FACET_SQ_TRANSIENT ((void (*)(void *))-1)
      #define FACET_SQ_DB(h) ((sqlite3 *)(intptr_t)(h))
      #define FACET_SQ_ST(h) ((sqlite3_stmt *)(intptr_t)(h))

      /* Opens a database; answers the handle, or 0 when SQLite could not
         even allocate one. A failed open still answers a handle: the caller
         reads the error from it, then closes it. */
      long facet_sq_open(const char *path, long flags) {
        sqlite3 *db = NULL;
        sqlite3_open_v2(path, &db, (int)flags, NULL);
        if (db) sqlite3_extended_result_codes(db, 1);
        return (long)(intptr_t)db;
      }
      long facet_sq_close(long db) { return sqlite3_close_v2(FACET_SQ_DB(db)); }
      /* Waiting for a lock another connection holds (another worker's
         write): SQLite's own handler sleeps 1, 2, 5, 10, ... ms, so a write
         that meets another one waits milliseconds for a lock that is free
         again within tens of microseconds, and the worker's other
         connections wait with it. This one sleeps 25 us, doubling up to
         1 ms, until the timeout (`arg`, in ms) has passed. */
      static int facet_sq_busy_wait(void *arg, int count) {
        long limit = (long)(intptr_t)arg * 1000;
        long spent = count < 6 ? 25L * ((1L << count) - 1) : 1575L + (long)(count - 6) * 1000L;
        long d = count < 6 ? (25L << count) : 1000L;
        if (spent >= limit) return 0;
        if (spent + d > limit) d = limit - spent;
        usleep((useconds_t)d);
        return 1;
      }
      long facet_sq_busy_timeout(long db, long ms) {
        if (ms <= 0) return sqlite3_busy_timeout(FACET_SQ_DB(db), 0);
        return sqlite3_busy_handler(FACET_SQ_DB(db), facet_sq_busy_wait, (void *)(intptr_t)ms);
      }
      long facet_sq_exec(long db, const char *sql) { return sqlite3_exec(FACET_SQ_DB(db), sql, NULL, NULL, NULL); }
      long facet_sq_errcode(long db) { return sqlite3_extended_errcode(FACET_SQ_DB(db)); }
      const char *facet_sq_errmsg(long db) { return sqlite3_errmsg(FACET_SQ_DB(db)); }
      long facet_sq_changes(long db) { return sqlite3_changes(FACET_SQ_DB(db)); }
      /* The writers' queue (DB.transaction): an flock on PATH, opened once
         per process (a forked worker opens its own: flock belongs to the
         open file, which a fork would share). on=1 waits for it, 0 frees it. */
      #include <sys/file.h>
      #include <fcntl.h>
      #include <errno.h>
      static long facet_sq_wl_fd = -1;
      static long facet_sq_wl_pid = 0;
      long facet_sq_wlock(const char *path, long on) {
        long pid = (long)getpid();
        if (facet_sq_wl_fd < 0 || facet_sq_wl_pid != pid) {
          facet_sq_wl_fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
          facet_sq_wl_pid = pid;
        }
        if (facet_sq_wl_fd < 0) return -1;
        int rc;
        do { rc = flock((int)facet_sq_wl_fd, on ? LOCK_EX : LOCK_UN); } while (rc != 0 && errno == EINTR);
        return rc;
      }
      /* The database's version now: PRAGMA data_version (it changes when
         another connection -- another worker, another program -- commits;
         one cached statement, one step) and this connection's own row
         changes (sqlite3_total_changes64). Equal values mean the content is
         what it was. */
      static _Thread_local sqlite3 *facet_sq_dv_db = NULL;
      static _Thread_local sqlite3_stmt *facet_sq_dv_st = NULL;
      long facet_sq_version(long db) {
        sqlite3 *d = FACET_SQ_DB(db);
        if (facet_sq_dv_db != d || facet_sq_dv_st == NULL) {
          if (facet_sq_dv_st && facet_sq_dv_db == d) sqlite3_finalize(facet_sq_dv_st);
          facet_sq_dv_st = NULL;
          if (sqlite3_prepare_v3(d, "PRAGMA data_version", -1, 1, &facet_sq_dv_st, NULL) != 0) return -1;
          facet_sq_dv_db = d;
        }
        long dv = 0;
        if (sqlite3_step(facet_sq_dv_st) == 100) dv = (long)sqlite3_column_int64(facet_sq_dv_st, 0);
        sqlite3_reset(facet_sq_dv_st);
        return (long)(((unsigned long)dv << 40) ^ (unsigned long)sqlite3_total_changes64(d));
      }
      long facet_sq_last_insert_rowid(long db) { return (long)sqlite3_last_insert_rowid(FACET_SQ_DB(db)); }
      long facet_sq_autocommit(long db) { return sqlite3_get_autocommit(FACET_SQ_DB(db)); }

      /* A persistent prepared statement (it is cached for the life of the
         connection), or 0; *tail is not needed: one statement per call. */
      long facet_sq_prepare(long db, const char *sql, long len) {
        sqlite3_stmt *st = NULL;
        int rc = sqlite3_prepare_v3(FACET_SQ_DB(db), sql, (int)len, 0x01 /* SQLITE_PREPARE_PERSISTENT */, &st, NULL);
        if (rc != 0 || !st) { if (st) sqlite3_finalize(st); return 0; }
        return (long)(intptr_t)st;
      }
      long facet_sq_step(long st) { return sqlite3_step(FACET_SQ_ST(st)); }
      /* Ready for the next execution: reset, and bindings cleared. */
      long facet_sq_reset(long st) {
        int rc = sqlite3_reset(FACET_SQ_ST(st));
        sqlite3_clear_bindings(FACET_SQ_ST(st));
        return rc;
      }
      long facet_sq_finalize(long st) { return sqlite3_finalize(FACET_SQ_ST(st)); }
      long facet_sq_bind_int(long st, long i, long v) { return sqlite3_bind_int64(FACET_SQ_ST(st), (int)i, (facet_sq_i64)v); }
      long facet_sq_bind_double(long st, long i, double v) { return sqlite3_bind_double(FACET_SQ_ST(st), (int)i, v); }
      long facet_sq_bind_text(long st, long i, const char *s, long n) {
        return sqlite3_bind_text(FACET_SQ_ST(st), (int)i, s, (int)n, FACET_SQ_TRANSIENT);
      }
      long facet_sq_bind_blob(long st, long i, const char *s, long n) {
        return sqlite3_bind_blob(FACET_SQ_ST(st), (int)i, s, (int)n, FACET_SQ_TRANSIENT);
      }
      long facet_sq_bind_null(long st, long i) { return sqlite3_bind_null(FACET_SQ_ST(st), (int)i); }
      long facet_sq_param_count(long st) { return sqlite3_bind_parameter_count(FACET_SQ_ST(st)); }
      long facet_sq_column_count(long st) { return sqlite3_column_count(FACET_SQ_ST(st)); }
      long facet_sq_readonly(long st) { return sqlite3_stmt_readonly(FACET_SQ_ST(st)); }
      const char *facet_sq_column_name(long st, long i) {
        const char *n = sqlite3_column_name(FACET_SQ_ST(st), (int)i);
        return n ? n : "";
      }
      const char *facet_sq_column_decltype(long st, long i) {
        const char *n = sqlite3_column_decltype(FACET_SQ_ST(st), (int)i);
        return n ? n : "";
      }
      /* 1 INTEGER, 2 FLOAT, 3 TEXT, 4 BLOB, 5 NULL */
      long facet_sq_column_type(long st, long i) { return sqlite3_column_type(FACET_SQ_ST(st), (int)i); }
      long facet_sq_column_int(long st, long i) { return (long)sqlite3_column_int64(FACET_SQ_ST(st), (int)i); }
      double facet_sq_column_double(long st, long i) { return sqlite3_column_double(FACET_SQ_ST(st), (int)i); }
      /* TEXT is NUL-terminated and UTF-8: a :str return copies it. */
      const char *facet_sq_column_text(long st, long i) {
        const unsigned char *p = sqlite3_column_text(FACET_SQ_ST(st), (int)i);
        return p ? (const char *)p : "";
      }
      /* A BLOB, binary-safe (its length rides sp_ffi_bin_len). */
      const char *facet_sq_column_blob(long st, long i) {
        const void *p = sqlite3_column_blob(FACET_SQ_ST(st), (int)i);
        int n = sqlite3_column_bytes(FACET_SQ_ST(st), (int)i);
        sp_ffi_bin_len = p ? n : 0;
        return p ? (const char *)p : "";
      }
      /* Cells appended straight to an output buffer (Facet::Escape's
         writers, in the same program): the column's text is read in place,
         no String is made. -1 when the cell needs the generic path (a FLOAT
         or BLOB, a buffer that is not live) or under an interpreter. */
      #ifdef SP_RUNTIME_H
      extern long facet_html_append(const char *dst, const char *src, long n);
      extern long facet_json_str_append(const char *dst, const char *src, long n);
      extern long facet_int_append(const char *dst, long v);
      extern long facet_raw_append(const char *dst, const char *src, long n);
      /* TEXT as a :str return would read it: up to the first NUL. */
      static long facet_sq_text_len(const unsigned char *p, int n) {
        const void *z = n > 0 ? memchr(p, 0, (size_t)n) : NULL;
        return z ? (long)((const unsigned char *)z - p) : (long)n;
      }
      /* As Facet.json_value_into(out, value(i)). */
      long facet_sq_json_col(const char *dst, long st, long i) {
        sqlite3_stmt *s = FACET_SQ_ST(st);
        switch (sqlite3_column_type(s, (int)i)) {
          case 1: return facet_int_append(dst, (long)sqlite3_column_int64(s, (int)i));
          case 3: {
            const unsigned char *p = sqlite3_column_text(s, (int)i);
            int n = sqlite3_column_bytes(s, (int)i);
            if (!p) return facet_json_str_append(dst, "", 0);
            return facet_json_str_append(dst, (const char *)p, facet_sq_text_len(p, n));
          }
          case 5: return facet_raw_append(dst, "null", 4);
          default: return -1;
        }
      }
      extern void *facet_out_handle(const char *dst);
      extern const char *facet_str_bytes(void *h, long *len);
      /* JSON cells of one row in one call (Record.json_cells_into, a
         streamed to_json_with row): desc is a list of "KKK<key>CCCt" --
         the key's length in three digits, the key (raw: its comma, quotes
         and colon), the column (from o) in three digits, and t:
           p  the cell as it is (an integer, text or null)
           b  a boolean (an integer: 0 false, else true; or null)
           o  an included record: the key, then "null" when the column (its
              id) is NULL -- everything up to the matching 'e' is skipped --
              else "{"
           e  "}" (the end of an 'o')
           r  the key alone (literal text)
         Every cell that would be written is checked first: -1 with nothing
         written when one needs the generic path (a FLOAT or BLOB, a boolean
         that is not an integer) or a buffer is not live; -2 when a buffer
         stopped growing part way. */
      static long facet_sq_d3(const char *p) { return (p[0] - '0') * 100 + (p[1] - '0') * 10 + (p[2] - '0'); }
      extern char *facet_out_at(void *h);
      extern char *facet_out_need(void *h, char *w, long more);
      extern void facet_out_done(void *h, char *end);
      extern char *facet_out_json(void *h, char *w, const char *src, long n);
      static char *facet_sq_raw_at(void *h, char *w, const char *src, long n) {
        if (!(w = facet_out_need(h, w, n))) return NULL;
        memcpy(w, src, (size_t)n);
        return w + n;
      }
      long facet_sq_json_cells(const char *dst, long st, long o, const char *desc) {
        sqlite3_stmt *s = FACET_SQ_ST(st);
        void *dh = facet_out_handle(desc);
        void *h = facet_out_handle(dst);
        if (!dh || !h) return -1;
        long n = 0;
        const char *d = facet_str_bytes(dh, &n);
        /* written at w, counted only at the end: a cell that needs the
           generic path abandons the row with nothing written */
        char *w = facet_out_at(h);
        long i = 0;
        int skip = 0; /* depth inside a NULL 'o' */
        while (i + 7 <= n) {
          long kl = facet_sq_d3(d + i);
          if (i + 3 + kl + 4 > n) return -1;
          const char *key = d + i + 3;
          int col = (int)(o + facet_sq_d3(d + i + 3 + kl));
          char t = d[i + 3 + kl + 3];
          i += 3 + kl + 4;
          if (skip) {
            if (t == 'o') skip++;
            else if (t == 'e') skip--;
            continue;
          }
          if (kl > 0 && !(w = facet_sq_raw_at(h, w, key, kl))) return -1;
          int ty = (t == 'r' || t == 'e') ? 0 : sqlite3_column_type(s, col);
          switch (t) {
            case 'p':
            case 'b':
              if (ty == 5) {
                if (!(w = facet_sq_raw_at(h, w, "null", 4))) return -1;
              } else if (ty == 1) {
                long v = (long)sqlite3_column_int64(s, col);
                if (t == 'b') {
                  if (!(w = facet_sq_raw_at(h, w, v ? "true" : "false", v ? 4 : 5))) return -1;
                } else {
                  if (!(w = facet_out_need(h, w, 24))) return -1;
                  char tmp[24]; int k = 0;
                  unsigned long u = v < 0 ? 0UL - (unsigned long)v : (unsigned long)v;
                  do { tmp[k++] = (char)('0' + u % 10); u /= 10; } while (u);
                  if (v < 0) tmp[k++] = '-';
                  while (k) *w++ = tmp[--k];
                }
              } else if (ty == 3 && t == 'p') {
                const unsigned char *p = sqlite3_column_text(s, col);
                long len = p ? facet_sq_text_len(p, sqlite3_column_bytes(s, col)) : 0;
                if (!(w = facet_out_json(h, w, p ? (const char *)p : "", len))) return -1;
              } else {
                return -1; /* a FLOAT or BLOB, a boolean that is not an integer */
              }
              break;
            case 'o':
              if (ty == 5) {
                if (!(w = facet_sq_raw_at(h, w, "null", 4))) return -1;
                skip = 1;
              } else if (!(w = facet_sq_raw_at(h, w, "{", 1))) return -1;
              break;
            case 'e':
              if (!(w = facet_sq_raw_at(h, w, "}", 1))) return -1;
              break;
            default:
              break;
          }
        }
        facet_out_done(h, w);
        return 0;
      }
      /* key (raw) then the column as JSON; -2 when the key is written but
         the cell needs the generic path, -1 when nothing was written. */
      long facet_sq_json_kv(const char *dst, long st, long i, const char *key, long klen) {
        if (klen > 0 && facet_raw_append(dst, key, klen) < 0) return -1;
        long r = facet_sq_json_col(dst, st, i);
        return r < 0 ? -2 : r;
      }
      /* As Facet.out_into(out, value(i)): HTML-escaped text, an integer in
         decimal, nothing for NULL. */
      long facet_sq_html_col(const char *dst, long st, long i) {
        sqlite3_stmt *s = FACET_SQ_ST(st);
        switch (sqlite3_column_type(s, (int)i)) {
          case 1: return facet_int_append(dst, (long)sqlite3_column_int64(s, (int)i));
          case 3: {
            const unsigned char *p = sqlite3_column_text(s, (int)i);
            int n = sqlite3_column_bytes(s, (int)i);
            if (!p) return 0;
            return facet_html_append(dst, (const char *)p, facet_sq_text_len(p, n));
          }
          case 5: return 0;
          default: return -1;
        }
      }
      /* As `<%= value(i).to_s[a, b] %>` for a TEXT cell whose first a + b
         bytes are ASCII (characters are bytes there); -1 for anything else
         (the caller takes the generic path). */
      long facet_sq_html_slice(const char *dst, long st, long i, long a, long b) {
        sqlite3_stmt *s = FACET_SQ_ST(st);
        if (a < 0 || b < 0 || sqlite3_column_type(s, (int)i) != 3) return -1;
        const unsigned char *p = sqlite3_column_text(s, (int)i);
        if (!p) return -1;
        long n = facet_sq_text_len(p, sqlite3_column_bytes(s, (int)i));
        long end = a + b < n ? a + b : n;
        for (long k = 0; k < end; k++) if (p[k] >= 0x80) return -1;
        if (a >= n) return 0; /* nil or "": nothing written */
        return facet_html_append(dst, (const char *)p + a, end - a);
      }
      extern void *facet_out_handle(const char *dst);
      extern char *facet_out_at(void *h);
      extern char *facet_out_need(void *h, char *w, long more);
      extern void facet_out_done(void *h, char *end);
      extern char *facet_out_html(void *h, char *w, const char *src, long n);
      /* Pieces of a compiled streamed row (`facet build` writes one C
         function per run of a template loop: literals, cells): each
         answers the new write position, or NULL when the cell needs the
         generic path (a FLOAT or BLOB, a slice it cannot take in place)
         or the buffer cannot grow; the row is then abandoned unwritten. */
      char *facet_row_cell(void *h, char *w, long st, int col) {
        sqlite3_stmt *s = FACET_SQ_ST(st);
        int t = sqlite3_column_type(s, col);
        if (t == 3) {
          const unsigned char *p = sqlite3_column_text(s, col);
          if (!p) return w;
          return facet_out_html(h, w, (const char *)p, facet_sq_text_len(p, sqlite3_column_bytes(s, col)));
        }
        if (t == 1) {
          if (!(w = facet_out_need(h, w, 24))) return NULL;
          long v = (long)sqlite3_column_int64(s, col);
          char tmp[24]; int k = 0;
          unsigned long u = v < 0 ? 0UL - (unsigned long)v : (unsigned long)v;
          do { tmp[k++] = (char)('0' + u % 10); u /= 10; } while (u);
          if (v < 0) tmp[k++] = '-';
          while (k) *w++ = tmp[--k];
          return w;
        }
        if (t == 5) return w;
        return NULL;
      }
      char *facet_row_slice(void *h, char *w, long st, int col, long a, long b) {
        sqlite3_stmt *s = FACET_SQ_ST(st);
        if (sqlite3_column_type(s, col) != 3) return NULL;
        const unsigned char *p = sqlite3_column_text(s, col);
        if (!p) return NULL;
        long n = facet_sq_text_len(p, sqlite3_column_bytes(s, col));
        long end = a + b < n ? a + b : n;
        for (long k = 0; k < end; k++) if (p[k] >= 0x80) return NULL;
        if (a >= n) return w;
        return facet_out_html(h, w, (const char *)p + a, end - a);
      }
      /* A joined association's row is there (its id column is not NULL). */
      int facet_row_has(long st, int idcol) {
        return sqlite3_column_type(FACET_SQ_ST(st), idcol) != 5;
      }
      #else
      long facet_sq_html_slice(const char *dst, long st, long i, long a, long b) { (void)dst; (void)st; (void)i; (void)a; (void)b; return -1; }
      long facet_sq_json_col(const char *dst, long st, long i) { (void)dst; (void)st; (void)i; return -1; }
      long facet_sq_html_col(const char *dst, long st, long i) { (void)dst; (void)st; (void)i; return -1; }
      long facet_sq_json_kv(const char *dst, long st, long i, const char *key, long klen) { (void)dst; (void)st; (void)i; (void)key; (void)klen; return -1; }
      long facet_sq_json_cells(const char *dst, long st, long o, const char *desc) { (void)dst; (void)st; (void)o; (void)desc; return -1; }
      #endif
      const char *facet_sq_libversion(void) { return sqlite3_libversion(); }
      long facet_sq_threadsafe(void) { return sqlite3_threadsafe(); }
      long facet_sq_option(const char *name) { return sqlite3_compileoption_used(name); }
    C

    ffi_func :facet_sq_open, [:str, :long], :long
    ffi_func :facet_sq_close, [:long], :long
    ffi_func :facet_sq_busy_timeout, [:long, :long], :long
    ffi_func :facet_sq_exec, [:long, :str], :long
    ffi_func :facet_sq_errcode, [:long], :long
    ffi_func :facet_sq_errmsg, [:long], :str
    ffi_func :facet_sq_changes, [:long], :long
    ffi_func :facet_sq_wlock, [:str, :long], :long
    ffi_func :facet_sq_version, [:long], :long
    ffi_func :facet_sq_last_insert_rowid, [:long], :long
    ffi_func :facet_sq_autocommit, [:long], :long
    ffi_func :facet_sq_prepare, [:long, :str, :long], :long
    ffi_func :facet_sq_step, [:long], :long
    ffi_func :facet_sq_reset, [:long], :long
    ffi_func :facet_sq_finalize, [:long], :long
    ffi_func :facet_sq_bind_int, [:long, :long, :long], :long
    ffi_func :facet_sq_bind_double, [:long, :long, :double], :long
    ffi_func :facet_sq_bind_text, [:long, :long, :str, :long], :long
    ffi_func :facet_sq_bind_blob, [:long, :long, :str, :long], :long
    ffi_func :facet_sq_bind_null, [:long, :long], :long
    ffi_func :facet_sq_param_count, [:long], :long
    ffi_func :facet_sq_column_count, [:long], :long
    ffi_func :facet_sq_readonly, [:long], :long
    ffi_func :facet_sq_column_name, [:long, :long], :str
    ffi_func :facet_sq_column_decltype, [:long, :long], :str
    ffi_func :facet_sq_column_type, [:long, :long], :long
    ffi_func :facet_sq_column_int, [:long, :long], :long
    ffi_func :facet_sq_column_double, [:long, :long], :double
    ffi_func :facet_sq_column_text, [:long, :long], :str
    ffi_func :facet_sq_column_blob, [:long, :long], :binstr
    ffi_func :facet_sq_json_col, [:ptr, :long, :long], :long
    ffi_func :facet_sq_html_col, [:ptr, :long, :long], :long
    ffi_func :facet_sq_json_kv, [:ptr, :long, :long, :ptr, :long], :long
    ffi_func :facet_sq_json_cells, [:ptr, :long, :long, :ptr], :long
    ffi_func :facet_sq_html_slice, [:ptr, :long, :long, :long, :long], :long
    ffi_func :facet_sq_libversion, [], :str
    ffi_func :facet_sq_threadsafe, [], :long
    ffi_func :facet_sq_option, [:str], :long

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
      SQLite.facet_sq_libversion
    end

    # The Facet exception for a result code (primary code = low byte).
    #: (Integer, String) -> Facet::SQLiteError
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
      # The cell text of a remote INTEGER kept as an Integer, and of NULL
      # (remote_int_cell, remote_null_cell): never read as text.
      INT_CELL = "(facet: an Integer cell)".freeze

      attr_reader :handle, :sql, :db
      attr_accessor :busy
      # What the ORM worked out about this statement's columns, for the
      # model (by its TableInfo serial) that last loaded rows from it.
      attr_accessor :load_key, :load_map, :load_full
      # Record.load_joined's column segments for this statement's rows.
      attr_accessor :join_segs

      # @rbs @join_segs: Array[Facet::JoinSeg]

      # @rbs @names: Array[String]?
      # @rbs @load_map: Array[Integer]?
      # @rbs @db: Facet::SQLite::Database?

      #: (Facet::SQLite::Database?, Integer, String) -> void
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
          n = SQLite.facet_sq_column_count(@handle)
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
          out << SQLite.facet_sq_column_name(@handle, i)
          i += 1
        end
        @names = out
        out
      end

      def readonly?
        SQLite.facet_sq_readonly(@handle) != 0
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
          rc = SQLite.facet_sq_bind_null(h, i)
        elsif v.is_a?(Integer)
          rc = SQLite.facet_sq_bind_int(h, i, v)
        elsif v.is_a?(String)
          # A NUL inside a String: TEXT is read back up to the first NUL
          # ("admin\0x" would come back as "admin" -- past a uniqueness
          # check), so such a value is stored as a BLOB, read back whole.
          rc = if (v.encoding == Encoding::BINARY && !v.ascii_only?) || !v.index("\0").nil?
                 SQLite.facet_sq_bind_blob(h, i, v, v.bytesize)
               else
                 SQLite.facet_sq_bind_text(h, i, v, v.bytesize)
               end
        elsif v.is_a?(Float)
          rc = SQLite.facet_sq_bind_double(h, i, v)
        elsif v == true
          rc = SQLite.facet_sq_bind_int(h, i, 1)
        elsif v == false
          rc = SQLite.facet_sq_bind_int(h, i, 0)
        else
          s = v.to_s
          rc = SQLite.facet_sq_bind_text(h, i, s, s.bytesize)
        end
        @db.check(rc) if rc != 0
        nil
      end

      # Advances to the next row: true for a row, false when done; raises
      # the mapped Facet::SQLiteError on failure (the statement is reset).
      #: () -> bool
      def step
        return remote_step if @remote
        rc = SQLite.facet_sq_step(@handle)
        return true if rc == ROW
        return false if rc == DONE
        SQLite.facet_sq_reset(@handle)
        @busy = false
        raise @db.error(rc)
      end

      def reset
        @busy = false
        return remote_done if @remote
        SQLite.facet_sq_reset(@handle)
        nil
      end

      #: (Integer) -> Integer
      def type(i)
        return @rtypes[@rbase + i] if @remote
        SQLite.facet_sq_column_type(@handle, i)
      end

      #: (Integer) -> Integer
      def int(i)
        return remote_int(i) if @remote
        SQLite.facet_sq_column_int(@handle, i)
      end

      #: (Integer) -> Float
      def float(i)
        return remote_float(i) if @remote
        SQLite.facet_sq_column_double(@handle, i)
      end

      #: (Integer) -> String
      def text(i)
        return remote_text(i) if @remote
        SQLite.facet_sq_column_text(@handle, i)
      end

      #: (Integer) -> String
      def blob(i)
        return remote_text(i) if @remote
        SQLite.facet_sq_column_blob(@handle, i)
      end

      # The column as the Ruby value SQLite's type says it is.
      #: (Integer) -> untyped
      def value(i)
        return remote_value(i) if @remote
        case SQLite.facet_sq_column_type(@handle, i)
        when INTEGER then SQLite.facet_sq_column_int(@handle, i)
        when FLOAT then SQLite.facet_sq_column_double(@handle, i)
        when TEXT then SQLite.facet_sq_column_text(@handle, i)
        when BLOB then SQLite.facet_sq_column_blob(@handle, i)
        else nil
        end
      end

      # Appends the column as Facet.json_value_into(out, value(i)) would,
      # without making a String of it (Relation#facet_stream_json).
      #: (String, Integer) -> void
      def json_into(out, i)
        if @remote || SQLite.facet_sq_json_col(out, @handle, i) < 0
          Facet.json_value_into(out, value(i))
        end
        nil
      end

      # A row's run of JSON cells in one call (Record.json_cells_into):
      # 0, -1 when nothing was written (take the generic path), -2 when a
      # buffer stopped growing part way (an error, as a failed append is).
      #: (String, Integer, String) -> Integer
      def json_cells_into(out, o, desc)
        return -1 if @remote
        SQLite.facet_sq_json_cells(out, @handle, o, desc)
      end

      # out << key, then the column as json_into writes it (one call).
      #: (String, String, Integer) -> void
      def json_kv_into(out, key, i)
        r = @remote ? -1 : SQLite.facet_sq_json_kv(out, @handle, i, key, key.bytesize)
        if r == -1
          out << key
          Facet.json_value_into(out, value(i))
        elsif r == -2
          Facet.json_value_into(out, value(i))
        end
        nil
      end

      # Appends the column as `<%= value(i) %>` would (Facet.out_into),
      # without making a String of it (a streamed template loop).
      #: (String, Integer) -> void
      def html_into(out, i)
        if @remote || SQLite.facet_sq_html_col(out, @handle, i) < 0
          Facet.out_into(out, value(i))
        end
        nil
      end

      # Appends `<%= value(i).to_s[a, b] %>` (Facet.out_into), reading an
      # ASCII TEXT cell in place.
      #: (String, Integer, Integer, Integer) -> void
      def html_slice_into(out, i, a, b)
        if @remote || SQLite.facet_sq_html_slice(out, @handle, i, a, b) < 0
          Facet.out_into(out, str_at(i)[a, b])
        end
        nil
      end

      # value(i).to_s, typed (a TEXT cell is read as it is).
      #: (Integer) -> String
      def str_at(i)
        return value(i).to_s if @remote
        t = SQLite.facet_sq_column_type(@handle, i)
        return SQLite.facet_sq_column_text(@handle, i) if t == TEXT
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
        SQLite.facet_sq_finalize(@handle) unless @remote
        @handle = 0
        nil
      end

      # ---- remote mode: a statement of the PostgreSQL or MySQL adapter ----
      #
      # The same object the ORM reads rows from, so record loading stays one
      # monomorphic loop for every adapter: the adapter runs the statement,
      # buffers the whole result here (one String per cell, flattened row
      # by row, with a SQLite type code per cell: INTEGER, FLOAT, TEXT, BLOB
      # or NULL), and step/type/value read it back. On SQLite every reader
      # costs one extra test of a boolean ivar.

      # @rbs @rcells: Array[String]
      # @rbs @rints: Array[Integer]
      # @rbs @rtypes: Array[Integer]
      # @rbs @rparams: Array[Integer]
      # @rbs @rctypes: Array[Integer]
      # @rbs @rcflags: Array[Integer]

      # Protocol state the adapter keeps on its cached statement: the
      # server-side statement (PostgreSQL name / MySQL id), parameter types,
      # column types and flags (OIDs, or MySQL type codes and flags).
      attr_accessor :rname, :rid, :rnparams, :rready, :rtranslated, :rcount
      attr_reader :rparams, :rctypes, :rcflags, :rcells, :rtypes

      #: (String, String) -> Facet::SQLite::Statement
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
        @rcells = [""]
        @rcells.clear
        @rtypes = [0]
        @rtypes.clear
        @rints = [0]
        @rints.clear
        @rrows = 0
        @rrow = -1
        @rbase = 0
        @ncols = 0
        @names = [""].first(0)
        nil
      end

      #: () -> bool
      def remote?
        @remote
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
        nil
      end

      # A fresh result: no rows yet.
      #: () -> void
      def remote_begin
        @rcells.clear
        @rtypes.clear
        @rints.clear
        @rrows = 0
        @rrow = -1
        @rbase = 0
        nil
      end

      # One cell of the row being added (type: INTEGER, FLOAT, TEXT, BLOB, NULL).
      #: (String, Integer) -> void
      def remote_cell(v, t)
        @rcells << v
        @rtypes << t
        @rints << 0
        nil
      end

      # An INTEGER cell the adapter has decoded: kept as the Integer (no
      # String made, none parsed when it is read).
      #: (Integer) -> void
      def remote_int_cell(n)
        @rcells << INT_CELL
        @rtypes << INTEGER
        @rints << n
        nil
      end

      # A NULL cell.
      #: () -> void
      def remote_null_cell
        @rcells << INT_CELL
        @rtypes << NULL
        @rints << 0
        nil
      end

      #: () -> void
      def remote_row_done
        @rrows += 1
        nil
      end

      #: () -> Integer
      def remote_rows
        @rrows
      end

      #: () -> bool
      def remote_step
        r = @rrow + 1
        if r >= @rrows
          @rrow = @rrows
          return false
        end
        @rrow = r
        @rbase = r * @ncols
        true
      end

      #: () -> void
      def remote_done
        @rcells.clear
        @rtypes.clear
        @rints.clear
        @rrows = 0
        @rrow = -1
        @rbase = 0
        nil
      end

      #: (Integer) -> Integer
      def remote_int(i)
        k = @rbase + i
        return 0 if @rtypes[k] == NULL
        c = @rcells[k]
        return @rints[k] if c.equal?(INT_CELL)
        @rtypes[k] == FLOAT ? c.to_f.to_i : c.to_i
      end

      #: (Integer) -> Float
      def remote_float(i)
        k = @rbase + i
        c = @rcells[k]
        return @rints[k].to_f if c.equal?(INT_CELL)
        c.to_f
      end

      # A cell's text (an INTEGER kept as an Integer, in decimal; NULL "").
      #: (Integer) -> String
      def remote_text(i)
        k = @rbase + i
        c = @rcells[k]
        return c unless c.equal?(INT_CELL)
        @rtypes[k] == NULL ? "" : @rints[k].to_s
      end

      def remote_value(i)
        k = @rbase + i
        case @rtypes[k]
        when INTEGER
          c = @rcells[k]
          c.equal?(INT_CELL) ? @rints[k] : c.to_i
        when FLOAT then @rcells[k].to_f
        when TEXT, BLOB then @rcells[k]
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
        h = SQLite.facet_sq_open(path, flags)
        raise CantOpenError.new("out of memory opening #{path}", 7) if h == 0
        @handle = h
        rc = SQLite.facet_sq_errcode(h)
        if rc != 0
          e = SQLite.error_for(rc, "unable to open database file #{path}: " + SQLite.facet_sq_errmsg(h))
          SQLite.facet_sq_close(h)
          @handle = 0
          raise e
        end
        SQLite.facet_sq_busy_timeout(h, busy_timeout)
        @busy_ms = busy_timeout
        unless readonly
          exec("PRAGMA journal_mode = WAL") if wal
          exec("PRAGMA synchronous = NORMAL")
        end
        # The supervisor checkpoints (Facet::DB.master_checkpoint): the
        # automatic checkpoint is the safety net for a log it cannot keep
        # short (~40 MB at 4 KB pages).
        exec("PRAGMA wal_autocheckpoint = 10000") if !readonly && $facet_db_ckpt_master
        # Group commit (FACET_WRITE_BATCH=1) runs each transaction of a batch
        # in a savepoint; SQLite keeps what a savepoint may need to undo in a
        # sub-journal, which spills to a temporary file past 64 KB unless temp
        # files live in memory (a 64-post batch: 91 -> 32 us per post).
        exec("PRAGMA temp_store = MEMORY") if !readonly && ENV["FACET_WRITE_BATCH"] == "1"
        exec("PRAGMA foreign_keys = ON") if foreign_keys
      end

      #: () -> Hash[String, Facet::SQLite::Statement]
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
        SQLite.facet_sq_close(@handle)
        @handle = 0
        nil
      end

      # The cached statement for `sql` (prepared on first use). A statement
      # still being stepped (nested use of the same SQL) gets a one-off
      # copy, which `release` finalizes.
      #: (String) -> Facet::SQLite::Statement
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
        h = SQLite.facet_sq_prepare(@handle, sql, sql.bytesize)
        raise error(SQLite.facet_sq_errcode(@handle)) if h == 0
        h
      end

      # Wait for a lock another connection holds up to ms (0: not at all;
      # -1: the connection's busy timeout), as a write the event loop can
      # park does.
      def busy_wait_ms(ms)
        SQLite.facet_sq_busy_timeout(@handle, ms < 0 ? @busy_ms : ms)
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
        rc = SQLite.facet_sq_exec(@handle, sql)
        raise error(rc) if rc != 0
        nil
      end

      # The SQLite exception for `rc` with this connection's message.
      #: (Integer) -> Facet::SQLiteError
      def error(rc)
        code = SQLite.facet_sq_errcode(@handle)
        code = rc if code == 0
        SQLite.error_for(code, SQLite.facet_sq_errmsg(@handle))
      end

      def check(rc)
        raise error(rc) if rc != 0
        nil
      end

      def changes
        SQLite.facet_sq_changes(@handle)
      end

      def version
        SQLite.facet_sq_version(@handle)
      end

      def last_insert_row_id
        SQLite.facet_sq_last_insert_rowid(@handle)
      end

      # Not inside an explicit transaction.
      def autocommit?
        SQLite.facet_sq_autocommit(@handle) != 0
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
