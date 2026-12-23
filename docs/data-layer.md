# The data layer (Facet::Record)

Facet's ORM is Active Record on SQLite: models, queries, associations,
validations, callbacks and migrations are written exactly as in Rails 8
(`class Post < ApplicationRecord`, `class ApplicationRecord <
ActiveRecord::Base`, `class CreatePosts < ActiveRecord::Migration[8.0]`,
`rescue ActiveRecord::RecordNotFound`) and behave as they do there.
`examples/parity` is a Rails-style app covering the API, checked by
`test/active_record_parity_test.rb`; `examples/library` and
`test/record_feature_test.rb` cover the rest. The "Active Record
compatibility" table at the end lists every area, and "Differences from
Active Record" what is not possible under Spinel, and why.

Spinel compiles the whole program ahead of time and has no `eval`,
`define_method` or `instance_exec` of arbitrary blocks, so `facet build`
does Rails' metaprogramming at build time, as plain Ruby:

* it copies `app/models` to `build/models`, replacing every block or
  lambda Active Record would run with `instance_exec` (`before_save { ... }`,
  `if: -> { ... }`, `has_many :comments, -> { order(:id) }`,
  `default_scope { ... }`, `validates_each ... do`, `normalizes ..., with:`,
  `generates_token_for ... do`, `attribute ..., default: -> { ... }`,
  `reject_if:`, uniqueness `conditions:`) with a `Facet::FnRef` naming a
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
  (`Facet::MODEL_CLASSES["Post"] = Post`);
* it rewrites `ActiveRecord::Migration[8.0]` classes into `build/migrate`
  (registered with the version from the file name) and compiles
  `db/schema.rb` in, for `db:schema:load`;
* it refuses runtime metaprogramming in app code (`send` with a computed
  name, `method_missing`, `define_method`, `instance_variable_get`,
  `const_get`, `constantize`, `eval`/`class_eval`, `extending`,
  association extension blocks, `to_sym`) with a `file:line` message.

No `send`, `const_get` or `method_missing` is involved at run time.

## The engine: Facet's own SQLite binding

The ORM talks to SQLite through `Facet::SQLite` (`lib/facet/sqlite.rb`), a
direct binding to the C API, and the engine is the SQLite amalgamation in
`vendor/sqlite` (3.53.4, public domain), compiled once into
`build/sqlite/libfacet_sqlite3.a` (by `cli/build.sh`, or the first
`facet build`, ~15 s) and linked into every database app. Nothing else is
needed at run time: no system `libsqlite3`, no Spinel `sqlite3` package.
It is built single-threaded (`SQLITE_THREADSAFE=0`: a worker is one
process; multi-loop workers serialize every call), with FTS5, WAL and
`synchronous=NORMAL`, no double-quoted string literals, no memory
statistics, no loadable extensions.

* One connection per worker process, opened on first use (never across a
  fork), WAL, busy timeout 5 s, foreign keys on.
* Every statement is prepared once per SQL text and kept for the life of
  the connection (flushed past 1,000 distinct texts).
* Errors are Facet exceptions: `Facet::ConstraintError` (UNIQUE, NOT NULL,
  CHECK, FOREIGN KEY), `Facet::BusyError`, `Facet::SQLError` (syntax,
  unknown table/column), `Facet::CantOpenError`, all `Facet::SQLiteError`
  (with `#code`, the extended result code). A constraint violation during
  `save` becomes a validation error on `:base` and `save` answers false.
* `Facet::DB.readonly = true` (or `DATABASE_READONLY=1`) opens the
  database without write access and skips migrations and the job tables.
* `Facet::DB.execute(sql, binds)` answers rows as Hashes;
  `Facet::DB.query(sql, binds) { |st| ... }` yields the prepared statement
  (`st.step`, `st.int(i)`, `st.text(i)`, `st.value(i)`, ...); `DB.value`
  answers the first column of the first row.

Rows never become Hashes on their way into records: `Record.load_records`
reads each column off the statement into the record. A model `facet build`
compiled keeps its columns in generated instance variables (one per
column, in migration order, with a generated `read_slot`/`slot_set` and
row fill), so `post.title` is an ivar read; columns the database has beyond
the migrations, and the columns of framework models, live in a slot Array.
`record.attributes` builds a fresh Hash each time.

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

`preload` and `eager_load` are aliases. Each association costs one query
whatever the number of records (`belongs_to` loads by id, `has_many` by
foreign key, `through`/habtm with one JOIN that also returns the owner's
id; polymorphic `belongs_to` one query per type). Readers then return the
loaded records; `book.reviews.size` uses the loaded list.
`Facet::DB.query_count` counts statements, for tests that guard against N+1.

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
(Rails' scoping). A scope body that returns `nil` returns `nil` (Rails
would return `all`).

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

`to_json_with(only:, except:, include:)` is Rails' `to_json(options)` (the
options form has its own name because Spinel's json package routes every
`x.to_json(...)` call through its generator). It writes straight into one
String: keys rendered once per call, Strings, Integers, nil and booleans
appended in place (no Hash per record). `*_digest` columns are never
included; enums give their label; `include:` nests with its own options.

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

`before/after_validation`, `before/after_save`, `before/after_create`,
`before/after_update`, `before/after_destroy`, `after_touch`,
`after_commit`, `after_create_commit`, `after_update_commit`,
`after_destroy_commit`, `after_rollback`. `throw :abort` in a `before_*`
callback halts the save (returns false) or destroy.

## Transactions and locking

