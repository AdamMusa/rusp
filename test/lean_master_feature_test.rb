# The lean master (lib/rusp/server/lean_master.rb), black-box against
# examples/hello as `rusp build` compiles it (the fixed tree, no database):
#   * the master is a small process; worker 0 serves;
#   * a burst forks every worker, each booting afresh; once quiet the
#     server is the master alone, and the next request is served;
#   * a worker killed is replaced and the server keeps answering; the
#     master killed, a worker runs the program again on the same socket;
#   * SIGHUP runs the new binary on the same socket and the master keeps
#     its pid; SIGTERM stops everything and the master exits 0;
#   * RUSP_LEAN_MASTER=0 gives the master in Ruby, a larger process;
#   * a database app (examples/notes, when built) runs its database boot
#     step and serves under it, and stops cleanly;
#   * solo (the default for hello): one process serves and stops; under
#     load, on SIGHUP, after a crash and after a quiet spell it runs the
#     program again in the same process (the master, a new binary, the
#     master, the master alone), keeping its pid.
#   RUSP_TEST_PORT=8700 ruby test/lean_master_feature_test.rb [build/hello-lean]
require "minitest/autorun"
require "socket"
require "timeout"
require "tmpdir"
require "etc"

ROOT = File.expand_path("..", __dir__)
APP = File.join(ROOT, "examples/hello/app.rb")
BIN = File.expand_path(ARGV.shift || File.join(ROOT, "build/hello-lean"))

