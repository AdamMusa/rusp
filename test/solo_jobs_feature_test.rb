# Solo for a database app whose job runner starts lazily
# (lib/rusp/server/lean_master.rb, lean_solo; server.rb, solo_tick): the
# CRUD benchmark app plus a mailer whose mail is delivered by the
# framework's own job (deliver_later), built into build/solo-jobs:
#   * it starts as one process, no master, no runner, no database step;
#   * the first enqueue hands over to the master in the same process, which
#     starts the job runner, and the mail is delivered (the log delivery);
#   * with a job already queued at boot it starts under the master with the
#     runner at once.
#   RUSP_TEST_PORT=8680 ruby test/solo_jobs_feature_test.rb
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"
require "fileutils"
require "json"
require "sqlite3"

ROOT = File.expand_path("..", __dir__)
CRUD = File.join(ROOT, "bench/crud-rusp")
APP_DIR = File.join(ROOT, "build/solo-jobs")
BIN = File.join(APP_DIR, "bin/solo-jobs")
SEED = File.join(ROOT, "bench/crud/seed.sqlite3")

MAILER = <<~RUBY
  class NoticeMailer < Rusp::Mailer
    default from: "noreply@example.com"

    def notice(to)
      mail to: to, subject: "Notice", body: "a notice"
    end
  end
RUBY
CONTROLLER = <<~RUBY
  class NoticesController < ApplicationController
    def create
      NoticeMailer.new.notice("ann@example.com").deliver_later
      head :accepted
    end
  end
RUBY

STAMP = File.join(APP_DIR, "fixture.stamp")

def app_stale?
  return true unless File.exist?(BIN) && File.exist?(STAMP) && File.read(STAMP) == MAILER + CONTROLLER
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(CRUD, "{app,config,db}/**/*")) + Dir.glob(File.join(ROOT, "{lib,cli}/**/*.rb")) +
         [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

unless File.exist?(SEED)
  abort "bench/crud/seed.sqlite3 missing (ruby bench/crud/seed.rb)" unless system("ruby", File.join(ROOT, "bench/crud/seed.rb"))
end
if app_stale?
  FileUtils.rm_rf(APP_DIR)
  FileUtils.mkdir_p(APP_DIR)
  %w[app config db].each { |d| FileUtils.cp_r(File.join(CRUD, d), APP_DIR) }
  FileUtils.mkdir_p(File.join(APP_DIR, "app/mailers"))
  File.write(File.join(APP_DIR, "app/mailers/notice_mailer.rb"), MAILER)
  File.write(File.join(APP_DIR, "app/controllers/notices_controller.rb"), CONTROLLER)
  routes = File.join(APP_DIR, "config/routes.rb")
  File.write(routes, File.read(routes).sub(/^end\s*\z/, "  post \"/notices\", to: \"notices#create\"\nend\n"))
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", chdir: APP_DIR, out: File::NULL)
  File.write(STAMP, MAILER + CONTROLLER)
end

BASE = (ENV["RUSP_TEST_PORT"] || (8680 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-solo-jobs")

class SoloJobsTest < Minitest::Test
  def start(port, env = {})
    @db = File.join(DIR, "crud-#{port}.sqlite3")
    FileUtils.cp(SEED, @db) unless File.exist?(@db)
    log = File.join(DIR, "server-#{port}.log")
    pid = Process.spawn({ "PORT" => port.to_s, "CRUD_DB" => @db, "SECRET_KEY_BASE" => "j" * 64, "RUSP_SOLO_WATCHDOG" => "0",
                          "RUSP_WORKER0_IDLE_S" => "0" }.merge(env), # (no quiet hand-over to the master alone)
                        [BIN, BIN], out: log, err: log, chdir: DIR, pgroup: true)
    (@groups ||= []) << pid
    Timeout.timeout(30) do
      begin
        TCPSocket.new("127.0.0.1", port).close
      rescue Errno::ECONNREFUSED
        sleep 0.05
        retry
      end
    end
    [pid, log]
  end

  def teardown
    (@groups || []).each { |g| Process.kill("KILL", -g) rescue nil }
  end

  def stop(pid)
    Process.kill("TERM", pid)
    Timeout.timeout(20) { Process.wait2(pid) }[1]
  rescue StandardError
    Process.kill("KILL", pid) rescue nil
    nil
  end

  def kids(pid) = `pgrep -P #{pid}`.split.map(&:to_i)

  def post(port, path)
    s = TCPSocket.new("127.0.0.1", port)
    s.write("POST #{path} HTTP/1.1\r\nHost: localhost\r\nAccept: application/json\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    r = Timeout.timeout(10) { s.read }
    s.close
    r[%r{\AHTTP/1\.1 (\d+)}, 1].to_i
  end

  # Jobs still queued or running in db (a finished job's row is deleted).
  def jobs_left(db)
    d = SQLite3::Database.new(db, readonly: true)
    d.busy_timeout = 5000
    n = d.execute("SELECT count(*) FROM rusp_jobs WHERE status IN ('ready', 'running')").first.first
    d.close
    n
  end

  def test_one_process_until_the_first_enqueue_then_the_master_runs_the_job
    port = BASE
    pid, log = start(port)
    begin
      assert_equal [], kids(pid), "one process: no master, no job runner, no database step"
      assert_equal 202, post(port, "/notices")
      Timeout.timeout(20) { sleep 0.1 until File.read(log).include?("subject=\"Notice\"") }
      assert_match(/solo: a job was queued; the master takes over with the job runner/, File.read(log))
      assert_operator kids(pid).size, :>=, 1, "the master's children: worker 0 and the runner"
      Timeout.timeout(10) { sleep 0.05 until jobs_left(@db) == 0 } # (the row goes once the mail is out)
      assert_equal 202, post(port, "/notices"), "served under the master"
      Timeout.timeout(20) { sleep 0.1 until File.read(log).scan("subject=\"Notice\"").size == 2 }
      st = stop(pid)
      assert st&.success?, "the master exits 0"
      refute_match(/crashed|database setup failed/, File.read(log))
    ensure
      Process.kill("KILL", pid) rescue nil
    end
  end

  def test_a_job_queued_at_boot_starts_the_master_with_the_runner
    port = BASE + 1
    pid, log = start(port) # (its setup makes the job tables)
    assert_equal [], kids(pid)
    stop(pid)
    # a mail left queued (its server stopped before a runner took it)
    args = { "from" => "noreply@example.com", "to" => "ann@example.com", "subject" => "Notice", "body" => "a notice",
             "content_type" => nil, "html" => nil, "text" => nil, "cc" => nil, "bcc" => nil, "reply_to" => nil,
             "attachments" => "[]" }
    d = SQLite3::Database.new(@db)
    d.busy_timeout = 5000
    d.execute("INSERT INTO rusp_jobs (class_name, args, run_at, created_at) VALUES (?, ?, ?, ?)",
              ["Rusp::MailDeliveryJob", JSON.generate(args), Time.now.to_i, Time.now.to_i])
    d.close
    File.write(log, "")
    pid, log = start(port)
    begin
      Timeout.timeout(20) { sleep 0.1 until File.read(log).include?("subject=\"Notice\"") }
      refute_match(/solo: a job was queued/, File.read(log), "under the master from the start")
      assert_operator kids(pid).size, :>=, 1
      Timeout.timeout(10) { sleep 0.05 until jobs_left(@db) == 0 } # (the row goes once the mail is out)
    ensure
      stop(pid)
    end
  end
end
