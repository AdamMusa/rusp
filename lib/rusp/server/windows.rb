# Rusp on Windows: no fork, so the server runs as one process (its event
# loops on threads, RUSP_THREADS), and the program started by the user is
# its supervisor. The supervisor starts this same program again as the
# server (RUSP_WORKERS=0), restarts it when it exits abnormally -- at once,
# backing off from 100 ms to 5 s while it keeps dying within a second of
# starting, at most RUSP_MAX_RESTARTS restarts within
# RUSP_MAX_RESTARTS_WITHIN_S, then RUSP_GROUP_COOLDOWN_S down, as the POSIX
# supervisor restarts a worker -- and turns the console's Ctrl-C, Ctrl-Break
# and close into a graceful stop of the server (RUSP_SHUTDOWN_GRACE_MS,
# then it is ended). The server is in a job object that ends it if the
# supervisor itself ends.
#
# Only a Windows build loads this file (`rusp build` requires it there);
# RUSP_WORKERS=0 serves in the started process, unsupervised, as on POSIX.
# docs/windows.md
module Rusp
  module WindowsSupervisor
    ffi_source <<-C
      #ifdef _WIN32
      #include <windows.h>
      #include <stdlib.h>
      #include <string.h>
      #include <stdint.h>
      static HANDLE rusp_ws_stop_ev, rusp_ws_job;
      static volatile LONG rusp_ws_stopping;
      /* The console's events: a graceful stop of the server. For a close,
         log-off or shutdown the system ends this process once the handler
         returns, so it waits for the stop to reach the server first. */
      static BOOL WINAPI rusp_ws_ctrl(DWORD type) {
        InterlockedExchange(&rusp_ws_stopping, 1);
        if (rusp_ws_stop_ev) SetEvent(rusp_ws_stop_ev);
        if (type == CTRL_CLOSE_EVENT || type == CTRL_LOGOFF_EVENT || type == CTRL_SHUTDOWN_EVENT) Sleep(4000);
        return TRUE;
      }
      intptr_t rusp_ws_init(void) {
        rusp_ws_stop_ev = CreateEventW(NULL, TRUE, FALSE, NULL);
        if (!rusp_ws_stop_ev) return -1;
        rusp_ws_job = CreateJobObjectW(NULL, NULL);
        if (rusp_ws_job) {
          JOBOBJECT_EXTENDED_LIMIT_INFORMATION li;
          memset(&li, 0, sizeof li);
          li.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
          SetInformationJobObject(rusp_ws_job, JobObjectExtendedLimitInformation, &li, sizeof li);
        }
        SetConsoleCtrlHandler(rusp_ws_ctrl, TRUE);
        return 0;
      }
      /* name=value in this process's environment, which the server inherits */
      intptr_t rusp_ws_setenv(const char *name, const char *value) {
        return SetEnvironmentVariableA(name, value) ? 0 : -1;
      }
      intptr_t rusp_ws_now_ms(void) { return (intptr_t)GetTickCount64(); }
      /* Starts this program again (its own command line) as the server, in
         its own process group (Ctrl-C reaches only the supervisor, which
         passes it on as Ctrl-Break) and in the job; waits until it exits:
         its exit code. -1: a stop was asked for, and the server stopped
         (gracefully within grace_ms, else ended); -2: it did not start. */
      intptr_t rusp_ws_run(intptr_t grace_ms) {
        if (InterlockedCompareExchange(&rusp_ws_stopping, 0, 0)) return -1;
        STARTUPINFOW si; PROCESS_INFORMATION pi;
        memset(&si, 0, sizeof si); memset(&pi, 0, sizeof pi);
        si.cb = sizeof si;
        wchar_t *cmd = _wcsdup(GetCommandLineW());
        if (!cmd) return -2;
        BOOL ok = CreateProcessW(NULL, cmd, NULL, NULL, TRUE, CREATE_NEW_PROCESS_GROUP | CREATE_SUSPENDED, NULL, NULL, &si, &pi);
        free(cmd);
        if (!ok) return -2;
        if (rusp_ws_job) AssignProcessToJobObject(rusp_ws_job, pi.hProcess);
        ResumeThread(pi.hThread);
        CloseHandle(pi.hThread);
        HANDLE hs[2] = { pi.hProcess, rusp_ws_stop_ev };
        DWORD w = WaitForMultipleObjects(2, hs, FALSE, INFINITE);
        intptr_t r = -1;
        if (w == WAIT_OBJECT_0) {
          DWORD code = 1;
          GetExitCodeProcess(pi.hProcess, &code);
          r = (intptr_t)code;
        } else {
          GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, pi.dwProcessId);
          if (WaitForSingleObject(pi.hProcess, (DWORD)grace_ms) != WAIT_OBJECT_0) TerminateProcess(pi.hProcess, 1);
        }
        CloseHandle(pi.hProcess);
        return r;
      }
      /* 1 when a stop is asked for within ms, else 0 */
      intptr_t rusp_ws_sleep(intptr_t ms) {
        return WaitForSingleObject(rusp_ws_stop_ev, (DWORD)ms) == WAIT_OBJECT_0 ? 1 : 0;
      }
      #else
      #include <stdint.h>
      intptr_t rusp_ws_init(void) { return -1; }
      intptr_t rusp_ws_setenv(const char *name, const char *value) { (void)name; (void)value; return -1; }
      intptr_t rusp_ws_now_ms(void) { return 0; }
      intptr_t rusp_ws_run(intptr_t grace_ms) { (void)grace_ms; return -2; }
      intptr_t rusp_ws_sleep(intptr_t ms) { (void)ms; return 1; }
      #endif
    C
    ffi_func :rusp_ws_init, [], :long
    ffi_func :rusp_ws_setenv, [:str, :str], :long
    ffi_func :rusp_ws_now_ms, [], :long
    ffi_func :rusp_ws_run, [:long], :long, blocking: true
    ffi_func :rusp_ws_sleep, [:long], :long, blocking: true

    def self.env_int(name, default)
      v = ENV[name].to_s
      v.empty? ? default : v.to_i
    end

    # Supervises the server until it stops: the exit status.
    def self.run(cfg)
      return 1 if WindowsSupervisor.rusp_ws_init != 0
      w = ENV["RUSP_WORKERS"].to_s
      # workers asked for become the server's event loops
      WindowsSupervisor.rusp_ws_setenv("RUSP_THREADS", w) if !w.empty? && w.to_i > 0 && ENV["RUSP_THREADS"].to_s.empty?
      WindowsSupervisor.rusp_ws_setenv("RUSP_WORKERS", "0")
      maxr = WindowsSupervisor.env_int("RUSP_MAX_RESTARTS", 5)
      within = WindowsSupervisor.env_int("RUSP_MAX_RESTARTS_WITHIN_S", 10) * 1000
      cooldown = WindowsSupervisor.env_int("RUSP_GROUP_COOLDOWN_S", 10) * 1000
      grace = WindowsSupervisor.env_int("RUSP_SHUTDOWN_GRACE_MS", 10000) + 2000
      Rusp.log("supervising the server process (Windows: one process, #{cfg.threads > 0 ? cfg.threads : Native.rusp_ncpu} event loop(s); restarted if it crashes)")
      backoff = 50
      recent = [0].first(0)
      while true
        started = WindowsSupervisor.rusp_ws_now_ms
        code = WindowsSupervisor.rusp_ws_run(grace)
        return 0 if code == -1 || code == 0 # stopped
        if code == -2
          Rusp.log("could not start the server process")
          return 1
        end
        now = WindowsSupervisor.rusp_ws_now_ms
        recent = recent.select { |t| now - t < within }
        recent << now
        backoff = now - started < 1000 ? (backoff * 2 < 5000 ? backoff * 2 : 5000) : 0
        if recent.length > maxr
          Rusp.log("the server process exited (status #{code}) #{recent.length} times within #{within / 1000}s; retrying in #{cooldown / 1000}s")
          recent = [0].first(0)
          backoff = 50
          return 0 if WindowsSupervisor.rusp_ws_sleep(cooldown) == 1
        else
          Rusp.log("the server process exited (status #{code}); restarting#{backoff > 0 ? " in #{backoff} ms" : ""}")
          return 0 if backoff > 0 && WindowsSupervisor.rusp_ws_sleep(backoff) == 1
          backoff = 50 if backoff == 0
        end
      end
    end
  end

  # (lib/rusp.rb: false everywhere else)
  def self.windows_supervise(cfg)
    return false if cfg.workers == 0
    if ENV["RUSP_ENV"] == "development"
      # (rusp server restarts its own child: one process, its event loops
      # the workers asked for, as the supervised server runs)
      cfg.threads = cfg.workers if cfg.workers > 0 && ENV["RUSP_THREADS"].to_s.empty?
      cfg.workers = 0
      return false
    end
    exit(WindowsSupervisor.run(cfg))
  end
end
