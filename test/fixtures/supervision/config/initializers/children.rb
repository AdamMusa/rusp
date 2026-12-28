# App children for the supervision test, by SV_SET (a comma-separated list).
# Each logs what it does; flag files in SV_DIR steer them.
SV_SET = ENV["SV_SET"].to_s.split(",")
$sv_hog = "" # (PagesController#hog)
SV_DIR = ENV["SV_DIR"].to_s

def sv_flag?(name)
  File.exist?(File.join(SV_DIR, name))
end

if SV_SET.include?("policy")
  Rusp.supervise :keeper, restart: :permanent do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  # Returns (status 0) once SV_DIR/transient.done exists: not restarted;
  # dies of a segmentation fault once SV_DIR/segv exists (and removes it).
  Rusp.supervise :once, restart: :transient do |child|
    until child.stopping? || sv_flag?("transient.done")
      if sv_flag?("segv")
        File.delete(File.join(SV_DIR, "segv"))
        SvCrash.sv_segfault
      end
      child.sleep_for(0.1)
    end
  end
  Rusp.supervise :oneshot, restart: :temporary do |child|
    child.sleep_for(0.2) until child.stopping?
  end
end

if SV_SET.include?("strategy")
  Rusp.supervision_group :chain, strategy: :rest_for_one
  Rusp.supervise :conn, group: :chain do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  Rusp.supervise :bridge, group: :chain do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  Rusp.supervise :consumer, group: :chain do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  Rusp.supervision_group :mesh, strategy: :one_for_all
  Rusp.supervise :mesh_a, group: :mesh do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  Rusp.supervise :mesh_b, group: :mesh do |child|
    child.sleep_for(0.2) until child.stopping?
  end
end

if SV_SET.include?("crashy")
  Rusp.supervision_group :flaky, max_restarts: 3, within: 30, cooldown: 2
  # Exits with status 1 at once while SV_DIR/crash exists.
  Rusp.supervise :crasher, group: :flaky do |child|
    raise "crasher: told to crash" if sv_flag?("crash")
    child.sleep_for(0.2) until child.stopping?
  end
end

if SV_SET.include?("heartbeat")
  # Stops beating while SV_DIR/hang exists.
  Rusp.supervise :beater, heartbeat: 1, shutdown: 1 do |child|
    until child.stopping?
      child.alive! unless sv_flag?("hang")
      child.sleep_for(0.1)
    end
  end
end

if SV_SET.include?("shutdown")
  Rusp.supervise :first_up, group: :ordered do |child|
    child.sleep_for(0.1) until child.stopping?
    child.log("stopped")
  end
  Rusp.supervise :second_up, group: :ordered do |child|
    child.sleep_for(0.1) until child.stopping?
    child.log("stopped")
  end
  # Ignores SIGTERM: killed after its 1 s shutdown timeout.
  Rusp.supervise :stubborn, shutdown: 1, group: :ordered do |child|
    while true
      sleep 0.1
    end
  end
end

if SV_SET.include?("nested")
  # outer (one_for_all): outer_a, inner (a nested one_for_one group), outer_z
  Rusp.supervision_group :outer, strategy: :one_for_all, max_restarts: 10, within: 30
  Rusp.supervise :outer_a, group: :outer do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  Rusp.supervision_group :inner, parent: :outer, max_restarts: 1, within: 30, cooldown: 2
  Rusp.supervise :inner_a, group: :inner do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  Rusp.supervise :inner_b, group: :inner do |child|
    child.sleep_for(0.2) until child.stopping?
  end
  Rusp.supervise :outer_z, group: :outer do |child|
    child.sleep_for(0.2) until child.stopping?
  end
end

if SV_SET.include?("steps")
  # A boot step, then a child that waits for it and reports ready late.
  Rusp.boot_step :prepare, group: :services do |step|
    sleep((ENV["SV_STEP_SLEEP"] || "0").to_f)
    raise "prepare: told to fail" if ENV["SV_STEP_FAIL"] == "1"
    File.write(File.join(SV_DIR, "prepared"), "yes")
    step.log("prepared")
  end
  Rusp.supervise :after_prepare, group: :services, ready: 5 do |child|
    child.log(sv_flag?("prepared") ? "saw prepared" : "did not see prepared")
    child.sleep_for(0.5)
    child.log("ready now")
    child.ready!
    child.sleep_for(0.2) until child.stopping?
  end
end

if SV_SET.include?("dynamic")
  # One process per room, started by id from requests (PagesController).
  Rusp.supervision_group :rooms, dynamic: true, max_children: 2 do |child|
    child.log("room #{child.name} up (#{child.arg})")
    child.sleep_for(0.1) until child.stopping? || sv_flag?("done-#{child.name}")
    child.log("room #{child.name} done")
  end
end

if SV_SET.include?("unique")
  # Three processes call the same unique tasks at once: one runs each, the
  # others wait for it and get its result.
  %w[u1 u2 u3].each do |nm|
    Rusp.supervise nm, restart: :temporary do |child|
      r = Rusp.unique_task("once") do
        File.open(File.join(SV_DIR, "once-runs"), "a") { |f| f.puts child.name }
        sleep 4 # (long enough for the test to see it on the dashboard)
      end
      child.log("once: #{r}")
      r = Rusp.unique_task("boom") do
        sleep 0.5
        raise "boom"
      end
      child.log("boom: #{r}")
      # the runner dies in the middle: the others get :error, the key is free
      r = Rusp.unique_task("die") do
        sleep 0.5
        Process.kill("KILL", Rusp::Native.rusp_getpid)
      end
      child.log("die: #{r}")
      r = Rusp.unique_task("die") { File.open(File.join(SV_DIR, "die-again"), "a") { |f| f.puts child.name } }
      child.log("die again: #{r}")
      child.sleep_for(0.2) until child.stopping?
    end
  end
end

# A real segmentation fault (a NULL read), for the tests that crash a
# process the way a native bug does. (A SIGSEGV sent with kill(2) is not
# one: Spinel's fault handler treats a signal that is no fault as nothing.)
module SvCrash
  ffi_source <<~C
    #include <sys/resource.h>
    long sv_segfault(void) { volatile long *p = (volatile long *)0; return *p; }
    /* Lowers this process's descriptor limit to n (its soft limit): the
       tests that run one worker short of descriptors. */
    long sv_set_nofile(long n) {
      struct rlimit r;
      if (getrlimit(RLIMIT_NOFILE, &r) != 0) return -1;
      r.rlim_cur = (rlim_t)n;
      return setrlimit(RLIMIT_NOFILE, &r) == 0 ? n : -1;
    }
  C
  ffi_func :sv_segfault, [], :long
  ffi_func :sv_set_nofile, [:long], :long
end
