# The data layer (Rusp::Record)

Models, migrations, validations, callbacks, associations and queries work
as the Rails Guides describe them ([Active Record Basics](https://guides.rubyonrails.org/active_record_basics.html)
and the guides after it); `ActiveRecord::Base` and the names beside it are
aliases of Rusp's own classes, on SQLite, PostgreSQL or MySQL. This page
covers what Rusp does differently or adds: how the build compiles the
model DSL, the database engines, multiple databases, Rusp's query
additions, pagination, soft deletes, full-text search and
`Rusp::Validator`. "Differences from the Rails Guides" and "Limits of the
data layer" at the end list what does not work as in Rails.
`examples/parity` (checked by `test/active_record_parity_test.rb`) and
`examples/library` (`test/record_feature_test.rb`) exercise the API.

Spinel compiles the whole program ahead of time and has no `eval`,
`define_method` or `instance_exec` of arbitrary blocks, so `rusp build`
does the model DSL's metaprogramming at build time, as plain Ruby:

* it copies `app/models` to `tmp/rusp/models`, replacing every block or
  lambda the model DSL would otherwise run with `instance_exec` (`before_save { ... }`,
  `if: -> { ... }`, `has_many :comments, -> { order(:id) }`,
  `default_scope { ... }`, `validates_each ... do`, `normalizes ..., with:`,
  `generates_token_for ... do`, `attribute ..., default: -> { ... }`,
  `reject_if:`, uniqueness `conditions:`) with a `Rusp::FnRef` naming a
  method it generates (line numbers stay the same);
* it reads `db/migrate` and `app/models` and writes `tmp/rusp/attributes.rb`:
  attribute readers/writers/predicates and dirty helpers
  (`title_changed?`, `title_was`, `saved_change_to_title?`,
  `title_before_type_cast`, ...), association readers, writers and
  builders (`build_author`, `create_author!`, `reload_author`,
  `author_changed?`, `comment_ids=`, `comments_attributes=`), enum
  predicates/bangs/scopes, store accessors, `alias_attribute`,
  `has_secure_password`/`has_secure_token` methods, `delegated_type` and
  `delegate` methods, scope methods (also on relations), readers for
  `select("... AS alias")`, `case` dispatches for callbacks, conditions
  and virtual writers, and the model registry
  (`Rusp::MODEL_CLASSES["Post"] = Post`);
* it rewrites `ActiveRecord::Migration` classes (a version tag such as `[8.0]` is accepted and ignored) into `tmp/rusp/migrate`
  (registered with the version from the file name) and compiles
  `db/schema.rb` in, for `db:schema:load`;
* it refuses runtime metaprogramming in app code (`send` with a computed
  name, `method_missing`, `define_method`, `instance_variable_get`,
  `const_get`, `constantize`, `eval`/`class_eval`, `extending`,
  association extension blocks, `to_sym`) with a `file:line` message.

No `send`, `const_get` or `method_missing` is involved at run time.

## The engine: Rusp's own SQLite binding

The ORM talks to SQLite through `Rusp::SQLite` (`lib/rusp/record/adapters/sqlite.rb`), a
direct binding to the C API, and the engine is the SQLite amalgamation in
`vendor/sqlite` (3.53.4, public domain), compiled once into
`build/sqlite/librusp_sqlite3.a` (by `cli/build.sh`, or the first
`rusp build`, ~15 s) and linked into every database app. Nothing else is
needed at run time: no system `libsqlite3`, no Spinel `sqlite3` package.
It is built single-threaded (`SQLITE_THREADSAFE=0`: a worker is one
process; multi-loop workers serialize every call), with FTS5, WAL and
`synchronous=NORMAL`, no double-quoted string literals, no memory
statistics, no loadable extensions.

* One connection per worker process, opened on first use (never across a
  fork), WAL, busy timeout 5 s, foreign keys on.
* Every statement is prepared once per SQL text and kept for the life of
  the connection (flushed past 1,000 distinct texts).
* Errors are Rusp exceptions: `Rusp::ConstraintError` (UNIQUE, NOT NULL,
  CHECK, FOREIGN KEY), `Rusp::BusyError`, `Rusp::SQLError` (syntax,
  unknown table/column), `Rusp::CantOpenError`, all `Rusp::SQLiteError`
  (with `#code`, the extended result code). A constraint violation during
  `save` becomes a validation error on `:base` and `save` answers false.
* `Rusp::DB.readonly = true` (or `DATABASE_READONLY=1`) opens the
  database without write access and skips migrations and the job tables.
* `Rusp::DB.execute(sql, binds)` answers rows as Hashes;
  `Rusp::DB.query(sql, binds) { |st| ... }` yields the prepared statement
  (`st.step`, `st.int(i)`, `st.text(i)`, `st.value(i)`, ...); `DB.value`
  answers the first column of the first row.

Rows never become Hashes on their way into records: `Record.load_records`
reads each column off the statement into the record. A model `rusp build`
compiled keeps its columns in generated instance variables (one per
column, in migration order, with a generated `read_slot`/`slot_set` and
row fill), so `post.title` is an ivar read; columns the database has beyond
the migrations, and the columns of framework models, live in a slot Array.
`record.attributes` builds a fresh Hash each time.

## PostgreSQL and MySQL

The same models, migrations and queries run on PostgreSQL and MySQL.
`config/database.yml` picks the database per environment, as in Rails;
`RUSP_ENV` names the environment (default `development`) and
`DATABASE_URL`, when set, overrides the entry:

```
DATABASE_URL=postgres://user:pass@db.internal:5432/myapp
DATABASE_URL=postgres://user:pass@/myapp?host=/var/run/postgresql
DATABASE_URL=mysql2://user:pass@127.0.0.1:3306/myapp
DATABASE_URL=mysql2://user:pass@localhost/myapp?socket=/tmp/mysql.sock
```

`rusp build` compiles database.yml into the app (`tmp/rusp/database.rb`;
the YAML is not read at run time). ERB is limited to
`<%= ENV["X"] %>`, `<%= ENV.fetch("X", "default") %>` and
`<%= ENV.fetch("X") { "default" } %>`, looked up when the app starts;
`<<: *default` merges and a multi-database entry's `primary` are read.
**The Gemfile names the adapters.** Each adapter is a first-party gem:
`rusp_sqlite`, `rusp_pg` (PostgreSQL), `rusp_mysql` (MySQL, MariaDB);
`rusp new` writes `gem "rusp_sqlite"`, and `rusp new APP
--database=postgresql` (or `mysql`) writes `gem "rusp_pg"` (or
`rusp_mysql`) and a `config/database.yml` for that server. Only the
adapters the Gemfile names are compiled into the binary
(`RUSP_DB_ADAPTERS=postgresql,mysql2` adds others for one build), so a
SQLite app's binary has no PostgreSQL or MySQL client; a `DATABASE_URL`
naming an adapter that is not compiled in fails at startup with that
message. database.yml must agree with the Gemfile: an entry whose
adapter's gem the Gemfile lacks stops `rusp build` with the line to add,
and `rusp gems:check` lists it (`rusp gems:check --fix` adds the line, and
puts `rusp_sqlite`, `rusp_pg` or `rusp_mysql` in place of a `sqlite3`,
`pg`, `mysql2` or `trilogy` line: those gems are C extensions Spinel
cannot compile). The PostgreSQL and MySQL clients live in their gems
(`gems/rusp_pg`, `gems/rusp_mysql`, or the installed gem). SQLite is still
part of Rusp's core for now, so a SQLite app without `rusp_sqlite` builds,
with a note.

`bin/app db:create` and `db:drop` create and drop the server's database;
`db:migrate`, `db:rollback`, `db:migrate:redo`, `db:schema:dump` and
`db:schema:load` work as on SQLite (`db/schema.rb` keeps `t.bigint`,
`t.decimal precision:, scale:`, `t.jsonb`, check constraints, generated
columns and foreign keys; `db/schema.sql` is the server's DDL).

### How it works

Everything is Ruby compiled by Spinel. The adapters speak the wire
protocols themselves over Rusp's own sockets (`lib/rusp/net/socket.rb`:
`getaddrinfo`, `connect`, `poll`, `read`, `write` through Spinel's FFI, the
way `lib/rusp/server/native.rb` does the HTTP server): no libpq, no
libmysqlclient, no Spinel `socket` or `openssl` package, so a PostgreSQL
or MySQL app links the same single-threaded runtime as a SQLite one.

* **PostgreSQL** (`gems/rusp_pg/postgresql.rb`): protocol v3; SCRAM-SHA-256, md5 and
  cleartext authentication (HMAC-SHA256 from `Rusp::Crypto`, PBKDF2 from
  `Rusp::BCrypt`, MD5 from `Digest`); the extended query protocol, each
  distinct SQL text parsed once per connection into a named server-side
  statement and executed with one Bind/Execute/Sync round trip (the
  statement cache is the SQLite one's: flushed past 1,000 texts, cleared
  after DDL, re-prepared when the server says the plan is stale); text
  results decoded by column type OID; `?` placeholders become `$1, $2, ...`
  once per statement; `ErrorResponse` SQLSTATEs map to Rusp's error
  classes; NOTICE/WARNING messages are kept (`Rusp::DB.notices`, printed
  with `RUSP_DB_NOTICES=1`).
* **MySQL** (`gems/rusp_mysql/mysql.rb`): handshake v10; caching_sha2_password
  (the fast path from the server's cache; the full authentication sends
  the password over a Unix socket, or RSA-OAEP-encrypted with the server's
  public key over TCP: `gems/rusp_mysql/mysql_rsa.rb` parses the key and does
  the modular exponentiation in Ruby, on 28-bit limbs) and
  mysql_native_password; statements with binds use
  `COM_STMT_PREPARE`/`COM_STMT_EXECUTE` and the binary protocol (prepared
  once per SQL text), the others `COM_QUERY`; column definitions give each
  value its type. The session runs with `sql_mode` `ANSI_QUOTES`,
  `PIPES_AS_CONCAT`, `NO_BACKSLASH_ESCAPES` and strict mode,
  `time_zone '+00:00'` and utf8mb4, so identifiers are double-quoted and
  strings single-quoted on all three databases.
* **Record loading is the SQLite loop.** An adapter runs the statement,
  parses the rows in C into the statement's result store (the values'
  bytes in one buffer, integers and doubles decoded, a type per value) in
  the same `Rusp::SQLite::Statement` class the ORM reads SQLite rows from, and
  the generated row fill reads them through the same `step`/`value` calls.
  The adapter is chosen with a plain `case` on `Rusp::DB.kind` once per
  statement, never per row; on SQLite each column read costs one test of a
  boolean (measured: no change in the page benchmark, see
  docs/performance-data.md).
