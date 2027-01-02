# The database adapters: examples/adapters (one app, a config/database.yml
# with sqlite3, postgresql and mysql2 entries) built by `rusp build` and
# run against SQLite, a PostgreSQL server and a MySQL server this test
# starts itself (throwaway data directories under tmp/, non-default
# ports, stopped at the end): CRUD, associations with includes,
# uniqueness validations, transactions and savepoints, upserts, locking
# (a real SELECT ... FOR UPDATE wait across two workers), type
# round-trips, error mapping, migrations up and down, db:schema:dump,
# the job queue, the admin panel and the dashboard, the authentication
# methods (SCRAM-SHA-256, md5 and cleartext on PostgreSQL;
# caching_sha2_password over TCP with the RSA exchange, over a Unix
# socket and from the server's cache, and mysql_native_password on MySQL)
# reconnecting after the database server restarts, and reads that take
# a worker's connections in turn against session state (SET, an
# advisory lock, a write on another connection). Then the whole
# data-layer parity suite (test/active_record_parity_test.rb) runs
# against both servers.
#
#   ruby test/database_adapters_test.rb
#
# PostgreSQL and MySQL are optional: without initdb/pg_ctl or mysqld the
# corresponding tests skip with a message. RUSP_PG_BIN / RUSP_MYSQL_BIN
# name the directories holding them; RUSP_ADAPTERS_PARITY=0 skips the
# parity runs; RUSP_TEST_PG_PORT / RUSP_TEST_MYSQL_PORT choose the servers'
# ports (default 54000 / 53000 + RUSP_TEST_PORT % 1000).
require "minitest/autorun"
require "net/http"
require "json"
require "fileutils"
require "open3"
require "socket"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
APP = File.join(ROOT, "examples/adapters")
BIN = File.join(APP, "bin/adapters")
BASE = (ENV["RUSP_TEST_PORT"] || "7960").to_i
PG_PORT = (ENV["RUSP_TEST_PG_PORT"] || (54_000 + BASE % 1000)).to_i
MY_PORT = (ENV["RUSP_TEST_MYSQL_PORT"] || (53_000 + BASE % 1000)).to_i
WORK = File.join(ROOT, "tmp", "adapters-test-#{Process.pid}")
SOCK = "/tmp/rusp-adt-#{Process.pid}" # short: Unix socket paths are limited to ~100 bytes
SECRET = "s" * 64
LOCALE = { "LANG" => "en_US.UTF-8", "LC_ALL" => "en_US.UTF-8" }

def find_bin(env, names, dirs)
  d = ENV[env].to_s
  dirs = [d] + dirs unless d.empty?
  dirs.each do |dir|
    return dir if names.all? { |n| File.executable?(File.join(dir, n)) }
  end
  path = ENV["PATH"].to_s.split(":").find { |dir| names.all? { |n| File.executable?(File.join(dir, n)) } }
  path
end

PG_BIN = find_bin("RUSP_PG_BIN", %w[initdb pg_ctl postgres], ["/opt/homebrew/opt/postgresql@18/bin", "/opt/homebrew/opt/postgresql@17/bin",
                                                                "/opt/homebrew/opt/postgresql/bin", "/usr/local/opt/postgresql/bin"] +
                                                               Dir.glob("/usr/lib/postgresql/*/bin").sort.reverse)
# MySQL 8.4 first: 9.x no longer ships mysql_native_password
MY_BIN = find_bin("RUSP_MYSQL_BIN", %w[mysqld mysql], ["/opt/homebrew/opt/mysql@8.4/bin", "/usr/local/opt/mysql@8.4/bin", "/opt/homebrew/bin", "/usr/sbin"])

$stderr.puts "database adapters: PostgreSQL #{PG_BIN ? "from #{PG_BIN}" : "not installed (skipping its tests)"}; " \
             "MySQL #{MY_BIN ? "from #{MY_BIN}" : "not installed (skipping its tests)"}"

def sh!(env, *argv, chdir: ROOT)
  out, st = Open3.capture2e(env, *argv, chdir: chdir)
  raise "#{argv.join(" ")} failed:\n#{out}" unless st.success?
  out
end

def wait_port(port, secs = 30)
  Timeout.timeout(secs) do
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED, Errno::ECONNRESET
      sleep 0.1
      retry
    end
  end
end

FileUtils.mkdir_p(WORK)
FileUtils.mkdir_p(SOCK)

# ---- the database servers ------------------------------------------------------

module PGServer
  DATA = File.join(WORK, "pg")
  LOG = File.join(WORK, "pg.log")

  def self.ctl(*args)
    sh!(LOCALE, File.join(PG_BIN, "pg_ctl"), "-D", DATA, *args)
  end

  def self.start
    ctl("-o", "-p #{PG_PORT} -k #{SOCK} -c listen_addresses=127.0.0.1 -c max_connections=60", "-l", LOG, "-w", "start")
  end

  def self.restart
    ctl("-m", "fast", "-l", LOG, "-w", "restart")
  end

  def self.stop
    ctl("-m", "fast", "-w", "stop") if File.exist?(File.join(DATA, "postmaster.pid"))
  rescue StandardError => e
    $stderr.puts e.message
  end

  def self.psql(sql, user: "rusp", password: "pgpw", db: "postgres")
    sh!(LOCALE.merge("PGPASSWORD" => password), File.join(PG_BIN, "psql"), "-h", "127.0.0.1", "-p", PG_PORT.to_s, "-U", user, "-d", db,
        "-v", "ON_ERROR_STOP=1", "-qAtc", sql)
  end

  def self.setup
    pw = File.join(WORK, "pgpw")
    File.write(pw, "pgpw\n")
    sh!(LOCALE, File.join(PG_BIN, "initdb"), "-D", DATA, "-U", "rusp", "--auth=scram-sha-256", "--pwfile=#{pw}", "-E", "UTF8", "--locale=C")
    hba = File.read(File.join(DATA, "pg_hba.conf"))
    extra = "host all rusp_md5 127.0.0.1/32 md5\nhost all rusp_clear 127.0.0.1/32 password\n"
    File.write(File.join(DATA, "pg_hba.conf"), extra + hba)
    start
    psql("SET password_encryption = 'md5'; CREATE ROLE rusp_md5 LOGIN SUPERUSER PASSWORD 'md5pw'")
    psql("CREATE ROLE rusp_clear LOGIN SUPERUSER PASSWORD 'clearpw'")
  end
