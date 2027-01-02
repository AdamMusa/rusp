# The lean master: the supervisor of a compiled server as a C process
# that never runs the program.
#
# A server is a master that supervises and forks, and workers that run
# the app (a crash in app code ends a worker, never the master). The
# master used to be the program booted like any worker -- its heap, its
# runtime tables, everything a process touches on the way to serving --
# kept only to be the template the workers fork from: about 2.4 MB of an
# idle hello server's 4.4, and the whole of it once the workers had
# stopped. Here the master stops before the program starts:
#
#   * A C constructor runs before the runtime's own and forks. The child
#     goes on to start the program; the parent is the master and stays in
#     C, in the constructor, for the server's life (about 1.1 MB: an empty
#     process).
#   * The first child boots, does what the master did before its first
#     fork (the shared mappings, the wake pipe, the listening socket),
#     and hands the master what it needs: numbers through a region the
#     master mapped before forking (rusp_shared_map, native.rb), every
#     descriptor it holds over a socket. Then it serves as worker 0.
#   * Every later process (a worker the load needs, a replacement) is a
#     fork of the master that returns from the constructor and boots the
#     program afresh, its role chosen by the master. The shared mappings
#     have tags, so the boot finds the ones the first child made instead
#     of making its own; the rest comes from the hand-off.
#   * The tree's rules are the C of supervision.rb, as with the master in
#     Ruby; the loop around them (forks, reaping, the on-demand pool, logs,
#     the published state, SIGHUP, the shutdown) is here.
#   * A database app's master work is done by processes it starts: the
#     database boot step (pending migrations, the job tables) before any
#     worker, the job runner (at boot, or at the first enqueue), and SQLite's
#     WAL checkpoints by a checkpointer that runs while the WAL grows and
#     stops once it has been quiet for 5 s (all the time with
#     RUSP_CHECKPOINTER=process).
#
# Only for a compiled program whose tree is the fixed one and whose
# telemetry is off: `rusp build` passes -D RUSP_LEAN_MASTER=false to an app
# with its own children or telemetry on, and the program as an interpreter
# runs it has no constructor. RUSP_LEAN_MASTER=0, RUSP_WORKERS=0, RUSP_THREADS other
# than 1 and RUSP_TEXT_RELEASE=1 keep the master in Ruby, and so does a
# first child that finds telemetry on, several event loops configured or
# more than 64 workers: the master then runs the program again without the
# lean master (docs/settings.md).
module Rusp
  module LeanMaster
    ffi_source <<-C
      #ifdef SP_RUNTIME_H
      #include <stdint.h>
      #include <inttypes.h>
      #include <stdio.h>
      #include <stdlib.h>
      #include <string.h>
      #include <errno.h>
      #include <time.h>
      #include <unistd.h>
      #include <fcntl.h>
      #include <poll.h>
      #include <setjmp.h>
      #include <signal.h>
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <sys/wait.h>
      #include <sys/mman.h>
      #include <sys/resource.h>
      #include <sys/stat.h>
      #include <sys/time.h>
      #include <ctype.h>
      #if defined(__APPLE__)
      #include <crt_externs.h>
      #include <mach-o/dyld.h>
      #include <spawn.h>
      #else
      #include <dirent.h>
      #endif

      /* native.rb */
      intptr_t rusp_shm_init(void *at, intptr_t size);
      intptr_t rusp_lm_iv(intptr_t k);
      intptr_t rusp_lm_iv_set(intptr_t k, intptr_t v);
      intptr_t rusp_lm_iv_claim(intptr_t k, intptr_t from, intptr_t to);
      const char *rusp_lm_sv(intptr_t k);
      intptr_t rusp_lm_fds_note(int skip);
      intptr_t rusp_lm_nfds(void);
      intptr_t rusp_lm_fd_at(intptr_t i);
      intptr_t rusp_lm_fd_flags(intptr_t i);
      intptr_t rusp_lm_env_save(void);
      intptr_t rusp_lm_env_apply(void);
      intptr_t rusp_lm_handoff_drop(void);
      extern char *rusp_lm_arena;
      intptr_t rusp_now_ms(void);
      void rusp_gmtime(intptr_t t, struct tm *g);
      /* supervision.rb */
      intptr_t rusp_sv_init(intptr_t base, intptr_t stall_ms, intptr_t telemetry, intptr_t crash, intptr_t dbst, intptr_t retire, intptr_t recycle, intptr_t poison, intptr_t memcap);
      intptr_t rusp_sv_g_add(const char *name, intptr_t strategy, intptr_t maxr, intptr_t within_ms, intptr_t cooldown_ms, intptr_t parent, intptr_t level, intptr_t floor);
      intptr_t rusp_sv_c_add(intptr_t gi, const char *id, intptr_t kind, intptr_t idx, intptr_t policy, intptr_t shutdown_ms, intptr_t hb_ms, intptr_t beat);
      intptr_t rusp_sv_g_find(const char *name);
      intptr_t rusp_sv_find(intptr_t idx);
      intptr_t rusp_sv_step_begin(intptr_t ci);
      intptr_t rusp_sv_step_end(intptr_t ci, const char *why, intptr_t took);
      intptr_t rusp_sv_g_int(intptr_t gi, intptr_t f);
      intptr_t rusp_sv_c_int(intptr_t ci, intptr_t f);
      intptr_t rusp_sv_leaves(void);
      intptr_t rusp_sv_leaf(intptr_t k);
      intptr_t rusp_sv_launch(intptr_t ci);
      intptr_t rusp_sv_started(intptr_t idx, intptr_t pid, intptr_t started_ms);
      intptr_t rusp_sv_exit(intptr_t pid, intptr_t lm_stopping, intptr_t dbsetup);
      intptr_t rusp_sv_tick(void);
      intptr_t rusp_sv_shutdown_begin(void);
      intptr_t rusp_sv_shutdown_step(void);
      intptr_t rusp_sv_slot_free(intptr_t idx);
      intptr_t rusp_sv_q_next(void);
      intptr_t rusp_sv_q_n(intptr_t i);
      const char *rusp_sv_q_s(intptr_t i);
      intptr_t rusp_sv_reap(void);
      intptr_t rusp_sv_sleep(intptr_t fd, intptr_t ms);
      intptr_t rusp_sv_sigchld(intptr_t fd);
      intptr_t rusp_sv_wbeat(intptr_t base, intptr_t slot, intptr_t now);
      intptr_t rusp_sv_task_release_pid(intptr_t base, intptr_t pid);
      intptr_t rusp_sv_pub_tree(intptr_t lm_port, const char *path);
      intptr_t rusp_sv_touch(void);
      intptr_t rusp_sv_reexec_check(const char *interp, const char *bin);
      intptr_t rusp_sv_reexec(const char *interp, const char *bin, intptr_t lm_lfd, const char *pids, const char *args);
      /* elastic.rb */
      intptr_t rusp_el_active(intptr_t b);
      intptr_t rusp_el_want(intptr_t b);
      intptr_t rusp_el_load(intptr_t b, intptr_t i);
      intptr_t rusp_el_ws(intptr_t b, intptr_t i);
      intptr_t rusp_el_http(intptr_t b, intptr_t i);
      intptr_t rusp_el_conns(intptr_t b, intptr_t i);
      intptr_t rusp_el_work(intptr_t b, intptr_t i);
      intptr_t rusp_el_accepting(intptr_t b, intptr_t i);
      intptr_t rusp_el_inbox(intptr_t b, intptr_t i);
      intptr_t rusp_el_fresh(intptr_t b, intptr_t i, intptr_t ms);
      /* cable.rb */
      intptr_t rusp_hub_alive(intptr_t base, intptr_t cons);
      intptr_t rusp_hub_set_alive(intptr_t base, intptr_t cons, intptr_t v);
      intptr_t rusp_hub_targets(intptr_t base, intptr_t me, intptr_t bit);
      intptr_t rusp_hub_put(intptr_t base, intptr_t prod, intptr_t cons, const char *s, intptr_t off, intptr_t len);

      /* The hand-off's numbers (LeanMaster::K_* in Ruby). */
      enum { LK_WORKERS, LK_MIN_WORKERS, LK_THREADS, LK_SHUT_GRACE, LK_STALL_MS, LK_PORT, LK_LFD, LK_WAKE_R, LK_WAKE_W,
             LK_HUB, LK_HUB_WORKERS, LK_EL, LK_EL_WORKERS, LK_EL_PINNED, LK_EL_STATIC, LK_SV, LK_ON_DEMAND, LK_EAGER,
             LK_EAGER_RETIRE, LK_LOG_LEVEL, LK_LOG_JSON, LK_VERBOSE, LK_WS_WORKERS, LK_WS_FULL, LK_HTTP_FULL, LK_SPREAD_AT,
             LK_CRASH, LK_DBST, LK_RETIRE, LK_RECYCLE, LK_POISON, LK_MEMCAP, LK_FREE32, LK_FREE33, LK_STUCK_MS, LK_PRESENCE,
             LK_DB_SETUP, LK_DB_STEP, LK_CKPT, LK_CKPT_MS, LK_JOBS, LK_JOBS_AT_BOOT, LK_JOBS_LAZY, LK_JOBS_LISTENING, LK_DB_DONE,
             LK_JOBS_WAITING, LK_C0_GONE, LK_SUCCESSOR,
             LK_HUB_RFD = 64 };
      enum { LS_STATUS, LS_WARN, LS_BOOT, LS_WAL };
      enum { R_BOOT = 0, R_WORKER = 1, R_DBSTEP = 2, R_CKPT = 3, R_SOLO = 4 };
      /* the tree's indexes of the children that are not workers (Supervisor::JOBS_IDX ...) */
      enum { LM_JOBS_IDX = 1000, LM_CKPT_IDX = 1001, LM_DBSTEP_IDX = 1002, LM_CKPT_RUN = 1003 };
      enum { SV_WORKER = 0, SV_JOBS = 1, SV_TASK = 3, SV_CHECKPOINTER = 4, SV_STEP = 6, SV_F_STATE = 10, SV_S_IDLE = 5,
             SV_PERMANENT = 0, SV_TEMPORARY = 2,
             SV_F_KIND = 2, SV_F_IDX = 3, SV_G_FAILED = 6,
             SV_Q_LOG = 1, SV_Q_LAUNCH, SV_Q_SPAWN, SV_Q_EMIT, SV_Q_DBFAIL, SV_Q_REMOVE };
      #define LM_MAX_WORKERS 64
      #define LM_LOADED 200

      intptr_t rusp_lm_role_v = -1, rusp_lm_idx_v = -1;
      static sigjmp_buf lm_jb;
      static int lm_ctl = -1, lm_ctl_peer = -1; /* the socket to the first child (each end) */
      static const char *lm_argv0 = "";
      static volatile sig_atomic_t lm_sig_stop, lm_sig_reload, lm_sig_any, lm_jobs_asked;
      static int lm_stop_passed; /* a stop asked before the hand-off, passed on to the first child */
      static int lm_wake_w = -1;

      /* ---- the processes it lm_starts ---- */
      static void lm_child_reset(void) {
        int sigs[] = { SIGCHLD, SIGTERM, SIGINT, SIGHUP, SIGUSR2, SIGPIPE, SIGQUIT };
        for (size_t i = 0; i < sizeof sigs / sizeof sigs[0]; i++) signal(sigs[i], SIG_DFL);
        sigset_t none; sigemptyset(&none); sigprocmask(SIG_SETMASK, &none, NULL);
      }
      /* A process that boots the program in `role`: returns its pid here;
         there, it returns from the constructor, and the program lm_starts. */
      static pid_t lm_fork(intptr_t role, intptr_t idx) {
        pid_t p = fork();
        if (p != 0) return p;
        lm_child_reset();
        if (lm_ctl_peer >= 0) { close(lm_ctl_peer); lm_ctl_peer = -1; }
        if (role != R_BOOT && lm_ctl >= 0) { close(lm_ctl); lm_ctl = -1; }
        rusp_lm_role_v = role;
        rusp_lm_idx_v = idx;
        /* One event loop per worker: the runtime sized for one thread from
           the start (Rusp.run would otherwise re-exec a threaded build for it). */
        if (!getenv("SPINEL_WORKERS")) setenv("SPINEL_WORKERS", "1", 1);
        siglongjmp(lm_jb, 1);
        return 0;
      }

      /* ---- local time for its log lines, from the TZ rule ----
         The first localtime_r (or gmtime_r) of a process loads a zone file,
         ~0.85 M instructions, a sixth of what the master does on a start.
         The environment's TZ is a POSIX rule by then (memory.rb turns a zone
         into one), which this reads itself: a fixed offset, or standard and
         daylight time with "Mm.w.d[/time]" changes, the fields then from
         rusp_gmtime. Anything else: localtime_r. */
      typedef struct { int ok, dst; intptr_t std_off, dst_off; int sm, sw, sd, em, ew, ed; intptr_t st, et; } lm_tzr;
      static lm_tzr lm_tz;
      static int lm_tz_read;
      static const char *lm_tz_name(const char *p) {
        if (*p == '<') { while (*p && *p != '>') p++; return *p ? p + 1 : NULL; }
        const char *q = p;
        while (isalpha((unsigned char)*p)) p++;
        return p - q >= 3 ? p : NULL;
      }
      static const char *lm_tz_num(const char *p, intptr_t *secs) {
        int sign = 1;
        if (*p == '+' || *p == '-') { if (*p == '-') sign = -1; p++; }
        if (!isdigit((unsigned char)*p)) return NULL;
        char *e;
        intptr_t h = strtol(p, &e, 10), m = 0, sc = 0;
        if (*e == ':') { m = strtol(e + 1, &e, 10); if (*e == ':') sc = strtol(e + 1, &e, 10); }
        *secs = sign * (h * 3600 + m * 60 + sc);
        return e;
      }
      static const char *lm_tz_change(const char *p, int *m, int *w, int *d, intptr_t *t) {
        if (*p != 'M') return NULL;
        char *e;
        *m = (int)strtol(p + 1, &e, 10); if (*e != '.' || *m < 1 || *m > 12) return NULL;
        *w = (int)strtol(e + 1, &e, 10); if (*e != '.' || *w < 1 || *w > 5) return NULL;
        *d = (int)strtol(e + 1, &e, 10); if (*d < 0 || *d > 6) return NULL;
        *t = 7200;
        if (*e == '/') return lm_tz_num(e + 1, t);
        return e;
      }
      static void lm_tz_parse(void) {
        lm_tz_read = 1;
        const char *p = getenv("TZ");
        intptr_t off;
        if (!p || !*p || *p == ':') return;
        if (!(p = lm_tz_name(p)) || !(p = lm_tz_num(p, &off))) return;
        lm_tz.std_off = -off; /* (POSIX offsets count west) */
        if (!*p) { lm_tz.ok = 1; return; }
        if (!(p = lm_tz_name(p))) return;
        lm_tz.dst_off = lm_tz.std_off + 3600;
        if (*p && *p != ',') { if (!(p = lm_tz_num(p, &off))) return; lm_tz.dst_off = -off; }
        if (*p != ',') return;
        if (!(p = lm_tz_change(p + 1, &lm_tz.sm, &lm_tz.sw, &lm_tz.sd, &lm_tz.st)) || *p != ',') return;
        if (!(p = lm_tz_change(p + 1, &lm_tz.em, &lm_tz.ew, &lm_tz.ed, &lm_tz.et)) || *p) return;
        lm_tz.dst = 1;
        lm_tz.ok = 1;
      }
      static intptr_t lm_days(intptr_t y, int m, int d) { /* days since 1970-01-01 */
        y -= m <= 2;
        intptr_t era = (y >= 0 ? y : y - 399) / 400, yoe = y - era * 400;
        intptr_t doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1;
        return era * 146097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719468;
      }
      /* the UTC second of the change on day d of week w of month m (5: the last), at local t */
      static intptr_t lm_tz_when(intptr_t y, int m, int w, int d, intptr_t t, intptr_t off) {
        static const int mdays[] = { 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        intptr_t first = lm_days(y, m, 1);
        int wd = (int)(((first % 7) + 11) % 7); /* (1970-01-01 was a Thursday) */
        int day = 1 + (d - wd + 7) % 7 + (w - 1) * 7;
        int md = mdays[m - 1] + (m == 2 && ((y % 4 == 0 && y % 100 != 0) || y % 400 == 0));
        while (day > md) day -= 7;
        return lm_days(y, m, day) * 86400 + t - off;
      }
      /* 1 with *off set: this second's offset from UTC; 0: the rule is not one it reads */
      static int lm_utc_offset(time_t now, intptr_t *off) {
        if (!lm_tz_read) lm_tz_parse();
        if (!lm_tz.ok) return 0;
        if (!lm_tz.dst) { *off = lm_tz.std_off; return 1; }
        struct tm g; rusp_gmtime((intptr_t)(now + lm_tz.std_off), &g);
        intptr_t y = g.tm_year + 1900;
        intptr_t a = lm_tz_when(y, lm_tz.sm, lm_tz.sw, lm_tz.sd, lm_tz.st, lm_tz.std_off);
        intptr_t b = lm_tz_when(y, lm_tz.em, lm_tz.ew, lm_tz.ed, lm_tz.et, lm_tz.dst_off);
        int dst = a < b ? (now >= a && now < b) : !(now >= b && now < a);
        *off = dst ? lm_tz.dst_off : lm_tz.std_off;
        return 1;
      }

      /* ---- its own log lines, as Logging writes them ---- */
      static intptr_t lm_log_level = 1, lm_log_json = 0;
      static void lm_log(intptr_t lvl, const char *msg) {
        if (lvl < lm_log_level) return;
        static const char *names[] = { "debug", "info", "warn", "error" };
        if (lvl < 0 || lvl > 3) lvl = 1;
        char out[4600];
        int n;
        if (lm_log_json) {
          struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts);
          struct tm tm; rusp_gmtime((intptr_t)ts.tv_sec, &tm);
          char esc[4200]; size_t k = 0;
          for (const char *p = msg; *p && k < sizeof esc - 8; p++) {
            unsigned char c = (unsigned char)*p;
            if (c == '"' || c == '\\\\') { esc[k++] = '\\\\'; esc[k++] = (char)c; }
            else if (c == '\\n') { esc[k++] = '\\\\'; esc[k++] = 'n'; }
            else if (c < 0x20) k += (size_t)snprintf(esc + k, sizeof esc - k, "\\\\u%04x", c);
            else esc[k++] = (char)c;
          }
          esc[k] = 0;
          n = snprintf(out, sizeof out, "{\\"time\\":\\"%04d-%02d-%02dT%02d:%02d:%02d.%03ldZ\\",\\"level\\":\\"%s\\",\\"p" "id\\":%ld,\\"msg\\":\\"%s\\"}\\n",
                       tm.tm_year + 1900, tm.tm_mon + 1, tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, ts.tv_nsec / 1000000, names[lvl],
                       (long)getpid(), esc);
        } else {
          time_t t = time(NULL); struct tm tm; intptr_t off;
          if (lm_utc_offset(t, &off)) rusp_gmtime((intptr_t)(t + off), &tm); else localtime_r(&t, &tm);
          const char *tag = lvl == 1 ? "" : lvl == 2 ? "WARN " : lvl == 3 ? "ERROR " : "DEBUG ";
          n = snprintf(out, sizeof out, "%02d:%02d:%02d [rusp %ld] %s%s\\n", tm.tm_hour, tm.tm_min, tm.tm_sec, (long)getpid(), tag, msg);
        }
        if (n > (int)sizeof out - 1) n = (int)sizeof out - 1;
        if (n > 0) { ssize_t w = write(2, out, (size_t)n); (void)w; }
      }

      /* ---- signals: flags the loop reads; a byte on the wake pipe ends its wait ---- */
      static void lm_poke(void) { if (lm_wake_w >= 0) { char c = 3; ssize_t w = write(lm_wake_w, &c, 1); (void)w; } }
      static void lm_on_stop(int s) { (void)s; int e = errno; lm_sig_stop = 1; lm_sig_any = 1; lm_poke(); errno = e; }
      static void lm_on_reload(int s) { (void)s; int e = errno; lm_sig_reload = 1; lm_sig_any = 1; lm_poke(); errno = e; }
      /* SIGUSR2: a worker queued a job for a runner not started yet */
      static void lm_on_jobs(int s) { (void)s; int e = errno; lm_jobs_asked = 1; lm_poke(); errno = e; }
      static void lm_signals(void) {
        struct sigaction sa; memset(&sa, 0, sizeof sa); sigemptyset(&sa.sa_mask);
        sa.sa_handler = lm_on_jobs; sa.sa_flags = SA_RESTART; sigaction(SIGUSR2, &sa, NULL); sa.sa_flags = 0;
        sa.sa_handler = lm_on_stop; sigaction(SIGTERM, &sa, NULL); sigaction(SIGINT, &sa, NULL);
        sa.sa_handler = lm_on_reload; sigaction(SIGHUP, &sa, NULL);
        sa.sa_handler = SIG_IGN; sigaction(SIGPIPE, &sa, NULL);
      }

      /* ---- the first child's exit before the hand-off: the master exits as it did ---- */
      static void lm_mirror(int st) {
        if (WIFSIGNALED(st)) { signal(WTERMSIG(st), SIG_DFL); kill(getpid(), WTERMSIG(st)); }
        _exit(WIFEXITED(st) ? WEXITSTATUS(st) : 1);
      }
      static char **lm_argv;
      /* solo (below): how the program ran before this exec, if it was a solo process (RUSP_LM_FROM) */
      enum { SOLO_GROW = 1, SOLO_RELOAD = 2, SOLO_IDLE = 3, SOLO_CRASH = 4, SOLO_FRESH = 5, SOLO_LEAN = 6, SOLO_KILLED = 7, SOLO_JOBS = 8 };
      static int lm_from_mode, lm_from_sig;
      static int lm_idle_start; /* (the first child hands off and stops: the master starts alone) */
      /* It could not take this program (telemetry on, ...): run it again
         without the lean master, once the first child has exited. */
      static void lm_rerun(pid_t c0) {
        int st;
        while (waitpid(c0, &st, 0) < 0 && errno == EINTR) {}
        setenv("RUSP_LEAN_MASTER", "0", 1);
        /* (TERM, INT and HUP stay blocked across the exec -- a blocked
           signal waits, pending, until the program's own handlers are in
           place and it unblocks them: Native.rusp_signals_install -- so a
           stop that comes while the program boots again is a graceful one;
           one this master was asked already is raised again for it) */
        sigset_t held; sigemptyset(&held);
        sigaddset(&held, SIGTERM); sigaddset(&held, SIGINT); sigaddset(&held, SIGHUP);
        sigprocmask(SIG_BLOCK, &held, NULL);
        if (lm_sig_stop || lm_stop_passed) kill(getpid(), SIGTERM);
        char path[4096];
        const char *bin = lm_argv[0];
        if (!strchr(bin, '/')) {
      #if defined(__APPLE__)
          uint32_t len = sizeof path;
          if (_NSGetExecutablePath(path, &len) == 0) bin = path;
      #else
          ssize_t l = readlink("/proc/self/exe", path, sizeof path - 1);
          if (l > 0) { path[l] = 0; bin = path; }
      #endif
        }
        execv(bin, lm_argv);
        _exit(1);
      }

      /* ---- the master's state ---- */
      static intptr_t lm_n_workers, lm_min_workers, lm_shut_grace, lm_port, lm_lfd = -1, lm_wake_r = -1, lm_hub, lm_hubw, lm_el, lm_elw, lm_el_pinned, lm_svb;
      static intptr_t lm_on_demand, lm_eager, lm_verbose, lm_ws_workers_cfg, lm_ws_full, lm_http_full, lm_spread_at, lm_stuck_ms;
      static intptr_t lm_web = -1, lm_stopping, lm_shutdown_on, lm_stuck_checks, lm_grown_at, lm_od_quiet, lm_od_awake_until;
      static intptr_t lm_eager_work0 = -1, lm_eager_boot, lm_status_failed, lm_presence;
      static intptr_t lm_db_setup, lm_db_failed, lm_ckpt, lm_ckpt_ms, lm_ckpt_next, lm_ckpt_quiet_at, lm_jobs, lm_jobs_lazy, lm_jobs_listening;
      static intptr_t lm_jobs_started, lm_jobs_waiting, lm_jobs_wait_status, lm_jobs_start_ms;
      static pid_t lm_ckpt_pid;
      static long long lm_wal_size = -1, lm_wal_mtime = -1;
      static char lm_wal[1024];
      static pid_t lm_slot_pid[LM_MAX_WORKERS];
      static intptr_t lm_starts[LM_MAX_WORKERS];
      static pid_t lm_kid_pid[LM_MAX_WORKERS * 2];
      static intptr_t lm_kid_idx[LM_MAX_WORKERS * 2];
      static intptr_t lm_nkids;
      static pid_t lm_c0_pid;
      static int lm_c0_waiting;
      /* the first child went on to serve as soon as it had handed off (no
         database step to wait for): the master's bookkeeping is not on the
         way to the first answer */
      static int lm_c0_went;
      static char lm_status_path[1024];
      /* The state file is first written a second after the start: creating
         it and removing it at the stop cost ~1 M instructions, a fifth of
         the master's start, for a file nothing reads in the first second
         (the shared mapping is current from the start). */
      #define LM_FILE_AFTER_MS 1000
      static intptr_t lm_file_at, lm_file_on;

      static void lm_kid_add(pid_t p, intptr_t idx) { if (lm_nkids < LM_MAX_WORKERS * 2) { lm_kid_pid[lm_nkids] = p; lm_kid_idx[lm_nkids++] = idx; } }
      static intptr_t lm_kid_take(pid_t p) {
        for (intptr_t i = 0; i < lm_nkids; i++) if (lm_kid_pid[i] == p) {
          intptr_t idx = lm_kid_idx[i];
          lm_kid_pid[i] = lm_kid_pid[lm_nkids - 1]; lm_kid_idx[i] = lm_kid_idx[lm_nkids - 1]; lm_nkids--;
          return idx;
        }
        return -1;
      }
      static intptr_t lm_live_workers(void) { intptr_t n = 0; for (intptr_t j = 0; j < lm_n_workers; j++) if (lm_slot_pid[j]) n++; return n; }
      static int lm_web_failed(void) { return rusp_sv_g_int(lm_web, SV_G_FAILED) == 1; }
      static int lm_slot_free(intptr_t j) { return rusp_sv_slot_free(j) == 1; }
      static int lm_fd_ready(intptr_t fd) { struct pollfd p = { (int)fd, POLLIN, 0 }; return poll(&p, 1, 0) == 1 && (p.revents & POLLIN); }

      /* ---- the elastic board, as Elastic reads it ---- */
      static int lm_available(intptr_t j) {
        if (lm_hub && rusp_hub_alive(lm_hub, j) != 1) return 0;
        return rusp_el_accepting(lm_el, j) == 1 && rusp_el_fresh(lm_el, j, lm_stuck_ms) == 1;
      }
      static intptr_t lm_ws_workers(void) { intptr_t k = lm_ws_workers_cfg; if (k > lm_elw) k = lm_elw; return k < 1 ? 1 : k; }
      static int lm_ws_open(void) { for (intptr_t j = 0; j < lm_elw; j++) if (rusp_el_ws(lm_el, j) > 0) return 1; return 0; }
      static intptr_t lm_acceptors(intptr_t *list) {
        intptr_t k = rusp_el_active(lm_el), n = lm_elw, wsk = lm_ws_workers(), c = 0;
        if (k < n) {
          intptr_t total = 0;
          for (intptr_t j = 0; j < n; j++) { total += rusp_el_conns(lm_el, j); if (wsk > 1) total -= rusp_el_ws(lm_el, j); }
          intptr_t want = (total + lm_spread_at - 1) / lm_spread_at;
          if (want > k) k = want > n ? n : want;
        }
        if (wsk > 1 && k < wsk && lm_ws_open()) k = wsk;
        for (intptr_t j = 0; j < n && c < k; j++)
          if (lm_available(j) && rusp_el_ws(lm_el, j) < lm_ws_full && rusp_el_http(lm_el, j) < lm_http_full) list[c++] = j;
        if (c == 0) for (intptr_t j = 0; j < n; j++) if (!lm_hub || rusp_hub_alive(lm_hub, j) == 1) list[c++] = j;
        return c;
      }

      /* ---- forks ---- */
      static void lm_spawn(intptr_t idx) {
        if (idx == LM_JOBS_IDX) {
          pid_t jp = lm_fork(R_WORKER, idx);
          if (jp < 0) { lm_log(3, "fork failed"); return; }
          lm_kid_add(jp, idx);
          lm_jobs_start_ms = rusp_now_ms();
          rusp_sv_started(idx, jp, lm_jobs_start_ms);
          char jm[96]; snprintf(jm, sizeof jm, "job runner booted (pid %" PRIdPTR ")", (intptr_t)jp); lm_log(1, jm);
          return;
        }
        if (idx < 0 || idx >= lm_n_workers) return;
        rusp_sv_wbeat(lm_svb, idx, 0); /* (no heartbeat yet: its predecessor's is gone) */
        pid_t pid;
        if (idx == 0 && lm_c0_waiting) {
          /* the first child: it has booted, and serves as worker 0 */
          pid = lm_c0_pid;
          lm_c0_waiting = 0;
          if (!lm_c0_went) { char g = 'G'; ssize_t w = write(lm_ctl, &g, 1); (void)w; }
          close(lm_ctl); lm_ctl = -1;
        } else {
          pid = lm_fork(R_WORKER, idx);
          if (pid < 0) { lm_log(3, "fork failed"); return; }
        }
        lm_kid_add(pid, idx);
        lm_starts[idx] = rusp_now_ms();
        lm_slot_pid[idx] = pid;
        lm_grown_at = lm_starts[idx];
        rusp_sv_started(idx, pid, lm_starts[idx]);
        int quiet = idx == 0 && lm_idle_start; /* (the first child of a master that starts alone: it stops at once) */
        lm_idle_start = 0;
        if (!(lm_on_demand && idx >= lm_min_workers) && !quiet) {
          char m[96]; snprintf(m, sizeof m, "worker %" PRIdPTR " booted (pid %" PRIdPTR ")", idx, (intptr_t)pid); lm_log(1, m);
        }
      }
      static void lm_fork_child(intptr_t ci) {
        intptr_t kind = rusp_sv_c_int(ci, SV_F_KIND), idx = rusp_sv_c_int(ci, SV_F_IDX);
        if (kind == SV_JOBS) { lm_spawn(LM_JOBS_IDX); return; }
        if (kind == SV_CHECKPOINTER) {
          /* RUSP_CHECKPOINTER=process: a checkpointer that runs all the time */
          pid_t cp = lm_fork(R_CKPT, 0);
          if (cp < 0) { lm_log(3, "fork failed"); return; }
          lm_kid_add(cp, LM_CKPT_IDX);
          rusp_sv_started(LM_CKPT_IDX, cp, rusp_now_ms());
          char cm[96]; snprintf(cm, sizeof cm, "checkpointer booted (pid %" PRIdPTR ")", (intptr_t)cp); lm_log(1, cm);
          return;
        }
        if (kind != SV_WORKER) return;
        if (idx >= 0 && idx < lm_n_workers && lm_slot_pid[idx] == 0) lm_spawn(idx);
      }
      static void lm_launch(intptr_t ci) { if (rusp_sv_launch(ci) == 1) lm_fork_child(ci); }
      static void lm_obey(void) {
        for (;;) {
          intptr_t k = rusp_sv_q_next();
          if (k == 0) break;
          if (k == SV_Q_LOG) lm_log(rusp_sv_q_n(0), rusp_sv_q_s(0));
          else if (k == SV_Q_LAUNCH) lm_fork_child(rusp_sv_q_n(0));
          else if (k == SV_Q_SPAWN) lm_spawn(rusp_sv_q_n(0));
          else if (k == SV_Q_DBFAIL) { lm_db_failed = 1; lm_stopping = 1; }
        }
      }
      static void lm_grow(intptr_t live, intptr_t n, intptr_t want, const char *why) {
        if (want > n) want = n;
        intptr_t added = 0;
        for (intptr_t j = 0; j < n && live + added < want; j++) if (lm_slot_pid[j] == 0 && lm_slot_free(j)) { lm_spawn(j); added++; }
        lm_stuck_checks = 0;
        lm_grown_at = rusp_now_ms();
        if (lm_verbose) {
          char m[256]; snprintf(m, sizeof m, "on-demand: %s; %" PRIdPTR " worker(s) forked (%" PRIdPTR " of %" PRIdPTR ")", why, added, live + added, n); lm_log(1, m);
        }
      }

      /* A child is gone: the others stop queueing for its slot, and drop
         the presence entries it owned (Hub.publish_blocking's record). */
      static void lm_hub_gone(intptr_t idx, pid_t pid) {
        if (!lm_hub) return;
        if (idx < lm_n_workers) rusp_hub_set_alive(lm_hub, idx, 0);
        intptr_t logger = -1;
        for (intptr_t i = 0; i < lm_n_workers; i++) if (rusp_hub_alive(lm_hub, i) == 1) { logger = i; break; }
        if (!lm_presence) return; /* (built without WebSockets: no channel holds a presence entry) */
        intptr_t me = lm_hubw + 1;
        intptr_t mask = rusp_hub_targets(lm_hub, me, -1);
        if (mask == 0) return;
        static const char stream[] = "\\0presence:down";
        intptr_t slen = (intptr_t)sizeof stream - 1;
        char payload[64], rec[160];
        int pl = snprintf(payload, sizeof payload, "%" PRIdPTR ":%" PRIdPTR, (intptr_t)pid, logger);
        int hl = snprintf(rec, sizeof rec, "%" PRIdPTR ":%d\\n", slen, pl);
        memcpy(rec + hl, stream, (size_t)slen);
        memcpy(rec + hl + slen, payload, (size_t)pl);
        intptr_t len = hl + slen + pl;
        for (intptr_t j = 0; j < lm_hubw; j++) {
          if (j >= 62 || ((mask >> j) & 1) == 0) continue;
          intptr_t off = 0, tries = 0;
          while (off < len && tries <= 2000) {
            off += rusp_hub_put(lm_hub, me, j, rec, off, len - off);
            if (off < len) { tries++; usleep(1000); }
          }
        }
      }

      /* ---- the on-demand pool (Supervisor#on_demand_tick and the rest) ---- */
      static int lm_od_quiet_now(void) {
        for (intptr_t j = 0; j < lm_n_workers; j++) {
          if (lm_slot_pid[j]) { if (rusp_el_load(lm_el, j) > 0 || !lm_available(j)) return 0; }
          else if (rusp_el_inbox(lm_el, j) >= 0 && lm_fd_ready(rusp_el_inbox(lm_el, j))) return 0;
        }
        return 1;
      }
      static int lm_eager_tick(void) {
        intptr_t live = lm_live_workers(), n = lm_n_workers;
        if (live >= n) { lm_eager_work0 = -1; return 1; }
        if (live == 0) { lm_eager_boot = 1; return 0; }
        if (lm_eager_boot) {
          if (!(lm_slot_pid[0] && lm_available(0))) return 0;
          lm_eager_boot = 0;
          lm_grow(live, n, n, "boot");
          return 1;
        }
        intptr_t w = rusp_el_work(lm_el, 0);
        if (lm_eager_work0 < 0) { lm_eager_work0 = w; return 0; }
        if (w <= lm_eager_work0) return 0;
        lm_eager_work0 = -1;
        lm_grow(live, n, n, "traffic after a quiet spell");
        return 1;
      }
      static void lm_od_tick(void) {
        intptr_t n = lm_n_workers, now = rusp_now_ms();
        /* Worker 0 has set the database up and serves: a later worker 0 does not repeat it. */
        if (lm_db_setup && lm_slot_pid[0] && lm_available(0)) { lm_db_setup = 0; rusp_lm_iv_set(LK_DB_DONE, 1); }
        lm_od_quiet = now >= lm_od_awake_until && lm_od_quiet_now();
        if (lm_eager && lm_eager_tick()) return;
        if (lm_od_quiet) return;
        intptr_t live = 0, avail = 0, blocked = 0;
        int inboxed = 0;
        for (intptr_t j = 0; j < n; j++) {
          if (lm_slot_pid[j]) {
            live++;
            if (lm_available(j) && rusp_el_ws(lm_el, j) < lm_ws_full) avail++;
            else if (rusp_el_accepting(lm_el, j) == 1) blocked++;
          } else if (lm_slot_free(j) && !lm_web_failed() && rusp_el_inbox(lm_el, j) >= 0 && lm_fd_ready(rusp_el_inbox(lm_el, j))) {
            /* connections passed to a worker that stopped before reading them,
               or upgrades placed on a slot not running (EventLoop#ws_target):
               every such slot in this look, not one a look */
            lm_spawn(j);
            inboxed = 1;
          }
        }
        if (inboxed) return;
        intptr_t acc[LM_MAX_WORKERS];
        intptr_t na = lm_acceptors(acc);
        lm_stuck_checks = avail == 0 && blocked > 0 ? lm_stuck_checks + 1 : 0;
        if (live >= n || now < lm_grown_at + 300 || lm_web_failed()) return;
        intptr_t kw = lm_ws_workers();
        if (live < kw && lm_ws_open()) { lm_grow(live, n, kw, "websockets"); return; }
        /* Load forks only what the elastic controller is about to activate
           (its probe's target, ElasticControl#tick): a worker the probe
           does not keep would sit idle at a process's footprint. */
        intptr_t want = rusp_el_want(lm_el);
        int loaded = 0;
        for (intptr_t i = 0; i < na; i++) if (rusp_el_load(lm_el, acc[i]) >= LM_LOADED) loaded = 1;
        if (want > live && loaded) lm_grow(live, n, want, "elastic target");
        else if (lm_stuck_checks >= 2) lm_grow(live, n, live + 1, "stuck");
      }
      /* How long the master may sleep while every worker is idle: until
         something happens, unless the tree has a restart due. */
      static intptr_t lm_quiet_sleep_ms(void) {
        if (lm_web_failed()) return 50;
        for (intptr_t j = 0; j < lm_n_workers; j++) if (lm_slot_pid[j] == 0 && !lm_slot_free(j)) return 50;
        intptr_t ms = lm_jobs_started || lm_nkids > lm_live_workers() ? 1000 : lm_ckpt == 1 ? 5000 : -1; /* (the checkpointer's look at the WAL) */
        if (!lm_file_on && lm_status_path[0]) { /* (awake for the state file's first write) */
          intptr_t left = lm_file_at - rusp_now_ms();
          if (left < 1) left = 1;
          if (ms < 0 || ms > left) ms = left;
        }
        return ms;
      }
      static void lm_od_wait(void) {
        if (lm_live_workers() > 0 || lm_web_failed() || !lm_slot_free(0)) {
          intptr_t woke = rusp_sv_sleep(lm_wake_r, lm_od_quiet ? lm_quiet_sleep_ms() : 50);
          if (woke == 1) lm_od_awake_until = rusp_now_ms() + 1000;
          return;
        }
        /* the master alone: a connection forks worker 0, which takes it from the listen queue */
        struct pollfd p[2] = { { (int)lm_lfd, POLLIN, 0 }, { (int)lm_wake_r, POLLIN, 0 } };
        if (poll(p, 2, (int)lm_quiet_sleep_ms()) <= 0) return;
        if (p[1].revents & POLLIN) { char buf[64]; while (read((int)lm_wake_r, buf, sizeof buf) > 0) {} }
        if ((p[0].revents & POLLIN) && !lm_sig_stop) { lm_spawn(0); lm_grown_at = rusp_now_ms(); }
      }

      /* The database boot step, in a process of its own: what follows it
         starts once it is done (the job runner too, if it found jobs). */
      static void lm_boot_step(intptr_t ci) {
        intptr_t t0 = rusp_now_ms();
        rusp_sv_step_begin(ci);
        pid_t p = lm_fork(R_DBSTEP, 0);
        int st = 0;
        if (p < 0) st = 1 << 8;
        else while (waitpid(p, &st, 0) < 0 && errno == EINTR) { if (lm_sig_stop) kill(p, SIGTERM); }
        intptr_t took = rusp_now_ms() - t0;
        int code = WIFEXITED(st) ? WEXITSTATUS(st) : -1;
        char m[300];
        if (WIFEXITED(st) && (code == 0 || code == lm_jobs_wait_status)) {
          if (code == lm_jobs_wait_status) lm_jobs_waiting = 1;
          rusp_sv_step_end(ci, "", took);
          snprintf(m, sizeof m, "boot step database: done in %" PRIdPTR " ms", took);
          lm_log(1, m);
          return;
        }
        if (WIFSIGNALED(st)) snprintf(m, sizeof m, "database setup failed (signal %d); not starting", WTERMSIG(st));
        else snprintf(m, sizeof m, "database setup failed (status %d); not starting", code);
        lm_log(1, m);
        if (lm_c0_waiting) { char x = 'X'; ssize_t w = write(lm_ctl, &x, 1); (void)w; }
        while (waitpid(lm_c0_pid, &st, 0) < 0 && errno == EINTR) {}
        if (lm_status_path[0] && lm_file_on) unlink(lm_status_path);
        _exit(1);
      }

      /* The SQLite WAL's checkpoints, which the master in Ruby runs itself:
         while the WAL grows a checkpointer process runs (RUSP_CHECKPOINTER=process's
         loop), and once it has not changed for 5 s that process stops. A
         quiet server has none. */
      static void lm_wal_look(long long *size, long long *mtime) {
        struct stat sb;
        *size = -1; *mtime = -1;
        if (stat(lm_wal, &sb) != 0) return;
        *size = (long long)sb.st_size;
      #if defined(__APPLE__)
        *mtime = (long long)sb.st_mtimespec.tv_sec * 1000000000LL + sb.st_mtimespec.tv_nsec;
      #else
        *mtime = (long long)sb.st_mtim.tv_sec * 1000000000LL + sb.st_mtim.tv_nsec;
      #endif
      }
      static void lm_checkpoint_tick(intptr_t now) {
        if (now < lm_ckpt_next || !lm_wal[0]) return;
        lm_ckpt_next = now + (lm_ckpt_ms > 0 ? lm_ckpt_ms : 200);
        long long size, mtime;
        lm_wal_look(&size, &mtime);
        if (size != lm_wal_size || mtime != lm_wal_mtime) {
          lm_wal_size = size; lm_wal_mtime = mtime;
          lm_ckpt_quiet_at = now + 5000;
          if (size > 0 && lm_ckpt_pid == 0) {
            pid_t p = lm_fork(R_CKPT, 0);
            if (p > 0) { lm_ckpt_pid = p; lm_kid_add(p, LM_CKPT_RUN); }
          }
        } else if (lm_ckpt_pid != 0 && now >= lm_ckpt_quiet_at) {
          kill(lm_ckpt_pid, SIGTERM); /* (it checkpoints once more as it closes the database) */
          lm_ckpt_quiet_at = now + 60000;
        }
      }

      static void lm_publish(void) {
        const char *path = lm_status_path;
        if (!lm_file_on && path[0]) {
          if (lm_stopping || rusp_now_ms() < lm_file_at) path = ""; /* (the mapping only) */
          else { lm_file_on = 1; rusp_sv_touch(); }
        }
        if (rusp_sv_pub_tree(lm_port, path) >= 0 || lm_status_failed) return;
        char m[1200]; snprintf(m, sizeof m, "supervision: cannot write %s; `supervisor` will not see this server", lm_status_path);
        lm_log(1, m);
        lm_status_failed = 1;
      }

      /* SIGHUP: the binary now at argv[0], checked, then exec'd on the same
         socket; the running processes drain once the new ones serve. */
      static void lm_reexec(void) {
        lm_sig_reload = 0;
        const char *bin = lm_argv0;
        char m[2400];
        if (rusp_sv_reexec_check("", bin) != 1) {
          snprintf(m, sizeof m, "SIGHUP: %s --check failed; not reloading (still serving the running version)", bin);
          lm_log(1, m);
          return;
        }
        char pids[1200]; size_t k = 0; pids[0] = 0;
        for (intptr_t i = 0; i < lm_nkids && k < sizeof pids - 24; i++) k += (size_t)snprintf(pids + k, sizeof pids - k, "%s%" PRIdPTR, i ? "," : "", (intptr_t)lm_kid_pid[i]);
        snprintf(m, sizeof m, "SIGHUP: reloading %s; the current processes (%s) drain once the new ones run", bin, pids);
        lm_log(1, m);
        if (lm_jobs_listening) {
          /* (a caught SIGUSR2 would end the new program before it installs its handler;
             it starts its runner at once if this one had one) */
          signal(SIGUSR2, SIG_IGN);
          setenv("RUSP_JOBS_RUNNER", lm_jobs_started ? "1" : "0", 1);
        }
        setenv("RUSP_LM_FROM", "lean", 1); /* (the new binary under a master too, not solo) */
        intptr_t e = rusp_sv_reexec("", bin, lm_lfd, pids, "");
        unsetenv("RUSP_LM_FROM");
        lm_signals();
        snprintf(m, sizeof m, "SIGHUP: exec failed (%s); still serving", strerror((int)e));
        lm_log(1, m);
      }

      /* the previous generation (RUSP_OLD_PIDS): draining; a stop waits for it */
      static pid_t lm_old_pids[64];
      static int lm_n_old;
      static void lm_retire_previous_generation(void) {
        const char *old = getenv("RUSP_OLD_PIDS");
        if (!old || !*old) return;
        char list[1200]; snprintf(list, sizeof list, "%s", old);
        unsetenv("RUSP_OLD_PIDS");
        usleep(200000); /* the new workers are polling the socket by now */
        intptr_t n = 0;
        char ids[1200]; snprintf(ids, sizeof ids, "%s", list);
        for (char *s = strtok(ids, ","); s; s = strtok(NULL, ",")) {
          intptr_t p = strtoll(s, NULL, 10);
          if (p > 0) { kill((pid_t)p, SIGTERM); n++; if (lm_n_old < 64) lm_old_pids[lm_n_old++] = (pid_t)p; }
        }
        char m[96];
        if (lm_from_mode == SOLO_GROW || lm_from_mode == SOLO_JOBS) snprintf(m, sizeof m, "the solo process's connections drain in the old generation (pid %s)", list);
        else snprintf(m, sizeof m, "reloaded; asked %" PRIdPTR " previous process(es) to drain", n);
        lm_log(1, m);
      }

      /* ---- solo: the program serves in the process it started in ----
         An app that needs no master yet (one worker serving, no database
         step, no job runner) is not forked at all: the constructor returns
         and the original process boots and serves, its own supervisor
         (rusp build passes -DRUSP_SOLO_BUILD=1 for such an app; RUSP_SOLO=0
         turns it off). It hands over to the master when the master's work
         begins, each time by exec'ing the program on the same listening
         socket, so the process keeps its pid (the one a process manager
         watches) and the kernel keeps queueing connections meanwhile:
           * more load than one worker serves: a fork of it (the old
             generation) finishes what it holds and drains, and the original
             runs the program again under the master, which grows workers;
           * SIGHUP: the same, the new binary checked first and solo again;
           * a quiet spell (RUSP_WORKER0_IDLE_S): the master alone;
           * a crash (a fatal signal, an event loop that has not turned for
             RUSP_WORKER_STALL_MS, an exception out of the loop): the
             program again under the master, in the same process;
           * the first job queued by an app whose job runner starts lazily:
             as more load, the master with the job runner from its start.
         The old generation's death is no one's business but the new
         program's (RUSP_OLD_PIDS: drained, then reaped). */
      #ifndef RUSP_SOLO_BUILD
      #define RUSP_SOLO_BUILD 0
      #endif
      static int lm_solo_lfd = -1;
      static int lm_wd_fd = -1; /* (solo's watchdog, below) */
      static void lm_watchdog_quit(void);
      static intptr_t lm_solo_stall_ms, lm_solo_armed_at;
      static int lm_solo_alarm_on;
      static char lm_solo_bin[4096];
      static char **lm_solo_crash_env;
      static char lm_solo_crash_var[32] = "RUSP_LM_FROM=crash:00";
      static struct sigaction lm_solo_old[32];
      static const int lm_solo_sigs[] = { SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGSYS, SIGTRAP };
      #define LM_SOLO_NSIGS ((int)(sizeof lm_solo_sigs / sizeof lm_solo_sigs[0]))
      static pid_t lm_solo_olds[16];
      static int lm_solo_nolds;

      /* the binary at argv[0], as a SIGHUP under the master runs it */
      static void lm_solo_path(void) {
        const char *bin = lm_argv0;
        char path[4096];
        if (!strchr(bin, '/')) {
      #if defined(__APPLE__)
          uint32_t len = sizeof path;
          if (_NSGetExecutablePath(path, &len) == 0) bin = path;
      #else
          ssize_t l = readlink("/proc/self/exe", path, sizeof path - 1);
          if (l > 0) { path[l] = 0; bin = path; }
      #endif
        }
        snprintf(lm_solo_bin, sizeof lm_solo_bin, "%s", bin);
      }
      /* The environment the program runs again in: the listening socket, the
         old generation, the mode. Copied when made ahead for a crash. */
      static char **lm_solo_env(int mode, pid_t old) {
      #if defined(__APPLE__)
        char **env = *_NSGetEnviron();
      #else
        extern char **environ;
        char **env = environ;
      #endif
        size_t n = 0;
        while (env[n]) n++;
        char **out = calloc(n + 8, sizeof *out);
        if (!out) return NULL;
        size_t k = 0;
        static const char *drop[] = { "RUSP_LISTEN_FD=", "RUSP_OLD_PIDS=", "RUSP_LM_FROM=", "RUSP_LM_NOSOLO=", "RUSP_LM_WATCHDOG=" };
        for (size_t i = 0; i < n; i++) {
          int skip = 0;
          for (size_t d = 0; d < sizeof drop / sizeof drop[0]; d++) if (strncmp(env[i], drop[d], strlen(drop[d])) == 0) skip = 1;
          if (!skip) out[k++] = mode == SOLO_CRASH ? strdup(env[i]) : env[i];
        }
        char v[64];
        if (lm_solo_lfd >= 0) { snprintf(v, sizeof v, "RUSP_LISTEN_FD=%d", lm_solo_lfd); out[k++] = strdup(v); }
        if (old > 0) { snprintf(v, sizeof v, "RUSP_OLD_PIDS=%d", (int)old); out[k++] = strdup(v); }
        if (mode == SOLO_GROW) out[k++] = "RUSP_LM_FROM=grow";
        else if (mode == SOLO_IDLE) out[k++] = "RUSP_LM_FROM=idle";
        else if (mode == SOLO_CRASH) out[k++] = lm_solo_crash_var;
        else if (mode == SOLO_LEAN) out[k++] = "RUSP_LM_FROM=lean";
        else if (mode == SOLO_KILLED) out[k++] = "RUSP_LM_FROM=killed";
        else if (mode == SOLO_JOBS) out[k++] = "RUSP_LM_FROM=jobs";
        /* (solo again: the watchdog goes on watching this process) */
        if ((mode == SOLO_RELOAD || mode == SOLO_FRESH) && lm_wd_fd >= 0) { snprintf(v, sizeof v, "RUSP_LM_WATCHDOG=%d", lm_wd_fd); out[k++] = strdup(v); }
        /* (one malloc magazine for the master and every process it forks: lm_one_magazine) */
      #if defined(__APPLE__)
        if (!getenv("MallocMaxMagazines")) out[k++] = "MallocMaxMagazines=1";
      #endif
        out[k] = NULL;
        return out;
      }
      /* Runs the program again (does not return unless the exec fails). */
      static int lm_solo_exec(char **env) {
        struct itimerval z; memset(&z, 0, sizeof z); setitimer(ITIMER_REAL, &z, NULL);
        /* (a signal pending now would end the new program before its handlers are in) */
        struct sigaction ign, dfl; memset(&ign, 0, sizeof ign); memset(&dfl, 0, sizeof dfl);
        ign.sa_handler = SIG_IGN; dfl.sa_handler = SIG_DFL;
        sigaction(SIGALRM, &ign, NULL); sigaction(SIGALRM, &dfl, NULL);
        for (int i = 0; i < LM_SOLO_NSIGS; i++) { sigaction(lm_solo_sigs[i], &ign, NULL); sigaction(lm_solo_sigs[i], &dfl, NULL); }
        int fl = fcntl(lm_solo_lfd, F_GETFD);
        if (fl >= 0) fcntl(lm_solo_lfd, F_SETFD, fl & ~FD_CLOEXEC);
        int again = 0; /* (the program solo again: the watchdog stays) */
        for (char **e = env; *e; e++) if (strncmp(*e, "RUSP_LM_WATCHDOG=", 17) == 0) again = 1;
        if (!again) lm_watchdog_quit();
        /* TERM, INT and HUP stay blocked across it: the new program's handlers take them */
        sigset_t held; sigemptyset(&held);
        sigaddset(&held, SIGTERM); sigaddset(&held, SIGINT); sigaddset(&held, SIGHUP);
        sigprocmask(SIG_SETMASK, &held, NULL);
        execve(lm_solo_bin, lm_argv, env);
        return errno;
      }
      /* ---- a killed master's successor ----
         A master killed without a word (SIGKILL, the OOM killer) leaves its
         workers serving on the listening socket, unsupervised; each notices
         within a second (EventLoop#tick) and drains. The first of them to
         notice (the claim, in the shared region every process of the tree
         maps) runs the program again on the same socket, as a solo
         process's watchdog does, so the kernel's queue of connections is
         taken up by a new server while the old workers finish what they
         hold: no process waits for this beside the server. Its pid, or 0
         (another worker took it, or no lean master). */
      intptr_t rusp_lm_successor(intptr_t lfd) {
        if (lfd < 0 || !lm_argv || !rusp_lm_iv_claim(LK_SUCCESSOR, 0, 1)) return 0;
        lm_solo_lfd = (int)lfd;
        lm_wd_fd = -1;
        lm_solo_path();
        char **env = lm_solo_env(SOLO_KILLED, 0);
        if (!env) return 0;
        sigset_t none; sigemptyset(&none);
      #if defined(__APPLE__)
        /* (only 0, 1, 2 and the listening socket pass: not the connections
           this worker holds, whose clients would wait on the new process) */
        posix_spawnattr_t at; posix_spawn_file_actions_t fa;
        posix_spawnattr_init(&at); posix_spawn_file_actions_init(&fa);
        sigset_t all; sigfillset(&all);
        posix_spawnattr_setsigmask(&at, &none);
        posix_spawnattr_setsigdefault(&at, &all);
        posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);
        for (int fd = 0; fd <= 2; fd++) posix_spawn_file_actions_addinherit_np(&fa, fd);
        posix_spawn_file_actions_addinherit_np(&fa, (int)lfd);
        pid_t p = 0;
        int e = posix_spawn(&p, lm_solo_bin, &fa, &at, lm_argv, env);
        posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&at);
        return e == 0 ? (intptr_t)p : 0;
      #else
        fflush(stderr);
        pid_t p = fork();
        if (p < 0) return 0;
        if (p == 0) {
          for (int i = 1; i < 32; i++) if (i != SIGKILL && i != SIGSTOP) signal(i, SIG_DFL);
          sigprocmask(SIG_SETMASK, &none, NULL);
          int fl = fcntl((int)lfd, F_GETFD);
          if (fl >= 0) fcntl((int)lfd, F_SETFD, fl & ~FD_CLOEXEC);
          DIR *d = opendir("/proc/self/fd");
          if (d) {
            int own = dirfd(d), fds[4096], n = 0;
            struct dirent *de;
            while ((de = readdir(d)) != NULL && n < 4096) {
              int fd = atoi(de->d_name);
              if (de->d_name[0] >= '0' && de->d_name[0] <= '9' && fd > 2 && fd != own && fd != (int)lfd) fds[n++] = fd;
            }
            closedir(d);
            for (int i = 0; i < n; i++) close(fds[i]);
          } else {
            for (int fd = 3; fd < 65536; fd++) if (fd != (int)lfd) close(fd);
          }
          execve(lm_solo_bin, lm_argv, env);
          _exit(127);
        }
        return (intptr_t)p;
      #endif
      }
      static void lm_solo_say(const char *a, int num, const char *b) {
        char m[200]; size_t k = 0;
        for (const char *p = a; *p && k < 150; p++) m[k++] = *p;
        if (num >= 0) {
          char d[12]; int nd = 0;
          do { d[nd++] = (char)('0' + num % 10); num /= 10; } while (num > 0 && nd < 11);
          while (nd > 0) m[k++] = d[--nd];
        }
        for (const char *p = b; *p && k < 198; p++) m[k++] = *p;
        m[k++] = '\\n';
        ssize_t w = write(2, m, k); (void)w;
      }
      /* In a signal handler: async-signal-safe calls only. */
      static void lm_solo_crash(int sig) {
        if (sig == SIGALRM) lm_solo_say("rusp: the event loop has not turned for ", (int)lm_solo_stall_ms, " ms (RUSP_WORKER_STALL_MS); restarting under the master");
        else lm_solo_say("rusp: the server crashed (signal ", sig, "); restarting under the master");
        lm_solo_crash_var[19] = (char)('0' + (sig / 10) % 10);
        lm_solo_crash_var[20] = (char)('0' + sig % 10);
        if (lm_solo_crash_env) lm_solo_exec(lm_solo_crash_env);
        _exit(128 + sig);
      }
      static void lm_solo_fatal(int sig, siginfo_t *si, void *uc) {
        if (sig > 0 && sig < 32) {
          struct sigaction *o = &lm_solo_old[sig];
          int took = 0;
          if ((o->sa_flags & SA_SIGINFO) && o->sa_sigaction) { o->sa_sigaction(sig, si, uc); took = 1; }
          else if (!(o->sa_flags & SA_SIGINFO) && o->sa_handler != SIG_DFL && o->sa_handler != SIG_IGN) { o->sa_handler(sig); took = 1; }
          if (took) {
            /* the runtime's own handler returned: a fault it dealt with, unless
               it gave the signal up (its default action back, or raised again) */
            struct sigaction now; sigaction(sig, NULL, &now);
            sigset_t p; sigpending(&p);
            if (now.sa_handler != SIG_DFL && !sigismember(&p, sig)) return;
          }
        }
        lm_solo_crash(sig);
      }
      static void lm_solo_alarm(int sig) { lm_solo_crash(sig); }
      static void lm_solo_disarm(void) {
        struct itimerval z; memset(&z, 0, sizeof z); setitimer(ITIMER_REAL, &z, NULL);
        lm_solo_alarm_on = 0;
        lm_solo_stall_ms = 0;
        signal(SIGALRM, SIG_DFL);
        for (int i = 0; i < LM_SOLO_NSIGS; i++) sigaction(lm_solo_sigs[i], &lm_solo_old[lm_solo_sigs[i]], NULL);
      }
      static void lm_solo_handlers(void) {
        struct sigaction sa; memset(&sa, 0, sizeof sa); sigemptyset(&sa.sa_mask);
        sa.sa_sigaction = lm_solo_fatal; sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
        for (int i = 0; i < LM_SOLO_NSIGS; i++) sigaction(lm_solo_sigs[i], &sa, NULL);
        struct sigaction al; memset(&al, 0, sizeof al); sigemptyset(&al.sa_mask);
        al.sa_handler = lm_solo_alarm; al.sa_flags = SA_RESTART;
        sigaction(SIGALRM, &al, NULL);
      }

      /* ---- solo's watchdog ----
         What no signal handler can catch -- a SIGKILL, the kernel's OOM
         kill -- leaves a solo process nothing to restart it. So it is
         watched from outside, by a process forked at the first quiet moment
         after the first answers (off the way to them) and exec'd at once,
         whose constructor only waits, in C, before the runtime starts: its
         resident
         set is the few pages it touches. It holds the other end of a
         socket the server keeps across its execs, and the listening
         socket; a 'Q' means the server stops (or hands over to the master,
         which supervises from then on) and the watchdog exits; an end of
         file means the server died without a word, and the watchdog runs
         the program again in its own process, solo, on the same socket --
         the kernel queued the connections meanwhile -- and the new server
         forks a watchdog of its own. */
      #if defined(__APPLE__) && defined(__aarch64__)
      /* ---- the watchdog's shed (macOS arm64) ----
         An exec'd process has paid for the system's libraries by the time
         a constructor runs: malloc's zones and metadata, the libraries'
         written data, dyld's own state -- about 1.1 MB of footprint, all of
         it for code the watchdog never runs again. It needs a stack, its
         plan (the program's path, argv, the environment it runs the
         program in, the line it writes) and four system calls. So it makes
         the plan in a mapping of its own, gives every other written region
         back (mach_vm_deallocate, as the kernel's trap: no library state is
         read after the first region goes), and waits with system calls that
         touch nothing but the stack and the plan: ~0.2 MB. The kernel's
         deferred-reclaim ring stays (the kernel kills a process that
         unmaps it); so do the stack, the code and clean mappings. What
         reads a process's images (vmmap, sample, footprint's categories)
         cannot read the watchdog's any more; its footprint, which the
         kernel keeps, it still reports. RUSP_WATCHDOG_SHED=0 keeps the
         libraries (the plain wait below). */
      #include <mach/mach.h>
      #include <mach/mach_vm.h>
      #include <sys/syscall.h>
      #ifndef VM_MEMORY_VM_RECLAIM
      #define VM_MEMORY_VM_RECLAIM 22
      #endif
      /* a system call, or with a negative number a Mach trap: the result, -errno on an error */
      static inline __attribute__((always_inline)) long lm_sys3(long num, long a, long b, long c) {
        register long x0 __asm__("x0") = a, x1 __asm__("x1") = b, x2 __asm__("x2") = c, x16 __asm__("x16") = num;
        __asm__ volatile("svc #0x80\\n\\tb.cc 1f\\n\\tneg x0, x0\\n1:"
                         : "+r"(x0), "+r"(x1), "+r"(x2)
                         : "r"(x16)
                         : "memory", "cc", "x3", "x4", "x5", "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x17");
        return x0;
      }
      static size_t lm_wd_len(const char *s) { size_t n = 0; while (s[n]) n++; return n; }
      static char *lm_wd_put(char **at, const char *s) {
        char *d = *at; size_t n = lm_wd_len(s) + 1;
        memcpy(d, s, n); *at = d + n;
        return d;
      }
      /* Never returns once it has shed; returns (nothing shed) if it cannot plan. */
      __attribute__((noinline, no_stack_protector)) static void lm_wd_shed(int fd, int lfd, pid_t server) {
        lm_solo_lfd = lfd;
        lm_wd_fd = -1;
        lm_solo_path();
        char **env = lm_solo_env(SOLO_KILLED, 0);
        if (!env) return;
        int fl = fcntl(lfd, F_GETFD);
        if (fl >= 0) fcntl(lfd, F_SETFD, fl & ~FD_CLOEXEC);
        char say[256];
        snprintf(say, sizeof say, "rusp: the solo process (pid %d) was killed; its watchdog runs the program again on the same socket\\n", (int)server);
        size_t na = 0, ne = 0, bytes = 0;
        while (lm_argv[na]) bytes += lm_wd_len(lm_argv[na++]) + 1;
        while (env[ne]) bytes += lm_wd_len(env[ne++]) + 1;
        bytes += (na + ne + 2) * sizeof(char *) + lm_wd_len(lm_solo_bin) + 1 + lm_wd_len(say) + 1;
        enum { NDROP = 4096 }; /* (address space: only the pages written are paid for) */
        size_t off = (bytes + 15) & ~(size_t)15;
        size_t size = (off + NDROP * 2 * sizeof(uint64_t) + 16383) & ~(size_t)16383;
        char *plan = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (plan == MAP_FAILED) return;
        char **pargv = (char **)plan, **penv = pargv + na + 1;
        char *s = (char *)(penv + ne + 1);
        for (size_t i = 0; i < na; i++) pargv[i] = lm_wd_put(&s, lm_argv[i]);
        pargv[na] = NULL;
        for (size_t i = 0; i < ne; i++) penv[i] = lm_wd_put(&s, env[i]);
        penv[ne] = NULL;
        const char *bin = lm_wd_put(&s, lm_solo_bin);
        const char *line = lm_wd_put(&s, say);
        long line_len = (long)lm_wd_len(line);
        uint64_t *drop = (uint64_t *)(plan + off);
        int nd = 0;
        /* what goes: every region written to that may be written to, but
           the stack, the plan and the reclaim ring; neighbours merged */
        mach_port_t task = mach_task_self();
        volatile char here = 0;
        uintptr_t sp = (uintptr_t)&here;
        mach_vm_address_t a = 0;
        natural_t depth = 0;
        for (;;) {
          mach_vm_size_t sz = 0;
          vm_region_submap_info_data_64_t info;
          mach_msg_type_number_t cnt = VM_REGION_SUBMAP_INFO_COUNT_64;
          if (mach_vm_region_recurse(task, &a, &sz, &depth, (vm_region_recurse_info_t)&info, &cnt) != KERN_SUCCESS) break;
          if (info.is_submap) { depth++; continue; }
          int keep = (sp >= a && sp < a + sz) || ((uintptr_t)plan < a + sz && (uintptr_t)plan + size > a) ||
                     info.user_tag == VM_MEMORY_VM_RECLAIM || (info.protection & VM_PROT_EXECUTE) ||
                     !(info.max_protection & VM_PROT_WRITE) || (info.pages_dirtied == 0 && info.pages_swapped_out == 0);
          if (!keep) {
            if (nd > 0 && drop[2 * nd - 2] + drop[2 * nd - 1] == a) drop[2 * nd - 1] += sz;
            else if (nd < NDROP) { drop[2 * nd] = a; drop[2 * nd + 1] = sz; nd++; }
          }
          a += sz;
        }
        /* from here: no library code (its data is going), no global */
        for (int i = 0; i < nd; i++) lm_sys3(-12 /* _kernelrpc_mach_vm_deallocate_trap */, (long)task, (long)drop[2 * i], (long)drop[2 * i + 1]);
        for (;;) {
          char b = 0;
          union { struct cmsghdr h; char buf[CMSG_SPACE(sizeof(int))]; } cm;
          struct iovec io;
          io.iov_base = &b; io.iov_len = 1;
          struct msghdr mh;
          mh.msg_name = NULL; mh.msg_namelen = 0; mh.msg_iov = &io; mh.msg_iovlen = 1;
          mh.msg_control = cm.buf; mh.msg_controllen = sizeof cm.buf; mh.msg_flags = 0;
          long n = lm_sys3(SYS_recvmsg, fd, (long)&mh, 0);
          if (n == -EINTR) continue;
          if (n < 0) lm_sys3(SYS_exit, 1, 0, 0);
          if (n == 0) break;
          if (mh.msg_controllen >= CMSG_LEN(sizeof(int)) && cm.h.cmsg_level == SOL_SOCKET && cm.h.cmsg_type == SCM_RIGHTS) {
            int got = *(int *)CMSG_DATA(&cm.h);
            /* (a new listening socket takes the old one's number, the one the plan names) */
            if (got != lfd) { lm_sys3(SYS_dup2, got, lfd, 0); lm_sys3(SYS_close, got, 0, 0); }
          }
          if (b == 'Q') lm_sys3(SYS_exit, 0, 0, 0);
        }
        lm_sys3(SYS_write, 2, (long)line, line_len);
        lm_sys3(SYS_close, fd, 0, 0);
        /* TERM, INT and HUP stay blocked across the exec, as lm_solo_exec has them */
        unsigned int held = (1u << (SIGTERM - 1)) | (1u << (SIGINT - 1)) | (1u << (SIGHUP - 1));
        lm_sys3(SYS_sigprocmask, SIG_SETMASK, (long)&held, 0);
        lm_sys3(SYS_execve, (long)bin, (long)pargv, (long)penv);
        lm_sys3(SYS_exit, 1, 0, 0);
        for (;;) {}
      }
      #endif
      static void lm_watchdog(int fd, int lfd, int shed) {
        signal(SIGHUP, SIG_IGN); /* (a reload is the server's) */
        signal(SIGPIPE, SIG_IGN);
        pid_t server = getppid();
      #if defined(__APPLE__) && defined(__aarch64__)
        const char *no = getenv("RUSP_WATCHDOG_SHED");
        if (shed && lfd >= 0 && !(no && strcmp(no, "0") == 0)) lm_wd_shed(fd, lfd, server);
      #else
        (void)shed;
      #endif
        for (;;) {
          char b = 0;
          char cbuf[CMSG_SPACE(sizeof(int))];
          struct iovec io = { &b, 1 };
          struct msghdr mh; memset(&mh, 0, sizeof mh);
          mh.msg_iov = &io; mh.msg_iovlen = 1; mh.msg_control = cbuf; mh.msg_controllen = sizeof cbuf;
          ssize_t n = recvmsg(fd, &mh, 0);
          if (n < 0) { if (errno == EINTR) continue; _exit(1); }
          if (n == 0) break;
          for (struct cmsghdr *c = CMSG_FIRSTHDR(&mh); c; c = CMSG_NXTHDR(&mh, c)) {
            if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) continue;
            int got; memcpy(&got, CMSG_DATA(c), sizeof got);
            if (lfd >= 0 && lfd != got) close(lfd);
            lfd = got;
          }
          if (b == 'Q') _exit(0);
        }
        if (lfd < 0) _exit(0);
        lm_solo_say("rusp: the solo process (pid ", (int)server, ") was killed; its watchdog runs the program again on the same socket");
        lm_solo_lfd = lfd;
        lm_wd_fd = -1;
        close(fd);
        lm_solo_path();
        char **env = lm_solo_env(SOLO_KILLED, 0);
        if (env) lm_solo_exec(env);
        _exit(1);
      }
      /* The server's side, after its first pass: the watchdog forked, with
         the listening socket and nothing else (maxfd: above every descriptor
         the server holds). Not again once it has one (a SIGHUP keeps it). */
      intptr_t rusp_lm_watchdog_start(intptr_t lfd, intptr_t maxfd) {
        if (lm_wd_fd >= 0) return 0;
        int ws[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, ws) != 0) return -1;
        for (int k = 0; k < 2; k++) { int hi = fcntl(ws[k], F_DUPFD, 200); if (hi >= 0) { close(ws[k]); ws[k] = hi; } }
        fcntl(ws[0], F_SETFD, 0); /* (the server's end stays across its own execs) */
        fflush(stderr);
        pid_t wd = fork();
        if (wd < 0) { close(ws[0]); close(ws[1]); return -1; }
        if (wd == 0) {
          struct itimerval z; memset(&z, 0, sizeof z); setitimer(ITIMER_REAL, &z, NULL);
          int sigs[] = { SIGTERM, SIGINT, SIGALRM, SIGCHLD, SIGUSR1, SIGUSR2, SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGSYS, SIGTRAP };
          for (size_t i = 0; i < sizeof sigs / sizeof sigs[0]; i++) signal(sigs[i], SIG_DFL);
          sigset_t none; sigemptyset(&none); sigprocmask(SIG_SETMASK, &none, NULL);
          for (int fd = 3; fd <= (int)maxfd + 2; fd++) if (fd != (int)lfd && fd != ws[1]) close(fd);
          for (int fd = 200; fd < 216; fd++) if (fd != ws[1] && fd != (int)lfd) close(fd);
          close(ws[0]);
          /* exec'd at once: a fresh image (no copied page tables, no
             copy-on-write share of the server's heap) whose constructor runs
             lm_watchdog before the runtime starts (rusp_lm_start) */
          char v[64];
          snprintf(v, sizeof v, "%d:%d", ws[1], (int)lfd);
          setenv("RUSP_LM_WATCHDOG_RUN", v, 1);
          lm_solo_path();
          execv(lm_solo_bin, lm_argv);
          lm_watchdog(ws[1], (int)lfd, 0); /* (the exec failed: wait here, a larger process) */
        }
        close(ws[1]);
        lm_wd_fd = ws[0];
        return wd;
      }
      /* The watchdog's job ends (a stop, or the master from now on); async-signal-safe. */
      static void lm_watchdog_quit(void) {
        if (lm_wd_fd < 0) return;
        char q = 'Q';
        ssize_t w = write(lm_wd_fd, &q, 1); (void)w;
        close(lm_wd_fd);
        lm_wd_fd = -1;
      }
      intptr_t rusp_lm_watchdog_quit(void) { lm_watchdog_quit(); return 0; }

      /* ---- the program's side of solo ---- */
      intptr_t rusp_lm_solo_arm(intptr_t lfd, intptr_t stall_ms, intptr_t log_level, intptr_t log_json) {
        lm_log_level = log_level;
        lm_log_json = log_json;
        lm_solo_lfd = (int)lfd;
        lm_solo_stall_ms = stall_ms;
        lm_solo_path();
        lm_solo_crash_env = lm_solo_env(SOLO_CRASH, 0);
        /* a stack for the handler of a stack overflow's SIGSEGV, unless the runtime has one */
        stack_t cur;
        if (sigaltstack(NULL, &cur) == 0 && (cur.ss_flags & SS_DISABLE)) {
          size_t sz = 64 * 1024;
          void *st = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
          if (st != MAP_FAILED) { stack_t ns; ns.ss_sp = st; ns.ss_size = sz; ns.ss_flags = 0; sigaltstack(&ns, NULL); }
        }
        for (int i = 0; i < LM_SOLO_NSIGS; i++) sigaction(lm_solo_sigs[i], NULL, &lm_solo_old[lm_solo_sigs[i]]);
        lm_solo_handlers();
        return 0;
      }
      /* Each tick of the event loop: the stall watchdog stays armed while it
         turns (re-armed once a second at most) and is off while it idles. */
      intptr_t rusp_lm_solo_beat(intptr_t idle) {
        if (lm_solo_stall_ms <= 0) return 0;
        if (idle) {
          if (lm_solo_alarm_on) { struct itimerval z; memset(&z, 0, sizeof z); setitimer(ITIMER_REAL, &z, NULL); lm_solo_alarm_on = 0; }
          return 0;
        }
        intptr_t now = rusp_now_ms();
        if (lm_solo_alarm_on && now - lm_solo_armed_at < 1000) return 0;
        struct itimerval t; memset(&t, 0, sizeof t);
        t.it_value.tv_sec = (time_t)(lm_solo_stall_ms / 1000);
        t.it_value.tv_usec = (suseconds_t)((lm_solo_stall_ms % 1000) * 1000);
        setitimer(ITIMER_REAL, &t, NULL);
        lm_solo_alarm_on = 1;
        lm_solo_armed_at = now;
        return 0;
      }
      /* The program again in this process, without a fork (the master alone,
         a fresh solo process, the master after a crash): errno if it failed. */
      intptr_t rusp_lm_solo_exec(intptr_t mode) {
        if (!lm_solo_bin[0]) lm_solo_path();
        char **env = lm_solo_env((int)mode, 0);
        if (!env) return ENOMEM;
        int e = lm_solo_exec(env);
        sigset_t none; sigemptyset(&none); sigprocmask(SIG_SETMASK, &none, NULL);
        if (lm_solo_crash_env) lm_solo_handlers();
        return e;
      }
      /* A fork keeps serving what this process holds, as the old generation,
         while this process runs the program again on the same socket. 0: in
         the fork; in this process only if the exec failed (-errno; the fork
         has exited untouched and solo goes on). */
      intptr_t rusp_lm_solo_handover(intptr_t mode) {
        int pp[2];
        if (pipe(pp) != 0) return -errno;
        fcntl(pp[0], F_SETFD, FD_CLOEXEC);
        fcntl(pp[1], F_SETFD, FD_CLOEXEC);
        fflush(stderr);
        pid_t k = fork();
        if (k < 0) { int e = errno; close(pp[0]); close(pp[1]); return -e; }
        if (k == 0) {
          close(pp[1]);
          lm_solo_disarm();
          if (lm_wd_fd >= 0) { close(lm_wd_fd); lm_wd_fd = -1; } /* (the old generation is not watched) */
          /* on once the exec has closed the other end; a byte: it failed */
          char b; ssize_t r;
          while ((r = read(pp[0], &b, 1)) < 0 && errno == EINTR) {}
          close(pp[0]);
          if (r == 1) _exit(0);
          return 0;
        }
        close(pp[0]);
        char **env = lm_solo_env((int)mode, k);
        int e = env ? lm_solo_exec(env) : ENOMEM;
        char x = 'X';
        ssize_t w = write(pp[1], &x, 1); (void)w;
        close(pp[1]);
        int st;
        while (waitpid(k, &st, 0) < 0 && errno == EINTR) {}
        sigset_t none; sigemptyset(&none); sigprocmask(SIG_SETMASK, &none, NULL);
        lm_solo_handlers();
        return -(intptr_t)e;
      }
      /* The old generation a solo process was started over (RUSP_OLD_PIDS):
         asked to drain (it already does), and reaped once it has. */
      intptr_t rusp_lm_solo_old(intptr_t pid) {
        if (pid <= 0 || lm_solo_nolds >= 16) return 0;
        lm_solo_olds[lm_solo_nolds++] = (pid_t)pid;
        kill((pid_t)pid, SIGTERM);
        return 1;
      }
      intptr_t rusp_lm_solo_reap(void) {
        for (int i = 0; i < lm_solo_nolds; ) {
          if (waitpid(lm_solo_olds[i], NULL, WNOHANG) != 0) lm_solo_olds[i] = lm_solo_olds[--lm_solo_nolds];
          else i++;
        }
        return lm_solo_nolds;
      }
      /* A stop: the old generation still draining is waited for (it holds
         the listening socket), within grace_ms, then killed. */
      intptr_t rusp_lm_solo_wait_olds(intptr_t grace_ms) {
        intptr_t until = rusp_now_ms() + grace_ms;
        while (rusp_lm_solo_reap() > 0) {
          if (rusp_now_ms() >= until) {
            for (int i = 0; i < lm_solo_nolds; i++) { kill(lm_solo_olds[i], SIGKILL); waitpid(lm_solo_olds[i], NULL, 0); }
            lm_solo_nolds = 0;
            break;
          }
          usleep(10000);
        }
        return 0;
      }
      /* A solo process's own lines, as the master writes its: the first line
         Logging writes loads the time zone's file (~0.85 M instructions). */
      intptr_t rusp_lm_log(intptr_t lvl, const char *msg) { lm_log(lvl, msg); return 0; }
      /* the first child of a master that starts alone (a solo process went quiet): it hands off and stops */
      intptr_t rusp_lm_idle(void) { return lm_idle_start; }

      /* ---- the hand-off from the first child ---- */
      static int lm_receive(pid_t c0) {
        intptr_t nfds = -1, got = 0;
        int *fds = NULL;
        for (;;) {
          struct pollfd p = { lm_ctl, POLLIN, 0 };
          int r = poll(&p, 1, 200);
          if (r < 0 && errno != EINTR) return -1;
          if (lm_sig_stop) { kill(c0, SIGTERM); lm_sig_stop = 0; lm_stop_passed = 1; }
          int st;
          /* (what it sent is read first: a first child that hands off and
             stops at once -- a master that starts alone -- may be gone by now) */
          if (r <= 0 && waitpid(c0, &st, WNOHANG) == c0) lm_mirror(st);
          if (r <= 0) continue;
          char byte = 0;
          char cbuf[CMSG_SPACE(sizeof(int) * 32)];
          struct iovec io = { &byte, 1 };
          struct msghdr mh; memset(&mh, 0, sizeof mh);
          mh.msg_iov = &io; mh.msg_iovlen = 1; mh.msg_control = cbuf; mh.msg_controllen = sizeof cbuf;
          ssize_t n = recvmsg(lm_ctl, &mh, 0);
          if (n == 0) { while (waitpid(c0, &st, 0) < 0 && errno == EINTR) {} lm_mirror(st); }
          if (n < 0) { if (errno == EINTR) continue; return -1; }
          if (byte == 'F') lm_rerun(c0);
          if (nfds < 0) {
            nfds = rusp_lm_nfds();
            fds = calloc((size_t)(nfds > 0 ? nfds : 1), sizeof(int));
            intptr_t hi = 2;
            for (intptr_t i = 0; i < nfds; i++) if (rusp_lm_fd_at(i) > hi) hi = rusp_lm_fd_at(i);
            struct rlimit rl;
            if (getrlimit(RLIMIT_NOFILE, &rl) == 0 && rl.rlim_cur < (rlim_t)(hi + nfds + 64)) {
              rl.rlim_cur = (rlim_t)(hi + nfds + 64);
              if (rl.rlim_max != RLIM_INFINITY && rl.rlim_cur > rl.rlim_max) rl.rlim_cur = rl.rlim_max;
              setrlimit(RLIMIT_NOFILE, &rl);
            }
            if (lm_ctl <= hi) { /* (out of the way of the numbers it takes) */
              int moved = fcntl(lm_ctl, F_DUPFD, (int)(hi + 1));
              if (moved >= 0) { close(lm_ctl); lm_ctl = moved; }
            }
            for (intptr_t i = 0; i < nfds; i++) fds[i] = -1;
          }
          for (struct cmsghdr *c = CMSG_FIRSTHDR(&mh); c; c = CMSG_NXTHDR(&mh, c)) {
            if (c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) continue;
            int k = (int)((c->cmsg_len - CMSG_LEN(0)) / sizeof(int));
            int *in = (int *)CMSG_DATA(c);
            for (int i = 0; i < k; i++) {
              if (got < nfds) {
                /* most arrive under the number they had (both ends of this socket
                   sit high, so the numbers below are taken in the same order) */
                if (in[i] == (int)rusp_lm_fd_at(got)) { fds[got++] = in[i]; continue; }
                int hi = fcntl(in[i], F_DUPFD, lm_ctl + 1);
                close(in[i]);
                fds[got++] = hi;
              } else close(in[i]);
            }
          }
          if (byte == 'R') break;
        }
        for (intptr_t i = 0; i < nfds && i < got; i++) {
          int want = (int)rusp_lm_fd_at(i);
          if (fds[i] < 0) continue;
          if (fds[i] == want) { fcntl(want, F_SETFD, (int)rusp_lm_fd_flags(i)); continue; }
          if (dup2(fds[i], want) == want) fcntl(want, F_SETFD, (int)rusp_lm_fd_flags(i));
          close(fds[i]);
        }
        free(fds);
        return 0;
      }

      static void lm_master(void) {
        char m[600];
        lm_signals();
        if (lm_receive(lm_c0_pid) < 0) { kill(lm_c0_pid, SIGKILL); _exit(1); }
        if (lm_stop_passed) lm_sig_stop = 1;
        rusp_lm_env_apply();
        lm_c0_went = rusp_lm_iv(LK_C0_GONE) != 0;
        rusp_lm_handoff_drop(); /* (read once: the hand-off's descriptors and environment) */
        lm_n_workers = rusp_lm_iv(LK_WORKERS); lm_min_workers = rusp_lm_iv(LK_MIN_WORKERS); lm_shut_grace = rusp_lm_iv(LK_SHUT_GRACE);
        lm_port = rusp_lm_iv(LK_PORT); lm_lfd = rusp_lm_iv(LK_LFD); lm_wake_r = rusp_lm_iv(LK_WAKE_R); lm_wake_w = (int)rusp_lm_iv(LK_WAKE_W);
        lm_hub = rusp_lm_iv(LK_HUB); lm_hubw = rusp_lm_iv(LK_HUB_WORKERS); lm_el = rusp_lm_iv(LK_EL); lm_elw = rusp_lm_iv(LK_EL_WORKERS);
        lm_el_pinned = rusp_lm_iv(LK_EL_PINNED); lm_svb = rusp_lm_iv(LK_SV); lm_on_demand = rusp_lm_iv(LK_ON_DEMAND); lm_eager = rusp_lm_iv(LK_EAGER);
        lm_log_level = rusp_lm_iv(LK_LOG_LEVEL); lm_log_json = rusp_lm_iv(LK_LOG_JSON); lm_verbose = rusp_lm_iv(LK_VERBOSE);
        lm_ws_workers_cfg = rusp_lm_iv(LK_WS_WORKERS); lm_ws_full = rusp_lm_iv(LK_WS_FULL); lm_http_full = rusp_lm_iv(LK_HTTP_FULL);
        lm_spread_at = rusp_lm_iv(LK_SPREAD_AT); lm_stuck_ms = rusp_lm_iv(LK_STUCK_MS);
        lm_presence = rusp_lm_iv(LK_PRESENCE);
        lm_db_setup = rusp_lm_iv(LK_DB_SETUP); lm_ckpt = rusp_lm_iv(LK_CKPT); lm_ckpt_ms = rusp_lm_iv(LK_CKPT_MS);
        lm_jobs = rusp_lm_iv(LK_JOBS); lm_jobs_lazy = rusp_lm_iv(LK_JOBS_LAZY); lm_jobs_listening = rusp_lm_iv(LK_JOBS_LISTENING);
        lm_jobs_wait_status = rusp_lm_iv(LK_JOBS_WAITING);
        snprintf(lm_wal, sizeof lm_wal, "%s", rusp_lm_sv(LS_WAL));
        if (lm_spread_at < 1) lm_spread_at = 1;
        snprintf(lm_status_path, sizeof lm_status_path, "%s", rusp_lm_sv(LS_STATUS));
        lm_file_at = rusp_now_ms() + LM_FILE_AFTER_MS;
        lm_eager_boot = lm_eager;
        rusp_sv_sigchld(lm_wake_w); /* (a child's death wakes the loop) */
        rusp_sv_init(lm_svb, rusp_lm_iv(LK_STALL_MS), 0, rusp_lm_iv(LK_CRASH), rusp_lm_iv(LK_DBST), rusp_lm_iv(LK_RETIRE),
                     rusp_lm_iv(LK_RECYCLE), rusp_lm_iv(LK_POISON), rusp_lm_iv(LK_MEMCAP));
        /* The fixed tree: system (the database step, the checkpointer), jobs, web. */
        intptr_t gs = rusp_sv_g_add("system", 0, -1, -1, -1, -1, 0, 0);
        if (rusp_lm_iv(LK_DB_STEP) != 0) rusp_sv_c_add(gs, "database", SV_STEP, LM_DBSTEP_IDX, SV_TEMPORARY, 10000, 0, -1);
        if (lm_ckpt) rusp_sv_c_add(gs, "checkpointer", lm_ckpt == 2 ? SV_CHECKPOINTER : SV_TASK, LM_CKPT_IDX, SV_PERMANENT, 5000, 0, -1);
        intptr_t gj = rusp_sv_g_add("jobs", 0, -1, -1, -1, -1, 0, 0);
        if (lm_jobs) rusp_sv_c_add(gj, "jobs", SV_JOBS, LM_JOBS_IDX, SV_PERMANENT, lm_shut_grace + 5000, 0, -1);
        intptr_t g = rusp_sv_g_add("web", 0, -1, -1, -1, -1, 0, lm_n_workers);
        for (intptr_t w = 0; w < lm_n_workers; w++) rusp_sv_c_add(g, "", SV_WORKER, w, 0, lm_shut_grace + 2000, 0, -1);
        lm_web = rusp_sv_g_find("web");
        intptr_t first = lm_on_demand ? (lm_min_workers > 1 ? lm_min_workers : 1) : lm_n_workers;
        lm_c0_waiting = 1;
        intptr_t count = rusp_sv_leaves();
        int jobs_decided = 0;
        for (intptr_t k = 0; k < count; k++) {
          intptr_t ci = rusp_sv_leaf(k);
          intptr_t kind = rusp_sv_c_int(ci, SV_F_KIND), idx = rusp_sv_c_int(ci, SV_F_IDX);
          if (!jobs_decided && idx != LM_DBSTEP_IDX) {
            /* (after the database step, which tells whether jobs wait) */
            lm_jobs_started = lm_jobs && (rusp_lm_iv(LK_JOBS_AT_BOOT) || lm_jobs_waiting);
            jobs_decided = 1;
          }
          if (kind == SV_WORKER && idx >= first) continue;
          if (kind == SV_JOBS && !lm_jobs_started) continue;
          if (kind == SV_STEP) { lm_boot_step(ci); continue; }
          lm_launch(ci);
        }
        if (lm_c0_waiting) {
          if (lm_c0_went) kill(lm_c0_pid, SIGTERM);
          else { char x = 'X'; ssize_t w = write(lm_ctl, &x, 1); (void)w; }
          lm_c0_waiting = 0;
        }
        lm_grown_at = rusp_now_ms();
        lm_publish();
        if (lm_from_mode == SOLO_GROW) lm_log(1, "solo: more load than one worker serves; the master takes over");
        else if (lm_from_mode == SOLO_JOBS) lm_log(1, "solo: a job was queued; the master takes over with the job runner");
        else if (lm_from_mode == SOLO_CRASH) {
          if (lm_from_sig == SIGALRM) snprintf(m, sizeof m, "solo: the event loop stalled; serving under the master from now on");
          else if (lm_from_sig > 0) snprintf(m, sizeof m, "solo: the process crashed (signal %d); serving under the master from now on", lm_from_sig);
          else snprintf(m, sizeof m, "solo: the event loop crashed; serving under the master from now on");
          lm_log(2, m);
        } else if (lm_from_mode == SOLO_IDLE) {
          if (lm_verbose) lm_log(1, "solo: the master alone");
        } else {
          if (rusp_lm_sv(LS_WARN)[0]) lm_log(1, rusp_lm_sv(LS_WARN));
          lm_log(1, rusp_lm_sv(LS_BOOT));
        }
        lm_retire_previous_generation();
        /* (what the boot wrote -- migrations -- waits for the next change or the
           last connection's close: no checkpointer just for the start) */
        if (lm_ckpt == 1 && lm_wal[0]) lm_wal_look(&lm_wal_size, &lm_wal_mtime);
        /* Until every child has stopped after SIGTERM/SIGINT. */
        for (;;) {
          if (lm_sig_stop) lm_stopping = 1;
          if (lm_stopping && lm_nkids == 0) break;
          if (lm_sig_reload && !lm_stopping) lm_reexec();
          if (!lm_jobs_started && lm_jobs && !lm_stopping && lm_jobs_lazy && lm_jobs_asked) {
            /* a lazily started job runner: the first enqueue asks for it */
            lm_jobs_started = 1;
            intptr_t js = rusp_sv_find(LM_JOBS_IDX);
            if (js >= 0 && rusp_sv_c_int(js, SV_F_STATE) == SV_S_IDLE) lm_launch(js);
          }
          if (lm_stopping && !lm_shutdown_on) {
            lm_shutdown_on = 1;
            rusp_sv_shutdown_begin();
            if (lm_ckpt_pid) kill(lm_ckpt_pid, SIGTERM);
          }
          if (lm_shutdown_on) { rusp_sv_shutdown_step(); lm_obey(); }
          if (lm_on_demand && !lm_stopping) { lm_od_wait(); lm_od_tick(); }
          else rusp_sv_sleep(lm_wake_r, 50);
          if (lm_ckpt == 1 && !lm_stopping) lm_checkpoint_tick(rusp_now_ms());
          for (;;) {
            intptr_t pid = rusp_sv_reap();
            if (pid < 0) { lm_nkids = 0; break; }
            if (pid == 0) break;
            rusp_sv_task_release_pid(lm_svb, pid);
            intptr_t idx = lm_kid_take((pid_t)pid);
            if (idx < 0) continue;
            if (idx == LM_CKPT_RUN) { lm_ckpt_pid = 0; continue; } /* (the checkpoints while the WAL grew) */
            if (idx < lm_n_workers && lm_slot_pid[idx] == (pid_t)pid) lm_slot_pid[idx] = 0;
            lm_hub_gone(idx, (pid_t)pid);
            rusp_sv_exit(pid, lm_stopping, lm_db_setup ? 1 : 0);
            lm_obey();
          }
          rusp_sv_tick();
          lm_obey();
          lm_publish();
        }
        if (lm_shutdown_on) rusp_sv_shutdown_step();
        /* A previous generation still draining (a solo process's or a
           reload's) holds the listening socket and its last requests: the
           server has stopped when it has, or a server started next on the
           port shares the socket with a process about to close it. Its
           children, like the workers (the process that forked them is this
           one, run again); within the grace, then killed. */
        intptr_t old_until = rusp_now_ms() + lm_shut_grace + 1000;
        for (int i = 0; i < lm_n_old; i++) {
          /* (signalled only while it is a child not yet reaped: a pid reaped
             earlier may name another process by now) */
          if (waitpid(lm_old_pids[i], NULL, WNOHANG) != 0) continue;
          kill(lm_old_pids[i], SIGTERM);
          for (;;) {
            if (waitpid(lm_old_pids[i], NULL, WNOHANG) != 0) break;
            if (rusp_now_ms() >= old_until) { kill(lm_old_pids[i], SIGKILL); waitpid(lm_old_pids[i], NULL, 0); break; }
            usleep(10000);
          }
        }
        lm_publish();
        if (lm_status_path[0] && lm_file_on) unlink(lm_status_path);
        lm_log(1, "all workers stopped");
        if (lm_db_failed) { lm_log(1, "database setup failed; not starting"); _exit(1); }
        lm_log(1, "shut down cleanly");
        (void)m;
        _exit(0);
      }

      /* One malloc magazine (macOS). The system allocator keeps a magazine
         per CPU, chosen by the CPU the thread runs on: a worker's one
         thread, moved from core to core by the scheduler, touches all
         eight, each with its own regions and metadata -- 0.6 MB of malloc
         pages a hello worker under load, against 0.4 MB with one magazine
         (Malloc Metadata alone: 3.3 -> 1.5 MB over a server of nine
         processes). The allocator reads MallocMaxMagazines once, when the
         process starts, so the master runs the program again with it set
         before it forks anything (a solo process passes it in the
         environment it hands over with: lm_solo_env). An operator's own
         MallocMaxMagazines is kept. */
      static void lm_one_magazine(void) {
      #if defined(__APPLE__)
        if (getenv("MallocMaxMagazines")) return;
        char path[4096];
        uint32_t len = sizeof path;
        if (_NSGetExecutablePath(path, &len) != 0) return;
        setenv("MallocMaxMagazines", "1", 1);
        execv(path, lm_argv);
        unsetenv("MallocMaxMagazines"); /* (the exec failed: on as before) */
      #endif
      }

      /* Before the runtime's own constructors: fork, and stay behind as the master. */
      #if defined(__APPLE__)
      __attribute__((constructor(101))) static void rusp_lm_start(void) {
        int argc = *_NSGetArgc();
        char **argv = *_NSGetArgv();
      #else
      __attribute__((constructor(101))) static void rusp_lm_start(int argc, char **argv, char **envp) {
        (void)envp;
      #endif
        if (argc != 1) return; /* a command (routes, db:..., --check): no server */
        /* a solo server's watchdog (rusp_lm_watchdog_start): only the wait */
        const char *wr = getenv("RUSP_LM_WATCHDOG_RUN");
        if (wr) {
          int cfd = atoi(wr), wlfd = -1;
          const char *colon = strchr(wr, ':');
          if (colon) wlfd = atoi(colon + 1);
          unsetenv("RUSP_LM_WATCHDOG_RUN");
          lm_argv0 = argv[0];
          lm_argv = argv;
          lm_watchdog(cfd, wlfd, 1);
        }
        const char *v = getenv("RUSP_LEAN_MASTER");
        if (v && strcmp(v, "0") == 0) return;
        v = getenv("RUSP_WORKERS");
        if (v && *v && strtoll(v, NULL, 10) <= 0) return;
        v = getenv("RUSP_THREADS");
        if (v && *v && strtoll(v, NULL, 10) != 1) return;
        v = getenv("RUSP_TEXT_RELEASE");
        if (v && strcmp(v, "1") == 0) return;
        v = getenv("RUSP_TELEMETRY");
        if (v && (strcmp(v, "1") == 0 || strcmp(v, "true") == 0)) return;
        lm_argv0 = argv[0];
        lm_argv = argv;
        /* run again by a solo process (lm_solo_env): how, read once */
        v = getenv("RUSP_LM_FROM");
        if (v) {
          if (strcmp(v, "grow") == 0) lm_from_mode = SOLO_GROW;
          else if (strcmp(v, "idle") == 0) lm_from_mode = SOLO_IDLE;
          else if (strncmp(v, "crash:", 6) == 0) { lm_from_mode = SOLO_CRASH; lm_from_sig = atoi(v + 6); }
          else if (strcmp(v, "lean") == 0) lm_from_mode = SOLO_LEAN;
          else if (strcmp(v, "killed") == 0) lm_from_mode = SOLO_KILLED;
          else if (strcmp(v, "jobs") == 0) lm_from_mode = SOLO_JOBS;
          unsetenv("RUSP_LM_FROM");
        }
        lm_idle_start = lm_from_mode == SOLO_IDLE;
      #if RUSP_SOLO_BUILD
        v = getenv("RUSP_SOLO");
        /* (solo again in a killed solo process's watchdog: lm_watchdog) */
        if ((lm_from_mode == 0 || lm_from_mode == SOLO_KILLED) && !(v && strcmp(v, "0") == 0)) {
          /* solo: the program serves here (Supervisor#lean_solo), watched */
          rusp_lm_role_v = R_SOLO;
          rusp_lm_idx_v = 0;
          if (!getenv("SPINEL_WORKERS")) setenv("SPINEL_WORKERS", "1", 1);
          /* (solo again after a SIGHUP: the watchdog goes on watching) */
          const char *w = getenv("RUSP_LM_WATCHDOG");
          if (w) { lm_wd_fd = atoi(w); unsetenv("RUSP_LM_WATCHDOG"); }
          return;
        }
      #endif
        if (lm_from_mode == 0) lm_one_magazine(); /* (run again by a solo process: lm_solo_env passed it) */
        /* 4 GB of address space holds the hub of 64 workers; a larger shared
           mapping makes each fork dearer (64 GB doubled it: 2.0 M instructions
           against 1.1 M). */
        size_t size = (size_t)4 << 30;
      #ifndef MAP_NORESERVE
      #define MAP_NORESERVE 0
      #endif
        void *a = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON | MAP_NORESERVE, -1, 0);
        if (a == MAP_FAILED) { size = (size_t)1 << 30; a = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON | MAP_NORESERVE, -1, 0); }
        if (a == MAP_FAILED) return;
        int sv[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) { munmap(a, size); return; }
        rusp_shm_init(a, (intptr_t)size);
        for (int k = 0; k < 2; k++) { /* high numbers: the first child's own descriptors keep the low ones in order */
          int hi = fcntl(sv[k], F_DUPFD, 200);
          if (hi >= 0) { close(sv[k]); sv[k] = hi; }
        }
        if (sigsetjmp(lm_jb, 0) != 0) return; /* a process the master started: on with the program */
        lm_ctl = sv[1];
        lm_ctl_peer = sv[0];
        /* (before the first child: a TERM that comes while it boots -- its
           listener may be open already -- is a stop passed on to it, not
           the default action on this process; the child resets them) */
        lm_signals();
        { /* (a solo process held these blocked across its exec: lm_solo_exec) */
          sigset_t held; sigemptyset(&held);
          sigaddset(&held, SIGTERM); sigaddset(&held, SIGINT); sigaddset(&held, SIGHUP);
          sigprocmask(SIG_UNBLOCK, &held, NULL);
        }
        lm_c0_pid = lm_fork(R_BOOT, 0);
        if (lm_c0_pid < 0) { close(sv[0]); close(sv[1]); lm_ctl = lm_ctl_peer = -1; rusp_lm_arena = NULL; munmap(a, size); return; }
        close(sv[1]);
        lm_ctl = sv[0];
        lm_ctl_peer = -1;
        lm_master();
      }

      /* ---- the program's side ---- */
      intptr_t rusp_lm_role(void) { return rusp_lm_role_v; }
      intptr_t rusp_lm_idx(void) { return rusp_lm_idx_v; }
      /* The first child, set up: every descriptor it holds goes to the
         master. With a database step to run first it waits for its turn;
         without one it goes on at once, the master's reading of the
         hand-off off the way to the first answer. 1: serve as worker 0;
         0: exit. */
      intptr_t rusp_lm_handoff(void) {
        if (lm_ctl < 0) return 0;
        int wait = rusp_lm_iv(LK_DB_STEP) != 0;
        rusp_lm_iv_set(LK_C0_GONE, wait ? 0 : 1);
        rusp_lm_env_save();
        intptr_t n = rusp_lm_fds_note(lm_ctl);
        intptr_t i = 0;
        do {
          int batch[32]; int k = 0;
          while (i < n && k < 32) batch[k++] = (int)rusp_lm_fd_at(i++);
          char byte = i >= n ? 'R' : 'D';
          char cbuf[CMSG_SPACE(sizeof(int) * 32)];
          struct iovec io = { &byte, 1 };
          struct msghdr mh; memset(&mh, 0, sizeof mh);
          mh.msg_iov = &io; mh.msg_iovlen = 1;
          if (k > 0) {
            mh.msg_control = cbuf; mh.msg_controllen = CMSG_SPACE(sizeof(int) * (size_t)k);
            struct cmsghdr *c = CMSG_FIRSTHDR(&mh);
            c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int) * (size_t)k);
            memcpy(CMSG_DATA(c), batch, sizeof(int) * (size_t)k);
          }
          while (sendmsg(lm_ctl, &mh, 0) < 0) if (errno != EINTR) return 0;
        } while (i < n);
        if (!wait) { close(lm_ctl); lm_ctl = -1; return 1; }
        char go = 0;
        ssize_t r;
        while ((r = read(lm_ctl, &go, 1)) < 0 && errno == EINTR) {}
        close(lm_ctl);
        lm_ctl = -1;
        return r == 1 && go == 'G' ? 1 : 0;
      }
      /* The first child cannot run under this master: the master runs the
         program again without it (lm_rerun) once this process exits. */
      intptr_t rusp_lm_fallback(void) {
        if (lm_ctl < 0) return 0;
        char f = 'F';
        ssize_t w = write(lm_ctl, &f, 1); (void)w;
        return 1;
      }
      #else
      intptr_t rusp_lm_role(void) { return -1; }
      intptr_t rusp_lm_idx(void) { return -1; }
      intptr_t rusp_lm_handoff(void) { return 0; }
      intptr_t rusp_lm_fallback(void) { return 0; }
      intptr_t rusp_lm_solo_arm(intptr_t lfd, intptr_t stall_ms, intptr_t log_level, intptr_t log_json) { (void)lfd; (void)stall_ms; (void)log_level; (void)log_json; return 0; }
      intptr_t rusp_lm_log(intptr_t lvl, const char *msg) { (void)lvl; (void)msg; return 0; }
      intptr_t rusp_lm_solo_beat(intptr_t idle) { (void)idle; return 0; }
      intptr_t rusp_lm_solo_exec(intptr_t mode) { (void)mode; return -1; }
      intptr_t rusp_lm_solo_handover(intptr_t mode) { (void)mode; return -1; }
      intptr_t rusp_lm_solo_old(intptr_t pid) { (void)pid; return 0; }
      intptr_t rusp_lm_solo_reap(void) { return 0; }
      intptr_t rusp_lm_solo_wait_olds(intptr_t grace_ms) { (void)grace_ms; return 0; }
      intptr_t rusp_lm_idle(void) { return 0; }
      intptr_t rusp_lm_watchdog_start(intptr_t lfd, intptr_t maxfd) { (void)lfd; (void)maxfd; return 0; }
      intptr_t rusp_lm_watchdog_quit(void) { return 0; }
      intptr_t rusp_lm_successor(intptr_t lfd) { (void)lfd; return 0; }
      #endif
    C
    ffi_func :rusp_lm_role, [], :long
    ffi_func :rusp_lm_idx, [], :long
    ffi_func :rusp_lm_handoff, [], :long, blocking: true
    ffi_func :rusp_lm_fallback, [], :long
    ffi_func :rusp_lm_solo_arm, [:long, :long, :long, :long], :long
    ffi_func :rusp_lm_log, [:long, :str], :long
    ffi_func :rusp_lm_solo_beat, [:long], :long
    ffi_func :rusp_lm_solo_exec, [:long], :long
    ffi_func :rusp_lm_solo_handover, [:long], :long
    ffi_func :rusp_lm_solo_old, [:long], :long
    ffi_func :rusp_lm_solo_reap, [], :long
    ffi_func :rusp_lm_solo_wait_olds, [:long], :long, blocking: true
    ffi_func :rusp_lm_idle, [], :long
    ffi_func :rusp_lm_watchdog_start, [:long, :long], :long
    ffi_func :rusp_lm_watchdog_quit, [], :long
    ffi_func :rusp_lm_successor, [:long], :long

    BOOT = 0
    WORKER = 1 # a worker, or the job runner (Supervisor::JOBS_IDX)
    DB_STEP = 2 # the database boot step
    CHECKPOINTER = 3 # the SQLite WAL checkpointer
    SOLO = 4 # not forked: the original process serves (solo, the C above)

    # How a solo process hands over (rusp_lm_solo_handover, rusp_lm_solo_exec).
    SOLO_GROW = 1
    SOLO_RELOAD = 2
    SOLO_IDLE = 3
    SOLO_CRASH = 4
    SOLO_FRESH = 5
    SOLO_LEAN = 6
    SOLO_JOBS = 8 # (7, SOLO_KILLED, is the C's alone: a killed solo process's watchdog)

    # The hand-off's numbers (the C enum above).
    K_WORKERS = 0
    K_MIN_WORKERS = 1
    K_THREADS = 2
    K_SHUT_GRACE = 3
    K_STALL_MS = 4
    K_PORT = 5
    K_LFD = 6
    K_WAKE_R = 7
    K_WAKE_W = 8
    K_HUB = 9
    K_HUB_WORKERS = 10
    K_EL = 11
    K_EL_WORKERS = 12
    K_EL_PINNED = 13
    K_EL_STATIC = 14
    K_SV = 15
    K_ON_DEMAND = 16
    K_EAGER = 17
    K_EAGER_RETIRE = 18
    K_LOG_LEVEL = 19
    K_LOG_JSON = 20
    K_VERBOSE = 21
    K_WS_WORKERS = 22
    K_WS_FULL = 23
    K_HTTP_FULL = 24
    K_SPREAD_AT = 25
    K_CRASH = 26
    K_DBST = 27
    K_RETIRE = 28
    K_RECYCLE = 29
    K_POISON = 30
    K_MEMCAP = 31
    # (32 and 33 are free)
    K_STUCK_MS = 34
    K_PRESENCE = 35
    K_DB_SETUP = 36
    K_DB_STEP = 37
    K_CKPT = 38
    K_CKPT_MS = 39
    K_JOBS = 40
    K_JOBS_AT_BOOT = 41
    K_JOBS_LAZY = 42
    K_JOBS_LISTENING = 43
    K_DB_DONE = 44
    K_JOBS_WAITING = 45
    K_C0_GONE = 46
    K_SUCCESSOR = 47 # (rusp_lm_successor's claim)
    K_HUB_RFD = 64 # one per worker
    MAX_WORKERS = 64
    S_STATUS = 0
    S_WARN = 1
    S_BOOT = 2
    S_WAL = 3

    # This process was started by the lean master (BOOT: the first one).
    def self.child?
      LeanMaster.rusp_lm_role >= 0
    end

    #: (Integer, Integer) -> void
    def self.put(k, v)
      Native.rusp_lm_iv_set(k, v)
    end

    #: (Integer) -> Integer
    def self.get(k)
      Native.rusp_lm_iv(k)
    end
  end

  class Supervisor
    private

    # Under the lean master: the first process sets up what this master
    # did before its first fork, hands it over and serves as worker 0; any
    # other takes over that set-up and runs its role. Neither returns.
    def lean_child
      return unless LeanMaster.child?
      n = @cfg.workers
      lean_solo(n) if LeanMaster.rusp_lm_role == LeanMaster::SOLO
      if LeanMaster.rusp_lm_role == LeanMaster::BOOT
        if $rusp_telemetry || @cfg.threads != 1 || n < 1 || n > LeanMaster::MAX_WORKERS
          # (not under this master: it runs the program again with the master in Ruby)
          LeanMaster.rusp_lm_fallback
          exit!(0)
        end
        lean_setup(n)
        exit!(0) if LeanMaster.rusp_lm_handoff != 1
        # (a solo process that went quiet: the master starts alone)
        exit!(Memory::RETIRE_STATUS) if LeanMaster.rusp_lm_idle == 1
        Rusp.jobs_lazy!(true) if Rusp.jobs_lazy? # (its enqueues wake the master, its parent: not itself, which listened)
        Supervisor.child_main(0, @app, @lfd, @cfg)
      end
      lean_adopt(n)
      role = LeanMaster.rusp_lm_role
      if role == LeanMaster::DB_STEP
        # (as Rusp.boot_database_in_child: pending migrations, the job tables)
        code = 0
        begin
          Rusp.boot_database(LeanMaster.get(LeanMaster::K_DB_STEP) == 1)
          code = Rusp::JOBS_WAITING_STATUS if Rusp.jobs_waiting?
        rescue => e
          Rusp.log_error(e, "database setup")
          code = 1
        end
        exit!(code)
      end
      if role == LeanMaster::CHECKPOINTER
        Rusp.install_signal_handlers
        Native.rusp_close(@lfd)
        $rusp_extra_lfds.each { |fd| Native.rusp_close(fd) }
        Rusp.run_checkpointer
        Rusp.child_exiting
        exit!(0)
      end
      Supervisor.child_main(LeanMaster.rusp_lm_idx, @app, @lfd, @cfg)
    end

    # Solo (the C above): an app whose master has nothing to do yet is
    # served by the process it started in, which is its own supervisor
    # until the master's work begins. One that needs the master from the
    # start (a job runner at boot, several workers at once, several loops,
    # telemetry, extra listeners) runs again under it. A database app's
    # setup (pending migrations, the job tables: what worker 0 or the
    # database step does under the master) runs here, before the socket
    # opens, and its WAL checkpoints on the loop's quiet ticks
    # (Rusp.solo_tick). An app whose job runner starts lazily (the
    # framework's own jobs, nothing queued) stays solo until its first
    # enqueue, which hands over to the master with the runner. Does not
    # return.
    #: (Integer) -> void
    def lean_solo(n)
      cfg = @cfg
      on_demand = n > 1 && cfg.min_workers >= 0 && cfg.min_workers <= 1
      ok = cfg.threads == 1 && n >= 1 && n <= LeanMaster::MAX_WORKERS && (n == 1 || on_demand) && !$rusp_telemetry &&
           ($rusp_db_step == 0 || Rusp.jobs_enabled?) && $rusp_extra_lfds.empty? && !RUSP_WEBSOCKETS
      unless ok
        e = LeanMaster.rusp_lm_solo_exec(LeanMaster::SOLO_LEAN)
        Rusp.log("solo: cannot run the program again under the master (#{SupervisionNative.rusp_sv_strerror(e)}); stopping")
        exit!(1)
      end
      # (a job runner from the start -- the app's own job classes, runner
      # hooks, one before a reload -- is the master's: it starts it)
      lean_solo_runner if Rusp.jobs_enabled? && Rusp.jobs_runner_at_boot?
      setup = $rusp_db_setup != 0 ? $rusp_db_setup : $rusp_db_step
      if setup != 0
        queued = false
        begin
          Rusp.boot_database(setup == 1)
          queued = Rusp.jobs_waiting?
        rescue => e
          Rusp.log_error(e, "database setup")
          Rusp.log("database setup failed; not starting")
          exit!(1)
        end
        $rusp_db_setup = 0
        $rusp_db_step = 0
        lean_solo_runner if queued # (jobs queued already: the runner now)
      end
      open_listener
      $rusp_solo = true
      $rusp_solo_workers = n
      $rusp_solo_retire_s = on_demand ? cfg.worker0_idle_s : 0
      $rusp_solo_recycle_kb = cfg.recycle_mb * 1024
      $rusp_solo_recycle_s = cfg.recycle_idle_s
      $rusp_solo_settle = true
      # (a process manager that restarts it -- systemd, which sets
      # INVOCATION_ID, or a container's runtime when it is PID 1 -- needs no
      # watchdog beside it; RUSP_SOLO_WATCHDOG=1/0 decides)
      wd = ENV["RUSP_SOLO_WATCHDOG"].to_s
      managed = !ENV["INVOCATION_ID"].to_s.empty? || Native.rusp_getpid == 1
      $rusp_solo_watch = wd == "1" || (wd != "0" && !managed)
      $rusp_solo_text = ENV["RUSP_TEXT_RELEASE"] != "0"
      $rusp_hub_slot = 0
      $rusp_solo_stall_ms = Supervision.env_i("RUSP_WORKER_STALL_MS", 10_000)
      $rusp_solo_boot_line = Rusp.boot_line(cfg)
      # (its crash handlers, the boot lines and the old generation: after
      # the loop's first pass -- EventLoop#solo_started -- not on the way to
      # the first answer, as under the master)
      $rusp_solo_pending = true
      cfg.workers = 0 # (the event loop of a lone process: no master to watch for)
      begin
        Server.new(@app, @lfd, cfg).run
      rescue => e
        Rusp.log_escape(e, "solo")
        $rusp_exit_status = Memory::CRASH_STATUS
      end
      Rusp.child_exiting
      exit!(0) unless $rusp_solo # the old generation, drained
      unless Rusp.stopping?
        mode = $rusp_retired ? LeanMaster::SOLO_IDLE : $rusp_recycled ? LeanMaster::SOLO_FRESH : LeanMaster::SOLO_CRASH
        Rusp.log("solo: the event loop ended (status #{$rusp_exit_status}); restarting under the master") if mode == LeanMaster::SOLO_CRASH
        e = LeanMaster.rusp_lm_solo_exec(mode)
        Rusp.log("solo: cannot run the program again (#{SupervisionNative.rusp_sv_strerror(e)}); stopping")
        exit!(1)
      end
      LeanMaster.rusp_lm_watchdog_quit
      LeanMaster.rusp_lm_solo_wait_olds(cfg.shutdown_grace_ms + 1000) # (an old generation still draining)
      LeanMaster.rusp_lm_log(1, "shut down cleanly")
      exit!(0)
    end

    # The program again under the master, with the job runner from its
    # start (RUSP_JOBS_RUNNER=1). Does not return.
    def lean_solo_runner
      Rusp.child_exiting
      Rusp.jobs_before_exec(true)
      e = LeanMaster.rusp_lm_solo_exec(LeanMaster::SOLO_LEAN)
      Rusp.log("solo: cannot run the program again under the master (#{SupervisionNative.rusp_sv_strerror(e)}); stopping")
      exit!(1)
    end

    # What #run does before it forks, and the hand-off of its results.
    #: (Integer) -> void
    def lean_setup(n)
      Hub.setup(n, 0)
      $rusp_sv_base = SupervisionNative.rusp_sv_create
      fds = CableNative.rusp_pipe2
      if fds >= 0
        @wake_r = fds & 0xffffffff
        $rusp_sv_wake = fds >> 32
      end
      @on_demand = n > 1 && @cfg.threads == 1 && @cfg.min_workers >= 0 && @cfg.min_workers < n && Elastic.enabled? && !$rusp_el_pinned
      @eager = !@on_demand && n > 1 && @cfg.threads == 1 && @cfg.min_workers < 0 && ENV["RUSP_WORKERS"].to_s.empty? && Elastic.enabled? && !$rusp_el_pinned
      @on_demand = true if @eager
      $rusp_eager_retire = @eager && @cfg.worker0_idle_s > 0
      $rusp_on_demand = @on_demand
      first = @on_demand ? [@cfg.min_workers, 1].max : n
      if $rusp_db_setup != 0 && (!@on_demand || first > 1)
        # Several workers start at once: the setup runs first, as the
        # database boot step (a process the master starts).
        $rusp_db_step = $rusp_db_setup
        $rusp_db_setup = 0
      end
      # (before any process starts: whether an enqueue wakes the master for a
      # lazily started job runner; the database step can still find jobs waiting)
      jobs_at_boot = Rusp.jobs_runner_at_boot?
      Rusp.before_fork # (what a fork of the master in Ruby inherits: workers leave the WAL to the checkpointer)
      open_listener

      LeanMaster.put(LeanMaster::K_WORKERS, n)
      LeanMaster.put(LeanMaster::K_MIN_WORKERS, @cfg.min_workers)
      LeanMaster.put(LeanMaster::K_THREADS, @cfg.threads)
      LeanMaster.put(LeanMaster::K_SHUT_GRACE, @cfg.shutdown_grace_ms + @cfg.drain_delay_ms) # (a stop waits out the drain delay too)
      LeanMaster.put(LeanMaster::K_STALL_MS, Supervision.env_i("RUSP_WORKER_STALL_MS", 10_000))
      LeanMaster.put(LeanMaster::K_PORT, @cfg.port)
      LeanMaster.put(LeanMaster::K_LFD, @lfd)
      LeanMaster.put(LeanMaster::K_WAKE_R, @wake_r)
      LeanMaster.put(LeanMaster::K_WAKE_W, $rusp_sv_wake)
      LeanMaster.put(LeanMaster::K_HUB, $rusp_hub_base)
      LeanMaster.put(LeanMaster::K_HUB_WORKERS, $rusp_hub_workers)
      LeanMaster.put(LeanMaster::K_EL, $rusp_el_base)
      LeanMaster.put(LeanMaster::K_EL_WORKERS, $rusp_el_workers)
      LeanMaster.put(LeanMaster::K_EL_PINNED, $rusp_el_pinned ? 1 : 0)
      LeanMaster.put(LeanMaster::K_EL_STATIC, $rusp_el_static ? 1 : 0)
      LeanMaster.put(LeanMaster::K_SV, $rusp_sv_base)
      LeanMaster.put(LeanMaster::K_ON_DEMAND, @on_demand ? 1 : 0)
      LeanMaster.put(LeanMaster::K_EAGER, @eager ? 1 : 0)
      LeanMaster.put(LeanMaster::K_EAGER_RETIRE, $rusp_eager_retire ? 1 : 0)
      LeanMaster.put(LeanMaster::K_LOG_LEVEL, $rusp_log_level)
      LeanMaster.put(LeanMaster::K_LOG_JSON, $rusp_log_json ? 1 : 0)
      LeanMaster.put(LeanMaster::K_VERBOSE, @verbose ? 1 : 0)
      LeanMaster.put(LeanMaster::K_WS_WORKERS, Elastic::WS_WORKERS)
      LeanMaster.put(LeanMaster::K_WS_FULL, Elastic::WS_FULL)
      LeanMaster.put(LeanMaster::K_HTTP_FULL, Elastic::HTTP_FULL)
      LeanMaster.put(LeanMaster::K_SPREAD_AT, Elastic::SPREAD_AT)
      LeanMaster.put(LeanMaster::K_CRASH, Memory::CRASH_STATUS)
      LeanMaster.put(LeanMaster::K_DBST, Memory::DB_SETUP_STATUS)
      LeanMaster.put(LeanMaster::K_RETIRE, Memory::RETIRE_STATUS)
      LeanMaster.put(LeanMaster::K_RECYCLE, Memory::RECYCLE_STATUS)
      LeanMaster.put(LeanMaster::K_POISON, Memory::POISONED_STATUS)
      LeanMaster.put(LeanMaster::K_MEMCAP, Memory::MEMCAP_STATUS)
      LeanMaster.put(LeanMaster::K_STUCK_MS, Elastic::STUCK_MS)
      LeanMaster.put(LeanMaster::K_PRESENCE, RUSP_WEBSOCKETS ? 1 : 0)
      LeanMaster.put(LeanMaster::K_DB_SETUP, $rusp_db_setup)
      LeanMaster.put(LeanMaster::K_DB_STEP, $rusp_db_step)
      ckpt = 0
      ckpt = ENV["RUSP_CHECKPOINTER"] == "process" ? 2 : 1 if Rusp.checkpointer?
      LeanMaster.put(LeanMaster::K_CKPT, ckpt)
      LeanMaster.put(LeanMaster::K_CKPT_MS, Rusp.checkpoint_ms)
      Native.rusp_lm_sv_set(LeanMaster::S_WAL, Rusp.checkpoint_wal)
      LeanMaster.put(LeanMaster::K_JOBS, Rusp.jobs_enabled? ? 1 : 0)
      LeanMaster.put(LeanMaster::K_JOBS_AT_BOOT, jobs_at_boot ? 1 : 0)
      LeanMaster.put(LeanMaster::K_JOBS_LAZY, Rusp.jobs_lazy? ? 1 : 0)
      LeanMaster.put(LeanMaster::K_JOBS_LISTENING, Rusp.jobs_listening? ? 1 : 0)
      LeanMaster.put(LeanMaster::K_JOBS_WAITING, Rusp::JOBS_WAITING_STATUS)
      i = 0
      while i < $rusp_hub_rfds.size && i < LeanMaster::MAX_WORKERS
        LeanMaster.put(LeanMaster::K_HUB_RFD + i, $rusp_hub_rfds[i])
        i += 1
      end
      Native.rusp_lm_sv_set(LeanMaster::S_STATUS, @status_path)
      # (the master logs these once worker 0 serves: the first log line of a
      # process costs time a first response need not wait for)
      Native.rusp_lm_sv_set(LeanMaster::S_WARN, Rusp.secret_warning)
      Native.rusp_lm_sv_set(LeanMaster::S_BOOT, Rusp.boot_line(@cfg))
    end

    # A later process: the first one's set-up, as a fork of it would have it.
    #: (Integer) -> void
    def lean_adopt(n)
      $rusp_hub_base = LeanMaster.get(LeanMaster::K_HUB)
      $rusp_hub_workers = LeanMaster.get(LeanMaster::K_HUB_WORKERS)
      rfds = [-1]
      rfds.pop
      i = 0
      while i < $rusp_hub_workers && i < LeanMaster::MAX_WORKERS
        rfds << LeanMaster.get(LeanMaster::K_HUB_RFD + i)
        i += 1
      end
      $rusp_hub_rfds = rfds
      $rusp_hub_slot = n + 1
      $rusp_el_base = LeanMaster.get(LeanMaster::K_EL)
      $rusp_el_workers = LeanMaster.get(LeanMaster::K_EL_WORKERS)
      $rusp_el_pinned = LeanMaster.get(LeanMaster::K_EL_PINNED) == 1
      $rusp_el_static = LeanMaster.get(LeanMaster::K_EL_STATIC) == 1
      $rusp_sv_base = LeanMaster.get(LeanMaster::K_SV)
      $rusp_sv_wake = LeanMaster.get(LeanMaster::K_WAKE_W)
      $rusp_on_demand = LeanMaster.get(LeanMaster::K_ON_DEMAND) == 1
      $rusp_eager_retire = LeanMaster.get(LeanMaster::K_EAGER_RETIRE) == 1
      @lfd = LeanMaster.get(LeanMaster::K_LFD)
      Rusp.extra_listeners(@cfg, true) if $rusp_extra_lfds.empty?
      # Worker 0 sets the database up until one has (the master notes it);
      # an enqueue wakes the master when the job runner starts lazily.
      $rusp_db_setup = LeanMaster.get(LeanMaster::K_DB_DONE) == 1 ? 0 : LeanMaster.get(LeanMaster::K_DB_SETUP)
      $rusp_db_step = 0
      Rusp.jobs_lazy!(LeanMaster.get(LeanMaster::K_JOBS_LAZY) == 1)
      Rusp.before_fork
    end
  end
end
