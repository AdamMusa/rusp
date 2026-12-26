# The parts of the supervision tree an app opts into (lib/rusp/server/
# supervision.rb): its own children (Rusp.supervise), groups and nested
# groups (Rusp.supervision_group), boot steps (Rusp.boot_step), dynamic
# children (Rusp.supervisor) and unique tasks (Rusp.unique_task). `rusp
# build` compiles this file only into an app that uses one of them
# (-D RUSP_SUPERVISION_TREE=false otherwise): an app without them keeps the
# fixed groups and every default, and its binary does not carry this code.
module Rusp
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

  module Supervision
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
    def self.strategy(s, who)
      i = STRATEGIES.index(s)
      raise Error, "Rusp.supervision_group #{who}: strategy: must be :one_for_one, :rest_for_one or :one_for_all (not #{s})" if i.nil?
      i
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

  class Supervisor
    private

    # Heartbeat and broadcast-hub slots for dynamic children.
    def dyn_pools(n)
      k = Rusp::SUPERVISED.size
      while k < SupervisionNative.rusp_sv_beats_max
        @dyn_beats << k
        k += 1
      end
      return if $rusp_hub_base == 0
      dyn_hub = Rusp::DYNAMIC_GROUPS.empty? ? 0 : Supervision::DYN_HUB
      k = 0
      while k < dyn_hub
        @dyn_hubs << n + 2 + Rusp::SUPERVISED.size + k
        k += 1
      end
    end

    # The app's root groups, in the order first named (after system), and
    # which group each nested one sits in.
    def tree_roots(roots, parents, first)
      Rusp::SUPERVISED.each { |sp| first[sp.group_name] = sp.seq unless first.key?(sp.group_name) }
      Rusp::GROUP_SETTINGS.each do |st|
        first[st.name] = st.seq unless first.key?(st.name)
        parents[st.name] = st.parent unless st.parent.empty?
      end
      parents.each do |child, parent|
        raise Error, "Rusp.supervision_group #{child}: no group named #{parent} (parent:)" unless first.key?(parent) || Supervision::BUILT_IN.include?(parent)
        hops = 0
        up = parent
        while parents.key?(up)
          up = parents[up].to_s
          hops += 1
          raise Error, "Rusp.supervision_group #{child}: its parents form a cycle" if hops > 32
        end
      end
      first.keys.sort_by { |k| first[k].to_i }.each do |k|
        roots << k unless parents.key?(k) || Supervision::BUILT_IN.include?(k) || roots.include?(k)
      end
    end

    # A group's app children, boot steps and nested groups, in declaration order.
    def tree_entries(g, name, n, parents, first, beats)
      # the app's entries, in declaration order: children, nested groups
      subs = [""]
      subs.pop
      parents.each { |k, v| subs << k.to_s if v == name }
      subs = subs.sort_by { |k| first[k].to_i }
      si = 0
      Rusp::SUPERVISED.each_with_index do |sp, i|
        next unless sp.group_name == name
        while si < subs.size && first[subs[si]].to_i < sp.seq
          add_subgroup(g, subs[si], n, parents, first, beats)
          si += 1
        end
        if sp.is_step
          add_app_step(g, sp, i)
        else
          add_app_child(g, sp, i, n, beats)
        end
      end
      while si < subs.size
        add_subgroup(g, subs[si], n, parents, first, beats)
        si += 1
      end
    end

    # Rusp.supervision_group's settings for a group.
    def group_settings(g)
      Rusp::GROUP_SETTINGS.each do |st|
        next unless st.name == g.name
        g.strategy = st.strategy
        g.max_restarts = st.max_restarts if st.max_restarts >= 0
        g.within_ms = st.within_ms if st.within_ms > 0
        g.cooldown_ms = st.cooldown_ms if st.cooldown_ms >= 0
      end
    end

    # An app's boot step: "" when it finished, else why not.
    def app_step(s)
      Supervision.run_step(Rusp::SUPERVISED[s.app_index], @lfd, s.step_timeout_ms)
    end

    # In the forked process of an app child or a dynamic child: its block;
    # answers the exit status.
    def run_app_child(kind, app, id, owner, arg, beat, restarts)
      code = 0
      if kind == Supervision::DYNAMIC
        tp = Rusp::DYNAMIC_GROUPS[app]
        begin
          tp.body.call(SupervisedChild.new(id, beat, restarts, owner, arg))
        rescue => e
          Rusp.log_error(e, "supervised child #{owner}/#{id}")
          code = 1
        end
      else
        sp = Rusp::SUPERVISED[app]
        begin
          sp.body.call(SupervisedChild.new(sp.name, beat, restarts, sp.group_name, ""))
        rescue => e
          Rusp.log_error(e, "supervised child #{sp.name}")
          code = 1
        end
      end
      code
    end

    def add_subgroup(g, name, n, parents, first, beats)
      m = ChildSpec.new(name, Supervision::GROUP, -1)
      m.gi = g.position
      g.members << m
      m.subgroup = make_group(name, g.position, g.level + 1, n, parents, first, beats)
    end

    def add_app_step(g, sp, i)
      c = ChildSpec.new(sp.name, Supervision::STEP, APP_IDX + i)
      c.restart = Supervision::TEMPORARY
      c.step_timeout_ms = sp.step_timeout_ms
      c.app_index = i
      add_child(g, c)
    end

    def add_app_child(g, sp, i, n, beats)
      c = ChildSpec.new(sp.name, Supervision::SERVICE, APP_IDX + i)
      c.restart = sp.restart
      c.shutdown_ms = sp.shutdown_ms
      c.heartbeat_ms = sp.heartbeat_ms
      c.ready_ms = sp.ready_ms
      c.app_index = i
      c.beat = i < beats ? i : -1
      c.hub_slot = $rusp_hub_base != 0 ? n + 2 + i : -1
      @heartbeats = true if sp.heartbeat_ms > 0
      add_child(g, c)
    end

    # Rusp.supervise ready: -- at boot, what follows the child waits for its
    # child.ready!.
    def wait_ready(s)
      return if s.beat < 0 || s.os_pid == 0
      t0 = Native.rusp_now_ms
      while SupervisionNative.rusp_sv_beat_age($rusp_sv_base, s.beat) < 0
        return if Rusp.stopping? # (the loop stops the tree)
        got, _st = Process.wait2(s.os_pid, Process::WNOHANG)
        unless got.nil?
          @children.delete(s.os_pid)
          s.os_pid = 0
          abort_startup("#{s.log_name} exited before it was ready")
        end
        abort_startup("#{s.log_name} was not ready within #{s.ready_ms / 1000}s") if Native.rusp_now_ms - t0 > s.ready_ms
        Memory.rusp_fd_wait(-1, 5)
      end
      Rusp.log("#{s.log_name} ready after #{Native.rusp_now_ms - t0} ms")
    end

    # rest_for_one / one_for_all: the members a restart at `pos` takes along
    # (a nested group with all its children) join the group's batch.
    def mark_siblings(g, pos, at)
      g.batch_at = at if !g.pending || at > g.batch_at
      g.pending = true
      i = 0
      while i < g.members.size
        m = g.members[i]
        if i != pos && (g.strategy == Supervision::ONE_FOR_ALL || i > pos)
          if m.ctype == Supervision::GROUP
            leaves(@groups[m.subgroup]).each { |l| batch_join(l) }
          else
            batch_join(m)
          end
        end
        i += 1
      end
    end

    def batch_join(m)
      return if m.ctype == Supervision::TASK || m.ctype == Supervision::STEP
      m.in_batch = true if m.os_pid != 0 || m.state == Supervision::S_BACKOFF || m.state == Supervision::S_HELD
    end

    # ---- Dynamic children (Rusp.supervisor) ---------------------------------

    # Requests from any process (Supervision.ask): taken now, answered
    # after the next publish, so an asker that then reads the tree finds
    # what it was told.
    def requests(now)
      base = $rusp_sv_base
      SupervisionNative.rusp_sv_req_sweep(base)
      while true
        slot = SupervisionNative.rusp_sv_req_next(base)
        break if slot < 0
        op = SupervisionNative.rusp_sv_req_op(base, slot)
        g = SupervisionNative.rusp_sv_req_group(base, slot)
        id = SupervisionNative.rusp_sv_req_id(base, slot)
        @ans_slot << slot
        if op == Supervision::OP_START
          dyn_start(g, id, SupervisionNative.rusp_sv_req_arg(base, slot), SupervisionNative.rusp_sv_req_restart(base, slot), now)
        elsif op == Supervision::OP_STOP
          dyn_stop(g, id, now)
        else
          reply(-1, 0, "unknown request")
        end
      end
    end

    def reply(res, pid, err)
      @ans_res << res
      @ans_pid << pid
      @ans_err << err
    end

    def answer_requests
      i = 0
      while i < @ans_slot.size
        SupervisionNative.rusp_sv_req_done($rusp_sv_base, @ans_slot[i], @ans_res[i], @ans_pid[i], @ans_err[i])
        i += 1
      end
      @ans_slot.clear
      @ans_res.clear
      @ans_pid.clear
      @ans_err.clear
    end

    def dyn_start(gname, id, arg, restart, now)
      t = -1
      Rusp::DYNAMIC_GROUPS.each_with_index { |d, i| t = i if d.name == gname }
      return reply(-1, 0, "no dynamic group named #{gname}") if t < 0
      g = group_named(gname)
      g.members.each { |m| return reply(2, m.os_pid, "") if m.child_id == id }
      return reply(-1, 0, "the server is stopping") if @shutdown || Rusp.stopping?
      if g.in_failure || ancestor_failed?(g)
        return reply(-1, 0, "group #{gname} is failed; retried in #{(g.retry_at - now) / 1000}s")
      end
      tp = Rusp::DYNAMIC_GROUPS[t]
      return reply(-1, 0, "group #{gname}: max_children (#{tp.max_children}) reached") if g.members.size >= tp.max_children
      c = ChildSpec.new(id, Supervision::DYNAMIC, DYN_IDX + @dyn_next)
      @dyn_next += 1
      c.owner_group = gname
      c.arg = arg
      c.app_index = t
      c.restart = restart >= 0 ? restart : tp.restart
      c.shutdown_ms = tp.shutdown_ms
      c.heartbeat_ms = tp.heartbeat_ms
      @heartbeats = true if c.heartbeat_ms > 0
      c.beat = @dyn_beats.empty? ? -1 : @dyn_beats.shift
      c.hub_slot = @dyn_hubs.empty? ? -1 : @dyn_hubs.shift
      add_child(g, c)
      launch_child(c, now)
      reply(1, c.os_pid, "")
    end

    def dyn_stop(gname, id, now)
      g = group_named(gname)
      return reply(0, 0, "") if g.name != gname
      found = nil
      g.members.each { |m| found = m if m.child_id == id && m.ctype == Supervision::DYNAMIC }
      return reply(0, 0, "") if found.nil?
      if found.os_pid != 0
        if found.state == Supervision::S_STOPPING
          found.stop_reason = Supervision::STOP_REMOVE
        else
          halt_child(found, Supervision::STOP_REMOVE, now)
        end
      else
        dyn_remove(found)
      end
      reply(1, found.os_pid, "")
    end

    # A dynamic child leaves the tree; its id is free again.
    def dyn_remove(s)
      g = @groups[s.gi]
      i = 0
      while i < g.members.size
        if g.members[i].idx == s.idx
          g.members.delete_at(i)
          break
        end
        i += 1
      end
      @specs.delete(s.idx)
      @dyn_beats << s.beat if s.beat >= 0
      @dyn_hubs << s.hub_slot if s.hub_slot >= 0
      s.beat = -1
      s.hub_slot = -1
      Rusp.log("#{s.log_name} removed")
      @dirty = true
    end

    # A group's retry gives the groups nested in it a fresh count too.
    def reset_nested(g)
      sub = [g]
      i = 0
      while i < sub.size
        sub[i].members.each { |m| sub << @groups[m.subgroup] if m.ctype == Supervision::GROUP }
        i += 1
      end
      sub.each do |x|
        next if x.position == g.position
        x.in_failure = false
        x.restart_log.clear
        x.reason = ""
      end
    end

    def escalate(g, now)
      # To its parent a nested group is one member: its failure is one
      # restart there, and the parent's strategy takes its siblings along.
      return if g.parent < 0
      p = @groups[g.parent]
      return if p.in_failure
      p.restart_log << now
      if p.recent_restarts(now) > p.max_restarts
        fail_group(p, "group #{g.name} failed", now)
      elsif p.strategy != Supervision::ONE_FOR_ONE
        pos = 0
        p.members.each_with_index { |m, i| pos = i if m.ctype == Supervision::GROUP && m.subgroup == g.position }
        mark_siblings(p, pos, g.retry_at)
      end
    end
  end
end
