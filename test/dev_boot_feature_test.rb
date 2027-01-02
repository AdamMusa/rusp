# How fast `rusp server` starts on a fresh app, black-box: `rusp new`
# (SQLite, authentication, the admin and the tools), then `rusp server`.
#
# * The first start (the sources written, the migrations pending) and a
#   second one each answer their first request within a budget (about
#   4.7 s before on a loaded machine; the budgets leave room for one, and
#   catch a return to seconds). "ready in" is said once the app answers
#   HTTP, not when its socket first accepts.
# * The second start writes no sources: tmp/rusp/main.rb is as the first
#   start left it (it writes them again once serving when its boot changed
#   their inputs: the schema the migrations dumped). A change to the app,
#   or any other build, makes the next start write them again.
# * Migrations print their banners and operation lines (-- create_table), without the SQL log lines.
#
#   ruby test/dev_boot_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "socket"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-devboot")
APP = File.join(WORK, "demo")
PORT = (ENV["RUSP_TEST_PORT"] || (8870 + rand(80))).to_i
ENVS = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_ENV" => nil, "RUSP_WORKERS" => nil, "PORT" => PORT.to_s }.freeze
COLD_BUDGET = (ENV["RUSP_DEV_BOOT_COLD_S"] || "8").to_f
WARM_BUDGET = (ENV["RUSP_DEV_BOOT_WARM_S"] || "4").to_f

Minitest.after_run { FileUtils.rm_rf(WORK) unless ENV["RUSP_DEVBOOT_KEEP"] }

out, st = Open3.capture2e(ENVS, RUSP, "new", "demo", chdir: WORK)
raise "rusp new failed:\n#{out}" unless st.success?
# (the first program Fluxpinel runs may compile the framework's C into its
# cache, once per Rusp and Spinel: not timed. `rusp routes` runs the app
# without migrating it; `rusp server` writes the sources again after it.)
out, st = Open3.capture2e(ENVS, RUSP, "routes", chdir: APP)
raise "rusp routes failed:\n#{out}" unless st.success?

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def answers?
  s = Socket.tcp("127.0.0.1", PORT, connect_timeout: 0.2)
  s.write("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
  r = s.read(12).to_s
  s.close
  r.start_with?("HTTP/1.")
rescue SystemCallError, IOError
  false
end

# The newest of the app files the sources' stamp covers (cli/rusp.rb's
# db_sources_stamp: the databases' own files aside).
def newest_app_file
  Dir.glob(File.join(APP, "{app,config,db,lib,public}/**/*"))
     .reject { |f| f.match?(/\.(sqlite3?|db)(-wal|-shm|-journal)?\z/) || !File.file?(f) }
     .map { |f| File.mtime(f) }.max || Time.at(0)
end

# Starts `rusp server`, waits for its first answer, stops it: [seconds to
# the first answer, its output].
def boot(tag)
  log = File.join(WORK, "#{tag}.log")
  t0 = now
  pid = Process.spawn(ENVS, RUSP, "server", chdir: APP, out: log, err: [:child, :out], pgroup: true)
  first = nil
  until first || now - t0 > 120
    first = now - t0 if answers?
    sleep 0.005 unless first
  end
  sleep 0.3 # ("ready in" follows the first answer)
  # (once it serves, the server writes the sources again if its boot changed
  # what they come from -- db/schema.rb after the pending migrations -- so the
  # next start finds them current: a server left running a moment)
  stamp = File.join(APP, "tmp/rusp/dev_sources.stamp")
  t1 = now
  # (the stamp can be there already, from `rusp routes`; what it waits for
  # is a stamp as new as the app files the boot wrote, db/schema.rb after
  # the pending migrations: the sources written again beside the app)
  sleep 0.1 until (File.exist?(stamp) && File.mtime(stamp) >= newest_app_file) || now - t1 > 30
  begin
    Process.kill("INT", -pid)
    Timeout.timeout(20) { Process.wait(pid) }
  rescue StandardError
    Process.kill("KILL", -pid) rescue nil
    Process.wait(pid) rescue nil
  end
  text = File.read(log)
  raise "rusp server never answered:\n#{text[-3000..]}" if first.nil?
  [first, text]
end

MAIN = File.join(APP, "tmp/rusp/main.rb")
COLD = boot("cold")
MAIN_AFTER_COLD = File.mtime(MAIN)
sleep 1.1 # (a rewrite would show in the file's time)
WARM = boot("warm")
MAIN_AFTER_WARM = File.mtime(MAIN) # (read now: test_z, which may run first, changes the app)
puts "\n  rusp server on a fresh app: first answer #{COLD[0].round(2)} s (first start), #{WARM[0].round(2)} s (second)"

class DevBootTest < Minitest::Test
  def test_the_first_start_answers_within_its_budget
    assert_operator COLD[0], :<, COLD_BUDGET, COLD[1][-3000..]
  end

  def test_the_second_start_answers_within_its_budget
    assert_operator WARM[0], :<, WARM_BUDGET, WARM[1][-3000..]
  end

  def test_ready_is_said_once_the_app_answers
    [COLD, WARM].each do |secs, text|
      ready = text[/ready in ([\d.]+)(ms|s)\b/]
      assert ready, text[-2000..]
      said = $2 == "s" ? $1.to_f : $1.to_f / 1000
      assert_operator text.index("ready in"), :>, text.index("Listening on").to_i, "ready after the app listens"
      assert_operator said, :<, secs + 2.0, "ready in #{said} s, first answer at #{secs.round(2)} s"
    end
  end

  def test_the_second_start_writes_no_sources
    assert_equal MAIN_AFTER_COLD, MAIN_AFTER_WARM
  end

  def test_migrations_print_no_sql_log_lines
    assert_match "migrated", COLD[1] # (the server's boot step applied them)
    refute_match(/SQL \([\d.]+ms\)\s+CREATE TABLE/, COLD[1])
  end

  # (it changes the app: what the others check is read before the tests run) A change to the app, or another build, and
  # the next start writes the sources again.
  def test_z_a_change_makes_the_next_start_write_the_sources
    model = File.join(APP, "app/models/user.rb")
    File.write(model, File.read(model) + "\n# a change\n")
    boot("changed")
    changed = File.mtime(MAIN)
    refute_equal MAIN_AFTER_COLD, changed
    sleep 1.1
    o, s = Open3.capture2e(ENVS, RUSP, "build", "--sources", chdir: APP) # (another build: no stamp left)
    assert s.success?, o
    refute File.exist?(File.join(APP, "tmp/rusp/dev_sources.stamp"))
    rebuilt = File.mtime(MAIN)
    sleep 1.1
    boot("after-build")
    refute_equal rebuilt, File.mtime(MAIN), "written again after another build"
  end
end
