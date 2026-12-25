#!/usr/bin/env ruby
# frozen_string_literal: true

# Rewrites the comments and docs prose that described Rusp by comparison with
# another framework, so that each says what Rusp itself does. In place, in
# the git checkout this script lives in:
#
#   ruby script/strip_framework_comparisons.rb          # apply, then print a summary
#   ruby script/strip_framework_comparisons.rb --check  # change nothing; exit 1 if an edit is pending
#
# It is deterministic and idempotent: the edits are the exact-text table after
# __END__, applied in order, and a second run changes nothing. Each entry is
#
#   @@ <path>
#    <line kept as is (context)>
#   -<line of the old text>
#   +<line of the new text>
#
# (a line "\" after a line means that line has no newline). The old text
# (context and "-" lines) is replaced by the new text (context and "+"
# lines) only when it occurs exactly once in the file, starting at the
# beginning of a line. When a branch has changed one of those lines, the
# old text no longer matches and the entry is skipped: such lines are
# left for a person, and test/framework_rules_feature_test.rb
# (FrameworkComparisonTest) names any that still compare.
#
# Comments and prose only: no entry changes code, a string or a test
# fixture. The pages that compare by design (docs/feature-matrix.md,
# docs/benchmarks.md, docs/performance-*.md) and competitor directories
# are not in the table.

ROOT = File.expand_path("..", __dir__)

Entry = Struct.new(:path, :old, :new)

def entries
  list = []
  cur = nil
  last = nil
  DATA.read.force_encoding(Encoding::UTF_8).each_line do |l|
    if l.start_with?("@@ ")
      cur = Entry.new(l[3..].chomp, +"", +"")
      list << cur
      last = nil
    elsif l == "\\\n"
      # the previous line has no newline
      cur.old.chomp! if last == " " || last == "-"
      cur.new.chomp! if last == " " || last == "+"
    else
      kind = l[0]
      text = l[1..]
      cur.old << text if kind == " " || kind == "-"
      cur.new << text if kind == " " || kind == "+"
      last = kind
    end
  end
  list
end

# Byte offsets in text where s starts at the beginning of a line.
def line_starts(text, s)
  out = []
  i = 0
  while (j = text.index(s, i))
    out << j if j.zero? || text[j - 1] == "\n"
    i = j + 1
  end
  out
end

check = ARGV.include?("--check")
applied = Hash.new(0)
skipped = []
ambiguous = []
pending = 0
files = {}
entries.each do |e|
  path = File.join(ROOT, e.path)
  next skipped << "#{e.path} (missing)" unless File.file?(path)
  text = files[e.path] ||= File.read(path, encoding: "UTF-8")
  at = line_starts(text, e.old)
  if at.size == 1
    pending += 1
    files[e.path] = text[0, at[0]] + e.new + text[(at[0] + e.old.length)..]
    applied[e.path] += 1
  elsif at.size > 1
    ambiguous << e.path
  elsif e.new.empty? || line_starts(text, e.new).empty?
    skipped << e.path
  end
end

if check
  puts pending.zero? ? "strip_framework_comparisons: nothing pending" : "strip_framework_comparisons: #{pending} edit(s) pending in #{applied.size} file(s)"
  exit(pending.zero? ? 0 : 1)
end

