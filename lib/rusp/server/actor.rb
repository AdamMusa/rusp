# Actors: the smallest unit of concurrency, for work that waits for
# messages.
#
#   class Counter < Rusp::Actor
#     def initialize(start)
#       super()                       # (first, as in any Ruby subclass)
#       @n = start
#     end
#
#     def receive(message)
#       case message
#       when :increment then @n += 1
#       when :count then @n          # what #ask answers
#       end
#     end
#   end
#
#   counter = Counter.spawn(0)
#   counter << :increment           # async: queued in its mailbox
#   counter.ask(:count)             # => 1 (the caller waits, the loop runs)
#
# An actor waiting for a message has no stack: it is its object (80 bytes
# for one with no fields of its own) and a slot in Rusp's table. A message
# to an idle actor puts it on the actors' ready ring (C); one coroutine,
# the runner, runs each queued actor's #receive for what its mailbox holds,
# one actor after another on the same stack. A #receive may wait (a
# channel, a timer, an #ask): the runner waits with it and the ring goes
# on in another runner, so one slow actor never holds up the others.
#
# Fault tolerance:
#   * let it crash: an exception that escapes #receive (or #started) ends
#     that actor only; its reason is the exception;
#   * links (#link): when either ends abnormally the other ends too, with
#     the same reason, unless it traps exits (self.trap_exit = true): then
#     it gets a Rusp::Actor::Exit message instead;
#   * monitors (#monitor): the watcher gets a Rusp::Actor::Down message when
#     the watched actor ends, whatever the reason;
#   * Rusp::Supervisor: a trapping actor that restarts its children by
#     strategy (one_for_one, one_for_all, rest_for_one), up to a restart
#     intensity.
# Links, monitors and a mailbox of more than one message live in a box
# made the first time an actor needs one: an actor that has none pays
# nothing for them.
module Rusp
  class ActorError < StandardError; end
  # (Actor.spawn's stand-in for an argument not given)
  NOT_GIVEN = Object.new

  class Actor
    QUEUED = 1     # on the ready ring, or its handler running
    HAS_MSG = 2    # @msg is its one waiting message
    DEAD = 4
    TRAP = 8       # trap_exit
    STARTING = 16  # #started still to run
    FAT = 32       # @msg is its ActorBox
    STOPPING = 64  # ends once its current handler returns (reason in the box)
    RUNNING = 128  # its handler is running (maybe parked in a runner)
    ID_SHIFT = 8   # @st >> ID_SHIFT: its id (Rusp::ACTORS, the ring)

    # What a trapping actor receives when an actor linked to it ends (or
    # another actor stops it): who, and why (:normal, :shutdown, :killed,
    # or the exception that ended it).
    class Exit
      attr_reader :actor, :reason
      def initialize(actor, reason)
        @actor = actor
        @reason = reason
      end
    end

    # What a watcher receives when an actor it monitors ends: who, why,
    # and the reference #monitor answered.
    class Down
      attr_reader :actor, :reason
      attr_reader :ref #: Integer
      def initialize(actor, reason, ref)
        @actor = actor
        @reason = reason
        @ref = ref
      end
    end

    # Spawns an actor: new(...), then started (its #started runs first,
    # then it takes messages). Up to four arguments, passed as they are
    # (no Array made for them: a spawn allocates the actor alone); an
    # initialize with keyword arguments is new(...).start.
    def self.spawn(a = NOT_GIVEN, b = NOT_GIVEN, c = NOT_GIVEN, d = NOT_GIVEN)
      return new.start if a.equal?(NOT_GIVEN)
      return new(a).start if b.equal?(NOT_GIVEN)
      return new(a, b).start if c.equal?(NOT_GIVEN)
      return new(a, b, c).start if d.equal?(NOT_GIVEN)
      new(a, b, c, d).start
    end

    def initialize
      @st = 0
      @msg = nil
    end

    # Starts an actor made with new (Actor.spawn does both). Answers self.
    def start
      rusp_register
      self
    end

    # ---- overridden by actors ----

    # Runs once, before the first message (the actor's init).
    def started
      nil
    end

    # Runs for each message, in the order they came. What it answers is
    # the answer to an #ask.
    def receive(message)
      nil
    end

    # Runs as it ends, with the reason (what it raises is ignored).
    def stopped(reason)
      nil
    end

    # ---- messages ----

    # Puts a message in its mailbox (dropped once it has ended).
    def <<(message)
      st = @st
      return self if st & DEAD != 0 || st == 0
      x = @msg
      if st & FAT != 0
        x.push(message) if x.is_a?(ActorBox)
      elsif st & HAS_MSG == 0
        @msg = message
        st |= HAS_MSG
      else
        b = ActorBox.new
        b.push(x)
        b.push(message)
        @msg = b
        st = (st & ~HAS_MSG) | FAT
      end
      if st & QUEUED == 0
        st |= QUEUED
        @st = st
        Co.rusp_ac_push(st >> ID_SHIFT)
      else
        @st = st
      end
      self
    end

    def tell(message)
      self << message
    end

    # Sends a message and waits for the answer: what its #receive answers
    # (an exception that escapes it is raised here). Parks the caller on a
    # coroutine (a task, an actor's handler, a request), else runs the loop
    # until answered. timeout_ms >= 0 raises Rusp::Cancelled past it.
    def ask(message, timeout_ms = -1)
      raise ActorError, "ask to an actor that has ended" unless alive?
      raise ActorError, "an actor cannot ask itself" if Co.rusp_ac_self == @st >> ID_SHIFT
      q = Ask.new(message)
      me = Co.current
      q.waiter = me
      self << q
      deadline = timeout_ms < 0 ? 0 : Co.rusp_co_clock_ms + timeout_ms
      until q.done?
        left = -1
        if timeout_ms >= 0
          left = deadline - Co.rusp_co_clock_ms
          if left <= 0
            q.waiter = -1
            raise Cancelled, "no answer within #{timeout_ms} ms"
          end
        end
        if me >= 0
          Co.wait(left)
        else
          Co.run_ready
          next if q.done?
          d = Co.rusp_co_next_ms
          raise ActorError, "the actor never answered" if d < 0
          d = left if left >= 0 && (d < 0 || left < d)
          sleep(d / 1000.0) if d > 0
        end
      end
      e = q.error
      raise e unless e.nil?
      q.value
    end

    # ---- life ----

    def alive?
      st = @st
      st != 0 && st & DEAD == 0
    end

    # Ends it with reason (:normal by default). On itself: once the current
    # message is handled. On another actor: as an exit signal -- one that
    # traps exits gets an Exit message instead (except for :kill).
    def stop(reason = :normal)
      st = @st
      return nil if st == 0 || st & DEAD != 0
      me = Co.rusp_ac_self
      if me == st >> ID_SHIFT
        rusp_stop_async(reason)
      elsif reason == :kill
        rusp_stop_async(:killed)
      elsif st & TRAP != 0
        self << Exit.new(me >= 0 ? ACTORS[me] : nil, reason)
      else
        rusp_stop_async(reason)
      end
      nil
    end

    # Ends it, trapping or not (reason :killed).
    def kill
      rusp_stop_async(:killed)
      nil
    end

    def trap_exit=(on)
      st = @st
      @st = on ? st | TRAP : st & ~TRAP
    end

    def trap_exit?
      @st & TRAP != 0
    end

    # Links it with other: when one ends abnormally, the other ends too
    # (or, trapping exits, gets an Exit message). An actor that has ended
    # already sends the exit signal at once (reason :noproc).
    def link(other)
      return self if other.equal?(self)
      unless other.alive?
        rusp_signal(other, :noproc)
        return self
      end
      b = rusp_box
      ob = other.rusp_box
      # (looked up on the side with fewer peers: a new child's is empty)
      return self if b.peer_count <= ob.peer_count ? b.peer?(0, other) : ob.peer?(0, self)
      b.add_peer(0, other)
      ob.add_peer(0, self)
      self
    end

    def unlink(other)
      if @st & FAT != 0
        rusp_box.drop_peer(0, other)
        other.rusp_box.drop_peer(0, self) if other.rusp_fat?
      end
      self
    end

    # Watches target: when it ends, a Down message (with the answered
    # reference) comes to this actor. Down with reason :noproc at once if it
    # has ended already.
    # (the reference carries the watched actor's id in its low 32 bits:
    # only the watched side keeps the monitor, the watcher keeps nothing)
    #: (untyped) -> Integer
    def monitor(target)
      ref = (($rusp_ac_ref += 1) << 32) | target.rusp_id
      unless target.alive?
        self << Down.new(target, :noproc, ref)
        return ref
      end
      target.rusp_box.add_peer(ref, self)
      ref
    end

    # Stops watching (no Down comes for that reference any more).
    def demonitor(ref)
      id = ref & 0xffffffff
      return nil if id >= ACTORS.size
      t = ACTORS[id]
      t.rusp_box.drop_peer(ref, self) if t.alive? && t.rusp_fat?
      nil
    end

    # ---- Rusp's side ----

    #: () -> Integer
    def rusp_id
      @st >> ID_SHIFT
    end

    def rusp_fat?
      @st & FAT != 0
    end

    #: () -> void
    def rusp_register
      return nil if @st != 0
      Co.on?
      id = Co.rusp_ac_alloc
      @st = (id << ID_SHIFT) | QUEUED | STARTING
      @msg = nil
      if id < ACTORS.size
        ACTORS[id] = self
      else
        ACTORS << self
      end
      Co.rusp_ac_push(id)
      nil
    end

    # Its box (links, monitors, a mailbox of more than one): made now if
    # it has none.
    #: () -> Rusp::ActorBox
    def rusp_box
      x = @msg
      return x if x.is_a?(ActorBox) && @st & FAT != 0
      b = ActorBox.new
      st = @st
      b.push(x) if st & HAS_MSG != 0
      @msg = b
      @st = (st & ~HAS_MSG) | FAT
      b
    end

    # Runs what its mailbox holds (a runner, the ring's pop). 64 messages
    # at most, then it goes to the back of the ring.
    #: () -> void
    def rusp_drain
      st = @st
      return nil if st & DEAD != 0
      if st & STOPPING != 0
        rusp_exit(rusp_box.stop_reason)
        return nil
      end
      st |= RUNNING
      @st = st
      if st & STARTING != 0
        @st = st & ~STARTING
        started
      end
      n = 0
      while n < 64
        st = @st
        break if st & (DEAD | STOPPING) != 0
        if st & HAS_MSG != 0
          m = @msg
          @msg = nil
          @st = st & ~HAS_MSG
        elsif st & FAT != 0
          b = rusp_box
          break if b.drained?
          m = b.shift
        else
          break
        end
        if m.is_a?(Ask)
          rusp_answer(m)
        else
          receive(m)
        end
        n += 1
      end
      st = @st
      if st & STOPPING != 0
        rusp_exit(rusp_box.stop_reason)
        return nil
      end
      return nil if st & DEAD != 0
      st &= ~RUNNING
      if st & HAS_MSG != 0 || (st & FAT != 0 && !rusp_box.drained?)
        @st = st
        Co.rusp_ac_push(st >> ID_SHIFT)
      else
        @st = st & ~QUEUED
      end
      nil
    end

    # (an ask: the answer, or the exception, goes back to the asker)
    def rusp_answer(q)
      begin
        q.answer(receive(q.body))
      rescue Exception => e
        q.answer_error(e)
        raise
      end
      nil
    end

    # An exception escaped its handler (the runner's rescue): it ends.
    def rusp_crashed(e)
      st = @st
      return nil if st & DEAD != 0 || st == 0
      if st & STOPPING != 0
        rusp_exit(rusp_box.stop_reason)
      else
        rusp_exit(e)
      end
      nil
    end

    # An exit signal from a linked actor.
    def rusp_signal(from, reason)
      st = @st
      return nil if st == 0 || st & DEAD != 0
      if reason == :kill
        rusp_stop_async(:killed)
      elsif st & TRAP != 0
        self << Exit.new(from, reason)
      elsif reason != :normal
        rusp_stop_async(reason)
      end
      nil
    end

    # It is to end with reason: at its next turn on the ring, or, when its
    # handler is parked in a runner, at once (Rusp::Cancelled there).
    def rusp_stop_async(reason)
      st = @st
      return nil if st == 0 || st & (DEAD | STOPPING) != 0
      rusp_box.stop_reason = reason
      st = @st | STOPPING
      id = st >> ID_SHIFT
      if st & QUEUED == 0
        @st = st | QUEUED
        Co.rusp_ac_push(id)
      else
        @st = st
        Co.rusp_ac_cancel(id) if st & RUNNING != 0 && Co.rusp_ac_self != id
      end
      nil
    end

    # (NO_ACTOR: a free slot's stand-in, ended from the start)
    def rusp_no_actor
      @st = DEAD
      nil
    end

    # It ends: out of the table, its exit signals and Down messages sent.
    def rusp_exit(reason)
      st = @st
      return nil if st & DEAD != 0
      id = st >> ID_SHIFT
      @st = (st | DEAD) & ~(QUEUED | HAS_MSG | STOPPING | STARTING | RUNNING)
      begin
        stopped(reason)
      rescue Exception
        nil
      end
      x = @msg
      @msg = nil
      ACTORS[id] = NO_ACTOR
      Co.rusp_ac_free(id)
      heard = false
      if x.is_a?(ActorBox) && st & FAT != 0
        heard = x.notify(self, reason)
      elsif x.is_a?(Ask) && st & HAS_MSG != 0
        x.answer_error(ActorError.new("the actor ended before answering"))
      end
      if !heard && reason.is_a?(Exception)
        $stderr.puts "rusp: #{self.class.name} crashed: #{reason.class.name}: #{reason.message}"
      end
      nil
    end
  end
  NO_ACTOR = Actor.new
  NO_ACTOR.rusp_no_actor
  # Live actors by id (NO_ACTOR in a free slot, and in slot 0: no actor
  # has id 0): the GC's root for them.
  ACTORS = [NO_ACTOR]
  $rusp_ac_ref = 0

  # An actor's links, monitors and mailbox past one message (made the
  # first time it needs one). Its peers are (ref, actor): ref 0 a link
  # (kept on both sides), ref > 0 an actor watching it with that reference
  # (kept on the watched side only). The first is held in place, the
  # others in a flat list made for a second one, where a link is the actor
  # alone and a monitor its reference then the actor. An entry whose actor
  # has ended is dropped lazily: each time the list doubles past 64, and
  # when this actor ends.
  class ActorBox
    attr_accessor :stop_reason

    def initialize
      @q = nil
      @head = 0
      @p1ref = -1
      @p1 = nil
      @peers = nil
      @stop_reason = nil
    end

    def push(m)
      q = @q
      if q.nil?
        q = [m]
        @q = q
      else
        q << m
      end
      nil
    end

    def drained?
      q = @q
      q.nil? || @head >= q.size
    end

    def shift
      q = @q
      return nil if q.nil?
      m = q[@head]
      @head += 1
      if @head >= q.size
        q.clear
        @head = 0
      else
        q[@head - 1] = nil
      end
      m
    end

    # (about how many: the list's length, a link counting one, a monitor two)
    #: () -> Integer
    def peer_count
      ps = @peers
      (@p1ref >= 0 ? 1 : 0) + (ps.nil? ? 0 : ps.size)
    end

    def peer?(ref, actor)
      return true if @p1ref == ref && @p1.equal?(actor)
      ps = @peers
      return false if ps.nil?
      i = 0
      while i < ps.size
        x = ps[i]
        if x.is_a?(Integer)
          return true if x == ref && ps[i + 1].equal?(actor)
          i += 2
        else
          return true if ref == 0 && x.equal?(actor)
          i += 1
        end
      end
      false
    end

    def add_peer(ref, actor)
      if @p1ref < 0
        @p1ref = ref
        @p1 = actor
        return nil
      end
      ps = @peers
      if ps.nil?
        ps = [actor]
        ps.clear
        @peers = ps
      else
        n = ps.size
        compact_peers if n >= 128 && (n & (n - 1)) == 0
        ps = @peers
      end
      ps << ref if ref > 0
      ps << actor
      nil
    end

    # Drops the pair (ref, actor); for a monitor (ref > 0) the reference
    # alone names it.
    def drop_peer(ref, actor)
      if @p1ref == ref && (ref > 0 || @p1.equal?(actor))
        @p1ref = -1
        @p1 = nil
        return nil
      end
      ps = @peers
      return nil if ps.nil?
      i = 0
      while i < ps.size
        x = ps[i]
        if x.is_a?(Integer)
          if x == ref
            ps.delete_at(i)
            ps.delete_at(i)
            return nil
          end
          i += 2
        else
          if ref == 0 && x.equal?(actor)
            ps.delete_at(i)
            return nil
          end
          i += 1
        end
      end
      nil
    end

    # (the pairs whose actor has ended go)
    def compact_peers
      ps = @peers
      return nil if ps.nil?
      keep = [0, NO_ACTOR]
      keep.clear
      i = 0
      while i < ps.size
        x = ps[i]
        if x.is_a?(Integer)
          a = ps[i + 1]
          if a.alive?
            keep << x
            keep << a
          end
          i += 2
        else
          keep << x if x.alive?
          i += 1
        end
      end
      @peers = keep
      nil
    end

    # Its actor ended with reason: asks waiting in its mailbox fail, linked
    # actors get the exit signal, watchers a Down. True when anyone heard.
    #: (untyped, untyped) -> bool
    def notify(actor, reason)
      while !drained?
        m = shift
        m.answer_error(ActorError.new("the actor ended before answering")) if m.is_a?(Ask)
      end
      heard = false
      r1 = @p1ref
      a1 = @p1
      @p1ref = -1
      @p1 = nil
      heard = true if r1 >= 0 && tell_peer(r1, a1, actor, reason)
      ps = @peers
      @peers = nil
      unless ps.nil?
        i = 0
        while i < ps.size
          x = ps[i]
          if x.is_a?(Integer)
            heard = true if tell_peer(x, ps[i + 1], actor, reason)
            i += 2
          else
            heard = true if tell_peer(0, x, actor, reason)
            i += 1
          end
        end
      end
      heard
    end

    # (one pair, as its actor ends: true when that peer is still there to hear)
    def tell_peer(ref, peer, actor, reason)
      return false unless peer.alive?
      if ref == 0
        peer.rusp_signal(actor, reason)
      else
        peer << Actor::Down.new(actor, reason, ref)
      end
      true
    end
  end

  # A message that wants an answer (Actor#ask): the handler's answer, or
  # the exception that ended it, and the coroutine waiting for it.
  class Ask
    attr_reader :body, :value, :error # (not `message`: an exception's attribute by that name is a String)
    attr_accessor :waiter #: Integer

    def initialize(body)
      @body = body
      @value = nil
      @error = nil
      @done = false
      @waiter = -1
    end

    def done?
      @done
    end

    def answer(v)
      return nil if @done
      @value = v
      @done = true
      w = @waiter
      Co.wake(w) if w >= 0
      nil
    end

    def answer_error(e)
      return nil if @done
      @error = e
      @done = true
      w = @waiter
      Co.wake(w) if w >= 0
      nil
    end
  end

  # A supervisor of actors: itself an actor that traps exits, linked to its
  # children, and when one ends it restarts by strategy --
  #   :one_for_one   only that child;
  #   :one_for_all   every child (the others are stopped first, reason
  #                  :shutdown, then all start again in order);
  #   :rest_for_one  that child and the ones declared after it.
  # Per child, restart: :permanent (the default) restarts after any end,
  # :transient only after an abnormal one (not :normal or :shutdown),
  # :temporary never. More than max_restarts restarts within within_ms and
  # it gives up: its children are stopped and it ends with :shutdown, so a
  # supervisor above it (linked) sees it fail -- supervision trees.
  #
  #   sup = Rusp::Supervisor.new(strategy: :one_for_all, max_restarts: 3, within_ms: 5000)
  #   sup.child(:cache) { Cache.spawn(1000) }
  #   sup.child(:indexer) { Indexer.spawn }
  #   sup.start
  #   sup[:cache] << :warm
  #
  # Each block answers a started actor (Actor.spawn), and is called again
  # for every restart.
  class Supervisor < Actor
    ONE_FOR_ONE = 0
    ONE_FOR_ALL = 1
    REST_FOR_ONE = 2
    PERMANENT = 0
    TRANSIENT = 1
    TEMPORARY = 2

    attr_reader :restarts #: Integer
    attr_reader :last_reason # why the last restarted child ended

    def initialize(strategy: :one_for_one, max_restarts: 3, within_ms: 5000)
      super()
      s = strategy.to_s
      @strategy = s == "one_for_all" ? ONE_FOR_ALL : (s == "rest_for_one" ? REST_FOR_ONE : ONE_FOR_ONE)
      @max = max_restarts
      @within = within_ms
      @names = [""]
      @names.pop
      @specs = [proc { NO_ACTOR }]
      @specs.pop
      @policy = [0]
      @policy.pop
      @kids = [NO_ACTOR]
      @kids.pop
      @times = [0] # recent restart times (ms), oldest first
      @times.pop
      @restarts = 0
      @failed = false
      @last_reason = nil
    end

    def child(name, restart: :permanent, &blk)
      r = restart.to_s
      @names << name.to_s
      @specs << blk
      @policy << (r == "transient" ? TRANSIENT : (r == "temporary" ? TEMPORARY : PERMANENT))
      @kids << NO_ACTOR
      self
    end

    # Starts it and its children, in order.
    def start
      return self if @st != 0
      rusp_register
      self.trap_exit = true
      i = 0
      while i < @names.size
        start_child(i)
        i += 1
      end
      self
    end

    def failed?
      @failed
    end

    # The running actor of the child named name (nil: none).
    def [](name)
      i = @names.index(name.to_s)
      return nil if i.nil?
      k = @kids[i]
      k.alive? ? k : nil
    end

    def receive(message)
      return nil unless message.is_a?(Actor::Exit)
      from = message.actor
      i = 0
      n = @kids.size
      i += 1 while i < n && !@kids[i].equal?(from)
      if i >= n
        # not a child: its parent (or a #stop) asks it to end
        rusp_stop_async(message.reason) unless message.reason == :normal
        return nil
      end
      reason = message.reason
      abnormal = reason != :normal && reason != :shutdown
      pol = @policy[i]
      if pol == TEMPORARY || (pol == TRANSIENT && !abnormal)
        @kids[i] = NO_ACTOR
        return nil
      end
      @last_reason = reason
      unless note_restart
        give_up
        return nil
      end
      if @strategy == ONE_FOR_ONE
        start_child(i)
        return nil
      end
      from_ix = @strategy == ONE_FOR_ALL ? 0 : i
      j = n - 1
      while j >= from_ix
        shut(j) if j != i
        j -= 1
      end
      j = from_ix
      while j < n
        start_child(j)
        j += 1
      end
      nil
    end

    # Stops every child (the last first), then itself.
    def stopped(reason)
      j = @kids.size - 1
      while j >= 0
        shut(j)
        j -= 1
      end
      nil
    end

    private

    def start_child(i)
      k = @specs[i].call
      k.start unless k.alive?
      @kids[i] = k
      rusp_box.add_peer(0, k)
      k.rusp_box.add_peer(0, self)
      nil
    end

    # (unlinked first: its end is no crash to restart)
    def shut(j)
      k = @kids[j]
      @kids[j] = NO_ACTOR
      return nil unless k.alive?
      unlink(k)
      k.rusp_stop_async(:shutdown)
      nil
    end

    #: () -> bool
    def note_restart
      now = Co.rusp_co_clock_ms
      t = @times
      t.shift while !t.empty? && now - t[0] >= @within
      t << now
      @restarts += 1
      t.size <= @max
    end

    def give_up
      @failed = true
      rusp_stop_async(:shutdown)
      nil
    end
  end

  # Where a runner starts (the C trampoline calls it by name, kind 3): it
  # runs queued actors until the ring is empty or another runner is in
  # charge. An exception that escapes a handler ends that actor only.
  #: (Integer) -> void
  def self.co_entry_runner(slot)
    return nil if slot < 0
    a = NO_ACTOR
    going = true
    while going
      begin
        while (id = Co.rusp_ac_next) != -1
          if id == -2
            Co.rusp_ac_yield
          else
            a = ACTORS[id]
            a.rusp_drain
          end
        end
        going = false
      rescue Exception => e
        raise if e.is_a?(SystemExit)
        a.rusp_crashed(e)
        a = NO_ACTOR
      end
    end
    nil
  end
  Rusp.co_entry_runner(-1)
end
