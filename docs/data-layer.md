# The data layer (Rusp::Record)

Rusp's ORM runs on SQLite, PostgreSQL or MySQL: models, queries, associations,
validations, callbacks and migrations are plain Ruby classes
(`class Post < ApplicationRecord`, `class ApplicationRecord <
ActiveRecord::Base`, `class CreatePosts < ActiveRecord::Migration`,
`rescue ActiveRecord::RecordNotFound`; `ActiveRecord::Base` and the names beside it are
aliases of Rusp's own classes).
`examples/parity` is an app covering the API, checked by
`test/active_record_parity_test.rb`; `examples/library` and
`test/record_feature_test.rb` cover the rest. The "API coverage" table at
the end lists every area, and "Limits of the data layer" what is not
possible under Spinel, and why.

Spinel compiles the whole program ahead of time and has no `eval`,
`define_method` or `instance_exec` of arbitrary blocks, so `rusp build`
does the model DSL's metaprogramming at build time, as plain Ruby:

* it copies `app/models` to `build/models`, replacing every block or
  lambda the model DSL would otherwise run with `instance_exec` (`before_save { ... }`,
  `if: -> { ... }`, `has_many :comments, -> { order(:id) }`,
  `default_scope { ... }`, `validates_each ... do`, `normalizes ..., with:`,
  `generates_token_for ... do`, `attribute ..., default: -> { ... }`,
  `reject_if:`, uniqueness `conditions:`) with a `Rusp::FnRef` naming a
  method it generates (line numbers stay the same);
* it reads `db/migrate` and `app/models` and writes `build/attributes.rb`:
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
* it rewrites `ActiveRecord::Migration` classes (a version tag such as `[8.0]` is accepted and ignored) into `build/migrate`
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
`config/database.yml` (adapter, database, host, ... per environment) picks the database per environment;
`RUSP_ENV` names the environment (default `development`) and
`DATABASE_URL`, when set, overrides the entry:

```yaml
default: &default
  pool: 5
  timeout: 5000

development:
  <<: *default
  adapter: sqlite3
  database: db/development.sqlite3

production:
  <<: *default
  adapter: postgresql            # or mysql2 (also: postgres, mysql, trilogy)
  host: <%= ENV.fetch("DB_HOST", "127.0.0.1") %>
  port: 5432
  database: myapp
  username: myapp
  password: <%= ENV["DB_PASSWORD"] %>
  # socket: /var/run/postgresql   (a Unix socket directory; MySQL: the socket file)
  # schema_search_path: app       (PostgreSQL); sql_mode: ... (MySQL); other keys are session settings
```

```
DATABASE_URL=postgres://user:pass@db.internal:5432/myapp
DATABASE_URL=postgres://user:pass@/myapp?host=/var/run/postgresql
DATABASE_URL=mysql2://user:pass@127.0.0.1:3306/myapp
DATABASE_URL=mysql2://user:pass@localhost/myapp?socket=/tmp/mysql.sock
```

`rusp build` compiles database.yml into the app (`build/database.rb`;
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
cannot compile). SQLite is still part of Rusp's core for now, so a SQLite
app without `rusp_sqlite` builds, with a note; the adapters' code moves
into their gem directories (`gems/rusp_*`) in a later release.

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

* **PostgreSQL** (`lib/rusp/record/adapters/postgresql.rb`): protocol v3; SCRAM-SHA-256, md5 and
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
* **MySQL** (`lib/rusp/record/adapters/mysql.rb`): handshake v10; caching_sha2_password
  (the fast path from the server's cache; the full authentication sends
  the password over a Unix socket, or RSA-OAEP-encrypted with the server's
  public key over TCP: `lib/rusp/record/adapters/mysql_rsa.rb` parses the key and does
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
  catalog queries drain it first. Parking is on by default with
  PostgreSQL (`RUSP_DB_PARK=0` turns it off) and opt-in with MySQL
  (`RUSP_DB_PARK=1`: with many workers its parked path cost more CPU than
  it saved, docs/performance-data.md; `RUSP_DB_POOL=n` gives a worker n
  connections for parked reads),
  `RUSP_PG_PIPELINE` / `RUSP_MYSQL_PIPELINE` cap the queries in flight
  (32 / 8). A query that is slow on the server still holds up the queries
  queued behind it on the same connection (the server runs them in
  order), but no longer the worker's requests that do not wait on it. TLS
  to the database is not implemented (use a Unix socket, a private network
  or a tunnel); `sslmode=require` is refused rather than silently ignored.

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

```yaml
# config/database.yml: the three-tier form (environment, database, settings)
production:
  primary:
    adapter: sqlite3
    database: storage/production.sqlite3
  primary_replica:                  # a read-only copy (Litestream, LiteFS, a streaming replica)
    adapter: sqlite3
    database: storage/replica.sqlite3
    replica: true
  animals:
    adapter: postgresql
    url: <%= ENV["ANIMALS_DATABASE_URL"] %>
    migrations_paths: db/animals_migrate      # the default for "animals"
```

```ruby
class ApplicationRecord < ActiveRecord::Base
  primary_abstract_class
  connects_to database: { writing: :primary, reading: :primary_replica }
end

class AnimalsRecord < ApplicationRecord
  self.abstract_class = true
  connects_to database: { writing: :animals }
end

class Dog < AnimalsRecord; end                     # Dog's queries go to animals

ActiveRecord::Base.connected_to(role: :reading) { Post.count }   # primary_replica
ActiveRecord::Base.connected_to(role: :reading) { Post.create! } # Rusp::ReadOnlyError
Rusp.connected_to(database: :animals) { Rusp::DB.execute("VACUUM") }
Dog.transaction { ... }                              # BEGIN on animals

# config/application.rb: GET/HEAD read from replicas unless this client wrote
# within 2 s (a cookie): automatic role switching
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

## Models

```ruby
class Book < ApplicationRecord
  belongs_to :author, counter_cache: true, touch: true
  belongs_to :publisher, optional: true
  has_many :reviews, dependent: :destroy
  has_many :taggings, dependent: :delete_all
  has_many :tags, through: :taggings
  has_and_belongs_to_many :categories              # join table books_categories
  has_many :comments, as: :commentable, dependent: :destroy

  enum :status, [:draft, :published, :archived]    # integer column
  searchable :title, :summary                      # SQLite FTS5
  paginates_per 10

  validates :title, presence: true, length: { maximum: 120 }
  validates :isbn, uniqueness: { scope: :publisher_id }

  scope :recent, -> { order(created_at: :desc) }
  scope :longer_than, ->(n) { where("pages > ?", n) }

  def self.cheap(limit = 10)                       # class methods chain like scopes
    where("price < ?", limit)
  end

  before_save :normalize_title
  after_create_commit :notify                      # after the outermost COMMIT
end

class Comment < ApplicationRecord
  belongs_to :commentable, polymorphic: true, counter_cache: true
end
```

## Associations

| Declaration | Gives |
|---|---|
| `belongs_to :author` | `book.author`, `book.author = a`, presence validation of `author_id` (`optional: true` skips it) |
| `belongs_to :commentable, polymorphic: true` | reads `commentable_type`/`commentable_id`; `comment.commentable = book` sets both |
| `belongs_to ..., counter_cache: true` | keeps `books.comments_count` (or `counter_cache: :name`) on create, destroy and when the foreign key changes; `Book.reset_counters(id, :comments)` |
| `belongs_to ..., touch: true` | the parent's `updated_at` moves on save, destroy and `touch` |
| `has_many :reviews` / `has_one :cover` | `book.reviews` (a relation: chain `where`, `order`, `count`...), `book.review_ids`, `book.reviews.create(...)`, `.build`, `<< review` |
| `has_many :comments, as: :commentable` | the other side of a polymorphic belongs_to |
| `has_many :tags, through: :taggings` | joins through the middle model; `through:` can go through another `through` (`Author has_many :tags, through: :books`) or through a `has_many` (`has_many :reviews, through: :books`); `source:` names the source association; `book.tags << tag` creates the Tagging, `book.tags.delete(tag)` removes it |
| `has_and_belongs_to_many :categories` | join table `books_categories` (the two table names, sorted); `join_table:`, `foreign_key:`, `association_foreign_key:`; `<<` and `delete` add and remove join rows |
| `dependent:` | `:destroy` (callbacks run), `:delete_all` (one DELETE), `:nullify`, `:restrict_with_error`, `:restrict_with_exception`. habtm join rows always go with the record. |

## Eager loading

```ruby
books = Book.published.includes(:author, :tags, comments: :commentable).order(:id).page(1)
books.each { |b| b.author.name; b.tags.map(&:name) }   # 1 query per association, not per book
Author.includes(books: [:tags, :reviews])              # nested
```

`preload` and `eager_load` are aliases. A plain `belongs_to` (not
polymorphic, no scope, a target with an `id` and no default scope or STI)
is loaded in the records' own query, by `LEFT OUTER JOIN` of its table
(aliased, so a model that belongs to its own table works too): no extra
query, which matters most on PostgreSQL and MySQL, where each query is a
round trip. That happens only when every condition and ordering of the
relation names its columns with their table, as the hash forms do
(`where(status: 1)`, `order(created_at: :desc)`); a string fragment
(`where("title LIKE ?", q)`), `select`, `group`, `joins` or `from`
keeps the separate query. Every other association costs one query
whatever the number of records (`belongs_to` loads by id, `has_many` by
foreign key, `through`/habtm with one JOIN that also returns the owner's
id; polymorphic `belongs_to` one query per type). Readers then return the
loaded records, one object per id; `book.reviews.size` uses the loaded
list.
`Rusp::DB.query_count` counts statements, for tests that guard against N+1.

## Querying

```ruby
Book.where(status: :published, author_id: [1, 2])          # IN; enum labels map to integers
Book.where(created_at: (Time.now - 86_400)..Time.now)       # BETWEEN; a.. / ..b / a...b
Book.where("pages > ?", 100).where.not(isbn: nil)
Book.where(pages: 100).or(Book.where(featured: true))
Book.where(author_id: Author.where(name: "Ann").select(:id)) # subquery
Book.joins(:author).where(authors: { name: "Ann" })         # INNER JOIN on the association
Author.left_joins(:books).where(books: { id: nil })         # authors without books
Author.joins(:tags)                                         # joins through has_many :through
Book.select(:id, :title).distinct.order(title: :desc).limit(10).offset(20)
Book.order(:id).reorder(pages: :desc); Book.where(pages: 1).rewhere(pages: 2); Book.none
Book.count; Book.count(:price); Book.sum(:pages); Book.average(:price); Book.minimum(:pages); Book.maximum(:pages)
Book.group(:status).count            # {"draft" => 3, "published" => 5}
Book.group(:author_id).having("COUNT(*) > ?", 1).sum(:pages)
Book.pluck(:title); Book.pluck(:id, :title); Book.pick(:title); Book.ids
Book.exists?(5); Book.exists?(title: "Dune"); Book.find(5); Book.find_by(title: "Dune"); Book.first!; Book.last; Book.take
Book.find_by_sql("SELECT * FROM books WHERE ...", [binds])
Book.find_each(batch_size: 500) { |b| ... }                 # by id, one query per batch
Book.find_in_batches(batch_size: 500) { |list| ... }
Book.in_batches(of: 1000) { |rel| rel.update_all(views: 0) }
Book.where(...).update_all(status: 2); Book.where(...).update_all("views = views + 1"); .delete_all; .destroy_all
```

### Scopes

```ruby
scope :published, -> { where(published: true) }
scope :longer_than, ->(n) { where("pages > ?", n) }
scope :featured_first, lambda { order(featured: :desc) }
scope :titled, -> do
  where.not(title: nil)
end
```

`Book.published`, `Book.where(x).published.longer_than(100).recent` and
class methods (`Book.where(x).cheap(5)`) all chain: inside a scope body
called on a relation, `where`/`order`/`all` continue from that relation
(scoping). A scope body that returns `nil` returns `nil` (not `all`).

### Enums

```ruby
enum :status, [:draft, :published, :archived]     # or { draft: 0, published: 10 }, prefix: true, suffix: :state
book.status            # => "draft"   (stored as 0)
book.published?        # predicate
book.published!        # sets and save!s
book.status = :archived; book.status = "archived"; book.status = 2
book.status = "bogus"  # ArgumentError: 'bogus' is not a valid status
Book.published; Book.not_published; Book.where(status: :published); Book.statuses  # {"draft"=>0, ...}
```

`as_json`, `pluck` and `group(...).count` give labels.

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

## Records

```ruby
Book.create(title: "Dune", author: herbert)           # belongs_to writers work in attribute hashes
Book.find_or_create_by(title: "Dune") { |b| b.pages = 412 }
Book.find_or_initialize_by(isbn: "...")
Book.where(slug: "x").first_or_create(title: "X")     # also first_or_initialize, create_or_find_by
book.update(title: "x"); book.update!(...); book.update_attribute(:title, "x")   # no validations
book.update_column(:views, 3); book.update_columns(views: 3, featured: true)    # no callbacks, no updated_at
book.increment!(:views); book.increment!(:views, 5); book.decrement!(:stock)    # atomic UPDATE
book.toggle!(:featured); book.touch; book.touch(:published_at)
book.destroy; book.destroy!; book.delete; book.reload
Book.update_counters(id, views: 1); Book.increment_counter(:views, id)
```

Values are cast to the column type on assignment (`"42"` for an integer
column becomes `42`, `"1"`/`"0"` for a boolean column `true`/`false`, `""`
for a number `nil`), and new records start with the columns' defaults.

### Dirty tracking

```ruby
book.title = "New"
book.changed?                 # true (assigning the same value is not a change)
book.changed                  # ["title"]
book.changes                  # {"title" => ["Old", "New"]}
book.title_was; book.title_changed?; book.title_change
book.attribute_was(:title); book.attribute_changed?(:title); book.restore_attributes
book.save
book.saved_change_to_title?   # true;   book.saved_change_to_attribute?(:title)
book.previous_changes         # {"title" => ["Old", "New"], "updated_at" => [...]}
book.title_before_last_save
```

### Callbacks

```ruby
before_validation :normalize, on: :create
before_save :slugify, if: :title_changed?
before_save { self.slug = title.parameterize }        # blocks and lambdas work too
around_save :timed                                    # def timed; ...; yield; ...; end
after_create_commit -> { NotifyJob.perform_later("id" => id) }
after_save_commit :reindex, unless: -> { draft? }
after_initialize :defaults                            # new records and records read from the database
after_find :remember
before_destroy :check_permission, prepend: true
```

`before/after/around_validation|save|create|update|destroy`,
`after_initialize`, `after_find`, `after_touch`, `after_commit` (`on:`),
`after_create/update/destroy/save_commit`, `after_rollback`, with
`if:`/`unless:`/`on:`/`prepend:`. `throw :abort` in a `before_*` callback
halts the save (`save` returns false, `save!` raises
`ActiveRecord::RecordNotSaved`) or the destroy. `rusp build` turns
blocks and lambdas into methods of the model.

## Transactions and locking

```ruby
ActiveRecord::Base.transaction do        # also Book.transaction, Rusp.transaction
  order.save!
  Book.transaction(requires_new: true) do  # a SAVEPOINT
    charge!                              # if this raises, only the inner block is undone
  end
  Book.transaction do                    # no requires_new: joins the outer transaction
    raise ActiveRecord::Rollback         # ...so this is swallowed here and undoes nothing
  end
  raise ActiveRecord::Rollback if suspicious?   # rolls the whole transaction back silently
end
order.with_lock { order.update!(paid: true) }  # a transaction that reloads the row first
```

Nested transactions: without `requires_new: true`
they join the enclosing one. A record created in a transaction that rolls
back is new again (`new_record?`, no id) and gets `after_rollback`.
An exception rolls the transaction back and propagates. Each `save`
and `destroy` is itself a transaction (a savepoint when nested), so an
exception in an `after_save` undoes the write, re-raises, and leaves the
record as it was (`new_record?` again for a create). Top-level
transactions are `BEGIN IMMEDIATE`, so concurrent writers in other worker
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

Optimistic locking: a `lock_version` integer column (default 0) makes
every update and destroy check it; `Rusp::StaleObjectError` if another
process changed the row first. Assigning `lock_version` from a form uses
the version the client saw:

```ruby
rescue_from Rusp::StaleObjectError, with: :conflict   # render 409
```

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

Migrations are written as classes, one class per file named
`<version>_<name>.rb`:

```ruby
class CreateBooks < ActiveRecord::Migration
  def change
    create_table :books do |t|
      t.string :title, null: false, limit: 120
      t.references :author, foreign_key: true
      t.virtual :slug, type: :string, as: "lower(title)", stored: true
      t.check_constraint "length(title) > 0", name: "title_present"
      t.timestamps
    end
    change_table :authors do |t|
      t.rename :bio, :biography
      t.integer :rank, default: 0
    end
  end
end
```

`rusp build` drops the `[8.0]` and registers each class with the version
from its file name (and turns Rusp's older block form, below, into the
same kind of class). `db:schema:dump` writes `db/schema.rb`; the
next `rusp build` compiles it in, for `db:schema:load`.

```ruby
Rusp.migration 20261222120000, "create books" do      # reversible: db:rollback undoes it
  create_table :books do |t|
    t.string :title, null: false
    t.references :author                       # author_id, NOT NULL, FK ON DELETE CASCADE, indexed
    t.references :commentable, polymorphic: true
    t.integer :status, default: 0
    t.integer :lock_version, default: 0
    t.index :title
    t.timestamps
  end
  create_join_table :books, :categories        # books_categories(book_id, category_id)
  add_column :books, :isbn, :string
  add_index :books, :isbn, unique: true
  add_reference :books, :publisher, foreign_key: true
  rename_column :authors, :bio, :biography
  change_column_default :books, :pages, from: nil, to: 100
  add_foreign_key :reviews, :books
  add_timestamps :tags
end

Rusp.migration 20261222120100, "backfill" do          # explicit directions
  up   { execute "UPDATE books SET views = 0 WHERE views IS NULL" }
  down { execute "UPDATE books SET views = NULL WHERE views = 0" }
end

Rusp.migration 20261222120200, "mixed" do
  add_column :books, :slug, :string
  reversible do |dir|
    dir.up   { execute "UPDATE books SET slug = lower(title)" }
    dir.down { }
  end
end
```

Reversible operations: `create_table`, `create_join_table`,
`add_column`, `add_index`, `add_reference`, `add_timestamps`,
`add_foreign_key`, `rename_column`, `rename_table`, `change_column_null`,
`change_column_default` (with `from:`/`to:`), `remove_column` (with its
type), `remove_index` (with its columns), `remove_reference`,
`remove_foreign_key` (with the table), `drop_table` (with its block).
`execute`, `change_column` and the others raise
`Rusp::IrreversibleMigration` when rolled back unless written in
`up`/`down`. Changes SQLite cannot make with `ALTER TABLE` (defaults, NULL,
type, foreign keys, dropping a referenced column) rebuild the table,
keeping its rows, indexes and triggers. Each migration runs in its own
transaction with foreign keys checked before the commit.

Commands of the app binary (and `Rusp.rollback!(steps)`,
`Rusp.migrate!`, `Rusp.migration_status`, `Rusp.schema_dump` from Ruby):

```
./bin/app db:migrate              apply pending migrations
./bin/app db:rollback [STEPS]     undo the last STEPS (default 1, or STEP=n)
./bin/app db:migrate:status       up/down per migration
./bin/app db:seed                 run db/seeds.rb
./bin/app db:setup                migrate, then seed
./bin/app db:schema:dump          write db/schema.sql
```

## Seeds

```ruby
# db/seeds.rb
Rusp.seed do
  ann = Author.find_or_create_by(name: "Ann Leckie")
  Book.find_or_create_by(title: "Ancillary Justice", author_id: ann.id) { |b| b.status = "published" }
end
```

`rusp build` includes `db/seeds.rb`; `./bin/app db:seed` migrates, then
runs each `Rusp.seed` block in a transaction. Write seeds with
`find_or_create_by` (and `exists?` before `<<`) and running them twice
changes nothing.

## API coverage

What Rusp::Record implements, area by area, checked
by `test/active_record_parity_test.rb` against `examples/parity` and by
`test/record_feature_test.rb` against `examples/library`. "Done" means
the API works as listed (on SQLite); notes give the limits.

| Area | API | Status | Notes |
|---|---|---|---|
| Models | `class ApplicationRecord < ActiveRecord::Base; primary_abstract_class; end`, `self.abstract_class = true`, `self.table_name =` | Done | `ActiveRecord::Base` is `Rusp::Record`. |
| Querying | `where` with values, ranges (`a..b`, `a..`, `...b`), arrays (with `nil`), `nil`, records and associations (`where(author: a)`, polymorphic), joined-table hashes (`where(posts: { published: true })`), SQL with `?` (arrays expand) or `:named` binds, `["sql", binds]` | Done | `normalizes` and deterministic `encrypts` apply to hash conditions. |
| | `where.not` (NAND: `NOT (a AND b)`), `where.missing`, `where.associated`, `or`, `and`, `merge`, `excluding`/`without`, `invert_where`, `rewhere` | Done | `merge` replaces equality conditions on the same column. |
| | `order` (symbols, hashes, strings, `Arel.sql`), `reorder`, `reverse_order`, `in_order_of` (`filter:`), `limit`, `offset`, `distinct`, `none`, `select` (aliases give readers: `select("... AS n").first.n`), `reselect`, `group`/`regroup`, `having`, `unscope`, `only`, `from`, `with`/`with_recursive` (CTEs), `annotate`, `create_with`, `references`, `optimizer_hints` | Done | `none` runs no query. `optimizer_hints` is accepted and ignored. |
| | `first`/`last`/`take` (with `n`), `second`…`fifth`, `forty_two`, `second_to_last`, `third_to_last`, `!` forms, `sole`, `find_sole_by`, `find(id)`, `find(*ids)`, `find([ids])`, `find("12-slug")`, `find_by(hash or sql)`, `find_by!`, `exists?(id / hash / array / false)` | Done | |
| | `count`, `count(:col)`, `distinct.count(:col)`, `sum`, `average`, `minimum`, `maximum`, `calculate`, `pluck` (several columns), `pick`, `ids`, `group(...).count/sum/...` (a Hash; `order("count_all DESC")`) | Done | |
| | `to_sql`, `explain`, `load`/`reload`/`loaded?`, `scoping`, `find_each`/`find_in_batches`/`in_batches` (`start:`, `finish:`, `order:`), `page`/`per` | Done | `explain` is SQLite's `EXPLAIN QUERY PLAN`. |
| | `readonly`, `strict_loading` | Done | Readonly records raise `ReadOnlyRecord` on save/destroy; strict ones raise `StrictLoadingViolationError` on a lazy association load. |
| | `lock`, `lock!`, `with_lock` | Done (SQLite) | No row locks in SQLite: see "Transactions and locking". |
| | `extending` | Not possible | Adds methods to one relation at run time (see below). |
| Persistence | `new`/`create`/`create!` (attribute hashes, arrays, blocks), `save`/`save!` (`validate:`, `context:`, `touch:`), `update`/`update!`, `update_attribute`, `update_column(s)`, `destroy`/`destroy!`, `delete`, `reload`, `touch` (`time:`), `toggle!`, `increment!`/`decrement!` (`touch:`) | Done | |
| | `Model.update(id, attrs)`, `Model.destroy(id)`, `Model.delete(id)`, `update_all` (hash, SQL, `["sql", binds]`), `delete_all`, `destroy_all`, `delete_by`, `destroy_by`, `touch_all`, `update_counters`, `increment_counter`, `reset_counters` | Done | |
| | `insert`, `insert!`, `insert_all`, `insert_all!`, `upsert`, `upsert_all` (`unique_by:`, `returning:`, `update_only:`, `record_timestamps:`) | Done | Return an `ActiveRecord::Result`; `on_duplicate:` with raw SQL is not supported. |
| | `becomes`/`becomes!`, `dup`, `clone`, `frozen?` after destroy (writes raise `FrozenError`), `readonly?`/`readonly!`, `new_record?`, `persisted?`, `destroyed?`, `previously_new_record?`, `previously_persisted?` | Done | |
| | `attributes`, `attributes=`/`assign_attributes` (unknown keys raise `UnknownAttributeError`), `read_attribute`/`write_attribute`/`[]`, `attribute_before_type_cast`/`x_before_type_cast`, `slice`, `values_at`, `has_attribute?`, `attribute_present?`, `attribute_names`, `column_names`, `columns_hash`, `human_attribute_name`, `model_name` | Done | |
| | `cache_key`, `cache_version`, `cache_key_with_version`, `to_param`, `to_key`, `==`/`eql?`/`hash` | Done | `cache_version` has second precision (timestamps are stored to the second). |
| Dirty tracking | `changed?`, `changed`, `changes`, `x_changed?(from:, to:)`, `x_was`, `x_change`, `x_in_database`, `will_save_change_to_x?`, `saved_change_to_x?`, `saved_changes`, `x_before_last_save`, `x_previously_changed?`, `restore_attributes`, `clear_changes_information`, in-place changes of serialized attributes | Done | Enum `changes` report the stored values, not the labels. |
| Attributes | `attribute :x, :type, default:` (value or lambda), virtual attributes, custom types (`ActiveRecord::Type::Value` with `cast`/`serialize`/`deserialize`, `ActiveRecord::Type.register`) | Done | |
| | `serialize :x, coder: JSON` (`type: Hash/Array`), `store :x, accessors:`, `store_accessor` (`prefix:`/`suffix:`), `normalizes` (`apply_to_nil:`, `normalize_value_for`), `alias_attribute`, `attr_readonly` | Done | Coders: JSON only (no YAML in the binary). |
| | `has_secure_password` (`password_challenge`, `authenticate_x`, `password_reset_token`), `has_secure_token` (`regenerate_x`), `generates_token_for`/`find_by_token_for`, `signed_id`/`find_signed`/`find_signed!` | Done | bcrypt digests. Tokens are signed with SECRET_KEY_BASE in Rusp's own format (`Rusp::RailsCompat` adds the other token formats, see examples/campfire). |
| | `encrypts` (`deterministic:`), `encrypted_attribute?`, `ciphertext_for` | Done | AES-256-GCM with a key derived from SECRET_KEY_BASE; the stored format is Rusp's own (`rusp1:iv.ciphertext`). |
| | `enum` (array/hash, integer or string values, `prefix:`, `suffix:`, `scopes: false`, `instance_methods: false`, `default:`, `validate: true`) | Done | |
| Associations | `belongs_to` (required by default, `optional:`, polymorphic, `counter_cache:`, `touch:` incl. a column, `primary_key:`, `foreign_key:`, `class_name:`, `inverse_of:`, `dependent:`, scope lambdas), `has_one`, `has_many`, `has_and_belongs_to_many`, `through:` chains, `has_one :through`, `source:`, `source_type:`, `as:` | Done | `inverse_of` must be declared (no automatic inverse detection). `dependent: :destroy_async` destroys at once. |
| | `dependent:` `:destroy`, `:delete_all`, `:delete`, `:nullify`, `:restrict_with_error`, `:restrict_with_exception` | Done | `dependent:` runs after the model's own `before_destroy` callbacks (declare those with `prepend: true` to run them first). |
| | Collections: `<<`/`push`/`concat`, `build`/`new`, `create`/`create!`, `delete`, `destroy`, `delete_all`, `destroy_all`, `clear`, `replace`, `x=`, `x_ids`/`x_ids=`, `size`/`count`/`length`/`empty?`/`any?`/`exists?`/`include?`, `find`, `where` and scopes, `reload`, `reset` | Done | Records built on an unsaved owner are saved with it. |
| | Singular: `build_x`, `create_x`, `create_x!`, `reload_x`, `reset_x`, `x_changed?`, `x_previously_changed?`; `AssociationTypeMismatch` | Done | |
| | `accepts_nested_attributes_for` (`allow_destroy:`, `reject_if:` incl. `:all_blank`, `limit:`, `update_only:`), autosave, `validates_associated` | Done | Child errors appear as `comments.body`. |
| | `delegated_type`, single-table inheritance (`type`, `sti_name`, `base_class`, subclass scoping, `becomes`, `self.inheritance_column = nil`) | Done | Rows of an STI table are read with the generic (slower) column reader. |
| | Association extensions (`has_many :x do ... end`, `extend:`) | Not possible | See below. |
| Scopes | `scope` (with arguments), class methods chained on relations, `default_scope` (also on `new`), `unscoped` (with a block), `scoping` | Done | `default_scope` `all_queries:` is ignored. |
| Callbacks | `before/after/around` `_validation/_save/_create/_update/_destroy`, `after_initialize`, `after_find`, `after_touch`, `after_commit` (`on:`), `after_create/update/destroy/save_commit`, `after_rollback`; symbols, blocks and lambdas; `if:`/`unless:` (symbols, lambdas, arrays), `on:`, `prepend: true`, `throw :abort`, `skip_callback` | Done | `after_commit` runs once per save (not once per record per transaction). |
| Validations | `presence`, `absence`, `length` (`in:`/`within:`/`is:`, custom messages), `format` (`with:`/`without:`), `numericality` (all options, raw value), `inclusion`, `exclusion`, `uniqueness` (`scope:`, `case_sensitive:`, `conditions:`), `confirmation`, `acceptance`, `comparison`, `validates_associated`, `validates_with`, `validates_each`, `validate :m` / `validate do`, custom `EachValidator`s (`validates :x, email: true`), `validates!` | Done | |
| | Options `on:`, `if:`, `unless:`, `allow_nil:`, `allow_blank:`, `strict:`, `message:` (String/Symbol with `%{value}`, `%{count}`, `%{attribute}`) | Done | `message:` as a Proc is not supported. |
| | `errors.add/[]/messages/details/full_messages/full_messages_for/where/of_kind?/added?/each/delete/import/merge!/to_hash`, I18n (`activerecord.errors.models...`, `activerecord.attributes...`, `errors.format`) | Done | `errors.messages`/`details` are keyed as the attributes were declared (Symbols); `errors.to_h` keeps Rusp's String keys. |
| Transactions | `transaction` (`requires_new:`), `ActiveRecord::Rollback`, savepoints, `after_commit`/`after_rollback`, optimistic locking (`lock_version`, `StaleObjectError`) | Done | `isolation:` is ignored (SQLite is serializable). |
| Migrations | `class X < ActiveRecord::Migration` with `change`, `up`/`down`, `reversible`, `revert` (block or migration); `create_table` (`id:`, `primary_key:`, `force:`), every column type and `null`/`default` (incl. SQL lambdas)/`limit`/`index:`/`unique:`/`collation:`, `t.references` (`polymorphic:`, `foreign_key:`), `t.timestamps`, `t.index`, `t.check_constraint`, `t.virtual` (generated columns), `change_table` (`t.remove/rename/change/...`), `add/remove/rename_column`, `add/remove/rename_index` (`where:`), `add/remove_reference`, `add/remove_timestamps`, `add/remove_foreign_key`, `add/remove_check_constraint`, `change_column(_default/_null)`, `create/drop_join_table`, `rename_table`, `execute`, `say_with_time` | Done | `comment:`/`precision:`/`scale:` are accepted and ignored (SQLite); decimals are REAL (Float). |
| | `db:migrate` (`VERSION=`), `db:rollback` (`STEP=`), `db:migrate:redo`, `db:migrate:up/down VERSION=`, `db:migrate:status`, `db:schema:dump` (`db/schema.rb`, and `db/schema.sql`), `db:schema:load`, `db:structure:dump`, `db:seed`, `db:setup`, `db:reset`, `db:version` | Done | `db:schema:load` loads the `db/schema.rb` that was compiled into the binary (run `rusp build` after dumping). |
| Errors | `RecordNotFound`, `RecordInvalid` (`#record`), `RecordNotSaved`, `RecordNotDestroyed`, `RecordNotUnique`, `NotNullViolation`, `InvalidForeignKey`, `CheckViolation`, `StatementInvalid`, `StaleObjectError`, `ReadOnlyRecord`, `StrictLoadingViolationError`, `AssociationTypeMismatch`, `DeleteRestrictionError`, `SoleRecordExceeded`, `UnknownAttributeError`, `NestedAttributes::TooManyRecords`, `ActiveModel::StrictValidationFailed`, `ActiveRecord::Rollback` | Done | Every `ActiveRecord::Name` constant is an alias of a `Rusp::*` class. A UNIQUE violation during `save` raises `RecordNotUnique`. |
| Connection | `ActiveRecord::Base.connection.execute/exec_query/select_value/select_values/select_rows/select_one/quote/tables/table_exists?/transaction` | Done | A thin adapter over `Rusp::DB`. |
| Core extensions | `blank?`, `present?`, `presence`, `squish`, `5.minutes`/`1.hour`/... | Done | Loaded only when app code uses them (reopening core classes widens every dynamic call). |


## Limits of the data layer

What cannot work under Spinel's whole-program, ahead-of-time compilation,
or works differently on purpose. `rusp build` refuses the first group
in app code (`app/`, `lib/`) with a `file:line` message, rather than
letting it fail at run time.

Not possible (the build fails with `file:line`):

* **Methods made or looked up at run time**: `send`/`public_send`/`__send__`
  with a computed name (`Model.send(params[:x])`), `method_missing`,
  `respond_to_missing?`, `define_method`, `instance_variable_get/set`,
  `const_get`, `constantize`, `eval`, `class_eval`/`module_eval`,
  `instance_eval` with a string, `class << obj`. Spinel compiles every
  method call ahead of time; a computed name, a method that does not exist
  in the source, or code in a string has nothing to compile to. A
  computed `send` (or `to_sym`, below) would also switch the whole program
  to dynamic dispatch. The model DSL's uses of these (attribute methods,
  dynamic finders, association methods, callbacks by name, scopes) are
  generated as plain Ruby by `rusp build` instead.
* **`String#to_sym`/`intern` on run-time strings**: every String literal
  would become a possible method name (and Spinel links its slower
  threaded runtime). Rusp keys errors, attributes and callbacks by
  String; Symbols given in model code are kept as given.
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
* **`t.references`** defaults to `null: false` with a cascading foreign
  key, and `t.timestamps` to nullable columns (Rusp's defaults).
* **Encryption and token formats** are Rusp's own (AES-256-GCM,
  HMAC-SHA256 keyed by SECRET_KEY_BASE): values encrypted in another
  format cannot be read, and other software cannot read Rusp's.
* **`includes`** always preloads with separate queries (`eager_load`
  with conditions on the included table needs `joins` for the conditions);
  `joins` does not alias tables (joining a table twice needs a string join).
* **A scope body that returns `nil`** returns `nil` (not `all`).

