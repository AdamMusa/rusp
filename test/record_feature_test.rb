# Black-box test of the data layer through examples/library, compiled by
# Spinel: associations (through, polymorphic, habtm, dependent), eager
# loading without N+1, scopes, enums, dirty tracking, conveniences and
# calculations, batches, pagination, transactions and savepoints,
# optimistic locking, counter caches and touch, FTS5 search, soft deletes, the param
# Validator, reversible migrations with db:rollback, and idempotent seeds.
#
#   ruby test/record_feature_test.rb [examples/library/bin/library]
#
# Builds the app first when the binary is missing or older than its
# sources (RUSP_SKIP_BUILD=1 to never build).
require "minitest/autorun"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "open3"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "examples/library")
BIN = File.expand_path(ARGV.shift || File.join(APP, "bin/library"))

def stale_binary?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  sources = Dir.glob(File.join(APP, "{app,config,db}/**/*.rb")) + Dir.glob(File.join(APP, "app/views/**/*.erb")) +
            Dir.glob(File.join(ROOT, "lib/**/*.rb")) + [File.join(ROOT, "cli/rusp.rb")]
  sources.any? { |f| File.mtime(f) > built }
end

if ENV["RUSP_SKIP_BUILD"] != "1" && stale_binary?
  rusp = File.join(ROOT, "bin/rusp")
  ok = system(rusp, "build", chdir: APP, out: File::NULL)
  abort "rusp build failed for examples/library" unless ok
end

