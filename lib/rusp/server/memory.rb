# Rusp::Memory -- the runtime's memory settings and the process's own
# memory reading (docs/performance-memory.md).
#
# Spinel reads its collector settings from the environment before the
# program's first line runs (SPINEL_GC_*), so Rusp's defaults are set
# from a C constructor that runs first, and only where the environment
# does not already name a value: an operator's setting always wins.
#
#   SPINEL_GC_FULL_INTERVAL=2   a full collection every second cycle.
#     Spinel's generational collector runs minor cycles and a full one
#     every 8th (adaptive, up to every 128th), and lets the old generation
#     grow 4 MB past what the last full found live before forcing one.
#     A server worker's live heap is ~1 MB, while a request's garbage
#     includes 20-50 KB page buffers; the ones a minor cycle happens to
#     find in flight are promoted and then stay until the next full: the
#     page benchmark's workers held 3-5x their live heap that way. Every
#     second cycle full cut RSS after load by 45% (page) and 20% (CRUD) at
#     the same CPU per request (the mark of a 1 MB heap is cheap). An app
#     that keeps a large heap per worker (an in-memory cache of hundreds
#     of MB) may want the adaptive cadence back: SPINEL_GC_FULL_INTERVAL=8.
#
#   SPINEL_GC_THRESHOLD_KB=2048   no collection before 2 MB is allocated
#     while the program boots. The runtime starts at 256 KB, which a
#     program's own boot passes: every process collected once while it
#     started (~1 M instructions of a hello server's first response, before
#     it had served anything), and the mark wrote into pages of literals and
#     bitmaps it then kept. When the event loop starts it lowers this floor
#     to its own room (RUSP_GC_HEADROOM_KB, EventLoop), unless the operator
#     named SPINEL_GC_THRESHOLD_KB.
$rusp_recycled = false # this worker is exiting to be replaced (Config#recycle_mb)
$rusp_db_setup = 0 # worker 0 sets the database up before serving: 1 with migrations, 2 without (Rusp.run)
$rusp_db_setup_failed = false
$rusp_db_step = 0 # the supervision tree's database boot step: 1 with migrations, 2 without (Rusp.run)
$rusp_retired = false # this worker is exiting for being idle (Config#min_workers)
$rusp_exit_status = 0 # why this worker exits, when it is to be replaced (Memory::CRASH_STATUS ...)
$rusp_on_demand = false # workers past Config#min_workers start under load and stop when idle
$rusp_eager_retire = false # the default pool: workers past 0 stop after RUSP_WORKER0_IDLE_S of quiet (Supervisor#run)
$rusp_solo_retire = false # a default pool of one worker (development): it stops after RUSP_WORKER0_IDLE_S of quiet too (Supervisor#run)

