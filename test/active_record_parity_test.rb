# Data-layer parity: examples/parity is written as ordinary model code
# (ApplicationRecord < ActiveRecord::Base, migrations as
# ActiveRecord::Migration classes, callbacks with blocks and
# lambdas, scopes on associations, nested attributes, STI,
# delegated_type, has_secure_password, encrypts, ...), compiled by Spinel
# through `rusp build`. Each GET /checks/:name runs one scenario
# (examples/parity/app/helpers/parity_checks.rb); this file asserts the
# data layer's behavior. It also checks the schema tasks (db:schema:dump
# to db/schema.rb, db:schema:load, db:migrate:redo, VERSION=) and that
# `rusp build` refuses runtime metaprogramming with a file:line message.
#
#   ruby test/active_record_parity_test.rb [examples/parity/bin/parity]
#
# Builds the app first when the binary is missing or older than its
# sources (RUSP_SKIP_BUILD=1 to never build).
require "minitest/autorun"
require_relative "support/engine"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "open3"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "examples/parity")
BIN = File.expand_path(ARGV.first && !ARGV.first.start_with?("-") ? ARGV.shift : File.join(APP, "bin/parity"))
RUSP = File.join(ROOT, "bin/rusp")

def stale_binary?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  sources = Dir.glob(File.join(APP, "{app,config,db}/**/*.{rb,yml}")) + Dir.glob(File.join(ROOT, "lib/**/*.rb")) +
            [File.join(ROOT, "cli/rusp.rb")]
  sources.any? { |f| File.mtime(f) > built }
end

# RUSP_PARITY_DATABASE_URL=postgres://... (or mysql2://...) runs the same
# checks against PostgreSQL / MySQL: the app must be built with that
# adapter (test/database_adapters_test.rb does it, with RUSP_PARITY_BIN);
# the test drops and creates <database>, <database>_s and <database>_fresh.
REMOTE_URL = ENV["RUSP_PARITY_DATABASE_URL"].to_s

if RuspTestEngine.compile? && ENV["RUSP_SKIP_BUILD"] != "1" && REMOTE_URL.empty? && stale_binary?
  File.delete(BIN) if File.exist?(BIN)
  ok = system(RUSP, "build", chdir: APP, out: File::NULL)
  abort "rusp build failed for examples/parity" unless ok
end

