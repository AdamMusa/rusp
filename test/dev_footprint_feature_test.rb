# What a fresh app costs in development, black-box: `rusp new` (SQLite,
# authentication, the admin and the tools) with a scaffold.
#
# * The db: tasks: the sources are not written again while nothing they
#   come from changed, a stylesheet edit gives Fluxpinel no C to compile
#   again (the asset blobs are files, not C), and each task stays within a
#   time budget (4.4 s became about 0.4 s; the budgets leave room for a
#   loaded machine).
# * `rusp server` with no settings: the master and one web worker, no job
#   runner before the first enqueue, and a memory ceiling for those
#   processes (about 290 MB with eight workers and a runner before; about
#   100 MB now); the dashboard reports each process's private memory and a
#   total that counts the shared pages once; a quiet server is the master
#   alone (the worker stops, and the next request forks it).
#
#   ruby test/dev_footprint_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require "net/http"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-footprint")
APP = File.join(WORK, "demo")
PORT = (ENV["RUSP_TEST_PORT"] || (8790 + rand(80))).to_i
LOG = File.join(WORK, "server.log")
ENVS = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_ENV" => nil, "RUSP_WORKERS" => nil, "RUSP_MIN_WORKERS" => nil, "PORT" => PORT.to_s }.freeze
$server = 0

Minitest.after_run do
  if $server > 0
    begin
      Process.kill("TERM", -$server)
      Timeout.timeout(20) { Process.wait($server) }
    rescue StandardError
      Process.kill("KILL", -$server) rescue nil
    end
  end
  FileUtils.rm_rf(WORK) unless ENV["RUSP_FOOTPRINT_KEEP"]
end

# [output, status, seconds]
def rusp(*args)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  out, st = Open3.capture2e(ENVS, RUSP, *args, chdir: APP)
  [out, st, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0]
end

def rusp!(*args)
  out, st, secs = rusp(*args)
  raise "rusp #{args.join(" ")} failed:\n#{out}" unless st.success?
  [out, secs]
end

out, st = Open3.capture2e(ENVS, RUSP, "new", "demo", chdir: WORK)
raise "rusp new failed:\n#{out}" unless st.success?
rusp!("generate", "scaffold", "Post", "title:string", "body:text")
# (the first db: task may compile the framework's C into Fluxpinel's cache: not timed)
rusp!("db:migrate")

# The objects Fluxpinel compiled the C of a program into (FLUXPINEL_CACHE: the clone's build/fluxpinel/<key>).
def compiled_objects
  Dir.glob(File.join(ROOT, "build/fluxpinel/*/*.so")).sort
end

# pid => [ppid, rss KB] of every process
def process_table
  `ps -axo pid=,ppid=,rss=`.lines.to_h { |l| a = l.split.map(&:to_i); [a[0], [a[1], a[2]]] }
end

# The interpreter's processes under `rusp server` (the CLI's children and theirs).
def app_processes(table, root)
  out = []
  todo = [root]
  until todo.empty?
    p = todo.shift
    table.each { |pid, (ppid, _)| next unless ppid == p; out << pid; todo << pid }
  end
  out
end

def get(path)
  Net::HTTP.start("127.0.0.1", PORT, read_timeout: 60) { |h| h.get(path, { "Accept" => "text/html" }) }
end

class DevFootprintTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  DB_MAIN = File.join(APP, "tmp/rusp/db_main.rb")

  def test_a_db_tasks_reuse_their_sources_and_compile_nothing
    # db: tasks resolve no gems (and install none): no resolution is written, no gems line said
    Dir.glob(File.join(APP, "tmp/rusp/gems_resolution_*")).each { |f| File.delete(f) }
    out, = rusp!("db:migrate") # (the schema file the first one wrote)
    assert_empty Dir.glob(File.join(APP, "tmp/rusp/gems_resolution_*")), "db:migrate resolved the Gemfile"
    refute_match(/^\s*gems\b|Installing|Fetching/, out)
    mtime = File.mtime(DB_MAIN)
    objects = compiled_objects
    out, secs = rusp!("db:migrate")
    assert_match(/nothing to migrate|0 migration/i, out)
    assert_equal mtime, File.mtime(DB_MAIN), "nothing changed: tmp/rusp/db_main.rb is not written again"
    assert_operator secs, :<, 2.0, "db:migrate with nothing changed took #{secs.round(2)} s (budget 2 s; about 0.4 s idle)"
    refute_match "rusp_admin/admin\"", File.read(DB_MAIN), "the db: tasks load the admin's migration, not the admin"
    refute_match "tmp/rusp/importmap", File.read(DB_MAIN)
    refute_match "dev_loop", File.read(DB_MAIN)
    # A stylesheet edit: the sources are written again, and no C changes
    css = File.join(APP, "app/assets/stylesheets/application.css")
    File.write(css, File.read(css) + "\nbody { margin: 0 }\n")
    _, secs = rusp!("db:migrate")
    refute_equal mtime, File.mtime(DB_MAIN), "a change writes the sources again"
    assert_equal objects, compiled_objects, "an asset edit gives Fluxpinel no C to compile"
    assert_operator secs, :<, 3.0, "db:migrate after a stylesheet edit took #{secs.round(2)} s (budget 3 s; it was 4.4 s with the C compiled again)"
  end

  def test_b_rollback_seed_status_and_a_new_migration_in_budget
    rusp!("generate", "migration", "AddSlugToPosts", "slug:string")
    out, secs = rusp!("db:migrate")
    assert_match "AddSlugToPosts: migrated", out
    assert_operator secs, :<, 3.0, "db:migrate of a new migration took #{secs.round(2)} s"
    %w[db:rollback db:migrate db:status db:seed db:status].each do |t|
      _, secs = rusp!(t)
      assert_operator secs, :<, 3.0, "#{t} took #{secs.round(2)} s (budget 3 s)"
    end
  end

  def test_c_the_dev_server_one_worker_no_runner_and_a_memory_ceiling
    $server = Process.spawn(ENVS, RUSP, "server", chdir: APP, out: LOG, err: [:child, :out], pgroup: true)
    deadline = Time.now + 600
    until (get("/up").code.to_i < 500 rescue false)
      raise "the server never answered:\n#{File.binread(LOG)[-3000..]}" if Time.now > deadline
      sleep 0.5
    end
    %w[/ /posts /posts/new /dashboard /admin /up].each { |p| get(p) }
    log = File.binread(LOG).force_encoding(Encoding::UTF_8).scrub
    assert_match "(1 worker(s) x 1 event loops", log
    refute_match "job runner booted", log, "no job runner before the first enqueue"
    table = process_table
    procs = app_processes(table, $server)
    # (the interpreter running tmp/rusp/main.rb: the master and what it forked; not the checks the dev loop runs beside it)
    interp = procs.select { |p| `ps -o command= -p #{p}`.include?(File.join(APP, "tmp/rusp/main.rb")) }
    workers = interp.reject { |p| table[p][0] == $server }
    assert_equal 1, interp.size - workers.size, "one master"
    assert_operator workers.size, :<=, 1, "one web worker: #{workers.size} processes under the master"
    rss_mb = interp.sum { |p| table[p][1] } / 1024.0
    $stderr.puts format("\n  rusp server: %d processes of the app, RSS %.1f MB in all", interp.size, rss_mb)
    # (about 100 MB: the master ~50 MB and its worker; eight workers and a runner were ~290 MB)
    assert_operator rss_mb, :<, 200.0, "the app's processes under rusp server hold #{rss_mb.round(1)} MB (ceiling 200 MB)"
    interp.each { |p| assert_operator table[p][1] / 1024.0, :<, 130.0, "process #{p} holds #{(table[p][1] / 1024.0).round(1)} MB" }
    # the dashboard: each process's private memory, and a total that counts the shared pages once
    sleep 1.2
    data = JSON.parse(get("/dashboard/data/home").body)
    list = data["processes"].to_a.select { |p| p["alive"] }
    refute_empty list, data.keys.inspect
    assert list.all? { |p| p.key?("private") }, list.inspect
    assert list.any? { |p| p["private"].to_i > 0 }, list.inspect
    rss = list.sum { |p| p["rss"].to_i }
    assert_operator data["memory"].to_i, :>, 0
    assert_operator data["memory"].to_i, :<=, rss, "the total counts the shared pages once: never more than the RSS added up"
    page = get("/dashboard").body
    assert_match "<th class=\"n\">Private</th>", page
    assert_match "shared pages once", page
  end

  # A quiet `rusp server` is the master alone: its one worker stops after
  # RUSP_WORKER0_IDLE_S (5 s) without a connection, and the next request
  # forks it again and is served.
  def test_d_a_quiet_dev_server_is_the_master_alone
    master = app_processes(process_table, $server).find { |p| `ps -o command= -p #{p}`.include?(File.join(APP, "tmp/rusp/main.rb")) }
    refute_nil master
    deadline = Time.now + 30
    workers = nil
    until Time.now > deadline
      workers = app_processes(process_table, master)
      break if workers.empty?
      sleep 0.5
    end
    assert_empty workers, "the worker stops when the server is quiet"
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    res = get("/posts")
    secs = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    assert_equal "200", res.code
    assert_operator secs, :<, 2.0, "the first request after a quiet spell (a fork) took #{secs.round(2)} s"
    assert_equal 1, app_processes(process_table, master).size, "the request forked the worker again"
    refute_match(/worker 0 booted.*\n(?m:.*)worker 0 booted/, File.binread(LOG).force_encoding(Encoding::UTF_8).scrub, "a fork after a quiet spell logs no boot line")
  end
end
