# Multiple databases (examples/multidb): config/database.yml's three-tier
# form, connects_to per model (through an abstract class), the primary's
# replica for the reading role, connected_to, transactions on one
# database, separate migrations per database and their db: tasks, and
# the automatic role switch (Rusp.database_selector).
#
#   ruby test/multidb_feature_test.rb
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
APP_DIR = File.join(ROOT, "examples/multidb")
BIN = File.join(APP_DIR, "bin/multidb")
srcs = Dir.glob(File.join(ROOT, "lib/**/*.rb")) + Dir.glob(File.join(APP_DIR, "{app,config,db}/**/*"))
if RuspTestEngine.compile? && (!File.exist?(BIN) || srcs.any? { |f| File.mtime(f) > File.mtime(BIN) })
  warn "building #{APP_DIR} ..."
  system(File.join(ROOT, "bin/rusp"), "build", chdir: APP_DIR) || abort("build failed")
end

PORT = (ENV["RUSP_TEST_PORT"] || (8300 + rand(60))).to_i
DIR = Dir.mktmpdir("rusp-multidb")
ENVS = {
  "PORT" => PORT.to_s, "RUSP_WORKERS" => "1", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "m" * 64,
  "DATABASE_PATH" => File.join(DIR, "primary.sqlite3"),
  "ANIMALS_DATABASE_PATH" => File.join(DIR, "animals.sqlite3"),
  "PRIMARY_REPLICA_DATABASE_PATH" => File.join(DIR, "replica.sqlite3"),
  "SHARD_ONE_DATABASE_PATH" => File.join(DIR, "shard_one.sqlite3")
}
Minitest.after_run { FileUtils.rm_rf(DIR) }

def app_cmd(*args, env: {})
  out, st = Open3.capture2e(ENVS.merge(env), *RuspTestEngine.argv(APP_DIR, BIN), *args, chdir: DIR)
  [out, st]
end

def start_server(env = {})
  pid = Process.spawn(ENVS.merge(env), *RuspTestEngine.command(APP_DIR, BIN), out: File.join(DIR, "server.log"), err: File.join(DIR, "server.log"), chdir: DIR)
  Timeout.timeout(RuspTestEngine.boot_timeout(15)) do
    begin
      TCPSocket.new("127.0.0.1", PORT).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
  pid
end

def stop_server(pid)
  Process.kill("TERM", pid)
  Process.wait(pid)
end

def http(verb, path, headers = {})
  req = verb == "POST" ? Net::HTTP::Post.new(path) : Net::HTTP::Get.new(path)
  headers.each { |k, v| req[k] = v }
  Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(req) }
end

def json(verb, path, headers = {})
  JSON.parse(http(verb, path, headers).body)
end

class MultiDbTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def test_a_migrations_per_database_and_their_tasks
    out, st = app_cmd("db:migrate")
    assert st.success?, out
    assert_match "== 20261224100000 CreatePosts: migrated", out
    assert_match "== 20261224100100 CreateDogs: migrated", out
    assert_equal 2, out.scan("== 20261224100200 CreateEvents: migrated").size, "the default shard and shard_one"
    out, = app_cmd("db:status")
    assert_match(/shard_one\.sqlite3.*up\s+20261224100200\s+create events/m, out)
    assert_match(/primary\.sqlite3.*up\s+20261224100000\s+create posts/m, out)
    assert_match(/animals\.sqlite3.*up\s+20261224100100\s+create dogs/m, out)
    refute_match(/primary\.sqlite3[^\n]*\n(?:[^\n]*\n){2}[^\n]*create dogs/, out)
    out, st = app_cmd("db:rollback:animals")
    assert st.success?, out
    assert_match "== 20261224100100 CreateDogs: reverted", out
    out, = app_cmd("db:status:animals")
    assert_match(/down\s+20261224100100\s+create dogs/, out)
    out, st = app_cmd("db:migrate:animals")
    assert st.success?, out
    assert_match "1 migration(s) applied to animals", out
  end

  def test_b_models_route_to_their_databases
    pid = start_server
    begin
      assert_equal 201, http("POST", "/posts?title=hello").code.to_i
      assert_equal({ "id" => 1, "posts" => 1 }, json("POST", "/dogs?name=Fido&age=4"))
      assert_equal 201, http("POST", "/dogs?name=Max&age=9").code.to_i
      assert_equal({ "names" => %w[Fido Max], "count" => 2, "oldest" => 9 }, json("GET", "/dogs"))
      assert_equal 422, http("POST", "/dogs?name=").code.to_i # validations, on the animals database
      posts = json("GET", "/posts")
      assert_equal ["hello"], posts["titles"]
      assert_equal "writing", posts["role"]
      raw = json("GET", "/raw")
      assert_equal 2, raw["dogs"]
      assert_includes raw["animals_tables"], "dogs"
      refute_includes raw["animals_tables"], "posts"
      assert_includes raw["primary_tables"], "posts"
      refute_includes raw["primary_tables"], "dogs"
      # a transaction belongs to one database: the rollback undoes the dog
      # (animals), not the post written meanwhile (primary)
      assert_equal({ "dogs" => 2, "posts" => 2 }, json("POST", "/dogs/transfer?rollback=1"))
      assert_equal({ "dogs" => 3, "posts" => 3 }, json("POST", "/dogs/transfer"))
    ensure
      stop_server(pid)
    end
    # each database file holds its own tables
    out, = app_cmd("db:status")
    assert_match "animals.sqlite3", out
  end

  def test_b2_horizontal_shards
    pid = start_server
    begin
      assert_equal({ "created" => "default:1" }, json("POST", "/events?name=d1"))
      assert_equal({ "created" => "shard_one:1" }, json("POST", "/events?name=s1&shard=shard_one"))
      assert_equal({ "created" => "shard_one:2" }, json("POST", "/events?name=s2&shard=shard_one"))
      assert_equal %w[d1], json("GET", "/events")["names"]
      assert_equal %w[s1 s2], json("GET", "/events?shard=shard_one")["names"]
      assert_equal 500, http("GET", "/events?shard=nope").code.to_i, "an undeclared shard"
    ensure
      stop_server(pid)
    end
  end

  # A streaming action runs on a fiber of the event loop and parks while
  # the loop serves others: its connected_to (shard, role, prevent_writes)
  # must stay its own, not leak into the requests served meanwhile (tenant
  # A's shard answering tenant B), nor theirs into it.
  def test_b3_a_parked_stream_keeps_its_shard_to_itself
    pid = start_server
    begin
      s = TCPSocket.new("127.0.0.1", PORT)
      s.write("GET /live/shard HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
      # the action parks (sleep 0.6) inside connected_to(shard: :shard_one);
      # meanwhile other requests are served
      sleep 0.2
      during = json("GET", "/events/current")
      assert_equal "default", during["shard"], "the parked stream's shard leaked into another request"
      assert_equal 1, during["count"]
      assert_equal({ "created" => "default:2" }, json("POST", "/events?name=d2"))
      got = +""
      Timeout.timeout(5) do
        loop { got << s.readpartial(4096) }
      rescue EOFError
        nil
      end
      s.close
      assert_includes got, "before:shard_one:2\n"
      assert_includes got, "after:shard_one:2\n"
      assert_equal "default", json("GET", "/events/current")["shard"]
    ensure
      stop_server(pid)
    end
  end

  def test_b4_prevent_writes_sees_writes_dressed_as_reads
    pid = start_server
    begin
      r = json("GET", "/sneaky")
      assert_equal %w[refused] * 5, r["writes"]
      assert_equal %w[ran] * 4, r["reads"]
    ensure
      stop_server(pid)
    end
  end

  def test_c_reading_role_uses_the_replica
    # the "replica": a copy of the primary as it is now (the server
    # stopped, so its WAL is checkpointed)
    FileUtils.cp(ENVS["DATABASE_PATH"], ENVS["PRIMARY_REPLICA_DATABASE_PATH"])
    pid = start_server
    begin
      assert_equal 201, http("POST", "/posts?title=aftercopy").code.to_i
      assert_equal 4, json("GET", "/posts")["count"] # the writer has it
      titles = json("GET", "/replica/posts")["titles"]
      assert_includes titles, "hello"
      refute_includes titles, "aftercopy" # the replica does not
      r = http("GET", "/replica/write")
      assert_equal 409, r.code.to_i
      assert_match "Write query attempted while in readonly mode", r.body
    ensure
      stop_server(pid)
    end
  end

  def test_d_automatic_role_switching
    pid = start_server("DB_SELECTOR" => "1")
    begin
      r = json("GET", "/posts")
      assert_equal "reading", r["role"]
      refute_includes r["titles"], "aftercopy" # served by the replica
      w = http("POST", "/posts?title=selector")
      assert_equal 201, w.code.to_i
      cookie = w["set-cookie"].to_s[/_rusp_last_write=\d+/]
      refute_nil cookie, "a write remembers when it happened"
      mine = json("GET", "/posts", "Cookie" => cookie)
      assert_equal "writing", mine["role"] # reads its own write
      assert_includes mine["titles"], "selector"
      assert_equal "reading", json("GET", "/posts")["role"] # other clients
    ensure
      stop_server(pid)
    end
  end
end