module Rusp
  module Memory
    ffi_source <<-C
      #include <stdlib.h>
      #include <inttypes.h>
      #include <stdio.h>
      #include <unistd.h>
      #include <poll.h>
      #if defined(__APPLE__)
      #include <mach/mach.h>
      #include <mach/task_info.h>
      #endif

      #if defined(__APPLE__)
      #include <string.h>
      #include <ctype.h>
      /* macOS: once a process has read its time zone, a forked child cannot
         keep it -- every localtime/strftime there (Spinel calls tzset first)
         re-reads and parses the zone file: 100-220 us a call instead of ~1 us
         (a worker posting chat messages spent 40% of its CPU there). A
         zone given as a POSIX rule ("EST5EDT,M3.2.0,M11.1.0", "UTC0") needs no
         file, so the zone the process would use is set as the rule its TZif
         file ends with -- the same offsets for today's rules; only times
         before the zone's last rule change can differ. TZ set to a rule
         already, or RUSP_KEEP_TZ=1: left alone. */
      static void rusp_tz_rule(void) {
        if (getenv("RUSP_KEEP_TZ") != NULL) return;
        const char *tz = getenv("TZ");
        char path[256];
        if (tz == NULL || tz[0] == 0) {
          strcpy(path, "/etc/localtime");
        } else {
          const char *name = tz[0] == ':' ? tz + 1 : tz;
          for (const char *p = name; *p; p++) if (isdigit((unsigned char)*p)) return; /* a rule */
          if (name[0] == '/') snprintf(path, sizeof path, "%s", name);
          else snprintf(path, sizeof path, "/usr/share/zoneinfo/%s", name);
        }
        FILE *f = fopen(path, "rb");
        if (f == NULL) return;
        char buf[128];
        size_t n = 0;
        if (fseek(f, -(intptr_t)sizeof buf, SEEK_END) != 0) fseek(f, 0, SEEK_SET);
        n = fread(buf, 1, sizeof buf, f);
        fclose(f);
        if (n < 4 || buf[n - 1] != 10) return;
        size_t e = n - 1, s = e;
        while (s > 0 && buf[s - 1] != 10) s--;
        if (s == 0 || e - s < 2 || e - s > 100) return;
        char rule[104];
        memcpy(rule, buf + s, e - s);
        rule[e - s] = 0;
        /* A daylight-saving name without its rule ("EST5EDT") would send libc
           to the posixrules file on every call: only a full rule or a fixed
           offset will do. */
        int digit = 0, later_alpha = 0;
        for (const char *p = rule; *p; p++) {
          if (isdigit((unsigned char)*p)) digit = 1;
          else if (digit && isalpha((unsigned char)*p)) later_alpha = 1;
        }
        if (!digit || (later_alpha && strchr(rule, ',') == NULL)) return;
        setenv("TZ", rule, 1);
        /* the machine's zone, not one the environment chose: config.time_zone may replace it */
        if (tz == NULL || tz[0] == 0) setenv("RUSP_TZ_FROM_SYSTEM", "1", 1);
      }
      #endif

      /* 1: the boot's floor is Rusp's (SPINEL_GC_THRESHOLD_KB was not the
         operator's), so the event loop may lower it (EventLoop: the loop's
         floor is RUSP_GC_HEADROOM_KB). RUSP_GC_FLOOR_OURS marks it for the
         program run again by exec in the same process (solo), which
         inherits the variable. */
      static intptr_t rusp_gc_floor_ours;
      intptr_t rusp_gc_floor_default(void) { return rusp_gc_floor_ours; }

      __attribute__((constructor(102))) static void rusp_runtime_defaults(void) {
        setenv("SPINEL_GC_FULL_INTERVAL", "2", 0);
        if (getenv("SPINEL_GC_THRESHOLD_KB") == NULL || getenv("RUSP_GC_FLOOR_OURS") != NULL) {
          setenv("SPINEL_GC_THRESHOLD_KB", "2048", 1);
          setenv("RUSP_GC_FLOOR_OURS", "1", 1);
          rusp_gc_floor_ours = 1;
        }
      #if defined(__APPLE__)
        rusp_tz_rule();
      #endif
      }

      /* This process's memory as the OS charges it, in KB: phys_footprint
         on macOS (dirty + compressed, what jetsam and Activity Monitor
         use), resident set on Linux. -1 if unknown. */
      intptr_t rusp_footprint_kb(void) {
      #if defined(__APPLE__)
        task_vm_info_data_t vi;
        mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) return -1;
        return (intptr_t)(vi.phys_footprint / 1024);
      #else
        intptr_t pages = 0, rss = 0;
        FILE *f = fopen("/proc/self/statm", "r");
        if (!f) return -1;
        if (fscanf(f, "%" SCNdPTR " %" SCNdPTR, &pages, &rss) != 2) rss = -1;
        fclose(f);
        return rss < 0 ? -1 : rss * (sysconf(_SC_PAGESIZE) / 1024);
      #endif
      }

      /* 1 once fd has something to read, within ms milliseconds (0: just
         look), 0 if not, -1 on error. The supervisor's look at a stopped
         worker's inbox, and its wait on the listener while no worker runs. */
      intptr_t rusp_fd_wait(intptr_t fd, intptr_t ms) {
        struct pollfd p = { (int)fd, POLLIN, 0 };
        int n = poll(&p, 1, (int)ms);
        return n < 0 ? -1 : (n > 0 && (p.revents & POLLIN)) ? 1 : 0;
      }
    C
    ffi_func :rusp_footprint_kb, [], :long
    ffi_func :rusp_gc_floor_default, [], :long
    ffi_func :rusp_fd_wait, [:long, :long], :long, blocking: true

    # A worker that exits to hand its memory back (Config#recycle_mb) exits
    # with this status; the supervisor replaces it without backoff.
    RECYCLE_STATUS = 75
    # ...and one that stops for being idle (Config#min_workers) with this
    # one; the supervisor forks it again only when the load needs it.
    RETIRE_STATUS = 76
    # ...and worker 0, when the database setup it does before serving
    # failed: the supervisor stops the server (Rusp.run exits with 1).
    DB_SETUP_STATUS = 78
    # ...and a worker whose event loop crashed (an exception escaped it,
    # Rusp.crash!): the supervisor forks a fresh one (a crash: it counts in
    # the web group's restart intensity).
    CRASH_STATUS = 70
    # ...and one retired for its error budget (RUSP_WORKER_ERROR_BUDGET:
    # assumed poisoned); replaced at once, not counted as a crash.
    POISONED_STATUS = 71
    # ...and one past its hard memory cap (RUSP_WORKER_MAX_MB), busy or not.
    MEMCAP_STATUS = 72

    # Load (permille of a core, elastic.rb) of an accepting worker past
    # which the supervisor keeps a spare worker started (on-demand workers).
    BUSY = 600

    # This process's footprint in KB (see rusp_footprint_kb).
    def self.footprint_kb
      Memory.rusp_footprint_kb
    end
  end
end