PORT = (ENV["RUSP_TEST_PORT"] || (7900 + rand(90))).to_i
DIR = Dir.mktmpdir("rusp-parity")
DB_PATH = REMOTE_URL.empty? ? File.join(DIR, "test.sqlite3") : REMOTE_URL
LOG = File.join(DIR, "server.log")
ENV_VARS = { "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "p" * 64 }.merge(REMOTE_URL.empty? ? { "DATABASE_PATH" => DB_PATH } : { "DATABASE_URL" => DB_PATH })

def db_vars(db)
  REMOTE_URL.empty? ? { "DATABASE_PATH" => db } : { "DATABASE_URL" => db }
end

def app_command(*args, db: DB_PATH, dir: DIR, ok: true, bin: BIN)
  out, status = Open3.capture2e(ENV_VARS.merge(db_vars(db)), *(bin == BIN ? RuspTestEngine.argv(APP, BIN) : [bin]), *args, chdir: dir)
  raise "#{args.join(" ")} failed: #{out}" if ok && !status.success?
  out
end

# A database for one test: a file in dir, or a fresh remote database.
def scratch_db(dir, name)
  return File.join(dir, name + ".sqlite3") if REMOTE_URL.empty?
  url = REMOTE_URL + "_" + name
  app_command("db:drop", db: url, dir: dir)
  app_command("db:create", db: url, dir: dir)
  url
end

unless REMOTE_URL.empty?
  app_command("db:drop")
  app_command("db:create")
end
app_command("db:migrate:status")
MASTER = Process.spawn(ENV_VARS.merge("PORT" => PORT.to_s, "RUSP_WORKERS" => "1"), *RuspTestEngine.command(APP, BIN), out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(RuspTestEngine.boot_timeout(20)) do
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

class ActiveRecordParityTest < Minitest::Test
  def check(name)
    r = Net::HTTP.get_response("127.0.0.1", "/checks/#{name}", PORT)
    assert_equal "200", r.code, "GET /checks/#{name}: #{r.body}"
    res = JSON.parse(r.body)
    refute res.key?("error"), "#{name}: #{res["error"]}\n#{res["backtrace"]}"
    res
  end

  def test_relation_sites
    r = check("sites")
    %w[t1 t2 t1_again n3].each { |k| assert_equal r[k][1], r[k][0], "site #{k}" }
    assert_equal 2, r["t1"][0].size
    assert_equal 1, r["t2"][0].size
    assert_equal 3, r["n3"][0].size
    assert_equal JSON.parse(r["json"][1]), JSON.parse(r["json"][0])
    assert_equal JSON.parse(r["json_t1"][1]), JSON.parse(r["json_t1"][0])
    assert_equal 0, r["new_owner"]
    assert_equal true, r["build"]
    assert_equal r["unscoped"][1], r["unscoped"][0]
    [0, 1, 2, 0].each do |o|
      res = Net::HTTP.get_response("127.0.0.1", "/checks/class_site?o=#{o}", PORT)
      assert_equal "200", res.code, res.body
      c = JSON.parse(res.body)
      assert_equal JSON.parse(c["plain"]), JSON.parse(c["site"]), "class site, offset #{o}"
    end
  end

  def test_querying
    r = check("querying")
    assert_equal %w[two three], r["range"], "where(col: a..b)"
    assert_equal 1, r["endless"], "endless range"
    assert_equal 2, r["array"]
    assert_equal 3, r["nil"]
    assert_equal 2, r["assoc"], "where(author: record)"
    assert_equal 1, r["assoc_id"]
    assert_equal 2, r["joined_hash"], "joins(:posts).where(posts: {published: true})"
    assert_equal 2, r["not_nand"], "where.not(a: 1, b: 2) is NOT (a AND b)"
    assert_equal 0, r["not_nil"]
    assert_equal 2, r["missing"], "where.missing(:comments)"
    assert r["associated"], "where.associated(:comments)"
    assert_equal 2, r["or"]
    assert_equal 1, r["and"]
    assert_equal 2, r["merge"]
    assert r["excluding"]
    assert_equal 2, r["without"]
    assert_equal 2, r["invert_where"]
    assert_equal 2, r["named_binds"], "named binds with an array"
    assert_equal 1, r["array_cond"]
    assert_equal 1, r["alias_where"], "alias_attribute in where"
    assert r["normalized"], "normalizes on assignment"
    assert r["normalized_find"], "normalizes in find_by"
    assert_equal [25, 5, 15], r["in_order_of"]
    assert_equal 'SELECT "posts".* FROM "posts" WHERE "posts"."views" = 3 ORDER BY "posts"."id" ASC LIMIT 2', r["to_sql"]
    assert r["annotate"]
    assert_equal [[5, 15], [15, 25]], r["limit_string"], "limit/offset take a String as an Integer"
    # sanitize_sql_like: the escape character, % and _ escaped (a backslash unless given)
    assert_equal "100\\%\\_off\\\\", r["sanitize_like"]
    assert_equal "a!!b!%c", r["sanitize_like_escape"]
    assert_equal 1, r["sanitize_like_found"]
    assert_equal "title = 'it''s' AND views IN (1,2)", r["sanitize_array"]
    assert_equal "views > 3", r["sanitize_named"]
    assert_equal ["views = 5", "views = 1", nil], r["sanitize_conditions"]
    # while_preventing_writes: a write inside raises ReadOnlyError, reads run, the flag is off after
    assert_equal "refused", r["preventing_writes"]
    assert r["preventing_reads"]
    assert_equal false, r["preventing_after"]
    assert_equal [%w[a b], { "y" => "1" }], r["compact_blank"]
  end

  def test_finders
    r = check("finders")
    assert_equal [2, 3, 4, 5, 5], [r["second"], r["third"], r["fourth"], r["fifth"], r["second_to_last"]]
    assert_equal [1, 2], r["first_n"]
    assert_equal [5, 6], r["last_n"]
    assert_equal 3, r["take_n"]
    assert_equal [2, 1], r["find_many"], "find(id, id) keeps the order asked for"
    assert_equal [3], r["find_array"]
    assert_equal 3, r["sole"]
    assert_equal 4, r["find_sole_by"]
    assert_equal "ActiveRecord::SoleRecordExceeded", r["sole_many"]
    assert_equal "ActiveRecord::RecordNotFound", r["sole_none"]
    assert_equal 5, r["find_by_string"]
    assert_equal "not found", r["find_by!"]
    assert r["find_slug"], "find(\"12-slug\")"
    assert r["exists_hash"]
    assert r["exists_array"]
    assert r["exists_id"]
    assert_equal false, r["exists_false"]
  end

  def test_calculations
    r = check("calculations")
    assert_equal 3, r["count_col"]
    assert_equal 2, r["count_distinct"]
    assert_equal 50, r["calculate_sum"]
    assert_equal 20, r["calculate_max"]
    assert_equal "16.67", r["average"], "a BigDecimal in JSON: its digits as a String, as Rails writes it"
    assert_equal({ "live" => 2, "review" => 1 }, r["group_count"], "group(:enum).count -> labels")
    assert_equal({ "10" => 10, "20" => 40 }, r["group_sum"])
    assert_equal({ "20" => 2 }, r["having"])
    assert_equal "live", r["group_order"], "order by count_all"
    assert_equal [[10, "live"], [20, "live"], [20, "review"]], r["pluck_multi"]
    assert r["pick"].start_with?("c1 ")
    assert_equal 20, r["select_alias"], "select(\"... AS double_views\") gives a reader"
    assert_equal 3, r["ids"]
  end

  def test_relation_extras
    r = check("relation_extras")
    assert_equal 1, r["cte"], "with(name: relation) + from"
    assert_equal 1, r["from_subquery"]
    assert_equal false, r["unscope_order"]
    assert_equal 2, r["unscope_where_col"]
    assert_equal 2, r["only"]
    assert r["reselect"]
    assert_equal 1, r["regroup"]
    assert_equal 0, r["none"]
    assert_equal 0, r["none_count"]
    assert_match(/\Acw.*@mail.test\z/, r["create_with"])
    assert_equal r["create_with"], r["create_with_found"], "create_with applies only when creating"
    assert r["explain"]
    assert_equal 1, r["distinct"]
    assert r["readonly"]
    assert_equal 2, r["lock"]
  end

  def test_persistence
    r = check("persistence")
    assert_equal "via update", r["update"], "Post.update(id, attrs)"
    assert_equal 1, r["update_all"]
    assert_equal 1, r["update_all_sql"]
    assert_equal 1, r["delete_by"]
    assert_equal 1, r["destroy_by"]
    assert_equal [10, 11, 11], r["views"], "increment!/decrement! are atomic"
    assert r["dup_new"]
    assert r["dup_id"]
    assert r["dup_title"].start_with?("per ")
    assert r["clone_same"]
    assert r["destroyed"]
    assert r["frozen"], "destroyed records are frozen"
    assert_equal "FrozenError", r["frozen_write"]
    assert r["previously_new"]
    assert r["persisted"]
    assert r["new_record"]
    assert_equal ["Title can't be blank"], r["update_bang"]
  end

  def test_insert_all_and_upsert
    r = check("bulk")
    assert_equal 2, r["insert_all"]
    assert r["upserted"], "upsert_all updates the conflicting row"
    assert_equal 1, r["upsert_rows"]
    assert r["returning"].start_with?("c")
    assert r["timestamps"]
    assert_equal "ActiveRecord::RecordNotUnique", r["insert_all!"]
  end

  def test_mixed_timestamp_precision
    r = check("mixed_timestamps")
    assert_equal ["20260101100000000000", "20260101100000250000", 20], r["versions"], "a value stored to the second reads as .000000"
    assert r["order"], "rows to the second and with fractions sort together"
    assert r["newer"], "and compare against a bound value"
    assert r["resaved"], "an old row saved again gets a microsecond timestamp, newest of all"
  end

  # Datetime string forms: microseconds stored, the second on display,
  # ISO 8601 with milliseconds in JSON.
  def test_time_strings
    r = check("time_strings")
    assert r["stored"], "an automatic timestamp keeps its microseconds in a datetime(6) column"
    assert_equal [19, true, true], r["reader"], "readers and read_attribute show the second"
    assert_equal [true, true], r["to_fs"]
    assert_equal [true, true, true], r["json"], "to_json_with, as_json and a streamed relation: ISO 8601 with milliseconds"
    assert_equal ["2026-01-01 10:00:00", '{"created_at":"2026-01-01T10:00:00.000Z"}'], r["seconds_row"].first(2),
                 "a value stored to the second reads and serializes as before (its cache_version: test_mixed_timestamp_precision)"
    assert_equal [true, false, false], r["precision"], "datetime(6) keeps microseconds; datetime and datetime(0) store seconds"
  end

  def test_record_api
    r = check("record_api")
    assert r["attributes"]
    assert_equal ["id", "views"], r["slice"].keys
    assert_equal [3, "draft"], r["values_at"]
    assert_equal [true, false], r["has_attribute"]
    assert_equal false, r["attribute_present"]
    assert_equal ["12abc", "12abc"], r["before_type_cast"]
    assert r["cache_key"]
    assert r["cache_version"], "cache_version is updated_at with microseconds"
    assert_equal [true, true, true], r["versions_within_a_second"], "saves within one second give distinct cache versions (stored, not only in memory)"
    assert r["cache_key_with_version"]
    assert_nil r["to_param"][1]
    assert_nil r["to_key"][1]
    assert r["equal"]
    assert r["eql_hash"]
    assert_equal false, r["new_not_equal"]
    assert_equal ["title", "views"], r["changed"]
    assert r["title_was"]
    assert r["changed_from_to"]
    assert_equal ["Post", "post", "posts"], r["model_name"]
    assert_equal "Author", r["human_attribute"]
    assert r["column_names"]
    assert_equal "string", r["columns_hash"]
    assert_equal "Vehicle", r["becomes"]
  end

  def test_attributes_api
    r = check("attributes")
    assert_equal 1250, r["custom_type"], "attribute :price_cents, MoneyType.new"
    assert_equal "pro", r["default"]
    assert_equal [false, "web"], r["virtual_default"]
    assert_equal({ "color" => "red", "n" => 2 }, r["serialize"], "serialize :preferences, coder: JSON (changed in place)")
    assert r["inplace_change"]
    assert_equal ["dark", { "theme" => "dark" }], r["store"]
    assert r["store_changed"]
    assert_equal "big nick", r["normalizes"]
    assert_equal "a b", r["normalize_value_for"]
    assert r["encrypted_at_rest"], "encrypts stores ciphertext"
    assert_equal "123-45-6789", r["decrypted"]
    assert r["deterministic_query"]
    assert r["encrypted_attribute"]
    assert r["attribute_names"]
  end

  def test_secure_password_and_tokens
    r = check("secure")
    assert r["authenticate"]
    assert_equal false, r["wrong"]
    assert r["authenticate_password"]
    assert_equal ["doesn't match Password"], r["confirmation_error"]
    assert_equal ["can't be blank"], r["blank_error"]
    assert_equal 24, r["token_length"]
    assert r["regenerated"]
    assert r["reset_found"], "password_reset_token / find_by_password_reset_token"
    assert r["token_for"], "generates_token_for"
    assert r["token_for_bad"]
    assert r["token_for_changed"], "a token_for stops working when its block's value changes"
    assert r["signed_id"]
    assert r["signed_wrong_purpose"]
    assert_equal "invalid", r["find_signed!"]
  end

  def test_enums
    r = check("enums")
    assert_equal "draft", r["default"], "enum default:"
    assert r["prefix_predicate"]
    assert_equal "live", r["bang"]
    assert_equal 1, r["prefix_scope"]
    assert_equal 0, r["not_scope"]
    assert_equal({ "draft" => 0, "review" => 1, "live" => 2 }, r["mapping"])
    assert r["suffix"]
    assert_equal({ "v1" => "v1", "v2" => "v2" }, r["string_enum"])
    assert_equal ["is not included in the list"], r["validate"], "enum validate: true"
    assert_equal 1, r["where_label"]
    assert_equal "'bogus' is not a valid status", r["invalid"]
  end

  def test_json
    r = check("json")
    { "joined" => 3, "joined_all" => 3, "joined_except" => 2, "plain" => 3, "plain_all" => 2, "has_many" => 3,
      "not_included" => 3, "selected" => 3, "owner" => 1, "comments" => 1, "none" => 0 }.each do |k, n|
      assert_equal n, r[k], "to_json(include:) of a relation, #{k}"
    end
    assert_equal 1, r["queries"], "includes(:author) to_json: one query"
    # streamed JSON is <script>-safe exactly as JSON.generate is
    assert_equal({ "same" => true, "raw" => false, "escaped" => true, "title" => true }, r["script_safe"])
  end

  def test_associations
    r = check("associations")
    assert_equal 1, r["scoped_has_many"], "has_many with a scope lambda"
    assert r["ordered"]
    assert_equal 1, r["through"]
    assert_equal "pic.png", r["has_one_through"]
    assert r["source_type"], "has_many :through with source_type:"
    assert_equal 1, r["polymorphic"]
    assert r["inverse_of"], "inverse_of gives back the owner object"
    assert_equal 1, r["inverse_queries"]
    assert r["has_one_scope"]
    assert_equal 2, r["counter_cache"]
    assert_equal 1, r["comments_count"]
    assert_equal "ActiveRecord::AssociationTypeMismatch", r["type_mismatch"]
    assert_equal ["must exist"], r["required"], "belongs_to is required by default"
    assert_equal "has_many", r["reflect"]
  end

  def test_collection_methods
    r = check("collections")
    assert_equal 1, r["built_size"], "build counts before save"
    assert r["built_saved"], "built records are saved with the owner"
    assert_equal 3, r["ids"]
    assert_equal "created", r["find"]
    assert r["delete_uses_dependent"], "collection.delete follows dependent:"
    assert r["destroy"]
    assert_equal 2, r["ids_writer"], "tag_ids ="
    assert_equal [r["replace"][0]], r["replace"]
    assert_equal 0, r["clear"]
    assert r["exists"]
    assert r["any"]
    assert r["empty"]
    assert_equal 1, r["length"]
    assert r["include"]
    assert_equal 1, r["reload"]
    assert_equal 1, r["new_owner"]
  end

  def test_singular_association_methods
    r = check("singular")
    assert r["build_has_one"]
    assert r["saved_with_owner"]
    assert r["build_belongs_to"], "build_author is saved before its owner"
    assert_equal "second", r["create_assoc"]
    assert_equal 1, r["old_nullified"]
    assert r["changed"]
    assert r["previously_changed"]
    assert r["reload"]
    assert r["reset"]
  end

  def test_nested_attributes
    r = check("nested")
    assert_equal 2, r["created"], "reject_if: :all_blank"
    assert_equal "edited", r["edited"]
    assert_equal 1, r["destroyed"], "_destroy with allow_destroy"
    assert_equal false, r["invalid_child"]
    assert_equal ["Comments body spam is not allowed"], r["child_errors"]
    assert_equal "ActiveRecord::NestedAttributes::TooManyRecords", r["limit"]
    assert_equal 2, r["form_hash"]
  end

  def test_single_table_inheritance
    r = check("sti")
    assert_equal "Car", r["type"]
    assert_equal "Car", r["base_finds_subclass"]
    assert_equal %w[car truck], r["kinds"]
    assert_equal 1, r["subclass_scope"]
    assert_equal "Truck", r["sti_name"]
    assert_equal "Vehicle", r["base_class"]
    assert_equal "vehicles", r["table"]
    assert_equal "car", r["becomes"]
    assert_equal "Car", r["becomes!"]
    assert_equal "Truck", r["new_sets_type"]
    assert_equal false, r["descends"]
  end

  def test_delegated_type
    r = check("delegated")
    assert_equal "Message", r["class"]
    assert_equal "message", r["name"]
    assert_equal [true, false], r["predicate"]
    assert r["accessor"].start_with?("hello")
    assert r["nil_other"]
    assert r["id"]
    assert_equal 1, r["scope"]
    assert_equal %w[Message Photo], r["types"]
  end

  def test_scopes
    r = check("scopes")
    assert_equal 1, r["chained"]
    assert_equal 1, r["class_method"]
    assert_equal 1, r["association_scope"]
    assert_equal 2, r["scoping"]
    assert_equal false, r["unscoped_block"]
  end

  def test_default_scope
    r = check("default_scope")
    assert_equal 1, r["default"]
    assert_equal 2, r["unscoped"]
    assert_equal false, r["new_gets_scope"]
    assert_equal 0, r["scope_chain"]
    assert_equal 1, r["unscope_where"]
  end

  def test_callbacks
    r = check("callbacks")
    assert r["title_stripped"]
    created = r["created"]
    assert_equal created.index("around before") + 1, created.index("around after")
    assert created.first.start_with?("title changed to cb "), created.inspect
    assert created.index("inside") < created.index(created.find { |x| x.start_with?("create_commit") }), "after_commit waits for COMMIT"
    assert created.any? { |x| x.start_with?("save_commit") }
    refute created.any? { |x| x.start_with?("update_commit") }
    refute r["no_title_change"].any? { |x| x.start_with?("title changed") }, "if: :title_changed?"
    assert r["no_title_change"].any? { |x| x.start_with?("update_commit") }, "after_update_commit lambda"
    assert r["updated"].first.start_with?("title changed to cb2")
    assert_equal ["destroy_commit cb2"], r["destroyed"], "after_destroy_commit block"
    assert_equal ["found", "loaded"], r["after_find_initialize"]
  end

  def test_validations
    r = check("validations")
    m = r["messages"]
    assert_equal ["is invalid"], m["email"]
    assert_equal ["is too short (minimum is 3 characters)"], m["nickname"]
    assert_equal ["must be greater than 12"], m["age"]
    assert_equal ["must be greater than 2027-01-02"], m["ends_on"], "comparison with another attribute"
    assert_equal ["is not included in the list", "is reserved"], m["plan"]
    assert_equal ["can't be blank"], m["password"]
    assert_equal ["has already been taken"], r["on_create_uniqueness"]
    assert r["on_update_skips"]
    assert_equal ["Nickname must not be admin", "Ends on is too far away", "Email is an example address"], r["custom"]
    assert_equal ["is not an email"], r["each_validator"], "validates :email, email: true"
    assert_equal ["is too short (minimum is 2 characters)"], r["length_range"]
    assert_equal ["has already been taken"], r["case_insensitive"]
    assert_equal "Quantity must be greater than 0", r["strict"]
    assert_equal %w[length presence uniqueness], r["validators_on"]
  end

  def test_errors_api
    r = check("errors_api")
    assert_includes r["full_messages"], "Title can't be blank"
    assert_includes r["full_messages"], "Author must exist"
    assert_includes r["full_messages"], "Title is too short (minimum is 3 characters)"
    assert_includes r["full_messages"], "Something is off"
    assert_equal [{ "error" => "blank" }, { "error" => "too_short", "count" => 3 }], r["details"]
    assert_equal [true, false], r["of_kind"]
    assert r["added"]
    assert_equal "Title is too short (minimum is 3 characters)", r["where"]
    assert_equal 4, r["each"]
    assert r["messages_key"], "errors.messages is keyed by Symbols"
    assert_equal %w[author title base], r["attribute_names"]
    assert_equal 4, r["count"]
    assert_equal 0, r["delete"]
    assert_equal ["Text is required"], r["i18n"], "activerecord.errors.models / activerecord.attributes"
  end

  def test_transactions
    r = check("transactions")
    assert_equal 2, r["joined_rollback_ignored"], "Rollback in a joined nested transaction is swallowed"
    assert_equal %w[joined outer outer2], r["savepoint"], "requires_new: true is a savepoint"
    assert_equal 0, r["exception"]
    assert r["rolled_back_new"], "a record created in a rolled-back transaction is new again"
    assert r["after_rollback"]
    assert_equal false, r["connection"]
  end

  def test_locking
    r = check("locking")
    assert_equal "ActiveRecord::StaleObjectError", r["stale"]
    assert_equal 1, r["lock_version"]
    assert_equal 1, r["with_lock"]
    assert r["lock!"]
  end

  def test_dependent_options
    r = check("dependents")
    assert_equal false, r["restrict_with_error"]
    assert_equal ["Cannot delete record because dependent books exist"], r["restrict_errors"]
    assert r["shelf_kept"]
    assert_equal "ActiveRecord::DeleteRestrictionError", r["restrict_with_exception"]
    assert_equal [false, 0, 0], r["destroy_cascade"]
  end

  def test_strict_loading_and_readonly
    r = check("strict_readonly")
    assert_equal "ActiveRecord::StrictLoadingViolationError", r["strict_lazy"]
    assert_equal 1, r["strict_eager"]
    assert_equal "ActiveRecord::ReadOnlyRecord", r["readonly"]
    assert r["readonly!"]
    assert_equal "ActiveRecord::ReadonlyAttributeError", r["attr_readonly"]
    assert_equal 6, r["generated_column"], "t.virtual ... stored: true"
    assert_equal 6, r["created_total"], "create returns the generated column (INSERT ... RETURNING)"
    assert_equal [0, 1, 0], r["created_defaults"], "create returns the defaults"
    assert r["created_id"]
    assert r["created_stamps"], "create's timestamps are what the row holds"
    # one statement (INSERT ... RETURNING); MySQL, which has no RETURNING,
    # reads the row back only for a table whose database computes values
    # (products has a generated column)
    assert_equal r["db_kind"] == 2 ? 2 : 1, r["create_queries"], "create of a row with a generated column"
    assert_equal 1, r["plain_create_queries"], "create is one statement"
  end

  def test_schema_features
    r = check("schema")
    assert r["tables"]
    assert_equal false, r["scratch_reverted"], "revert do ... end"
    assert_equal "ActiveRecord::CheckViolation", r["check_constraint"]
    assert r["change_table"]
    assert_equal "none", r["legacy_default"], "def up / def down migration"
    assert_equal [[1]], r["result"]
  end

  def test_exceptions
    r = check("exceptions")
    assert_equal "Couldn't find Post with 'id'=-1", r["not_found"]
    assert_equal "Author", r["invalid"]
    assert_equal "ActiveRecord::RecordNotSaved", r["not_saved"], "throw :abort in before_save -> save! raises"
    assert_equal false, r["save_false"]
    assert_equal "ActiveRecord::RecordNotUnique", r["not_unique"]
    assert_equal "unknown attribute 'nope' for Post.", r["unknown_attribute"]
    assert_equal "ActiveRecord::StatementInvalid", r["statement_invalid"]
    assert r["base_is_record"]
  end

  # db:schema:dump writes db/schema.rb; the build compiles it, and
  # db:schema:load recreates a database from it.
  def test_schema_dump_and_load
    dir = Dir.mktmpdir("rusp-parity-schema")
    db = scratch_db(dir, "s")
    app_command("db:migrate", db: db, dir: dir)
    app_command("db:schema:dump", db: db, dir: dir)
    rb = File.read(File.join(dir, "db/schema.rb"))
    assert_match(/ActiveRecord::Schema\[8\.1\]\.define\(version: 2026_12_22_101000\) do/, rb)
    assert_match(/create_table "posts", force: :cascade do \|t\|/, rb)
    assert_match(/t\.string "title", limit: 120, null: false/, rb)
    assert_match(/t\.virtual "total", type: :integer, as: "price \* quantity", stored: true/, rb)
    assert_match(/t\.check_constraint "price >= 0", name: "price_not_negative"/, rb)
    assert_match(/t\.index \["author_id", "title"\], name: "index_posts_on_author_id_and_title", unique: true/, rb)
    assert_match(/add_foreign_key "posts", "authors"/, rb)
    status = app_command("db:migrate:status", db: db, dir: dir)
    assert_match(/up\s+20261222101000/, status)
    out = app_command("db:migrate:redo", db: db, dir: dir)
    assert_match(/^== 20261222101000 \w+: reverted /, out)
    app_command("db:migrate", "VERSION=20261222100800", db: db, dir: dir)
    assert_match(/down\s+20261222100900/, app_command("db:migrate:status", db: db, dir: dir))
    app_command("db:migrate:up", "VERSION=20261222100900", db: db, dir: dir)
    assert_match(/up\s+20261222100900/, app_command("db:migrate:status", db: db, dir: dir))
    app_command("db:migrate:down", "VERSION=20261222100900", db: db, dir: dir)
    assert_match(/down\s+20261222100900/, app_command("db:migrate:status", db: db, dir: dir))
    app_command("db:migrate", db: db, dir: dir)
    # the dumped schema, compiled into a copy of the app, loads into an empty database
    copy = File.join(dir, "app")
    FileUtils.cp_r(APP, copy)
    FileUtils.rm_rf(File.join(copy, "bin"))
    FileUtils.rm_rf(File.join(copy, "build"))
    FileUtils.cp(File.join(dir, "db/schema.rb"), File.join(copy, "db/schema.rb"))
    assert system(RUSP, "build", chdir: copy, out: File::NULL), "rusp build with db/schema.rb" if RuspTestEngine.compile?
    copy_cmd = RuspTestEngine.argv(copy, File.join(copy, "bin/app"))
    fresh = scratch_db(dir, "fresh")
    out, st = Open3.capture2e(ENV_VARS.merge(db_vars(fresh)), *copy_cmd, "db:schema:load", chdir: dir)
    assert st.success?, out
    assert_match(/loaded db\/schema.rb \(version 20261222101000\)/, out)
    out, = Open3.capture2e(ENV_VARS.merge(db_vars(fresh)), *copy_cmd, "db:migrate:status", chdir: dir)
    refute_match(/down/, out, "db:schema:load marks the migrations as run")
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # Runtime metaprogramming fails the build with file:line.
  def test_build_refuses_metaprogramming
    dir = Dir.mktmpdir("rusp-parity-meta")
    FileUtils.mkdir_p(File.join(dir, "app/models"))
    FileUtils.mkdir_p(File.join(dir, "config"))
    File.write(File.join(dir, "config/routes.rb"), "Rusp.routes do\nend\n")
    File.write(File.join(dir, "app/models/application_record.rb"), "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
    # (a computed send or an ivar by a computed name compiles as a table of
    # the program's names: test/runtime_names_feature_test.rb; method_missing has no such form)
    File.write(File.join(dir, "app/models/post.rb"), "class Post < ApplicationRecord\n  def method_missing(name, *args)\n    nil\n  end\nend\n")
    out, st = Open3.capture2e(RUSP, "build", chdir: dir)
    refute st.success?
    assert_match(%r{app/models/post\.rb:2: method_missing is runtime metaprogramming}, out)
    # (an association extension block compiles: test/rails_code_feature_test.rb)
    File.write(File.join(dir, "app/models/post.rb"), "class Post < ApplicationRecord\n  def respond_to_missing?(name, all = false)\n    true\n  end\nend\n")
    out, st = Open3.capture2e(RUSP, "build", chdir: dir)
    refute st.success?
    assert_match(%r{app/models/post\.rb:2: respond_to_missing\? is runtime metaprogramming}, out)
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