end

module MyServer
  DATA = File.join(WORK, "my")
  LOG = File.join(WORK, "my.err")
  PIDF = File.join(WORK, "my.pid")
  SOCKET = File.join(SOCK, "mysql.sock")

  def self.native?
    out, = Open3.capture2e(File.join(MY_BIN, "mysqld"), "--version")
    out[/Ver (\d+)\./, 1].to_i < 9
  end

  def self.start
    args = [File.join(MY_BIN, "mysqld"), "--no-defaults", "--datadir=#{DATA}", "--port=#{MY_PORT}", "--bind-address=127.0.0.1",
            "--socket=#{SOCKET}", "--mysqlx=OFF", "--log-error=#{LOG}", "--pid-file=#{PIDF}", "--skip-log-bin"]
    args << "--mysql-native-password=ON" if native?
    @pid = Process.spawn(*args, out: File::NULL, err: File::NULL)
    Timeout.timeout(60) do
      sleep 0.2 until File.exist?(SOCKET) && system(File.join(MY_BIN, "mysqladmin"), "--no-defaults", "-uroot", "--socket=#{SOCKET}", "ping",
                                                    out: File::NULL, err: File::NULL)
    end
  end

  def self.stop
    return unless @pid
    Process.kill("TERM", @pid)
    Timeout.timeout(60) { Process.wait(@pid) }
    @pid = nil
  rescue StandardError => e
    $stderr.puts "stopping mysqld: #{e.message}"
  end

  def self.restart
    stop
    start
  end

  def self.sql(q)
    sh!({}, File.join(MY_BIN, "mysql"), "--no-defaults", "-uroot", "--socket=#{SOCKET}", "-N", "-e", q)
  end

  def self.setup
    sh!({}, File.join(MY_BIN, "mysqld"), "--no-defaults", "--initialize-insecure", "--datadir=#{DATA}", "--log-error=#{LOG}")
    start
    sql("CREATE USER 'rusp'@'%' IDENTIFIED WITH caching_sha2_password BY 'sha2pw'; GRANT ALL ON *.* TO 'rusp'@'%' WITH GRANT OPTION")
    if native?
      sql("CREATE USER 'rusp_native'@'%' IDENTIFIED WITH mysql_native_password BY 'nativepw'; GRANT ALL ON *.* TO 'rusp_native'@'%'")
    end
  end
end

# Stops the servers and removes their files, once. After the tests
# (Minitest.after_run), or at exit when the script dies before they run --
# the app's build failing, a setup error, ^C -- where Minitest runs neither
# the tests nor after_run, and the servers were left running (their ports
# then made the next run's setup fail).
$servers_stopped = false
def stop_servers
  return if $servers_stopped
  $servers_stopped = true
  PGServer.stop if PG_BIN
  MyServer.stop if MY_BIN
  FileUtils.rm_rf(SOCK)
  FileUtils.rm_rf(WORK) unless ENV["RUSP_KEEP_DB"] == "1"
end
Minitest.after_run { stop_servers }
# (registered after minitest/autorun's own at_exit, so it runs first: it acts
# only when the script is dying with an error, when autorun will run nothing)
at_exit { stop_servers if $! && !($!.is_a?(SystemExit) && $!.success?) }

PG_READY = begin
  PG_BIN ? (PGServer.setup; true) : false
rescue StandardError => e
  $stderr.puts "PostgreSQL setup failed, skipping its tests: #{e.message}"
  false
end
MY_READY = begin
  MY_BIN ? (MyServer.setup; true) : false
rescue StandardError => e
  $stderr.puts "MySQL setup failed, skipping its tests: #{e.message}"
  false
end


# ---- the app -------------------------------------------------------------------

def stale?(bin, dir)
  return true unless File.exist?(bin)
  built = File.mtime(bin)
  (Dir.glob(File.join(dir, "{app,config,db}/**/*.{rb,yml}")) + Dir.glob(File.join(ROOT, "lib/**/*.rb")) + [File.join(ROOT, "cli/rusp.rb")])
    .any? { |f| File.mtime(f) > built }
end

if stale?(BIN, APP)
  File.delete(BIN) if File.exist?(BIN)
  sh!({}, RUSP, "build", chdir: APP)
end

PG_ENV = { "RUSP_ENV" => "postgres", "PGHOST" => "127.0.0.1", "PGPORT" => PG_PORT.to_s, "PGUSER" => "rusp", "PGPASSWORD" => "pgpw",
           "PGDATABASE" => "rusp_adapters" }.freeze
MY_ENV = { "RUSP_ENV" => "mysql", "MYSQL_HOST" => "127.0.0.1", "MYSQL_PORT" => MY_PORT.to_s, "MYSQL_USER" => "rusp", "MYSQL_PASSWORD" => "sha2pw",
           "MYSQL_DATABASE" => "rusp_adapters" }.freeze

def app_env(kind)
  base = { "SECRET_KEY_BASE" => SECRET, "RUSP_LOG" => "0" }
  case kind
  when :pg then base.merge(PG_ENV)
  when :mysql then base.merge(MY_ENV)
  else base.merge("RUSP_ENV" => "production", "DATABASE_PATH" => File.join(WORK, "app.sqlite3"))
  end
end

