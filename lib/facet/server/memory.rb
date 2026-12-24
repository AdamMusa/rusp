# Facet::Memory -- the runtime's memory settings and the process's own
# memory reading (docs/performance-memory.md).
#
# Spinel reads its collector settings from the environment before the
# program's first line runs (SPINEL_GC_*), so Facet's defaults are set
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
$facet_recycled = false # this worker is exiting to be replaced (Config#recycle_mb)
$facet_retired = false # this worker is exiting for being idle (Config#min_workers)
$facet_on_demand = false # workers past Config#min_workers start under load and stop when idle

module Facet
  module Memory
    ffi_source <<~C
      #include <stdlib.h>
      #include <stdio.h>
      #include <unistd.h>
      #include <poll.h>
      #if defined(__APPLE__)
      #include <mach/mach.h>
      #include <mach/task_info.h>
      #endif

      __attribute__((constructor(101))) static void facet_runtime_defaults(void) {
        setenv("SPINEL_GC_FULL_INTERVAL", "2", 0);
      }

      /* This process's memory as the OS charges it, in KB: phys_footprint
         on macOS (dirty + compressed, what jetsam and Activity Monitor
         use), resident set on Linux. -1 if unknown. */
      long facet_footprint_kb(void) {
      #if defined(__APPLE__)
        task_vm_info_data_t vi;
        mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) return -1;
        return (long)(vi.phys_footprint / 1024);
      #else
        long pages = 0, rss = 0;
        FILE *f = fopen("/proc/self/statm", "r");
        if (!f) return -1;
        if (fscanf(f, "%ld %ld", &pages, &rss) != 2) rss = -1;
        fclose(f);
        return rss < 0 ? -1 : rss * (sysconf(_SC_PAGESIZE) / 1024);
      #endif
      }

      /* 1 once fd has something to read, within ms milliseconds (0: just
         look), 0 if not, -1 on error. The supervisor's look at a stopped
         worker's inbox, and its wait on the listener while no worker runs. */
      long facet_fd_wait(long fd, long ms) {
        struct pollfd p = { (int)fd, POLLIN, 0 };
        int n = poll(&p, 1, (int)ms);
        return n < 0 ? -1 : (n > 0 && (p.revents & POLLIN)) ? 1 : 0;
      }
    C
    ffi_func :facet_footprint_kb, [], :long
    ffi_func :facet_fd_wait, [:long, :long], :long, blocking: true

    # A worker that exits to hand its memory back (Config#recycle_mb) exits
    # with this status; the supervisor replaces it without backoff.
    RECYCLE_STATUS = 75
    # ...and one that stops for being idle (Config#min_workers) with this
    # one; the supervisor forks it again only when the load needs it.
    RETIRE_STATUS = 76

    # Load (permille of a core, elastic.rb) of an accepting worker past
    # which the supervisor keeps a spare worker started (on-demand workers).
    BUSY = 600

    # This process's footprint in KB (see facet_footprint_kb).
    def self.footprint_kb
      Memory.facet_footprint_kb
    end
  end
end
