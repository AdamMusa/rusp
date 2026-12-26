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
  end

  $rusp_sv_wake = -1 # the write end of the master's wake pipe

  # A child declared with Rusp.supervise.
  class SupervisedSpec
    attr_reader :name #: String
    attr_reader :restart #: Integer
    attr_reader :shutdown_ms #: Integer
    attr_reader :group_name #: String
    attr_reader :heartbeat_ms #: Integer
    attr_reader :body
    attr_reader :seq #: Integer
    attr_reader :is_step #: bool
    attr_reader :step_timeout_ms #: Integer
    attr_reader :ready_ms #: Integer

    def initialize(name, restart, shutdown_ms, group, heartbeat_ms, block, step, timeout_ms, ready_ms)
      @name = name
      @restart = restart
      @shutdown_ms = shutdown_ms
      @group_name = group
      @heartbeat_ms = heartbeat_ms
      @body = block
      @is_step = step
      @step_timeout_ms = timeout_ms
      @ready_ms = ready_ms
      $rusp_sv_seq += 1
      @seq = $rusp_sv_seq
    end
  end

  # A group's settings from Rusp.supervision_group (-1: the default).
  class GroupSettings
    attr_reader :name #: String
    attr_reader :strategy #: Integer
    attr_reader :max_restarts #: Integer
    attr_reader :within_ms #: Integer
    attr_reader :cooldown_ms #: Integer
    attr_reader :parent #: String
    attr_reader :seq #: Integer

    #: (String, Integer, Integer, Integer, Integer, String) -> void
    def initialize(name, strategy, max_restarts, within_ms, cooldown_ms, parent)
      @name = name
      @strategy = strategy
      @max_restarts = max_restarts
      @within_ms = within_ms
      @cooldown_ms = cooldown_ms
      @parent = parent
      $rusp_sv_seq += 1
      @seq = $rusp_sv_seq
    end
  end

  # A dynamic group's template (Rusp.supervision_group dynamic: true).
  class DynamicTemplate
    attr_reader :name #: String
    attr_reader :max_children #: Integer
    attr_reader :restart #: Integer
    attr_reader :shutdown_ms #: Integer
    attr_reader :heartbeat_ms #: Integer
    attr_reader :body

    def initialize(name, max_children, restart, shutdown_ms, heartbeat_ms, block)
      @name = name
      @max_children = max_children
      @restart = restart
      @shutdown_ms = shutdown_ms
      @heartbeat_ms = heartbeat_ms
      @body = block
    end
  end

  class SupervisionError < Error; end

  # What Rusp.supervisor.start_child answers.
  class ChildRef
    attr_reader :group_name #: String
    attr_reader :name #: String
    attr_reader :os_pid #: Integer
    attr_reader :created #: bool

    #: (String, String, Integer, bool) -> void
    def initialize(group, id, pid, created)
      @group_name = group
      @name = id
      @os_pid = pid
      @created = created
    end
  end

  SUPERVISED = []
  GROUP_SETTINGS = []
  DYNAMIC_GROUPS = []

  # An app child: a long-running block in its own process under the
  # master (see the top of this file).
  #   restart:   :permanent (default), :transient or :temporary
  #   shutdown:  seconds between SIGTERM and SIGKILL (default 10)
  #   group:     its group (default :services)
  #   heartbeat: seconds without child.alive! before it is restarted (0: off)
  #   ready:     at boot, wait up to this many seconds for child.ready!
  #              before starting what follows it (the workers among them);
  #              not ready in time, the startup stops (0: do not wait)
  def self.supervise(name, restart: :permanent, shutdown: 10, group: :services, heartbeat: 0, ready: 0, &block)
    n = Supervision.entry_name(name.to_s, "Rusp.supervise", block.nil?)
    g = group.to_s
    raise Error, "Rusp.supervise #{n}: group web holds the workers" if g == "web"
    DYNAMIC_GROUPS.each { |d| raise Error, "Rusp.supervise #{n}: #{g} is a dynamic group (Rusp.supervisor.start_child)" if d.name == g }
    SUPERVISED << SupervisedSpec.new(n, Supervision.policy(restart.to_s, n), (shutdown.to_f * 1000).to_i, g,
                                     (heartbeat.to_f * 1000).to_i, block, false, 0, (ready.to_f * 1000).to_i)
    nil
  end

  # A boot step: runs once, at its place in the tree, while the server
  # starts (default: in the system group, after the database step), in a
  # process of its own forked from the master. What follows it in the tree
  # starts only once it has finished; an exception (or `timeout:` seconds
  # passing, 0: none) stops the startup with exit status 1, before any
  # worker accepts a connection. It prepares what outlives its process: the
  # database, files, a cache store, a remote service.
  #   Rusp.boot_step :warm_cache, group: :services do |step|
  #     Product.featured.each { |p| Rusp.cache.write("product/#{p.id}", p.to_json) }
  #   end
  def self.boot_step(name, group: :system, timeout: 0, &block)
    n = Supervision.entry_name(name.to_s, "Rusp.boot_step", block.nil?)
    g = group.to_s
    raise Error, "Rusp.boot_step #{n}: the web group holds only the workers" if g == "web"
    SUPERVISED << SupervisedSpec.new(n, Supervision::TEMPORARY, 0, g, 0, block, true, (timeout.to_f * 1000).to_i, 0)
    nil
  end

  # A group's restart strategy and intensity (for the app's groups and the
  # built-in system and jobs groups; web is always one_for_one). parent:
  # nests it inside another group, at this declaration's place among that
  # group's children.
  #
  # dynamic: true makes it a dynamic group, whose block is the template of
  # the children app code starts by id (Rusp.supervisor.start_child), at
  # most max_children at once; restart:, shutdown: and heartbeat: are
  # their defaults. A dynamic group is one_for_one.
  def self.supervision_group(name, strategy: :one_for_one, max_restarts: -1, within: -1, cooldown: -1, parent: "",
                             dynamic: false, max_children: 100, restart: :transient, shutdown: 10, heartbeat: 0, &block)
    n = name.to_s
    if dynamic
      raise Error, "Rusp.supervision_group #{n}: a dynamic group needs a block (its children's code)" if block.nil?
      raise Error, "Rusp.supervision_group #{n}: a dynamic group is one_for_one" if strategy.to_s != "one_for_one"
      raise Error, "Rusp.supervision_group #{n}: the built-in groups are not dynamic" if Supervision::BUILT_IN.include?(n)
      DYNAMIC_GROUPS.each { |d| raise Error, "Rusp.supervision_group #{n}: declared dynamic twice" if d.name == n }
      SUPERVISED.each { |sp| raise Error, "Rusp.supervision_group #{n}: a dynamic group holds only its dynamic children (#{sp.name})" if sp.group_name == n }
      DYNAMIC_GROUPS << DynamicTemplate.new(n, max_children.to_i, Supervision.policy(restart.to_s, n), (shutdown.to_f * 1000).to_i,
                                            (heartbeat.to_f * 1000).to_i, block)
    end
    pa = parent.to_s
    st = Supervision.strategy(strategy.to_s, n)
    raise Error, "Rusp.supervision_group web: the workers' group is always one_for_one" if n == "web" && st != Supervision::ONE_FOR_ONE
    raise Error, "Rusp.supervision_group #{n}: the built-in groups (system, jobs, web) are not nested" if !pa.empty? && Supervision::BUILT_IN.include?(n)
    raise Error, "Rusp.supervision_group #{n}: a group cannot be its own parent" if pa == n
    w = within.to_f < 0 ? -1 : (within.to_f * 1000).to_i
    c = cooldown.to_f < 0 ? -1 : (cooldown.to_f * 1000).to_i
    GROUP_SETTINGS << GroupSettings.new(n, st, max_restarts.to_i, w, c, pa)
    nil
  end

  # What an app child's block is given.
  class SupervisedChild
    attr_reader :name #: String
    attr_reader :restarts #: Integer
    attr_reader :group_name #: String
    attr_reader :arg #: String

    #: (String, Integer, Integer, String, String) -> void
    def initialize(name, beat, restarts, group, arg)
      @name = name
      @beat = beat
      @restarts = restarts
      @group_name = group
      @arg = arg
    end

    # The server is stopping (SIGTERM from the master, a reload, a
    # shutdown): finish the current unit of work and return.
    def stopping?
      Rusp.stopping?
    end

    # Ready (Rusp.supervise ready:): what follows this child in the tree
    # starts once it has called this (it is a heartbeat too).
    def ready!
      alive!
    end

    # Heartbeat: with `heartbeat:` set, a child that has not called this
    # for that long is restarted (stopped, then killed after `shutdown:`).
    def alive!
      SupervisionNative.rusp_sv_beat($rusp_sv_base, @beat) if @beat >= 0
      nil
    end

    # Sleeps up to `seconds`, waking early when the server stops; true if
    # it slept the whole time.
    def sleep_for(seconds)
      left = (seconds.to_f * 1000).to_i
      while left > 0
        return false if Rusp.stopping?
        step = left > 50 ? 50 : left
        Memory.rusp_fd_wait(-1, step) # (poll with no descriptor: a sleep a signal ends)
        left -= step
      end
      !Rusp.stopping?
    end

    def log(msg)
      Rusp.log("#{@name}: #{msg}")
    end
  end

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

    #: (String, String, bool) -> String
    def self.entry_name(n, what, no_block)
      raise Error, "#{what} needs a block" if no_block
      raise Error, "#{what} #{n}: a name of letters, digits, _ . -" unless n.match?(/\A[A-Za-z0-9_.\-]+\z/)
      SUPERVISED.each { |s| raise Error, "#{what} #{n}: the name is taken" if s.name == n }
      n
    end

    # Runs a boot step in a process of its own and waits for it: "" when
    # it finished, else why not.
    #: (Rusp::SupervisedSpec, Integer, Integer) -> String
    def self.run_step(sp, lfd, timeout_ms)
      name = sp.name
      Rusp.before_fork
      pid = Process.fork do
        $rusp_telemetry = false
        Rusp.install_signal_handlers
        Native.rusp_close(lfd) if lfd >= 0
        code = 0
        begin
          sp.body.call(SupervisedChild.new(name, -1, 0, sp.group_name, ""))
        rescue => e
          Rusp.log_error(e, "boot step #{name}")
          code = 1
        end
        Rusp.child_exiting
        exit!(code)
      end
      t0 = Native.rusp_now_ms
      while true
        got, status = Process.wait2(pid, Process::WNOHANG)
        unless got.nil?
          return "" if !status.signaled? && status.exitstatus == 0
          return status.signaled? ? "signal #{status.termsig}" : "status #{status.exitstatus}"
        end
        if (timeout_ms > 0 && Native.rusp_now_ms - t0 > timeout_ms) || Rusp.stopping?
          begin
            Process.kill("KILL", pid)
          rescue StandardError
            nil
          end
          Process.wait2(pid)
          return Rusp.stopping? ? "interrupted (the server is stopping)" : "timed out after #{timeout_ms / 1000}s"
        end
        Memory.rusp_fd_wait(-1, 5)
      end
      ""
    end

    # RUSP_WORKERS=0 (no master): the app's boot steps, in order, before serving.
    def self.run_steps_here
      SUPERVISED.each do |sp|
        next unless sp.is_step
        t0 = Native.rusp_now_ms
        why = run_step(sp, -1, sp.step_timeout_ms)
        unless why.empty?
          Logging.write(Logging::ERROR, "boot step #{sp.name} failed (#{why}); not starting")
          exit(1)
        end
        Rusp.log("boot step #{sp.name}: done in #{Native.rusp_now_ms - t0} ms")
      end
    end

    #: (String, String) -> Integer
    def self.policy(s, who)
      i = POLICIES.index(s)
      raise Error, "Rusp.supervise #{who}: restart: must be :permanent, :transient or :temporary (not #{s})" if i.nil?
      i
    end

    #: (String, String) -> Integer
    def self.strategy(s, who)
      i = STRATEGIES.index(s)
      raise Error, "Rusp.supervision_group #{who}: strategy: must be :one_for_one, :rest_for_one or :one_for_all (not #{s})" if i.nil?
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

    # "3d 4h", "2h 05m", "4m 12s", "9s".
    #: (Integer) -> String
    def self.span_text(ms)
      s = ms / 1000
      s = 0 if s < 0
      return "#{s / 86_400}d #{(s % 86_400) / 3600}h" if s >= 86_400
      return "#{s / 3600}h #{format("%02d", (s % 3600) / 60)}m" if s >= 3600
      return "#{s / 60}m #{format("%02d", s % 60)}s" if s >= 60
      "#{s}s"
    end

    # The rows of the tree for display (the dashboard and `bin/<app>
    # supervisor` show the same): one per group, then its children.
    #   group row: ["group", name, strategy, status, limit, recent, retry in, reason, depth]
    #   child row: ["child", id, kind, state, pid, uptime, restarts, policy, shutdown, heartbeat, last exit, depth]
    #: (Array[Array[String]], Integer) -> Array[Array[String]]
    def self.rows(recs, now_wall)
      out = [[""]]
      out.pop
      recs.each do |r|
        case field(r, 0)
        when "G"
          failed = field(r, 6) == "failed"
          retry_at = int(r, 8)
          out << ["group", field(r, 1), field(r, 2), failed ? "FAILED" : "running",
                  "#{field(r, 3)} in #{field(r, 4)}s, cool-down #{field(r, 5)}s", field(r, 7),
                  failed && retry_at > 0 ? span_text(retry_at - now_wall) : "", field(r, 9), field(r, 11)]
        when "C"
          pid = int(r, 7)
          started = int(r, 8)
          st = field(r, 6)
          running = st == "running" || st == "stopping"
          exited = int(r, 11)
          last = field(r, 10)
          last = "#{last}, #{span_text(now_wall - exited)} ago" if !last.empty? && exited > 0
          hb_ms = int(r, 12)
          beat = int(r, 13)
          hb = if hb_ms <= 0 then "-"
               elsif beat > 0 then "#{span_text(now_wall - beat)} ago (timeout #{span_text(hb_ms)})"
               else "none yet (timeout #{span_text(hb_ms)})"
               end
          out << ["child", field(r, 2), field(r, 3), st, pid > 0 ? pid.to_s : "-",
                  running && started > 0 ? span_text(now_wall - started) : "-", field(r, 9), field(r, 4),
                  "#{int(r, 5) / 1000}s", hb, last.empty? ? "-" : last, field(r, 14)]
        end
      end
      out
    end

    # The replacements the master logged (crashes, stalls, heartbeats,
    # error-budget and memory-cap retirements), newest first:
    #   [when (wall clock), child, what, reason, restart latency]
    #: (Array[Array[String]]) -> Array[Array[String]]
    def self.events(recs)
      out = [[""]]
      out.pop
      recs.reverse_each do |r|
        next unless field(r, 0) == "E"
        ms = int(r, 5)
        out << [Time.at(int(r, 1) / 1000).strftime("%Y-%m-%d %H:%M:%S"), field(r, 2), field(r, 3), field(r, 4),
                ms >= 0 ? "#{ms} ms" : "-"]
      end
      out
    end

    # The tree as text, one line per group and child.
    #: (Array[Array[String]], Integer) -> String
    def self.render_text(recs, now_wall)
      m = recs.find { |r| field(r, 0) == "M" }
      out = +""
      unless m.nil?
        out << "Supervision tree: master pid #{field(m, 1)}, port #{field(m, 2)}, up #{span_text(now_wall - int(m, 3))}\n"
      end
      table = [["CHILD", "KIND", "STATE", "PID", "UPTIME", "RESTARTS", "POLICY", "SHUTDOWN", "HEARTBEAT", "LAST EXIT"]]
      groups = [""]
      groups.pop
      rows(recs, now_wall).each do |r|
        if r[0] == "group"
          pad = "  " * r[8].to_i
          table << ["#{pad}#{r[1]} (#{r[2]}; #{r[4]}): #{r[3]}#{r[3] == "FAILED" ? " (retry in #{r[6]})" : ""}; restarts in window: #{r[5]}#{r[7].empty? ? "" : "; " + r[7]}"]
        else
          table << ["  " * (r[11].to_i + 1) + r[1].to_s] + r[2..10].to_a
        end
      end
      widths = [0] * 10
      table.each { |r| r.each_with_index { |c, i| widths[i] = c.size if r.size > 1 && i < 10 && c.size > widths[i] } }
      evs = events(recs)
      unless evs.empty?
        table << ["Replacements, newest first (time, child, what, reason, exit to accepting):"]
        evs.first(20).each { |e| table << ["  #{e[0]}  #{e[1]}  #{e[2]}  #{e[3]}  #{e[4]}"] }
      end
      table.each do |r|
        if r.size == 1
          out << r[0] << "\n"
        else
          line = +""
          r.each_with_index { |c, i| line << (i == r.size - 1 ? c : c.ljust(widths[i] + 2)) }
          out << line.rstrip << "\n"
        end
      end
      out
    end

    # Rusp.supervisor's requests: the answer's slot after the master took it.
    #: (Integer, String, String, String, Integer) -> Integer
    def self.ask(op, group, id, arg, restart)
      base = $rusp_sv_base
      raise SupervisionError, "Rusp.supervisor needs the master (RUSP_WORKERS > 0)" if base == 0
      raise SupervisionError, "Rusp.supervisor: group and id must not be empty" if group.empty? || id.empty?
      raise SupervisionError, "Rusp.supervisor: an id of at most 100 bytes, no tab or newline" if id.bytesize > 100 || id.match?(/[\t\n\r]/)
      raise SupervisionError, "Rusp.supervisor: arg: at most 1000 bytes" if arg.bytesize > 1000
      slot = SupervisionNative.rusp_sv_req_submit(base, op, group, id, arg, restart)
      raise SupervisionError, "Rusp.supervisor: too many requests in flight" if slot < 0
      SupervisionNative.rusp_sv_wake($rusp_sv_wake)
      t0 = Native.rusp_now_ms
      while SupervisionNative.rusp_sv_req_state(base, slot) != 4
        if Native.rusp_now_ms - t0 > 10_000
          SupervisionNative.rusp_sv_req_free(base, slot)
          raise SupervisionError, "Rusp.supervisor: the master did not answer within 10s"
        end
        Memory.rusp_fd_wait(-1, 1)
      end
      slot
    end

    # The published children of a group: [id, state, pid] each.
    #: (String) -> Array[Array[String]]
    def self.published_children(group)
      out = [[""]]
      out.pop
      live_records.each { |r| out << [field(r, 2), field(r, 6), field(r, 7)] if field(r, 0) == "C" && field(r, 1) == group }
      out
    end

    # A unique task's block, here: :ok, or :error (logged) when it raised.
    def self.run_task(key, block)
      block.call
      :ok
    rescue Crash => e
      raise e # (Rusp.crash! ends the process: the key is released when it is reaped)
    rescue Exception => e
      Rusp.log_error(e, "unique task #{key}")
      :error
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
      recs = records(File.read(path))
      m = recs.find { |r| field(r, 0) == "M" }
      if m.nil? || SupervisionNative.rusp_sv_pid_alive(int(m, 1)) == 0
        $stderr.puts "#{path} is stale: its master (pid #{m.nil? ? "?" : field(m, 1)}) is not running"
        exit(1)
      end
      print render_text(recs, wall_ms)
      $stdout.flush
      failed = recs.count { |r| field(r, 0) == "G" && field(r, 6) == "failed" }
      exit(2) if failed > 0
    end
  end

  # Rusp.supervisor: dynamic children, from any process of the server.
  class SupervisorClient
    # Starts a child of a dynamic group, or answers the one running with
    # that id. Raises Rusp::SupervisionError when the group is not dynamic,
    # is full (max_children), is failed, or the server is stopping.
    #   restart: :transient (the group's default), :permanent, :temporary
    def start_child(group, id, arg: "", restart: nil)
      g = group.to_s
      r = restart.nil? ? -1 : Supervision.policy(restart.to_s, id.to_s)
      base = $rusp_sv_base
      slot = Supervision.ask(Supervision::OP_START, g, id.to_s, arg.to_s, r)
      result = SupervisionNative.rusp_sv_req_result(base, slot)
      pid = SupervisionNative.rusp_sv_req_pid(base, slot)
      err = SupervisionNative.rusp_sv_req_err(base, slot)
      SupervisionNative.rusp_sv_req_free(base, slot)
      raise SupervisionError, err if result < 0
      ChildRef.new(g, id.to_s, pid, result == 1)
    end

    # Stops a dynamic child (SIGTERM, SIGKILL after its shutdown timeout)
    # and forgets it; false when there was none with that id.
    def stop_child(group, id)
      base = $rusp_sv_base
      slot = Supervision.ask(Supervision::OP_STOP, group.to_s, id.to_s, "", -1)
      result = SupervisionNative.rusp_sv_req_result(base, slot)
      err = SupervisionNative.rusp_sv_req_err(base, slot)
      SupervisionNative.rusp_sv_req_free(base, slot)
      raise SupervisionError, err if result < 0
      result == 1
    end

    # Whether the group has a child with this id (running, or restarting).
    def child?(group, id)
      g = group.to_s
      i = id.to_s
      Supervision.published_children(g).each do |c|
        return true if c[0] == i && (c[1] == "running" || c[1] == "restarting" || c[1] == "held")
      end
      false
    end

    # The ids of the group's children (a dynamic group's, or any group's).
    def children(group)
      out = [""]
      out.pop
      Supervision.published_children(group.to_s).each { |c| out << c[0] }
      out
    end
  end

  SUPERVISOR_CLIENT = SupervisorClient.new

  def self.supervisor
    SUPERVISOR_CLIENT
  end

  # Runs the block once across the whole server for `key` (see the top of
  # this file): :ok, or :error when the block raised or its process died.
  # Callers that find the key running wait (polling every 2 ms) for that
  # run's result; in a worker that wait holds its event loop, so long tasks
  # belong in jobs or children. Keys: at most 127 bytes, 128 running at once.
  def self.unique_task(key, &block)
    k = key.to_s
    raise Error, "Rusp.unique_task needs a block" if block.nil?
    base = $rusp_sv_base
    return Supervision.run_task(k, block) if base == 0 # (one process: nobody to share with)
    r = SupervisionNative.rusp_sv_task_claim(base, k)
    raise Error, "Rusp.unique_task #{k}: keys are at most 127 bytes" if r == -2
    raise Error, "Rusp.unique_task #{k}: called again from inside its own run" if r == -3
    raise Error, "Rusp.unique_task #{k}: 128 keys are running already" if r < 0
    slot = (r / 4) % 256
    gen = r / 1024
    if r % 4 == 1
      res = Supervision.run_task(k, block)
      SupervisionNative.rusp_sv_task_finish(base, slot, gen, res == :ok ? 1 : 2)
      return res
    end
    while true
      got = SupervisionNative.rusp_sv_task_poll(base, slot, gen)
      return got == 1 ? :ok : :error if got != 0
      Memory.rusp_fd_wait(-1, 2)
    end
    :error
  end
end
