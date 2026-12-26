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
      #include <stdio.h>
      #include <sched.h>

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

      typedef struct {
        uint64_t magic;
        volatile int64_t seq;     /* odd while the master writes */
        volatile int64_t failed;  /* groups failed */
        int64_t text_len, reason_len, pad[3];
        volatile int64_t beats[SV_BEATS]; /* last heartbeat (monotonic ms, +1; 0 = none) */
        char reason[SV_REASON];
        char text[SV_TEXT];
        sv_req reqs[SV_REQS];
        volatile int64_t lock; /* the unique tasks' table: the holder's pid */
        sv_task tasks[SV_TASKS];
        volatile int64_t wbeats[SV_WORKERS]; /* each worker's last loop tick (its monotonic ms; 0 = none yet) */
      } sv_board;

      static char sv_out[SV_TEXT + 1];
      static char sv_small[4][1100];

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

      long rusp_sv_create(void) {
        void *p = mmap(NULL, sizeof(sv_board), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) return 0;
        memset(p, 0, sizeof(sv_board));
        ((sv_board *)p)->magic = 0x52757370535631ULL;
        return (long)(intptr_t)p;
      }

      long rusp_sv_beat(long base, long slot) {
        if (!base || slot < 0 || slot >= SV_BEATS) return 0;
        __atomic_store_n(&((sv_board *)(intptr_t)base)->beats[slot], sv_now_ms() + 1, __ATOMIC_RELAXED);
        return 1;
      }

      long rusp_sv_beat_reset(long base, long slot) {
        if (!base || slot < 0 || slot >= SV_BEATS) return 0;
        __atomic_store_n(&((sv_board *)(intptr_t)base)->beats[slot], 0, __ATOMIC_RELAXED);
        return 1;
      }

      /* ms since the slot's last heartbeat; -1 if it never beat. */
      long rusp_sv_beat_age(long base, long slot) {
        if (!base || slot < 0 || slot >= SV_BEATS) return -1;
        int64_t b = __atomic_load_n(&((sv_board *)(intptr_t)base)->beats[slot], __ATOMIC_RELAXED);
        if (b == 0) return -1;
        int64_t age = sv_now_ms() + 1 - b;
        return (long)(age < 0 ? 0 : age);
      }

      long rusp_sv_publish(long base, const char *text, long tlen, const char *reason, long rlen, long failed) {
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

      static const char *sv_copy(long base, int which) {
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

      const char *rusp_sv_text(long base) { return sv_copy(base, 0); }
      const char *rusp_sv_reason(long base) { return sv_copy(base, 1); }

      long rusp_sv_failed(long base) {
        if (!base) return 0;
        return (long)__atomic_load_n(&((sv_board *)(intptr_t)base)->failed, __ATOMIC_SEQ_CST);
      }

      /* 1 when a process with this pid exists (`bin/<app> supervisor`). */
      long rusp_sv_pid_alive(long pid) {
        if (pid <= 0) return 0;
        return kill((pid_t)pid, 0) == 0 || errno == EPERM ? 1 : 0;
      }

      long rusp_sv_beats_max(void) { return SV_BEATS; }

      /* A worker's heartbeat: one store per housekeeping tick of its loop. */
      long rusp_sv_wbeat(long base, long slot, long now) {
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
      long rusp_sv_sigchld(long fd) {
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
      long rusp_sv_cpu_ms(long pid) {
      #if defined(__APPLE__)
        struct rusage_info_v2 ri;
        if (proc_pid_rusage((int)pid, RUSAGE_INFO_V2, (rusage_info_t *)&ri) != 0) return -1;
        static mach_timebase_info_data_t tb;
        if (tb.denom == 0) mach_timebase_info(&tb);
        uint64_t t = ri.ri_user_time + ri.ri_system_time; /* mach time units */
        return (long)(t * tb.numer / tb.denom / 1000000ULL);
      #else
        char path[64], buf[1024];
        snprintf(path, sizeof path, "/proc/%ld/stat", pid);
        FILE *f = fopen(path, "r");
        if (!f) return -1;
        size_t n = fread(buf, 1, sizeof buf - 1, f);
        fclose(f);
        buf[n] = 0;
        char *p = strrchr(buf, ')'); /* after the command name */
        if (!p) return -1;
        unsigned long ut = 0, st = 0;
        /* state ppid pgrp session tty tpgid flags minflt cminflt majflt cmajflt utime stime */
        if (sscanf(p + 2, "%*c %*d %*d %*d %*d %*d %*u %*u %*u %*u %*u %lu %lu", &ut, &st) != 2) return -1;
        long hz = sysconf(_SC_CLK_TCK);
        return hz > 0 ? (long)((ut + st) * 1000 / (unsigned long)hz) : -1;
      #endif
      }

      long rusp_sv_wbeat_at(long base, long slot) {
        return base && slot >= 0 && slot < SV_WORKERS ? (long)((sv_board *)(intptr_t)base)->wbeats[slot] : 0;
      }

      static int sv_alive(int64_t pid) { return pid > 0 && (kill((pid_t)pid, 0) == 0 || errno == EPERM); }

      /* The table's lock: held for a few loads and stores, never across a
         call that can block; a holder that died is taken over. */
      static void sv_lock(sv_board *b) {
        int64_t me = (int64_t)getpid();
        int spins = 0;
        while (1) {
          int64_t z = 0;
          if (__atomic_compare_exchange_n(&b->lock, &z, me, 0, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
          if (++spins >= 1000) {
            spins = 0;
            if (z > 0 && kill((pid_t)z, 0) != 0 && errno == ESRCH)
              __atomic_compare_exchange_n(&b->lock, &z, 0, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
            sched_yield();
          }
        }
      }
      static void sv_unlock(sv_board *b) { __atomic_store_n(&b->lock, 0, __ATOMIC_RELEASE); }

      /* gen * 1024 + slot * 4 + role (1: run it, 2: wait for the run);
         -1 table full, -2 key too long, -3 this process runs it already. */
      long rusp_sv_task_claim(long base, const char *key) {
        if (!base) return -1;
        if (strlen(key) >= 128) return -2;
        sv_board *b = (sv_board *)(intptr_t)base;
        int64_t me = (int64_t)getpid();
        long ret = -1;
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
            ret = (long)(t->gen * 1024 + found * 4 + 2);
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
          ret = (long)(t->gen * 1024 + slot * 4 + 1);
        }
        sv_unlock(b);
        return ret;
      }

      long rusp_sv_task_finish(long base, long slot, long gen, long result) {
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
      long rusp_sv_task_poll(long base, long slot, long gen) {
        if (!base || slot < 0 || slot >= SV_TASKS) return 3;
        sv_board *b = (sv_board *)(intptr_t)base;
        long r;
        sv_lock(b);
        sv_task *t = &b->tasks[slot];
        if (t->gen == gen) {
          if (t->state == 1) {
            if (sv_alive(t->pid)) r = 0;
            else { t->state = 2; t->result = 3; r = 3; }
          } else r = (long)t->result;
        } else if (t->prev_gen == gen) r = (long)t->prev_result;
        else r = 3;
        if (r != 0 && t->waiters > 0) t->waiters--;
        sv_unlock(b);
        return r;
      }

      /* The master, as it reaps a process: the keys it was running are released. */
      long rusp_sv_task_release_pid(long base, long pid) {
        if (!base) return 0;
        sv_board *b = (sv_board *)(intptr_t)base;
        long n = 0;
        sv_lock(b);
        for (int i = 0; i < SV_TASKS; i++) {
          sv_task *t = &b->tasks[i];
          if (t->state == 1 && t->pid == pid) { t->state = 2; t->result = 3; n++; }
        }
        sv_unlock(b);
        return n;
      }

      /* Keys running now: key, pid, ms running, waiters; one line each. */
      const char *rusp_sv_tasks_text(long base) {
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
      long rusp_sv_req_submit(long base, long op, const char *group, const char *id, const char *arg, long restart) {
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

      long rusp_sv_req_state(long base, long i) {
        if (!base || i < 0 || i >= SV_REQS) return -1;
        return (long)__atomic_load_n(&((sv_board *)(intptr_t)base)->reqs[i].state, __ATOMIC_ACQUIRE);
      }
      long rusp_sv_req_result(long base, long i) { return base && i >= 0 && i < SV_REQS ? (long)((sv_board *)(intptr_t)base)->reqs[i].result : 0; }
      long rusp_sv_req_pid(long base, long i) { return base && i >= 0 && i < SV_REQS ? (long)((sv_board *)(intptr_t)base)->reqs[i].pid : 0; }
      long rusp_sv_req_op(long base, long i) { return base && i >= 0 && i < SV_REQS ? (long)((sv_board *)(intptr_t)base)->reqs[i].op : 0; }
      long rusp_sv_req_restart(long base, long i) { return base && i >= 0 && i < SV_REQS ? (long)((sv_board *)(intptr_t)base)->reqs[i].restart : -1; }
      static const char *sv_req_field(long base, long i, int which) {
        char *o = sv_small[which];
        o[0] = 0;
        if (!base || i < 0 || i >= SV_REQS) return o;
        sv_req *r = &((sv_board *)(intptr_t)base)->reqs[i];
        sv_copy_str(o, sizeof sv_small[0], which == 0 ? r->group : which == 1 ? r->id : which == 2 ? r->arg : r->err);
        return o;
      }
      const char *rusp_sv_req_group(long base, long i) { return sv_req_field(base, i, 0); }
      const char *rusp_sv_req_id(long base, long i) { return sv_req_field(base, i, 1); }
      const char *rusp_sv_req_arg(long base, long i) { return sv_req_field(base, i, 2); }
      const char *rusp_sv_req_err(long base, long i) { return sv_req_field(base, i, 3); }

      /* The asker is done with its slot (answered, or given up on). */
      long rusp_sv_req_free(long base, long i) {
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
      long rusp_sv_req_next(long base) {
        if (!base) return -1;
        sv_board *b = (sv_board *)(intptr_t)base;
        for (int i = 0; i < SV_REQS; i++) {
          int64_t s = 2;
          if (__atomic_compare_exchange_n(&b->reqs[i].state, &s, 3, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return i;
        }
        return -1;
      }

      long rusp_sv_req_done(long base, long i, long result, long pid, const char *err) {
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
      long rusp_sv_req_sweep(long base) {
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
      long rusp_sv_wake(long fd) {
        if (fd < 0) return 0;
        char c = 1;
        return (long)write((int)fd, &c, 1);
      }

      long rusp_sv_sleep(long fd, long ms) {
        if (fd < 0) { struct pollfd n = { -1, 0, 0 }; poll(&n, 0, (int)ms); return 0; }
        struct pollfd p = { (int)fd, POLLIN, 0 };
        int got = poll(&p, 1, (int)ms);
        if (got > 0) { char buf[64]; while (read((int)fd, buf, sizeof buf) > 0) {} }
        return got > 0 ? 1 : 0;
      }

      /* ---- the master's reap, in integers (no Process::Status) ---- */
      static int sv_wst;
      /* A child that exited: its pid (0: none yet, -1: no child left). */
      long rusp_sv_reap(void) {
        int st = 0;
        pid_t p = waitpid(-1, &st, WNOHANG);
        if (p > 0) { sv_wst = st; return (long)p; }
        return p == 0 ? 0 : -1;
      }
      long rusp_sv_wsig(void) { return WIFSIGNALED(sv_wst) ? WTERMSIG(sv_wst) : 0; }
      long rusp_sv_wcode(void) { return WIFEXITED(sv_wst) ? WEXITSTATUS(sv_wst) : -1; }

      /* ---- the published state, built here (the text /up, the dashboard
         and `bin/<app> supervisor` read) ---- */
      static const char *SV_STRAT[] = { "one_for_one", "rest_for_one", "one_for_all" };
      static const char *SV_POLICY[] = { "permanent", "transient", "temporary" };
      static const char *SV_KIND[] = { "worker", "jobs", "service", "task", "process", "group", "step", "dynamic" };
      static const char *SV_STATE[] = { "running", "restarting", "stopping", "held", "exited", "idle", "waiting", "stopped", "done", "failed" };
      static char sv_pub[SV_TEXT + 1];
      static size_t sv_pub_len;
      static const char *sv_name(const char **t, long n, long i) { return i >= 0 && i < n ? t[i] : "?"; }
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
      long rusp_sv_out_master(long pid, long port, long started, long wall) {
        sv_pub_len = 0; sv_pub[0] = 0;
        sv_put("M\\t%ld\\t%ld\\t%ld\\t%ld\\n", pid, port, started, wall);
        return 0;
      }
      long rusp_sv_out_group(const char *name, long strategy, long maxr, long within, long cooldown, long failed, long recent,
                             long retry_wall, const char *reason, const char *parent, long depth) {
        sv_put("G\\t%s\\t%s\\t%ld\\t%ld\\t%ld\\t%s\\t%ld\\t%ld", name, sv_name(SV_STRAT, 3, strategy), maxr, within, cooldown,
               failed ? "failed" : "running", recent, retry_wall);
        sv_put_field(reason);
        sv_put("\\t%s\\t%ld\\n", parent, depth);
        return 0;
      }
      long rusp_sv_out_child(const char *group, const char *id, long kind, long policy, long shutdown_ms, long state, long pid,
                             long started, long restarts, const char *reason, long exited, long hb_ms, long beat_wall, long depth) {
        sv_put("C\\t%s\\t%s\\t%s\\t%s\\t%ld\\t%s\\t%ld\\t%ld\\t%ld", group, id, sv_name(SV_KIND, 8, kind), sv_name(SV_POLICY, 3, policy),
               shutdown_ms, sv_name(SV_STATE, 10, state), pid, started, restarts);
        sv_put_field(reason);
        sv_put("\\t%ld\\t%ld\\t%ld\\t%ld\\n", exited, hb_ms, beat_wall, depth);
        return 0;
      }
      long rusp_sv_out_event(long wall, const char *child, const char *what, const char *reason, long ms) {
        sv_put("E\\t%ld", wall);
        sv_put_field(child);
        sv_put_field(what);
        sv_put_field(reason);
        sv_put("\\t%ld\\n", ms);
        return 0;
      }
      /* Into the shared mapping, and into the state file when `path` is
         not empty (written beside it, then renamed): -1 if the file could
         not be written. */
      long rusp_sv_out_publish(long base, const char *reason, long failed, const char *path) {
        rusp_sv_publish(base, sv_pub, (long)sv_pub_len, reason, (long)strlen(reason), failed);
        if (!path[0]) return 0;
        char tmp[1100];
        snprintf(tmp, sizeof tmp, "%s.%ld", path, (long)getpid());
        FILE *f = fopen(tmp, "w");
        if (!f) {
          /* the directory may not exist yet (tmp/) */
          char dir[1100];
          snprintf(dir, sizeof dir, "%s", path);
          char *slash = strrchr(dir, '/');
          if (slash && slash != dir) { *slash = 0; mkdir(dir, 0755); f = fopen(tmp, "w"); }
          if (!f) return -1;
        }
        size_t w = fwrite(sv_pub, 1, sv_pub_len, f);
        if (fclose(f) != 0 || w != sv_pub_len) { unlink(tmp); return -1; }
        return rename(tmp, path) == 0 ? 0 : -1;
      }

      /* ---- `bin/<app> supervisor`: the published text as a table ---- */
      static char sv_rend[SV_TEXT * 2 + 1];
      static size_t sv_rend_len;
      static void sv_r(const char *fmt, ...) {
        if (sv_rend_len >= sizeof sv_rend - 1) return;
        va_list ap; va_start(ap, fmt);
        int n = vsnprintf(sv_rend + sv_rend_len, sizeof sv_rend - sv_rend_len, fmt, ap);
        va_end(ap);
        if (n > 0) { sv_rend_len += (size_t)n; if (sv_rend_len > sizeof sv_rend - 1) sv_rend_len = sizeof sv_rend - 1; }
      }
      static void sv_span(char *out, size_t cap, long ms) {
        long s = ms / 1000;
        if (s < 0) s = 0;
        if (s >= 86400) snprintf(out, cap, "%ldd %ldh", s / 86400, (s % 86400) / 3600);
        else if (s >= 3600) snprintf(out, cap, "%ldh %02ldm", s / 3600, (s % 3600) / 60);
        else if (s >= 60) snprintf(out, cap, "%ldm %02lds", s / 60, s % 60);
        else snprintf(out, cap, "%lds", s);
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
      long rusp_sv_text_master(const char *text) {
        return strncmp(text, "M\\t", 2) == 0 ? strtol(text + 2, NULL, 10) : 0;
      }
      /* Groups failed in the published text. */
      long rusp_sv_text_failed(const char *text) {
        long n = 0;
        for (const char *p = text; (p = strstr(p, "\\tfailed\\t")) != NULL; p++) {
          const char *l = p;
          while (l > text && l[-1] != '\\n') l--;
          if (l[0] == 'G') n++;
        }
        return n;
      }
      #define SV_COLS 10
      typedef struct { char c[SV_COLS][300]; int group; } sv_row;
      const char *rusp_sv_render(const char *text, long now) {
        static sv_row rows[600];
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
            sv_span(tbuf, sizeof tbuf, now - strtol(sv_f(f, n, 3), NULL, 10));
            sv_r("Supervision tree: master pid %s, port %s, up %s\\n", sv_f(f, n, 1), sv_f(f, n, 2), tbuf);
          } else if (f[0][0] == 'G' && nr < 600) {
            int failed = strcmp(sv_f(f, n, 6), "failed") == 0;
            int depth = atoi(sv_f(f, n, 11));
            char retry[120] = "";
            long rw = strtol(sv_f(f, n, 8), NULL, 10);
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
            long pid = strtol(sv_f(f, n, 7), NULL, 10), started = strtol(sv_f(f, n, 8), NULL, 10);
            long exited = strtol(sv_f(f, n, 11), NULL, 10), hb_ms = strtol(sv_f(f, n, 12), NULL, 10), beat = strtol(sv_f(f, n, 13), NULL, 10);
            int depth = atoi(sv_f(f, n, 14));
            snprintf(r->c[0], 300, "%*s%s", (depth + 1) * 2, "", sv_f(f, n, 2));
            snprintf(r->c[1], 300, "%s", sv_f(f, n, 3));
            snprintf(r->c[2], 300, "%s", st);
            if (pid > 0) snprintf(r->c[3], 300, "%ld", pid); else snprintf(r->c[3], 300, "-");
            if ((strcmp(st, "running") == 0 || strcmp(st, "stopping") == 0) && started > 0) { sv_span(up, sizeof up, now - started); snprintf(r->c[4], 300, "%s", up); }
            else snprintf(r->c[4], 300, "-");
            snprintf(r->c[5], 300, "%s", sv_f(f, n, 9));
            snprintf(r->c[6], 300, "%s", sv_f(f, n, 4));
            snprintf(r->c[7], 300, "%lds", strtol(sv_f(f, n, 5), NULL, 10) / 1000);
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
            time_t t = (time_t)(strtol(sv_f(f, n, 1), NULL, 10) / 1000);
            struct tm tmv; localtime_r(&t, &tmv);
            strftime(tbuf, sizeof tbuf, "%Y-%m-%d %H:%M:%S", &tmv);
            long ms = strtol(sv_f(f, n, 5), NULL, 10);
            char lat[40]; if (ms >= 0) snprintf(lat, sizeof lat, "%ld ms", ms); else snprintf(lat, sizeof lat, "-");
            sv_r("  %s  %s  %s  %s  %s\\n", tbuf, sv_f(f, n, 2), sv_f(f, n, 3), sv_f(f, n, 4), lat);
          }
        }
        free(copy);
        return sv_rend;
      }

      /* The tree's log lines and reasons, formatted here: in the
         generated code an interpolated String costs a few KB a site, a
         call into this one switch a few hundred bytes. */
      static char sv_msg[2048];
      const char *rusp_sv_msg(long id, const char *a, const char *b, const char *c, long x, long y, long z) {
        sv_msg[0] = 0;
        switch (id) {
          case 1: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) retired (%s); replacing it", a, x, b); break;
          case 2: snprintf(sv_msg, sizeof sv_msg, "pid %ld retired", x); break;
          case 3: snprintf(sv_msg, sizeof sv_msg, "done in %ld ms", x); break;
          case 4: snprintf(sv_msg, sizeof sv_msg, "%s after %ld ms", a, x); break;
          case 5: snprintf(sv_msg, sizeof sv_msg, "boot step %s failed (%s)", a, b); break;
          case 6: snprintf(sv_msg, sizeof sv_msg, "boot step %s: done in %ld ms", a, x); break;
          case 7: snprintf(sv_msg, sizeof sv_msg, "cannot listen on %s:%ld", a, x); break;
          case 8: snprintf(sv_msg, sizeof sv_msg, "%s; not starting", a); break;
          case 9: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) stopped (%s)", a, x, b); break;
          case 10: snprintf(sv_msg, sizeof sv_msg, "stalled: %ld ms of CPU without a loop pass, killed (%s)", x, a); break;
          case 11: snprintf(sv_msg, sizeof sv_msg, "no heartbeat for %lds, %s", x, a); break;
          case 12: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) exited (%s); not restarted (%s)", a, x, b, c); break;
          case 13: snprintf(sv_msg, sizeof sv_msg, "pid %ld: %s", x, a); break;
          case 14: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) exited (%s); held until group %s is retried", a, x, b, c); break;
          case 15: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) exited (%s)", a, x, b); break;
          case 16: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) exited (%s); restarting in %ldms", a, x, b, y); break;
          case 17: snprintf(sv_msg, sizeof sv_msg, "%ld restarts within %lds (limit %ld); last: %s", x, y, z, a); break;
          case 18: snprintf(sv_msg, sizeof sv_msg, "supervision: group %s FAILED: %s. Its stopped children stay down for %lds, then the group is retried; the health check answers 503 meanwhile", a, b, x); break;
          case 19: snprintf(sv_msg, sizeof sv_msg, "supervision: group %s: cool-down over; restarting %ld held child(ren)", a, x); break;
          case 20: snprintf(sv_msg, sizeof sv_msg, "%s replaced in %ld ms (exit to accepting)", a, x); break;
          case 21: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) stalled: %ld ms of CPU without a loop pass (RUSP_WORKER_STALL_MS=%ld); killed, a fresh worker replaces it", a, x, y, z); break;
          case 22: snprintf(sv_msg, sizeof sv_msg, "stalled %lds", x); break;
          case 23: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld) did not stop within %ldms; killed", a, x, y); break;
          case 24: snprintf(sv_msg, sizeof sv_msg, "%s (pid %ld): no heartbeat for %lds (timeout %lds); restarting it", a, x, y, z); break;
          case 25: snprintf(sv_msg, sizeof sv_msg, "shutdown: stopping group %s", a); break;
          case 26: snprintf(sv_msg, sizeof sv_msg, "group %s failed: %s", a, b); break;
          case 27: snprintf(sv_msg, sizeof sv_msg, "supervision: cannot write %s; `supervisor` will not see this server", a); break;
          case 28: snprintf(sv_msg, sizeof sv_msg, "%s booted (pid %ld)", a, x); break;
          case 29: snprintf(sv_msg, sizeof sv_msg, "signal %ld", x); break;
          case 30: snprintf(sv_msg, sizeof sv_msg, "crashed: an error escaped its event loop, status %ld", x); break;
          case 31: snprintf(sv_msg, sizeof sv_msg, "status %ld", x); break;
          default: break;
        }
        (void)a; (void)b; (void)c; (void)x; (void)y; (void)z;
        return sv_msg;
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
    ffi_func :rusp_sv_sleep, [:long, :long], :long, blocking: true
    ffi_func :rusp_sv_task_claim, [:long, :str], :long
    ffi_func :rusp_sv_task_finish, [:long, :long, :long, :long], :long
    ffi_func :rusp_sv_task_poll, [:long, :long, :long], :long
    ffi_func :rusp_sv_task_release_pid, [:long, :long], :long
    ffi_func :rusp_sv_tasks_text, [:long], :str
    ffi_func :rusp_sv_reap, [], :long
    ffi_func :rusp_sv_wsig, [], :long
    ffi_func :rusp_sv_wcode, [], :long
    ffi_func :rusp_sv_out_master, [:long, :long, :long, :long], :long
    ffi_func :rusp_sv_out_group, [:str, :long, :long, :long, :long, :long, :long, :long, :str, :str, :long], :long
    ffi_func :rusp_sv_out_child, [:str, :str, :long, :long, :long, :long, :long, :long, :long, :str, :long, :long, :long, :long], :long
    ffi_func :rusp_sv_out_event, [:long, :str, :str, :str, :long], :long
    ffi_func :rusp_sv_out_publish, [:long, :str, :long, :str], :long
    ffi_func :rusp_sv_text_master, [:str], :long
    ffi_func :rusp_sv_text_failed, [:str], :long
    ffi_func :rusp_sv_render, [:str, :long], :str
    ffi_func :rusp_sv_msg, [:long, :str, :str, :str, :long, :long, :long], :str
  end

  $rusp_sv_wake = -1 # the write end of the master's wake pipe

  # Raised by Rusp.supervisor and the tree's declarations.
  class SupervisionError < Error; end

  # One child of the tree: its specification and its current state.
  class ChildSpec
    attr_reader :child_id #: String
    attr_reader :ctype #: Integer
    attr_reader :idx #: Integer
    attr_accessor :restart #: Integer
    attr_accessor :shutdown_ms #: Integer
    attr_accessor :heartbeat_ms #: Integer
    attr_accessor :gi #: Integer
    attr_accessor :app_index #: Integer
    attr_accessor :beat #: Integer
    attr_accessor :hub_slot #: Integer
    attr_accessor :os_pid #: Integer
    attr_accessor :state #: Integer
    attr_accessor :started_ms #: Integer
    attr_accessor :started_wall #: Integer
    attr_accessor :restarts #: Integer
    attr_accessor :backoff_ms #: Integer
    attr_accessor :restart_at #: Integer
    attr_accessor :kill_at #: Integer
    attr_accessor :stop_reason #: Integer
    attr_accessor :exit_reason #: String
    attr_accessor :exited_wall #: Integer
    attr_accessor :in_batch #: bool
    attr_accessor :subgroup #: Integer
    attr_accessor :step_timeout_ms #: Integer
    attr_accessor :ready_ms #: Integer
    attr_accessor :arg #: String
    attr_accessor :owner_group #: String
    attr_accessor :exited_ms #: Integer
    attr_accessor :event_slot #: Integer
    attr_accessor :stall_mark #: Integer
    attr_accessor :stall_beat #: Integer
    attr_accessor :stall_cpu #: Integer

    #: (String, Integer, Integer) -> void
    def initialize(id, kind, idx)
      @child_id = id
      @ctype = kind
      @idx = idx
      @restart = Supervision::PERMANENT
      @shutdown_ms = 10_000
      @heartbeat_ms = 0
      @gi = 0
      @app_index = -1
      @beat = -1
      @hub_slot = -1
      @os_pid = 0
      @state = Supervision::S_IDLE
      @started_ms = 0
      @started_wall = 0
      @restarts = 0
      @backoff_ms = 50
      @restart_at = 0
      @kill_at = 0
      @stop_reason = Supervision::STOP_NONE
      @exit_reason = ""
      @exited_wall = 0
      @in_batch = false
      @subgroup = -1
      @step_timeout_ms = 0
      @ready_ms = 0
      @arg = ""
      @owner_group = ""
      @exited_ms = 0
      @event_slot = -1 # (its last replacement event, until its successor accepts)
      @stall_mark = 0 # (a stalled worker: when its CPU time was noted, at which heartbeat, how much)
      @stall_beat = 0
      @stall_cpu = 0
    end

    # How the logs name it ("worker 3", "job runner", the app child's name).
    def log_name
      return "worker #{@idx}" if @ctype == Supervision::WORKER
      return "job runner" if @ctype == Supervision::JOBS
      return "#{@owner_group}/#{@child_id}" if @ctype == Supervision::DYNAMIC
      @child_id
    end
  end

  # A group: ordered children, a restart strategy and a restart intensity.
  class SupervisionGroup
    attr_reader :name #: String
    attr_accessor :strategy #: Integer
    attr_accessor :max_restarts #: Integer
    attr_accessor :within_ms #: Integer
    attr_accessor :cooldown_ms #: Integer
    attr_reader :members #: Array[Rusp::ChildSpec]
    attr_reader :restart_log #: Array[Integer]
    attr_accessor :in_failure #: bool
    attr_accessor :retry_at #: Integer
    attr_accessor :reason #: String
    attr_accessor :failure_count #: Integer
    attr_accessor :pending #: bool
    attr_accessor :batch_at #: Integer
    attr_accessor :position #: Integer
    attr_accessor :parent #: Integer
    attr_accessor :level #: Integer

    #: (String) -> void
    def initialize(name)
      @name = name
      @position = 0
      @parent = -1
      @level = 0
      @strategy = Supervision::ONE_FOR_ONE
      @max_restarts = Supervision.env_i("RUSP_MAX_RESTARTS", 5)
      @within_ms = Supervision.env_i("RUSP_MAX_RESTARTS_WITHIN_S", 10) * 1000
      @cooldown_ms = Supervision.env_i("RUSP_GROUP_COOLDOWN_S", 10) * 1000
      @members = [ChildSpec.new("", 0, 0)]
      @members.pop
      @restart_log = [0]
      @restart_log.pop
      @in_failure = false
      @retry_at = 0
      @reason = ""
      @failure_count = 0
      @pending = false
      @batch_at = 0
    end

    # Restarts within the window, after dropping older ones.
    #: (Integer) -> Integer
    def recent_restarts(now)
      while !@restart_log.empty? && @restart_log[0] <= now - @within_ms
        @restart_log.shift
      end
      @restart_log.size
    end
  end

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
