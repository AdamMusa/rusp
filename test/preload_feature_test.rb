# The app's preloader (cli/preload.rb, cli/preload_client.c,
# cli/preload_server.rb), black-box through exe/rusp on a fresh app:
#
# * A command run with RUSP_PRELOAD=1 starts it; the next command goes to
#   it through the native client and runs in its fork (RUSP_PRELOADED is
#   set in the app's process), well within a generous bound.
# * Nothing stale: a route added to config/routes.rb is in the next
#   `rusp routes` (a kept answer is for the app as it was); a new
#   migration is applied by the next db:migrate, and the one after says
#   nothing is left.
# * Errors reach the terminal with their exit status: a failing runner, an
#   unknown generator.
# * RUSP_PRELOAD=0 runs a command without it; CI set starts none.
# * `rusp server` a second time starts on the app loaded ahead of time and
#   serves the app as it is: an edited page shows the edit.
# * A plain `rusp server` while its server runs says where to open it.
# * `rusp stop` stops it, and the commands run without it again.
#
#   ruby test/preload_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "socket"
require "timeout"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "exe/rusp")
WORK = Dir.mktmpdir("rusp-preload")
APP = File.join(WORK, "demo")
PORT = (ENV["RUSP_TEST_PORT"] || (8950 + rand(40))).to_i
ENVS = { "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_ENV" => nil, "RUSP_WORKERS" => nil, "PORT" => nil, "CI" => nil,
         "RUSP_PRELOAD" => nil, "RUSP_PRELOAD_DEBUG" => "1" }.freeze
BOUND = (ENV["RUSP_PRELOAD_BOUND_S"] || "3").to_f # (a warm command takes milliseconds; room for a loaded machine)

def now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def rusp(*args, env: {})
  Open3.capture3(ENVS.merge(env), RUSP, *args, chdir: APP)
end

def preloader_pid
  f = File.join(APP, "tmp/rusp_preload/pid")
  File.exist?(f) ? File.read(f).to_i : 0
end

def log
  f = File.join(APP, "tmp/rusp_preload/log")
  File.exist?(f) ? File.read(f) : ""
end

def listening?
  File.socket?(File.join(APP, "tmp/rusp_preload/sock")) &&
    begin
      Dir.chdir(APP) { UNIXSocket.new("tmp/rusp_preload/sock").close } # (relative: a temporary folder's path can be longer than a socket's)
      true
    rescue SystemCallError
      false
    end
end

def wait_for(secs)
  t = now
  sleep 0.05 until yield || now - t > secs
  yield
end

Minitest.after_run do
  pid = preloader_pid
  Process.kill("TERM", pid) if pid > 0 && (Process.kill(0, pid) rescue false)
  FileUtils.rm_rf(WORK) unless ENV["RUSP_PRELOAD_KEEP"]
end

out, st = Open3.capture2e(ENVS, RUSP, "new", "demo", chdir: WORK)
raise "rusp new failed:\n#{out}" unless st.success?
# (without a terminal nothing starts it: RUSP_PRELOAD=1 does)
o, e, s = rusp("db:migrate")
raise "db:migrate failed:\n#{o}#{e}" unless s.success?
raise "a preloader started without a terminal or RUSP_PRELOAD=1" if wait_for(1.5) { listening? }
o, e, s = rusp("db:migrate", env: { "RUSP_PRELOAD" => "1" })
raise "db:migrate failed:\n#{o}#{e}" unless s.success?
raise "no preloader after a command with RUSP_PRELOAD=1:\n#{log}" unless wait_for(60) { listening? }

