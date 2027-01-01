# The scenarios test/database_adapters_test.rb runs against SQLite,
# PostgreSQL and MySQL: plain model code, the same on every adapter.
module AdapterChecks
  def self.run(name, id, ms)
    case name
    when "info" then info
    when "crud" then crud
    when "assoc" then assoc
    when "validations" then validations
    when "transactions" then transactions
    when "upsert" then upsert
    when "types" then types
    when "errors" then errors
    when "locking" then locking
    when "hold_lock" then hold_lock(id.to_i, ms.to_i)
    when "bump_lock" then bump_lock(id.to_i)
    when "new_counter" then { "id" => Counter.create!(name: "c#{uid}").id }
    when "enqueue" then enqueue
    when "job_done" then { "done" => JobLog.where(message: id).exists? }
    when "columns" then columns
    when "injection" then injection
    when "search" then search
    when "slow" then slow(ms.to_i)
    when "ping" then { "pong" => true }
    when "big" then { "authors" => Author.count, "pad" => "x" * 20_000 } # (a query, then an answer of 20 KB)
    when "index_in_transaction" then index_in_transaction
    when "turn" then turn
    else { "error" => "unknown check #{name}" }
    end
  end

  # add_index ..., algorithm: :concurrently inside a transaction (PostgreSQL
  # refuses it): the migration's message.
  def self.index_in_transaction
    msg = "none"
    begin
      Rusp::DB.transaction { Rusp::Migration.new.add_index(:books, :pages, algorithm: :concurrently) }
    rescue StandardError => e
      msg = e.message.to_s
    end
    { "message" => msg }
  end

  # SQL injection defenses: order() takes column names only, and a query
  # string never runs a second statement (except raw connection.execute).
  def self.injection
    order_refused = begin
      Author.order("id; DROP TABLE authors").to_a
      "no"
    rescue Rusp::UnknownAttributeReference
      "yes"
    end
    pluck_refused = begin
      Author.pluck("id FROM authors; DROP TABLE authors --")
      "no"
    rescue Rusp::UnknownAttributeReference
      "yes"
    end
    stacked = begin
      Rusp::DB.execute("SELECT 1 AS a; SELECT 2 AS a", [])
      "ran"
    rescue StandardError
      "refused"
    end
    raw = begin
      Author.connection.execute("SELECT 1 AS a; SELECT 2 AS a")
      "ran"
    rescue StandardError => e
      "refused: " + e.message
    end
    { "order_refused" => order_refused, "pluck_refused" => pluck_refused, "stacked" => stacked, "raw" => raw,
      "safe_order" => Author.order("name DESC, id").limit(1).to_a.size, "arel" => Author.order(Rusp.sql("LOWER(name)")).limit(1).to_a.size }
  end

  # A server database on this machine: model loads outside a transaction
  # take the worker's connections in turn while queries block (counts and
  # raw SQL stay on the first). (Each read with its own bind: the
  # request's query cache would answer a repeated one.) A row written on
  # the first (a model's transaction, then a raw autocommitted INSERT) is
  # read on every one; an advisory lock is taken and released on the same
  # one; and once raw SQL leaves state in the session (PostgreSQL: a
  # search_path whose first schema has an empty authors; MySQL:
  # sql_select_limit 1), every read after it sees that state.
  def self.turn
    pg = Rusp::DB.adapter_name == "PostgreSQL"
    raw = ActiveRecord::Base.connection
    size = Rusp::DB.turn_size
    u = uid
    Author.create!(name: "Turn #{u}", email: "t#{u}@mail.test")
    model = (1..6).map { |k| Author.where(name: "Turn #{u}").where("id > ?", -k).to_a.size }
    raw.execute("INSERT INTO authors (name, email, created_at, updated_at) VALUES ('Raw #{u}', 'r#{u}@mail.test', " \
                "'2026-01-01 00:00:00', '2026-01-01 00:00:00')")
    autocommit = (1..6).map { |k| Author.where(name: "Raw #{u}").where("id > ?", -k).to_a.size }
    lock = pg ? [raw.select_value("SELECT pg_try_advisory_lock(4242)::text"), raw.select_value("SELECT pg_advisory_unlock(4242)::text")] :
                [raw.select_value("SELECT GET_LOCK('rusp_turn', 5)").to_s, raw.select_value("SELECT RELEASE_LOCK('rusp_turn')").to_s]
    before = Author.all.to_a.size
    if pg
      raw.execute("CREATE SCHEMA IF NOT EXISTS turn_s")
      raw.execute("CREATE TABLE IF NOT EXISTS turn_s.authors (LIKE public.authors INCLUDING ALL)")
      raw.execute("SET search_path TO turn_s, public")
    else
      raw.execute("SET SESSION sql_select_limit = 1")
    end
    hidden = (1..6).map { |k| Author.where("id > ?", -k).to_a.size }
    raw.execute(pg ? "SET search_path TO public" : "SET SESSION sql_select_limit = DEFAULT")
    after = (1..6).map { |k| Author.where("id > ?", -k).to_a.size }
    { "size" => size, "model" => model, "autocommit" => autocommit, "lock" => lock, "before" => before, "hidden" => hidden,
      "after" => after, "size_after" => Rusp::DB.turn_size }
  end

  def self.uid
    (Time.now.to_f * 1_000_000).to_i.to_s(36) + rand(1_000_000).to_s(36)
  end

  def self.info
    { "adapter" => Rusp::DB.adapter_name, "connection_adapter" => ActiveRecord::Base.connection.adapter_name,
      "tables" => ActiveRecord::Base.connection.tables.include?("books") }
  end

  def self.crud
    u = uid
    a = Author.create!(name: "Crud #{u}", email: "c#{u}@mail.test")
    created = a.persisted? && a.id.to_i > 0
    a.update!(email: "new#{u}@mail.test")
    found = Author.find(a.id)
    by = Author.find_by(name: "Crud #{u}")
    n = Author.where("name LIKE ?", "Crud #{u}%").count
    a.destroy
    {
      "created" => created, "email" => found.email, "find_by" => !by.nil? && by.id == a.id, "count" => n,
      "gone" => !Author.exists?(a.id), "order" => Author.order(:id).limit(1).to_a.size <= 1
    }
  end

  def self.assoc
    u = uid
    a = Author.create!(name: "Assoc #{u}")
    b = Author.create!(name: "Assoc2 #{u}")
    3.times { |i| a.books.create!(title: "A#{i} #{u}", pages: 10 + i, in_print: i.odd?) }
    b.books.create!(title: "B #{u}", pages: 99)
    q0 = Rusp::DB.query_count
    authors = Author.includes(:books).where(id: [a.id, b.id]).order(:id).to_a
    sizes = authors.map { |x| x.books.size }
    queries = Rusp::DB.query_count - q0
    {
      "sizes" => sizes, "queries" => queries,
      "joined" => Author.joins(:books).where(books: { in_print: true }).where(id: [a.id, b.id]).distinct.count,
      "grouped" => Book.where(author_id: [a.id, b.id]).group(:author_id).count.values.sort,
      "sum" => a.books.sum(:pages), "avg" => a.books.average(:pages).to_f.round(2), "max" => Book.where(author_id: b.id).maximum(:pages),
      "pluck" => a.books.order(:pages).pluck(:pages), "scope" => a.books.in_print.count,
      "belongs_to" => Book.where(author_id: b.id).first.author.name == "Assoc2 #{u}",
      "offset" => a.books.order(:pages).offset(1).pluck(:pages)
    }
  end

  def self.validations
    u = uid
    Author.create!(name: "Val #{u}")
    dup = Author.new(name: "Val #{u}")
    ok = dup.save
    { "saved" => ok, "errors" => dup.errors.full_messages, "blank" => Author.new(name: "").valid? }
  end

  def self.transactions
    u = uid
    ActiveRecord::Base.transaction do
      Author.create!(name: "T1 #{u}")
      ActiveRecord::Base.transaction(requires_new: true) do
        Author.create!(name: "T2 #{u}")
        raise ActiveRecord::Rollback
      end
      Author.create!(name: "T3 #{u}")
    end
    failed = begin
      ActiveRecord::Base.transaction do
        Author.create!(name: "T4 #{u}")
        raise "boom"
      end
      "no error"
    rescue RuntimeError => e
      e.message
    end
    # a failed statement inside a savepoint does not poison the transaction
    inner = nil
    ActiveRecord::Base.transaction do
      Author.create!(name: "T5 #{u}")
      begin
        ActiveRecord::Base.transaction(requires_new: true) do
          Author.new(name: "T5 #{u}").save(validate: false)
        end
      rescue ActiveRecord::RecordNotUnique
        inner = "rolled back to the savepoint"
      end
      Author.create!(name: "T6 #{u}")
    end
    names = Author.where("name LIKE ?", "T_ #{u}").order(:name).pluck(:name).map { |n| n.split.first }
    { "names" => names, "failed" => failed, "inner" => inner, "open" => ActiveRecord::Base.connection.transaction_open? }
  end

  def self.upsert
    u = uid
    r1 = Item.upsert_all([{ sku: "a#{u}", qty: 1 }, { sku: "b#{u}", qty: 2 }], unique_by: :sku)
    Item.upsert_all([{ sku: "a#{u}", qty: 5 }], unique_by: :sku)
    Item.insert_all([{ sku: "a#{u}", qty: 9 }, { sku: "c#{u}", qty: 3 }])
    one = Item.upsert({ sku: "d#{u}", qty: 4 }, unique_by: :sku)
    {
      "a" => Item.find_by(sku: "a#{u}").qty, "b" => Item.find_by(sku: "b#{u}").qty, "c" => Item.find_by(sku: "c#{u}").qty,
      "count" => Item.where("sku LIKE ?", "%#{u}").count, "first_rows" => r1.length, "upsert_one" => one.length,
      "stamped" => !Item.find_by(sku: "c#{u}").created_at.nil?
    }
  end

  NOTES = "line one\nline 'two' \"quoted\" \\ backslash, unicode: héllo ✓ 日本"

  def self.types
    u = uid
    a = Author.create!(name: "Types #{u}")
    cover = (0..255).map { |i| i.chr }.join.b
    b = a.books.create!(title: "Types #{u}", pages: 321, big: 9_007_199_254_740_993, rating: 4.25, price: 12.5, in_print: true,
                        notes: NOTES, published_on: "2024-02-29", released_at: "2024-02-29 13:14:15",
                        meta: "{\"tags\":[\"a\",\"b\"],\"n\":1}", cover: cover)
    r = Book.find(b.id)
    e = a.books.create!(title: "Nil #{u}")
    n = Book.find(e.id)
    {
      "pages" => [r.pages, r.pages.class.name], "big" => [r.big, r.big.class.name], "rating" => [r.rating, r.rating.class.name],
      "price" => [r.price, r.price.class.name], "in_print" => [r.in_print, r.in_print?], "notes" => r.notes == NOTES,
      "published_on" => r.published_on.to_s, "released_at" => r.released_at.to_s,
      "meta" => JSON.parse(r.meta.to_s), "cover" => r.cover.to_s.b == cover, "cover_size" => r.cover.to_s.bytesize,
      "nils" => [n.pages, n.big, n.rating, n.price, n.notes, n.published_on, n.released_at, n.meta, n.cover],
      "default_false" => n.in_print, "where_bool" => Book.where(id: [b.id, e.id], in_print: true).count,
      "where_date" => Book.where(id: b.id).where("published_on >= ?", "2024-01-01").count,
      "where_float" => Book.where(id: b.id, rating: 4.25).count,
      "id_class" => r.id.class.name, "fk" => r.author_id == a.id
    }
  end

  def self.errors
    u = uid
    a = Author.create!(name: "Err #{u}")
    unique = begin
      Author.new(name: "Err #{u}").save(validate: false)
      "saved"
    rescue ActiveRecord::RecordNotUnique => e
      e.class.name
    end
    notnull = begin
      Book.new(author_id: a.id, title: nil).save(validate: false)
      "saved"
    rescue ActiveRecord::NotNullViolation => e
      e.class.name
    end
    fk = begin
      Book.new(author_id: 987_654_321, title: "orphan").save(validate: false)
      "saved"
    rescue ActiveRecord::InvalidForeignKey => e
      e.class.name
    end
    invalid = begin
      Author.connection.execute("SELECT nope FROM authors")
      "ran"
    rescue ActiveRecord::StatementInvalid => e
      e.class.name
    end
    bulk = begin
      Item.insert_all!([{ sku: "dup#{u}" }, { sku: "dup#{u}" }])
      "inserted"
    rescue ActiveRecord::RecordNotUnique => e
      e.class.name
    end
    { "unique" => unique, "not_null" => notnull, "foreign_key" => fk, "statement_invalid" => invalid, "insert_all!" => bulk,
      "still_works" => Author.exists?(a.id) }
  end

  def self.locking
    c = Counter.create!(name: "L #{uid}")
    other = Counter.find(c.id)
    c.update!(value: 1)
    stale = begin
      other.update!(value: 2)
      "updated"
    rescue ActiveRecord::StaleObjectError => e
      e.class.name
    end
    c.with_lock { c.update!(value: c.value + 10) }
    locked = Counter.lock.where(id: c.id).to_a.size
    c.lock!
    { "stale" => stale, "value" => Counter.find(c.id).value, "lock_version" => Counter.find(c.id).lock_version, "locked" => locked,
      "lock_sql" => Counter.lock.where(id: c.id).to_sql }
  end

  # Holds the row lock for ms milliseconds (another request's bump_lock
  # waits for it on PostgreSQL and MySQL).
  def self.hold_lock(id, ms)
    t0 = Time.now.to_f
    c = Counter.find(id)
    c.with_lock do
      sleep(ms / 1000.0)
      c.update!(value: c.value + 1)
    end
    { "held_ms" => ((Time.now.to_f - t0) * 1000).to_i }
  end

  # A query that takes ms milliseconds on the server, outside any
  # transaction: with one worker, other requests are answered meanwhile
  # (the request waits parked, lib/rusp/server/park.rb).
  def self.slow(ms)
    t0 = Time.now.to_f
    sql = Rusp::DB.kind == 1 ? "SELECT pg_sleep(?) AS s" : "SELECT SLEEP(?) AS s"
    Rusp::DB.execute(sql, [ms / 1000.0])
    { "slept_ms" => ((Time.now.to_f - t0) * 1000).to_i, "authors" => Author.count }
  end

  def self.bump_lock(id)
    t0 = Time.now.to_f
    c = Counter.find(id)
    c.with_lock { c.update!(value: c.value + 100) }
    { "waited_ms" => ((Time.now.to_f - t0) * 1000).to_i, "value" => Counter.find(id).value }
  end

  def self.enqueue
    u = uid
    LogJob.perform_later("message" => u)
    { "message" => u }
  end

  def self.columns
    h = Book.columns_hash
    { "names" => Book.column_names, "types" => h.keys.sort.map { |k| k + ":" + h[k].type.to_s }, "isbn" => Book.column_names.include?("isbn") }
  end

  # Full-text search: FTS5, PostgreSQL text search or MySQL FULLTEXT.
  def self.search
    u = uid
    a = Author.create!(name: "Search #{u}")
    k = "zq#{u}" # a word only these books have
    Book.create!(author: a, title: "Espresso grinder #{k}", notes: "burr mills for coffee", in_print: true)
    Book.create!(author: a, title: "Roasting coffee #{k}", notes: "beans and heat", in_print: false)
    Book.create!(author: a, title: "Ceremonial teapots #{k}", notes: "leaves and water", in_print: true)
    { "coffee" => first_words(Book.search("coffee #{k}")),
      "both" => first_words(Book.search("grinder coffee #{k}")),
      "prefix" => first_words(Book.search("espr #{k}", prefix: true)),
      "no_prefix" => first_words(Book.search("espr #{k}")),
      "scoped" => first_words(Book.in_print.search("coffee #{k}")),
      "hostile" => first_words(Book.search("(coffee)':*&| #{k}\"*!")),
      "empty" => Book.search("  ").count,
      "first" => Book.search("grinder #{k}").limit(1).pluck(:title).first.to_s.split(" ").first.to_s }
  end

  def self.first_words(rel)
    out = [""]
    out.clear
    rel.pluck(:title).each { |t| out << t.to_s.split(" ").first.to_s }
    out.sort
  end
end
