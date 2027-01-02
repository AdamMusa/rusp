# Parked requests: a request that would block on its database is set
# aside and resumed later, while its worker serves its other connections.
#
# A worker is one event loop. When the app may block on a database
# (Rusp.park_requests?: a PostgreSQL/MySQL connection, a SQLite write
# lock), EventLoop#process runs each such request (Rusp.park_request?)
# on its own stack (EventLoop#park_call). Where the database client would
# wait, it parks instead:
#
# * Rusp.park_wait          -- until something calls Rusp.park_wake(pr)
#                               (the PostgreSQL/MySQL pipeline wakes a
#                               request when its result has arrived);
# * Rusp.park_sleep(ms)     -- until a timer (a SQLite lock to retry);
# * Rusp.park_watch_fd(fd)  -- the loop watches a descriptor (the
#                               database socket) and calls
#                               Rusp.park_fd_ready(fd) when it is
#                               readable; the database layer then wakes
#                               whoever it was waiting for.
#
# Woken requests run in the order they were woken (a FIFO per pass), and
# timers wake in the order they were set, so no request is overtaken
# forever. The connection of a parked request holds what arrives
# (pipelined requests are answered after it, in order) and is never
# handed to another worker, nor closed as idle by the sweep; a draining
# loop waits for its parked requests up to the drain deadline. Time spent
# waiting for events with requests parked counts as the loop's work for
# the elastic controller, as a blocking read did. Request-scoped state
# (the locale, deferred broadcasts, telemetry's trace, connected_to's
# routing) is kept across the wait.
#
# A SQLite write is parked the other way (EventLoop#park_try): the request
# runs to the end, and if its first write met another worker's lock it
# unwinds with nothing written (Rusp::WriteBusy, App::PARKED) and is run
# again on the same timer list.
#
# Everything here lives outside EventLoop#process: process makes one
# test of $rusp_park_on, and a loop that never parks (an app without a
# database, a SQLite app's GETs) runs exactly as before (see docs/performance-data.md).
#
# The request's stack is a C coroutine (lib/rusp/server/coroutine.rb): a
# pooled, guard-paged stack switched by hand-written assembly, entered at
# Rusp.co_entry and parked by Rusp.park_yield. Where coroutines are off
# (RUSP_CO=0, a threaded build) it is a fiber-backed Enumerator (a
# generator: `next` runs it until its yielder takes a value). Neither is a
# Fiber.new: Spinel treats any `Fiber.new` in a program as a place where
# Ruby may run while a method holds a String's buffer, and then copies
# every String argument of every FFI call, program-wide
# (an_ruby_runs_unseen): a minimal JSON response went from 4.1 to 10.3
# allocations and 13.1k to 17.0k instructions per request though no
# request ran on a Fiber. Both switch only where they are told to (from
# Ruby, through an FFI call that borrows no String), so the copies are not
# made.
require_relative "coroutine"
module Rusp
  # One request set aside.
  class ParkedRequest
    RUNNING = 0
    WAITING = 1 # until Rusp.park_wake
    SLEEPING = 2 # until wake_ms
    READY = 3 # woken: resumed this pass

    attr_reader :conn #: Rusp::Connection
    attr_reader :req #: Rusp::Request
    attr_reader :keep #: bool
    attr_accessor :co #: Integer # the request's C coroutine (-1: none)
    attr_accessor :gen # or its Enumerator stack (nil once done, or with a coroutine)
    attr_accessor :yielder # the Enumerator's yielder: a value given to it parks the request
    attr_accessor :slot #: Integer # its job slot (Rusp::CO_JOBS), -1 once done
    attr_accessor :app # what it runs (the loop's app)
    attr_accessor :done #: bool
    attr_accessor :response #: Rusp::Response?
    attr_accessor :state #: Integer
    attr_accessor :wake_ms #: Integer
    attr_accessor :failed #: bool
    # Parked by retrying (a SQLite write that met the lock: the request
    # unwound and runs again on a timer), and when it was first tried.
    attr_accessor :retry #: bool
    attr_accessor :start_ms #: Integer
    # Its ticket on the SQLite writers' queue while it waits for its turn
    # (Rusp::DB.park_turn), else -1.
    attr_accessor :ticket #: Integer
    # Its database routing (connected_to's role, shard, prevent_writes:
    # per process) while it is set aside.
    attr_accessor :db_state #: Array[String]
    # Its own scratch buffer for `render json:` (the loop's one would be
    # overwritten by the requests that run while it is parked).
    attr_accessor :scratch #: String

    #: (Rusp::Connection, Rusp::Request, bool) -> void
    def initialize(conn, req, keep)
      @conn = conn
      @req = req
      @keep = keep
      @co = -1
      @slot = -1
      @app = nil
      @gen = nil
      @yielder = nil
      @done = false
      @response = nil
      @state = RUNNING
      @wake_ms = 0
      @failed = false
      @retry = false
      @start_ms = 0
      @ticket = -1
      @db_state = ParkedRequest::NO_STATE
      @scratch = ParkedRequest::NO_SCRATCH
    end

    NO_SCRATCH = "".freeze
    NO_STATE = [""].first(0).freeze

    # ---- its stack's side (Rusp.co_entry, Rusp::Co.wait, Rusp::Co.wake) ----

    def co_run
      $rusp_defer_broadcasts = RUSP_WEBSOCKETS
      begin
        @response = @app.call(@req)
      rescue => e
        Rusp.log_error(e, "parked request")
        @failed = true
      end
      $rusp_defer_broadcasts = false
      @done = true
      nil
    end

    # Waits until woken (Rusp::Co.wake), at most ms (a timer on the
    # coroutines' heap in C: a hundred thousand sleeping requests cost the
    # loop nothing per pass).
    #: (Integer) -> Integer
    def co_wait(ms)
      Rusp.park_wait_ms(ms) ? Co::WOKEN : 0
    end

    #: (Integer) -> void
    def co_wake(h)
      Rusp.park_wake(self)
      nil
    end

    #: () -> Array[Rusp::ParkedRequest]
    def self.list
      a = [ParkedRequest.new(Connection.new(-1, 0), Request.new("GET", "/", "HTTP/1.1", "", 0, 0, "", true), true)]
      a.pop
      a
    end
  end

  # What telemetry sets aside while a request is parked (rusp/telemetry:
  # Rusp.park_telemetry_save).
  class TelemetryParked
    attr_reader :req, :route, :dispatching, :quiet, :ctx

    def initialize(req, route, dispatching, quiet, ctx)
      @req = req
      @route = route
      @dispatching = dispatching
      @quiet = quiet
      @ctx = ctx
    end
  end

  $rusp_park_on = false # this loop runs requests that may block parkable
  RUSP_PARK_DEFAULT = false unless defined?(RUSP_PARK_DEFAULT); $rusp_park_all = RUSP_COROUTINES && (ENV["RUSP_PARK"] == "1" || (RUSP_PARK_DEFAULT && ENV["RUSP_PARK"] != "0")) # every request on a coroutine (by default when rusp build found a park point in the app: cli/rusp.rb)
  $rusp_db_park = ENV["RUSP_DB_PARK"] == "1" # a server database's queries park (else each waits in place): Rusp.db_park? decides it
  $rusp_db_park_known = false
  $rusp_park_cur = nil # the parkable request running now (nil: none)

  # Inside a request that can be parked? (On its coroutine, outside any
  # Enumerator it runs: a stack nested in it cannot park the request.)
  #: () -> bool
  def self.parking?
    pr = $rusp_park_cur
    return false if pr.nil?
    co = pr.co
    co < 0 || Co.rusp_co_can_park(co) == 1
  end

  # The parkable request running now (to wake it later), or nil.
  #: () -> Rusp::ParkedRequest?
  def self.park_current
    $rusp_park_cur
  end

  # Back to the event loop until Rusp.park_wake(pr) (nothing when not in
  # a parkable request: the caller then waits as it always did).
  #: () -> bool
  def self.park_wait
    pr = $rusp_park_cur
    return false if pr.nil?
    pr.state = ParkedRequest::WAITING
    Rusp.park_yield(pr)
    true
  end

  # Back to the event loop until Rusp.park_wake(pr) or, on a coroutine,
  # at most ms milliseconds (ms < 0: no limit). Answers false when not in
  # a request that can park.
  #: (Integer) -> bool
  def self.park_wait_ms(ms)
    pr = $rusp_park_cur
    return false if pr.nil?
    return Rusp.park_wait if ms < 0
    return Rusp.park_sleep(ms) if pr.co < 0
    pr.state = ParkedRequest::WAITING
    $rusp_park_ms = ms
    Rusp.park_yield(pr)
    true
  end
  $rusp_park_ms = -1 # the limit of the coroutine wait park_yield makes

  # Back to the event loop for `ms` milliseconds (at least one pass).
  #: (Integer) -> bool
  def self.park_sleep(ms)
    pr = $rusp_park_cur
    return false if pr.nil?
    lp = $rusp_loop
    return false if lp.nil?
    pr.state = ParkedRequest::SLEEPING
    pr.wake_ms = Native.rusp_now_ms + (ms < 0 ? 0 : ms)
    lp.park_timer(pr)
    Rusp.park_yield(pr)
    true
  end

  # Preemption (lib/rusp/server/coroutine.rb, RUSP_PREEMPT_MS): the hook
  # calls this once the running request's coroutine has run its slice. The
  # request goes back to the loop as Rusp.park_sleep(0) sends it (behind
  # what is ready, its request-scoped state kept by park_yield) where it
  # may park: on its own coroutine, not inside a stack it runs, and
  # outside a database transaction (Rusp.preempt_ok?: the worker's one
  # connection is shared by its requests). Otherwise it runs on and is
  # asked again a slice later.
  #: () -> void
  def self.co_preempt
    pr = $rusp_park_cur
    return nil if pr.nil?
    co = pr.co
    return nil if co < 0 || Co.rusp_co_can_park(co) != 1
    return nil unless Rusp.preempt_ok?
    Rusp.park_sleep(0)
    nil
  end

  # May the running request be preempted now? (rusp/record: not inside
  # a transaction.)
  #: () -> bool
  def self.preempt_ok?
    true
  end

  # (the preemption hook calls Rusp.co_preempt by the C name Spinel gives
  # it, as the trampoline calls Rusp.co_entry: a mismatch is a compile
  # error; the call at load keeps the method in every build)
  module ParkPreempt
    ffi_source <<-C
      #ifndef SP_THREADS
      static void sp_Rusp_s_co_preempt(void);
      extern void (*rusp_co_preempt_fn)(void);
      intptr_t rusp_park_preempt_on(void) { rusp_co_preempt_fn = sp_Rusp_s_co_preempt; return 1; }
      #else
      /* (threaded programs and Fluxpinel, which runs threaded, have no
         coroutines to preempt: lib/rusp/server/coroutine.rb's RUSP_CO_OK) */
      intptr_t rusp_park_preempt_on(void) { return 0; }
      #endif
    C
    ffi_func :rusp_park_preempt_on, [], :long
  end
  Rusp.co_preempt
  ParkPreempt.rusp_park_preempt_on

  # Makes a waiting request runnable (it resumes in this pass or the next,
  # after those woken before it). A request sleeping on a timer for a wait
  # with a limit (Rusp::Co.wait) is woken early; its timer is then dropped.
  #: (Rusp::ParkedRequest) -> void
  def self.park_wake(pr)
    st = pr.state
    return if st != ParkedRequest::WAITING && (st != ParkedRequest::SLEEPING || pr.retry)
    lp = $rusp_loop
    return if lp.nil?
    pr.state = ParkedRequest::READY
    lp.park_ready(pr)
    nil
  end

  # The notify pipe of this process's coroutines (rusp_co_notify: work done
  # on another thread wakes the request waiting for it), watched by the
  # loop from the first use on. Answers false when it cannot be.
  #: () -> bool
  def self.co_watch_notify
    fd = Co.rusp_co_notify_fd
    return false if fd < 0
    return true if $rusp_co_notify_watched == fd
    lp = $rusp_loop
    return false if lp.nil?
    lp.park_fd(fd, true)
    $rusp_co_notify_watched = fd
    true
  end
  $rusp_co_notify_watched = -1

  # The loop watches `fd` (on) or stops watching it (off); while watched,
  # its readiness calls Rusp.park_fd_ready(fd).
  #: (Integer, bool) -> void
  def self.park_watch_fd(fd, on)
    lp = $rusp_loop
    lp.park_fd(fd, on) unless lp.nil?
    nil
  end

  # The fiber side of a park: the request-scoped globals are put back when
  # it resumes (other requests ran meanwhile).
  #: (Rusp::ParkedRequest) -> void
  def self.park_yield(pr)
    bl = $rusp_block_locale
    lo = $rusp_locale
    db = $rusp_defer_broadcasts
    tm = $rusp_telemetry ? Rusp.park_telemetry_save : nil
    rl = $rusp_rl # (the request log's: other requests log their own meanwhile)
    $rusp_rl = nil
    $rusp_park_cur = nil
    $rusp_defer_broadcasts = false
    if pr.co >= 0
      ms = $rusp_park_ms
      $rusp_park_ms = -1
      # (back to EventLoop#park_resume's rusp_co_resume; a timer that runs
      # out lands it on the coroutines' queue park_pass drains)
      ms < 0 ? Co.rusp_co_park : Co.rusp_co_park_ms(ms)
    else
      pr.yielder << 0 # (back to EventLoop#park_resume's `next`)
    end
    Rusp.park_telemetry_restore(tm) unless tm.nil?
    $rusp_rl = rl
    $rusp_park_cur = pr
    $rusp_defer_broadcasts = db
    $rusp_block_locale = bl
    $rusp_locale = lo
    nil
  end

  # ---- hooks other parts redefine --------------------------------------------

  # The telemetry of a request that parks (rusp/telemetry redefines these).
  #: () -> Rusp::TelemetryParked?
  def self.park_telemetry_save
    nil
  end

  #: (Rusp::TelemetryParked?) -> void
  def self.park_telemetry_restore(t)
    nil
  end

  # (the database layer, rusp/record:)

  # Does this app's database park by retrying the request (SQLite: a write
  # that meets the lock unwinds with Rusp::WriteBusy, App::PARKED) rather
  # than by suspending it (PostgreSQL/MySQL)?
  #: () -> bool
  def self.park_by_retry?
    false
  end

  # Has the turn of this writers' queue ticket come? (Asked by the loop
  # before it runs a request waiting for its turn again.)
  #: (Integer) -> bool
  def self.park_ticket_ready?(t)
    true
  end

  # A request gives its ticket up unserved (it failed, or its connection
  # went away): its turn is skipped.
  #: (Integer) -> void
  def self.park_ticket_drop(t)
    nil
  end

  # Do this app's requests wait on a server database in place (a
  # PostgreSQL/MySQL query that blocks its worker, not parked)? Its
  # workers then share their connections whatever the machine's load: a
  # worker waiting on a query has the others serve its ready ones.
  #: () -> bool
  def self.db_blocks?
    false
  end

  # Does this app have requests that may block on a database? (Or wait
  # in Ruby: RUSP_PARK=1 runs every request on a coroutine, so a request
  # can wait on Rusp::Task, Rusp::TaskChannel or Rusp.sleep_ms without
  # holding up the loop -- long polls, fan-out.)
  #: () -> bool
  def self.park_requests?
    $rusp_park_all
  end

  # Should this request run parkable? (get: a GET or HEAD.)
  #: (bool) -> bool
  def self.park_request?(get)
    $rusp_park_all
  end

  # A watched descriptor is readable.
  #: (Integer) -> void
  def self.park_fd_ready(fd)
    nil
  end

  class EventLoop
    # ---- parked requests (see lib/rusp/server/park.rb) -------------------------

    # Woken: resumed this pass (after the ones woken before it).
    #: (Rusp::ParkedRequest) -> void
    def park_ready(pr)
      @park_runq << pr
      @wait_ms = 0
    end

    #: (Rusp::ParkedRequest) -> void
    def park_timer(pr)
      @park_timers << pr
    end

    # A descriptor the database layer waits on, in this loop's poller.
    #: (Integer, bool) -> void
    def park_fd(fd, on)
      return if fd < 0
      bf = @by_fd
      if on
        bf << nil while bf.size <= fd
        return unless bf[fd].nil?
        w = Connection.new(fd, 0)
        w.kind = Connection::KIND_PARK
        bf[fd] = w
        Native.rusp_watch(@pfd, fd, 0)
      else
        return unless fd < bf.size
        w = bf[fd]
        return if w.nil? || w.kind != Connection::KIND_PARK
        bf[fd] = nil
        Native.rusp_watch(@pfd, fd, 4)
      end
    end

    private

    # Called from process when $rusp_park_on: runs the request on a
    # stack of its own. Answers its response, or nil when it parked (park_finish
    # answers it later).
    #: (Rusp::Connection, Rusp::Request, bool) -> Rusp::Response?
    def park_call(c, req, keep)
      return park_try(c, req, keep, nil) if Rusp.park_by_retry? && !(req.get? || req.head?)
      unless Rusp.park_request?(req.get? || req.head?)
        $rusp_defer_broadcasts = RUSP_WEBSOCKETS
        begin
          return @app.call(req)
        ensure
          $rusp_defer_broadcasts = false
        end
      end
      pr = ParkedRequest.new(c, req, keep)
      # (the last request that finished without parking wrote its response
      # out already: its scratch buffer is free again)
      sc = @park_sc_last
      if sc.nil?
        sc = @park_sc_pool.empty? ? +"" : @park_sc_pool.pop
      end
      @park_sc_last = nil
      pr.scratch = sc
      req.rusp_scratch = sc
      park_spawn(pr)
      park_resume(pr)
      if pr.state == ParkedRequest::RUNNING
        @park_sc_last = sc # (free once process has written the response)
        resp = pr.response
        # (a request whose stack failed before it parked -- a
        # SystemStackError, an exception that is not a StandardError --
        # answers 500 like one that failed after)
        return resp unless resp.nil? || pr.failed
        r = Response.new
        r.status = 500
        r.body = "Internal Server Error\n"
        return r
      end
      c.parked = true
      @park_n += 1
      nil
    end

    # The request's own stack: a C coroutine, else an Enumerator. Both run
    # ParkedRequest#co_run through Rusp.co_entry.
    #: (Rusp::ParkedRequest) -> void
    def park_spawn(pr)
      pr.app = @app
      slot = Co.attach(pr)
      pr.slot = slot
      co = Co.spawn(slot)
      if co >= 0
        pr.co = co
        Co.rusp_co_external(co) # (resumed by park_resume, not by the task scheduler)
        return nil
      end
      park_spawn_gen(pr, slot)
    end

    # (Its own method: a block's captured locals are allocated when the
    # method that holds the block is entered.)
    #: (Rusp::ParkedRequest, Integer) -> void
    def park_spawn_gen(pr, slot)
      pr.gen = Enumerator.new do |y|
        pr.yielder = y
        Rusp.co_entry(slot)
      end
      nil
    end

    # The retry form (SQLite writes): the request runs to the end; a write
    # that meets the lock waits for it at most what $rusp_park_wait_ms
    # allows -- on its first attempt up to WRITE_WAIT_MS (100 ms) in
    # SQLite's busy handler, which takes the lock as it frees, as a
    # blocking writer does; after that a slice that grows with the time the
    # request has waited (2 ms, plus 1 ms per 200 ms waited, up to 5 ms: the
    # loop's other connections wait while it does) -- and, if it still could
    # not write, the request unwinds (App::PARKED, nothing written) and is
    # set aside on a 1 ms timer, behind the requests set aside before it, so
    # a lock held for long (another program's transaction) does not hold up
    # the loop's other connections. At the 5 s busy timeout the last
    # attempt (-2) fails as before; a draining loop does not park (-1).
    # Answers the response, or nil when parked.
    #
    # (A first attempt that did not wait at all unwound every write that met
    # another worker's lock, held tens of microseconds, and ran the request
    # again a millisecond or more later, behind writers that had not waited:
    # CRUD mix, load 260-380, write p99 138-215 ms at 64 connections,
    # 289-406 at 256, 568-696 at 1,024, against 69-113, 175-212 and
    # 332-412 waiting in the busy handler, and 4-7% more instructions per
    # request.)
    #: (Rusp::Connection, Rusp::Request, bool, Rusp::ParkedRequest?) -> Rusp::Response?
    def park_try(c, req, keep, pr)
      now = Native.rusp_now_ms
      waited = pr.nil? ? 0 : now - pr.start_ms
      w = pr.nil? ? WRITE_WAIT_MS : 2 + waited / 200
      w = 5 if w > 5 && !pr.nil?
      w = -2 if waited >= 5000
      w = -1 unless @accepting
      $rusp_park_wait_ms = w
      $rusp_park_ticket = pr.nil? ? -1 : pr.ticket
      $rusp_defer_broadcasts = RUSP_WEBSOCKETS
      resp = nil
      begin
        resp = @app.call(req)
      ensure
        $rusp_park_wait_ms = -1
        $rusp_defer_broadcasts = false
      end
      t = $rusp_park_ticket # (taken, and its turn not come yet: kept for the next attempt)
      $rusp_park_ticket = -1
      unless resp.equal?(App::PARKED)
        Rusp.park_ticket_drop(t) if t >= 0
        pr.ticket = -1 unless pr.nil?
        return resp
      end
      if pr.nil?
        pr = ParkedRequest.new(c, req, keep)
        pr.retry = true
        pr.start_ms = now
        c.parked = true
        @park_n += 1
      end
      pr.ticket = t
      pr.state = ParkedRequest::SLEEPING
      pr.wake_ms = Native.rusp_now_ms + 1
      park_timer(pr)
      nil
    end

    # How long a write's first attempt waits for another worker's lock
    # before its request is set aside (RUSP_PARK_WRITE_WAIT_MS; park_try).
    WRITE_WAIT_MS = (ENV["RUSP_PARK_WRITE_WAIT_MS"] || "100").to_i

    # Runs the request until it finishes (state RUNNING afterwards) or
    # parks again.
    #: (Rusp::ParkedRequest) -> void
    def park_resume(pr)
      if pr.retry
        pr.state = ParkedRequest::RUNNING
        resp = nil
        begin
          resp = park_try(pr.conn, pr.req, pr.keep, pr)
        rescue => e
          Rusp.log_error(e, "parked request")
          pr.failed = true
        end
        pr.response = resp unless resp.nil?
        return
      end
      g = pr.gen
      co = pr.co
      return if g.nil? && co < 0
      pr.state = ParkedRequest::RUNNING
      $rusp_park_cur = pr
      # (in its own database routing, as a streaming action's stack:
      # Rusp::LiveStream#resume_fiber)
      outer = Rusp.db_route_state
      Rusp.db_route_restore(pr.db_state) unless pr.db_state.empty?
      if co >= 0
        st = Co.rusp_co_resume(co)
        if st < 0
          # an exception no rescue took (SystemStackError from a recursion
          # that ran into the stack's guard, a non-StandardError): the
          # request fails with a 500, the worker carries on
          Rusp.log("parked request: #{Co.rusp_co_error(co)} escaped its stack") if st == -1
          Co.rusp_co_free(co)
          pr.failed = true
          pr.done = true
        elsif st == 0
          pr.done = true
        end
      else
        begin
          g.next
        rescue StopIteration
          pr.done = true
        rescue => e
          Rusp.log_error(e, "parked request")
          pr.failed = true
          pr.done = true
        end
      end
      pr.db_state = Rusp.db_route_state unless pr.done
      Rusp.db_route_restore(outer)
      $rusp_park_cur = nil
      if pr.done
        pr.state = ParkedRequest::RUNNING
        pr.gen = nil
        pr.yielder = nil
        pr.co = -1
        Co.release_slot(pr.slot)
        pr.slot = -1
      end
    end

    # Once per pass while requests are parked: wake the timers that are
    # due (in the order they were set), then resume the woken requests in
    # the order they were woken, and answer those that finished.
    #: (Integer) -> void
    def park_pass(now)
      if $rusp_co_state == 1
        Co.run_ready # (tasks: their timers, and the ones parked requests wait for)
        while (h = Co.rusp_co_ext_next) >= 0
          s = Co.rusp_co_slot(h)
          job = s < 0 ? nil : CO_JOBS[s]
          job.co_wake(h) unless job.nil? # (a parked request whose timer ran out)
        end
      end
      unless @park_timers.empty?
        list = @park_timers
        @park_timers = @park_timers_spare
        @park_timers_spare = list
        i = 0
        n = list.size
        while i < n
          pr = list[i]
          i += 1
          if pr.state == ParkedRequest::SLEEPING && pr.wake_ms <= now
            if pr.ticket >= 0 && now - pr.start_ms < 5000 && !Rusp.park_ticket_ready?(pr.ticket)
              # waiting for its turn on the writers' queue: not run again
              # before it comes (asked every millisecond)
              pr.wake_ms = now + 1
              @park_timers << pr
              next
            end
            pr.state = ParkedRequest::READY
            @park_runq << pr
          elsif pr.state == ParkedRequest::SLEEPING
            @park_timers << pr
          end
        end
        list.clear
      end
      rounds = 0
      # Requests woken while this runs (a result already buffered) go on
      # in the same pass, after the others.
      while !@park_runq.empty? && rounds < 64
        rounds += 1
        list = @park_runq
        @park_runq = @park_runq_spare
        @park_runq_spare = list
        i = 0
        n = list.size
        while i < n
          pr = list[i]
          i += 1
          next unless pr.state == ParkedRequest::READY
          park_resume(pr)
          park_finish(pr) if pr.state == ParkedRequest::RUNNING
        end
        list.clear
      end
      @wait_ms = park_wait_ms(now)
    end

    # How long the loop may sleep in its poller: 0 with requests ready,
    # until the first timer with timers set, else the usual 100 ms.
    #: (Integer) -> Integer
    def park_wait_ms(now)
      return 0 unless @park_runq.empty?
      t = 100
      if $rusp_co_state == 1
        d = Co.rusp_co_next_ms # (tasks the parked requests wait for)
        t = d if d >= 0 && d < t
      end
      @park_timers.each do |pr|
        d = pr.wake_ms - now
        d = 0 if d < 0
        t = d if d < t
      end
      t
    end

    # A parked request finished: its answer goes out, and its connection
    # goes on with what it held.
    #: (Rusp::ParkedRequest) -> void
    def park_finish(pr)
      @park_n -= 1
      if pr.ticket >= 0
        Rusp.park_ticket_drop(pr.ticket) # (it failed waiting for its turn)
        pr.ticket = -1
      end
      c = pr.conn
      c.parked = false
      return unless live?(c)
      out = c.out
      if out.empty? && c.out_off == 0
        out = @http_out
        out.clear
        out.force_encoding(Encoding::UTF_8)
        c.out = out
      end
      resp = pr.response
      if resp.nil? || pr.failed
        error_to(out, 500)
        c.closing = true
      else
        st = resp.stream
        unless st.nil?
          stream_start(c, st, resp, pr.req, pr.keep, out)
          Rusp.deliver_deferred_broadcasts if RUSP_WEBSOCKETS && !$rusp_deferred_streams.empty?
          return
        end
        write_response(out, pr.req, resp, pr.keep)
        c.closing = true unless pr.keep
      end
      sc = pr.scratch
      @park_sc_pool << sc unless sc.frozen? || @park_sc_pool.size >= 64
      pending = c.inbuf
      if c.closing || pending.empty? || c.paused
        flush(c)
      elsif @el_shed > 0 && el_pass_busy(c, pending)
        # (handed on with its pipelined requests: over this worker's share)
      elsif live?(c) # (el_pass_busy's flush may have closed it)
        # A large body written apart from its head (write_response) joins
        # the output first: process begins with none pending, and the
        # answers pipelined behind it go after it.
        body_join(out) unless @body_pend.empty?
        c.inbuf = Connection::NO_INPUT
        process(c, pending)
      end
      Rusp.deliver_deferred_broadcasts if RUSP_WEBSOCKETS && !$rusp_deferred_streams.empty?
      sh_settle(c) if c.sh_slot >= 0 && live?(c) # (shared: idle again unless more is pending)
    end

    # A descriptor parked requests wait on is readable: the coroutines'
    # notify pipe (work another thread finished), else a database socket.
    #: (Rusp::Connection) -> void
    def park_fd_event(w)
      fd = w.fd
      if fd == $rusp_co_notify_watched
        Co.drain_notify
      else
        Rusp.park_fd_ready(fd)
      end
    end
  end
end