def answers?(body = nil)
  s = Socket.tcp("127.0.0.1", PORT, connect_timeout: 0.2)
  s.write("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
  r = body ? s.read.to_s : s.read(12).to_s
  s.close
  body ? r : r.start_with?("HTTP/1.")
rescue SystemCallError, IOError
  body ? "" : false
end

# `rusp server -p PORT` until its first answer: [seconds, the page, output].
def serve(tag)
  out = File.join(WORK, "#{tag}.log")
  t0 = now
  pid = Process.spawn(ENVS, RUSP, "server", "-p", PORT.to_s, chdir: APP, out: out, err: [:child, :out], pgroup: true)
  first = nil
  until first || now - t0 > 120
    first = now - t0 if answers?
    sleep 0.002 unless first
  end
  page = answers?(true)
  begin
    Process.kill("INT", -pid)
    Timeout.timeout(20) { Process.wait(pid) }
  rescue StandardError
    Process.kill("KILL", -pid) rescue nil
    Process.wait(pid) rescue nil
  end
  [first, page, File.read(out)]
end

class PreloadTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def test_a_the_next_command_runs_in_the_preloader
    t = now
    o, e, s = rusp("runner", "puts ENV['RUSP_PRELOADED'].inspect")
    took = now - t
    assert s.success?, o + e
    assert_equal "\"1\"", o.lines.last.to_s.strip, "run by the preloader's fork"
    o, e, s = rusp("routes")
    assert s.success?, o + e
    t = now
    o2, e, s = rusp("routes")
    assert s.success?, e
    assert_equal o, o2
    assert_operator now - t, :<, BOUND, "a warm `rusp routes` (the runner took #{took.round(2)} s)"
    assert_match(/done in /, e)
  end

  def test_b_a_changed_file_is_picked_up
    rusp("routes")
    routes = File.join(APP, "config/routes.rb")
    File.write(routes, File.read(routes).sub(/^end\s*\z/, "  get \"/preload_probe\", to: \"home#probe\"\nend\n"))
    o, e, s = rusp("routes")
    assert s.success?, o + e
    assert_match "/preload_probe", o
  end

  def test_c_a_new_migration_is_applied_then_nothing_is_left
    o, e, s = rusp("generate", "migration", "CreateWidgets", "name:string")
    assert s.success?, o + e
    o, e, s = rusp("db:migrate")
    assert s.success?, o + e
    assert_match(/CreateWidgets: migrated/, o + e)
    o, e, s = rusp("db:migrate")
    assert s.success?, o + e
    assert_match(/Nothing to migrate/, o)
    o2, = rusp("db:migrate")
    assert_equal o, o2
  end

  def test_d_errors_reach_the_terminal
    o, e, s = rusp("runner", "raise 'preload boom'")
    refute s.success?, o + e
    assert_match "preload boom", o + e
    o, e, s = rusp("generate", "nosuchkind", "Thing")
    refute s.success?, o + e
    assert_match(/unknown generator/, o + e)
  end

  def test_e_rusp_preload_0_runs_without_it
    o, e, s = rusp("runner", "puts ENV['RUSP_PRELOADED'].inspect", env: { "RUSP_PRELOAD" => "0" })
    assert s.success?, o + e
    assert_equal "nil", o.lines.last.to_s.strip
    o, e, s = rusp("runner", "puts ENV['RUSP_PRELOADED'].inspect", env: { "CI" => "true" })
    assert s.success?, o + e
    assert_equal "nil", o.lines.last.to_s.strip, "CI: without it"
  end

  def test_f_server_starts_on_the_app_loaded_ahead_of_time
    first = serve("server-1")
    assert first[0], first[2][-2000..]
    assert wait_for(90) { log.include?("server: app waiting") }, log[-2000..]
    second = serve("server-2")
    assert second[0], second[2][-2000..]
    assert_operator second[0], :<, BOUND, second[2][-2000..]
    assert_match "server: the waiting app", log
    assert_match "200 OK", second[1]
    # an edited page: the waiting app is let go, the edit served
    wait_for(90) { log.scan("server: app waiting").size >= 2 }
    routes = File.join(APP, "config/routes.rb")
    File.write(routes, File.read(routes).sub(/^end\s*\z/, "  root \"preload_probe#index\"\nend\n"))
    FileUtils.mkdir_p(File.join(APP, "app/views/preload_probe"))
    File.write(File.join(APP, "app/controllers/preload_probe_controller.rb"), "class PreloadProbeController < ApplicationController\n  def index; end\nend\n")
    File.write(File.join(APP, "app/views/preload_probe/index.html.erb"), "<p>preload probe page</p>\n")
    third = serve("server-3")
    assert third[0], third[2][-2000..]
    assert_match "preload probe page", third[1], third[2][-2000..]
  end

  def test_f2_a_second_plain_server_says_where_the_app_is_served
    pid = Process.spawn(ENVS, RUSP, "server", "-p", PORT.to_s, chdir: APP, out: File.join(WORK, "f2.log"), err: [:child, :out], pgroup: true)
    assert wait_for(120) { answers? }, File.read(File.join(WORK, "f2.log"))[-2000..]
    sleep 0.5 # ("ready": the port it serves on is noted)
    o, e, s = rusp("server")
    assert s.success?, o + e
    assert_match(/already served at http:\/\/localhost:#{PORT}/, o)
  ensure
    Process.kill("INT", -pid) rescue nil
    Process.wait(pid) rescue nil
  end

  def test_g_rusp_stop_stops_it
    pid = preloader_pid
    o, e, s = rusp("stop")
    assert s.success?, o + e
    assert_match(/Stopped the preloader/, o)
    assert wait_for(20) { !(Process.kill(0, pid) rescue false) }, "preloader #{pid} still running"
    refute listening?
    o, e, s = rusp("runner", "puts ENV['RUSP_PRELOADED'].inspect")
    assert s.success?, o + e
    assert_equal "nil", o.lines.last.to_s.strip
  end
end