PORT = (ENV["RUSP_TEST_PORT"] || (7900 + rand(90))).to_i
DIR = Dir.mktmpdir("rusp-library")
DB_PATH = File.join(DIR, "test.sqlite3")
LOG = File.join(DIR, "server.log")
ENV_VARS = { "DATABASE_PATH" => DB_PATH, "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "x" * 64 }

# Runs a db:* command of the app binary in its own directory; returns stdout+stderr.
def app_command(*args, db: DB_PATH, dir: DIR)
  out, status = Open3.capture2e(ENV_VARS.merge("DATABASE_PATH" => db), BIN, *args, chdir: dir)
  raise "#{args.join(" ")} failed: #{out}" unless status.success?
  out
end

SEED_OUTPUT = [app_command("db:seed"), app_command("db:seed")]

MASTER = Process.spawn(ENV_VARS.merge("PORT" => PORT.to_s, "RUSP_WORKERS" => "2"), [BIN, BIN], out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(15) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
end

class RecordFeatureTest < Minitest::Test
  def get_json(path)
    r = Net::HTTP.get_response("127.0.0.1", path, PORT)
    assert_equal "200", r.code, "GET #{path}: #{r.body}"
    JSON.parse(r.body)
  end

  def check(name)
    res = get_json("/checks/#{name}")
    refute res.key?("error"), res.inspect
    res
  end

  def send_json(verb, path, body)
    req = (verb == :post ? Net::HTTP::Post : Net::HTTP::Patch).new(path)
    req["Content-Type"] = "application/json"
    req.body = JSON.generate(body)
    Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(req) }
  end

  # ---- associations ------------------------------------------------------------

  def test_associations
    r = check("associations")
    assert_equal 2, r["author_books"].size
    assert r["author_book_ids"], "book_ids"
    assert_match(/\AUrsula /, r["book_author"])
    assert_equal 2, r["book_tags"].size, "has_many :through"
    assert r["book_tags"][0].start_with?("classic-")
    assert_equal 2, r["tag_books"], "inverse has_many :through"
    assert_equal 2, r["author_tags"], "nested has_many :through (author -> books -> taggings -> tags)"
    assert_equal [4, 5], r["author_reviews"], "has_many :through a has_many"
    assert_equal 1, r["book_categories"].size, "habtm"
    assert_equal 2, r["category_books"], "habtm, other side"
    assert_equal "Book", r["commentable_type"]
    assert_match(/\ALeft Hand /, r["commentable_title"], "polymorphic belongs_to")
    assert_equal ["on an author"], r["author_comments"], "has_many as:"
    assert_equal 1, r["book_comments"]
    assert_equal 1, r["publisher_books"].size, "belongs_to writer (book.publisher = pub)"
    assert_match(/\AAce /, r["book_publisher"])
    assert r["build_sets_fk"]
    assert_equal 1, r["untag"], "collection.delete removes the join row"
  end

  def test_dependent_options
    r = check("dependents")
    assert r["book_gone"]
    assert r["reviews_destroyed"], "dependent: :destroy"
    assert_equal 0, r["taggings_deleted"], "dependent: :delete_all"
    assert r["tag_kept"]
    assert_equal 0, r["join_rows"], "habtm join rows go with the record"
    assert r["category_kept"]
    assert r["comment_destroyed"], "polymorphic dependent: :destroy"
    assert r["nullified"], "dependent: :nullify"
    assert r["author_books_destroyed"]
    assert r["author_comments_deleted"]
  end

  # ---- the query cache, inverse_of ------------------------------------------------

  def test_query_cache_within_an_action
    r = check("query_cache")
    assert_equal 1, r["repeat_queries"], "repeated identical reads come from the cache (one where query, then hits)"
    refute r["same_object"], "each find gets its own record"
    assert r["copy_isolated"], "changing one record does not change what the cache gives next"
    assert r["after_write_name"], "a write empties the cache"
    assert_operator r["after_write_queries"], :>=, 2
  end

  def test_query_cache_does_not_cross_requests
    check("qc_leak_read")
    w = check("qc_leak_write")
    assert_equal w["biography"], check("qc_leak_read")["biography"]
    w2 = check("qc_leak_write")
    assert_equal w2["biography"], check("qc_leak_read")["biography"]
  end

  def test_inverse_of_inferred_and_targets_kept
    r = check("inverse")
    assert r["created_back"], "a.books.create! knows its author"
    assert_equal 0, r["created_queries"]
    assert_equal [true], r["loaded_back"], "a.books' records know their author"
    assert_equal 0, r["loaded_queries"]
    assert r["kept"], "a belongs_to target assigned before save stays loaded"
    assert_equal 0, r["kept_queries"]
    assert_equal 0, r["new_size"]
    assert_equal 0, r["new_queries"], "a new record's has_many reads nothing"
  end

  # ---- eager loading -------------------------------------------------------------

  def test_includes_avoids_n_plus_one
    r = check("eager_loading")
    assert_equal 6, r["records"]
    assert_equal 2, r["authors"]
    assert_equal [1], r["tags_each"]
    assert_equal [1], r["reviews_each"]
    assert_equal [1], r["commentables"]
    # books + author + tags + reviews + comments + comments.commentable
    assert_equal 6, r["queries_with_includes"]
    assert_operator r["queries_without"], :>, 12
    assert_equal [3, 3], r["nested"]
    assert_equal 3, r["nested_queries"], "authors + books + books.tags"
  end

  def test_includes_joins_belongs_to
    r = check("joined_includes")
    u = r["uid"]
    assert_equal 1, r["joined_queries"], "books with authors and publishers in one query"
    assert_equal 0, r["reads_after"]
    assert_equal ["Joined A #{u}", "Joined A #{u}", "Joined B #{u}"], r["authors"]
    assert_equal ["Pub #{u}", "", "Pub #{u}"], r["publishers"], "a NULL publisher_id caches nil"
    assert r["shared"], "one object per id, as preload"
    assert r["clean"], "joined records are persisted and unchanged"
    assert_equal ["J2:Joined A", "J1:Joined A"], r["paged"]
    assert_equal 1, r["paged_queries"]
    assert_equal ["Joined A #{u}", "Joined A #{u}", "Joined B #{u}"], r["fallback_names"]
    assert_equal 2, r["fallback_queries"], "a string condition keeps the separate preload query"
    assert_equal [2, 2, 1], r["nested"]
    assert_equal 2, r["nested_queries"], "books joined with authors, then the authors' books"
  end

  def test_api_query_count_does_not_grow_with_page_size
    small = get_json("/api/books?per=2")
    large = get_json("/api/books?per=20")
    assert_equal small["queries"], large["queries"]
    assert_equal 3, large["queries"], "count + books joined with their authors + tags"
    assert large["books"].all? { |b| b["author"].is_a?(String) && b["tags"].is_a?(Array) }
  end

  # ---- scopes and enums -------------------------------------------------------------

  def test_scopes_chain
    r = check("scopes")
    assert_equal 2, r["published"], "enum scope on a relation"
    assert_equal 2, r["class_level"]
    assert_equal 1, r["chained"].size, "scope with an argument after a scope"
    assert_equal 2, r["class_method"].size, "class method as a scope on a relation"
    assert_equal 3, r["class_method_arg"]
    assert_equal 1, r["scope_then_class_method"].size
    assert_match(/\AS3 /, r["recent"][0])
    assert_equal 3, r["multiline"], "lambda { } and -> do ... end bodies"
    assert_equal 1, r["prolific"]
    assert_equal 1, r["named"], "scope with an argument, then a class-method scope"
    assert_equal 1, r["not_published"].size
  end

  def test_enums
    r = check("enums")
    assert_equal "draft", r["default"]
    assert r["draft?"]
    assert_equal({ "draft" => 0, "published" => 1, "archived" => 2 }, r["statuses"])
    assert_equal "published", r["after_bang"]
    assert r["published?"]
    assert_equal "published", r["stored"], "pluck returns labels"
    assert_equal 1, r["raw"], "stored as an integer"
    assert_equal 1, r["where_symbol"]
    assert_equal 0, r["where_string"]
    assert_equal 1, r["scope"]
    assert_equal "published", r["json"]
    assert_equal "archived", r["assigned"]
    assert_equal [1, 2], r["changes"]
    assert_equal({ "archived" => 1 }, r["group"], "group(:status).count keyed by label")
    assert_equal "'bogus' is not a valid status", r["invalid"]
  end

  # ---- dirty tracking and conveniences --------------------------------------------------

  def test_dirty_tracking
    r = check("dirty")
    refute r["fresh_changed"]
    assert r["previous_on_create"]
    refute r["same_value"], "assigning the same value is not a change"
    assert_equal %w[pages title], r["changed"]
    assert_equal [10, 20], r["changes"]["pages"], "form strings are cast to the column type"
    assert_equal "Renamed", r["changes"]["title"][1]
    assert_match(/\ADirty /, r["title_was"])
    assert r["title_changed?"]
    assert_equal 10, r["attribute_was"]
    assert_equal 20, r["cast"]
    refute r["after_save_changed"]
    assert r["saved_change_to_title?"]
    assert r["saved_change_to_attribute?"]
    assert_equal "Renamed", r["previous_changes"][1]
    refute r["reverted"], "changing back to the original value is not a change"
    assert_equal "Renamed", r["restored"]
  end

  def test_conveniences
    r = check("conveniences")
    assert r["find_or_create_same"]
    assert_equal 1, r["find_or_create_count"]
    assert r["find_or_initialize_new"]
    assert r["find_or_initialize_name"].start_with?("foi-")
    assert r["first_or_create"]
    assert_equal 16, r["views"], "increment! twice"
    assert r["featured"], "toggle!"
    assert r["touched"]
    assert_equal "  spaced  ", r["update_column_skips_callbacks"]
    assert r["exists_id"]
    refute r["exists_missing"]
    assert r["exists_kw"]
  end

  def test_queries_and_calculations
    r = check("queries")
    assert_equal 600, r["sum"]
    assert_in_delta 20.0, r["average"]
    assert_equal 100, r["minimum"]
    assert_equal 300, r["maximum"]
    assert_equal 3, r["count_col"]
    assert_equal({ "draft" => 200, "published" => 400 }, r["group_sum"])
    assert_equal 1, r["distinct_authors"].size
    assert_equal %w[id title], r["select"]
    assert_equal 100, r["pluck_multi"][1]
    assert_equal 3, r["joins"], "joins(:author).where(authors: {...})"
    assert_equal 3, r["joins_string_cond"]
    assert_equal 1, r["left_joins"].size, "left_joins finds authors without books"
    assert r["left_joins"][0].start_with?("Other ")
    assert_equal 1, r["joins_through"]
    assert_equal 2, r["or"]
    assert_equal 2, r["where_not"]
    assert_equal [300], r["not_in"]
    assert_equal 2, r["range"]
    assert_equal 2, r["exclusive_range"]
    assert_equal 2, r["endless_range"]
    assert_equal 3, r["subquery"]
    assert_equal 1, r["having"]
    assert_equal [200], r["limit_offset"]
    assert_equal 300, r["last"]
    assert_equal 0, r["none"]
    assert_equal 1, r["rewhere"]
  end

  def test_batches
    r = check("batches")
    assert_equal 7, r["find_each"]
    assert_equal 7, r["unique"]
    assert_equal [3, 3, 1], r["batch_sizes"]
    assert_equal 4, r["in_batches"]
    assert_equal 7, r["updated"]
  end

  # ---- pagination ------------------------------------------------------------------------

  def test_pagination
    all = get_json("/api/books?per=100")["meta"]["total"]
    per = 2
    pages = (all + per - 1) / per
    first = get_json("/api/books?page=1&per=#{per}")
    assert_equal({ "current_page" => 1, "per_page" => 2, "total" => all, "total_pages" => pages,
                   "next_page" => 2, "prev_page" => nil }, first["meta"])
    assert_equal 2, first["books"].size
    second = get_json("/api/books?page=2&per=#{per}")
    assert_equal 1, second["meta"]["prev_page"]
    refute_equal first["books"].map { |b| b["id"] }, second["books"].map { |b| b["id"] }
    last = get_json("/api/books?page=#{pages}&per=#{per}")
    assert_nil last["meta"]["next_page"]
    default = get_json("/api/books")
    assert_equal 10, default["meta"]["per_page"], "paginates_per 10"
    junk = get_json("/api/books?page=abc")
    assert_equal 1, junk["meta"]["current_page"]
  end

  # ---- transactions and locking ----------------------------------------------------------

  def test_lone_writes_with_saved_parents
    r = check("lone_writes")
    assert_equal 0, r["with_saved_parents"], "a save holding its persisted parents is its INSERT's/UPDATE's own transaction"
    assert_equal 1, r["with_a_new_parent"], "a new parent is saved with it, in one transaction"
    assert r["new_parent_saved"]
    assert_equal 2, r["rows"]
  end

  def test_transactions
    r = check("transactions")
    assert_equal 0, r["after_raise"], "exception rolls back"
    assert_equal 1, r["nested"].size, "inner savepoint rolled back, outer committed"
    assert r["nested"][0].start_with?("outer ")
    assert_equal 0, r["silent_rollback"], "Rusp::Rollback"
    assert_equal "boom from after_save", r["after_save_raised"]
    assert_equal 0, r["after_save_rolled_back"], "save undone when after_save raises"
    assert r["rolled_back_record_new"]
    assert r["rolled_back_id"]
    assert_equal 0, r["after_commit_waits"], "after_commit waits for the outer transaction"
    assert_equal 1, r["after_commit_ran"]
    assert_equal 0, r["depth"]
  end

  def test_optimistic_locking
    r = check("locking")
    assert_equal 1, r["lock_version"]
    assert_equal "Rusp::StaleObjectError", r["stale"]
    assert_equal "first wins", r["title"]
    assert_equal "stale", r["stale_destroy"]
  end

  def test_stale_update_over_http_is_409
    created = send_json(:post, "/api/books", "title" => "Locked", "author_id" => 1)
    assert_equal "201", created.code, created.body
    id = JSON.parse(created.body)["id"]
    assert_equal "200", send_json(:patch, "/api/books/#{id}", "title" => "v1", "lock_version" => 0).code
    stale = send_json(:patch, "/api/books/#{id}", "title" => "v2", "lock_version" => 0)
    assert_equal "409", stale.code
    assert_equal "v1", get_json("/api/books/#{id}")["title"]
  end

  # ---- counter caches, search ---------------------------------------------------------------

  def test_counter_caches_and_touch
    r = check("counters")
    assert_equal 2, r["after_create"]
    assert r["touched_parent"], "belongs_to touch: true"
    assert_equal 2, r["after_destroy"]
    assert_equal [1, 1], r["moved"], "changing the foreign key moves the count"
    assert_equal 2, r["reviews_count"]
    assert_equal 1, r["book_comments_count"], "polymorphic counter cache"
    assert_equal 1, r["author_comments_count"]
    assert_equal 1, r["reset"], "reset_counters"
  end

  def test_full_text_search
    r = check("search")
    assert_equal %w[Coffee A], r["ranked"], "bm25 ranking: more mentions first"
    assert_equal 1, r["stemmed"], "porter stemming: roasted ~ roasting"
    assert_equal 1, r["prefix"]
    assert_equal 1, r["updated"], "the index follows updates"
    assert_equal 1, r["chained"]
    assert_equal 0, r["with_scope"]
    assert_equal 0, r["safe"], "user input cannot break the FTS query"
    assert_equal 0, r["empty"]
    hits = get_json("/api/books?q=dune")["books"].map { |b| b["title"] }
    assert_equal ["Dune"], hits
  end

  # ---- validator ---------------------------------------------------------------------------

  # Strong parameters were not enforced: Model.new(params.require(:x))
  # assigned every field the client sent (id, admin, type...).
  def test_unpermitted_params_cannot_be_mass_assigned
    c = check("mass_assignment")
    assert_equal "yes", c["unpermitted_raises"]
    assert_equal "Mass", c["permitted_name"]
    assert_equal false, c["id_assigned"]
    assert_equal false, c["permitted?"]
    assert_equal true, c["permit_bang"]
    # a NUL inside a value survives the round trip (TEXT stopped at it)
    assert_equal true, c["nul_kept"]
    # login timing: an unknown account still costs a bcrypt (dummy_verify)
    assert_equal false, c["dummy_verify"]
    assert_operator c["dummy_cost"], :>=, 4
  end

  def test_soft_deletes
    r = check("soft_deletes")
    assert_equal true, r["deleted?"]
    assert_equal true, r["trashed?"]
    assert_equal 1, r["callbacks"], "destroy callbacks run"
    assert_equal 1, r["visible"].size, "the default scope hides deleted rows"
    assert_match(/\AKept /, r["visible"][0])
    assert_equal false, r["find"], "find raises RecordNotFound for a deleted row"
    assert_equal 2, r["with_deleted"]
    assert_equal 1, r["only_deleted"].size
    assert_equal 1, r["row_kept"], "the row is still there"
    assert_equal 1, r["second_destroy_callbacks"], "destroying a deleted record does nothing"
    assert_equal 1, r["restored_visible"]
    assert_equal false, r["restored_deleted?"]
    assert_equal 0, r["really_gone"], "really_destroy! deletes the row"
    assert_equal 1, r["restore_all"]
  end

  def test_validator
    req = Net::HTTP::Post.new("/validate")
    req.set_form_data("title" => "", "email" => "nope", "age" => "12", "role" => "boss",
                      "password" => "short", "password_confirmation" => "other")
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(req) }
    assert_equal "422", res.code
    body = JSON.parse(res.body)
    assert_equal ["is required"], body["errors"]["title"]
    assert_equal ["must be a valid email address"], body["errors"]["email"]
    assert_equal ["must be at least 18"], body["errors"]["age"]
    assert_equal ["must be one of: admin, editor"], body["errors"]["role"]
    assert_equal ["must be at least 8 characters", "confirmation does not match"], body["errors"]["password"]
    assert_includes body["messages"], "Title is required"
    ok = Net::HTTP::Post.new("/validate")
    ok.set_form_data("title" => "Hi", "email" => "a@b.co", "age" => "30", "extra" => "dropped")
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(ok) }
    assert_equal "200", res.code
    assert_equal({ "title" => "Hi", "email" => "a@b.co", "age" => "30" }, JSON.parse(res.body)["data"])
    bad = send_json(:post, "/api/books", "title" => "x" * 121, "author_id" => "abc")
    assert_equal "422", bad.code
    errs = JSON.parse(bad.body)["errors"]
    assert_equal ["must not be greater than 120 characters"], errs["title"]
    assert_equal ["must be an integer"], errs["author_id"]
  end

  def test_validator_rules
    r = check("validator")
    assert_equal({}, r["good"])
    assert r["valid?"]
    bad = r["bad"]
    assert_equal 13, r["bad_count"]
    assert_equal ["may only contain letters, numbers, dashes and underscores", "is invalid"], bad["code"]
    assert_equal ["must be between 1 and 10"], bad["n"]
    assert_equal ["must be a valid URL"], bad["site"]
    assert_equal ["must be a valid UUID"], bad["id"]
    assert_equal ["must be a valid date"], bad["day"]
    assert_equal ["must be 4 digits"], bad["pin"]
    assert_equal ["must be accepted"], bad["terms"]
    assert_equal ["must match b"], bad["a"]
    assert_equal ["must start with one of: SKU-"], bad["sku"]
    assert_equal ["is invalid"], bad["kind"]
    assert_equal ["must be a number"], bad["score"], "a failed numeric skips max"
    assert_equal ["must be true or false"], bad["flag"]
    assert_equal ["must be 3 characters"], bad["word"]
    assert_equal({ "title" => ["is required"] }, r["symbol_keys"])
    assert_equal 14, r["raises"], "validate! raises ValidationFailed with the errors"
  end

  # ---- seeds and migrations -------------------------------------------------------------------

  def test_seeds_are_idempotent
    assert_match "1 seed block(s) run", SEED_OUTPUT[0]
    assert_match "1 seed block(s) run", SEED_OUTPUT[1]
    s = get_json("/stats")
    assert_equal 2, s["seed_authors"]
    assert_equal 3, s["seed_books"]
    assert_equal 6, s["seed_taggings"], "<< guarded by exists?"
    assert_equal 3, s["seed_categorized"]
    assert_equal 412, s["dune_pages"], "find_or_create_by block"
  end

  def test_html_scaffold_still_works
    r = Net::HTTP.get_response("127.0.0.1", "/authors", PORT)
    assert_equal "200", r.code
    assert_match "Ursula K. Le Guin", r.body
  end

  def test_migrations_roll_back_and_forward
    dir = Dir.mktmpdir("rusp-migrate")
    db = File.join(dir, "m.sqlite3")
    app_command("db:migrate", db: db, dir: dir)
    app_command("db:schema:dump", db: db, dir: dir)
    full = File.read(File.join(dir, "db/schema.sql"))
    assert_match(/"biography" TEXT/, full)
    assert_match(/"isbn" varchar/, full)
    assert_match(/"pages" INTEGER DEFAULT 100/, full)
    assert_match(/CREATE TABLE "audit_notes"/, full)
    assert_match(/CREATE TABLE "books_categories"/, full)
    assert_match(/"commentable_type" varchar/, full)
    assert_match(/"editor_id" INTEGER REFERENCES "authors"\("id"\) ON DELETE SET NULL/, full, "add_foreign_key")
    out = app_command("db:rollback", "2", db: db, dir: dir)
    assert_equal 2, out.scan(/^== \d+ \w+: reverted \(\d+\.\d{4}s\) =+$/).size, out
    app_command("db:schema:dump", db: db, dir: dir)
    back = File.read(File.join(dir, "db/schema.sql"))
    assert_match(/"bio" TEXT/, back, "rename_column reversed")
    refute_match(/"biography"/, back)
    refute_match(/isbn/, back, "add_column and add_index reversed")
    refute_match(/editor_id/, back, "add_foreign_key reversed")
    assert_match(/"pages" INTEGER[,)]/, back, "change_column_default reversed")
    refute_match(/audit_notes/, back, "explicit down block ran")
    assert_match(/"publisher_id" INTEGER REFERENCES "publishers"/, back, "foreign keys survive the table rebuild")
    assert_match(/books_fts_ai/, back, "triggers survive the table rebuild")
    status = app_command("db:migrate:status", db: db, dir: dir)
    assert_match(/^down\s+20261222170000/, status)
    assert_match(/^up\s+20261222165959/, status)
    app_command("db:rollback", db: db, dir: dir)
    app_command("db:schema:dump", db: db, dir: dir)
    refute_match(/publisher/, File.read(File.join(dir, "db/schema.sql")), "add_reference and create_table reversed")
    app_command("db:migrate", db: db, dir: dir)
    app_command("db:schema:dump", db: db, dir: dir)
    again = File.read(File.join(dir, "db/schema.sql"))
    assert_match(/"biography" TEXT/, again)
    assert_match(/"isbn" varchar/, again)
    assert_match(/"publisher_id"/, again)
  end
end