* **One connection per worker process**, opened on first use after the
  fork (the master runs migrations in a short-lived child and never holds
  one). A connection idle for more than a second is checked with one
  `poll` (no round trip) before it is used, and replaced if the server
  closed it (a restart, an idle timeout); a read that meets a dead
  connection outside a transaction is sent again on a new one, anything
  else raises `ActiveRecord::ConnectionNotEstablished` once and the next
  request reconnects.
* **`rusp server` (Fluxpinel).** The clients pass no Ruby buffer to C
  (reads come back from a C-side buffer as binary Strings), so they run
  under Spinel's interpreter as well as compiled; SCRAM's PBKDF2 then runs
  in Ruby (once per connection).
* **Parked requests, pipelined queries.** Each request runs on a stack of its own (a fiber-backed generator)
  (`lib/rusp/server/park.rb`); where a query would wait for the server,
  the request is set aside and its worker serves its other connections.
  Outside a transaction, a prepared SELECT/INSERT/UPDATE/DELETE goes into
  the connection's pipeline at once, behind the queries other parked
  requests have in flight (PostgreSQL: Bind/Execute/Sync, which the
  protocol allows any number of, each answered by its own
  ReadyForQuery; MySQL: `COM_STMT_EXECUTE`, which the server reads only
  after it has answered the previous command, so the answers come back in
  order). The event loop watches the socket, the C row parsers take what
  has arrived, and each request is woken as its answer completes, in the
  order sent. A transaction first waits (parked) for the pipeline to
  empty and then runs alone; preparing a statement, `exec`, DDL and the
  catalog queries drain it first. Parking is on by default when the
  database is on another machine (one connection overlaps the round trips
  of many requests) and off when it is on this one (its backends need the
  cores, and a blocking query had a quarter of parking's p99 at the same
  rate, performance-http.md Part 9); `RUSP_DB_PARK=1`/`0` decides instead
  (MySQL: with many workers its parked path cost more CPU than it saved,
  docs/performance-data.md; `RUSP_DB_POOL=n` gives a worker n
  connections for parked reads),
  `RUSP_PG_PIPELINE` / `RUSP_MYSQL_PIPELINE` cap the queries in flight
  (32 / 8). A query that is slow on the server still holds up the queries
  queued behind it on the same connection (the server runs them in
  order), but no longer the worker's requests that do not wait on it.