def app_cmd(kind, *args, env: {}, ok: true)
  out, st = Open3.capture2e(app_env(kind).merge(env), BIN, *args, chdir: WORK)
  raise "#{args.join(" ")} failed:\n#{out}" if ok && !st.success?
  [out, st.success?]
end

class AppServer
  attr_reader :port

  def initialize(kind, port, env: {}, workers: 2)
    @kind = kind
    @port = port
    @log = File.join(WORK, "app-#{kind}-#{port}.log")
    @pid = Process.spawn(app_env(kind).merge(env).merge("PORT" => port.to_s, "RUSP_WORKERS" => workers.to_s), [BIN, BIN],
                         out: @log, err: @log, chdir: WORK, pgroup: true)
    wait_port(port)
  end

  def get(path)
    r = Net::HTTP.get_response("127.0.0.1", path, @port)
    [r.code, r.body]
  end

  def check(name, query = "")
    code, body = get("/checks/#{name}#{query.empty? ? "" : "?" + query}")
    raise "GET /checks/#{name}: #{code} #{body}" unless code == "200"
    res = JSON.parse(body)
    raise "#{@kind} #{name}: #{res["error"]}\n#{res["backtrace"]}\nlog:\n#{File.read(@log)[-2000..]}" if res.key?("error")
    res
  end

  def log
    File.read(@log)
  end

  def stop
    Process.kill("TERM", -@pid) rescue nil
    Timeout.timeout(20) { Process.wait(@pid) } rescue nil
  end
end

class DatabaseAdaptersTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def need(kind)
    skip "PostgreSQL is not installed (initdb/pg_ctl not found; set RUSP_PG_BIN)" if kind == :pg && !PG_READY
    skip "MySQL is not installed (mysqld not found; set RUSP_MYSQL_BIN)" if kind == :mysql && !MY_READY
  end

  def fresh_db(kind)
    return FileUtils.rm_f(File.join(WORK, "app.sqlite3")) if kind == :sqlite
    app_cmd(kind, "db:drop")
    app_cmd(kind, "db:create")
  end

  # The scenarios of examples/adapters/app/helpers/adapter_checks.rb, the
  # same results on every adapter.
  def run_checks(kind, port)
    fresh_db(kind)
    app_cmd(kind, "db:migrate")
    s = AppServer.new(kind, port)
    begin
      info = s.check("info")
      assert_equal({ sqlite: "SQLite", pg: "PostgreSQL", mysql: "Mysql2" }[kind], info["adapter"])
      assert_equal info["adapter"], info["connection_adapter"]

      r = s.check("crud")
      assert r["created"]
      assert_match(/\Anew.*@mail\.test\z/, r["email"])
      assert r["find_by"]
      assert_equal 1, r["count"]
      assert r["gone"]

      r = s.check("assoc")
      assert_equal [3, 1], r["sizes"]
      assert_equal 2, r["queries"], "includes(:books): one query for the authors, one for their books"
      assert_equal 1, r["joined"]
      assert_equal [1, 3], r["grouped"]
      assert_equal 33, r["sum"]
      assert_equal 11.0, r["avg"]
      assert_equal 99, r["max"]
      assert_equal [10, 11, 12], r["pluck"]
      assert_equal 1, r["scope"]
      assert r["belongs_to"]
      assert_equal [11, 12], r["offset"], "OFFSET without LIMIT"

      r = s.check("validations")
      assert_equal false, r["saved"]
      assert_equal ["Name has already been taken"], r["errors"]
      assert_equal false, r["blank"]

      r = s.check("injection")
      assert_equal "yes", r["order_refused"], "order() with SQL in it"
      assert_equal "yes", r["pluck_refused"]
      assert_equal "refused", r["stacked"], "a second statement in a query" unless kind == :sqlite
      assert_equal "ran", r["raw"], "connection.execute may run several statements"
      assert_operator r["safe_order"], :<=, 1
      assert_operator r["arel"], :<=, 1

      r = s.check("transactions")
      assert_equal %w[T1 T3 T5 T6], r["names"], "savepoint rolled back, outer transaction committed"
      assert_equal "boom", r["failed"]
      assert_equal "rolled back to the savepoint", r["inner"]
      assert_equal false, r["open"]

      r = s.check("upsert")
      assert_equal 5, r["a"], "upsert_all updated the conflicting row"
      assert_equal 2, r["b"]
      assert_equal 3, r["c"], "insert_all skipped the duplicate, inserted the new one"
      assert_equal 4, r["count"]
      assert_equal 1, r["upsert_one"], "upsert ... RETURNING id"
      assert_equal(kind == :mysql ? 0 : 2, r["first_rows"], "a multi-row upsert's ids (MySQL: none, as in Rails)")
      assert r["stamped"]

      r = s.check("types")
      assert_equal [321, "Integer"], r["pages"]
      assert_equal [9_007_199_254_740_993, "Integer"], r["big"], "bigint beyond 2**53"
      assert_equal [4.25, "Float"], r["rating"]
      assert_equal [12.5, "Float"], r["price"]
      assert_equal [true, true], r["in_print"]
      assert r["notes"], "text with quotes, backslashes, newlines and UTF-8"
      assert_equal "2024-02-29", r["published_on"]
      assert_equal "2024-02-29 13:14:15", r["released_at"]
      assert_equal({ "tags" => %w[a b], "n" => 1 }, r["meta"])
      assert r["cover"], "binary with every byte value"
      assert_equal 256, r["cover_size"]
      assert_equal [0, nil, nil, nil, nil, nil, nil, nil, nil], r["nils"]
      assert_equal false, r["default_false"]
      assert_equal 1, r["where_bool"]
      assert_equal 1, r["where_date"]
      assert_equal 1, r["where_float"]
      assert_equal "Integer", r["id_class"]
      assert r["fk"]

      r = s.check("errors")
      assert_equal "ActiveRecord::RecordNotUnique", r["unique"]
      assert_equal "ActiveRecord::NotNullViolation", r["not_null"]
      assert_equal "ActiveRecord::InvalidForeignKey", r["foreign_key"]
      assert_equal "ActiveRecord::StatementInvalid", r["statement_invalid"]
      assert_equal "ActiveRecord::RecordNotUnique", r["insert_all!"]
      assert r["still_works"]

      r = s.check("locking")
      assert_equal "ActiveRecord::StaleObjectError", r["stale"]
      assert_equal 11, r["value"]
      assert_equal 2, r["lock_version"]
      assert_equal 1, r["locked"]
      if kind == :sqlite
        refute_match(/FOR UPDATE/, r["lock_sql"])
      else
        assert_match(/ FOR UPDATE\z/, r["lock_sql"])
        # a second worker's with_lock waits for the first one's row lock
        id = s.check("new_counter")["id"]
        holder = Thread.new { s.check("hold_lock", "id=#{id}&ms=1500") }
        sleep 0.4
        bump = s.check("bump_lock", "id=#{id}")
        held = holder.value
        assert_operator held["held_ms"], :>=, 1400
        assert_operator bump["waited_ms"], :>=, 700, "SELECT ... FOR UPDATE blocked until the holder committed"
        assert_equal 101, bump["value"]
      end

      r = s.check("search")
      assert_equal %w[Espresso Roasting], r["coffee"], "title or notes"
      assert_equal %w[Espresso], r["both"], "every word must match"
      assert_equal %w[Espresso], r["prefix"]
      assert_equal [], r["no_prefix"]
      assert_equal %w[Espresso], r["scoped"], "search on a scope"
      assert_equal %w[Espresso Roasting], r["hostile"], "operators in the input are only text"
      assert_equal 0, r["empty"]
      assert_equal "Espresso", r["first"]

      r = s.check("columns")
      assert r["isbn"]
      assert_includes r["types"], "in_print:boolean"
      assert_includes r["types"], "cover:binary"

      # the job queue: enqueued by a web worker, run by the job runner
      msg = s.check("enqueue")["message"]
      done = false
      Timeout.timeout(15) do
        until done
          done = s.check("job_done", "id=#{msg}")["done"]
          sleep 0.1 unless done
        end
      end
      assert done, "the job ran"

      # the admin panel and the dashboard
      ["/admin", "/admin/books", "/admin/authors", "/admin/books?q=types", "/rusp/dashboard", "/rusp/dashboard/database",
       "/rusp/dashboard/jobs", "/rusp/dashboard/cache"].each do |path|
        code, body = s.get(path)
        assert_equal "200", code, "GET #{path}: #{body[0, 300]}\n#{s.log[-1500..]}"
      end
      code, body = s.get("/admin/books?q=types")
      assert_match(/Types [a-z0-9]+/, body, "admin search ignores case")
      unless kind == :sqlite
        _, db = s.get("/rusp/dashboard/database")
        assert_match(info["adapter"] == "PostgreSQL" ? /PostgreSQL \d+/ : /Mysql2 \d+/, db)
        assert_match(/books/, db)
      end
      refute_match(/ERROR/, s.log, "server log")
    ensure
      s.stop
    end
  end

  # db:rollback / db:migrate / db:migrate:status / db:schema:dump.
  def run_migrations(kind)
    fresh_db(kind)
    app_cmd(kind, "db:migrate")
    out, = app_cmd(kind, "db:rollback")
    assert_match(/^== 20261223000300 \w+: reverted /, out)
    status, = app_cmd(kind, "db:migrate:status")
    assert_match(/down\s+20261223000300/, status)
    out, = app_cmd(kind, "db:migrate")
    assert_match(/^== 20261223000300 \w+: migrated /, out)
    out, = app_cmd(kind, "db:migrate:redo")
    assert_match(/^== 20261223000300 \w+: reverted /, out)
    FileUtils.rm_rf(File.join(WORK, "db"))
    app_cmd(kind, "db:schema:dump")
    rb = File.read(File.join(WORK, "db/schema.rb"))
    assert_match(/define\(version: 2026_12_23_000300\)/, rb)
    assert_match(/create_table "books", force: :cascade do \|t\|/, rb)
    assert_match(/t\.(big)?int(eger)? "author_id", null: false/, rb)
    assert_match(/t\.string "title", limit: 100, null: false/, rb)
    # SQLite keeps decimals as REAL (Floats); the servers have DECIMAL(10,2)
    assert_match(kind == :sqlite ? /t\.float "price"/ : /t\.decimal "price", precision: 10, scale: 2/, rb)
    assert_match(/t\.boolean "in_print", default: false/, rb)
    assert_match(/t\.binary "cover"/, rb)
    assert_match(/t\.integer "pages", default: 0/, rb)
    assert_match(/t\.index \["isbn"\], name: "index_books_on_isbn", unique: true/, rb)
    assert_match(/t\.index \["name"\], name: "index_authors_on_name", unique: true/, rb)
    assert_match(/add_foreign_key "books", "authors"/, rb)
    assert File.exist?(File.join(WORK, "db/schema.sql"))
  end

  # Migrating beside live traffic: servers booting together migrate one at
  # a time (the migration lock), and a DDL statement stuck behind another
  # session's table lock gives up after RUSP_MIGRATION_LOCK_TIMEOUT_MS
  # instead of queueing every query on the table behind it.
  def run_migration_locks(kind)
    fresh_db(kind)
    app_cmd(kind, "db:migrate")
    app_cmd(kind, "db:rollback")
    holder = spawn_locker(kind, kind == :pg ? "SELECT pg_advisory_lock(7365412906183512); SELECT pg_sleep(3)" :
                                             "SELECT GET_LOCK(CONCAT('rusp_migrations:', DATABASE()), 0); SELECT SLEEP(3)")
    begin
      sleep 0.8 # the locker holds the migration lock
      out, ok = app_cmd(kind, "db:migrate", env: { "RUSP_MIGRATION_LOCK_WAIT_S" => "1" }, ok: false)
      refute ok, out
      assert_match(/another server held the migration lock for 1 s/, out)
      t0 = Time.now
      out, = app_cmd(kind, "db:migrate") # waits for the locker, then migrates
      assert_operator Time.now - t0, :>, 0.5
      assert_match(/== 20261223000300 AddIsbnToBooks: migrated/, out) # (the one left)
    ensure
      Process.wait(holder) rescue nil
    end
    return unless kind == :pg
    app_cmd(kind, "db:rollback")
    holder = spawn_locker(kind, "BEGIN; LOCK TABLE books IN ACCESS SHARE MODE; SELECT pg_sleep(4); COMMIT")
    begin
      sleep 0.8
      t0 = Time.now
      out, ok = app_cmd(kind, "db:migrate", env: { "RUSP_MIGRATION_LOCK_TIMEOUT_MS" => "200", "RUSP_MIGRATION_LOCK_RETRIES" => "1" }, ok: false)
      refute ok, out
      assert_operator Time.now - t0, :<, 3.5 # gave up, did not wait for the holder's 4 s
      assert_match(/waited too long for a lock.*retrying in 1 s/, out)
      assert_match(/lock timeout/, out)
      status, = app_cmd(kind, "db:migrate:status")
      assert_match(/down\s+20261223000300/, status) # rolled back whole
    ensure
      Process.wait(holder) rescue nil
    end
    out, = app_cmd(kind, "db:migrate")
    assert_match(/== 20261223000300 AddIsbnToBooks: migrated/, out)
  end

  def spawn_locker(kind, sql)
    if kind == :pg
      Process.spawn(LOCALE.merge("PGPASSWORD" => "pgpw"), File.join(PG_BIN, "psql"), "-h", "127.0.0.1", "-p", PG_PORT.to_s, "-U", "rusp",
                    "-d", "rusp_adapters", "-qAtc", sql, out: File::NULL, err: File::NULL)
    else
      Process.spawn(File.join(MY_BIN, "mysql"), "--no-defaults", "-uroot", "--socket=#{MyServer::SOCKET}", "-N", "rusp_adapters", "-e", sql,
                    out: File::NULL, err: File::NULL)
    end
  end

  # sslmode: TLS to PostgreSQL with Rusp's own client. The server gets a
  # certificate from a throwaway CA (for "localhost" only), and a role
  # that pg_hba.conf lets in over TLS alone, so a login proves encryption.
  def test_postgresql_tls
    need(:pg)
    openssl = ["/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/bin/openssl"].find { |x| File.executable?(x) }
    skip "openssl not found" if openssl.nil?
    dir = File.join(WORK, "pgtls")
    FileUtils.mkdir_p(dir)
    ca = File.join(dir, "ca.pem")
    sh!({}, openssl, "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", File.join(dir, "ca.key"),
        "-out", ca, "-days", "2", "-subj", "/CN=rusp-test-ca", "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign")
    sh!({}, openssl, "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1", "-nodes", "-keyout", File.join(dir, "server.key"),
        "-out", File.join(dir, "server.csr"), "-subj", "/CN=localhost")
    File.write(File.join(dir, "ext"), "subjectAltName=DNS:localhost\nextendedKeyUsage=serverAuth\nkeyUsage=critical,digitalSignature\n")
    sh!({}, openssl, "x509", "-req", "-in", File.join(dir, "server.csr"), "-CA", ca, "-CAkey", File.join(dir, "ca.key"), "-CAcreateserial",
        "-out", File.join(dir, "server.crt"), "-days", "2", "-extfile", File.join(dir, "ext"))
    File.chmod(0o600, File.join(dir, "server.key"))
    hba = File.join(PGServer::DATA, "pg_hba.conf")
    File.write(hba, "hostssl all rusp_tls 127.0.0.1/32 scram-sha-256\nhostnossl all rusp_tls all reject\nhost all rusp_tls ::1/128 reject\n" + File.read(hba))
    PGServer.psql("ALTER SYSTEM SET ssl_cert_file = '#{File.join(dir, "server.crt")}'")
    PGServer.psql("ALTER SYSTEM SET ssl_key_file = '#{File.join(dir, "server.key")}'")
    PGServer.psql("ALTER SYSTEM SET ssl = on")
    PGServer.psql("DO $$BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'rusp_tls') THEN CREATE ROLE rusp_tls LOGIN SUPERUSER PASSWORD 'tlspw'; END IF; END$$")
    PGServer.psql("SELECT pg_reload_conf()")
    sleep 0.5
    fresh_db(:pg)
    url = ->(host, q) { "postgres://rusp_tls:tlspw@#{host}:#{PG_PORT}/rusp_adapters?#{q}" }
    # plain TCP is refused for this role: the logins below went over TLS
    out, ok = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => url.call("127.0.0.1", "sslmode=disable") }, ok: false)
    refute ok, out
    out, = app_cmd(:pg, "db:migrate", env: { "DATABASE_URL" => url.call("127.0.0.1", "sslmode=require") })
    assert_match(/== 20261223000300 AddIsbnToBooks: migrated/, out)
    out, = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => url.call("127.0.0.1", "sslmode=prefer") })
    assert_match(/up\s+20261223000300/, out)
    out, = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => url.call("localhost", "sslmode=verify-full&sslrootcert=#{ca}") })
    assert_match(/up\s+20261223000300/, out)
    # the chain without the name: verify-ca passes where verify-full refuses
    out, = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => url.call("127.0.0.1", "sslmode=verify-ca&sslrootcert=#{ca}") })
    assert_match(/up\s+20261223000300/, out)
    out, ok = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => url.call("127.0.0.1", "sslmode=verify-full&sslrootcert=#{ca}") }, ok: false)
    refute ok, out
    assert_match(/certificate is for localhost, not 127\.0\.0\.1/, out)
    # not signed by a root the client trusts (the system's roots)
    out, ok = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => url.call("localhost", "sslmode=verify-full") }, ok: false)
    refute ok, out
    assert_match(/TLS with the database at localhost failed: certificate verify failed/, out)
    # a server running the app's queries over TLS (no pipelining there)
    s = AppServer.new(:pg, BASE + 9, env: { "DATABASE_URL" => url.call("localhost", "sslmode=verify-full&sslrootcert=#{ca}") })
    begin
      assert_equal "PostgreSQL", s.check("info")["adapter"]
    ensure
      s.stop
    end
  ensure
    if PG_READY
      PGServer.psql("ALTER SYSTEM SET ssl = off") rescue nil
      PGServer.psql("SELECT pg_reload_conf()") rescue nil
    end
  end

  # ssl_mode on MySQL: the server's auto-generated certificates (made by
  # --initialize in its data directory), and a user that must use TLS and
  # has never logged in, so caching_sha2_password asks for the password
  # itself, which the client sends over TLS (no RSA key exchange).
  def test_mysql_tls
    need(:mysql)
    ca = File.join(MyServer::DATA, "ca.pem")
    skip "this mysqld made no certificates" unless File.exist?(ca)
    MyServer.sql("DROP USER IF EXISTS 'rusp_tls'@'%'; CREATE USER 'rusp_tls'@'%' IDENTIFIED WITH caching_sha2_password BY 'tlspw' REQUIRE SSL; " \
                 "GRANT ALL ON *.* TO 'rusp_tls'@'%'")
    fresh_db(:mysql)
    url = ->(q) { "mysql2://rusp_tls:tlspw@127.0.0.1:#{MY_PORT}/rusp_adapters?#{q}" }
    out, ok = app_cmd(:mysql, "db:migrate:status", env: { "DATABASE_URL" => url.call("ssl_mode=DISABLED") }, ok: false)
    refute ok, out
    out, = app_cmd(:mysql, "db:migrate", env: { "DATABASE_URL" => url.call("ssl_mode=REQUIRED") })
    assert_match(/== 20261223000300 AddIsbnToBooks: migrated/, out)
    out, = app_cmd(:mysql, "db:migrate:status", env: { "DATABASE_URL" => url.call("ssl_mode=VERIFY_CA&sslca=#{ca}") })
    assert_match(/up\s+20261223000300/, out)
    # the auto-generated certificate names no host
    out, ok = app_cmd(:mysql, "db:migrate:status", env: { "DATABASE_URL" => url.call("ssl_mode=VERIFY_IDENTITY&sslca=#{ca}") }, ok: false)
    refute ok, out
    assert_match(/TLS with the database at 127\.0\.0\.1 failed: certificate verify failed: certificate is for/, out)
    s = AppServer.new(:mysql, BASE + 8, env: { "DATABASE_URL" => url.call("ssl_mode=VERIFY_CA&sslca=#{ca}") })
    begin
      assert_equal "Mysql2", s.check("info")["adapter"]
    ensure
      s.stop
    end
  end

  # disable_ddl_transaction! and online index builds: CONCURRENTLY on
  # PostgreSQL (refused inside a transaction), ALGORITHM=INPLACE LOCK=NONE
  # on MySQL; rolled back the same way.
  def run_online_index(kind, port)
    fresh_db(kind)
    app_cmd(kind, "db:migrate")
    has_index = lambda do
      if kind == :pg
        PGServer.psql("SELECT i.indisvalid FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid WHERE c.relname = 'index_books_on_title'",
                      db: "rusp_adapters").strip
      else
        MyServer.sql("SELECT COUNT(*) FROM information_schema.statistics WHERE table_schema = 'rusp_adapters' AND index_name = 'index_books_on_title'").strip
      end
    end
    assert_equal(kind == :pg ? "t" : "1", has_index.call)
    out, = app_cmd(kind, "db:migrate:down", env: { "VERSION" => "20261223000250" })
    assert_match(/== 20261223000250 AddTitleIndexOnline: reverted/, out)
    assert_equal(kind == :pg ? "" : "0", has_index.call)
    app_cmd(kind, "db:migrate")
    assert_equal(kind == :pg ? "t" : "1", has_index.call)
    return unless kind == :pg
    s = AppServer.new(kind, port)
    begin
      msg = s.check("index_in_transaction")["message"]
      assert_match(/add_index with algorithm: :concurrently cannot run inside a transaction: call disable_ddl_transaction! in the migration's class/, msg)
    ensure
      s.stop
    end
  end

  def test_postgresql_online_index
    need(:pg)
    run_online_index(:pg, BASE + 13)
  end

  def test_mysql_online_index
    need(:mysql)
    run_online_index(:mysql, BASE + 14)
  end

  def test_postgresql_migration_locks
    need(:pg)
    run_migration_locks(:pg)
  end

  def test_mysql_migration_locks
    need(:mysql)
    run_migration_locks(:mysql)
  end

  def test_sqlite
    run_checks(:sqlite, BASE + 1)
    run_migrations(:sqlite)
  end

  def test_postgresql
    need(:pg)
    run_checks(:pg, BASE + 2)
    run_migrations(:pg)
  end

  def test_mysql
    need(:mysql)
    run_checks(:mysql, BASE + 3)
    run_migrations(:mysql)
  end

  def test_postgresql_authentication
    need(:pg)
    fresh_db(:pg)
    url = "postgres://%s:%s@127.0.0.1:#{PG_PORT}/rusp_adapters"
    # SCRAM-SHA-256 (the rusp role, through database.yml) is every other test's
    out, = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => format(url, "rusp_md5", "md5pw") })
    assert_match(/20261223000100\s+create authors and books/, out, "md5")
    # a cleartext password over TCP is refused unless the config allows it
    out, ok = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => format(url, "rusp_clear", "clearpw") + "?allow_cleartext_password=false" }, ok: false)
    refute ok
    assert_match(/refusing to send a cleartext password over TCP/, out)
    out, = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => format(url, "rusp_clear", "clearpw") + "?allow_cleartext_password=true" })
    assert_match(/20261223000100\s+create authors and books/, out, "cleartext password")
    out, = app_cmd(:pg, "db:migrate:status", env: { "DATABASE_URL" => "postgres://rusp:pgpw@/rusp_adapters?host=#{SOCK}&port=#{PG_PORT}" })
    assert_match(/20261223000100\s+create authors and books/, out, "SCRAM over the Unix socket")
    out, ok = app_cmd(:pg, "db:migrate:status", env: { "PGPASSWORD" => "wrong" }, ok: false)
    refute ok
    assert_match(/password authentication failed for user "rusp"/, out)
    out, ok = app_cmd(:pg, "db:migrate:status", env: { "PGDATABASE" => "nope" }, ok: false)
    refute ok
    assert_match(/database "nope" does not exist/, out)
  end

  def test_mysql_authentication
    need(:mysql)
    fresh_db(:mysql)
    # an empty cache: caching_sha2_password's full authentication over TCP
    # (the password RSA-OAEP encrypted with the server's public key)
    MyServer.sql("FLUSH PRIVILEGES")
    # the server's RSA key is trusted only with get_server_public_key: true
    out, ok = app_cmd(:mysql, "db:migrate:status", env: { "DATABASE_URL" => "mysql2://rusp:sha2pw@127.0.0.1:#{MY_PORT}/rusp_adapters?get_server_public_key=false" }, ok: false)
    refute ok
    assert_match(/set get_server_public_key: true/, out)
    out, = app_cmd(:mysql, "db:migrate:status")
    assert_match(/20261223000100\s+create authors and books/, out, "caching_sha2_password, RSA exchange")
    out, = app_cmd(:mysql, "db:migrate:status")
    assert_match(/20261223000100\s+create authors and books/, out, "caching_sha2_password, fast path from the cache")
    MyServer.sql("FLUSH PRIVILEGES")
    out, = app_cmd(:mysql, "db:migrate:status", env: { "DATABASE_URL" => "mysql2://rusp:sha2pw@localhost/rusp_adapters?socket=#{MyServer::SOCKET}" })
    assert_match(/20261223000100\s+create authors and books/, out, "caching_sha2_password over the Unix socket")
    if MyServer.native?
      out, = app_cmd(:mysql, "db:migrate:status", env: { "DATABASE_URL" => "mysql2://rusp_native:nativepw@127.0.0.1:#{MY_PORT}/rusp_adapters" })
      assert_match(/20261223000100\s+create authors and books/, out, "mysql_native_password")
    end
    out, ok = app_cmd(:mysql, "db:migrate:status", env: { "MYSQL_PASSWORD" => "wrong" }, ok: false)
    refute ok
    assert_match(/Access denied for user 'rusp'/, out)
  end

  def run_reconnect(kind, port)
    fresh_db(kind)
    app_cmd(kind, "db:migrate")
    s = AppServer.new(kind, port)
    begin
      assert s.check("crud")["created"]
      kind == :pg ? PGServer.restart : MyServer.restart
      # the first statement may meet the dead socket; the connection is
      # replaced and the next request works
      ok = false
      Timeout.timeout(20) do
        until ok
          begin
            ok = s.check("crud")["created"]
          rescue RuntimeError
            sleep 0.2
          end
        end
      end
      assert ok
      assert_equal [3, 1], s.check("assoc")["sizes"]
    ensure
      s.stop
    end
  end

  # One worker: a request whose query takes 1.5 s on the server waits
  # parked, and the worker answers other requests meanwhile (before
  # parking, every request waited the full 1.5 s behind it). Requests
  # whose queries queue behind it on the worker's one connection get
  # their own answers, in order, once it is done.
  def run_parking(kind, port)
    fresh_db(kind)
    app_cmd(kind, "db:migrate")
    s = AppServer.new(kind, port, workers: 1, env: { "RUSP_DB_PARK" => "1" }) # (opt-in)
    begin
      s.check("crud")
      t0 = Time.now
      slow = Thread.new { s.check("slow", "ms=1500") }
      sleep 0.3
      fast = []
      5.times do
        t = Time.now
        assert s.check("ping")["pong"]
        fast << (Time.now - t)
      end
      assert fast.max < 0.5, "requests answered while the slow query waits parked (slowest #{fast.max.round(3)} s)"
      behind = Array.new(4) { |i| Thread.new { i.even? ? s.check("assoc")["sizes"] : s.check("crud")["created"] } }
      r = slow.value
      assert r["slept_ms"] >= 1400, r.inspect
      assert_kind_of Integer, r["authors"]
      assert_equal [[3, 1], true, [3, 1], true], behind.map(&:value)
      assert Time.now - t0 < 4, "#{(Time.now - t0).round(2)} s in all"
      # A parked request's large answer (written apart from its head) with
      # requests pipelined behind it: each answer whole, in order (the
      # body was dropped when the next request began).
      sock = TCPSocket.new("127.0.0.1", port)
      sock.write("GET /checks/big HTTP/1.1\r\nHost: x\r\n\r\nGET /checks/ping HTTP/1.1\r\nHost: x\r\n\r\n")
      answers = Array.new(2) do
        head = +""
        head << sock.readpartial(1) until head.end_with?("\r\n\r\n")
        len = head[/content-length: (\d+)/i, 1].to_i
        body = +""
        body << sock.readpartial(len - body.bytesize) while body.bytesize < len
        JSON.parse(body)
      end
      sock.close
      assert_equal 20_000, answers[0]["pad"].to_s.size, "the pipelined large answer"
      assert answers[1]["pong"], answers[1].inspect
    ensure
      s.stop
    end
  end

  def test_postgresql_parking
    need(:pg)
    run_parking(:pg, BASE + 4)
  end

  def test_mysql_parking
    need(:mysql)
    run_parking(:mysql, BASE + 5)
  end

  # Connections that always have a request parked on the database (16
  # pipelined) never look idle to the elastic balancer; those over their
  # worker's share are handed on between two requests with the ones they
  # pipelined (EventLoop#el_pass_busy), and every answer still comes
  # whole, in order, on its connection.
  def test_postgresql_busy_connections_spread
    need(:pg)
    port = BASE + 15
    fresh_db(:pg)
    app_cmd(:pg, "db:migrate")
    s = AppServer.new(:pg, port, workers: 4, env: { "RUSP_DB_PARK" => "1", "RUSP_ELASTIC_LOG" => "1" })
    begin
      s.check("crud")
      socks = Array.new(32) { TCPSocket.new("127.0.0.1", port) }
      bad = Queue.new
      answered = Queue.new
      stop_at = Time.now + 6
      threads = socks.each_with_index.map do |sock, k|
        Thread.new do
          until Time.now > stop_at
            batch = Array.new(16) { |i| i.even? ? "slow?ms=5" : "ping" }
            sock.write(batch.map { |q| "GET /checks/#{q} HTTP/1.1\r\nHost: x\r\n\r\n" }.join)
            batch.each do |q|
              head = +""
              head << sock.readpartial(1) until head.end_with?("\r\n\r\n")
              len = head[/content-length: (\d+)/i, 1].to_i
              body = +""
              body << sock.readpartial(len - body.bytesize) while body.bytesize < len
              r = JSON.parse(body)
              ok = head.start_with?("HTTP/1.1 200") && (q == "ping" ? r["pong"] == true : r.key?("slept_ms"))
              bad << "connection #{k}, #{q}: #{head.lines.first.to_s.strip} #{body[0, 120]}" unless ok
              answered << 1
            end
          end
        rescue StandardError => e
          bad << "connection #{k}: #{e.class}: #{e.message}"
        end
      end
      threads.each(&:join)
      socks.each(&:close)
      problems = []
      problems << bad.pop until bad.empty?
      assert_empty problems.first(5), "#{problems.size} bad answers"
      assert_operator answered.size, :>, 32 * 16, "requests answered"
      log = s.log
      passed = log.scan("passed a busy connection").size
      assert_operator passed, :>, 0, "no busy connection was handed on:\n#{log.lines.grep(/elastic/).last(20).join}"
    ensure
      s.stop
    end
  end

  # Reads taking the worker's connections in turn (a database on this
  # machine, queries blocking) against what lives in one session.
  def run_turn(kind, port)
    fresh_db(kind)
    app_cmd(kind, "db:migrate")
    s = AppServer.new(kind, port, workers: 1)
    begin
      r = s.check("turn")
      assert_equal 3, r["size"], "three connections per worker on a database on this machine"
      assert_equal [1] * 6, r["model"], "a model's committed write, read on every connection"
      assert_equal [1] * 6, r["autocommit"], "a raw autocommitted INSERT, read on every connection"
      assert_equal(kind == :pg ? %w[true true] : %w[1 1], r["lock"], "an advisory lock released on the connection that took it")
      assert_operator r["before"], :>, 0
      assert_equal [kind == :pg ? 0 : 1] * 6, r["hidden"], "session state set by raw SQL, seen by every read after it"
      assert_equal [r["before"]] * 6, r["after"]
      assert_equal 1, r["size_after"], "reads stay on the first connection once raw SQL changed its session"
    ensure
      s.stop
    end
  end

  def test_postgresql_session_state
    need(:pg)
    run_turn(:pg, BASE + 8)
  end

  def test_mysql_session_state
    need(:mysql)
    run_turn(:mysql, BASE + 9)
  end

  def test_postgresql_reconnect
    need(:pg)
    run_reconnect(:pg, BASE + 4)
  end

  def test_mysql_reconnect
    need(:mysql)
    run_reconnect(:mysql, BASE + 5)
  end

  # The whole data-layer parity suite against each server.
  def run_parity(url, port)
    skip "RUSP_ADAPTERS_PARITY=0" if ENV["RUSP_ADAPTERS_PARITY"] == "0"
    copy = File.join(WORK, "parity")
    bin = File.join(copy, "bin/parity")
    unless File.exist?(bin)
      FileUtils.rm_rf(copy)
      FileUtils.cp_r(File.join(ROOT, "examples/parity"), copy)
      FileUtils.rm_rf(File.join(copy, "bin"))
      FileUtils.rm_rf(File.join(copy, "build"))
      sh!({ "RUSP_DB_ADAPTERS" => "postgresql,mysql2" }, RUSP, "build", chdir: copy)
    end
    out, st = Open3.capture2e({ "RUSP_DB_ADAPTERS" => "postgresql,mysql2", "RUSP_SKIP_BUILD" => "1", "RUSP_TEST_PORT" => port.to_s,
                                "RUSP_PARITY_DATABASE_URL" => url },
                              "ruby", File.join(ROOT, "test/active_record_parity_test.rb"), bin, chdir: ROOT)
    summary = out.lines.grep(/runs, .* assertions/).last.to_s.strip
    $stderr.puts "  parity on #{url.split(":").first}: #{summary}"
    assert st.success?, out.lines.reject { |l| l.include?("warning: inline RBS") }.last(60).join
  end

  def test_postgresql_parity
    need(:pg)
    run_parity("postgres://rusp:pgpw@127.0.0.1:#{PG_PORT}/rusp_parity", BASE + 6)
  end

  def test_mysql_parity
    need(:mysql)
    run_parity("mysql2://rusp:sha2pw@127.0.0.1:#{MY_PORT}/rusp_parity?get_server_public_key=true", BASE + 7)
  end
end