```ruby
Facet.transaction do                     # also Book.transaction
  order.save!
  Facet.transaction do                   # nested: a SAVEPOINT
    charge!                              # if this raises, only the inner block is undone
  end
  raise Facet::Rollback if suspicious?   # rolls back silently
end
```

An exception rolls the transaction back and propagates. Each `save`
and `destroy` is itself a transaction (a savepoint when nested), so an
exception in an `after_save` undoes the write, re-raises, and leaves the
record as it was (`new_record?` again for a create). Top-level
transactions are `BEGIN IMMEDIATE`, so concurrent writers in other worker
processes wait (busy timeout 5 s) instead of failing on lock upgrade.

Optimistic locking: a `lock_version` integer column (default 0) makes
every update and destroy check it; `Facet::StaleObjectError` if another
process changed the row first. Assigning `lock_version` from a form uses
the version the client saw:

```ruby
rescue_from Facet::StaleObjectError, with: :conflict   # render 409
```

## Pagination

```ruby
books = Book.order(:id).page(params[:page]).per(20)   # Kaminari style
books = Book.order(:id).paginate(page: params[:page], per_page: 20)   # Laravel style
books.current_page; books.total_pages; books.total_count; books.next_page; books.prev_page
books.first_page?; books.last_page?; books.out_of_range?; books.limit_value
render json: { data: books.as_json, meta: books.pagination }
# meta: {"current_page"=>2, "per_page"=>20, "total"=>95, "total_pages"=>5, "next_page"=>3, "prev_page"=>1}
```

A missing or junk page number means page 1; `paginates_per 10` in a model
sets its default (25 otherwise).

## Full-text search (SQLite FTS5)

```ruby
class Book < ApplicationRecord
  searchable :title, :summary              # tokenize: "porter unicode61" (default)
end

Book.search("coffee grinder")              # every word must match; best (bm25) first
Book.published.search("espr", prefix: true).limit(10)
```

At boot (after migrations) Facet creates `books_fts`, an external-content
FTS5 table, and triggers that keep it current on every insert, update
and delete, whoever writes (save, `update_all`, raw SQL, another
process). It rebuilds the index when the table is new or the column list
changed. User input is quoted word by word, so it cannot produce an FTS
syntax error. An explicit `order` replaces the ranking.

## Validating params (Laravel style)

```ruby
errors = Facet::Validator.check(params, title: "required|max:120",
                                        email: "required|email",
                                        age:   "nullable|integer|min:18",
                                        role:  "in:admin,editor",
                                        password: "required|min:8|confirmed")
if errors.any?
  render json: { errors: errors.to_h }, status: :unprocessable_entity
  # {"errors": {"email": ["must be a valid email address"], "age": ["must be at least 18"]}}
end
data = Facet::Validator.validated(params, title: "", email: "")   # only the named fields
Facet::Validator.validate!(params, ...)   # raises Facet::ValidationFailed (#errors)
```

Rules: `required nullable string integer numeric boolean accepted email
url uuid date alpha alpha_num alpha_dash min:N max:N between:A,B size:N
digits:N in:a,b not_in:a,b regex:PATTERN confirmed same:field
different:field starts_with:x ends_with:x`. `min`/`max`/`between`/`size`
compare numbers when the field is `integer` or `numeric`, else lengths. An
absent or blank field is checked only by `required`; a failed `integer`
stops that field's other rules. The result is the same `Facet::Errors` a
model has (`to_h`, `full_messages`, `[]`, `any?`, `as_json`).

## Migrations

```ruby
Facet.migration 20261222120000, "create books" do      # reversible: db:rollback undoes it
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

Facet.migration 20261222120100, "backfill" do          # explicit directions
  up   { execute "UPDATE books SET views = 0 WHERE views IS NULL" }
  down { execute "UPDATE books SET views = NULL WHERE views = 0" }
end

Facet.migration 20261222120200, "mixed" do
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
`Facet::IrreversibleMigration` when rolled back unless written in
`up`/`down`. Changes SQLite cannot make with `ALTER TABLE` (defaults, NULL,
type, foreign keys, dropping a referenced column) rebuild the table,
keeping its rows, indexes and triggers. Each migration runs in its own
transaction with foreign keys checked before the commit.

Commands of the app binary (and `Facet.rollback!(steps)`,
`Facet.migrate!`, `Facet.migration_status`, `Facet.schema_dump` from Ruby):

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
Facet.seed do
  ann = Author.find_or_create_by(name: "Ann Leckie")
  Book.find_or_create_by(title: "Ancillary Justice", author_id: ann.id) { |b| b.status = "published" }
end
```

`facet build` includes `db/seeds.rb`; `./bin/app db:seed` migrates, then
runs each `Facet.seed` block in a transaction. Write seeds with
`find_or_create_by` (and `exists?` before `<<`) and running them twice
changes nothing.

## Limitations

* SQLite only. One connection per process (WAL mode).
* `has_one :through`, `source_type:` on polymorphic through, and
  `default_scope` are not implemented; scopes declared in a parent class
  are not inherited by subclasses (declare them on the model).
* A scope whose body returns `nil` returns `nil` (not `all`).
* `joins` does not alias tables, so joining the same table twice (or a
  self-referential association) needs a string join.
* `includes` always preloads with separate queries (no single-query
  `eager_load` with conditions on the included table; use `joins` for
  conditions and `includes` for loading).
* Enum `changes` report the stored integers, not the labels.
* Records loaded with `select` simply lack the other attributes (no
  MissingAttributeError).
