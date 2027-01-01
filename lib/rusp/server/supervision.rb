# The supervision tree: every long-running process the master owns is a
# child with a specification, and children are organised in groups.
#
#   child spec  id, how it starts, restart policy, shutdown timeout, group
#               (and, for app children, a heartbeat timeout)
#   restart     :permanent  always restarted when it exits
#               :transient  restarted only after an abnormal exit (a
#                           signal, a non-zero status, a stale heartbeat)
#               :temporary  never restarted
#   shutdown    a stop is SIGTERM, then SIGKILL once the timeout passes
#   boot step   Rusp.boot_step: work that must finish before what follows
#               it starts (migrations, warming a cache store, checking a
#               remote service), run once at its place in the tree, in a
#               short-lived process; one that fails stops the startup
#               (logged, exit status 1) before any worker accepts traffic
#   group       children start in order and stop in reverse order; groups
#               too (system, the app's groups, jobs, web), so on shutdown
#               the workers drain first and the services they use stop last
#   strategy    per group: :one_for_one (only the child that exited is
#               restarted), :rest_for_one (its later siblings are stopped,
#               last first, and restarted with it, in order: dependents
#               such as a bridge on top of a connection), :one_for_all
#   nesting     a group can sit inside another (Rusp.supervision_group
#               parent:), with its own strategy and intensity; to its
#               parent it is one member, started and stopped as a unit,
#               and its failure counts as one restart of the parent
#   intensity   per group, at most max_restarts restarts within `within`
#               seconds (default 5 in 10). One more and the group is
#               marked failed: its stopped children stay down, the master
#               logs it at error level, emits rusp.supervisor.group_failed,
#               the health check (/up) answers 503 with the reason, and
#               after `cooldown` seconds (default 10) the group is retried
#               with a fresh count. Children of the group still running
#               are left alone: a crash loop stays contained in its group.
#               Each child keeps its own backoff too (50 ms, doubling up to
#               5 s while it keeps dying within a second of starting).
#
# The tree (Supervisor in server.rb builds it at boot):
#
#   system    database      boot step: pending migrations, the job tables
#             checkpointer  SQLite WAL checkpoints (in the master, or its
#                           own process with RUSP_CHECKPOINTER=process)
#   <app>     the app's children (Rusp.supervise), by group, in the order
#             declared (default group: services)
#   jobs      job runner    the job queue and the scheduler (config/schedule.rb)
#   web       worker.0..N   one event loop each; how many run, and which
#                           accept, is the elastic controller's decision
#                           (elastic.rb); the group is always one_for_one
#
# The listening socket is opened last, just before the first worker forks:
# until every boot step has finished and every child before the workers
# has started (and, with `ready:`, said it is ready), connections are
# refused rather than queued for a half-started app. (After a SIGHUP reload
# the socket is inherited and never closed: the previous workers serve
# until the new ones run.)
#
# App children:
#
#   # config/app.rb or config/initializers/*.rb
#   Rusp.supervise :inbox_poller, restart: :permanent, shutdown: 30, group: :services, heartbeat: 60 do |child|
#     until child.stopping?
#       Inbox.poll_once
#       child.alive!          # heartbeat: no beat for 60 s and it is restarted
#       child.sleep_for(5)    # wakes early when the server stops
#     end
#   end
#
#   Rusp.supervision_group :services, strategy: :rest_for_one, max_restarts: 3, within: 60, cooldown: 30
#
# Each runs in its own process forked from the master, with the whole app
# loaded (models, jobs, mailers, Rusp.broadcast); it serves no HTTP.
#
# Dynamic children: a group declared dynamic holds a template, and app code
# anywhere (a controller, a job, a channel, another child) starts and
# stops children of it by id -- one supervised process per long-lived
# entity (a tenant's consumer, a room's bot, a connection to a hub):
#
#   Rusp.supervision_group :tenant_consumers, dynamic: true, max_children: 200, restart: :transient do |child|
#     Consumer.new(child.name, child.arg).run_until { child.stopping? }   # name: the id it was started with
#   end
#
#   Rusp.supervisor.start_child(:tenant_consumers, tenant.slug, arg: tenant.queue_url)  # => Rusp::ChildRef
#   Rusp.supervisor.stop_child(:tenant_consumers, tenant.slug)
#   Rusp.supervisor.child?(:tenant_consumers, tenant.slug)
#   Rusp.supervisor.children(:tenant_consumers)                       # => ["acme", ...]
#
# The master forks them (a worker asks it through the shared mapping and
# a wake pipe, and waits a few milliseconds for the answer); ids are unique
# per group: starting one that runs answers the running child. A child's
# code is the group's template, given at boot: a process forked by the
# master cannot carry a closure from a worker's memory.
#
# Unique tasks: Rusp.unique_task(key) { ... } runs the block once across
# the whole server for a key: a caller that finds the key running (in any
# worker, the job runner, any child) waits for that run and gets the same
# :ok or :error. The run happens in the first caller's process; the key is
# released when the run ends, and when its process dies (the waiters get
# :error), so a crashed runner never leaves a key stuck.
#
#   Rusp.unique_task("reindex:#{shop.id}") { Search.reindex(shop) }   # => :ok / :error
#
# The tree's tables (children, groups, the replacement log) and its rules
# (restart policies, intensity, strategies, backoff, stall and heartbeat
# checks, kill deadlines, the shutdown order, the published state) are C,
# in SupervisionNative below: Supervisor keeps the forks, and a decision
# that needs one -- or a log line, or a telemetry event -- comes back to it
# as a command (rusp_sv_q_next), in order.
#
# State is published in a small shared mapping the master creates before
# it forks (workers read it for /up and the dashboard; app children write
# their heartbeats into it) and in tmp/supervisor.txt (RUSP_SUPERVISOR_FILE;
# "" = none) for `bin/<app> supervisor`. Nothing here runs per request: a
# worker reads the mapping only when /up or the dashboard is asked for.
# `rusp build` passes -D RUSP_SUPERVISION_TREE=false to an app that never
# declares anything of the tree (Rusp.supervise, supervision_group,
# boot_step, unique_task, Rusp.supervisor): the app's children, nested and
# dynamic groups, boot steps and unique tasks (supervision_tree.rb) are
# folded away, and the tree is its fixed groups -- system (the database
# step, the checkpointer), jobs and web -- with every default: let it
# crash, restart intensity, stall kills, the error budget, the memory cap,
# the dashboard page and `bin/<app> supervisor`.
RUSP_SUPERVISION_TREE = true unless defined?(RUSP_SUPERVISION_TREE)

$rusp_sv_base = 0 # the shared mapping (0: no supervisor)
$rusp_sv_beat = -1 # this process's heartbeat slot (app children)
$rusp_sv_seq = 0 # declaration order of children, steps and nested groups