def hello_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = [APP] + Dir.glob(File.join(ROOT, "lib/**/*.rb")) + [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if hello_stale?
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", APP, "-o", BIN, out: File::NULL)
end

NOTES = File.join(ROOT, "examples/notes/bin/notes")
BASE = (ENV["RUSP_TEST_PORT"] || (8700 + rand(40))).to_i
DIR = Dir.mktmpdir("rusp-lean-master")

class LeanMasterTest < Minitest::Test
  def start(port, env = {})
    log = File.join(DIR, "server-#{port}.log")
    # (the master's own behaviour: RUSP_SOLO=0; the solo tests below set it to 1)
    pid = Process.spawn({ "PORT" => port.to_s, "SECRET_KEY_BASE" => "e" * 64, "RUSP_ELASTIC_LOG" => "1", "RUSP_SOLO" => "0" }.merge(env),
                        [BIN, BIN], out: log, err: log, chdir: DIR, pgroup: true)
    (@groups ||= []) << pid # (teardown: whatever of it is left -- a solo server's watchdog)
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
    Timeout.timeout(15) { Process.wait(pid) }
  rescue StandardError
    Process.kill("KILL", pid) rescue nil
  end

  def kids(pid) = `pgrep -P #{pid}`.split.map(&:to_i)

  def get(port, path = "/")
    s = TCPSocket.new("127.0.0.1", port)
    s.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
    r = s.read
    s.close
    [r[9, 3], r.split("\r\n\r\n", 2)[1].to_s]
  end

  # phys_footprint in KB (macOS); nil elsewhere.
  def footprint_kb(pid)
    return nil unless RUBY_PLATFORM.include?("darwin")
    out = `footprint -p #{pid} --noCategories -f bytes 2>/dev/null`
    b = out[/phys_footprint: (\d+) B/, 1]
    b && b.to_i / 1024
  end

  def test_the_master_is_small_and_worker_zero_serves
    port = BASE
    pid, log = start(port)
    begin
      assert_equal "200", get(port)[0]
      assert_equal ["200", '{"id":"42","name":"User 42"}'], get(port, "/users/42")
      assert_equal 1, kids(pid).size, "the master and worker 0"
      assert_match(/worker 0 booted \(pid \d+\)/, File.read(log))
      assert_match(/\[rusp #{pid}\] Rusp .* listening on/, File.read(log), "the master logs the boot line")
      fp = footprint_kb(pid)
      wfp = footprint_kb(kids(pid).first)
      if fp && wfp
        assert_operator fp, :<, wfp, "the master (#{fp} KB) is smaller than the worker (#{wfp} KB)"
      end
    ensure
      stop(pid)
    end
  end

  # Connections one worker carries fork no other (each would sit idle at a
  # process's footprint); a load that saturates it forks what the elastic
  # controller's probe asks for; quiet again, the master alone serves the
  # next request with a worker 0 forked for it.
  def test_a_saturating_load_grows_then_the_master_alone_serves_the_next_request
    port = BASE + 1
    pid, log = start(port, "RUSP_WORKER_IDLE_S" => "1", "RUSP_WORKER0_IDLE_S" => "2")
    begin
      socks = Array.new(24) { TCPSocket.new("127.0.0.1", port) }
      socks.each { |c| c.write("GET /json HTTP/1.1\r\nHost: localhost\r\n\r\n") }
      socks.each { |c| assert_match(%r{\AHTTP/1.1 200}, c.readpartial(4096)) }
      sleep 1
      assert_equal 1, kids(pid).size, "24 connections one worker carries fork no other"
      socks.each(&:close)
      # (On a machine loaded past its cores the clients may not keep one loop
      # saturated for long: they are given 15 s.)
      load = hammer(port, [Etc.nprocessors * 2, 8].max, 15)
      Timeout.timeout(25) { sleep 0.1 until kids(pid).size > 1 }
      assert_match(/on-demand: elastic target; \d+ worker\(s\) forked/, File.read(log))
      load.each { |k| Process.wait(k) }
      Timeout.timeout(40) { sleep 0.2 until kids(pid).empty? }
      st, body = Timeout.timeout(10) { get(port, "/json") }
      assert_equal "200", st, "the first request after the quiet spell is served"
      assert_equal '{"message":"Hello, World!"}', body
      assert_equal 1, kids(pid).size
      refute_match(/exited \(/, File.read(log), "nothing crashed")
    ensure
      stop(pid)
    end
  end

  # The boot runs with the collector's floor at 2 MB (no collection while
  # booting); the event loop's collections then leave RUSP_GC_HEADROOM_KB
  # (512 KB) past what survived, so a worker's heap is its live set plus
  # about that, not plus 2 MB. The room is paced: a load whose collections
  # take more than RUSP_GC_SHARE permille of the loop's CPU (a pipelined
  # hello: cheap requests, fast garbage) gets up to four times it. An
  # operator's SPINEL_GC_THRESHOLD_KB is kept.
  def test_the_loop_collects_with_its_own_paced_room_unless_the_operator_named_a_floor
    cases = [[{ "RUSP_GC_SHARE" => "0" }, ->(t) { t < 1.5 }, "a fixed 512 KB room"],
             [{}, ->(t) { t >= 1.0 && t < 3.0 }, "paced up to 2 MB under a fast allocating load"],
             [{ "SPINEL_GC_THRESHOLD_KB" => "4096" }, ->(t) { t >= 4.0 }, "the operator's 4 MB"]]
    cases.each_with_index do |(env, ok, what), k|
      port = BASE + 30 + k
      pid, log = start(port, { "SPINEL_GC_STATS" => "1", "RUSP_WORKER0_IDLE_S" => "0" }.merge(env))
      begin
        s = TCPSocket.new("127.0.0.1", port)
        400.times do
          s.write("GET /users/42 HTTP/1.1\r\nHost: localhost\r\n\r\n" * 50)
          buf = +""
          buf << s.readpartial(262_144) until buf.scan("User 42").size >= 50
        end
        s.close
      ensure
        stop(pid)
      end
      worker = File.read(log).lines.grep(/^\[gc\] \d+ collections/).map { |l| [l[/(\d+) collections/, 1].to_i, l[/trigger ([\d.]+) MB/, 1].to_f] }.max_by(&:first)
      refute_nil worker, "the worker's collector reported (#{what})"
      assert_operator worker[0], :>, 0, "it collected under load (#{what})"
      assert ok.call(worker[1]), "trigger #{worker[1]} MB: #{what}"
    end
  end

  def test_a_killed_worker_is_replaced
    port = BASE + 2
    pid, log = start(port, "RUSP_WORKER0_IDLE_S" => "0")
    begin
      assert_equal "200", get(port)[0]
      w = kids(pid).first
      Process.kill("KILL", w)
      Timeout.timeout(10) { sleep 0.05 until (k = kids(pid)).size == 1 && k.first != w }
      assert_equal "200", get(port)[0]
      assert_match(/worker 0 \(pid #{w}\) exited \(signal 9\)/, File.read(log))
    ensure
      stop(pid)
    end
  end

  def test_sighup_reloads_on_the_same_socket_and_sigterm_stops_cleanly
    port = BASE + 3
    pid, log = start(port, "RUSP_WORKER0_IDLE_S" => "0")
    begin
      assert_equal "200", get(port)[0]
      old = kids(pid)
      Process.kill("HUP", pid)
      Timeout.timeout(60) { sleep 0.2 until File.read(log).include?("reloaded; asked") }
      Timeout.timeout(20) { sleep 0.2 until (kids(pid) & old).empty? }
      assert_equal "200", get(port)[0]
      Process.kill("TERM", pid)
      _, st = Timeout.timeout(20) { Process.wait2(pid) }
      assert st.success?, "the master exits 0"
      assert_match(/shut down cleanly/, File.read(log))
    ensure
      Process.kill("KILL", pid) rescue nil
    end
  end

  def test_rusp_lean_master_0_keeps_the_master_in_ruby
    return skip("footprint is macOS's") unless RUBY_PLATFORM.include?("darwin")
    port = BASE + 4
    pid, = start(port)
    lean = begin
      get(port)
      footprint_kb(pid)
    ensure
      stop(pid)
    end
    pid, = start(port + 1, "RUSP_LEAN_MASTER" => "0")
    ruby = begin
      assert_equal "200", get(port + 1)[0]
      footprint_kb(pid)
    ensure
      stop(pid)
    end
    assert_operator lean + 300, :<, ruby, "the lean master (#{lean} KB) against the master in Ruby (#{ruby} KB)"
  end
  def test_a_database_app_sets_its_database_up_in_a_process_of_its_own
    return skip("examples/notes is not built") unless File.exist?(NOTES)
    port = BASE + 6
    log = File.join(DIR, "notes-#{port}.log")
    env = { "PORT" => port.to_s, "DATABASE_PATH" => File.join(DIR, "notes.sqlite3"), "RUSP_ENV" => "production",
            "SECRET_KEY_BASE" => "s" * 64, "RUSP_WORKERS" => "2" }
    pid = Process.spawn(env, [NOTES, NOTES], out: log, err: log, chdir: DIR)
    begin
      Timeout.timeout(60) do
        begin
          TCPSocket.new("127.0.0.1", port).close
        rescue Errno::ECONNREFUSED
          sleep 0.05
          retry
        end
      end
      assert_match(/\A[23]\d\d\z/, get(port)[0], "notes answers")
      assert_match(/boot step database: done in \d+ ms/, File.read(log))
      assert File.exist?(File.join(DIR, "notes.sqlite3")), "the step created the database"
      fp = footprint_kb(pid)
      wfp = kids(pid).map { |k| footprint_kb(k) }.compact.max
      assert_operator fp, :<, wfp, "the master (#{fp} KB) against its largest child (#{wfp} KB)" if fp && wfp
      Process.kill("TERM", pid)
      _, st = Timeout.timeout(30) { Process.wait2(pid) }
      assert st.success?, "the master exits 0"
      assert_match(/shut down cleanly/, File.read(log))
    ensure
      Process.kill("KILL", pid) rescue nil
    end
  end

  def test_a_stop_answers_a_request_sent_on_a_connection_accepted_before_it
    port = BASE + 7
    pid, _log = start(port)
    begin
      assert_equal "200", get(port)[0]
      waiting = TCPSocket.new("127.0.0.1", port) # accepted; its request comes after the stop
      sleep 0.2
      Process.kill("TERM", pid)
      sleep 0.3 # the worker is draining by now
      waiting.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
      r = begin
        waiting.read.to_s
      rescue Errno::ECONNRESET
        ""
      end
      assert r.start_with?("HTTP/1.1 200"), "the request was dropped: #{r.inspect}"
      assert_match(/\r\nconnection: close\r\n/i, r, "and the connection closes after it")
      Timeout.timeout(15) { Process.wait(pid) }
    ensure
      stop(pid) rescue nil
    end
  end

  def solo_start(port, env = {})
    start(port, { "RUSP_SOLO" => "1" }.merge(env))
  end

  # A solo server's watchdog: its one child while it serves alone, small.
  def watchdog(pid)
    Timeout.timeout(10) { sleep 0.02 until kids(pid).size == 1 }
    kids(pid).first
  end

  # macOS: a process's footprint (phys_footprint, the kernel's count) in KB.
  def footprint_kb(pid)
    out = IO.popen(["footprint", "-p", pid.to_s, "--noCategories", "-f", "bytes"], err: File::NULL, &:read).to_s
    out[/phys_footprint: (\d+) B/, 1].to_i / 1024
  end

  # On macOS arm64 the watchdog gives back what the system's libraries
  # set up before its constructor ran (lean_master.rb, lm_wd_shed): a
  # bare process is ~1.1 MB of footprint, the watchdog ~0.3 MB.
  def assert_watchdog_shed(w)
    return unless RUBY_PLATFORM.include?("arm64-darwin") || RUBY_PLATFORM.include?("aarch64-darwin")
    fp = 0
    Timeout.timeout(5) do
      loop do
        fp = footprint_kb(w)
        break if fp > 0 && fp < 512
        sleep 0.05
      end
    end
  rescue Timeout::Error
    flunk "the watchdog did not shed its libraries' memory (#{fp} KB of footprint)"
  end

  # rusp build on macOS binds each import to the system library that
  # exports it (cli/rusp.rb, libsystem_parts): dyld then finds it there
  # instead of searching every library libSystem re-exports.
  def test_macos_imports_are_bound_to_the_libraries_that_export_them
    return skip("macOS only") unless RUBY_PLATFORM.include?("darwin")
    from = `dyld_info -imports #{BIN}`.scan(/\(from (\S+)\)/).flatten
    assert_operator from.size, :>, 100
    assert_operator from.count("libsystem_c"), :>, 50, "libc's functions bound to libsystem_c"
    assert_operator from.count("libSystem"), :<, 10, "few left to libSystem's search"
    assert_equal "200", begin
      port = BASE + 15
      pid, = start(port)
      get(port)[0]
    ensure
      stop(pid) if pid
    end
  end

  def test_solo_one_process_serves_and_stops
    port = BASE + 8
    pid, log = solo_start(port)
    begin
      assert_equal ["200", '{"id":"42","name":"User 42"}'], get(port, "/users/42")
      w = watchdog(pid)
      rss = `ps -o rss= -p #{w}`.to_i
      assert_operator rss, :<, 2048, "the watchdog is small (#{rss} KB): an empty process"
      assert_watchdog_shed(w)
      assert_match(/\[rusp #{pid}\] Rusp .* listening on/, File.read(log))
      Process.kill("TERM", pid)
      _, st = Timeout.timeout(20) { Process.wait2(pid) }
      assert st.success?, "it exits 0"
      assert_match(/shut down cleanly/, File.read(log))
      Timeout.timeout(5) { sleep 0.05 while (Process.kill(0, w) rescue false) && `ps -o stat= -p #{w}`.strip !~ /Z/ }
    ensure
      Process.kill("KILL", pid) rescue nil
    end
  end

  # Keep-alive clients sending as fast as the answers come back (64
  # pipelined at a time, so the client's own cost does not cap the rate),
  # from processes of their own, for secs seconds.
  def hammer(port, procs, secs)
    Array.new(procs) do
      fork do
        s = TCPSocket.new("127.0.0.1", port)
        t_end = Process.clock_gettime(Process::CLOCK_MONOTONIC) + secs
        while Process.clock_gettime(Process::CLOCK_MONOTONIC) < t_end
          begin
            s.write("GET /json HTTP/1.1\r\nHost: localhost\r\n\r\n" * 64)
            buf = +""
            buf << s.readpartial(262_144) until buf.scan('"Hello, World!"}').size >= 64
          rescue EOFError, SystemCallError # (closed across the hand-over: a new connection)
            s.close
            s = TCPSocket.new("127.0.0.1", port)
          end
        end
        exit!(0)
      rescue StandardError
        exit!(1)
      end
    end
  end

  # Connections alone do not hand over (one loop carries them); a load
  # that saturates the loop does.
  def test_solo_hands_over_to_the_master_under_load
    port = BASE + 9
    pid, log = solo_start(port)
    begin
      socks = Array.new(24) { TCPSocket.new("127.0.0.1", port) }
      socks.each { |c| c.write("GET /json HTTP/1.1\r\nHost: localhost\r\n\r\n") }
      socks.each { |c| assert_match(%r{\AHTTP/1.1 200}, c.readpartial(4096)) }
      sleep 1
      refute_match(/the master takes over/, File.read(log), "24 quiet connections stay with the solo process")
      assert_equal 1, kids(pid).size, "only the watchdog beside it"
      load = hammer(port, [Etc.nprocessors * 2, 8].max, 8)
      # Keep-alive requests go on across the hand-over: the old generation
      # answers the next request on each connection it took over (closing
      # it), where it used to lose its event queue in the fork and leave
      # them unanswered. Each connection sends again as soon as it has its
      # answer, and opens a new one after a close.
      t_end = Time.now + 20
      closes = 0
      until (File.read(log).include?("the master takes over") && closes >= socks.size) || Time.now > t_end
        socks.each_with_index do |c, i|
          c.write("GET /json HTTP/1.1\r\nHost: localhost\r\n\r\n")
          r = +""
          Timeout.timeout(5) { r << c.readpartial(4096) until r.include?('"Hello, World!"}') }
          assert_match(%r{\AHTTP/1.1 200}, r, "a keep-alive request across the hand-over")
          next unless r =~ /^Connection: close\r$/i
          closes += 1
          c.close
          socks[i] = TCPSocket.new("127.0.0.1", port)
        end
      end
      assert_match(/the master takes over/, File.read(log))
      Timeout.timeout(20) { sleep 0.1 until kids(pid).any? { |k| `ps -o command= -p #{k}`.include?("hello") } }
      load.each { |k| Process.wait(k) }
      socks.each(&:close)
      Timeout.timeout(20) { sleep 0.1 until get(port, "/json")[0] == "200" }
      assert_match(/\[rusp #{pid}\] worker 0 booted/, File.read(log), "the same pid is the master now")
      refute_match(/crashed/, File.read(log))
    ensure
      stop(pid)
    end
  end

  def test_solo_sighup_runs_the_new_binary_in_the_same_process
    port = BASE + 10
    pid, log = solo_start(port, "RUSP_WORKER0_IDLE_S" => "0")
    begin
      assert_equal "200", get(port)[0]
      Process.kill("HUP", pid)
      Timeout.timeout(60) { sleep 0.2 until File.read(log).include?("reloaded; the previous process") }
      assert_equal "200", get(port)[0]
      Timeout.timeout(20) { sleep 0.2 until kids(pid).size == 1 } # (the old generation drained and was reaped; the watchdog stays)
      Process.kill("TERM", pid)
      _, st = Timeout.timeout(20) { Process.wait2(pid) }
      assert st.success?
    ensure
      Process.kill("KILL", pid) rescue nil
    end
  end

  def test_solo_after_a_crash_serves_under_the_master
    port = BASE + 11
    pid, log = solo_start(port, "RUSP_WORKER0_IDLE_S" => "0")
    begin
      assert_equal "200", get(port)[0]
      Process.kill("SEGV", pid)
      Timeout.timeout(20) { sleep 0.05 until kids(pid).size == 1 }
      assert_equal "200", Timeout.timeout(10) { get(port)[0] }
      assert_match(/solo: the process crashed \(signal 11\)/, File.read(log))
      w = kids(pid).first
      Process.kill("KILL", w) # (and the master replaces its worker from now on)
      Timeout.timeout(10) { sleep 0.05 until (k = kids(pid)).size == 1 && k.first != w }
      assert_equal "200", get(port)[0]
    ensure
      stop(pid)
    end
  end

  def test_solo_after_a_quiet_spell_is_the_master_alone
    port = BASE + 12
    pid, log = solo_start(port, "RUSP_WORKER0_IDLE_S" => "1")
    begin
      assert_equal "200", get(port)[0]
      begin
        Timeout.timeout(20) { sleep 0.1 until File.read(log).include?("solo: the master alone") }
      rescue Timeout::Error
        flunk "no quiet hand-over in 20 s (kids #{kids(pid).inspect}):\n#{File.read(log)}\n#{`sample #{pid} 1 2>/dev/null`[0, 4000]}"
      end
      Timeout.timeout(10) { sleep 0.05 until kids(pid).empty? } # (the master supervises: the watchdog left)
      st, body = Timeout.timeout(10) { get(port, "/json") }
      assert_equal "200", st, "the next request forks worker 0, which serves it"
      assert_equal '{"message":"Hello, World!"}', body
      assert_equal 1, kids(pid).size
    ensure
      stop(pid)
    end
  end

  def test_solo_a_stop_answers_a_request_sent_on_a_connection_accepted_before_it
    port = BASE + 13
    pid, _log = solo_start(port)
    begin
      assert_equal "200", get(port)[0]
      waiting = TCPSocket.new("127.0.0.1", port)
      sleep 0.2
      Process.kill("TERM", pid)
      sleep 0.3
      waiting.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
      r = begin
        waiting.read.to_s
      rescue Errno::ECONNRESET
        ""
      end
      assert r.start_with?("HTTP/1.1 200"), "the request was dropped: #{r.inspect}"
      Timeout.timeout(15) { Process.wait(pid) }
    ensure
      stop(pid) rescue nil
    end
  end

  # The master killed without a word: its workers drain, and the first to
  # notice runs the program again on the same socket, so the server
  # answers again within a second or two instead of not at all.
  def test_a_killed_master_is_succeeded_on_the_same_socket
    port = BASE + 15
    pid, log = start(port, "RUSP_WORKER0_IDLE_S" => "0")
    heir = nil
    begin
      assert_equal "200", get(port)[0]
      w = kids(pid).first
      Process.kill("KILL", pid)
      Process.wait(pid)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Timeout.timeout(10) { sleep 0.02 until File.read(log) =~ /the master \(pid #{pid}\) is gone; draining, pid (\d+) serves in its place/ }
      heir = File.read(log)[/pid (\d+) serves in its place/, 1].to_i
      st = Timeout.timeout(10) do
        loop do
          r = begin
            get(port, "/json")[0]
          rescue SystemCallError, NoMethodError
            nil
          end
          break r if r
          sleep 0.01
        end
      end
      ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000
      assert_equal "200", st
      assert_operator ms, :<, 3000, "served again #{ms.round} ms after the master's death"
      Timeout.timeout(15) { sleep 0.05 while (Process.kill(0, w) rescue false) } # (the old worker drained and exited)
      assert_equal "200", get(port, "/json")[0], "the successor serves alone"
    ensure
      if heir && heir > 0
        Process.kill("TERM", heir) rescue nil
        Timeout.timeout(15) { sleep 0.05 while (Process.kill(0, heir) rescue false) } rescue Process.kill("KILL", heir)
      end
    end
  end

  def test_solo_killed_with_sigkill_its_watchdog_serves
    port = BASE + 14
    pid, log = solo_start(port, "RUSP_WORKER0_IDLE_S" => "0")
    begin
      assert_equal "200", get(port)[0]
      w = watchdog(pid)
      assert_watchdog_shed(w) # (what restarts the server below is the shed watchdog)
      Process.kill("KILL", pid)
      Process.wait(pid)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      st = Timeout.timeout(10) do
        loop do
          r = begin
            get(port, "/json")[0]
          rescue SystemCallError, NoMethodError
            nil
          end
          break r if r
          sleep 0.002
        end
      end
      ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0) * 1000
      assert_equal "200", st
      assert_operator ms, :<, 2000, "served again in #{ms.round(1)} ms"
      assert_match(/was killed; its watchdog runs the program again on the same socket/, File.read(log))
      watchdog(w) # (the watchdog serves solo now, watched by a watchdog of its own)
      pid = w
    ensure
      stop(pid)
    end
  end
end