**TLS to PostgreSQL** follows libpq's `sslmode`, from `config/database.yml`
or the URL (`DATABASE_URL=postgres://u:p@db.example.com/app?sslmode=verify-full`):

| `sslmode` | |
|---|---|
| unset, `disable`, `allow` | plain TCP |
| `prefer` | TLS when the server offers it, else plain TCP |
| `require` | TLS without checking the certificate (libpq's meaning; with `sslrootcert`, as `verify-ca`) |
| `verify-ca` | TLS, the certificate chain checked against the roots |
| `verify-full` | TLS, the chain and the host name checked: use this one |

`sslrootcert` names a PEM file of roots, such as a cloud provider's CA
bundle (Amazon RDS's `global-bundle.pem`, for instance); without it the
system's trust store is used (`SSL_CERT_FILE`). Unix sockets never use
TLS. The handshake is Rusp's own TLS client (TLS 1.3, or 1.2 with ECDHE
and AES-GCM), compiled into every PostgreSQL app. A TLS connection runs
each query directly, without the pipeline above: the event loop wakes on
a readable socket, and records the client has already read past would
never wake it. `test/database_adapters_test.rb` runs the modes against a
server with a certificate from a throwaway CA.

**TLS to MySQL** works the same way with MySQL's names: `ssl_mode`
`DISABLED` (or unset), `PREFERRED`, `REQUIRED`, `VERIFY_CA`,
`VERIFY_IDENTITY`, and `sslca` for the roots
(`mysql2://u:p@db.example.com/app?ssl_mode=VERIFY_IDENTITY&sslca=/etc/ssl/rds.pem`).
Over TLS, caching_sha2_password's full authentication sends the password
inside the encrypted connection, so no RSA key exchange (and no
`get_server_public_key`) is needed.

### What differs per database

| | SQLite | PostgreSQL | MySQL (8.0.19+) |
|---|---|---|---|
| primary key | `INTEGER PRIMARY KEY AUTOINCREMENT` | `bigserial` | `bigint AUTO_INCREMENT` |
| `t.references` | `INTEGER` | `bigint` | `bigint` (the foreign key as a table constraint) |
| `string` / `text` | `varchar(n)` / `TEXT` | `character varying(n)` / `text` | `varchar(n or 255)` / `text` |
| `boolean` | `BOOLEAN` (0/1) | `boolean` | `tinyint(1)` |
| `decimal` | `REAL` (Float) | `numeric(p,s)` (read as Float) | `decimal(p,s)`, `decimal(10,0)` without precision (the default) |
| `datetime` | text | `timestamp(6)` | `datetime(6)` |
| `json` / `jsonb` | text | `json` / `jsonb` | `json` |
| `binary` | `BLOB` | `bytea` | `blob` |
| transactions | `BEGIN IMMEDIATE` (database write lock) | `BEGIN`, savepoints | `BEGIN`, savepoints; DDL commits implicitly (a failed migration is not rolled back) |
| `lock` / `lock!` / `with_lock` | the write transaction is the lock | `SELECT ... FOR UPDATE` (or the clause given: `lock("FOR SHARE")`) | `SELECT ... FOR UPDATE` |
| `insert_all`/`upsert_all` | `ON CONFLICT` | `ON CONFLICT` | `INSERT IGNORE` / `ON DUPLICATE KEY UPDATE` with the `AS excluded` row alias |
| `returning:` | `RETURNING` | `RETURNING` | the ids of a plain INSERT (consecutive in one statement) and of a one-row upsert; other columns read back by id; none for a multi-row upsert |
| `find(ids)`/`includes` by id | `json_each(?)` | `jsonb_array_elements_text(?)` | `JSON_TABLE(?)` |
| partial indexes (`where:`) | yes | yes | ignored (MySQL has none) |
| full-text `searchable` | FTS5 | not available | not available |
| `explain` | `EXPLAIN QUERY PLAN` | `EXPLAIN` | `EXPLAIN` |
| errors | extended result codes | SQLSTATE (`#sql_state`) | error number (`#code`) and SQLSTATE |

Errors map to the same classes everywhere: `ActiveRecord::RecordNotUnique`,
`NotNullViolation`, `InvalidForeignKey`, `CheckViolation`,
`StatementInvalid` (`Rusp::SQLError`), plus `Deadlocked`,
`LockWaitTimeout`, `SerializationFailure`, `ValueTooLong`, `RangeError`,
`QueryCanceled`, `ConnectionNotEstablished` and `NoDatabaseError`.

The framework's own tables (jobs, cache, schedule, admin audit, storage)
are created on every database; their SQL is written once, in SQLite's
dialect, and the adapters rewrite the few SQLite-only forms (`INSERT OR
IGNORE`/`OR REPLACE`, `BEGIN IMMEDIATE`, SQLite type names in DDL, `PRAGMA
foreign_keys`, MySQL's reserved `key`) once per statement text. SQL you
write yourself is passed through as is (apart from `?` becoming `$n` on
PostgreSQL): write it for the database you use (MySQL reserves words such
as `rank` and `key`: quote them with double quotes, which work on all
three).

`examples/adapters` is one app with sqlite3, postgresql and mysql2
entries; `test/database_adapters_test.rb` starts its own PostgreSQL and
MySQL servers (throwaway data directories under `tmp/`, non-default
ports), runs it against all three, and runs the whole data-layer
parity suite against both servers. It skips the servers that are not
installed.

## Multiple databases

`config/database.yml`'s three-tier form, `connects_to` (database roles and
shards), `connected_to(role:, database:, shard:)`, `while_preventing_writes`
and per-database migrations work as in the Rails guide
[Multiple Databases](https://guides.rubyonrails.org/active_record_multiple_databases.html).
Rusp adds `Rusp.connected_to(database: :animals) { ... }` for raw SQL, and
automatic role switching in `config/application.rb`: GET and HEAD read from replicas
unless the client wrote within the delay (a cookie):

```ruby
Rusp.database_selector delay: 2
```

* **Routing.** Each database entry gets a connection slot (the SQLite
  handle or server connection, the transaction depth, the after_commit
  queue). Every statement names its table, the table's model names its
  database (`connects_to`, inherited from abstract classes), and
  `DB.execute`/`query`/`value` switch to that slot before running. So no
  model code changes, eager loading and associations work across
  databases (each query on its own), and raw SQL that names no model's
  table goes to the primary unless `connected_to(database:)` pins it.
  Joins across databases are, as everywhere, impossible.
* **Roles.** `connected_to(role: :reading)` sends reads to the database's
  replica (`reading:` of `connects_to`, or the entry named
  `<name>_replica`), opened read-only, and raises `ReadOnlyError` on a
  write; `while_preventing_writes { }` only refuses writes.
  `current_role`, `connected_to?(role:)` answer which.
* **Transactions** belong to one database: `Dog.transaction`
  begins on animals; a `Post` saved inside it commits on its own.
* **Migrations** per database: `db/migrate` for the primary,
  `db/<name>_migrate` (or `migrations_paths`) for the others, each with its
  own `schema_migrations`. `db:migrate` migrates every database (and so
  does boot, as for one); `db:migrate:animals`, `db:rollback:animals`,
  `db:migrate:status:animals` one; `db:status` lists all. Replicas are
  never migrated. Models get their attributes from every database's
  migrations.
* `ANIMALS_DATABASE_URL` / `ANIMALS_DATABASE_PATH` (the entry's name,
  upper-cased) override an entry at run time, as `DATABASE_URL` and
  `DATABASE_PATH` do the primary's.
* Cost: only apps whose database.yml names more than one database compile
  this (`rusp/record/multi_db`); there each statement pays one regexp
  for its table name. Others pay one global test per statement.
* **Horizontal sharding**: `connects_to shards: { default: { writing:
  :primary }, shard_one: { writing: :shard_one, reading: ... } }` on an
  abstract class, then `connected_to(shard: :shard_one) { ... }` (or
  `role:` and `shard:` together) sends that database's statements to the
  shard's entry; `current_shard` says which. A shard gets the migrations
  of the database it shards (`db:migrate` runs them on every shard;
  `db:status` lists each). Choosing the shard per request (by tenant) is
  the app's code.
* Not supported: per-database `db:seed`/`db:reset` (they act on the
  primary).

`examples/multidb` and `test/multidb_feature_test.rb` exercise all of
this.

## Eager loading

`includes` loads a plain `belongs_to` (not polymorphic, no scope, no
default scope or STI) in the records' own query by `LEFT OUTER JOIN`, when
every condition and ordering of the relation names its columns with their
table (the hash forms do); a string fragment, `select`, `group`, `joins` or
`from` keeps a separate query. Every other association costs one query
whatever the number of records. When a `where` (`where(authors: { name:
"Ann" })`) or `references(:authors)` names an included table, that
association comes in the records' own query instead, as in Rails.

`preload` always loads with separate queries, one per association and
level. `eager_load` always loads in the records' own query, one LEFT OUTER
JOIN per association (`belongs_to`, `has_one`, `has_many`), its columns
named `t0_r0`, `t1_r0`... as Rails names them; a has_many's rows fold into
one record each, and with `limit`/`offset` the records' ids are read first
so the limit counts records, not joined rows. A polymorphic, `through:`
or habtm association is preloaded. `Rusp::DB.query_count` counts statements, for tests that guard
against N+1.

## Query additions

Rusp's additions to querying (the rest is the
[Rails Query Interface guide](https://guides.rubyonrails.org/active_record_querying.html)):

### Sanitizing SQL fragments

`Model.sanitize_sql_like(text, escape_character = "\\")` puts the escape
character in front of itself, `%` and `_`, so a user's search text is
matched literally: `where("title LIKE ? ESCAPE '\\'", "%" +
Post.sanitize_sql_like(params[:q]) + "%")` (SQLite takes no escape
character unless `ESCAPE` names one; PostgreSQL and MySQL take a
backslash). `sanitize_sql_array(["views > ? AND id IN (?)", 3, ids])` and
`(["views > :min", { min: 3 }])` quote the binds (an Array as a comma
list); `sanitize_sql_for_conditions` (and `sanitize_sql`) sanitize an
Array, keep a String and answer nil for nil or `""`.

### Read-only blocks

`ActiveRecord::Base.while_preventing_writes { ... }` (or a model's):
inside the block a write (a save, `insert_all`, a raw `INSERT`/`UPDATE`/
`DELETE`/DDL through `execute`) raises `ActiveRecord::ReadOnlyError`;
reads run. `preventing_writes?` answers whether one is in force. The check
is compiled into the write path only for an app (or a gem) that calls it.

### JSON

```ruby
render json: book.to_json                         # every loaded column (as as_json)
render json: Book.recent.limit(20).to_json_with(only: [:id, :title], include: { author: { only: [:id, :name] } })
book.as_json(only: [:id], include: [:author, :tags])   # a Hash, for embedding
```

`to_json_with(only:, except:, include:)` is `to_json` with options (the
options form has its own name, kept from when Spinel's json package routed
every `x.to_json(...)` call through its generator; Rusp's own
`JSON.generate` calls a record's `to_json`). It writes straight into one
String: keys rendered once per call, Strings, Integers, nil and booleans
appended in place (no Hash per record). `*_digest` columns are never
included; enums give their label; `include:` nests with its own options.

`datetime` columns go out as ISO 8601 in UTC with milliseconds
(`"2026-12-26T03:56:25.887Z"`), as Rails writes them, on every path
(`to_json`, `to_json_with`, `as_json`, streamed relations, resources).
An app that wants the stored text instead (`"2026-12-26 03:56:25"`) says
so in `config/app.rb`:

```ruby
Rusp.json_time_format = :db       # default :iso8601
```

### Streamed reads (no records)

A relation whose records would only be turned into text is not turned
into records at all: its rows go from SQLite straight into the response,
selecting only the columns that are written. Two places do it:

* `relation.to_json_with(...)` when every `include:` is a belongs_to the
  relation joins (`includes(:author)`, see "Eager loading") and has no
  nested `include:` of its own;
* a display-only loop in a template. `rusp build` gives
  `<% @messages.each do |m| %>` a streamed twin when the loop body only
  writes text and expressions that read the loop variable's columns
  (`m.body`, `m.created_at.to_s[11, 5]`) and its joined belongs_to
  columns (`m.user.name`), the variable is used nowhere else in the
  templates or helpers, and one model has all those readers as plain
  column readers (not defined in the model, a concern or an abstract
  parent; not an enum, serialized, encrypted, normalized or typed
  attribute). The controller assigns the relation (`@messages =
  @room.latest_messages`, without `.to_a`); the
  query then runs when the template reaches the loop, as relations are
  lazy.

At run time the stream is used only when it writes exactly what the
records would (`Relation#rusp_stream_heads`): every model involved is a
compiled model whose table matches its migrations, has no single-table
inheritance and nothing that runs when a row is loaded (`after_find`,
`after_initialize`, serialized/encrypted/typed attributes); the relation
is not loaded, `none`, readonly or `strict_loading`, has no `select`,
`group`, `distinct`, `joins` or `from`, and no unsaved records waiting on
its owner; every association read is joined. Anything else takes the
ordinary path (`to_a`, then the records). A row whose joined belongs_to is
missing raises, as `m.user.name` on a nil `user` does.

### Relation sites (relations built once per worker)

`rusp build` recognizes two shapes whose relation is the same on every
call but for a bind, and builds it once per worker process:

```ruby
class Room < ApplicationRecord
  has_many :messages
  def latest_messages(n = 40)          # one chain, literal arguments,
    messages.includes(:user).order(created_at: :desc, id: :desc).limit(n)   # n only in limit/offset
  end
end

# in a controller: the part before limit/offset
articles = Article.includes(:author).order(id: :desc).limit(PER_PAGE).offset((page - 1) * PER_PAGE)
```

The first call (per worker, and per Integer argument) runs the chain as
written and keeps the result; later calls copy it, with the owner's key
as the association's bind. The copies share what a streamed read works
out (the joins, the SQL up to its LIMIT). The kept relation is used only
when nothing could make the chain build differently: no `unscoped` /
`scoping` block in effect, no default scope, no association scope or
`as:`, no single-table inheritance, a foreign key with no enum or
attribute type, an owner that is saved and whose association is not
preloaded. Otherwise the method runs its body. Writing the method any
other way (a `where` with a variable, two statements) simply runs it as
written.

### Writes and checkpoints

A save or destroy that is one statement and nothing else (no transaction
open, no callbacks, counter caches, touches, autosave, nested attributes
or dependents) runs as that statement's own transaction rather than
inside `BEGIN IMMEDIATE ... COMMIT`; anything more runs in a transaction,
as before. Under the supervisor, the master checkpoints the SQLite WAL
every 200 ms (`Rusp::DB.checkpoint_interval_ms = ms`, or
`RUSP_DB_CHECKPOINT_MS`; 0 leaves it to each worker's COMMIT, SQLite's
default), so a request never pays for one; workers then checkpoint
themselves only past 10,000 pages of log.

The reads of one GET request share one read transaction (one snapshot):
it begins at the request's first query and ends when the action has
rendered, or earlier at the first write, transaction or `DB.execute`.

## Transactions and locking

Transactions, savepoints and optimistic locking work as in Rails
(`Rusp.transaction` is another name for `ActiveRecord::Base.transaction`).
On SQLite, top-level transactions are `BEGIN IMMEDIATE`, so concurrent writers in other worker
processes wait (busy timeout 5 s) instead of failing on lock upgrade.

Two opt-in settings change how SQLite writers of several workers share the
lock. Both are off by default because they lost on a busy machine
(docs/performance-data.md):

- `RUSP_WRITE_QUEUE=1`: top-level transactions queue in arrival order on a
  ticket lock beside the database file instead of competing for SQLite's
  lock in its busy handler.
- `RUSP_WRITE_BATCH=1` (group commit): the transactions an event loop runs
  in one pass share one SQLite transaction (a savepoint each), committed at
  the end of the pass before the pass's responses and broadcasts go out. A
  pass batches only when at least half of the worker's last 32 requests ran
  a transaction. A transaction whose records have `after_commit` callbacks
  commits the batch when its block returns, so the callbacks have run by
  then. There is no batching with several databases.

SQLite has no row locks: a write transaction (`BEGIN IMMEDIATE`) holds the
database's write lock, so `relation.lock` is accepted and changes nothing,
`record.lock!` reloads the record, and `with_lock` is a transaction that
reloads it first. On PostgreSQL and MySQL they are real row locks:
`relation.lock` adds `FOR UPDATE` (or the clause given, `lock("FOR UPDATE
SKIP LOCKED")`), and `lock!`/`with_lock` reload with `SELECT ... FOR
UPDATE`, so a second worker's `with_lock` on the same row waits for the
first transaction to finish. Isolation levels (`isolation:`) are ignored.

## Pagination

```ruby
books = Book.order(:id).page(params[:page]).per(20)   # page / per
books = Book.order(:id).paginate(page: params[:page], per_page: 20)   # or paginate in one call
books.current_page; books.total_pages; books.total_count; books.next_page; books.prev_page
books.first_page?; books.last_page?; books.out_of_range?; books.limit_value
render json: { data: books.as_json, meta: books.pagination }
# meta: {"current_page"=>2, "per_page"=>20, "total"=>95, "total_pages"=>5, "next_page"=>3, "prev_page"=>1}
```

A missing or junk page number means page 1; `paginates_per 10` in a model
sets its default (25 otherwise).

## Soft deletes

```ruby
class Member < ApplicationRecord
  soft_deletes                       # needs a nullable datetime column: t.datetime :deleted_at
  # soft_deletes column: :discarded_at
end

member.destroy            # UPDATE members SET deleted_at = <now>; destroy callbacks run
member.deleted?           # true (trashed? too)
Member.all, Member.find   # leave deleted rows out (find raises RecordNotFound)
Member.with_deleted       # every row (with_trashed)
Member.only_deleted       # the deleted ones (only_trashed)
member.restore            # deleted_at = NULL (no callbacks, like update_column)
Member.restore_all        # every deleted row back
member.really_destroy!    # DELETE, with dependent: associations (force_destroy)
```

Soft deletes: `soft_deletes`
becomes a `default_scope { where(deleted_at: nil) }` at build time, so
everything a default scope does applies: associations and counts skip
deleted rows, `unscoped` sees them, `Member.new` is not affected. A soft
`destroy` runs the `before/around/after_destroy` and `after_destroy_commit`
callbacks but leaves `dependent:` associations and counter caches alone (the
row is still there); destroying a deleted record again does nothing.
`with_deleted`/`only_deleted` are class methods (they drop the default
scope, so call them first: `Member.only_deleted.where(...)`). Index the
column (`add_index :members, :deleted_at`).

## Full-text search

```ruby
class Book < ApplicationRecord
  searchable :title, :summary              # tokenize: "porter unicode61" (SQLite), language: "english" (PostgreSQL)
end

Book.search("coffee grinder")              # every word must match; best first
Book.published.search("espr", prefix: true).limit(10)
```

The same API on the three databases, each with its own engine (the
database's own full-text search, no separate search service):

* **SQLite**: at boot (after migrations) Rusp creates `books_fts`, an
  external-content FTS5 table, and triggers that keep it current on every
  insert, update and delete, whoever writes (save, `update_all`, raw SQL,
  another process). It rebuilds the index when the table is new or the
  column list changed. Ranked by bm25.
* **PostgreSQL**: a GIN index over `to_tsvector('english', title || ' ' ||
  summary)` (an expression index: the server keeps it current); the query
  is `@@ to_tsquery(...)` with every word required (`word:*` with
  `prefix: true`), ranked by `ts_rank`. `language:` picks the text search
  configuration (stemming, stop words).
* **MySQL**: a `FULLTEXT` index on the columns, queried with `MATCH ...
  AGAINST (... IN BOOLEAN MODE)` (`+word`, `+word*` with `prefix: true`),
  ranked by relevance. InnoDB ignores words shorter than
  `innodb_ft_min_token_size` (3) and its stop words.

The index is named after the table and a digest of the columns, so
changing `searchable` replaces it at the next boot. User input never
reaches the engine as syntax: on SQLite every word is quoted, on the
servers words are reduced to letters and digits. An explicit `order`
replaces the ranking. `test/database_adapters_test.rb` runs the same
search checks on the three.

## Validating params (Rusp::Validator)

```ruby
errors = Rusp::Validator.check(params, title: "required|max:120",
                                        email: "required|email",
                                        age:   "nullable|integer|min:18",
                                        role:  "in:admin,editor",
                                        password: "required|min:8|confirmed")
if errors.any?
  render json: { errors: errors.to_h }, status: :unprocessable_entity
  # {"errors": {"email": ["must be a valid email address"], "age": ["must be at least 18"]}}
end
data = Rusp::Validator.validated(params, title: "", email: "")   # only the named fields
Rusp::Validator.validate!(params, ...)   # raises Rusp::ValidationFailed (#errors)
```

Rules: `required nullable string integer numeric boolean accepted email
url uuid date alpha alpha_num alpha_dash min:N max:N between:A,B size:N
digits:N in:a,b not_in:a,b regex:PATTERN confirmed same:field
different:field starts_with:x ends_with:x`. `min`/`max`/`between`/`size`
compare numbers when the field is `integer` or `numeric`, else lengths. An
absent or blank field is checked only by `required`; a failed `integer`
stops that field's other rules. The result is the same `Rusp::Errors` a
model has (`to_h`, `full_messages`, `[]`, `any?`, `as_json`).

## Migrations

Migrations are the Rails classes (`class CreateBooks <
ActiveRecord::Migration`, one per file named `<version>_<name>.rb`); a
version tag such as `[8.0]` is accepted and ignored. They are compiled into
the binary: `rusp build` registers each class with the version from its
file name, and compiles `db/schema.rb` in for `db:schema:load`. As in
Rails, `db/schema.rb` (`ActiveRecord::Schema[8.1].define(version: ...)`,
one `create_table` block per table) is written in development after
`rusp db:migrate`, a rollback, or `rusp server` applying a new migration,
and by `db:schema:dump`. `rusp generate migration` writes the class form. Changes SQLite cannot make with `ALTER TABLE` (defaults,
NULL, type, foreign keys, dropping a referenced column) rebuild the table,
keeping its rows, indexes and triggers. Each migration runs in its own
transaction, with foreign keys checked before the commit. A class that
calls `disable_ddl_transaction!` in its body runs without one, for
`add_index ..., algorithm: :concurrently` (PostgreSQL's `CREATE INDEX
CONCURRENTLY`, refused inside a transaction with a message saying so).
On MySQL, `add_index` and `remove_index` take `algorithm:` (`:inplace`,
`:instant`, `:copy`) and `lock:` (`:none`, `:shared`, `:exclusive`).
SQLite ignores those options (docs/deploy.md#migrations-beside-live-traffic).

Rusp also has a block form, compiled the same way:

```ruby
Rusp.migration 20261222120000, "create books" do      # reversible: db:rollback undoes it
  create_table :books do |t|
    t.string :title, null: false
    t.references :author, null: false, foreign_key: true   # author_id NOT NULL REFERENCES authors, indexed
    t.timestamps
  end
end

Rusp.migration 20261222120100, "backfill" do          # explicit directions
  up   { execute "UPDATE books SET views = 0 WHERE views IS NULL" }
  down { execute "UPDATE books SET views = NULL WHERE views = 0" }
end
```

On a server the binary runs the tasks itself (`Rusp.migrate!`,
`Rusp.rollback!(steps)`, `Rusp.migration_status` and `Rusp.schema_dump`
from Ruby):

```
./bin/app db:migrate              apply pending migrations
./bin/app db:rollback [STEPS]     undo the last STEPS (default 1, or STEP=n)
./bin/app db:migrate:status       up/down per migration
./bin/app db:seed                 run db/seeds.rb
./bin/app db:setup                migrate, then seed
./bin/app db:schema:dump          write db/schema.sql
```

## Seeds

`rusp build` compiles `db/seeds.rb` in; `./bin/app db:seed` migrates, then
runs each `Rusp.seed do ... end` block in a transaction (a seeds file
without `Rusp.seed` is the body of one).

## Differences from the Rails Guides

The Rails Guides apply, with these differences (and the limits below).
`test/active_record_parity_test.rb` checks the API against `examples/parity`.

* A relation answers the Array methods Rails delegates to its records
  (`posts[0]`, `posts[-1]`, `posts[1..2]`, `slice`, `join`, `+`, `-`,
  `&`, `|`, `intersect?`, `sample`, `shuffle`, `reverse`, `rotate`,
  `compact`, `index`, `rindex`, `split`, `in_groups`, `in_groups_of`,
  `to_sentence`, `to_fs`/`to_formatted_s`, `as_json`, `to_xml`) and
  Enumerable's with a block (`map`, `select`, `reject`, `find`,
  `each_with_index`, `each_slice`, `group_by`, `index_by`, `sum`,
  `sort_by`, `min_by`, `partition`, ...): the first loads the records with
  one query, the rest reuse them. Without a block `count`, `sum(:col)`,
  `first(n)`, `select(:col)` and `find(id)` stay SQL, and `include?` on a
  relation not loaded is one `EXISTS` query. `to_xml` writes what the
  `activemodel-serializers-xml` gem does (an empty relation's root is the
  model's plural); there is no `encode_with` (no YAML of records). A
  column name on a relation (`Post.all.title`) is Rails 8.1's NoMethodError,
  word for word: `undefined method 'title' for an instance of
  ActiveRecord::Relation`.
  The Array methods (`[]`, `join`, `+`, `index`, ...; not Enumerable's)
  are compiled only into an app whose code calls one on a relation: on a
  query chain (`Post.where(...).order(:id)[0]`), a scope or a has_many
  (`post.comments.join(", ")`), or a variable or `@ivar` assigned one
  (`@posts = Post.published`, then `@posts[0]` in a view). Their names are
  on every Array and String, and the relation having them too costs every
  other app's binary (the CRUD benchmark's by 82 KB). A relation that
  reaches such a call another way (a method's parameter) needs
  `RUSP_RELATION_RECORDS=1` at build time, or a `.to_a` first; `rusp
  console` always has them.
  `inspect` is Rails' (`#<ActiveRecord::Relation [#<Post id: 1, ...>,
  ...]>`, an association's `ActiveRecord::Associations::CollectionProxy`):
  ten records at most, then `...`; a relation not loaded reads them with
  one `LIMIT 11` query and stays not
  loaded. A `where` on an association also shows as a CollectionProxy
  (Rails: `ActiveRecord::AssociationRelation`).
* `insert_all`/`upsert_all` return an `ActiveRecord::Result`; `on_duplicate:` with raw SQL is not supported.
* Enum `changes` report the stored values, not the labels.
* `serialize` coders: JSON only (no YAML in the binary).
* `has_secure_password` writes bcrypt digests. `signed_id`,
  `generates_token_for` and `encrypts` use Rusp's formats (HMAC-SHA256 and
  AES-256-GCM keyed from `SECRET_KEY_BASE`, stored as `rusp1:iv.ciphertext`);
  `Rusp::RailsCompat.enable!` reads and writes the token formats of an
  existing Rails app.
* `inverse_of:` must be declared; `dependent: :destroy_async` destroys at
  once; `dependent:` runs after the model's own `before_destroy` callbacks
  (unless those are declared with `prepend: true`).
* Rows of an STI table are read with the generic (slower) column reader.
* `default_scope`'s `all_queries:` is ignored.
* `after_commit` runs once per save, not once per record per transaction.
* Validation `message:` cannot be a Proc. `errors.messages`/`details` are
  keyed by the attributes as declared (Symbols); `errors.to_h` uses Strings.
* `optimizer_hints` is accepted and ignored; `explain` is SQLite's
  `EXPLAIN QUERY PLAN`; `isolation:` is ignored.
* Migrations: `comment:`, `precision:` and `scale:` are accepted and
  ignored on SQLite; decimals are REAL.
* `ActiveRecord::Base.connection` is a thin adapter: `execute`,
  `exec_query`, `select_value(s)`, `select_rows`, `select_one`, `quote`,
  `tables`, `table_exists?`, `transaction`.
* The core extensions (`blank?`, `present?`, `presence`, `squish`,
  `5.minutes`) are loaded only when app code uses them.

## Side by side with Rails 8.1

`examples/rails_parity` runs one script of everyday ActiveRecord usage
(`app/models/parity_script.rb`, 140 cases) unchanged in a real Rails 8.1.4
app and in Rusp, with the same models (Author, Post, Comment: has_many,
belongs_to, `dependent: :destroy`, a scope with an argument, a class
method), migrations and seeds. `test/rails_parity_test.rb` runs it
compiled and under `rusp db:seed` and compares each case's result (its
`inspect`, or the error's class and message) and its SQL statements with
Rails' output (`test/fixtures/rails_parity/rails.txt`; `regen.sh` there
writes it again from a scratch Rails app). Both apps collect the SQL with
the same `ActiveSupport::Notifications.subscribe("sql.active_record")`
(`app/models/parity_sql.rb`).

| Area | Cases | Same as Rails 8.1 | Differs |
|---|---|---|---|
| Finders: `find`, `find([ids])`, `find_by`, `find_by!`, `where` with a hash, array (one value, with `nil`), range (closed, exclusive, endless), nil, `not` (one and two keys), `or`, a string; `first`/`last`/`take` with and without n, `find_each`, `find_or_create_by` | 28 | 28 | |
| Chaining: `order`, `limit`/`offset`, `select`, `pluck`, `pick`, `ids`, `distinct`, `group`/`having` counts, `joins`, `includes` (with and without `references`), `preload`, `eager_load`, `left_joins`, `merge`, `none`, `unscope`, `reorder`, `rewhere` | 22 | 22 | |
| Scopes and class methods on a relation (`Post.where(...).published`, `Post.all.popular(12)`, `Post.where(...).titles`) | 4 | 4 | |
| Calculations: `count`, `count(:col)`, `count` with `limit`, `sum`, `average` (grouped too), `minimum`, `maximum`, `exists?`, `any?`, `many?`, `empty?`, `size` (loaded and not), `length`, grouped `sum` | 18 | 18 | |
| Enumerable on a relation: `each`, `map`, `select` with a block, `[0]`, `[1..2]`, `to_a`, `group_by`, `index_by`, `sum` with a block | 9 | 9 | |
| `inspect` of a record, a relation, `none`, an association | 4 | 4 | |
| Writes: `save`/`save!`, `errors`, `create`/`create!`, `update`/`update!`, `update_all`, `delete_all`, `destroy`, `destroy_all`, `touch`, `increment!`, `reload`, a new record's `attributes` | 17 | 17 | |
| Associations: `create`, `build`, `<<`, `count`, the loaded association, `belongs_to`, `dependent: :destroy` | 7 | 7 | |
| Errors: a column on a relation, a missing method, an unknown attribute, an unknown column (SQLite's message, the SQL and a caret), `find(nil)` | 5 | 5 | |
| Transactions: nested (joined), `requires_new:` (a savepoint), an exception that rolls back | 3 | 3 | |
| Schema defaults: a foreign key restricts deleting a parent, timestamps are `NOT NULL` | 2 | 2 | |
| `ActiveSupport::Notifications.instrument` / `subscribe` in the app's code | 1 | 1 | |
| Times: the class, zone, `inspect`, `to_s`, `iso8601`, `as_json`, parts, `strftime`, arithmetic, comparisons, `in_time_zone`, `Time.zone` | 20 | 0 | a datetime reads as a String (below) |
| **All** | **140** | **120** | **20** |

Found by this comparison and fixed: `Post.preload(:author)` raised
ArgumentError; a loaded `post.comments` ran a COUNT for `size` (each call
built a new relation); every `update` loaded its `belongs_to` parent to
check it exists (Rails 7.1+ checks only when the key is nil or changed);
error and relation classes were Rusp's names (`Rusp::RecordNotFound`,
`Rusp::Relation` in a NoMethodError), not Rails'; `find_by!` did not say
what it looked for; `select(:title)` records had no `"id" => nil`;
`inspect` showed times to the second and did not cut long strings;
`preload` and `eager_load` were `includes` (now: separate queries, and
one LEFT OUTER JOIN query with Rails' `t0_r0` column names, has_many
included); `average` was a Float; an unknown column's error had SQLite's
message alone and was not in the `sql.active_record` events; the
migration DSL's defaults were Rusp's (`t.references` NOT NULL with a
cascading foreign key, nullable timestamps, foreign keys in
`create_join_table`).

What still differs, and why:

* **Times are Strings.** `post.created_at` is `"2026-12-29 22:41:32"` (a
  String, to the second; the column keeps microseconds and `inspect`
  and comparisons in SQL use them), where Rails gives an
  `ActiveSupport::TimeWithZone`; `Time.zone` is not there yet.
* **`includes` of a plain `belongs_to`** comes in the records' own query
  (a LEFT OUTER JOIN) when nothing in the relation reads differently with
  the table joined; Rails runs a second query. The records are the same,
  in one statement. `preload` always runs separate queries, as in Rails.
* **Transactions.** A save or destroy that writes one row and nothing
  else (no callbacks, counter caches, touches or dependents) runs
  without BEGIN/COMMIT: SQLite commits the statement on its own, and the
  write lock is held for that statement alone. The test counts
  transaction statements apart.
* **The SQL text** of the same queries is Rails' for the cases above,
  with values written in on SQLite as its Rails driver logs them; a
  server database's statements keep their binds.

## Limits of the data layer

What cannot work under Spinel's whole-program, ahead-of-time compilation,
or works differently on purpose. `rusp build` refuses the first group
in app code (`app/`, `lib/`) with a `file:line` message, rather than
letting it fail at run time.

Not possible (the build fails with `file:line`):

* **Methods made at run time**: `method_missing`, `respond_to_missing?`,
  `define_method`, `instance_variable_get/set`, `eval`,
  `class_eval`/`module_eval`, `instance_eval` with a string,
  `class << obj`. Spinel compiles every method ahead of time; a method that
  does not exist in the source, or code in a string, has nothing to
  compile to. The model DSL's uses of these (attribute methods, dynamic
  finders, association methods, callbacks by name, scopes) are generated
  as plain Ruby by `rusp build` instead.

Compiled as tables of the program's names (in `app/`; `lib/` is required
as written, where they stay refused):

* **`constantize`, `safe_constantize`, `Object.const_get(string)`**: a
  `case` over the app's classes and modules (tmp/rusp/runtime_names.rb); an
  unknown name raises NameError (`safe_constantize`: nil).
* **`send`/`public_send`/`__send__` with a computed name**: each call
  site gets its own `case` over the methods its receiver's class has
  (with no receiver or `self`: the enclosing class's; a constant: its class
  methods; `Model.new(...)`, `Mailer.with(...)`: the instance methods; a
  class the run names, as `x.constantize.public_send(m)`: each class's own
  class methods; anything else: every method the app defines). A model
  also answers its attributes by name and `<column>_before_type_cast`. A
  name outside the set raises NoMethodError. No call site makes the rest
  of the program dispatch by name.
* **`String#to_sym`/`intern` on run-time strings**: a `case` over the
  Symbols the program spells (literals, `%i[]` words, keyword names, the
  columns); any other String raises ArgumentError.

The app file is compiled from a line-for-line rewrite (only the method
name changes: `.rusp_constantize`, `.rusp_dyn_3(...)`, `.rusp_to_sym`), so
line numbers in errors are the file's own.
* **Relation and association extensions**: `relation.extending(Module)`,
  `extending do ... end`, `has_many :x do ... end`, `has_many :x,
  extend: M` add methods to one object at run time. Write a scope or a
  class method (they chain on relations and associations).
* **Reopening a model or framework class at run time** (outside the
  source): the program is fixed when it is compiled.

Works differently:

* **Dates and times are Strings.** `datetime`/`date`/`time` columns are
  read as the UTC text SQLite stores (`"2026-12-22 10:00:00"`), not
  as time-zone-aware Time objects; assigning a `Time` stores it as UTC
  text. Parsing every timestamp into a Time on read would cost a
  measurable share of a page (and `require "time"` is excluded from
  Rusp); comparisons, ordering and `where(created_at: a..b)` work on
  the text form. Use `Rusp::I18n.l` / `Rusp.to_time` to format or parse.
* **Decimals are Floats** (SQLite REAL; PostgreSQL and MySQL `numeric`/`decimal` values are read as Floats too); there is no BigDecimal.
* **Multiple databases** are routed by table (see "Multiple databases"),
  shards by `connected_to(shard:)`; no connection pool (a
  worker is single-threaded, one connection per database). No row
  locks on SQLite (see "Transactions and locking"); isolation levels are
  ignored. See "PostgreSQL and MySQL" for what differs per database.
* **Integer primary keys named `id`.** `primary_key:` works on
  associations, but a model's own primary key is `id` (no composite keys,
  no `self.primary_key = "uuid"`).
* **`inverse_of:` must be declared**: there is no automatic inverse
  detection (it would add work to every association read in
  the hot path).
* **Unselected attributes read as `nil`** (no `MissingAttributeError`).
* **Blocks and lambdas in models become methods at build time**: the
  block's body is copied into a generated method (its `self` is the
  record, or the relation for association scopes and `default_scope`), so
  it cannot close over local variables of the class body.
* **Migrations** in the block form (`Rusp.migration ... do`) and in the
  class form are both compiled into the binary; there is no `db/migrate`
  directory read at run time. `db:schema:load` loads the `db/schema.rb` of
  the build.
* **Encryption and token formats** are Rusp's own (AES-256-GCM,
  HMAC-SHA256 keyed by SECRET_KEY_BASE): values encrypted in another
  format cannot be read, and other software cannot read Rusp's.
* **`includes`** preloads with separate queries (a plain `belongs_to` may
  come in the records' own query), or joins the included
  table when a `where` or `references` names it (`eager_load` always
  joins; a polymorphic, `through:` or habtm association is preloaded);
  `joins` does not alias tables (joining a table twice needs a string join).
* **A scope body that returns `nil`** returns `nil` (not `all`).