module Rusp
  module SupervisionNative
    ffi_source <<~C
      #include <stdint.h>
      #include <inttypes.h>
      #include <string.h>
      #include <signal.h>
      #include <errno.h>
      #include <time.h>
      #include <sys/mman.h>
      #include <sys/types.h>
      #include <unistd.h>
      #include <poll.h>
      #include <stdarg.h>
      #include <stdlib.h>
      #include <sys/wait.h>
      #include <sys/stat.h>
      #include <fcntl.h>
      #include <stdio.h>
      #include <sched.h>
      #include <fcntl.h>

      #define SV_BEATS 512
      #define SV_WORKERS 1024
      #define SV_REASON 2048
      #define SV_TEXT (128 * 1024)

      #define SV_REQS 32
      /* a request to the master (dynamic children) */
      typedef struct {
        volatile int64_t state; /* 0 free, 1 being written, 2 submitted, 3 taken, 4 answered, 5 abandoned */
        int64_t op, restart, result, pid, done_ms;
        char group[64], id[128], arg[1024], err[256];
      } sv_req;

      #define SV_TASKS 128
      /* a unique task's key (Rusp.unique_task) */
      typedef struct {
        int64_t state; /* 0 free, 1 running, 2 finished */
        int64_t pid, gen, result, started_ms, waiters, prev_gen, prev_result;
        char key[128];
      } sv_task;

      /* What the master and the workers touch on every turn comes first, the
         rest after: an idle process is charged for each page it reads. */
      typedef struct {
        uint64_t magic;
        volatile int64_t seq;     /* odd while the master writes */
        volatile int64_t failed;  /* groups failed */
        int64_t text_len, reason_len;
        volatile int64_t lock;    /* the unique tasks' table: the holder's pid */
        volatile int64_t claimed; /* unique tasks ever claimed (0: the table was never used) */
        int64_t pad;
        volatile int64_t wbeats[SV_WORKERS]; /* each worker's last loop tick (its monotonic ms; 0 = none yet) */
        char text[SV_TEXT]; /* (a server's published tree is a few KB: on the page above) */
        char reason[SV_REASON];
        volatile int64_t beats[SV_BEATS]; /* last heartbeat (monotonic ms, +1; 0 = none) */
        sv_req reqs[SV_REQS];
        sv_task tasks[SV_TASKS];
      } sv_board;

      /* The large buffers are allocated on first use: as static arrays they
         spread the small globals around them over more pages, each of which
         a process that writes one of those globals is charged for. */
      static void *sv_alloc(size_t n) {
        void *p = calloc(1, n);
        if (!p) abort();
        return p;
      }
      static char *sv_out_p;
      #define sv_out (sv_out_p ? sv_out_p : (sv_out_p = (char *)sv_alloc(SV_TEXT + 1)))
      static char (*sv_small_p)[1100];
      #define sv_small (sv_small_p ? sv_small_p : (sv_small_p = (char (*)[1100])sv_alloc(4 * 1100)))

      static int64_t sv_now_ms(void) {
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }

      static void sv_copy_str(char *dst, size_t cap, const char *src) {
        size_t n = strlen(src);
        if (n >= cap) n = cap - 1;
        memcpy(dst, src, n);
        dst[n] = 0;
      }

      void *rusp_shared_map(const char *tag, size_t n, int *fresh); /* native.rb */
      intptr_t rusp_sv_create(void) {
        int fresh = 1;
        void *p = rusp_shared_map("sv", sizeof(sv_board), &fresh);
        if (!p) return 0;
        if (!fresh) return (intptr_t)(intptr_t)p;
        /* (a new anonymous mapping reads as zeros: no memset, which would make
           this process pay for every page of the board) */
        ((sv_board *)p)->magic = 0x52757370535631ULL;
        return (intptr_t)(intptr_t)p;
      }

      intptr_t rusp_sv_beat(intptr_t base, intptr_t slot) {
        if (!base || slot < 0 || slot >= SV_BEATS) return 0;
        __atomic_store_n(&((sv_board *)(intptr_t)base)->beats[slot], sv_now_ms() + 1, __ATOMIC_RELAXED);
        return 1;
      }

      intptr_t rusp_sv_beat_reset(intptr_t base, intptr_t slot) {
        if (!base || slot < 0 || slot >= SV_BEATS) return 0;
        __atomic_store_n(&((sv_board *)(intptr_t)base)->beats[slot], 0, __ATOMIC_RELAXED);
        return 1;
      }

      /* ms since the slot's last heartbeat; -1 if it never beat. */
      intptr_t rusp_sv_beat_age(intptr_t base, intptr_t slot) {
        if (!base || slot < 0 || slot >= SV_BEATS) return -1;
        int64_t b = __atomic_load_n(&((sv_board *)(intptr_t)base)->beats[slot], __ATOMIC_RELAXED);
        if (b == 0) return -1;
        int64_t age = sv_now_ms() + 1 - b;
        return (intptr_t)(age < 0 ? 0 : age);
      }

      intptr_t rusp_sv_publish(intptr_t base, const char *text, intptr_t tlen, const char *reason, intptr_t rlen, intptr_t failed) {
        if (!base) return 0;
        sv_board *b = (sv_board *)(intptr_t)base;
        if (tlen > SV_TEXT) tlen = SV_TEXT;
        if (rlen > SV_REASON) rlen = SV_REASON;
        __atomic_add_fetch(&b->seq, 1, __ATOMIC_SEQ_CST);
        memcpy(b->text, text, (size_t)tlen);
        b->text_len = tlen;
        memcpy(b->reason, reason, (size_t)rlen);
        b->reason_len = rlen;
        __atomic_store_n(&b->failed, failed, __ATOMIC_SEQ_CST);
        __atomic_add_fetch(&b->seq, 1, __ATOMIC_SEQ_CST);
        return 1;
      }

      static const char *sv_copy(intptr_t base, int which) {
        sv_out[0] = 0;
        if (!base) return sv_out;
        sv_board *b = (sv_board *)(intptr_t)base;
        for (int tries = 0; tries < 1000; tries++) {
          int64_t s1 = __atomic_load_n(&b->seq, __ATOMIC_SEQ_CST);
          if (s1 & 1) continue;
          int64_t n = which ? b->reason_len : b->text_len;
          if (n < 0) n = 0;
          if (n > SV_TEXT) n = SV_TEXT;
          memcpy(sv_out, which ? b->reason : b->text, (size_t)n);
          sv_out[n] = 0;
          if (__atomic_load_n(&b->seq, __ATOMIC_SEQ_CST) == s1) return sv_out;
        }
        sv_out[0] = 0;
        return sv_out;
      }

      const char *rusp_sv_text(intptr_t base) { return sv_copy(base, 0); }
      const char *rusp_sv_reason(intptr_t base) { return sv_copy(base, 1); }

      intptr_t rusp_sv_failed(intptr_t base) {
        if (!base) return 0;
        return (intptr_t)__atomic_load_n(&((sv_board *)(intptr_t)base)->failed, __ATOMIC_SEQ_CST);
      }

      /* 1 when a process with this pid exists (`bin/<app> supervisor`). */
      intptr_t rusp_sv_pid_alive(intptr_t pid) {
        if (pid <= 0) return 0;
        return kill((pid_t)pid, 0) == 0 || errno == EPERM ? 1 : 0;
      }

      intptr_t rusp_sv_beats_max(void) { return SV_BEATS; }

      /* A worker's heartbeat: one store per housekeeping tick of its loop. */
      intptr_t rusp_sv_wbeat(intptr_t base, intptr_t slot, intptr_t now) {
        if (base && slot >= 0 && slot < SV_WORKERS) ((sv_board *)(intptr_t)base)->wbeats[slot] = now;
        return 0;
      }
      /* The master's SIGCHLD wakes its loop through the wake pipe, so a
         child that dies is reaped and replaced at once, not at the next
         50 ms turn. fd < 0: the default disposition (in a forked child). */
      static int sv_chld_fd = -1;
      static void sv_on_chld(int sig) {
        (void)sig;
        int e = errno;
        if (sv_chld_fd >= 0) { char c = 2; ssize_t w = write(sv_chld_fd, &c, 1); (void)w; }
        errno = e;
      }
      intptr_t rusp_sv_sigchld(intptr_t fd) {
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sigemptyset(&sa.sa_mask);
        sv_chld_fd = (int)fd;
        if (fd >= 0) { sa.sa_handler = sv_on_chld; sa.sa_flags = SA_RESTART | SA_NOCLDSTOP; }
        else sa.sa_handler = SIG_DFL;
        return sigaction(SIGCHLD, &sa, NULL) == 0 ? 1 : 0;
      }

      /* A process's CPU time (user + system) in ms; -1 if unknown. The
         stall check reads it to tell a loop that spins from one that is
         starved of CPU. */
      #if defined(__APPLE__)
      #include <libproc.h>
      #include <mach/mach_time.h>
      #endif
      intptr_t rusp_sv_cpu_ms(intptr_t pid) {
      #if defined(__APPLE__)
        struct rusage_info_v2 ri;
        if (proc_pid_rusage((int)pid, RUSAGE_INFO_V2, (rusage_info_t *)&ri) != 0) return -1;
        static mach_timebase_info_data_t tb;
        if (tb.denom == 0) mach_timebase_info(&tb);
        uint64_t t = ri.ri_user_time + ri.ri_system_time; /* mach time units */
        return (intptr_t)(t * tb.numer / tb.denom / 1000000ULL);
      #else
        char path[64], buf[1024];
        snprintf(path, sizeof path, "/proc/%" PRIdPTR "/stat", pid);
        FILE *f = fopen(path, "r");
        if (!f) return -1;
        size_t n = fread(buf, 1, sizeof buf - 1, f);
        fclose(f);
        buf[n] = 0;
        char *p = strrchr(buf, ')'); /* after the command name */
        if (!p) return -1;
        uintptr_t ut = 0, st = 0;
        /* state ppid pgrp session tty tpgid flags minflt cminflt majflt cmajflt utime stime */
        if (sscanf(p + 2, "%*c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %" SCNuPTR " %" SCNuPTR, &ut, &st) != 2) return -1;
        intptr_t hz = sysconf(_SC_CLK_TCK);
        return hz > 0 ? (intptr_t)((ut + st) * 1000 / (uintptr_t)hz) : -1;
      #endif
      }

      intptr_t rusp_sv_wbeat_at(intptr_t base, intptr_t slot) {
        return base && slot >= 0 && slot < SV_WORKERS ? (intptr_t)((sv_board *)(intptr_t)base)->wbeats[slot] : 0;
      }

      static int sv_alive(int64_t pid) { return pid > 0 && (kill((pid_t)pid, 0) == 0 || errno == EPERM); }

      /* Has the lock's holder died? Gone, or a zombie: a process that
         exited but is not reaped yet still answers kill(pid, 0), and the
         one that would reap it may be the master spinning here -- waiting
         for it would never end. */
      static int sv_holder_dead(int64_t pid) {
        if (pid <= 0) return 0;
        if (kill((pid_t)pid, 0) != 0) return errno == ESRCH;
      #if defined(__APPLE__)
      #ifndef SZOMB
      #define SZOMB 5 /* <sys/proc.h>: exited, not yet reaped */
      #endif
        struct proc_bsdinfo bi;
        if (proc_pidinfo((int)pid, PROC_PIDTBSDINFO, 0, &bi, (int)sizeof bi) == (int)sizeof bi)
          return bi.pbi_status == SZOMB;
        return 0;
      #elif defined(__linux__)
        char path[64], buf[256];
        snprintf(path, sizeof path, "/proc/%lld/stat", (long long)pid);
        FILE *f = fopen(path, "r");
        if (!f) return 0;
        size_t n = fread(buf, 1, sizeof buf - 1, f);
        fclose(f);
        buf[n] = 0;
        char *rp = strrchr(buf, ')'); /* (the command may hold spaces and parentheses) */
        return rp && rp[1] == ' ' && rp[2] == 'Z';
      #else
        return 0;
      #endif
      }

      /* The table's lock: held for a few loads and stores, never across a
         call that can block; a holder that died (or is a zombie) is taken
         over. */
      static void sv_lock(sv_board *b) {
        int64_t me = (int64_t)getpid();
        int spins = 0;
        while (1) {
          int64_t z = 0;
          if (__atomic_compare_exchange_n(&b->lock, &z, me, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
          if (++spins >= 1000) {
            spins = 0;
            if (sv_holder_dead(z))
              __atomic_compare_exchange_n(&b->lock, &z, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
            sched_yield();
          }
        }
      }
      static void sv_unlock(sv_board *b) { __atomic_store_n(&b->lock, 0, __ATOMIC_RELEASE); }

      /* gen * 1024 + slot * 4 + role (1: run it, 2: wait for the run);
         -1 table full, -2 key too long, -3 this process runs it already. */
      intptr_t rusp_sv_task_claim(intptr_t base, const char *key) {
        if (!base) return -1;
        if (strlen(key) >= 128) return -2;
        sv_board *b = (sv_board *)(intptr_t)base;
        int64_t me = (int64_t)getpid();
        intptr_t ret = -1;
        sv_lock(b);
        int found = -1, freei = -1, reuse = -1;
        for (int i = 0; i < SV_TASKS; i++) {
          sv_task *t = &b->tasks[i];
          if (t->state != 0 && strcmp(t->key, key) == 0) { found = i; break; }
          if (t->state == 0 && freei < 0) freei = i;
          if (t->state == 2 && t->waiters <= 0 && reuse < 0) reuse = i;
        }
        int slot = found >= 0 ? found : freei >= 0 ? freei : reuse;
        if (found >= 0 && b->tasks[found].state == 1) {
          sv_task *t = &b->tasks[found];
          if (t->pid == me) { sv_unlock(b); return -3; }
          if (sv_alive(t->pid)) {
            t->waiters++;
            ret = (intptr_t)(t->gen * 1024 + found * 4 + 2);
            sv_unlock(b);
            return ret;
          }
          t->state = 2; t->result = 3; /* its runner died */
        }
        if (slot >= 0) {
          sv_task *t = &b->tasks[slot];
          if (found >= 0) { t->prev_gen = t->gen; t->prev_result = t->result; }
          else { t->prev_gen = 0; t->prev_result = 0; t->waiters = 0; sv_copy_str(t->key, sizeof t->key, key); }
          t->gen++;
          t->state = 1; t->pid = me; t->result = 0; t->started_ms = sv_now_ms();
          __atomic_add_fetch(&b->claimed, 1, __ATOMIC_RELEASE);
          ret = (intptr_t)(t->gen * 1024 + slot * 4 + 1);
        }
        sv_unlock(b);
        return ret;
      }

      intptr_t rusp_sv_task_finish(intptr_t base, intptr_t slot, intptr_t gen, intptr_t result) {
        if (!base || slot < 0 || slot >= SV_TASKS) return 0;
        sv_board *b = (sv_board *)(intptr_t)base;
        sv_lock(b);
        sv_task *t = &b->tasks[slot];
        if (t->gen == gen && t->state == 1) { t->result = result; t->state = 2; }
        sv_unlock(b);
        return 1;
      }

      /* A waiter: 0 still running, else the run's result (1 ok, 2 error,
         3 its runner died). */
      intptr_t rusp_sv_task_poll(intptr_t base, intptr_t slot, intptr_t gen) {
        if (!base || slot < 0 || slot >= SV_TASKS) return 3;
        sv_board *b = (sv_board *)(intptr_t)base;
        intptr_t r;
        sv_lock(b);
        sv_task *t = &b->tasks[slot];
        if (t->gen == gen) {
          if (t->state == 1) {
            if (sv_alive(t->pid)) r = 0;
            else { t->state = 2; t->result = 3; r = 3; }
          } else r = (intptr_t)t->result;
        } else if (t->prev_gen == gen) r = (intptr_t)t->prev_result;
        else r = 3;
        if (r != 0 && t->waiters > 0) t->waiters--;
        sv_unlock(b);
        return r;
      }

      /* The master, as it reaps a process: the keys it was running are released. */
      intptr_t rusp_sv_task_release_pid(intptr_t base, intptr_t pid) {
        if (!base) return 0;
        sv_board *b = (sv_board *)(intptr_t)base;
        if (__atomic_load_n(&b->claimed, __ATOMIC_ACQUIRE) == 0) return 0; /* (no unique task ever ran) */
        intptr_t n = 0;
        sv_lock(b);
        for (int i = 0; i < SV_TASKS; i++) {
          sv_task *t = &b->tasks[i];
          if (t->state == 1 && t->pid == pid) { t->state = 2; t->result = 3; n++; }
        }
        sv_unlock(b);
        return n;
      }

      /* Keys running now: key, pid, ms running, waiters; one line each. */
      const char *rusp_sv_tasks_text(intptr_t base) {
        sv_out[0] = 0;
        if (!base) return sv_out;
        sv_board *b = (sv_board *)(intptr_t)base;
        size_t off = 0;
        int64_t now = sv_now_ms();
        sv_lock(b);
        for (int i = 0; i < SV_TASKS && off < SV_TEXT - 256; i++) {
          sv_task *t = &b->tasks[i];
          if (t->state != 1) continue;
          int n = snprintf(sv_out + off, SV_TEXT - off, "%s\\t%lld\\t%lld\\t%lld\\n", t->key, (long long)t->pid,
                           (long long)(now - t->started_ms), (long long)t->waiters);
          if (n > 0) off += (size_t)n;
        }
        sv_unlock(b);
        return sv_out;
      }

      /* A process asks the master: the slot, or -1 when every slot is busy. */
      intptr_t rusp_sv_req_submit(intptr_t base, intptr_t op, const char *group, const char *id, const char *arg, intptr_t restart) {
        if (!base) return -1;
        sv_board *b = (sv_board *)(intptr_t)base;
        for (int i = 0; i < SV_REQS; i++) {
          int64_t want = 0;
          if (!__atomic_compare_exchange_n(&b->reqs[i].state, &want, 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) continue;
          sv_req *r = &b->reqs[i];
          r->op = op; r->restart = restart; r->result = 0; r->pid = 0; r->done_ms = 0;
          sv_copy_str(r->group, sizeof r->group, group);
          sv_copy_str(r->id, sizeof r->id, id);
          sv_copy_str(r->arg, sizeof r->arg, arg);
          r->err[0] = 0;
          __atomic_store_n(&r->state, 2, __ATOMIC_RELEASE);
          return i;
        }
        return -1;
      }

      intptr_t rusp_sv_req_state(intptr_t base, intptr_t i) {
        if (!base || i < 0 || i >= SV_REQS) return -1;
        return (intptr_t)__atomic_load_n(&((sv_board *)(intptr_t)base)->reqs[i].state, __ATOMIC_ACQUIRE);
      }
      intptr_t rusp_sv_req_result(intptr_t base, intptr_t i) { return base && i >= 0 && i < SV_REQS ? (intptr_t)((sv_board *)(intptr_t)base)->reqs[i].result : 0; }
      intptr_t rusp_sv_req_pid(intptr_t base, intptr_t i) { return base && i >= 0 && i < SV_REQS ? (intptr_t)((sv_board *)(intptr_t)base)->reqs[i].pid : 0; }
      intptr_t rusp_sv_req_op(intptr_t base, intptr_t i) { return base && i >= 0 && i < SV_REQS ? (intptr_t)((sv_board *)(intptr_t)base)->reqs[i].op : 0; }
      intptr_t rusp_sv_req_restart(intptr_t base, intptr_t i) { return base && i >= 0 && i < SV_REQS ? (intptr_t)((sv_board *)(intptr_t)base)->reqs[i].restart : -1; }
      static const char *sv_req_field(intptr_t base, intptr_t i, int which) {
        char *o = sv_small[which];
        o[0] = 0;
        if (!base || i < 0 || i >= SV_REQS) return o;
        sv_req *r = &((sv_board *)(intptr_t)base)->reqs[i];
        sv_copy_str(o, 1100, which == 0 ? r->group : which == 1 ? r->id : which == 2 ? r->arg : r->err);
        return o;
      }
      const char *rusp_sv_req_group(intptr_t base, intptr_t i) { return sv_req_field(base, i, 0); }
      const char *rusp_sv_req_id(intptr_t base, intptr_t i) { return sv_req_field(base, i, 1); }
      const char *rusp_sv_req_arg(intptr_t base, intptr_t i) { return sv_req_field(base, i, 2); }
      const char *rusp_sv_req_err(intptr_t base, intptr_t i) { return sv_req_field(base, i, 3); }

      /* The asker is done with its slot (answered, or given up on). */
      intptr_t rusp_sv_req_free(intptr_t base, intptr_t i) {
        if (!base || i < 0 || i >= SV_REQS) return 0;
        sv_req *r = &((sv_board *)(intptr_t)base)->reqs[i];
        int64_t s = 2;
        if (__atomic_compare_exchange_n(&r->state, &s, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 1; /* never taken */
        s = 4;
        if (__atomic_compare_exchange_n(&r->state, &s, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 1;
        s = 3;
        __atomic_compare_exchange_n(&r->state, &s, 5, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE); /* the master frees it */
        return 1;
      }

      /* The master: the next submitted request (now taken), or -1. */
      intptr_t rusp_sv_req_next(intptr_t base) {
        if (!base) return -1;
        sv_board *b = (sv_board *)(intptr_t)base;
        for (int i = 0; i < SV_REQS; i++) {
          int64_t s = 2;
          if (__atomic_compare_exchange_n(&b->reqs[i].state, &s, 3, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return i;
        }
        return -1;
      }

      intptr_t rusp_sv_req_done(intptr_t base, intptr_t i, intptr_t result, intptr_t pid, const char *err) {
        if (!base || i < 0 || i >= SV_REQS) return 0;
        sv_req *r = &((sv_board *)(intptr_t)base)->reqs[i];
        r->result = result; r->pid = pid; r->done_ms = sv_now_ms();
        sv_copy_str(r->err, sizeof r->err, err);
        int64_t s = 3;
        if (!__atomic_compare_exchange_n(&r->state, &s, 4, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
          __atomic_store_n(&r->state, 0, __ATOMIC_RELEASE); /* abandoned meanwhile */
        return 1;
      }

      /* The master: answers nobody collected (the asker died) are freed after 10 s. */
      intptr_t rusp_sv_req_sweep(intptr_t base) {
        if (!base) return 0;
        sv_board *b = (sv_board *)(intptr_t)base;
        int64_t now = sv_now_ms();
        for (int i = 0; i < SV_REQS; i++) {
          sv_req *r = &b->reqs[i];
          int64_t s = 4;
          if (__atomic_load_n(&r->state, __ATOMIC_ACQUIRE) == 4 && now - r->done_ms > 10000)
            __atomic_compare_exchange_n(&r->state, &s, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
        }
        return 1;
      }

      /* The wake pipe: an asker writes a byte; the master's wait between
         turns of its loop is a poll on the read end (and drains it). */
      intptr_t rusp_sv_wake(intptr_t fd) {
        if (fd < 0) return 0;
        char c = 1;
        return (intptr_t)write((int)fd, &c, 1);
      }

      /* ---- zero-downtime reload (SIGHUP), in C ----
         `[interp] bin --check` in a child: 1 when it boots and exits 0.
         Under `rusp server`, RUSP_DEV_CHECK_LOG names a file that takes
         the check's output instead (the app shows it: rusp/server/dev_loop). */
      intptr_t rusp_sv_reexec_check(const char *interp, const char *bin) {
        pid_t p = fork();
        if (p < 0) return 0;
        if (p == 0) {
          const char *log = getenv("RUSP_DEV_CHECK_LOG");
          if (log && *log) {
            int fd = open(log, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd >= 0) { dup2(fd, 1); dup2(fd, 2); close(fd); }
          }
          if (interp && *interp) execlp(interp, interp, bin, "--check", (char *)NULL);
          else execl(bin, bin, "--check", (char *)NULL);
          _exit(127);
        }
        int st = 0;
        while (waitpid(p, &st, 0) < 0) if (errno != EINTR) return 0;
        return WIFEXITED(st) && WEXITSTATUS(st) == 0 ? 1 : 0;
      }

      /* exec `[interp] bin args...` (args: the program's arguments joined
         by \x1f) with the listening socket and the processes to drain in
         its environment. Returns only when exec failed (errno), with the
         environment as it was. */
      intptr_t rusp_sv_reexec(const char *interp, const char *bin, intptr_t lfd, const char *pids, const char *args) {
        char fd[24];
        snprintf(fd, sizeof fd, "%" PRIdPTR, lfd);
        setenv("RUSP_LISTEN_FD", fd, 1);
        setenv("RUSP_OLD_PIDS", pids, 1);
        size_t n = 0;
        for (const char *c = args; *c; c++) if (*c == '\x1f') n++;
        char **av = calloc(n + 4, sizeof *av);
        char *buf = strdup(args);
        if (!av || !buf) { unsetenv("RUSP_LISTEN_FD"); unsetenv("RUSP_OLD_PIDS"); return ENOMEM; }
        size_t k = 0;
        int with_interp = interp && *interp;
        av[k++] = (char *)(with_interp ? interp : bin);
        if (with_interp) av[k++] = (char *)bin;
        if (*buf) {
          char *s = buf;
          for (char *c = buf; ; c++) {
            if (*c == '\x1f' || *c == 0) { int end = *c == 0; *c = 0; av[k++] = s; s = c + 1; if (end) break; }
          }
        }
        av[k] = NULL;
        fflush(stderr);
        if (with_interp) execvp(interp, av); else execv(bin, av);
        int e = errno;
        free(av); free(buf);
        unsetenv("RUSP_LISTEN_FD");
        unsetenv("RUSP_OLD_PIDS");
        return e;
      }

      const char *rusp_sv_strerror(intptr_t e) { return strerror((int)e); }

      intptr_t rusp_sv_sleep(intptr_t fd, intptr_t ms) {
        if (fd < 0) { struct pollfd n = { -1, 0, 0 }; poll(&n, 0, (int)ms); return 0; }
        struct pollfd p = { (int)fd, POLLIN, 0 };
        int got = poll(&p, 1, (int)ms);
        if (got > 0) { char buf[64]; while (read((int)fd, buf, sizeof buf) > 0) {} }
        return got > 0 ? 1 : 0;
      }

      /* ---- the master's reap, in integers (no Process::Status) ---- */
      static int sv_wst;
      /* A child that exited: its pid (0: none yet, -1: no child left). */
      intptr_t rusp_sv_reap(void) {
        int st = 0;
        pid_t p = waitpid(-1, &st, WNOHANG);
        if (p > 0) { sv_wst = st; return (intptr_t)p; }
        return p == 0 ? 0 : -1;
      }

      /* ---- the published state, built here (the text /up, the dashboard
         and `bin/<app> supervisor` read) ---- */
      static const char *SV_STRAT[] = { "one_for_one", "rest_for_one", "one_for_all" };
      static const char *SV_POLICY[] = { "permanent", "transient", "temporary" };
      static const char *SV_KIND[] = { "worker", "jobs", "service", "task", "process", "group", "step", "dynamic" };
      static const char *SV_STATE[] = { "running", "restarting", "stopping", "held", "exited", "idle", "waiting", "stopped", "done", "failed" };
      static char *sv_pub_p;
      #define sv_pub (sv_pub_p ? sv_pub_p : (sv_pub_p = (char *)sv_alloc(SV_TEXT + 1)))
      static size_t sv_pub_len;
      static const char *sv_name(const char **t, intptr_t n, intptr_t i) { return i >= 0 && i < n ? t[i] : "?"; }
      static void sv_put(const char *fmt, ...) {
        if (sv_pub_len >= SV_TEXT) return;
        va_list ap; va_start(ap, fmt);
        int n = vsnprintf(sv_pub + sv_pub_len, SV_TEXT - sv_pub_len, fmt, ap);
        va_end(ap);
        if (n > 0) sv_pub_len += (size_t)n < SV_TEXT - sv_pub_len ? (size_t)n : SV_TEXT - sv_pub_len;
      }
      /* free text into a field: tabs and newlines become spaces */
      static void sv_put_field(const char *s) {
        sv_put("\\t");
        for (; *s && sv_pub_len < SV_TEXT; s++) sv_pub[sv_pub_len++] = (*s == '\\t' || *s == '\\n' || *s == '\\r') ? ' ' : *s;
        sv_pub[sv_pub_len] = 0;
      }
      static intptr_t rusp_sv_out_master(intptr_t pid, intptr_t port, intptr_t started, intptr_t wall) {
        sv_pub_len = 0; sv_pub[0] = 0;
        sv_put("M\\t%" PRIdPTR "\\t%" PRIdPTR "\\t%" PRIdPTR "\\t%" PRIdPTR "\\n", pid, port, started, wall);
        return 0;
      }
      static intptr_t rusp_sv_out_group(const char *name, intptr_t strategy, intptr_t maxr, intptr_t within, intptr_t cooldown, intptr_t failed, intptr_t recent,
                             intptr_t retry_wall, const char *reason, const char *parent, intptr_t depth) {
        sv_put("G\\t%s\\t%s\\t%" PRIdPTR "\\t%" PRIdPTR "\\t%" PRIdPTR "\\t%s\\t%" PRIdPTR "\\t%" PRIdPTR, name, sv_name(SV_STRAT, 3, strategy), maxr, within, cooldown,
               failed ? "failed" : "running", recent, retry_wall);
        sv_put_field(reason);
        sv_put("\\t%s\\t%" PRIdPTR "\\n", parent, depth);
        return 0;
      }
      static intptr_t rusp_sv_out_child(const char *group, const char *id, intptr_t kind, intptr_t policy, intptr_t shutdown_ms, intptr_t state, intptr_t pid,
                             intptr_t started, intptr_t restarts, const char *reason, intptr_t exited, intptr_t hb_ms, intptr_t beat_wall, intptr_t depth) {
        sv_put("C\\t%s\\t%s\\t%s\\t%s\\t%" PRIdPTR "\\t%s\\t%" PRIdPTR "\\t%" PRIdPTR "\\t%" PRIdPTR, group, id, sv_name(SV_KIND, 8, kind), sv_name(SV_POLICY, 3, policy),
               shutdown_ms, sv_name(SV_STATE, 10, state), pid, started, restarts);
        sv_put_field(reason);
        sv_put("\\t%" PRIdPTR "\\t%" PRIdPTR "\\t%" PRIdPTR "\\t%" PRIdPTR "\\n", exited, hb_ms, beat_wall, depth);
        return 0;
      }
      static intptr_t rusp_sv_out_event(intptr_t wall, const char *child, const char *what, const char *reason, intptr_t ms) {
        sv_put("E\\t%" PRIdPTR, wall);
        sv_put_field(child);
        sv_put_field(what);
        sv_put_field(reason);
        sv_put("\\t%" PRIdPTR "\\n", ms);
        return 0;
      }
      /* Into the shared mapping, and into the state file when `path` is
         not empty (written beside it, then renamed): -1 if the file could
         not be written. */
      /* The file is written in place, on a descriptor kept open: creating a
         file beside it and renaming it over cost ~1.7 M instructions a time
         on APFS, several times at every start and stop; a write costs ~0.05
         M. A shorter text leaves blank lines behind it, which readers skip. */
      static int sv_file_fd = -1;
      static size_t sv_file_len;
      static char sv_file_path[1100];
      static intptr_t rusp_sv_out_publish(intptr_t base, const char *reason, intptr_t failed, const char *path) {
        rusp_sv_publish(base, sv_pub, (intptr_t)sv_pub_len, reason, (intptr_t)strlen(reason), failed);
        if (!path[0]) return 0;
        if (sv_file_fd < 0 || strcmp(sv_file_path, path) != 0) {
          if (sv_file_fd >= 0) close(sv_file_fd);
          int fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0644);
          if (fd < 0) {
            /* the directory may not exist yet (tmp/) */
            char dir[1100];
            snprintf(dir, sizeof dir, "%s", path);
            char *slash = strrchr(dir, '/');
            if (slash && slash != dir) { *slash = 0; mkdir(dir, 0755); fd = open(path, O_WRONLY | O_CREAT | O_CLOEXEC, 0644); }
          }
          sv_file_fd = fd;
          if (fd < 0) return -1;
          snprintf(sv_file_path, sizeof sv_file_path, "%s", path);
          if (ftruncate(fd, 0) != 0) return -1;
          sv_file_len = 0;
        }
        if (pwrite(sv_file_fd, sv_pub, sv_pub_len, 0) != (ssize_t)sv_pub_len) return -1;
        if (sv_pub_len < sv_file_len) {
          char nl[512];
          memset(nl, '\\n', sizeof nl);
          for (size_t off = sv_pub_len; off < sv_file_len; ) {
            size_t k = sv_file_len - off < sizeof nl ? sv_file_len - off : sizeof nl;
            if (pwrite(sv_file_fd, nl, k, (off_t)off) != (ssize_t)k) return -1;
            off += k;
          }
        } else sv_file_len = sv_pub_len;
        return 0;
      }

      /* ---- `bin/<app> supervisor`: the published text as a table ---- */
      #define SV_REND_CAP (SV_TEXT * 2 + 1)
      static char *sv_rend_p;
      #define sv_rend (sv_rend_p ? sv_rend_p : (sv_rend_p = (char *)sv_alloc(SV_REND_CAP)))
      static size_t sv_rend_len;
      static void sv_r(const char *fmt, ...) {
        if (sv_rend_len >= SV_REND_CAP - 1) return;
        va_list ap; va_start(ap, fmt);
        int n = vsnprintf(sv_rend + sv_rend_len, SV_REND_CAP - sv_rend_len, fmt, ap);
        va_end(ap);
        if (n > 0) { sv_rend_len += (size_t)n; if (sv_rend_len > SV_REND_CAP - 1) sv_rend_len = SV_REND_CAP - 1; }
      }
      static void sv_span(char *out, size_t cap, intptr_t ms) {
        intptr_t s = ms / 1000;
        if (s < 0) s = 0;
        if (s >= 86400) snprintf(out, cap, "%" PRIdPTR "d %" PRIdPTR "h", s / 86400, (s % 86400) / 3600);
        else if (s >= 3600) snprintf(out, cap, "%" PRIdPTR "h %02" PRIdPTR "m", s / 3600, (s % 3600) / 60);
        else if (s >= 60) snprintf(out, cap, "%" PRIdPTR "m %02" PRIdPTR "s", s / 60, s % 60);
        else snprintf(out, cap, "%" PRIdPTR "s", s);
      }
      #define SV_MAXF 16
      static int sv_split(char *line, char **f) {
        int n = 0;
        f[n++] = line;
        for (char *p = line; *p && n < SV_MAXF; p++) if (*p == '\\t') { *p = 0; f[n++] = p + 1; }
        return n;
      }
      static const char *sv_f(char **f, int n, int i) { return i < n ? f[i] : ""; }
      /* The master's pid in the published text (0: none). */
      intptr_t rusp_sv_text_master(const char *text) {
        return strncmp(text, "M\\t", 2) == 0 ? strtoll(text + 2, NULL, 10) : 0;
      }
      /* Groups failed in the published text. */
      intptr_t rusp_sv_text_failed(const char *text) {
        intptr_t n = 0;
        for (const char *p = text; (p = strstr(p, "\\tfailed\\t")) != NULL; p++) {
          const char *l = p;
          while (l > text && l[-1] != '\\n') l--;
          if (l[0] == 'G') n++;
        }
        return n;
      }
      #define SV_COLS 10
      typedef struct { char c[SV_COLS][300]; int group; } sv_row;
      const char *rusp_sv_render(const char *text, intptr_t now) {
        static sv_row *rows;
        if (!rows) rows = (sv_row *)sv_alloc(sizeof(sv_row) * 600);
        int nr = 0;
        sv_rend_len = 0; sv_rend[0] = 0;
        size_t tl = strlen(text);
        char *copy = (char *)malloc(tl + 1);
        if (!copy) return sv_rend;
        memcpy(copy, text, tl + 1);
        static const char *hdr[SV_COLS] = { "CHILD", "KIND", "STATE", "PID", "UPTIME", "RESTARTS", "POLICY", "SHUTDOWN", "HEARTBEAT", "LAST EXIT" };
        for (int i = 0; i < SV_COLS; i++) snprintf(rows[0].c[i], 300, "%s", hdr[i]);
        rows[0].group = 0;
        nr = 1;
        char *evs[64]; int ne = 0;
        char *save = NULL;
        char tbuf[64], hb[200], up[64];
        for (char *line = strtok_r(copy, "\\n", &save); line; line = strtok_r(NULL, "\\n", &save)) {
          char *f[SV_MAXF];
          if (line[0] == 'E') { if (ne < 64) evs[ne++] = line; continue; }
          int n = sv_split(line, f);
          if (f[0][0] == 'M') {
            sv_span(tbuf, sizeof tbuf, now - strtoll(sv_f(f, n, 3), NULL, 10));
            sv_r("Supervision tree: master pid %s, port %s, up %s\\n", sv_f(f, n, 1), sv_f(f, n, 2), tbuf);
          } else if (f[0][0] == 'G' && nr < 600) {
            int failed = strcmp(sv_f(f, n, 6), "failed") == 0;
            int depth = atoi(sv_f(f, n, 11));
            char retry[120] = "";
            intptr_t rw = strtoll(sv_f(f, n, 8), NULL, 10);
            if (failed) { sv_span(tbuf, sizeof tbuf, rw > 0 ? rw - now : 0); snprintf(retry, sizeof retry, " (retry in %s)", rw > 0 ? tbuf : ""); }
            const char *reason = sv_f(f, n, 9);
            snprintf(rows[nr].c[0], 300, "%*s%s (%s; %s in %ss, cool-down %ss): %s%s; restarts in window: %s%s%s", depth * 2, "",
                     sv_f(f, n, 1), sv_f(f, n, 2), sv_f(f, n, 3), sv_f(f, n, 4), sv_f(f, n, 5), failed ? "FAILED" : "running", retry,
                     sv_f(f, n, 7), reason[0] ? "; " : "", reason);
            rows[nr++].group = 1;
          } else if (f[0][0] == 'C' && nr < 600) {
            sv_row *r = &rows[nr++];
            r->group = 0;
            const char *st = sv_f(f, n, 6);
            intptr_t pid = strtoll(sv_f(f, n, 7), NULL, 10), started = strtoll(sv_f(f, n, 8), NULL, 10);
            intptr_t exited = strtoll(sv_f(f, n, 11), NULL, 10), hb_ms = strtoll(sv_f(f, n, 12), NULL, 10), beat = strtoll(sv_f(f, n, 13), NULL, 10);
            int depth = atoi(sv_f(f, n, 14));
            snprintf(r->c[0], 300, "%*s%s", (depth + 1) * 2, "", sv_f(f, n, 2));
            snprintf(r->c[1], 300, "%s", sv_f(f, n, 3));
            snprintf(r->c[2], 300, "%s", st);
            if (pid > 0) snprintf(r->c[3], 300, "%" PRIdPTR, pid); else snprintf(r->c[3], 300, "-");
            if ((strcmp(st, "running") == 0 || strcmp(st, "stopping") == 0) && started > 0) { sv_span(up, sizeof up, now - started); snprintf(r->c[4], 300, "%s", up); }
            else snprintf(r->c[4], 300, "-");
            snprintf(r->c[5], 300, "%s", sv_f(f, n, 9));
            snprintf(r->c[6], 300, "%s", sv_f(f, n, 4));
            snprintf(r->c[7], 300, "%" PRIdPTR "s", strtoll(sv_f(f, n, 5), NULL, 10) / 1000);
            if (hb_ms <= 0) snprintf(hb, sizeof hb, "-");
            else {
              char to[64]; sv_span(to, sizeof to, hb_ms);
              if (beat > 0) { sv_span(tbuf, sizeof tbuf, now - beat); snprintf(hb, sizeof hb, "%s ago (timeout %s)", tbuf, to); }
              else snprintf(hb, sizeof hb, "none yet (timeout %s)", to);
            }
            snprintf(r->c[8], 300, "%s", hb);
            const char *last = sv_f(f, n, 10);
            if (!last[0]) snprintf(r->c[9], 300, "-");
            else if (exited > 0) { sv_span(tbuf, sizeof tbuf, now - exited); snprintf(r->c[9], 300, "%s, %s ago", last, tbuf); }
            else snprintf(r->c[9], 300, "%s", last);
          }
        }
        int w[SV_COLS] = {0};
        for (int i = 0; i < nr; i++) if (!rows[i].group) for (int c = 0; c < SV_COLS; c++) { int l = (int)strlen(rows[i].c[c]); if (l > w[c]) w[c] = l; }
        for (int i = 0; i < nr; i++) {
          if (rows[i].group) { sv_r("%s\\n", rows[i].c[0]); continue; }
          size_t start = sv_rend_len;
          for (int c = 0; c < SV_COLS; c++) {
            if (c == SV_COLS - 1) sv_r("%s", rows[i].c[c]);
            else sv_r("%-*s", w[c] + 2, rows[i].c[c]);
          }
          while (sv_rend_len > start && sv_rend[sv_rend_len - 1] == ' ') sv_rend_len--;
          sv_rend[sv_rend_len] = 0;
          sv_r("\\n");
        }
        if (ne > 0) {
          sv_r("Replacements, newest first (time, child, what, reason, exit to accepting):\\n");
          for (int i = ne - 1, k = 0; i >= 0 && k < 20; i--, k++) {
            char *f[SV_MAXF];
            int n = sv_split(evs[i], f);
            time_t t = (time_t)(strtoll(sv_f(f, n, 1), NULL, 10) / 1000);
            struct tm tmv; localtime_r(&t, &tmv);
            strftime(tbuf, sizeof tbuf, "%Y-%m-%d %H:%M:%S", &tmv);
            intptr_t ms = strtoll(sv_f(f, n, 5), NULL, 10);
            char lat[40]; if (ms >= 0) snprintf(lat, sizeof lat, "%" PRIdPTR " ms", ms); else snprintf(lat, sizeof lat, "-");
            sv_r("  %s  %s  %s  %s  %s\\n", tbuf, sv_f(f, n, 2), sv_f(f, n, 3), sv_f(f, n, 4), lat);
          }
        }
        free(copy);
        return sv_rend;
      }

      /* The few log lines and reasons the Ruby side still formats: in the
         generated code an interpolated String costs a few KB a site, a
         call into this one switch a few hundred bytes. */
      static char sv_msg[2048];
      const char *rusp_sv_msg(intptr_t id, const char *a, const char *b, const char *c, intptr_t x, intptr_t y, intptr_t z) {
        sv_msg[0] = 0;
        switch (id) {
          case 5: snprintf(sv_msg, sizeof sv_msg, "boot step %s failed (%s)", a, b); break;
          case 6: snprintf(sv_msg, sizeof sv_msg, "boot step %s: done in %" PRIdPTR " ms", a, x); break;
          case 7: snprintf(sv_msg, sizeof sv_msg, "cannot listen on %s:%" PRIdPTR, a, x); break;
          case 8: snprintf(sv_msg, sizeof sv_msg, "%s; not starting", a); break;
          case 27: snprintf(sv_msg, sizeof sv_msg, "supervision: cannot write %s; `supervisor` will not see this server", a); break;
          case 28: snprintf(sv_msg, sizeof sv_msg, "%s booted (pid %" PRIdPTR ")", a, x); break;
          default: break;
        }
        (void)c; (void)y; (void)z;
        return sv_msg;
      }

      /* ---- the tree itself, in the master's own memory: its children and
         groups, and the rules that decide what happens when a child exits,
         stalls, misses its heartbeat or outlives its shutdown timeout.
         Ruby forks; a decision that needs a fork, a log line or a
         telemetry event comes back to it as a command (sv_q), in order. ---- */
      enum { K_WORKER, K_JOBS, K_SERVICE, K_TASK, K_PROCESS, K_GROUP, K_STEP, K_DYNAMIC };
      enum { S_RUN, S_BACKOFF, S_STOPPING, S_HELD, S_EXITED, S_IDLE, S_WAITING, S_STOPPED, S_DONE, S_FAILED };
      enum { W_NONE, W_STRATEGY, W_SHUTDOWN, W_HEARTBEAT, W_REMOVE, W_STALL };
      enum { P_PERMANENT, P_TRANSIENT, P_TEMPORARY };
      enum { Q_LOG = 1, Q_LAUNCH, Q_SPAWN, Q_EMIT, Q_DBFAIL, Q_REMOVE };

      /* A child. The int64_t fields come first, in this order: Ruby reads
         and writes them by position (Supervision::F_*). */
      typedef struct {
        int64_t live, gi, kind, idx, policy, shutdown_ms, hb_ms, beat, hub, pid, state, started_ms, started_wall, restarts,
                backoff, restart_at, kill_at, stop, exited_wall, exited_ms, batch, sub, step_ms, ready_ms, app, ev,
                stall_mark, stall_beat, stall_cpu, next, prev, stall_look;
        char id[128], owner[128], reason[320];
      } sv_ch;
      #define SV_NF 31

      /* A group: its settings, its members (a list through the children),
         its restart log and its failure. */
      typedef struct {
        int64_t strategy, maxr, within, cooldown, parent, level, failed, retry_at, pending, batch_at, first, last, nlog, cap;
        int64_t *log;
        char name[128], reason[1024];
      } sv_gr;

      typedef struct { int64_t *v, n, cap; } sv_vec;
      typedef struct { int64_t wall, ms; char child[300], what[16], reason[340]; } sv_ev;
      typedef struct { int64_t kind, n[4]; char s0[2048], s1[128], s2[128], s3[16]; } sv_qe;

      static sv_ch *sv_c;
      static int64_t sv_nc, sv_capc;
      static sv_gr *sv_g;
      static int64_t sv_ng, sv_capg;
      static int64_t *sv_wci_p; /* a worker slot's child, +1 (0: none) */
      #define sv_wci (sv_wci_p ? sv_wci_p : (sv_wci_p = (int64_t *)sv_alloc(sizeof(int64_t) * SV_WORKERS)))
      static sv_board *sv_b;
      static intptr_t sv_base;
      static int64_t sv_stall, sv_tel, sv_dirty = 1, sv_hb, sv_pub_ms, sv_shut, sv_t0;
      static int64_t sv_crash, sv_dbst, sv_retire, sv_recycle, sv_poison, sv_memcap;
      static sv_ev *sv_evs_p;
      #define sv_evs (sv_evs_p ? sv_evs_p : (sv_evs_p = (sv_ev *)sv_alloc(sizeof(sv_ev) * 64)))
      static int64_t sv_ev_n, sv_ev_first;
      static sv_qe *sv_q, sv_qcur, sv_qnone;
      static int64_t sv_qn, sv_qh, sv_qcap;
      static sv_vec sv_lvs, sv_stop;
      static int64_t sv_stop_i, sv_sent;

      static int64_t sv_wall(void) {
        struct timespec ts;
        clock_gettime(CLOCK_REALTIME, &ts);
        return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
      }
      static int64_t sv_env(const char *n, int64_t d) {
        const char *v = getenv(n);
        return v && *v ? strtoll(v, NULL, 10) : d;
      }
      static int sv_grow(void **p, int64_t *cap, int64_t need, size_t sz) {
        if (need <= *cap) return 1;
        int64_t c = *cap ? *cap * 2 : 4; /* (small first: the master's tables are a few entries, and an idle master pays for each page) */
        while (c < need) c *= 2;
        void *n = realloc(*p, (size_t)c * sz);
        if (!n) return 0;
        *p = n;
        *cap = c;
        return 1;
      }
      static void sv_vpush(sv_vec *v, int64_t x) {
        if (sv_grow((void **)&v->v, &v->cap, v->n + 1, sizeof(int64_t))) v->v[v->n++] = x;
      }
      static int sv_ok(intptr_t ci) { return ci >= 0 && ci < sv_nc && sv_c[ci].live; }

      intptr_t rusp_sv_init(intptr_t base, intptr_t stall_ms, intptr_t telemetry, intptr_t crash, intptr_t dbst, intptr_t retire, intptr_t recycle, intptr_t poison, intptr_t memcap) {
        sv_base = base;
        sv_b = (sv_board *)(intptr_t)base;
        sv_stall = stall_ms; sv_tel = telemetry;
        sv_crash = crash; sv_dbst = dbst; sv_retire = retire; sv_recycle = recycle; sv_poison = poison; sv_memcap = memcap;
        sv_t0 = sv_wall();
        return 0;
      }

      /* ---- commands for Ruby ---- */
      static sv_qe *sv_push(int64_t kind) {
        if (!sv_grow((void **)&sv_q, &sv_qcap, sv_qn + 1, sizeof(sv_qe))) return &sv_qnone;
        sv_qe *e = &sv_q[sv_qn++];
        e->kind = kind;
        e->n[0] = e->n[1] = e->n[2] = e->n[3] = 0;
        e->s0[0] = e->s1[0] = e->s2[0] = e->s3[0] = 0;
        return e;
      }
      /* The next command (its kind; 0: none left), then its fields. */
      intptr_t rusp_sv_q_next(void) {
        if (sv_qh >= sv_qn) { sv_qh = sv_qn = 0; return 0; }
        sv_qcur = sv_q[sv_qh++];
        return (intptr_t)sv_qcur.kind;
      }
      intptr_t rusp_sv_q_n(intptr_t i) { return i >= 0 && i < 4 ? (intptr_t)sv_qcur.n[i] : 0; }
      const char *rusp_sv_q_s(intptr_t i) { return i == 0 ? sv_qcur.s0 : i == 1 ? sv_qcur.s1 : i == 2 ? sv_qcur.s2 : sv_qcur.s3; }

      /* lvl: Logging's levels (1 info, 2 warn, 3 error) */
      static void sv_log(int64_t lvl, const char *fmt, ...) {
        sv_qe *e = sv_push(Q_LOG);
        e->n[0] = lvl;
        va_list ap; va_start(ap, fmt);
        vsnprintf(e->s0, sizeof e->s0, fmt, ap);
        va_end(ap);
      }
      /* ev: 1 rusp.supervisor.exit, 2 group_failed, 3 group_retry */
      static void sv_emit(int64_t ev, int64_t a, int64_t b, int64_t c, const char *reason, const char *child, const char *group, const char *action) {
        if (!sv_tel) return;
        sv_qe *e = sv_push(Q_EMIT);
        e->n[0] = ev; e->n[1] = a; e->n[2] = b; e->n[3] = c;
        sv_copy_str(e->s0, sizeof e->s0, reason);
        sv_copy_str(e->s1, sizeof e->s1, child);
        sv_copy_str(e->s2, sizeof e->s2, group);
        sv_copy_str(e->s3, sizeof e->s3, action);
      }

      /* How the logs name a child ("worker 3", "job runner", the app child's name). */
      static const char *sv_lname(sv_ch *c) {
        static char b[4][300];
        static int k;
        char *o = b[k++ & 3];
        if (c->kind == K_WORKER) snprintf(o, 300, "worker %lld", (long long)c->idx);
        else if (c->kind == K_JOBS) snprintf(o, 300, "job runner");
        else if (c->kind == K_DYNAMIC) snprintf(o, 300, "%s/%s", c->owner, c->id);
        else snprintf(o, 300, "%s", c->id);
        return o;
      }

      /* ---- building the tree ---- */
      /* A group: -1 settings take the defaults (RUSP_MAX_RESTARTS,
         RUSP_MAX_RESTARTS_WITHIN_S, RUSP_GROUP_COOLDOWN_S); floor raises
         the default restart limit (the web group: one per worker). */
      intptr_t rusp_sv_g_add(const char *name, intptr_t strategy, intptr_t maxr, intptr_t within_ms, intptr_t cooldown_ms, intptr_t parent, intptr_t level, intptr_t floor) {
        if (!sv_grow((void **)&sv_g, &sv_capg, sv_ng + 1, sizeof(sv_gr))) return -1;
        sv_gr *g = &sv_g[sv_ng];
        memset(g, 0, sizeof *g);
        sv_copy_str(g->name, sizeof g->name, name);
        g->strategy = strategy;
        int64_t m = sv_env("RUSP_MAX_RESTARTS", 5);
        if (floor > m) m = floor;
        g->maxr = maxr >= 0 ? maxr : m;
        g->within = within_ms > 0 ? within_ms : sv_env("RUSP_MAX_RESTARTS_WITHIN_S", 10) * 1000;
        g->cooldown = cooldown_ms >= 0 ? cooldown_ms : sv_env("RUSP_GROUP_COOLDOWN_S", 10) * 1000;
        g->parent = parent;
        g->level = level;
        g->first = g->last = -1;
        sv_dirty = 1;
        return (intptr_t)sv_ng++;
      }

      /* A child, last in its group: its index (a slot a removed dynamic
         child left is reused). A worker with no id is "worker.<idx>". */
      intptr_t rusp_sv_c_add(intptr_t gi, const char *id, intptr_t kind, intptr_t idx, intptr_t policy, intptr_t shutdown_ms, intptr_t hb_ms, intptr_t beat) {
        if (gi < 0 || gi >= sv_ng) return -1;
        int64_t ci = -1;
        for (int64_t i = 0; i < sv_nc; i++) if (!sv_c[i].live) { ci = i; break; }
        if (ci < 0) {
          if (!sv_grow((void **)&sv_c, &sv_capc, sv_nc + 1, sizeof(sv_ch))) return -1;
          ci = sv_nc++;
        }
        sv_ch *c = &sv_c[ci];
        memset(c, 0, sizeof *c);
        c->live = 1; c->gi = gi; c->kind = kind; c->idx = idx; c->policy = policy; c->shutdown_ms = shutdown_ms;
        c->hb_ms = hb_ms; c->beat = beat; c->hub = -1; c->state = S_IDLE; c->backoff = 50; c->sub = -1; c->app = -1; c->ev = -1;
        if (kind == K_WORKER && !id[0]) snprintf(c->id, sizeof c->id, "worker.%" PRIdPTR, idx);
        else sv_copy_str(c->id, sizeof c->id, id);
        if (hb_ms > 0) sv_hb = 1;
        sv_gr *g = &sv_g[gi];
        c->prev = g->last; c->next = -1;
        if (g->last >= 0) sv_c[g->last].next = ci; else g->first = ci;
        g->last = ci;
        if (kind == K_WORKER && idx >= 0 && idx < SV_WORKERS) sv_wci[idx] = ci + 1;
        sv_dirty = 1;
        return (intptr_t)ci;
      }

      intptr_t rusp_sv_c_int(intptr_t ci, intptr_t f) { return sv_ok(ci) && f >= 0 && f < SV_NF ? (intptr_t)((int64_t *)&sv_c[ci])[f] : 0; }
      intptr_t rusp_sv_c_set(intptr_t ci, intptr_t f, intptr_t v) {
        if (!sv_ok(ci) || f < 0 || f >= SV_NF) return 0;
        ((int64_t *)&sv_c[ci])[f] = v;
        if (f == 6 && v > 0) sv_hb = 1; /* hb_ms */
        sv_dirty = 1;
        return 1;
      }
      /* 0 id, 1 owner group (a dynamic child), 2 last exit, 3 the log name */
      const char *rusp_sv_c_str(intptr_t ci, intptr_t w) {
        if (!sv_ok(ci)) return "";
        sv_ch *c = &sv_c[ci];
        return w == 0 ? c->id : w == 1 ? c->owner : w == 2 ? c->reason : sv_lname(c);
      }
      intptr_t rusp_sv_c_set_str(intptr_t ci, intptr_t w, const char *s) {
        if (!sv_ok(ci)) return 0;
        if (w == 1) sv_copy_str(sv_c[ci].owner, sizeof sv_c[ci].owner, s);
        else sv_copy_str(sv_c[ci].reason, sizeof sv_c[ci].reason, s);
        sv_dirty = 1;
        return 1;
      }
      /* 6 failed, 7 retry_at */
      intptr_t rusp_sv_g_int(intptr_t gi, intptr_t f) { return gi >= 0 && gi < sv_ng && f >= 0 && f < 14 ? (intptr_t)((int64_t *)&sv_g[gi])[f] : 0; }
      intptr_t rusp_sv_g_find(const char *name) {
        for (int64_t i = 0; i < sv_ng; i++) if (strcmp(sv_g[i].name, name) == 0) return (intptr_t)i;
        return -1;
      }
      /* The child of a process index (-1: none). */
      intptr_t rusp_sv_find(intptr_t idx) {
        if (idx >= 0 && idx < SV_WORKERS && sv_wci[idx]) return (intptr_t)(sv_wci[idx] - 1);
        for (int64_t i = 0; i < sv_nc; i++)
          if (sv_c[i].live && sv_c[i].kind != K_GROUP && sv_c[i].kind != K_WORKER && sv_c[i].idx == idx) return (intptr_t)i;
        return -1;
      }
      /* A member of the group with this id (-1: none). */
      intptr_t rusp_sv_g_child(intptr_t gi, const char *id) {
        if (gi < 0 || gi >= sv_ng) return -1;
        for (int64_t m = sv_g[gi].first; m >= 0; m = sv_c[m].next)
          if (sv_c[m].kind != K_GROUP && strcmp(sv_c[m].id, id) == 0) return (intptr_t)m;
        return -1;
      }
      intptr_t rusp_sv_g_count(intptr_t gi) {
        intptr_t n = 0;
        if (gi >= 0 && gi < sv_ng) for (int64_t m = sv_g[gi].first; m >= 0; m = sv_c[m].next) n++;
        return n;
      }
      static int sv_anc_failed(int64_t gi) {
        for (int64_t p = sv_g[gi].parent; p >= 0; p = sv_g[p].parent) if (sv_g[p].failed) return 1;
        return 0;
      }
      /* The group or one it sits in is failed. */
      intptr_t rusp_sv_g_blocked(intptr_t gi) { return gi >= 0 && gi < sv_ng && (sv_g[gi].failed || sv_anc_failed(gi)) ? 1 : 0; }
      /* Whether on-demand placement may fork this worker slot (not while it
         waits out a backoff or its group is failed). */
      intptr_t rusp_sv_slot_free(intptr_t idx) {
        intptr_t ci = rusp_sv_find(idx);
        return ci < 0 || sv_c[ci].state == S_IDLE ? 1 : 0;
      }

      /* The children of a group and of the groups nested in it, in start order. */
      static void sv_collect(int64_t gi, sv_vec *v) {
        for (int64_t m = sv_g[gi].first; m >= 0; m = sv_c[m].next) {
          if (sv_c[m].kind == K_GROUP) sv_collect(sv_c[m].sub, v);
          else sv_vpush(v, m);
        }
      }
      static void sv_all(sv_vec *v) {
        v->n = 0;
        for (int64_t i = 0; i < sv_ng; i++) if (sv_g[i].parent < 0) sv_collect(i, v);
      }
      /* Every child of the tree, in start order: how many (then rusp_sv_leaf). */
      intptr_t rusp_sv_leaves(void) { sv_all(&sv_lvs); return (intptr_t)sv_lvs.n; }
      intptr_t rusp_sv_leaf(intptr_t k) { return k >= 0 && k < sv_lvs.n ? (intptr_t)sv_lvs.v[k] : -1; }

      /* ---- the rules ---- */
      static int64_t sv_recent(sv_gr *g, int64_t now) {
        int64_t k = 0;
        while (k < g->nlog && g->log[k] <= now - g->within) k++;
        if (k) { memmove(g->log, g->log + k, (size_t)(g->nlog - k) * sizeof(int64_t)); g->nlog -= k; }
        return g->nlog;
      }
      static void sv_restarted(sv_gr *g, int64_t now) {
        if (sv_grow((void **)&g->log, &g->cap, g->nlog + 1, sizeof(int64_t))) g->log[g->nlog++] = now;
      }

      /* Starts (or restarts) a child: a restart counts in its restarts. A
         task runs in the master; a process is forked by Ruby (fork: 0
         returns 1 for the caller to fork it, 1 queues the fork). */
      static intptr_t sv_launch(int64_t ci, int64_t now, int queue) {
        sv_ch *c = &sv_c[ci];
        if (c->kind == K_STEP || c->kind == K_GROUP) return 0;
        if (c->started_wall > 0) c->restarts++;
        c->batch = 0;
        c->stop = W_NONE;
        c->state = S_RUN; /* (a process: its pid once forked) */
        sv_dirty = 1;
        if (c->kind == K_TASK) {
          c->pid = 0;
          c->started_ms = now;
          c->started_wall = sv_wall();
          return 0;
        }
        if (!queue) return 1;
        sv_push(Q_LAUNCH)->n[0] = ci;
        return 0;
      }
      intptr_t rusp_sv_launch(intptr_t ci) { return sv_ok(ci) ? sv_launch(ci, sv_now_ms(), 0) : 0; }

      /* A process forked for the child of this process index. */
      intptr_t rusp_sv_started(intptr_t idx, intptr_t pid, intptr_t started_ms) {
        intptr_t ci = rusp_sv_find(idx);
        if (ci < 0) return 0;
        sv_ch *c = &sv_c[ci];
        c->pid = pid; c->state = S_RUN; c->started_ms = started_ms; c->started_wall = sv_wall();
        c->stop = W_NONE; c->kill_at = 0; c->batch = 0;
        sv_dirty = 1;
        return 1;
      }

      /* SIGTERM; SIGKILL follows at the child's shutdown deadline. */
      static void sv_halt(sv_ch *c, int64_t why, int64_t now) {
        c->stop = why;
        c->state = S_STOPPING;
        c->kill_at = now + c->shutdown_ms;
        if (c->pid > 0) kill((pid_t)c->pid, SIGTERM);
        sv_dirty = 1;
      }
      intptr_t rusp_sv_halt(intptr_t ci, intptr_t why) {
        if (sv_ok(ci)) sv_halt(&sv_c[ci], why, sv_now_ms());
        return 0;
      }

      /* A dynamic child leaves the tree; its id is free again (and, through
         Ruby, its heartbeat and hub slots). */
      static void sv_remove(int64_t ci) {
        sv_ch *c = &sv_c[ci];
        sv_gr *g = &sv_g[c->gi];
        if (c->prev >= 0) sv_c[c->prev].next = c->next; else g->first = c->next;
        if (c->next >= 0) sv_c[c->next].prev = c->prev; else g->last = c->prev;
        sv_qe *e = sv_push(Q_REMOVE);
        e->n[0] = c->beat; e->n[1] = c->hub; e->n[2] = ci;
        sv_log(1, "%s removed", sv_lname(c));
        c->live = 0; c->beat = -1; c->hub = -1;
        sv_dirty = 1;
      }
      intptr_t rusp_sv_remove(intptr_t ci) {
        if (sv_ok(ci) && sv_c[ci].kind == K_DYNAMIC) sv_remove(ci);
        return 0;
      }

      /* A replacement for the dashboard's log; its latency is filled in
         when the successor accepts (rusp_sv_tick). */
      static void sv_note(sv_ch *c, const char *what, const char *fmt, ...) {
        if (sv_ev_n >= 64) { memmove(sv_evs, sv_evs + 1, 63 * sizeof(sv_ev)); sv_ev_n--; sv_ev_first++; }
        sv_ev *e = &sv_evs[sv_ev_n++];
        e->wall = sv_wall();
        e->ms = -1;
        sv_copy_str(e->child, sizeof e->child, sv_lname(c));
        sv_copy_str(e->what, sizeof e->what, what);
        va_list ap; va_start(ap, fmt);
        vsnprintf(e->reason, sizeof e->reason, fmt, ap);
        va_end(ap);
        c->ev = sv_ev_first + sv_ev_n - 1;
        sv_dirty = 1;
      }

      static void sv_emit_exit(sv_ch *c, sv_gr *g, const char *action, int64_t now) {
        sv_emit(1, now - c->started_ms, c->restarts, 0, c->reason, c->id, g->name, action);
      }

      /* rest_for_one / one_for_all: the members a restart at member `pos`
         takes along (a nested group with all its children) join the
         group's batch. */
      static void sv_join(sv_ch *m) {
        if (m->kind == K_TASK || m->kind == K_STEP) return;
        if (m->pid != 0 || m->state == S_BACKOFF || m->state == S_HELD) m->batch = 1;
      }
      static void sv_mark(int64_t gi, int64_t pos, int64_t at) {
        sv_gr *g = &sv_g[gi];
        if (!g->pending || at > g->batch_at) g->batch_at = at;
        g->pending = 1;
        int after = 0;
        for (int64_t m = g->first; m >= 0; m = sv_c[m].next) {
          if (m == pos) { after = 1; continue; }
          if (g->strategy != 2 && !after) continue; /* (2: one_for_all) */
          if (sv_c[m].kind == K_GROUP) {
            sv_vec v = {0};
            sv_collect(sv_c[m].sub, &v);
            for (int64_t i = 0; i < v.n; i++) sv_join(&sv_c[v.v[i]]);
            free(v.v);
          } else sv_join(&sv_c[m]);
        }
      }

      static void sv_fail(int64_t gi, const char *last, int64_t now);
      /* To its parent a nested group is one member: its failure is one
         restart there, and the parent's strategy takes its siblings along. */
      static void sv_escalate(int64_t gi, int64_t now) {
        int64_t pi = sv_g[gi].parent;
        if (pi < 0 || sv_g[pi].failed) return;
        sv_gr *p = &sv_g[pi];
        sv_restarted(p, now);
        if (sv_recent(p, now) > p->maxr) {
          char last[200];
          snprintf(last, sizeof last, "group %s failed", sv_g[gi].name);
          sv_fail(pi, last, now);
        } else if (p->strategy != 0) {
          int64_t pos = -1;
          for (int64_t m = p->first; m >= 0; m = sv_c[m].next) if (sv_c[m].kind == K_GROUP && sv_c[m].sub == gi) pos = m;
          sv_mark(pi, pos, sv_g[gi].retry_at);
        }
      }

      /* Past its restart intensity: the group's stopped children stay down
         until the cool-down ends; /up answers 503 meanwhile. */
      static void sv_fail(int64_t gi, const char *last, int64_t now) {
        sv_gr *g = &sv_g[gi];
        g->failed = 1;
        g->retry_at = now + g->cooldown;
        snprintf(g->reason, sizeof g->reason, "%lld restarts within %llds (limit %lld); last: %s", (long long)g->nlog,
                 (long long)(g->within / 1000), (long long)g->maxr, last);
        g->pending = 0;
        sv_vec v = {0};
        sv_collect(gi, &v);
        for (int64_t i = 0; i < v.n; i++) {
          sv_ch *m = &sv_c[v.v[i]];
          if (m->pid == 0 && (m->state == S_BACKOFF || m->state == S_WAITING)) m->state = S_HELD;
          m->batch = 0;
        }
        free(v.v);
        sv_log(3, "supervision: group %s FAILED: %s. Its stopped children stay down for %llds, then the group is retried; the health check answers 503 meanwhile",
               g->name, g->reason, (long long)(g->cooldown / 1000));
        sv_emit(2, g->nlog, g->within / 1000, g->cooldown / 1000, g->reason, "", g->name, "");
        sv_dirty = 1;
        sv_escalate(gi, now);
      }

      /* The cool-down is over: a fresh count (for the groups nested in it
         too), and the held children start again, in order. */
      static void sv_retry(int64_t gi, int64_t now) {
        sv_gr *g = &sv_g[gi];
        g->failed = 0;
        g->nlog = 0;
        for (int64_t x = 0; x < sv_ng; x++)
          for (int64_t p = sv_g[x].parent; p >= 0; p = sv_g[p].parent)
            if (p == gi) { sv_g[x].failed = 0; sv_g[x].nlog = 0; sv_g[x].reason[0] = 0; break; }
        sv_vec v = {0};
        sv_collect(gi, &v);
        int64_t held = 0;
        for (int64_t i = 0; i < v.n; i++) if (sv_c[v.v[i]].state == S_HELD) held++;
        sv_log(2, "supervision: group %s: cool-down over; restarting %lld held child(ren)", g->name, (long long)held);
        sv_emit(3, held, 0, 0, g->reason, "", g->name, "");
        g->reason[0] = 0;
        for (int64_t i = 0; i < v.n; i++) if (sv_c[v.v[i]].state == S_HELD) sv_launch(v.v[i], now, 1);
        free(v.v);
        sv_dirty = 1;
      }

      /* A child exited on its own (or after the master stopped it for a
         sibling, a stale heartbeat or a stall): its restart policy, its
         group's intensity and strategy decide what happens. */
      static void sv_exited(int64_t ci, int failed, int64_t pid, int64_t now) {
        sv_ch *c = &sv_c[ci];
        sv_gr *g = &sv_g[c->gi];
        int64_t why = c->stop;
        char tmp[320];
        c->stop = W_NONE;
        if (why == W_REMOVE) {
          sv_log(1, "%s (pid %lld) stopped (%s)", sv_lname(c), (long long)pid, c->reason);
          sv_remove(ci);
          return;
        }
        if (why == W_STRATEGY) { c->state = g->failed ? S_HELD : S_WAITING; return; } /* restarts with its group's batch */
        int abnormal = failed || why == W_HEARTBEAT || why == W_STALL;
        if (why == W_STALL) {
          snprintf(tmp, sizeof tmp, "stalled: %lld ms of CPU without a loop pass, killed (%s)", (long long)sv_stall, c->reason);
          sv_copy_str(c->reason, sizeof c->reason, tmp);
        }
        if (why == W_HEARTBEAT) {
          snprintf(tmp, sizeof tmp, "no heartbeat for %llds, %s", (long long)(c->hb_ms / 1000), c->reason);
          sv_copy_str(c->reason, sizeof c->reason, tmp);
        }
        if (c->policy == P_TEMPORARY || (c->policy == P_TRANSIENT && !abnormal)) {
          c->state = S_EXITED;
          c->batch = 0;
          sv_log(1, "%s (pid %lld) exited (%s); not restarted (%s)", sv_lname(c), (long long)pid, c->reason, sv_name(SV_POLICY, 3, c->policy));
          sv_emit_exit(c, g, "exited", now);
          if (c->kind == K_DYNAMIC) sv_remove(ci);
          return;
        }
        /* A fresh process at once; one that keeps dying within a second of
           starting backs off (100 ms doubling to 5 s). */
        int64_t delay = now - c->started_ms < 1000 ? (c->backoff * 2 < 5000 ? c->backoff * 2 : 5000) : 0;
        sv_note(c, why == W_STALL ? "stall" : why == W_HEARTBEAT ? "heartbeat" : "crash", "pid %lld: %s", (long long)pid, c->reason);
        c->backoff = delay;
        if (g->failed) {
          c->state = S_HELD;
          c->batch = 0;
          sv_log(1, "%s (pid %lld) exited (%s); held until group %s is retried", sv_lname(c), (long long)pid, c->reason, g->name);
          sv_emit_exit(c, g, "held", now);
          return;
        }
        sv_restarted(g, now);
        if (sv_recent(g, now) > g->maxr) {
          c->state = S_HELD;
          c->batch = 0;
          char last[700];
          snprintf(last, sizeof last, "%s (pid %lld) exited (%s)", sv_lname(c), (long long)pid, c->reason);
          sv_fail(c->gi, last, now);
          sv_emit_exit(c, g, "held", now);
          return;
        }
        sv_log(1, "%s (pid %lld) exited (%s); restarting in %lldms", sv_lname(c), (long long)pid, c->reason, (long long)delay);
        sv_emit_exit(c, g, "restart", now);
        c->state = S_BACKOFF;
        c->restart_at = now + delay;
        if (g->strategy == 0) { /* one_for_one */
          if (delay == 0) sv_launch(ci, now, 1);
          return;
        }
        /* rest_for_one / one_for_all: the siblings it takes along are
           stopped (last first, one at a time: rusp_sv_tick) and everyone
           restarts in order. */
        c->batch = 1;
        sv_mark(c->gi, ci, now + delay);
      }

      /* The master reaped `pid` (its status from rusp_sv_reap): what the
         tree does about it. stopping: the server is shutting down;
         dbsetup: worker 0 runs the database setup. The child's index, or
         -1 when the pid is none of the tree's. */
      intptr_t rusp_sv_exit(intptr_t pid, intptr_t stopping, intptr_t dbsetup) {
        int64_t sig = WIFSIGNALED(sv_wst) ? WTERMSIG(sv_wst) : 0, code = WIFEXITED(sv_wst) ? WEXITSTATUS(sv_wst) : -1;
        int64_t ci = -1, now = sv_now_ms();
        for (int64_t i = 0; i < sv_nc; i++) if (sv_c[i].live && sv_c[i].kind != K_GROUP && sv_c[i].pid == pid) { ci = i; break; }
        if (ci < 0 || pid <= 0) return -1;
        sv_ch *c = &sv_c[ci];
        c->pid = 0;
        c->kill_at = 0;
        c->exited_ms = now;
        if (sig) snprintf(c->reason, sizeof c->reason, "signal %lld", (long long)sig);
        else if (code == sv_crash) snprintf(c->reason, sizeof c->reason, "crashed: an error escaped its event loop, status %lld", (long long)code);
        else snprintf(c->reason, sizeof c->reason, "status %lld", (long long)code);
        c->exited_wall = sv_wall();
        sv_dirty = 1;
        if (stopping) { c->state = S_STOPPED; c->batch = 0; return (intptr_t)ci; }
        if (c->kind == K_WORKER && c->idx == 0 && dbsetup && sig == 0 && code == sv_dbst) { sv_push(Q_DBFAIL); return (intptr_t)ci; }
        if (c->kind == K_WORKER && sig == 0 && c->stop == W_NONE) {
          /* Stopped for being idle (EventLoop#retire_check): the load forks it again. */
          if (code == sv_retire) { c->state = S_IDLE; sv_copy_str(c->reason, sizeof c->reason, "idle"); return (intptr_t)ci; }
          if (code == sv_recycle) { /* it gave its memory back (Config#recycle_mb); nothing failed */
            sv_copy_str(c->reason, sizeof c->reason, "recycled");
            sv_push(Q_SPAWN)->n[0] = c->idx;
            return (intptr_t)ci;
          }
          if (code == sv_poison || code == sv_memcap) { /* past its error budget or its memory cap: replaced at once, not a crash */
            const char *what = code == sv_poison ? "error budget" : "memory cap";
            snprintf(c->reason, sizeof c->reason, "retired: %s", what);
            sv_log(1, "%s (pid %lld) retired (%s); replacing it", sv_lname(c), (long long)pid, what);
            sv_note(c, what, "pid %lld retired", (long long)pid);
            sv_push(Q_SPAWN)->n[0] = c->idx;
            return (intptr_t)ci;
          }
        }
        sv_exited(ci, sig != 0 || code != 0, pid, now);
        return (intptr_t)ci;
      }

      static void sv_gtick(int64_t gi, int64_t now) {
        sv_gr *g = &sv_g[gi];
        if (sv_anc_failed(gi)) return; /* (its retry restarts this subtree too) */
        if (g->failed) { if (now >= g->retry_at) sv_retry(gi, now); return; }
        if (g->pending) {
          /* the batch's running members stop one at a time, last first */
          sv_vec v = {0};
          sv_collect(gi, &v);
          for (int64_t i = v.n - 1; i >= 0; i--) {
            sv_ch *m = &sv_c[v.v[i]];
            if (m->batch && m->pid != 0) {
              if (m->state != S_STOPPING) sv_halt(m, W_STRATEGY, now);
              free(v.v);
              return;
            }
          }
          if (now >= g->batch_at) {
            g->pending = 0;
            for (int64_t i = 0; i < v.n; i++) {
              sv_ch *m = &sv_c[v.v[i]];
              if (!m->batch) continue;
              m->batch = 0;
              if (m->policy == P_TEMPORARY && m->state == S_WAITING) m->state = S_EXITED;
              else sv_launch(v.v[i], now, 1);
            }
          }
          free(v.v);
          return;
        }
        for (int64_t m = g->first; m >= 0; m = sv_c[m].next)
          if (sv_c[m].kind != K_GROUP && sv_c[m].state == S_BACKOFF && sv_c[m].pid == 0 && now >= sv_c[m].restart_at) sv_launch(m, now, 1);
      }

      /* Every turn of the master's loop: replacement latencies, stalled
         workers, kill deadlines, heartbeats; then, unless shutting down,
         due restarts, batches (rest_for_one, one_for_all), cool-downs. */
      intptr_t rusp_sv_tick(void) {
        int64_t now = sv_now_ms();
        for (int64_t ci = 0; ci < sv_nc; ci++) {
          sv_ch *c = &sv_c[ci];
          if (!c->live || c->kind == K_GROUP || c->pid == 0) continue;
          if (c->ev >= 0) {
            /* its predecessor's exit to its first loop pass (accepting); for
               other children, to their fork */
            int64_t ready = c->kind == K_WORKER ? rusp_sv_wbeat_at(sv_base, c->idx) : c->started_ms;
            if (ready > 0) {
              int64_t i = c->ev - sv_ev_first;
              if (i >= 0 && i < sv_ev_n) {
                sv_evs[i].ms = ready - c->exited_ms;
                if (c->kind == K_WORKER) sv_log(1, "%s replaced in %lld ms (exit to accepting)", sv_lname(c), (long long)(ready - c->exited_ms));
              }
              c->ev = -1;
              sv_dirty = 1;
            }
          }
          if (c->kind == K_WORKER && sv_stall > 0 && c->stop == W_NONE && !sv_shut) {
            /* Stuck, not starved: once a worker misses its heartbeat (no loop
               pass for 200 ms) its CPU time is noted, and it is killed only
               when it has run RUSP_WORKER_STALL_MS on a CPU since without a
               pass -- a loop that spins. One that waits for a CPU (a loaded
               machine), is stopped, or sits in a blocking call is left
               alone. (No heartbeat yet: still starting.) */
            int64_t beat = rusp_sv_wbeat_at(sv_base, c->idx);
            if (beat > 0 && now - beat > 200) {
              /* (the CPU time is a syscall: read once per window, at most four
                 times per RUSP_WORKER_STALL_MS and once a second, not every turn) */
              int64_t every = sv_stall / 4 < 1000 ? sv_stall / 4 : 1000;
              int64_t cpu = -1;
              int first = c->stall_mark == 0 || c->stall_beat != beat;
              if (first || now - c->stall_look >= every) { cpu = rusp_sv_cpu_ms(c->pid); c->stall_look = now; }
              if (first) {
                c->stall_mark = now; c->stall_beat = beat; c->stall_cpu = cpu;
              } else if (cpu >= 0 && c->stall_cpu >= 0 && cpu - c->stall_cpu >= sv_stall) {
                sv_log(2, "%s (pid %lld) stalled: %lld ms of CPU without a loop pass (RUSP_WORKER_STALL_MS=%lld); killed, a fresh worker replaces it",
                       sv_lname(c), (long long)c->pid, (long long)(cpu - c->stall_cpu), (long long)sv_stall);
                c->stop = W_STALL;
                snprintf(c->reason, sizeof c->reason, "stalled %llds", (long long)((now - beat) / 1000));
                kill((pid_t)c->pid, SIGKILL);
                continue;
              }
            }
          }
          if (c->kill_at > 0 && now >= c->kill_at) {
            kill((pid_t)c->pid, SIGKILL);
            c->kill_at = 0;
            sv_log(1, "%s (pid %lld) did not stop within %lldms; killed", sv_lname(c), (long long)c->pid, (long long)c->shutdown_ms);
          } else if (c->hb_ms > 0 && c->stop == W_NONE && !sv_shut) {
            int64_t age = rusp_sv_beat_age(sv_base, c->beat);
            if (age < 0) age = now - c->started_ms; /* (none yet: counted from its start) */
            if (age > c->hb_ms) {
              sv_log(2, "%s (pid %lld): no heartbeat for %llds (timeout %llds); restarting it", sv_lname(c), (long long)c->pid,
                     (long long)(age / 1000), (long long)(c->hb_ms / 1000));
              sv_halt(c, W_HEARTBEAT, now);
            }
          }
        }
        if (!sv_shut) for (int64_t gi = 0; gi < sv_ng; gi++) sv_gtick(gi, now);
        return 0;
      }

      /* SIGTERM/SIGINT: children stop in the reverse of the tree's order,
         one step at a time (all the workers are one step); a step's
         children that outlive their shutdown timeout are killed. */
      intptr_t rusp_sv_shutdown_begin(void) {
        sv_vec v = {0};
        sv_shut = 1;
        sv_all(&v);
        sv_stop.n = 0;
        for (int64_t i = v.n - 1; i >= 0; i--) sv_vpush(&sv_stop, v.v[i]);
        free(v.v);
        sv_stop_i = 0;
        sv_sent = 0;
        for (int64_t i = 0; i < sv_nc; i++) {
          sv_ch *c = &sv_c[i];
          if (!c->live || c->kind == K_GROUP) continue;
          c->batch = 0;
          if (c->pid == 0 && c->kind != K_STEP) c->state = S_STOPPED;
        }
        for (int64_t i = 0; i < sv_ng; i++) sv_g[i].pending = 0;
        sv_dirty = 1;
        return 0;
      }
      /* 1 once every step has stopped. */
      intptr_t rusp_sv_shutdown_step(void) {
        int64_t now = sv_now_ms();
        while (sv_stop_i < sv_stop.n) {
          int64_t *o = sv_stop.v, i = sv_stop_i, j = i + 1;
          if (sv_c[o[i]].kind == K_WORKER) while (j < sv_stop.n && sv_c[o[j]].kind == K_WORKER) j++;
          if (!sv_sent) {
            if (i == 0 || sv_c[o[i - 1]].gi != sv_c[o[i]].gi) sv_log(1, "shutdown: stopping group %s", sv_g[sv_c[o[i]].gi].name);
            for (int64_t k = i; k < j; k++) {
              sv_ch *s = &sv_c[o[k]];
              if (s->pid != 0) sv_halt(s, W_SHUTDOWN, now);
              else if (s->kind != K_STEP) s->state = S_STOPPED;
            }
            sv_sent = 1;
          }
          for (int64_t k = i; k < j; k++) if (sv_c[o[k]].pid != 0) return 0;
          sv_stop_i = j;
          sv_sent = 0;
        }
        return 1;
      }

      /* A boot step, run by Ruby in a process of its own. */
      intptr_t rusp_sv_step_begin(intptr_t ci) {
        if (!sv_ok(ci)) return 0;
        sv_c[ci].state = S_RUN;
        sv_c[ci].started_wall = sv_wall();
        sv_dirty = 1;
        return 1;
      }
      /* why: "" when it finished, else why not. */
      intptr_t rusp_sv_step_end(intptr_t ci, const char *why, intptr_t took) {
        if (!sv_ok(ci)) return 0;
        sv_ch *c = &sv_c[ci];
        c->state = why[0] ? S_FAILED : S_DONE;
        if (why[0]) snprintf(c->reason, sizeof c->reason, "%s after %" PRIdPTR " ms", why, took);
        else snprintf(c->reason, sizeof c->reason, "done in %" PRIdPTR " ms", took);
        c->exited_wall = sv_wall();
        sv_dirty = 1;
        return 1;
      }

      /* ---- the published state, from the tables ---- */
      static void sv_pub_group(int64_t gi, int64_t now, int64_t wall, intptr_t me) {
        sv_gr *g = &sv_g[gi];
        rusp_sv_out_group(g->name, g->strategy, g->maxr, g->within / 1000, g->cooldown / 1000, g->failed ? 1 : 0, sv_recent(g, now),
                          g->failed ? wall + g->retry_at - now : 0, g->reason, g->parent >= 0 ? sv_g[g->parent].name : "", g->level);
        for (int64_t m = g->first; m >= 0; m = sv_c[m].next) {
          sv_ch *c = &sv_c[m];
          if (c->kind == K_GROUP) { sv_pub_group(c->sub, now, wall, me); continue; }
          int64_t age = c->hb_ms > 0 && c->pid != 0 ? rusp_sv_beat_age(sv_base, c->beat) : -1;
          rusp_sv_out_child(g->name, c->id, c->kind, c->policy, c->shutdown_ms, c->state, c->kind == K_TASK && c->state == S_RUN ? me : c->pid,
                            c->started_wall, c->restarts, c->reason, c->exited_wall, c->hb_ms, age >= 0 ? wall - age : 0, g->level);
        }
      }
      /* The state for /up, the dashboard and `bin/<app> supervisor`, into
         the shared mapping and the state file (path; "" none), when
         something changed (and once a second while children report
         heartbeats): 1 published, 0 nothing to do, -1 the file could not
         be written. */
      /* The next rusp_sv_pub_tree publishes even if nothing changed. */
      intptr_t rusp_sv_touch(void) { sv_dirty = 1; return 0; }
      intptr_t rusp_sv_pub_tree(intptr_t port, const char *path) {
        int64_t now = sv_now_ms();
        if (!sv_dirty && !(sv_hb && now - sv_pub_ms >= 1000)) return 0;
        sv_dirty = 0;
        sv_pub_ms = now;
        int64_t wall = sv_wall();
        intptr_t me = (intptr_t)getpid();
        static char reason[SV_REASON];
        size_t rl = 0;
        intptr_t failed = 0;
        reason[0] = 0;
        rusp_sv_out_master(me, port, sv_t0, wall);
        for (int64_t i = 0; i < sv_ng; i++) {
          if (!sv_g[i].failed) continue;
          failed++;
          int n = snprintf(reason + rl, sizeof reason - rl, "%sgroup %s failed: %s", rl ? "; " : "", sv_g[i].name, sv_g[i].reason);
          if (n > 0) rl = rl + (size_t)n < sizeof reason ? rl + (size_t)n : sizeof reason - 1;
        }
        for (int64_t i = 0; i < sv_ng; i++) if (sv_g[i].parent < 0) sv_pub_group(i, now, wall, me);
        for (int64_t i = 0; i < sv_ev_n; i++) rusp_sv_out_event(sv_evs[i].wall, sv_evs[i].child, sv_evs[i].what, sv_evs[i].reason, sv_evs[i].ms);
        return rusp_sv_out_publish(sv_base, reason, failed, path) < 0 ? -1 : 1;
      }
    C
    ffi_func :rusp_sv_create, [], :long
    ffi_func :rusp_sv_beat, [:long, :long], :long
    ffi_func :rusp_sv_beat_reset, [:long, :long], :long
    ffi_func :rusp_sv_beat_age, [:long, :long], :long
    ffi_func :rusp_sv_publish, [:long, :str, :long, :str, :long, :long], :long
    ffi_func :rusp_sv_text, [:long], :str
    ffi_func :rusp_sv_reason, [:long], :str
    ffi_func :rusp_sv_failed, [:long], :long
    ffi_func :rusp_sv_pid_alive, [:long], :long
    ffi_func :rusp_sv_beats_max, [], :long
    ffi_func :rusp_sv_wbeat, [:long, :long, :long], :long
    ffi_func :rusp_sv_wbeat_at, [:long, :long], :long
    ffi_func :rusp_sv_cpu_ms, [:long], :long
    ffi_func :rusp_sv_sigchld, [:long], :long
    ffi_func :rusp_sv_req_submit, [:long, :long, :str, :str, :str, :long], :long
    ffi_func :rusp_sv_req_state, [:long, :long], :long
    ffi_func :rusp_sv_req_result, [:long, :long], :long
    ffi_func :rusp_sv_req_pid, [:long, :long], :long
    ffi_func :rusp_sv_req_op, [:long, :long], :long
    ffi_func :rusp_sv_req_restart, [:long, :long], :long
    ffi_func :rusp_sv_req_group, [:long, :long], :str
    ffi_func :rusp_sv_req_id, [:long, :long], :str
    ffi_func :rusp_sv_req_arg, [:long, :long], :str
    ffi_func :rusp_sv_req_err, [:long, :long], :str
    ffi_func :rusp_sv_req_free, [:long, :long], :long
    ffi_func :rusp_sv_req_next, [:long], :long
    ffi_func :rusp_sv_req_done, [:long, :long, :long, :long, :str], :long
    ffi_func :rusp_sv_req_sweep, [:long], :long
    ffi_func :rusp_sv_wake, [:long], :long
    ffi_func :rusp_sv_reexec_check, [:str, :str], :long, blocking: true
    ffi_func :rusp_sv_reexec, [:str, :str, :long, :str, :str], :long
    ffi_func :rusp_sv_strerror, [:long], :str
    ffi_func :rusp_sv_sleep, [:long, :long], :long, blocking: true
    ffi_func :rusp_sv_task_claim, [:long, :str], :long
    ffi_func :rusp_sv_task_finish, [:long, :long, :long, :long], :long
    ffi_func :rusp_sv_task_poll, [:long, :long, :long], :long
    ffi_func :rusp_sv_task_release_pid, [:long, :long], :long
    ffi_func :rusp_sv_tasks_text, [:long], :str
    ffi_func :rusp_sv_reap, [], :long
    ffi_func :rusp_sv_text_master, [:str], :long
    ffi_func :rusp_sv_text_failed, [:str], :long
    ffi_func :rusp_sv_render, [:str, :long], :str
    ffi_func :rusp_sv_msg, [:long, :str, :str, :str, :long, :long, :long], :str
    ffi_func :rusp_sv_init, [:long, :long, :long, :long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_sv_q_next, [], :long
    ffi_func :rusp_sv_q_n, [:long], :long
    ffi_func :rusp_sv_q_s, [:long], :str
    ffi_func :rusp_sv_g_add, [:str, :long, :long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_sv_c_add, [:long, :str, :long, :long, :long, :long, :long, :long], :long
    ffi_func :rusp_sv_c_int, [:long, :long], :long
    ffi_func :rusp_sv_c_set, [:long, :long, :long], :long
    ffi_func :rusp_sv_c_str, [:long, :long], :str
    ffi_func :rusp_sv_c_set_str, [:long, :long, :str], :long
    ffi_func :rusp_sv_g_int, [:long, :long], :long
    ffi_func :rusp_sv_g_find, [:str], :long
    ffi_func :rusp_sv_find, [:long], :long
    ffi_func :rusp_sv_g_child, [:long, :str], :long
    ffi_func :rusp_sv_g_count, [:long], :long
    ffi_func :rusp_sv_g_blocked, [:long], :long
    ffi_func :rusp_sv_slot_free, [:long], :long
    ffi_func :rusp_sv_leaves, [], :long
    ffi_func :rusp_sv_leaf, [:long], :long
    ffi_func :rusp_sv_launch, [:long], :long
    ffi_func :rusp_sv_started, [:long, :long, :long], :long
    ffi_func :rusp_sv_halt, [:long, :long], :long
    ffi_func :rusp_sv_remove, [:long], :long
    ffi_func :rusp_sv_exit, [:long, :long, :long], :long
    ffi_func :rusp_sv_tick, [], :long
    ffi_func :rusp_sv_shutdown_begin, [], :long
    ffi_func :rusp_sv_shutdown_step, [], :long
    ffi_func :rusp_sv_step_begin, [:long], :long
    ffi_func :rusp_sv_step_end, [:long, :str, :long], :long
    ffi_func :rusp_sv_pub_tree, [:long, :str], :long
  end

  $rusp_sv_wake = -1 # the write end of the master's wake pipe

  # Raised by Rusp.supervisor and the tree's declarations.
  class SupervisionError < Error; end

  module Supervision
    PERMANENT = 0
    TRANSIENT = 1
    TEMPORARY = 2
    POLICIES = ["permanent", "transient", "temporary"]

    ONE_FOR_ONE = 0
    REST_FOR_ONE = 1
    ONE_FOR_ALL = 2
    STRATEGIES = ["one_for_one", "rest_for_one", "one_for_all"]

    # kinds of child
    WORKER = 0 # an event loop (Server)
    JOBS = 1 # the job runner (and the scheduler)
    SERVICE = 2 # an app child (Rusp.supervise)
    TASK = 3 # periodic work inside the master itself (no process)
    CHECKPOINTER = 4 # the WAL checkpointer in its own process
    GROUP = 5 # a nested group, one member of its parent
    STEP = 6 # a boot step (Rusp.boot_step, the database setup)
    DYNAMIC = 7 # a child of a dynamic group (Rusp.supervisor.start_child)
    KINDS = ["worker", "jobs", "service", "task", "process", "group", "step", "dynamic"]
    BUILT_IN = ["system", "jobs", "web"]

    # states
    S_RUNNING = 0
    S_BACKOFF = 1 # exited; restarts once its backoff (or its group's batch) is due
    S_STOPPING = 2 # SIGTERM sent; SIGKILL at its shutdown deadline
    S_HELD = 3 # exited while its group is failed: restarts after the cool-down
    S_EXITED = 4 # exited and not restarted (its policy)
    S_IDLE = 5 # not running by design (a worker the load does not need, a lazy job runner)
    S_WAITING = 6 # stopped for a sibling's restart (rest_for_one, one_for_all)
    S_STOPPED = 7 # stopped by the shutdown
    S_DONE = 8 # a boot step that finished
    S_FAILED = 9 # a boot step that failed
    STATES = ["running", "restarting", "stopping", "held", "exited", "idle", "waiting", "stopped", "done", "failed"]

    # why the master stopped a child
    STOP_NONE = 0
    STOP_STRATEGY = 1
    STOP_SHUTDOWN = 2
    STOP_HEARTBEAT = 3
    STOP_REMOVE = 4 # Rusp.supervisor.stop_child
    STOP_STALL = 5 # a worker whose loop stopped turning (RUSP_WORKER_STALL_MS)

    # requests to the master
    OP_START = 1
    OP_STOP = 2
    DYN_HUB = 16 # broadcast hub slots for dynamic children (the ones past them broadcast nothing)

    # A child's fields in the tree's table (rusp_sv_c_int, rusp_sv_c_set)
    F_KIND = 2
    F_IDX = 3
    F_BEAT = 7
    F_HUB = 8
    F_PID = 9
    F_STATE = 10
    F_RESTARTS = 13
    F_STOP = 17
    F_SUB = 21
    F_STEP_MS = 22
    F_READY_MS = 23
    F_APP = 24
    # ... a group's (rusp_sv_g_int)
    G_FAILED = 6
    G_RETRY_AT = 7

    # what the tree asks of Ruby (rusp_sv_q_next)
    Q_LOG = 1 # a log line: level, text
    Q_LAUNCH = 2 # fork child n0
    Q_SPAWN = 3 # fork process index n0 again (a worker retired or recycled: not a restart)
    Q_EMIT = 4 # a telemetry event
    Q_DBFAIL = 5 # worker 0's database setup failed
    Q_REMOVE = 6 # a dynamic child left: its heartbeat (n0) and hub (n1) slots are free, child n2

    #: (String, Integer) -> Integer
    def self.env_i(name, default)
      v = ENV[name]
      v.nil? || v.empty? ? default : v.to_i
    end

    #: (String, String) -> Integer
    def self.policy(s, who)
      i = POLICIES.index(s)
      raise Error, "Rusp.supervise #{who}: restart: must be :permanent, :transient or :temporary (not #{s})" if i.nil?
      i
    end

    # Wall clock in ms (what the published state's times are in).
    #: () -> Integer
    def self.wall_ms
      (Time.now.to_f * 1000).to_i
    end

    #: () -> String
    def self.status_path
      p = ENV["RUSP_SUPERVISOR_FILE"]
      p.nil? ? "tmp/supervisor.txt" : p
    end

    # "" while every group runs; else why the health check fails. Read
    # only when /up is asked for.
    #: () -> String
    def self.health_failure
      base = $rusp_sv_base
      return "" if base == 0 || SupervisionNative.rusp_sv_failed(base) == 0
      r = SupervisionNative.rusp_sv_reason(base)
      r.empty? ? "a supervision group failed" : r
    end

    # The published state, as records (M: master, G: group, C: child).
    #: (String) -> Array[Array[String]]
    def self.records(text)
      out = [[""]]
      out.pop
      text.split("\n").each do |line|
        next if line.empty?
        out << line.split("\t", -1)
      end
      out
    end

    # The state the master published, read from the shared mapping (a
    # worker: the dashboard).
    #: () -> Array[Array[String]]
    def self.live_records
      records(SupervisionNative.rusp_sv_text($rusp_sv_base))
    end

    #: (Array[String], Integer) -> String
    def self.field(r, i)
      i < r.size ? r[i].to_s : ""
    end

    #: (Array[String], Integer) -> Integer
    def self.int(r, i)
      field(r, i).to_i
    end


    # Keys running now: [key, pid, ms running, waiters] each (the dashboard).
    #: () -> Array[Array[String]]
    def self.tasks_in_flight
      out = [[""]]
      out.pop
      return out if $rusp_sv_base == 0
      SupervisionNative.rusp_sv_tasks_text($rusp_sv_base).split("\n").each { |l| out << l.split("\t", -1) unless l.empty? }
      out
    end

    # A log line or reason of the tree (rusp_sv_msg's table).
    #: (Integer, String, String, String, Integer, Integer, Integer) -> String
    def self.msg(id, a, b, c, x, y, z)
      SupervisionNative.rusp_sv_msg(id, a, b, c, x, y, z)
    end

    def self.command?(argv)
      argv[0].to_s == "supervisor"
    end

    # bin/<app> supervisor: the running server's tree, from the file the
    # master keeps (RUSP_SUPERVISOR_FILE, default tmp/supervisor.txt in
    # the server's working directory).
    #: (Array[String]) -> void
    def self.command(argv)
      path = status_path
      if path.empty? || !File.exist?(path)
        $stderr.puts "no supervision state at #{path.empty? ? "(RUSP_SUPERVISOR_FILE is empty)" : path}: " \
                     "is the server running from this directory? (RUSP_SUPERVISOR_FILE names the file it writes)"
        exit(1)
      end
      text = File.read(path)
      pid = SupervisionNative.rusp_sv_text_master(text)
      if pid <= 0 || SupervisionNative.rusp_sv_pid_alive(pid) == 0
        $stderr.puts "#{path} is stale: its master (pid #{pid}) is not running"
        exit(1)
      end
      print SupervisionNative.rusp_sv_render(text, wall_ms) # (formatted in C: the table costs a binary next to nothing)
      $stdout.flush
      exit(2) if SupervisionNative.rusp_sv_text_failed(text) > 0
    end
  end
end
