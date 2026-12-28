/* Rusp's stand-in for SQLite, linked into a database app whose
   config/database.yml names no SQLite database (PostgreSQL or MySQL only):
   the SQLite binding (lib/rusp/record/adapters/sqlite.rb) is part of every
   database app, so its calls must resolve, but such an app never opens a
   SQLite database, and needs neither the library nor its download. Each
   call fails: opening a database answers SQLITE_CANTOPEN with a message
   saying why. `vendor/sqlite/build.sh stub` compiles it (a second or less).
   test/framework_rules_feature_test.rb checks it declares every sqlite3_*
   function the binding does. Public domain, like SQLite. */
#include <stddef.h>
typedef struct sqlite3 sqlite3;
typedef struct sqlite3_stmt sqlite3_stmt;
typedef long long rusp_sq_i64;
static const char rusp_sqlite_stub_msg[] =
  "SQLite is not linked into this app: its config/database.yml names no sqlite3 database "
  "(add one there, then rusp build again)";
int sqlite3_open_v2(const char * a0, sqlite3 ** a1, int a2, const char * a3) { (void)a0; (void)a1; (void)a2; (void)a3; if (a1) *a1 = NULL; return 14; /* SQLITE_CANTOPEN */ }
int sqlite3_close_v2(sqlite3 * a0) { (void)a0; return 0; }
int sqlite3_extended_result_codes(sqlite3 * a0, int a1) { (void)a0; (void)a1; return 0; }
int sqlite3_busy_timeout(sqlite3 * a0, int a1) { (void)a0; (void)a1; return 0; }
int sqlite3_busy_handler(sqlite3 * a0, int (*a1)(void *, int), void * a2) { (void)a0; (void)a1; (void)a2; return 0; }
int sqlite3_exec(sqlite3 * a0, const char * a1, int (*a2)(void *, int, char **, char **), void * a3, char ** a4) { (void)a0; (void)a1; (void)a2; (void)a3; (void)a4; return 21; /* SQLITE_MISUSE */ }
int sqlite3_prepare_v3(sqlite3 * a0, const char * a1, int a2, unsigned int a3, sqlite3_stmt ** a4, const char ** a5) { (void)a0; (void)a1; (void)a2; (void)a3; (void)a4; (void)a5; return 21; /* SQLITE_MISUSE */ }
int sqlite3_step(sqlite3_stmt * a0) { (void)a0; return 21; /* SQLITE_MISUSE */ }
int sqlite3_reset(sqlite3_stmt * a0) { (void)a0; return 0; }
int sqlite3_clear_bindings(sqlite3_stmt * a0) { (void)a0; return 0; }
int sqlite3_finalize(sqlite3_stmt * a0) { (void)a0; return 0; }
int sqlite3_bind_int64(sqlite3_stmt * a0, int a1, rusp_sq_i64 a2) { (void)a0; (void)a1; (void)a2; return 21; /* SQLITE_MISUSE */ }
int sqlite3_bind_double(sqlite3_stmt * a0, int a1, double a2) { (void)a0; (void)a1; (void)a2; return 21; /* SQLITE_MISUSE */ }
int sqlite3_bind_text(sqlite3_stmt * a0, int a1, const char * a2, int a3, void (*a4)(void *)) { (void)a0; (void)a1; (void)a2; (void)a3; (void)a4; return 21; /* SQLITE_MISUSE */ }
int sqlite3_bind_blob(sqlite3_stmt * a0, int a1, const void * a2, int a3, void (*a4)(void *)) { (void)a0; (void)a1; (void)a2; (void)a3; (void)a4; return 21; /* SQLITE_MISUSE */ }
int sqlite3_bind_null(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return 21; /* SQLITE_MISUSE */ }
int sqlite3_bind_parameter_count(sqlite3_stmt * a0) { (void)a0; return 0; }
int sqlite3_column_count(sqlite3_stmt * a0) { (void)a0; return 0; }
int sqlite3_column_type(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return 0; }
rusp_sq_i64 sqlite3_column_int64(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return 0; }
double sqlite3_column_double(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return 0.0; }
const unsigned char * sqlite3_column_text(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return NULL; }
const void * sqlite3_column_blob(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return NULL; }
int sqlite3_column_bytes(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return 0; }
const char * sqlite3_column_name(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return NULL; }
const char * sqlite3_column_decltype(sqlite3_stmt * a0, int a1) { (void)a0; (void)a1; return NULL; }
int sqlite3_stmt_readonly(sqlite3_stmt * a0) { (void)a0; return 0; }
int sqlite3_changes(sqlite3 * a0) { (void)a0; return 0; }
rusp_sq_i64 sqlite3_total_changes64(sqlite3 * a0) { (void)a0; return 0; }
rusp_sq_i64 sqlite3_last_insert_rowid(sqlite3 * a0) { (void)a0; return 0; }
int sqlite3_errcode(sqlite3 * a0) { (void)a0; return 14; }
int sqlite3_extended_errcode(sqlite3 * a0) { (void)a0; return 14; }
const char * sqlite3_errmsg(sqlite3 * a0) { (void)a0; return rusp_sqlite_stub_msg; }
int sqlite3_get_autocommit(sqlite3 * a0) { (void)a0; return 1; }
const char * sqlite3_libversion(void) { return "none"; }
int sqlite3_threadsafe(void) { return 0; }
int sqlite3_compileoption_used(const char * a0) { (void)a0; return 0; }