applied.each_key { |p| File.write(File.join(ROOT, p), files[p]) }
puts "strip_framework_comparisons: #{pending} edit(s) applied in #{applied.size} file(s)"
puts "  not applied (text changed on this branch or already applied as a deletion): #{skipped.size}" unless skipped.empty?
skipped.tally.sort.each { |p, n| puts "    #{p}: #{n}" } if ARGV.include?("--verbose")
puts "  ambiguous (old text occurs more than once; left alone): #{ambiguous.tally.map { |p, n| "#{p} (#{n})" }.join(", ")}" unless ambiguous.empty?
__END__
@@ README.md
-- **Models**: an Active Record ORM with migrations, validations, callbacks,
+- **Models**: an ORM with migrations, validations, callbacks,
@@ README.md
-- **Real time**: WebSocket channels compatible with Action Cable, with
+- **Real time**: WebSocket channels over the actioncable-v1-json subprotocol, with
@@ bench/campfire/apps/README
-  Active Storage files at DATA_DIR/files, as compare.rb's prepare_storage lays them out from the
+  uploaded files at DATA_DIR/files, as compare.rb's prepare_storage lays them out from the
@@ bench/campfire/apps/common.sh
-#   - SQLite at DATA_DIR/db/production.sqlite3, Active Storage files at DATA_DIR/files
+#   - SQLite at DATA_DIR/db/production.sqlite3, uploaded files at DATA_DIR/files
@@ bench/campfire/apps/rusp.sh
-# where the Rails app keeps them (CAMPFIRE_STORAGE_PATH: db/ and files/).
+# where the original Campfire app keeps them (CAMPFIRE_STORAGE_PATH: db/ and files/).
@@ bench/crud-rusp/config/app.rb
-# (Rails' escape_html_entities_in_json), so this API turns that off.
+# (Rusp::JSON.escape_html_entities), so this API turns that off.
@@ bench/scale_run.rb
-  # The rivals send no heartbeat; Rusp speaks Action Cable's (a ping to
+  # The rivals send no heartbeat; Rusp sends the subprotocol's (a ping to
@@ bench/scaleload/scaleload.c
- * process holding tens of thousands of WebSocket (Action Cable protocol)
+ * process holding tens of thousands of WebSocket (actioncable-v1-json)
@@ bench/ws_protocol_test.rb
-# RFC 6455 / Action Cable conformance checks for a WebSocket benchmark
+# RFC 6455 / actioncable-v1-json conformance checks for a WebSocket benchmark
@@ bench/ws_run.rb
-# WebSocket benchmark: the same Action Cable-protocol workload against
+# WebSocket benchmark: the same actioncable-v1-json workload against
@@ bench/wsload/main.go
-// wsload: WebSocket load generator speaking the Action Cable JSON protocol.
+// wsload: WebSocket load generator speaking the actioncable-v1-json subprotocol.
@@ cli/auth.rb
-# (Rails 8 / phx.gen.auth style), compiled like the rest of the app.
+# and is compiled like the rest of the app.
@@ cli/auth.rb
-    # Passwordless sign-in (Phoenix 1.8's magic links): a link mailed to the
+    # Passwordless sign-in (magic links): a link mailed to the
@@ cli/auth.rb
-    # Email confirmation (Laravel's MustVerifyEmail): the link mailed at sign
+    # Email confirmation: the link mailed at sign
@@ cli/generators.rb
-# controllers, mailers and jobs (Rails' `generate`, Laravel's `make:*`,
-# Phoenix's `phx.gen.*`):
+# controllers, mailers and jobs:
@@ cli/generators.rb
-#   rusp generate resource Product name:string     model + migration + controller + `resources` route (Rails)
-#   rusp generate policy Product                   app/policies (Pundit / Laravel policies)
-#   rusp generate notification OrderShipped        app/notifications (Laravel notifications)
-#   rusp generate listener SendReceipt order.placed  app/listeners (Laravel listeners)
+#   rusp generate resource Product name:string     model + migration + controller + `resources` route
+#   rusp generate policy Product                   app/policies (policies and gates)
+#   rusp generate notification OrderShipped        app/notifications
+#   rusp generate listener SendReceipt order.placed  app/listeners (event listeners)
@@ cli/generators.rb
-#   rusp generate component Card title tone        app/components (ViewComponent / Blade components)
-#   rusp generate live Counter                     app/live (LiveView / Livewire)
-#   rusp generate serializer Product id name       app/resources (Laravel API resources)
+#   rusp generate component Card title tone        app/components (class components)
+#   rusp generate live Counter                     app/live (Rusp::Live components)
+#   rusp generate serializer Product id name       app/resources (API resources)
@@ cli/generators.rb
-  # Rails' `generate resource`: the model and its migration, an empty
+  # `generate resource`: the model and its migration, an empty
@@ cli/rusp.rb
-  # Rails semantics: <%= %> escapes (unless the value is SafeString),
+  # <%= %> escapes (unless the value is SafeString),
@@ cli/rusp.rb
-  # Strict locals (Rails 7.1): `<%# locals: (title:, compact: false) -%>`
+  # Strict locals: `<%# locals: (title:, compact: false) -%>`
@@ cli/rusp.rb
-  # one `when` per environment (Rails' format: adapter, database, host,
+  # one `when` per environment (keys: adapter, database, host,
@@ cli/rusp.rb
-          # Rails' three-tier form: primary plus named databases (replicas too)
+          # The three-tier form: primary plus named databases (replicas too)
@@ cli/rusp.rb
-  # config/importmap.rb (Rails 8's importmap-rails, read here at build
+  # config/importmap.rb (the import map's pins, read here at build
@@ cli/rusp.rb
-  # ---- Rails model code -> plain Ruby (rusp build) ------------------------------
+  # ---- model code -> plain Ruby (rusp build) ------------------------------------
@@ cli/rusp.rb
-  # A model is written as in Rails. Before compiling, `rusp build` copies
-  # app/models to build/models, replacing each block or lambda Active Record
+  # A model is written with the full model DSL. Before compiling, `rusp build`
+  # copies app/models to build/models, replacing each block or lambda the DSL
@@ cli/rusp.rb
-  # db/migrate in Rails' class form -> build/migrate (the [8.0] dropped,
+  # db/migrate's migration classes -> build/migrate (the [8.0] dropped,
@@ cli/rusp.rb
-    # select("... AS n"): a reader `n` on every record (Rails' attribute
-    # methods for selected aliases).
+    # select("... AS n"): a reader `n` on every record (attribute methods
+    # for selected aliases).
@@ cli/rusp.rb
-    # Rails model code -> plain Ruby (build/models), Rails migrations -> build/migrate
+    # model code -> plain Ruby (build/models), migrations -> build/migrate
@@ cli/rusp.rb
-    # Active Support's blank?/present?/presence/squish and 5.minutes, only
+    # The core extensions (blank?/present?/presence/squish, 5.minutes), only
@@ cli/rusp.rb
-    # Rusp.cable_adapter: the adapter registry; :database (Solid Cable style) is the core one
+    # Rusp.cable_adapter: the adapter registry; :database is the core one
@@ cli/rusp.rb
-  # `rusp generate authentication` (Rails 8's authentication generator,
-  # Laravel Breeze/Fortify, phx.gen.auth) lives in cli/auth.rb.
+  # `rusp generate authentication` lives in cli/auth.rb.
@@ cli/rusp.rb
-  # - Rails' `test "does a thing" do` becomes `def test_does_a_thing`;
+  # - `test "does a thing" do` becomes `def test_does_a_thing`;
@@ docs/admin.md
-A back office for your models, built in: what Laravel Filament / Nova and
-Rails ActiveAdmin / Avo give you, without a gem. Resource tables with
+A back office for your models, built into the framework, with nothing to
+install. Resource tables with
@@ docs/admin.md
-it with Pundit's names: `index?` (index, export, lookup, search), `show?`,
+it by these predicate names: `index?` (index, export, lookup, search), `show?`,
@@ docs/api.md
-Svelte, a mobile app), Laravel-style. `rusp new NAME --api` starts one:
+Svelte, a mobile app). `rusp new NAME --api` starts one:
@@ docs/api.md
-## Token authentication (Sanctum-style)
+## Token authentication (personal access tokens)
@@ docs/api.md
-Laravel's API resources: the JSON shape of a model, apart from the
+API resources: the JSON shape of a model, defined apart from the
@@ docs/api.md
-`cable "/cable"` in the routes speaks the Action Cable protocol
-(`@rails/actioncable` connects unchanged); `spa_fallback "index.html"`
+`cable "/cable"` in the routes speaks the actioncable-v1-json subprotocol
+(any client of that subprotocol connects unchanged); `spa_fallback "index.html"`
@@ docs/app-services.md
-the parts of Rails, Laravel and Phoenix that sit around the request cycle.
+the parts of a web application that sit around the request cycle.
@@ docs/app-services.md
-  `:polynomially_longer` (attempts⁴ + 2 s, as Rails). Default 3 s for
+  `:polynomially_longer` (attempts⁴ + 2 s). Default 3 s for
@@ docs/app-services.md
-          .on_success(ImportDoneJob)        # every job succeeded            (Laravel's then)
+          .on_success(ImportDoneJob)        # every job succeeded            (then)
@@ docs/app-services.md
-Laravel's `Bus::chain`: each job is enqueued only once the previous one
+A chain enqueues each job only once the previous one
@@ docs/app-services.md
-  propagate (as in Laravel).
+  propagate.
@@ docs/app-services.md
-* Pundit defaults: `index? show? create? update? destroy?` are false;
+* Defaults: `index? show? create? update? destroy?` are false;
@@ docs/app-services.md
-## Broadcasts across servers (Solid Cable style)
+## Broadcasts across servers (database adapter)
@@ docs/app-services.md
-Subscribers receive Phoenix-style diffs as broadcasts on the stream,
+Subscribers receive join/leave diffs as broadcasts on the stream,
@@ docs/app-services.md
-Laravel Pennant's API surface, Flipper's gates. A flag is decided for an
+A flag is decided for an
@@ docs/app-services.md
-Solid Cache style: one table (`rusp_cache`) in the app's database. Values
+One table (`rusp_cache`) in the app's database. Values
@@ docs/app-services.md
-Rusp.cache_store = :redis                               # Rails' RedisCacheStore
-Rusp.cable_adapter :redis, channel_prefix: "shop"       # Rails' redis cable adapter
-Rusp.job_queue :redis                                    # Sidekiq-style queue (the database queue stays the default)
+Rusp.cache_store = :redis                               # the cache, shared by every server
+Rusp.cable_adapter :redis, channel_prefix: "shop"       # broadcasts across servers
+Rusp.job_queue :redis                                    # the job queue (the database queue stays the default)
@@ docs/app-services.md
-  logged at most every 10 s), as Rails' Redis store does; counters raise.
+  logged at most every 10 s); counters raise.
@@ docs/app-services.md
-  is at most once, like Rails' adapter. A lost subscription is re-made on a
+  is at most once. A lost subscription is re-made on a
@@ docs/app-services.md
-  degrades to per server, failing neither open (Rails lets every request
-  through when its cache store is down) nor closed (a Redis outage would
+  degrades to per server, failing neither open (every request let
+  through while the shared store is down) nor closed (a Redis outage would
@@ docs/app-services.md
-Creates (Rails 8 / phx.gen.auth style, server-rendered, all of it code
+Creates (server-rendered, all of it code
@@ docs/app-services.md
-  back afterwards), `require_confirmed_email` (Laravel's `verified`
-  middleware), `start_new_session_for(user, remember:)`, `terminate_session`.
+  back afterwards), `require_confirmed_email` (a before_action that
+  requires a confirmed address), `start_new_session_for(user, remember:)`, `terminate_session`.
@@ docs/app-services.md
-* **Magic-link sign-in** (passwordless, Phoenix 1.8's default):
+* **Magic-link sign-in** (passwordless):
@@ docs/app-services.md
-(not the next request), as in Rails.
+(not the next request).
@@ docs/data-layer.md
-Rusp's ORM is Active Record on SQLite, PostgreSQL or MySQL: models, queries, associations,
-validations, callbacks and migrations are written exactly as in Rails 8
+Rusp's ORM runs on SQLite, PostgreSQL or MySQL: models, queries, associations,
+validations, callbacks and migrations are plain Ruby classes
@@ docs/data-layer.md
-`rescue ActiveRecord::RecordNotFound`) and behave as they do there.
-`examples/parity` is a Rails-style app covering the API, checked by
+`rescue ActiveRecord::RecordNotFound`; `ActiveRecord::Base` and the names beside it are
+aliases of Rusp's own classes).
+`examples/parity` is an app covering the API, checked by
@@ docs/data-layer.md
-`test/record_feature_test.rb` cover the rest. The "Active Record
-compatibility" table at the end lists every area, and "Differences from
-Active Record" what is not possible under Spinel, and why.
+`test/record_feature_test.rb` cover the rest. The "API coverage" table at
+the end lists every area, and "Limits of the data layer" what is not
+possible under Spinel, and why.
@@ docs/data-layer.md
-does Rails' metaprogramming at build time, as plain Ruby:
+does the model DSL's metaprogramming at build time, as plain Ruby:
@@ docs/data-layer.md
-  lambda Active Record would run with `instance_exec` (`before_save { ... }`,
+  lambda the model DSL would otherwise run with `instance_exec` (`before_save { ... }`,
@@ docs/data-layer.md
-`config/database.yml` (Rails' format) picks the database per environment;
+`config/database.yml` (adapter, database, host, ... per environment) picks the database per environment;
@@ docs/data-layer.md
-  once per statement; `ErrorResponse` SQLSTATEs map to the Active Record
-  errors; NOTICE/WARNING messages are kept (`Rusp::DB.notices`, printed
+  once per statement; `ErrorResponse` SQLSTATEs map to Rusp's error
+  classes; NOTICE/WARNING messages are kept (`Rusp::DB.notices`, printed
@@ docs/data-layer.md
-| `decimal` | `REAL` (Float) | `numeric(p,s)` (read as Float) | `decimal(p,s)`, `decimal(10,0)` without precision (Rails' default) |
+| `decimal` | `REAL` (Float) | `numeric(p,s)` (read as Float) | `decimal(p,s)`, `decimal(10,0)` without precision (the default) |
@@ docs/data-layer.md
-| `returning:` | `RETURNING` | `RETURNING` | the ids of a plain INSERT (consecutive in one statement) and of a one-row upsert; other columns read back by id; none for a multi-row upsert (as Rails) |
+| `returning:` | `RETURNING` | `RETURNING` | the ids of a plain INSERT (consecutive in one statement) and of a one-row upsert; other columns read back by id; none for a multi-row upsert |
@@ docs/data-layer.md
-ports), runs it against all three, and runs the whole Active Record
+ports), runs it against all three, and runs the whole data-layer
@@ docs/data-layer.md
-# config/database.yml: Rails' three-tier form
+# config/database.yml: the three-tier form (environment, database, settings)
@@ docs/data-layer.md
-# within 2 s (a cookie), as Rails' database_selector
+# within 2 s (a cookie): automatic role switching
@@ docs/data-layer.md
-* **Transactions** belong to one database, as in Rails: `Dog.transaction`
+* **Transactions** belong to one database: `Dog.transaction`
@@ docs/data-layer.md
-  the app's code, as in Rails.
+  the app's code.
@@ docs/data-layer.md
-(Rails' scoping). A scope body that returns `nil` returns `nil` (Rails
-would return `all`).
+(scoping). A scope body that returns `nil` returns `nil` (not `all`).
@@ docs/data-layer.md
-`to_json_with(only:, except:, include:)` is Rails' `to_json(options)` (the
+`to_json_with(only:, except:, include:)` is `to_json` with options (the
@@ docs/data-layer.md
-  @room.latest_messages`, without `.to_a`), as Rails apps usually do; the
-  query then runs when the template reaches the loop, as with Rails' lazy
-  relations.
+  @room.latest_messages`, without `.to_a`); the
+  query then runs when the template reaches the loop, as relations are
+  lazy.
@@ docs/data-layer.md
-before_save { self.slug = title.parameterize }        # blocks and lambdas work as in Rails
+before_save { self.slug = title.parameterize }        # blocks and lambdas work too
@@ docs/data-layer.md
-    raise ActiveRecord::Rollback         # ...so this is swallowed here and undoes nothing (as in Rails)
+    raise ActiveRecord::Rollback         # ...so this is swallowed here and undoes nothing
@@ docs/data-layer.md
-Nested transactions follow Active Record: without `requires_new: true`
+Nested transactions: without `requires_new: true`
@@ docs/data-layer.md
-books = Book.order(:id).page(params[:page]).per(20)   # Kaminari style
-books = Book.order(:id).paginate(page: params[:page], per_page: 20)   # Laravel style
+books = Book.order(:id).page(params[:page]).per(20)   # page / per
+books = Book.order(:id).paginate(page: params[:page], per_page: 20)   # or paginate in one call
@@ docs/data-layer.md
-Laravel's `SoftDeletes` with the paranoia gem's names. `soft_deletes`
+Soft deletes: `soft_deletes`
@@ docs/data-layer.md
-The same API on the three databases, each with its own engine (Laravel
-Scout's database driver, without Scout):
+The same API on the three databases, each with its own engine (the
+database's own full-text search, no separate search service):
@@ docs/data-layer.md
-## Validating params (Laravel style)
+## Validating params (Rusp::Validator)
@@ docs/data-layer.md
-Migrations are written as in Rails 8, one class per file named
+Migrations are written as classes, one class per file named
@@ docs/data-layer.md
-same kind of class). `db:schema:dump` writes Rails' `db/schema.rb`; the
+same kind of class). `db:schema:dump` writes `db/schema.rb`; the
@@ docs/data-layer.md
-## Active Record compatibility
+## API coverage
@@ docs/data-layer.md
-What Rusp::Record does of Active Record's public API (Rails 8), checked
-by `test/active_record_parity_test.rb` against `examples/parity` (a
-Rails-style app) and by `test/record_feature_test.rb` against
-`examples/library`. "Done" means the Rails code works as written and
-behaves as in Rails (on SQLite); notes give the differences.
+What Rusp::Record implements, area by area, checked
+by `test/active_record_parity_test.rb` against `examples/parity` and by
+`test/record_feature_test.rb` against `examples/library`. "Done" means
+the API works as listed (on SQLite); notes give the limits.
@@ docs/data-layer.md
-| | `where.not` (NAND: `NOT (a AND b)`), `where.missing`, `where.associated`, `or`, `and`, `merge`, `excluding`/`without`, `invert_where`, `rewhere` | Done | `merge` replaces equality conditions on the same column (Rails 7+). |
+| | `where.not` (NAND: `NOT (a AND b)`), `where.missing`, `where.associated`, `or`, `and`, `merge`, `excluding`/`without`, `invert_where`, `rewhere` | Done | `merge` replaces equality conditions on the same column. |
@@ docs/data-layer.md
-| | `has_secure_password` (`password_challenge`, `authenticate_x`, `password_reset_token`), `has_secure_token` (`regenerate_x`), `generates_token_for`/`find_by_token_for`, `signed_id`/`find_signed`/`find_signed!` | Done | bcrypt digests. Tokens are signed with SECRET_KEY_BASE (Rails' MessageVerifier format is not reproduced). |
-| | `encrypts` (`deterministic:`), `encrypted_attribute?`, `ciphertext_for` | Done | AES-256-GCM with a key derived from SECRET_KEY_BASE; the stored format is Rusp's, not Rails' (`rusp1:iv.ciphertext`). |
+| | `has_secure_password` (`password_challenge`, `authenticate_x`, `password_reset_token`), `has_secure_token` (`regenerate_x`), `generates_token_for`/`find_by_token_for`, `signed_id`/`find_signed`/`find_signed!` | Done | bcrypt digests. Tokens are signed with SECRET_KEY_BASE in Rusp's own format (`Rusp::RailsCompat` adds the other token formats, see examples/campfire). |
+| | `encrypts` (`deterministic:`), `encrypted_attribute?`, `ciphertext_for` | Done | AES-256-GCM with a key derived from SECRET_KEY_BASE; the stored format is Rusp's own (`rusp1:iv.ciphertext`). |
@@ docs/data-layer.md
-| | `dependent:` `:destroy`, `:delete_all`, `:delete`, `:nullify`, `:restrict_with_error`, `:restrict_with_exception` | Done | `dependent:` runs after the model's own `before_destroy` callbacks (as Rails does with `prepend: true` on them). |
+| | `dependent:` `:destroy`, `:delete_all`, `:delete`, `:nullify`, `:restrict_with_error`, `:restrict_with_exception` | Done | `dependent:` runs after the model's own `before_destroy` callbacks (declare those with `prepend: true` to run them first). |
@@ docs/data-layer.md
-| | `accepts_nested_attributes_for` (`allow_destroy:`, `reject_if:` incl. `:all_blank`, `limit:`, `update_only:`), autosave, `validates_associated` | Done | Child errors appear as `comments.body`, as in Rails. |
+| | `accepts_nested_attributes_for` (`allow_destroy:`, `reject_if:` incl. `:all_blank`, `limit:`, `update_only:`), autosave, `validates_associated` | Done | Child errors appear as `comments.body`. |
@@ docs/data-layer.md
-| Callbacks | `before/after/around` `_validation/_save/_create/_update/_destroy`, `after_initialize`, `after_find`, `after_touch`, `after_commit` (`on:`), `after_create/update/destroy/save_commit`, `after_rollback`; symbols, blocks and lambdas; `if:`/`unless:` (symbols, lambdas, arrays), `on:`, `prepend: true`, `throw :abort`, `skip_callback` | Done | `after_commit` runs once per save (Rails runs it once per record per transaction). |
+| Callbacks | `before/after/around` `_validation/_save/_create/_update/_destroy`, `after_initialize`, `after_find`, `after_touch`, `after_commit` (`on:`), `after_create/update/destroy/save_commit`, `after_rollback`; symbols, blocks and lambdas; `if:`/`unless:` (symbols, lambdas, arrays), `on:`, `prepend: true`, `throw :abort`, `skip_callback` | Done | `after_commit` runs once per save (not once per record per transaction). |
@@ docs/data-layer.md
-| | `db:migrate` (`VERSION=`), `db:rollback` (`STEP=`), `db:migrate:redo`, `db:migrate:up/down VERSION=`, `db:migrate:status`, `db:schema:dump` (Rails' `db/schema.rb`, and `db/schema.sql`), `db:schema:load`, `db:structure:dump`, `db:seed`, `db:setup`, `db:reset`, `db:version` | Done | `db:schema:load` loads the `db/schema.rb` that was compiled into the binary (run `rusp build` after dumping). |
-| Errors | `RecordNotFound`, `RecordInvalid` (`#record`), `RecordNotSaved`, `RecordNotDestroyed`, `RecordNotUnique`, `NotNullViolation`, `InvalidForeignKey`, `CheckViolation`, `StatementInvalid`, `StaleObjectError`, `ReadOnlyRecord`, `StrictLoadingViolationError`, `AssociationTypeMismatch`, `DeleteRestrictionError`, `SoleRecordExceeded`, `UnknownAttributeError`, `NestedAttributes::TooManyRecords`, `ActiveModel::StrictValidationFailed`, `ActiveRecord::Rollback` | Done | All `ActiveRecord::*` names are constant aliases of `Rusp::*` classes. A UNIQUE violation during `save` raises `RecordNotUnique` (as in Rails). |
+| | `db:migrate` (`VERSION=`), `db:rollback` (`STEP=`), `db:migrate:redo`, `db:migrate:up/down VERSION=`, `db:migrate:status`, `db:schema:dump` (`db/schema.rb`, and `db/schema.sql`), `db:schema:load`, `db:structure:dump`, `db:seed`, `db:setup`, `db:reset`, `db:version` | Done | `db:schema:load` loads the `db/schema.rb` that was compiled into the binary (run `rusp build` after dumping). |
+| Errors | `RecordNotFound`, `RecordInvalid` (`#record`), `RecordNotSaved`, `RecordNotDestroyed`, `RecordNotUnique`, `NotNullViolation`, `InvalidForeignKey`, `CheckViolation`, `StatementInvalid`, `StaleObjectError`, `ReadOnlyRecord`, `StrictLoadingViolationError`, `AssociationTypeMismatch`, `DeleteRestrictionError`, `SoleRecordExceeded`, `UnknownAttributeError`, `NestedAttributes::TooManyRecords`, `ActiveModel::StrictValidationFailed`, `ActiveRecord::Rollback` | Done | Every `ActiveRecord::Name` constant is an alias of a `Rusp::*` class. A UNIQUE violation during `save` raises `RecordNotUnique`. |
@@ docs/data-layer.md
-| Active Support | `blank?`, `present?`, `presence`, `squish`, `5.minutes`/`1.hour`/... | Done | Loaded only when app code uses them (reopening core classes widens every dynamic call). |
+| Core extensions | `blank?`, `present?`, `presence`, `squish`, `5.minutes`/`1.hour`/... | Done | Loaded only when app code uses them (reopening core classes widens every dynamic call). |
@@ docs/data-layer.md
-## Differences from Active Record
+<a id="differences-from-active-record"></a>
+
+## Limits of the data layer
@@ docs/data-layer.md
-  to dynamic dispatch. Rails' own uses of these (attribute methods,
+  to dynamic dispatch. The model DSL's uses of these (attribute methods,
@@ docs/data-layer.md
-  `ActiveSupport::TimeWithZone`; assigning a `Time` stores it as UTC
+  as time-zone-aware Time objects; assigning a `Time` stores it as UTC
@@ docs/data-layer.md
-* **`inverse_of:` must be declared**: Active Record's automatic inverse
-  detection is not done (it would add work to every association read in
+* **`inverse_of:` must be declared**: there is no automatic inverse
+  detection (it would add work to every association read in
@@ docs/data-layer.md
-  HMAC-SHA256 keyed by SECRET_KEY_BASE): values encrypted by a Rails app
-  cannot be read, nor the other way round.
+  HMAC-SHA256 keyed by SECRET_KEY_BASE): values encrypted in another
+  format cannot be read, and other software cannot read Rusp's.
@@ docs/data-layer.md
-* **A scope body that returns `nil`** returns `nil` (Rails returns `all`).
+* **A scope body that returns `nil`** returns `nil` (not `all`).
@@ docs/deploy.md
-   `RUSP_SHUTDOWN_GRACE_MS`). WebSocket clients get Action Cable's
+   `RUSP_SHUTDOWN_GRACE_MS`). WebSocket clients get the subprotocol's
@@ docs/http-and-files.md
-## Stored files (Rusp::Storage, Active Storage style)
+## Stored files (Rusp::Storage)
@@ docs/http-and-files.md
-* Laravel-style keyed files: `Rusp::Storage.put("reports/q3.csv", csv)`,
+* Keyed files: `Rusp::Storage.put("reports/q3.csv", csv)`,
@@ docs/http-and-files.md
-Active Storage's direct uploads: on submit, `rusp-direct-upload.js`
+Direct uploads: on submit, `rusp-direct-upload.js`
@@ docs/http-and-files.md
-This is Active Storage's MirrorService, for moving between providers
+The mirror service is for moving between providers
@@ docs/http-and-files.md
-Rack middleware, Laravel's global middleware, Phoenix's endpoint plugs:
-code that sees every request before routing and every response after it
+App-wide middleware: code that sees every request before routing and every response after it
@@ docs/http-and-files.md
-Rails' semantics: the chain runs in declaration order (a parent's
+The chain runs in declaration order (a parent's
@@ docs/http-and-files.md
-  without the suffix, as Rails' `(.:format)` does) or from the Accept
+  without the suffix, as if each ended in an optional `(.:format)`) or from the Accept
@@ docs/http-and-files.md
-download holds one piece, not the file. Active Storage blob URLs go the
+download holds one piece, not the file. Stored-file (blob) downloads go the
@@ docs/http-and-files.md
-  def export                                     # Rails 7.1's send_stream
+  def export                                     # send_stream
@@ docs/http-and-files.md
-Rails runs a Live action on a thread of its own and Laravel's
-`response()->stream` holds a PHP worker; Rusp runs the action on a fiber
+Rusp runs a Live action on a fiber
@@ docs/http-and-files.md
-  `broadcast_*_to` (Turbo Streams), Action Cable's, from any worker, a job
+  `broadcast_*_to` (Turbo Streams), cable channel broadcasts, from any worker, a job
@@ docs/http-and-files.md
-  raises `Rusp::ClientDisconnected` (ActionController::Live's
-  `ClientDisconnected`), so `ensure` blocks run; an error after the head
+  raises `Rusp::ClientDisconnected` (also reachable as
+  `ActionController::Live::ClientDisconnected`), so `ensure` blocks run; an error after the head
@@ docs/http-and-files.md
-Laravel's `URL::temporarySignedRoute` and `hasValidSignature`: an
+The signature is an
@@ docs/http-and-files.md
-  audit; as in Rails): non-GET/HEAD requests need the authenticity token
+  audit): non-GET/HEAD requests need the authenticity token
@@ docs/http-and-files.md
-  trusts the browser's `Sec-Fetch-Site` header (Rails 8 / Campfire
-  style). `same-origin` passes, `cross-site` and `same-site` are refused,
+  trusts the browser's `Sec-Fetch-Site` header (Fetch Metadata).
+  `same-origin` passes, `cross-site` and `same-site` are refused,
@@ docs/http-and-files.md
-format Rails and the bcrypt gem use. It verifies `$2a$`, `$2b$` and
-`$2y$` hashes, so a database moved over from Rails keeps working. It also
+standard bcrypt format (Modular Crypt Format). It verifies `$2a$`, `$2b$` and
+`$2y$` hashes, so a database of bcrypt digests made elsewhere keeps working. It also
@@ docs/http-and-files.md
-hash takes about 0.25–0.5 s and blocks the worker it runs on, as it
-blocks a Rails thread.
+hash takes about 0.25–0.5 s and blocks the worker it runs on.
@@ docs/integrations.md
-Rusp ships it as *integrations*, the way Laravel ships separate packages:
+Rusp ships it as *integrations*, separate packages:
@@ docs/integrations.md
-What stays core, as Laravel keeps it core: authentication, SMTP, the local
+What stays core: authentication, SMTP, the local
@@ docs/native-audit.md
-**Record** (ActiveRecord agent)
+**Record** (data-layer agent)
@@ docs/plan-typed-object-model.md
-Every step keeps Active Record semantics, needs green suites and parity on
+Every step keeps the current model semantics, needs green suites and parity on
@@ docs/plan-typed-object-model.md
-straight from SQLite into the page. Rusp could do the same, keeping the Rails
+straight from SQLite into the page. Rusp could do the same, keeping the model
@@ docs/plan-typed-object-model.md
-time, as Rails' lazy relations allow, not at `to_a`. Estimated page cost:
+time, as lazy relations allow, not at `to_a`. Estimated page cost:
@@ docs/plan-typed-object-model.md
-Make database pages run close to hand-written C without changing the Rails
+Make database pages run close to hand-written C without changing the model
@@ docs/plan-typed-object-model.md
-gap is records existing at all, which Active Record semantics require (see
+gap is records existing at all, which the model semantics require (see
@@ docs/plan-typed-object-model.md
-  `5`. This is Rails' own type casting, so behaviour gets closer to Rails.
+  `5`. This is the attribute type casting the model API documents.
@@ docs/plan-typed-object-model.md
-  model (`Message::Relation`, as Rails does with `Message::ActiveRecord_Relation`)
+  model (`Message::Relation`)
@@ docs/plan-typed-object-model.md
-- **Records exist.** Active Record semantics need an object per row with
+- **Records exist.** The model semantics need an object per row with
@@ docs/plan-typed-object-model.md
-- **Behaviour changes from type casting on assignment.** This brings Rusp
-  closer to Rails, but it is still a change. It needs parity tests for every
+- **Behaviour changes from type casting on assignment.** This is
+  a change. It needs parity tests for every
@@ docs/routing.md
-`config/routes.rb` is Rails' routing DSL. It runs once at boot; the
+`config/routes.rb` holds the routing DSL. It runs once at boot; the
@@ docs/routing.md
-  cable "/cable"                                     # WebSockets (Action Cable protocol)
+  cable "/cable"                                     # WebSockets (actioncable-v1-json subprotocol)
@@ docs/routing.md
-Nested resources get Rails' helper names, the parents' singular names
+Nested resources get helper names with the parents' singular names
@@ docs/routing.md
-A segment pattern must match the whole segment (as in Rails, it is
+A segment pattern must match the whole segment (it is
@@ docs/routing.md
-Request constraints, as in Rails, with the same fall-through to the next
+Request constraints, with the same fall-through to the next
@@ docs/routing.md
-class StaffOnly < Rusp::RouteConstraint             # Rails' matches?(request) objects
+class StaffOnly < Rusp::RouteConstraint             # any object with matches?(request)
@@ docs/routing.md
-`request.subdomain` is Rails' (`"a.b"` for a.b.example.com, `""` for
+`request.subdomain` is everything left of the domain (`"a.b"` for a.b.example.com, `""` for
@@ docs/routing.md
-Rails' `(.:format)` does (see [http-and-files.md](http-and-files.md)).
+if every route ended in an optional `(.:format)` (see [http-and-files.md](http-and-files.md)).
@@ docs/security.md
-  `tmp/development_secret.txt` (mode 600), as Rails does.
+  `tmp/development_secret.txt` (mode 600).
@@ docs/security.md
-### WebSockets (Action Cable)
+### WebSockets (cable)
@@ docs/security.md
-  request (query + form or JSON body, as PHP's max_input_vars), JSON from
+  request (query + form or JSON body), JSON from
@@ docs/security.md
-`protect_from_forgery`), as in Rails, Laravel and Phoenix; APIs that
+`protect_from_forgery`); APIs that
@@ docs/security.md
-  `< > &` and U+2028/U+2029, as Rails' to_json does, so
+  `< > &` and U+2028/U+2029, so
@@ docs/security.md
-  inside the scheme are ignored, as browsers do). Rails leaves this to the
-  app; Phoenix refuses it too.
+  inside the scheme are ignored, as browsers do).
@@ docs/security.md
-  ASC/DESC and NULLS FIRST/LAST, optionally table-qualified), as Rails
-  6.1+: anything else raises `Rusp::UnknownAttributeReference`.
+  ASC/DESC and NULLS FIRST/LAST, optionally table-qualified):
+  anything else raises `Rusp::UnknownAttributeReference`.
@@ docs/security.md
-  purpose (Rails' cookie metadata). The MAC used to cover the value alone,
+  purpose (cookie metadata: the cookie's name is the purpose). The MAC used to cover the value alone,
@@ docs/security.md
-400 (as Rails), multipart headers and fields likewise, an undecodable
+400, multipart headers and fields likewise, an undecodable
@@ docs/security.md
-  cookie readers, the Action Cable scanner and unmasking; and of the
+  cookie readers, the cable message scanner and unmasking; and of the
@@ docs/security.md
-`Referrer-Policy: strict-origin-when-cross-origin` (as Rails), and, beyond
-Rails' defaults, a baseline `Content-Security-Policy: base-uri 'self';
+`Referrer-Policy: strict-origin-when-cross-origin`, and a baseline
+`Content-Security-Policy: base-uri 'self';
@@ docs/security.md
-Rails' DSL (`lib/rusp/security/csp.rb`):
+A per-app policy, as a string or through the CSP DSL (`lib/rusp/security/csp.rb`):
@@ docs/security.md
-bytes (bcrypt ignores the rest), as Rails 7.1. `Rusp::BCrypt.dummy_verify`
+bytes (bcrypt ignores the rest). `Rusp::BCrypt.dummy_verify`
@@ docs/security.md
-emails have accounts (Rails' `authenticate_by`). A digest-less account
+emails have accounts (`authenticate_by` does the same). A digest-less account
@@ docs/security.md
-| Middleware (`Rusp.use`) and `redirect("/new/%{id}")` | Hooks run before the router and CSRF, like Rack middleware; their exceptions are 500s without details outside development, and their headers go through the same CR/LF/NUL filter as all headers. `%{}` values are percent-encoded (`/`, `#`, `?`, CR, LF included), so they cannot change the host or split headers. **Fixed (all redirects):** `redirect_to`'s same-host check accepted `/\t/evil.com`, which browsers read as `//evil.com` (they delete TAB/CR/LF inside URLs); control characters now make a URL foreign. |
+| Middleware (`Rusp.use`) and `redirect("/new/%{id}")` | Hooks run before the router and CSRF, for every request; their exceptions are 500s without details outside development, and their headers go through the same CR/LF/NUL filter as all headers. `%{}` values are percent-encoded (`/`, `#`, `?`, CR, LF included), so they cannot change the host or split headers. **Fixed (all redirects):** `redirect_to`'s same-host check accepted `/\t/evil.com`, which browsers read as `//evil.com` (they delete TAB/CR/LF inside URLs); control characters now make a URL foreign. |
@@ docs/security.md
-Lower-risk notes: sign-in is limited per IP (10 per 3 minutes) as in
-Rails 8, not per account (Laravel's `email|ip` key); the OAuth start is a
-GET link (OmniAuth requires POST since CVE-2015-9284, Socialite does not),
+Lower-risk notes: sign-in is limited per IP (10 per 3 minutes), not per
+account or per email-and-IP pair; the OAuth start is a
+GET link (not a POST, the CVE-2015-9284 mitigation some OAuth clients apply),
@@ docs/telemetry-and-dashboard.md
-Rusp has Phoenix-style telemetry (events, handlers, `Telemetry.Metrics`
-metric definitions), request tracing with W3C `traceparent`, a
-LiveDashboard-style operations dashboard at `/rusp/dashboard`, and a
-Horizon / Oban Web-style job monitor, all built in: no gem, no agent, no
+Rusp has telemetry (events, handlers, metric definitions in
+`config/telemetry.rb`), request tracing with W3C `traceparent`, an
+operations dashboard at `/rusp/dashboard`, and a
+job monitor, all built in: no package, no agent, no
@@ docs/tooling.md
-  test "fixtures are loaded" do        # Rails' declarative form works too
+  test "fixtures are loaded" do        # the declarative form works too
@@ docs/tooling.md
-  (Rails' default) is not used because SQLite cannot nest `BEGIN`, and the
+  is not used because SQLite cannot nest `BEGIN`, and the
@@ docs/tooling.md
-| `rusp generate resource Product name:string` | Rails' resource: model, migration, empty controller, `resources` route |
+| `rusp generate resource Product name:string` | model, migration, empty controller, `resources` route |
@@ docs/tooling.md
-Rails' console, tinker or iex need code evaluated at run time, which the
+A console that evaluates arbitrary code needs code evaluated at run time, which the
@@ docs/tooling.md
-  transactions become savepoints), rolled back on exit, as in Rails.
+  transactions become savepoints), rolled back on exit.
@@ docs/tooling.md
-   UTF-8, random Action Cable commands) against examples/chat. It fails if
+   UTF-8, random cable commands) against examples/chat. It fails if
@@ docs/tooling.md
-the layout Rails uses and the one earlier OpenSSL-based Rusp versions
+the layout earlier OpenSSL-based Rusp versions
@@ docs/views-and-frontend.md
-Rusp's view layer follows Action View (templates, partials, helpers,
-forms), Blade (components with slots), Hotwire (Turbo Streams and Frames)
-and Phoenix LiveView (server-rendered reactive components over a
+Rusp's view layer has templates, partials, helpers and forms, components
+with slots, Turbo Streams and Frames, and live components
+(server-rendered reactive components over a
@@ docs/views-and-frontend.md
-* strict locals (Rails 7.1) declare required keys and defaults:
+* strict locals declare required keys and defaults:
@@ docs/views-and-frontend.md
-Class components (ViewComponent style) keep their state in instance
+Class components keep their state in instance
@@ docs/views-and-frontend.md
-Action Text's everyday use, without its separate table: `has_rich_text`
+Rich text, stored in the model's own column: `has_rich_text`
@@ docs/views-and-frontend.md
-assignment (Rails' `sanitize` defaults: no scripts, event handlers or
+assignment (`sanitize` defaults: no scripts, event handlers or
@@ docs/views-and-frontend.md
-I18n.t / I18n.l / I18n.locale / I18n.default_locale = "fr"      # Rails-style entry points
+I18n.t / I18n.l / I18n.locale / I18n.default_locale = "fr"      # top-level I18n entry points
@@ docs/views-and-frontend.md
-## Hotwire: Turbo Streams and Frames
+## Turbo Streams and Frames
@@ docs/views-and-frontend.md
-Broadcasting over Rusp's Action Cable (needs `cable "/cable"` in the routes):
+Broadcasting over Rusp's cable WebSockets (needs `cable "/cable"` in the routes):
@@ docs/views-and-frontend.md
-**`render turbo_stream:`** — the Rails spelling needs one branch in
+**`render turbo_stream:`** — this spelling needs one branch in
@@ docs/views-and-frontend.md
-## Live components (LiveView)
+## Live components (Rusp::Live)
@@ docs/views-and-frontend.md
-   Action Cable WebSocket. The worker holding the socket mounts the
+   cable WebSocket. The worker holding the socket mounts the
@@ docs/views-and-frontend.md
-when changed, morphed by the client" rather than Phoenix's static/dynamic
-split; `every` timers run in the browser; `push_patch` does not call a
+when changed, morphed by the client", with no split into static and dynamic
+parts; `every` timers run in the browser; `push_patch` does not call a
@@ docs/views-and-frontend.md
-Action Mailer's `delivery_method` with the provider gems. Those five are
+Amazon SES, Postmark, Resend, SendGrid or Mailgun. Those five are
@@ docs/views-and-frontend.md
-### Inbound email (Action Mailbox)
+### Inbound email (mailboxes)
@@ docs/views-and-frontend.md
-Mail arrives through the relay ingress, as Rails' `relay` does: your MTA
+Mail arrives through the relay ingress: your MTA
@@ docs/views-and-frontend.md
-Provider webhooks, Rails' other ingresses (`Rusp.mailbox_ingress` in
+Provider webhooks are the other ingresses (`Rusp.mailbox_ingress` in
@@ docs/views-and-frontend.md
-  compared in constant time, with a timestamp within 2 minutes (Rails'
-  window); otherwise 401. A token is accepted once: the same token again
+  compared in constant time, with a timestamp within 2 minutes;
+  otherwise 401. A token is accepted once: the same token again
@@ docs/views-and-frontend.md
-  sign inbound webhooks, so as in Rails the webhook URL carries HTTP Basic
+  sign inbound webhooks, so the webhook URL carries HTTP Basic
@@ docs/views-and-frontend.md
-Rails 8's default, importmap-rails, with no Node and no bundler: the
+JavaScript with no Node and no bundler: the
@@ docs/views-and-frontend.md
-Bundling (one file from many, TypeScript, JSX) is not built in, as it is
-not in Rails 8: run esbuild or Bun yourself into `public/` or
+Bundling (one file from many, TypeScript, JSX) is not built in:
+run esbuild or Bun yourself into `public/` or
@@ examples/adapters/app/helpers/adapter_checks.rb
-# PostgreSQL and MySQL: plain Rails model code, the same on every adapter.
+# PostgreSQL and MySQL: plain model code, the same on every adapter.
@@ examples/adapters/config/database.yml
-# Rails' format. RUSP_ENV picks the entry (development by default);
+# One entry per environment. RUSP_ENV picks the entry (development by default);
@@ examples/blog/app.rb
-# A small JSON + HTML blog API showing the Rails-style surface of Rusp.
+# A small JSON + HTML blog API showing the controller, model and view surface of Rusp.
@@ examples/blog/app.rb
-# Signed URLs (Laravel's signed routes).
+# Signed URLs: links that carry a signature and an optional expiry.
@@ examples/campfire/README.md
-database, files and sessions as the Rails app and Basecamp's ports:
+database, files and sessions as the original Campfire app and Basecamp's ports:
@@ examples/campfire/README.md
-  carries Rails' version numbers, so either app opens the other's database.
-  `CAMPFIRE_STORAGE_PATH` (default `storage`) holds `db/production.sqlite3` and Active
-  Storage's Disk files in `files/`.
+  carries the original app's schema version numbers, so either app opens the other's database.
+  `CAMPFIRE_STORAGE_PATH` (default `storage`) holds `db/production.sqlite3` and the
+  blob files (one per `active_storage_blobs` row) in `files/`.
@@ examples/campfire/README.md
-  GlobalIDs and Turbo stream names Rails' own, so a `session_token` cookie, avatar URL,
-  transfer link or mention made by the Rails app works here and back (same
+  GlobalIDs and Turbo stream names in the original app's formats, so a `session_token` cookie,
+  avatar URL, transfer link or mention made by the original app works here and back (same
@@ examples/campfire/README.md
-- **Frontend**: the Rails app's (Turbo, Stimulus, Lexxy, Action Cable client), see
+- **Frontend**: the original app's (Turbo, Stimulus, Lexxy, WebSocket client), see
@@ examples/campfire/app/channels/application_connection.rb
-# ApplicationCable::Connection: the session_token cookie (Rails-signed)
+# ApplicationCable::Connection: the session_token cookie (signed in the original app's cookie format)
@@ examples/campfire/app/controllers/application_controller.rb
-# Fetch Metadata (Sec-Fetch-Site / Origin), not tokens, as in the Rails app.
+# Fetch Metadata (Sec-Fetch-Site / Origin), not tokens, as in the original app.
@@ examples/campfire/app/controllers/files_controller.rb
-# Active Storage blobs (Rails serves them under /rails/active_storage): the
+# Uploaded blobs (the original app serves them under /rails/active_storage): the
@@ examples/campfire/app/controllers/health_controller.rb
-# Rails' /up (Rails::HealthController).
+# GET /up: a green page while the app is running.
@@ examples/campfire/app/helpers/application_helpers.rb
-  # <turbo-cable-stream-source> for a stream name (turbo_stream_from), signed as turbo-rails signs it.
+  # <turbo-cable-stream-source> for a stream name (turbo_stream_from), signed in the original app's stream-name format.
@@ examples/campfire/app/helpers/messages_helpers.rb
-    # keyed as Rails' `cache [ message, "presentation-v3" ]`: the message and its updated_at
+    # keyed as the original app's `cache [ message, "presentation-v3" ]`: the message and its updated_at
@@ examples/campfire/app/helpers/messages_helpers.rb
-  # /rails/active_storage/blobs/redirect/... in Rails; here the blob by id and key.
+  # /rails/active_storage/blobs/redirect/... in the original app; here the blob by id and key.
@@ examples/campfire/app/models/active_storage_blob.rb
-# Active Storage's tables, read and written as Rails does: blobs, attachments
+# The active_storage_* tables, read and written as the original app does: blobs, attachments
@@ examples/campfire/app/models/avatar_uploads.rb
-# An uploaded avatar or logo: stored as an Active Storage blob (Disk service)
-# and attached as Rails would; served as uploaded (Rails serves a processed
+# An uploaded avatar or logo: stored as an active_storage_blobs row (Disk layout)
+# and attached as the original app does; served as uploaded (the original app serves a processed
@@ examples/campfire/app/models/boost.rb
-  # Rails' `content.all_emoji?` (lib/rails_ext/string.rb): no letters, digits or punctuation.
+  # The original app's `content.all_emoji?` (lib/rails_ext/string.rb): no letters, digits or punctuation.
@@ examples/campfire/app/models/clock.rb
-# Times as Rails stores them in SQLite ("2026-03-02 15:40:00.123456", UTC)
+# Times as the original app stores them in SQLite ("2026-03-02 15:40:00.123456", UTC)
@@ examples/campfire/app/models/message.rb
-  # dom_id(message) is message_<client_message_id>, as Rails' to_key makes it.
+  # dom_id(message) is message_<client_message_id>, as the original app's to_key makes it.
@@ examples/campfire/app/models/message.rb
-  # The users mentioned in the body (Action Text attachments of mentions).
+  # The users mentioned in the body (the rich text's mention attachments).
@@ examples/campfire/app/models/message_broadcasts.rb
-# (Turbo Streams over Action Cable), unread notices to its members, bot
+# (Turbo Streams over the cable WebSocket), unread notices to its members, bot
@@ examples/campfire/app/models/plain_text.rb
-# Action Text's to_plain_text, closely enough for search: block elements end
+# A rich-text body as plain text, closely enough for search: block elements end
@@ examples/campfire/app/models/rich_text.rb
-# Action Text's table: a message's body is the row (record_type "Message",
+# The action_text_rich_texts table: a message's body is the row (record_type "Message",
@@ examples/campfire/app/models/rich_text_renderer.rb
-# Action Text attachments become their partials (a mention's avatar and name,
+# Rich-text attachments become their partials (a mention's avatar and name,
@@ examples/campfire/app/models/rich_text_renderer.rb
-# become links (auto_link, target _blank), all inside Action Text's
+# become links (auto_link, target _blank), all inside the rich-text
@@ examples/campfire/app/models/rich_text_renderer.rb
-  # Rails' auto_link on a text run: http(s) URLs become links (target _blank).
+  # auto_link on a text run: http(s) URLs become links (target _blank).
@@ examples/campfire/app/models/session.rb
-# A signed-in browser: the session_token cookie (signed as Rails signs it)
+# A signed-in browser: the session_token cookie (signed in the original app's cookie format)
@@ examples/campfire/app/models/session.rb
-  # Rails' has_secure_token: 24 base58 characters.
+  # A secure token: 24 base58 characters.
@@ examples/campfire/app/models/storage.rb
-# with the database in db/ and Active Storage's Disk service in files/, as
-# the Rails app and the ports lay them out.
+# with the database in db/ and the blob files in files/, as
+# the original app and the ports lay them out.
@@ examples/campfire/app/models/unfurl.rb
-# Rails app has (RestrictedHTTP::PrivateNetworkGuard); answers nil (no preview).
+# original app has (RestrictedHTTP::PrivateNetworkGuard); answers nil (no preview).
@@ examples/campfire/app/models/user.rb
-  # ---- mentions (Action Text attachables) ------------------------------------------
+  # ---- mentions (rich-text attachables) --------------------------------------------
@@ examples/campfire/config/app.rb
-# Campfire on Rusp: Rails' data and tokens (Rusp::RailsCompat), storage where
-# the Rails app and its ports keep it: CAMPFIRE_STORAGE_PATH (default
-# "storage") with the database in db/ and Active Storage files in files/.
+# Campfire on Rusp: the original app's data and tokens (Rusp::RailsCompat), storage where
+# the original app and its ports keep it: CAMPFIRE_STORAGE_PATH (default
+# "storage") with the database in db/ and the blob files in files/.
@@ examples/campfire/config/app.rb
-# (config/initializers/turbo_streams_authorization.rb in the Rails app).
+# (config/initializers/turbo_streams_authorization.rb in the original app).
@@ examples/campfire/config/routes.rb
-  # Active Storage files (Rails: /rails/active_storage/...)
+  # Uploaded files (the original app: /rails/active_storage/...)
@@ examples/campfire/db/migrate/20251212154340_create_campfire.rb
-# table for table and column for column, so this app and the Rails app (and
-# its ports) open each other's databases. The version is Rails' latest: on a
-# Rails-made database this migration is already "run"; on a fresh one it
-# creates everything and records every Rails version, so Rails sees it as
+# table for table and column for column, so this app and the original app (and
+# its ports) open each other's databases. The version is the original app's latest: on a
+# database the original app made, this migration is already "run"; on a fresh one it
+# creates everything and records every one of its versions, so the original app sees it as
@@ examples/campfire/frontend/README.md
-Turbo, Lexxy and Action Cable client, as `rails assets:precompile` (Propshaft + importmap) lays them
+Turbo, Lexxy and WebSocket client, as the original app's precompiled assets (with its importmap) lay them
@@ examples/campfire/script/build_assets.rb
-# as `rails assets:precompile` (Propshaft + importmap) lays it out, and writes
+# as the original app's precompiled assets (with its importmap) lay it out, and writes
@@ examples/chat/public/index.html
-// The Action Cable protocol, by hand: about 30 lines (or use @rails/actioncable).
+// The actioncable-v1-json subprotocol, by hand: about 30 lines.
@@ examples/files/app/controllers/header_only_controller.rb
-# tokens in forms (Rails 8 / Campfire style).
+# tokens in forms.
@@ examples/files/app/controllers/streams_controller.rb
-  # Rails 7.1's send_stream.
+  # send_stream: a download written in chunks.
@@ examples/library/app/controllers/validations_controller.rb
-# POST /validate: Rusp::Validator on raw params, Laravel style.
+# POST /validate: Rusp::Validator on raw params.
@@ examples/multidb/app/controllers/dogs_controller.rb
-  # written meanwhile goes to the primary, outside it (as in Rails).
+  # written meanwhile goes to the primary, outside it.
@@ examples/multidb/config/app.rb
-# 2 seconds (Rails' automatic role switching).
+# 2 seconds (automatic role switching).
@@ examples/multidb/config/database.yml
-# Two databases, a replica of the primary and a shard of it (Rails' three-tier form).
+# Two databases, a replica of the primary and a shard of it (the three-tier form).
@@ examples/page/config/app.rb
-# (Rails' escape_html_entities_in_json), so this API turns that off.
+# (Rusp::JSON.escape_html_entities), so this API turns that off.
@@ examples/parity/app/controllers/checks_controller.rb
-# GET /checks/:name runs one Active Record parity scenario
+# GET /checks/:name runs one data-layer parity scenario
@@ examples/parity/app/helpers/parity_checks.rb
-# Active Record parity scenarios: each is Rails code as a Rails developer
-# writes it, returning what it observed. GET /checks/:name renders one as
+# Data-layer parity scenarios: each is ordinary model code as an app
+# developer writes it, returning what it observed. GET /checks/:name renders one as
@@ examples/services/config/app.rb
-# Inbound email (Action Mailbox): POST /rusp/mailbox/relay with the raw message.
+# Inbound email (Rusp::Mailbox): POST /rusp/mailbox/relay with the raw message.
@@ examples/ui/app/components/card_component.rb
-# A Blade/ViewComponent-style component: Ruby class + template next to it.
+# A class component: Ruby class + template next to it.
@@ examples/ui/app/models/message.rb
-  # Turbo Streams over Action Cable to every page showing turbo_stream_from "messages"
+  # Turbo Streams over the cable WebSocket to every page showing turbo_stream_from "messages"
@@ examples/ui/config/importmap.rb
-# JavaScript as ES modules through an import map (Rails 8's default).
+# JavaScript as ES modules through an import map.
@@ lib/rusp.rb
-# Rusp: a Rails-flavoured web framework that Spinel compiles to one
+# Rusp: a full-stack Ruby web framework that Spinel compiles to one
@@ lib/rusp/admin/admin.rb
-# Rusp::Admin -- a built-in admin panel (Filament / Nova / ActiveAdmin
-# style): resource tables with search, filters, scopes, sorting,
+# Rusp::Admin -- a built-in admin panel: resource tables with search, filters, scopes, sorting,
@@ lib/rusp/admin/admin.rb
-    # The policy query for an admin action (Pundit names).
+    # The policy query for an admin action (index?, show?, create?, ...).
@@ lib/rusp/admin/controller.rb
-      # The resource's `actions` list, the model's policy (Pundit names:
+      # The resource's `actions` list, the model's policy (the queries
@@ lib/rusp/assets/rusp.js
- * Speaks the Action Cable protocol on <meta name="action-cable-url"> or /cable. */
+ * Speaks the actioncable-v1-json subprotocol on <meta name="action-cable-url"> or /cable. */
@@ lib/rusp/auth/oauth.rb
-# Rusp::OAuth -- "Sign in with GitHub / Google / GitLab / ..." (Laravel
-# Socialite, OmniAuth): the OAuth 2.0 authorization-code flow with PKCE
+# Rusp::OAuth -- "Sign in with GitHub / Google / GitLab / ...": the OAuth 2.0 authorization-code flow with PKCE
@@ lib/rusp/cable/adapters.rb
-# the other servers. The database adapter (Solid Cable style,
-# rusp/cable/database_adapter) is core; others are integrations (Redis)
+# the other servers. The database adapter
+# (rusp/cable/database_adapter) is core; others are integrations (Redis)
@@ lib/rusp/cable/cable.rb
-# Rusp::Cable -- WebSockets (RFC 6455) speaking the Action Cable protocol,
-# so any frontend can use the stock `@rails/actioncable` client (or ~40
-# lines of plain JS), whatever framework it is built with.
+# Rusp::Cable -- WebSockets (RFC 6455) speaking the actioncable-v1-json
+# subprotocol, so any frontend can use a stock client of that subprotocol
+# (or ~40 lines of plain JS), whatever it is built with.
@@ lib/rusp/cable/cable.rb
-    # The JSON envelope Action Cable clients expect for a broadcast.
+    # The JSON envelope cable clients expect for a broadcast.
@@ lib/rusp/cable/cable.rb
-      # client that caused it hears its own answer first, as with Rails.
+      # client that caused it hears its own answer first.
@@ lib/rusp/cable/cable.rb
-      /* ---- the Action Cable scanner, in C (Rusp::CableScanner#message) ----
+      /* ---- the cable message scanner, in C (Rusp::CableScanner#message) ----
@@ lib/rusp/cable/cable.rb
-  # The Action Cable fast path: a small scanner over the unmasked frame in
+  # The cable fast path: a small scanner over the unmasked frame in
@@ lib/rusp/cable/database_adapter.rb
-# Broadcasts across machines through the app's database (Rails 8's Solid
-# Cable).
+# Broadcasts across machines through the app's database.
@@ lib/rusp/cable/presence.rb
-# Presence (Phoenix Presence): who is connected to a stream, consistent
+# Presence: who is connected to a stream, consistent
@@ lib/rusp/cable/presence.rb
-    # leaves the old metas and joins the new one (as Phoenix does).
+    # leaves the old metas and joins the new one.
@@ lib/rusp/controller/api.rb
-# needs from the backend, Laravel-style.
+# needs from the backend.
@@ lib/rusp/controller/api.rb
-# Token authentication (Sanctum-style personal access tokens) is in
+# Token authentication (personal access tokens) is in
@@ lib/rusp/controller/api.rb
-    # Laravel's throttle: at most `to` requests per `within` seconds per
+    # Throttling: at most `to` requests per `within` seconds per
@@ lib/rusp/controller/api.rb
-# Rails' names for the controller base class, so
+# Alias names for the controller base class, so
@@ lib/rusp/controller/app.rb
-    # Host authorization (Rails' config.hosts): with RUSP_HOSTS (or
+    # Host authorization: with RUSP_HOSTS (or
@@ lib/rusp/controller/app.rb
-        # Only public methods are actions, as in Rails: a private callback
+        # Only public methods are actions: a private callback
@@ lib/rusp/controller/app.rb
-        # Later declarations win, as in Rails; a subclass body runs after its
+        # Later declarations win; a subclass body runs after its
@@ lib/rusp/controller/app.rb
-        # "/posts/1.json": route without the format suffix, as Rails'
-        # "(.:format)" does, and remember the format for respond_to.
+        # "/posts/1.json": route without the format suffix (an implicit
+        # "(.:format)"), and remember the format for respond_to.
@@ lib/rusp/controller/controller.rb
-    # yields; one that does not yield halts the request, as in Rails.
+    # yields; one that does not yield halts the request.
@@ lib/rusp/controller/controller.rb
-    # header, the Origin header must match the Host) -- no tokens in forms,
-    # as in Rails 8 and Campfire;
+    # header, the Origin header must match the Host) -- no tokens in forms;
@@ lib/rusp/controller/controller.rb
-      # Implicit render, as in Rails: posts#index renders posts/index.
+      # Implicit render: posts#index renders posts/index.
@@ lib/rusp/controller/controller.rb
-    # position i, in declaration order (Rails' semantics): a before
+    # position i, in declaration order: a before
@@ lib/rusp/controller/controller.rb
-    # implicit render happens inside the arounds, as in Rails. False when
+    # implicit render happens inside the arounds. False when
@@ lib/rusp/controller/middleware.rb
-# App-wide middleware (Rack middleware, Laravel's global middleware,
-# Phoenix's endpoint plugs): code that sees every request before routing
+# App-wide middleware: code that sees every request before routing
@@ lib/rusp/controller/policy.rb
-# Authorization: policies and gates (Pundit, Laravel policies and gates).
+# Authorization: policies and gates.
@@ lib/rusp/controller/policy.rb
-  # map like Pundit's (new -> new?, which defaults to create?).
+  # map by convention (new -> new?, which defaults to create?).
@@ lib/rusp/controller/resource.rb
-# API resources (Laravel's JsonResource, Rails' serializers): the JSON shape
+# API resources: the JSON shape
@@ lib/rusp/controller/signed_urls.rb
-# Signed URLs (Laravel's URL::signedRoute / temporarySignedRoute): a link
+# Signed URLs: a link
@@ lib/rusp/controller/signed_urls.rb
-# app's names), as Laravel's `absolute: false`.
+# app's names).
@@ lib/rusp/controller/streaming.rb
-#     def export                                 # Rails 7.1's send_stream
+#     def export                                 # send_stream
@@ lib/rusp/controller/streaming.rb
-# Rails runs a Live action on a thread of its own; Rusp runs it on a fiber
+# A Live action runs on a fiber
@@ lib/rusp/controller/streaming.rb
-# raises Rusp::ClientDisconnected (ensure blocks run), as Rails' does.
+# raises Rusp::ClientDisconnected (ensure blocks run).
@@ lib/rusp/controller/streaming.rb
-    # broadcasts, Action Cable's) are queued for `receive`.
+    # broadcasts, cable broadcasts) are queued for `receive`.
@@ lib/rusp/controller/streaming.rb
-      if ct # Rails' `response.headers["Content-Type"] = ...`
+      if ct # set as `response.headers["Content-Type"] = ...`
@@ lib/rusp/controller/tokens.rb
-# Personal access tokens for API clients, in the manner of Laravel
-# Sanctum: the plain token is shown once ("<id>|<secret>"); only its
+# Personal access tokens for API clients: the plain token is shown
+# once ("<id>|<secret>"); only its
@@ lib/rusp/controller/uploads.rb
-          # it is served back as Content-Type (Active Storage), so CR/LF
+          # it is served back as Content-Type (attachments), so CR/LF
@@ lib/rusp/controller/web.rb
-    # /([a-z\d])([A-Z])/ of ActiveSupport, as one byte scan), "::" -> "/".
+    # /([a-z\d])([A-Z])/, as one byte scan), "::" -> "/".
@@ lib/rusp/controller/web.rb
-  # tmp/development_secret.txt (as Rails does), and every other environment
+  # tmp/development_secret.txt, and every other environment
@@ lib/rusp/controller/web.rb
-    # secret for this purpose and the cookie's name bound into the MAC (as
-    # Rails' cookie metadata): a value signed for one cookie -- perhaps one
+    # secret for this purpose and the cookie's name bound into the MAC
+    # (cookie metadata): a value signed for one cookie -- perhaps one
@@ lib/rusp/crypto/bcrypt.rb
-# the format of Rails' has_secure_password and of the bcrypt gem:
+# in the format has_secure_password stores and the bcrypt gem reads:
@@ lib/rusp/crypto/bcrypt.rb
-    # The cost of new hashes: RUSP_BCRYPT_COST, default 12 (as Rails).
+    # The cost of new hashes: RUSP_BCRYPT_COST, default 12.
@@ lib/rusp/crypto/bcrypt.rb
-    # emails have accounts (Rails' authenticate_by does the same).
+    # emails have accounts (authenticate_by does the same).
@@ lib/rusp/crypto/credentials.rb
-# Encrypted credentials, as in Rails:
+# Encrypted credentials:
@@ lib/rusp/crypto/credentials.rb
-# base64(ciphertext)--base64(iv)--base64(auth tag), the same layout Rails
-# uses, and the one earlier (OpenSSL-based) Rusp versions wrote, so
+# base64(ciphertext)--base64(iv)--base64(auth tag), the layout
+# credentials.yml.enc files commonly use, and the one earlier (OpenSSL-based) Rusp versions wrote, so
@@ lib/rusp/integrations/mail_api/mail_api.rb
-# Mail delivery through a provider's HTTP API (Action Mailer's
-# delivery_method with the postmark-rails / resend / sendgrid /
-# mailgun / aws-sdk-sesv2 gems), over Rusp::HTTP and Rusp's own TLS:
+# Mail delivery through a provider's HTTP API (Postmark, Resend,
+# SendGrid, Mailgun, Amazon SES v2), over Rusp::HTTP and Rusp's own TLS:
@@ lib/rusp/integrations/mail_mailgun/README.md
-Mailgun as a mail delivery method (Action Mailer's `delivery_method`).
+Mailgun as a mail delivery method (`Rusp.mail_delivery`).
@@ lib/rusp/integrations/mail_mailgun/ingress.rb
-# Action Mailbox's Mailgun ingress: Mailgun's "store and notify" / forward
+# The Mailgun mailbox ingress: Mailgun's "store and notify" / forward
@@ lib/rusp/integrations/mail_mailgun/ingress.rb
-# now (Rails' window). A token already seen (Mailgun sends a fresh one
+# now. A token already seen (Mailgun sends a fresh one
@@ lib/rusp/integrations/mail_mailgun/ingress.rb
-    # Mailgun's webhook signature (and Rails' 2-minute freshness window).
+    # Mailgun's webhook signature (and a 2-minute freshness window).
@@ lib/rusp/integrations/mail_mailgun/integration.rusp
-# Action Mailbox-style mailboxes (Rusp.mailbox_ingress :mailgun).
+# Rusp's mailboxes (Rusp.mailbox_ingress :mailgun).
@@ lib/rusp/integrations/mail_postmark/README.md
-Postmark as a mail delivery method (Action Mailer's `delivery_method`).
+Postmark as a mail delivery method (`Rusp.mail_delivery`).
@@ lib/rusp/integrations/mail_postmark/ingress.rb
-# Action Mailbox's Postmark ingress: Postmark's inbound webhook POSTs JSON
+# The Postmark mailbox ingress: Postmark's inbound webhook POSTs JSON
@@ lib/rusp/integrations/mail_postmark/ingress.rb
-# does not sign inbound webhooks; as in Rails, the URL carries HTTP Basic
+# does not sign inbound webhooks, so the URL carries HTTP Basic
@@ lib/rusp/integrations/mail_postmark/integration.rusp
-# Action Mailbox-style mailboxes (Rusp.mailbox_ingress :postmark).
+# Rusp's mailboxes (Rusp.mailbox_ingress :postmark).
@@ lib/rusp/integrations/mail_resend/README.md
-Resend as a mail delivery method (Action Mailer's `delivery_method`).
+Resend as a mail delivery method (`Rusp.mail_delivery`).
@@ lib/rusp/integrations/mail_sendgrid/README.md
-SendGrid as a mail delivery method (Action Mailer's `delivery_method`).
+SendGrid as a mail delivery method (`Rusp.mail_delivery`).
@@ lib/rusp/integrations/mail_sendgrid/ingress.rb
-# Action Mailbox's SendGrid ingress: Inbound Parse, with "POST the raw,
+# The SendGrid mailbox ingress: Inbound Parse, with "POST the raw,
@@ lib/rusp/integrations/mail_sendgrid/ingress.rb
-# field is the message, to /rusp/mailbox/sendgrid/inbound_emails. As in
-# Rails, the URL carries HTTP Basic credentials
+# field is the message, to /rusp/mailbox/sendgrid/inbound_emails. The
+# URL carries HTTP Basic credentials
@@ lib/rusp/integrations/mail_sendgrid/integration.rusp
-# Action Mailbox-style mailboxes (Rusp.mailbox_ingress :sendgrid).
+# Rusp's mailboxes (Rusp.mailbox_ingress :sendgrid).
@@ lib/rusp/integrations/mail_ses/README.md
-Amazon SES (API v2, SigV4) as a mail delivery method (Action Mailer's `delivery_method`).
+Amazon SES (API v2, SigV4) as a mail delivery method (`Rusp.mail_delivery`).
@@ lib/rusp/integrations/redis/cable.rb
-# Broadcasts across machines through Redis pub/sub (Rails' redis cable
-# adapter).
+# Broadcasts across machines through Redis pub/sub.
@@ lib/rusp/integrations/redis/cable.rb
-# Delivery is at most once, as with Rails' adapter: a broadcast made while
+# Delivery is at most once: a broadcast made while
@@ lib/rusp/integrations/redis/cache.rb
-# A cache shared by every process of every server, in Redis (Rails'
-# RedisCacheStore).
+# A cache shared by every process of every server, in Redis.
@@ lib/rusp/integrations/redis/cache.rb
-# Failures: like Rails' Redis store, reads and writes fail soft -- a Redis
+# Failures: reads and writes fail soft -- a Redis
@@ lib/rusp/integrations/redis/jobs.rb
-# The job queue in Redis (Sidekiq-style), instead of the app's database.
+# The job queue in Redis, instead of the app's database.
@@ lib/rusp/integrations/redis/rate_limit.rb
-# fails open (every request let through, as Rails' rate_limit does when its
-# cache store is down) nor closed (every request refused, which would turn
+# fails open (every request let through while the shared store is
+# down) nor closed (every request refused, which would turn
@@ lib/rusp/integrations/redis/redis.rb
-# Redis Action Cable adapter, the Redis job queue and the shared rate
+# Redis cable adapter, the Redis job queue and the shared rate
@@ lib/rusp/jobs/batch.rb
-# Job batches (Laravel's Bus::batch, Sidekiq Pro batches):
+# Job batches: jobs dispatched together, with callbacks on the outcome:
@@ lib/rusp/jobs/batch.rb
-#             .on_success(ImportDoneJob)    # every job succeeded            (Laravel's then)
+#             .on_success(ImportDoneJob)    # every job succeeded            (then)
@@ lib/rusp/jobs/chain.rb
-# Job chains (Laravel's Bus::chain): jobs that run one after another, each
+# Job chains: jobs that run one after another, each
@@ lib/rusp/jobs/chain.rb
-#             .on_failure(PodcastFailedJob)   # a job failed for good: the rest never runs (Laravel's catch)
+#             .on_failure(PodcastFailedJob)   # a job failed for good: the rest never runs (catch)
@@ lib/rusp/jobs/jobs.rb
-# Background jobs, durable in SQLite (like Rails' Solid Queue).
+# Background jobs, durable in SQLite.
@@ lib/rusp/jobs/jobs.rb
-  WAIT_POLYNOMIAL = -1  # attempts**4 + 2 seconds (Rails' :polynomially_longer)
+  WAIT_POLYNOMIAL = -1  # attempts**4 + 2 seconds (wait: :polynomially_longer)
@@ lib/rusp/jobs/jobs.rb
-    # one is waiting or running, for at most `seconds` (Laravel's
-    # ShouldBeUnique). perform_later answers 0 for a dropped duplicate.
+    # one is waiting or running, for at most `seconds`.
+    # perform_later answers 0 for a dropped duplicate.
@@ lib/rusp/jobs/scheduler.rb
-# The task scheduler (Laravel's scheduler, cron), run by the job runner.
+# The task scheduler (cron-like schedules), run by the job runner.
@@ lib/rusp/mailer/mailbox.rb
-# Inbound email (Rails' Action Mailbox).
+# Inbound email: received messages routed to mailbox classes.
@@ lib/rusp/mailer/mailbox.rb
-# RUSP_MAILBOX_PASSWORD (Rails' relay ingress and its password). The
+# RUSP_MAILBOX_PASSWORD. The
@@ lib/rusp/mailer/mailbox.rb
-    # HTTP Basic `actionmailbox` / RUSP_MAILBOX_PASSWORD (Rails' ingress
+    # HTTP Basic `actionmailbox` / RUSP_MAILBOX_PASSWORD (the ingress
@@ lib/rusp/mailer/mailer.rb
-# when the server offers it, as Rails' enable_starttls_auto), "starttls"
+# when the server offers it), "starttls"
@@ lib/rusp/mailer/mailer.rb
-  # A way to deliver mail (Action Mailer's delivery_method). log, file,
+  # A way to deliver mail (the app's mail delivery method). log, file,
@@ lib/rusp/net/http_client.rb
-# Rusp::HTTP -- an outbound HTTP/1.1 client (Laravel's Http facade, Ruby's
-# Net::HTTP made small), for webhooks, push services and APIs.
+# Rusp::HTTP -- a small outbound HTTP/1.1 client, for webhooks, push services and APIs.
@@ lib/rusp/record/active_record.rb
-# Active Record's names for Rusp's classes, so Rails code reads as it
-# was written: `class ApplicationRecord < ActiveRecord::Base`,
+# Alternative constant names for Rusp's classes, so model code can say
+# `class ApplicationRecord < ActiveRecord::Base`,
@@ lib/rusp/record/adapters/adapter.rb
-    # adapter://user:password@host:port/database?key=value, as Rails reads
+    # adapter://user:password@host:port/database?key=value, the form of
@@ lib/rusp/record/adapters/adapter.rb
-    # The type of a references column (bigint, as Rails).
+    # The type of a references column (bigint).
@@ lib/rusp/record/adapters/adapter.rb
-    # A migration column type as PostgreSQL's or MySQL's (Rails' choices).
+    # A migration column type as PostgreSQL's or MySQL's.
@@ lib/rusp/record/adapters/mysql.rb
-# * ERR packets -> Active Record's error classes by error number.
+# * ERR packets -> Rusp's error classes (Rusp::RecordNotUnique, ...) by error number.
@@ lib/rusp/record/adapters/postgresql.rb
-# * ErrorResponse fields mapped to Active Record's error classes by
+# * ErrorResponse fields mapped to Rusp's error classes by
@@ lib/rusp/record/associations.rb
-    # belongs_to a record that is not saved yet: it is saved first (as
-    # Active Record's autosave does).
+    # belongs_to a record that is not saved yet: it is saved first
+    # (autosave).
@@ lib/rusp/record/attributes.rb
-# The Attributes API and the attribute-level macros of Active Record.
+# The Attributes API and the attribute-level macros of Rusp::Record.
@@ lib/rusp/record/attributes.rb
-    # A random Base58 token (Rails' alphabet).
+    # A random Base58 token (no 0, O, I or l).
@@ lib/rusp/record/attributes.rb
-    # A tamper-proof, expiring reference to this record (Rails' signed_id).
+    # A tamper-proof, expiring reference to this record (signed_id).
@@ lib/rusp/record/attributes.rb
-    # The last 10 characters of the bcrypt salt (Rails' password_salt.last(10)),
+    # The last 10 characters of the bcrypt salt (password_salt.last(10)),
@@ lib/rusp/record/base.rb
-# Rusp::Record -- an ActiveRecord-style ORM on SQLite.
+# Rusp::Record -- the ORM, on SQLite (and PostgreSQL and MySQL).
@@ lib/rusp/record/base.rb
-# Columns come from the table itself (as in Rails). `rusp build` reads the
+# Columns come from the table itself. `rusp build` reads the
@@ lib/rusp/record/base.rb
-#   validator.rb           Rusp::Validator (Laravel-style param validation)
+#   validator.rb           Rusp::Validator (param validation without a model)
@@ lib/rusp/record/base.rb
-    # follow Active Record: a nested call joins the outer transaction
+    # differ: a nested call joins the outer transaction
@@ lib/rusp/record/base.rb
-  # Active Record's transaction: a nested call joins the enclosing
+  # The model-level transaction: a nested call joins the enclosing
@@ lib/rusp/record/base.rb
-    # Rails' `primary_abstract_class` / `self.abstract_class = true` (the
+    # `primary_abstract_class` / `self.abstract_class = true` (the
@@ lib/rusp/record/base.rb
-    # raises Rusp::UnknownAttributeError, as in Active Record.
+    # raises Rusp::UnknownAttributeError.
@@ lib/rusp/record/base.rb
-    # Destroyed (or deleted) records are frozen, as in Active Record.
+    # Destroyed (or deleted) records are frozen.
@@ lib/rusp/record/base.rb
-  # Post.model_name: the names Rails derives from a class.
+  # Post.model_name: the names derived from a class (singular, plural,
+  # param_key, route_key, i18n_key, ...).
@@ lib/rusp/record/base.rb
-    # Raw SQL the app wrote: several statements are allowed here (as in
-    # Rails), unlike in the queries a Relation builds.
+    # Raw SQL the app wrote: several statements are allowed here, unlike
+    # in the queries a Relation builds.
@@ lib/rusp/record/callbacks.rb
-# Callbacks, Active Record style.
+# Model callbacks around validation, save, create, update and destroy.
@@ lib/rusp/record/db_tasks.rb
-#   db:schema:dump        db/schema.rb (Rails' format) and db/schema.sql
+#   db:schema:dump        db/schema.rb (ActiveRecord::Schema.define) and db/schema.sql
@@ lib/rusp/record/errors.rb
-# The data layer's exceptions, named as Active Record names them (the
-# ActiveRecord::* constants in rusp/active_record are aliases of these).
+# The data layer's exceptions (rusp/active_record aliases each one, e.g.
+# ActiveRecord::RecordNotFound is Rusp::RecordNotFound).
@@ lib/rusp/record/json.rb
-# (`to_json_with(...)` is Rails' `to_json(options)`: Spinel's json package routes
+# (`to_json_with(...)` is `to_json(options)`: Spinel's json package routes
@@ lib/rusp/record/json.rb
-# The shape is as_json's (Rails'): the loaded columns in table order (only:
+# The shape is as_json's: the loaded columns in table order (only:
@@ lib/rusp/record/migration.rb
-# Rails 8's form (db/migrate/20261222120000_create_books.rb):
+# A migration is a class (db/migrate/20261222120000_create_books.rb):
@@ lib/rusp/record/migration.rb
-    # Rails' change (subclasses define it).
+    # The reversible change (subclasses define it).
@@ lib/rusp/record/migration.rb
-  # Rails' db/schema.rb, from the migrated database.
+  # db/schema.rb, from the migrated database.
@@ lib/rusp/record/migration.rb
-  # its own connection, as each thread of a Puma worker has -- and the
+  # its own connection -- and the
@@ lib/rusp/record/multi_db.rb
-# Several databases: Rails' multiple-database support.
+# Several databases: primaries, replicas and shards.
@@ lib/rusp/record/multi_db.rb
-# Transactions belong to one database, as in Rails: `Dog.transaction`
+# Transactions belong to one database: `Dog.transaction`
@@ lib/rusp/record/multi_db.rb
-    # The shard's name ("default" outside connected_to(shard:)); a String,
-    # where Rails answers a Symbol.
+    # The shard's name ("default" outside connected_to(shard:)), as a
+    # String.
@@ lib/rusp/record/multi_db.rb
-  # Rails' automatic role switching (config.active_record.database_selector):
+  # Automatic role switching (config.active_record.database_selector):
@@ lib/rusp/record/relation.rb
-  # (with ASC/DESC/NULLS FIRST|LAST), as Rails 6.1+ does: anything else
+  # (with ASC/DESC/NULLS FIRST|LAST): anything else
@@ lib/rusp/record/relation.rb
-    # (NOT (a = 1 AND b = 2), as in Rails 6.1+)
+    # (NOT (a = 1 AND b = 2))
@@ lib/rusp/record/relation.rb
-    # ---- pagination (Kaminari / Laravel style) --------------------------------------
+    # ---- pagination (page / per) ----------------------------------------------------
@@ lib/rusp/record/relation.rb
-    # "posts.id" -> "posts_id" (the column part of Rails' calculation aliases)
+    # "posts.id" -> "posts_id" (the column part of a calculation's alias)
@@ lib/rusp/record/soft_deletes.rb
-# Soft deletes (Laravel's SoftDeletes, the paranoia/discard gems):
+# Soft deletes: rows marked deleted_at instead of removed:
@@ lib/rusp/record/soft_deletes.rb
-#   post.really_destroy!    # DELETE, with dependents (Laravel's forceDelete)
+#   post.really_destroy!    # DELETE, with dependents
@@ lib/rusp/record/validations.rb
-# Validations, Active Model style: the error objects (Rusp::Errors,
-# ActiveModel::Errors), the validators and their options, and the
-# messages (I18n, with Rails' English defaults).
+# Validations: the error objects (Rusp::Errors, ActiveModel::Errors),
+# the validators and their options, and the messages (I18n, with
+# built-in English defaults).
@@ lib/rusp/record/validations.rb
-    # Rails' English messages (activemodel/lib/active_model/locale/en.yml).
+    # The built-in English messages.
@@ lib/rusp/record/validations.rb
-    # errors.attributes.<attr>.<type>, errors.messages.<type>), else Rails' English.
+    # errors.attributes.<attr>.<type>, errors.messages.<type>), else the built-in English.
@@ lib/rusp/record/validator.rb
-# Laravel-style validation of request params, independent of any model.
+# Validation of request params by rule strings, independent of any model.
@@ lib/rusp/routing/constraints.rb
-  # A condition on the request a route needs besides its path: Rails'
-  # request-based constraints.
+  # A condition on the request a route needs besides its path
+  # (request-based constraints).
@@ lib/rusp/routing/constraints.rb
-  # same verb and path (declared later), as in Rails.
+  # same verb and path (declared later).
@@ lib/rusp/routing/constraints.rb
-    # example.com, localhost or an IP address (Rails' request.subdomain,
+    # example.com, localhost or an IP address (request.subdomain,
@@ lib/rusp/routing/router.rb
-      # skip_forgery_protection (as ActionController::Base, Laravel's web
-      # group and Phoenix's browser pipeline); App#boot! settles it.
+      # skip_forgery_protection; App#boot! settles it.
@@ lib/rusp/routing/router.rb
-    # its pattern as a whole, as in Rails.
+    # its pattern as a whole.
@@ lib/rusp/routing/router.rb
-    # WebSocket endpoint speaking the Action Cable protocol.
+    # WebSocket endpoint speaking the actioncable-v1-json subprotocol.
@@ lib/rusp/routing/router.rb
-        # Rails' names: nested resources carry their parents (post_comments,
+        # Route names: nested resources carry their parents (post_comments,
@@ lib/rusp/routing/router.rb
-    # Rails' irregular nouns (and the -f/-fe words), both ways.
+    # Irregular nouns (and the -f/-fe words), both ways.
@@ lib/rusp/security/csp.rb
-# Content-Security-Policy and Permissions-Policy as Rails writes them:
+# Content-Security-Policy and Permissions-Policy, written with a block DSL:
@@ lib/rusp/security/csp.rb
-  # Permissions-Policy: feature=(allowlist), Rails' DSL.
+  # Permissions-Policy: feature=(allowlist), from the block DSL.
@@ lib/rusp/security/http_guard.rb
-# Any of these answers 400, as Puma, nginx and Node's llhttp do.
+# Any of these answers 400.
@@ lib/rusp/security/origin.rb
-# check it (Rails: allowed_request_origins / allow_same_origin_as_host).
+# check it.
@@ lib/rusp/server/native.rb
-# (Linux), the same job Go's runtime netpoller does. Every decision (HTTP
+# (Linux). Every decision (HTTP
@@ lib/rusp/server/params.rb
-  # Strings, as in Rails. Bracketed keys (`post[title]`) are reached with
+  # Strings. Bracketed keys (`post[title]`) are reached with
@@ lib/rusp/server/params.rb
-    # Strong parameters, as in Rails: only the result of `permit` (or a
+    # Strong parameters: only the result of `permit` (or a
@@ lib/rusp/server/params.rb
-    # Parameters one request may carry (query + body), as PHP's
-    # max_input_vars and Rack's params_limit: Spinel's String hash is not
+    # Parameters one request may carry (query + body), capped: Spinel's
+    # String hash is not
@@ lib/rusp/server/params.rb
-    # marker: `params[:x]` answers nil for it and mass assignment writes nil,
-    # as Rails does. (A form field cannot be null; a NUL byte followed by
+    # marker: `params[:x]` answers nil for it and mass assignment writes nil.
+    # (A form field cannot be null; a NUL byte followed by
@@ lib/rusp/server/params.rb
-    # -> ["1", "2"]): what Rails' params[:user_ids] holds as an Array. The
+    # -> ["1", "2"]): params[:user_ids] as an Array. The
@@ lib/rusp/server/params.rb
-      # decode to UTF-8 are refused: a 400, as Rails does, not a 500 later on.
+      # decode to UTF-8 are refused: a 400, not a 500 later on.
@@ lib/rusp/server/request.rb
-    # Subdomains (Rails' tld_length 1): "a.b.example.com" -> ["a", "b"].
+    # Subdomains (tld_length 1): "a.b.example.com" -> ["a", "b"].
@@ lib/rusp/server/request.rb
-      # app is UTF-8, as Rails does.
+      # app is UTF-8.
@@ lib/rusp/server/response.rb
-  # Sent on every response, as Rails does by default. They are kept as one
+  # Sent on every response by default. They are kept as one
@@ lib/rusp/server/response.rb
-  # Beyond Rails' defaults: a baseline Content-Security-Policy that cannot
+  # Also by default: a baseline Content-Security-Policy that cannot
@@ lib/rusp/server/response.rb
-  # lib/rusp/security/csp.rb (a string, or Rails' DSL).
+  # lib/rusp/security/csp.rb (a string, or the builder DSL).
@@ lib/rusp/server/response.rb
-  # else uploaded by users is served as an attachment (as Active Storage
-  # does), so an uploaded .html or .svg cannot run script on this origin.
+  # else uploaded by users is served as an attachment, so an uploaded
+  # .html or .svg cannot run script on this origin.
@@ lib/rusp/server/server.rb
-      # covers the table once a second, the Action Cable ping once every
+      # covers the table once a second, the cable ping once every
@@ lib/rusp/server/server.rb
-      Rusp.cable_db_poll(self, now) if $rusp_cable_db && @id == 0 # broadcasts from other servers (Solid Cable style)
+      Rusp.cable_db_poll(self, now) if $rusp_cable_db && @id == 0 # broadcasts from other servers (database adapter)
@@ lib/rusp/server/server.rb
-            # Tell Action Cable clients to reconnect (to the next process).
+            # Tell cable clients to reconnect (to the next process).
@@ lib/rusp/server/server.rb
-    # Action Cable's heartbeat interval (Rails: 3 s; its client calls a
+    # The cable heartbeat interval (default 3 s; the stock client calls a
@@ lib/rusp/server/server.rb
-    # The Action Cable command protocol: subscribe / unsubscribe / message.
+    # The cable command protocol: subscribe / unsubscribe / message.
@@ lib/rusp/server/stream.rb
-  # send_file / Active Storage downloads larger than FileStream::INLINE
+  # send_file / attachment downloads larger than FileStream::INLINE
@@ lib/rusp/storage/direct_uploads.rb
-# Direct uploads (Active Storage's): the browser sends a file straight to
+# Direct uploads: the browser sends a file straight to
@@ lib/rusp/storage/direct_uploads.rb
-# until purged, as in Rails.
+# until purged.
@@ lib/rusp/storage/direct_uploads.rb
-    # A tamper-proof reference for forms and APIs (Active Storage's signed_id).
+    # A tamper-proof reference for forms and APIs (the blob's signed id).
@@ lib/rusp/storage/mirror.rb
-# The mirror service (Active Storage's MirrorService): writes go to every
+# The mirror service: writes go to every
@@ lib/rusp/storage/mirror.rb
-#   queue "storage", retried with backoff), as Active Storage's
-#   mirror_later does.
+#   queue "storage", retried with backoff).
@@ lib/rusp/storage/storage.rb
-# Rusp::Storage -- file attachments in the manner of Active Storage and
-# Laravel's Storage facade.
+# Rusp::Storage -- file attachments on records, and files stored by key.
@@ lib/rusp/storage/storage.rb
-#   Rusp::Storage.put("reports/q3.csv", csv)  # Laravel-style keyed files
+#   Rusp::Storage.put("reports/q3.csv", csv)  # files stored by key
@@ lib/rusp/storage/storage.rb
-  # A storage service (Active Storage's ActiveStorage::Service): where blob
+  # A storage service: where blob
@@ lib/rusp/storage/storage.rb
-    # ---- storage services (Active Storage's Service) -----------------------------------
+    # ---- storage services --------------------------------------------------------------
@@ lib/rusp/storage/storage.rb
-    # ---- keyed files (Laravel's Storage::put / get) ------------------------------
+    # ---- keyed files (Rusp::Storage.put / get) ------------------------------------
@@ lib/rusp/support/cache_store.rb
-# A cache shared by every worker process, in SQLite (Rails' Solid Cache).
+# A cache shared by every worker process, in SQLite.
@@ lib/rusp/support/cache_stores.rb
-# The cache store registry (Rails' config.cache_store). The per-process
+# The cache store registry (Rusp.cache_store). The per-process
@@ lib/rusp/support/console.rb
-  # integration test makes them (Rails' `app.get "/"`).
+  # integration test makes them (`app.get "/"`).
@@ lib/rusp/support/console.rb
-# Console helpers (top level, as in Rails).
+# Console helpers (top level).
@@ lib/rusp/support/core_ext.rb
-# The few Active Support conveniences model code leans on, as plain
+# The few core-class conveniences model code leans on, as plain
@@ lib/rusp/support/events.rb
-# Events, listeners and instrumentation (Laravel events, Rails'
-# ActiveSupport::Notifications).
+# Events, listeners and instrumentation.
@@ lib/rusp/support/events.rb
-# propagate, as in Laravel). Queued listeners get the payload through JSON,
+# propagate). Queued listeners get the payload through JSON,
@@ lib/rusp/support/events.rb
-  # Logs requests and SQL queries (Rails' log subscribers).
+  # Logs requests and SQL queries (a subscriber to their events).
@@ lib/rusp/support/features.rb
-# Feature flags (Laravel Pennant, the Flipper gem, FunWithFlags):
+# Feature flags:
@@ lib/rusp/support/json.rb
-    # raw (Rails' ActiveSupport.escape_html_entities_in_json = false), for
+    # raw, for
@@ lib/rusp/support/json.rb
-          # (< > & as \u00XX: JSON stays safe inside <script>, as Rails' to_json)
+          # (< > & as \u00XX: JSON stays safe inside <script>)
@@ lib/rusp/support/maintenance.rb
-# Maintenance mode (Laravel's `php artisan down`):
+# Maintenance mode (`down` / `up`):
@@ lib/rusp/support/notifications.rb
-# Notifications (Laravel notifications): one message, several channels.
+# Notifications: one message, several channels.
@@ lib/rusp/support/notifications.rb
-    # Deliver through the job runner (Laravel's ShouldQueue).
+    # Deliver through the job runner.
@@ lib/rusp/support/openapi.rb
-# OpenAPI 3.1 documents for API apps (rswag, Laravel Scramble, OpenApiSpex):
+# OpenAPI 3.1 documents for API apps:
@@ lib/rusp/support/rails_compat.rb
-# Rusp::RailsCompat -- the token formats of a Rails app, so Rusp can take over
-# a Rails app's database and keep its users signed in:
+# Rusp::RailsCompat -- token formats compatible with applications that use
+# these formats, so Rusp can take over such an application's database and
+# keep its users signed in:
@@ lib/rusp/support/rails_compat.rb
-#   Rusp::RailsCompat.enable!("campfire")   # GlobalID app name (Rails: the app module, underscored)
+#   Rusp::RailsCompat.enable!("campfire")   # GlobalID app name (the app's module name, underscored)
@@ lib/rusp/support/rails_compat.rb
-# With it on, under the same SECRET_KEY_BASE as the Rails app:
+# With it on, under the same SECRET_KEY_BASE as the other application:
@@ lib/rusp/support/rails_compat.rb
-#   * cookies.signed[...] reads and writes Rails' signed cookies
-#     (ActiveSupport::MessageVerifier, HMAC-SHA1, the "cookie.<name>" purpose
-#     and expiry in the `_rails` envelope);
-#   * record.signed_id / Model.find_signed are Active Record's signed ids
+#   * cookies.signed[...] reads and writes signed cookies in that format
+#     (a signed message, base64(JSON)--hex HMAC-SHA1, the "cookie.<name>"
+#     purpose and expiry in the `_rails` envelope);
+#   * record.signed_id / Model.find_signed are signed ids in that format
@@ lib/rusp/support/rails_compat.rb
-#     (Action Text attachments and mentions carry them);
-#   * turbo_stream_from names records by GlobalID and signs stream names as
-#     turbo-rails does (Turbo::StreamsChannel accepts Rails-signed names).
+#     (rich-text attachments and mentions carry them);
+#   * turbo_stream_from names records by GlobalID and signs stream names in
+#     the format Turbo::StreamsChannel verifies (JSON, base64, HMAC-SHA256).
@@ lib/rusp/support/rails_compat.rb
-# Keys are derived as Rails' key generator does: PBKDF2-HMAC-SHA256 of
+# Keys are derived per salt: PBKDF2-HMAC-SHA256 of
@@ lib/rusp/support/rails_compat.rb
-    # Rails' key generator: PBKDF2-HMAC-SHA256(secret, salt, 1000, 64 bytes).
+    # The key for a salt: PBKDF2-HMAC-SHA256(secret, salt, 1000, 64 bytes).
@@ lib/rusp/support/rails_compat.rb
-    # The `_rails` envelope around a JSON value (Rails 7.1+ metadata).
+    # The `_rails` envelope around a JSON value (message, purpose, expiry).
@@ lib/rusp/support/rails_compat.rb
-    # "2046-12-24T09:17:37.000Z": Rails' expiry text.
+    # "2046-12-24T09:17:37.000Z": the envelope's expiry text.
@@ lib/rusp/support/rails_compat.rb
-    # A signed cookie as Rails writes it: the value as JSON, base64'd into the
+    # A signed cookie: the value as JSON, base64'd into the
@@ lib/rusp/support/rails_compat.rb
-    # ---- Active Record signed ids ------------------------------------------------------------
+    # ---- record signed ids -------------------------------------------------------------------
@@ lib/rusp/support/rails_compat.rb
-    # turbo-rails' signed stream name: the name as JSON, base64, HMAC-SHA256.
+    # A signed Turbo stream name: the name as JSON, base64, HMAC-SHA256.
@@ lib/rusp/support/webhooks.rb
-# Outgoing webhooks (spatie/laravel-webhook-server, Stripe-style signing)
+# Outgoing webhooks (Stripe-style signing)
@@ lib/rusp/telemetry/dashboard.rb
-# /rusp/dashboard -- the operations dashboard (Phoenix LiveDashboard,
-# Laravel Horizon), built in. Every page reads the telemetry every process
+# /rusp/dashboard -- the operations dashboard, built in. Every page reads the telemetry every process
@@ lib/rusp/telemetry/dashboard_db.rb
-# stats, migrations) and Jobs (Horizon / Oban Web: queues, states, job
+# stats, migrations) and Jobs (queues, states, job
@@ lib/rusp/telemetry/telemetry.rb
-# Rusp::Telemetry -- events, metrics and traces (Phoenix's :telemetry and
-# Telemetry.Metrics, built in). See docs/telemetry-and-dashboard.md.
+# Rusp::Telemetry -- events, metrics and traces, built in. See docs/telemetry-and-dashboard.md.
@@ lib/rusp/testing/browser.rb
-  # Rails' name for tests that drive pages (ActionDispatch::SystemTestCase).
+  # Rusp::SystemTest: another name for tests that drive pages.
@@ lib/rusp/testing/test_case.rb
-# Spinel into one test binary (`rusp test`), in the style of Minitest
-# and Rails' integration tests:
+# Spinel into one test binary (`rusp test`), with Minitest's assertions
+# and integration tests that send requests to the app:
@@ lib/rusp/testing/test_case.rb
-    # Rails' assert_difference with a lambda (Spinel has no eval):
+    # assert_difference with a lambda (Spinel has no eval):
@@ lib/rusp/testing/test_case.rb
-  # Rails-style integration tests: a session of requests against the app.
+  # Integration tests: a session of requests against the app.
@@ lib/rusp/view/escape.rb
-         and -- so JSON is safe inside a <script> element or HTML, as
-         Rails' to_json -- < > & (as \\u003c \\u003e \\u0026) and the lead
+         and -- so JSON is safe inside a <script> element or HTML --
+         < > & (as \\u003c \\u003e \\u0026) and the lead
@@ lib/rusp/view/escape.rb
-      /* (an app can turn the < > & and U+2028/U+2029 escapes off, as Rails'
-         ActiveSupport.escape_html_entities_in_json = false:
+      /* (an app can turn the < > & and U+2028/U+2029 escapes off with
@@ lib/rusp/view/form_builder.rb
-    # The rich-text editor (Action Text's rich_text_area): a toolbar and a
+    # The rich-text editor (rich_text_area): a toolbar and a
@@ lib/rusp/view/helpers.rb
-# View helpers and the view-side renderer (Action View parity).
+# View helpers and the view-side renderer.
@@ lib/rusp/view/helpers.rb
-  # Import maps (config/importmap.rb: Rails 8's default for JavaScript):
+  # Import maps (config/importmap.rb, the default for JavaScript):
@@ lib/rusp/view/helpers.rb
-    # entry point's import (Rails' javascript_importmap_tags). With a
+    # entry point's import. With a
@@ lib/rusp/view/helpers.rb
-    # Rusp's client (LiveView events, Turbo Stream fallback): embedded by
+    # Rusp's client (Rusp::Live events, Turbo Stream fallback): embedded by
@@ lib/rusp/view/helpers.rb
-    # sanitize(html) keeps an allowlist of tags and attributes (Rails'
-    # defaults), drops scripts, event handlers and javascript: URLs.
+    # sanitize(html) keeps an allowlist of tags and attributes (the
+    # default lists), drops scripts, event handlers and javascript: URLs.
@@ lib/rusp/view/helpers.rb
-    # (Action Text's `<%= @post.body %>`), in a .rusp-content element.
+    # (`<%= @post.body %>`), in a .rusp-content element.
@@ lib/rusp/view/helpers.rb
-    # distance_of_time_in_words(from, to) -> "about 2 hours" (Rails' thresholds; localized)
+    # distance_of_time_in_words(from, to) -> "about 2 hours" (localized)
@@ lib/rusp/view/helpers.rb
-  # Rich text (Action Text's has_rich_text, without its separate table):
+  # Rich text (has_rich_text, with no separate table):
@@ lib/rusp/view/i18n.rb
-  # Built-in English defaults (as rails-i18n's en.yml); an app's
+  # Built-in English defaults; an app's
@@ lib/rusp/view/i18n.rb
-# Rails-style top-level entry point: I18n.t, I18n.l, I18n.locale.
+# The top-level entry point: I18n.t, I18n.l, I18n.locale.
@@ lib/rusp/view/live.rb
-# Rusp::Live -- server-rendered reactive components (Phoenix LiveView
-# style) over the Action Cable WebSocket.
+# Rusp::Live -- server-rendered reactive components over the cable
+# WebSocket.
@@ lib/rusp/view/turbo.rb
-# Hotwire compatibility: Turbo Streams (HTTP responses and broadcasts over
-# Rusp's Action Cable WebSockets), Turbo Frames.
+# Turbo support: Turbo Streams (HTTP responses and broadcasts over
+# Rusp's cable WebSockets), Turbo Frames.
@@ lib/rusp/view/turbo.rb
-# Turbo::StreamsChannel, as turbo-rails names it: <turbo-cable-stream-source>
+# Turbo::StreamsChannel, the channel <turbo-cable-stream-source>
@@ test/active_record_parity_test.rb
-# Active Record parity: examples/parity is written as a Rails 8 app would
-# be (ApplicationRecord < ActiveRecord::Base, migrations as
+# Data-layer parity: examples/parity is written as ordinary model code
+# (ApplicationRecord < ActiveRecord::Base, migrations as
@@ test/active_record_parity_test.rb
-# Active Record behavior. It also checks the schema tasks (db:schema:dump
+# data layer's behavior. It also checks the schema tasks (db:schema:dump
@@ test/active_record_parity_test.rb
-  # db:schema:dump writes Rails' db/schema.rb; the build compiles it, and
+  # db:schema:dump writes db/schema.rb; the build compiles it, and
@@ test/api_cable_test.rb
-# errors, and Action Cable-protocol WebSockets with broadcasts that cross
+# errors, and actioncable-v1-json WebSockets with broadcasts that cross
@@ test/api_cable_test.rb
-# A minimal RFC 6455 client speaking the Action Cable protocol.
+# A minimal RFC 6455 client speaking the actioncable-v1-json subprotocol.
@@ test/api_cable_test.rb
-  # Next Action Cable message that is not a ping.
+  # Next cable message that is not a ping.
@@ test/database_adapters_test.rb
-# Active Record parity suite (test/active_record_parity_test.rb) runs
+# data-layer parity suite (test/active_record_parity_test.rb) runs
@@ test/database_adapters_test.rb
-  # The whole Active Record parity suite against each server.
+  # The whole data-layer parity suite against each server.
@@ test/fuzz/parsers.rb
-# jars and the signed/encrypted cookie readers, the Action Cable message
+# jars and the signed/encrypted cookie readers, the cable message
@@ test/http_feature_test.rb
-      # A hash made by the bcrypt gem (as Rails' has_secure_password stores it).
+      # A hash made by the bcrypt gem, as a password_digest column stores it.
@@ test/http_feature_test.rb
-  # Rusp.cable_adapter :database (Solid Cable style): a second server on
+  # Rusp.cable_adapter :database: a second server on
@@ test/security/app.rb
-# The CSP DSL (Rails' content_security_policy), when the test asks for it.
+# The CSP DSL (content_security_policy), when the test asks for it.
@@ test/security_feature_test.rb
-    # 500 like any other-host redirect_to (as in Rails)
+    # 500 like any other-host redirect_to
@@ test/services_feature_test.rb
-# A minimal RFC 6455 client speaking the Action Cable protocol (as in
+# A minimal RFC 6455 client speaking the actioncable-v1-json subprotocol (as in
@@ test/services_feature_test.rb
-  # The next Action Cable message (not a ping), or nil.
+  # The next cable message (not a ping), or nil.
@@ test/services_feature_test.rb
-  # ---- inbound email (Action Mailbox) -------------------------------------------------------
+  # ---- inbound email (Rusp::Mailbox) --------------------------------------------------------
@@ test/storage_services_feature_test.rb
-# * mirror: primary disk, mirrors gcs and azure (Active Storage's
-#   MirrorService): uploads land on all three, reads come from disk, a
+# * mirror: primary disk, mirrors gcs and azure (the mirror
+#   service): uploads land on all three, reads come from disk, a
@@ test/unit/crypto_test.rb
-  # A credentials file written by the OpenSSL-based Rusp (and Rails'
-  # layout): ciphertext--iv--tag, AES-256-GCM. It still opens, and what
+  # A credentials file written by the OpenSSL-based Rusp (the
+  # layout ciphertext--iv--tag), AES-256-GCM. It still opens, and what
@@ test/unit/params_response_test.rb
-    assert_nil post[:none] # JSON null reads as nil, as in Rails
+    assert_nil post[:none] # JSON null reads as nil
@@ test/unit/rails_compat_test.rb
-# Rusp::RailsCompat against tokens Rails itself makes: PBKDF2-HMAC-SHA256
-# (RFC 7914's vector), and a signed id, a signed cookie, a turbo-rails
-# stream name and a signed GlobalID made by Rails 8.1 (ActiveSupport
-# MessageVerifier) under SECRET_KEY_BASE = "0123456789abcdef" * 8.
+# Rusp::RailsCompat against reference tokens: PBKDF2-HMAC-SHA256
+# (RFC 7914's vector), and a signed id, a signed cookie, a signed Turbo
+# stream name and a signed GlobalID made by the reference implementation
+# of these formats (version 8.1) under SECRET_KEY_BASE = "0123456789abcdef" * 8.
@@ test/unit/security_test.rb
-    assert_nil Rusp::Params.new(j, nil)[:t] # JSON null still is nil, as in Rails
+    assert_nil Rusp::Params.new(j, nil)[:t] # JSON null still is nil
@@ test/unit/websocket_hub_test.rb
-# The Action Cable fast path: whatever it accepts it must read exactly as
+# The cable message fast path: whatever it accepts it must read exactly as
@@ test/views_feature_test.rb
-# components over Action Cable, mail templates and previews.
+# components over the cable WebSocket, mail templates and previews.
@@ test/views_feature_test.rb
-# A minimal RFC 6455 client speaking the Action Cable protocol.
+# A minimal RFC 6455 client speaking the actioncable-v1-json subprotocol.
@@ test/views_feature_test.rb
-  # Next Action Cable message that is not a ping/welcome.
+  # Next cable message that is not a ping/welcome.
@@ test/views_feature_test.rb
-# fingerprinted, in an import map (Rails 8's default for JavaScript).
+# fingerprinted, in an import map.
