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

      #define SV_BEATS 512
      #define SV_REASON 2048
      #define SV_TEXT (128 * 1024)

      typedef struct {
        uint64_t magic;
        volatile int64_t seq;     /* odd while the master writes */
        volatile int64_t failed;  /* groups failed */
        int64_t text_len, reason_len, pad[3];
        volatile int64_t beats[SV_BEATS]; /* last heartbeat (monotonic ms, +1; 0 = none) */
        char reason[SV_REASON];
        char text[SV_TEXT];
      } sv_board;

      static char sv_out[SV_TEXT + 1];

      static int64_t sv_now_ms(void) {
        struct timespec ts;
        clock_gettime(CLOCK_MONOTONIC, &ts);
        return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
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
  end

  # A child declared with Rusp.supervise.
  class SupervisedSpec
    attr_reader :name #: String
    attr_reader :restart #: Integer
    attr_reader :shutdown_ms #: Integer
    attr_reader :group #: String
    attr_reader :heartbeat_ms #: Integer
    attr_reader :block
    attr_reader :seq #: Integer
    attr_reader :step #: bool
    attr_reader :timeout_ms #: Integer
    attr_reader :ready_ms #: Integer

    def initialize(name, restart, shutdown_ms, group, heartbeat_ms, block, step, timeout_ms, ready_ms)
      @name = name
      @restart = restart
      @shutdown_ms = shutdown_ms
      @group = group
      @heartbeat_ms = heartbeat_ms
      @block = block
      @step = step
      @timeout_ms = timeout_ms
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

  SUPERVISED = []
  GROUP_SETTINGS = []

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
  def self.supervision_group(name, strategy: :one_for_one, max_restarts: -1, within: -1, cooldown: -1, parent: "")
    n = name.to_s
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

    #: (String, Integer, Integer) -> void
    def initialize(name, beat, restarts)
      @name = name
      @beat = beat
      @restarts = restarts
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
    attr_reader :id #: String
    attr_reader :kind #: Integer
    attr_reader :idx #: Integer
    attr_accessor :restart #: Integer
    attr_accessor :shutdown_ms #: Integer
    attr_accessor :heartbeat_ms #: Integer
    attr_accessor :gi #: Integer
    attr_accessor :app #: Integer
    attr_accessor :beat #: Integer
    attr_accessor :hub_slot #: Integer
    attr_accessor :pid #: Integer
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
    attr_accessor :sub #: Integer
    attr_accessor :timeout_ms #: Integer
    attr_accessor :ready_ms #: Integer

    #: (String, Integer, Integer) -> void
    def initialize(id, kind, idx)
      @id = id
      @kind = kind
      @idx = idx
      @restart = Supervision::PERMANENT
      @shutdown_ms = 10_000
      @heartbeat_ms = 0
      @gi = 0
      @app = -1
      @beat = -1
      @hub_slot = -1
      @pid = 0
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
      @sub = -1
      @timeout_ms = 0
      @ready_ms = 0
    end

    # How the logs name it ("worker 3", "job runner", the app child's name).
    def label
      return "worker #{@idx}" if @kind == Supervision::WORKER
      return "job runner" if @kind == Supervision::JOBS
      @id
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
    attr_accessor :failed #: bool
    attr_accessor :retry_at #: Integer
    attr_accessor :reason #: String
    attr_accessor :failures #: Integer
    attr_accessor :pending #: bool
    attr_accessor :batch_at #: Integer
    attr_accessor :index #: Integer
    attr_accessor :parent #: Integer
    attr_accessor :depth #: Integer

    #: (String) -> void
    def initialize(name)
      @name = name
      @index = 0
      @parent = -1
      @depth = 0
      @strategy = Supervision::ONE_FOR_ONE
      @max_restarts = Supervision.env_i("RUSP_MAX_RESTARTS", 5)
      @within_ms = Supervision.env_i("RUSP_MAX_RESTARTS_WITHIN_S", 10) * 1000
      @cooldown_ms = Supervision.env_i("RUSP_GROUP_COOLDOWN_S", 10) * 1000
      @members = [ChildSpec.new("", 0, 0)]
      @members.pop
      @restart_log = [0]
      @restart_log.pop
      @failed = false
      @retry_at = 0
      @reason = ""
      @failures = 0
      @pending = false
      @batch_at = 0
    end

    # Restarts within the window, after dropping older ones.
    #: (Integer) -> Integer
    def recent(now)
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
    KINDS = ["worker", "jobs", "service", "task", "process", "group", "step"]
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
          sp.block.call(SupervisedChild.new(name, -1, 0))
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
        next unless sp.step
        t0 = Native.rusp_now_ms
        why = run_step(sp, -1, sp.timeout_ms)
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
    def self.span(ms)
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
                  failed && retry_at > 0 ? span(retry_at - now_wall) : "", field(r, 9), field(r, 11)]
        when "C"
          pid = int(r, 7)
          started = int(r, 8)
          st = field(r, 6)
          running = st == "running" || st == "stopping"
          exited = int(r, 11)
          last = field(r, 10)
          last = "#{last}, #{span(now_wall - exited)} ago" if !last.empty? && exited > 0
          hb_ms = int(r, 12)
          beat = int(r, 13)
          hb = if hb_ms <= 0 then "-"
               elsif beat > 0 then "#{span(now_wall - beat)} ago (timeout #{span(hb_ms)})"
               else "none yet (timeout #{span(hb_ms)})"
               end
          out << ["child", field(r, 2), field(r, 3), st, pid > 0 ? pid.to_s : "-",
                  running && started > 0 ? span(now_wall - started) : "-", field(r, 9), field(r, 4),
                  "#{int(r, 5) / 1000}s", hb, last.empty? ? "-" : last, field(r, 14)]
        end
      end
      out
    end

    # The tree as text, one line per group and child.
    #: (Array[Array[String]], Integer) -> String
    def self.render_text(recs, now_wall)
      m = recs.find { |r| field(r, 0) == "M" }
      out = +""
      unless m.nil?
        out << "Supervision tree: master pid #{field(m, 1)}, port #{field(m, 2)}, up #{span(now_wall - int(m, 3))}\n"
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
end
