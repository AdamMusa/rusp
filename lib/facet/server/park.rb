# Parked requests: a request that would block on its database is set
# aside and resumed later, while its worker serves its other connections.
#
# A worker is one event loop. When the app may block on a database
# (Facet.park_requests?: a PostgreSQL/MySQL connection, a SQLite write
# lock), EventLoop#process runs each such request (Facet.park_request?)
# on its own stack (EventLoop#park_call). Where the database client would
# wait, it parks instead:
#
# * Facet.park_wait          -- until something calls Facet.park_wake(pr)
#                               (the PostgreSQL/MySQL pipeline wakes a
#                               request when its result has arrived);
# * Facet.park_sleep(ms)     -- until a timer (a SQLite lock to retry);
# * Facet.park_watch_fd(fd)  -- the loop watches a descriptor (the
#                               database socket) and calls
#                               Facet.park_fd_ready(fd) when it is
#                               readable; the database layer then wakes
#                               whoever it was waiting for.
#
# Woken requests run in the order they were woken (a FIFO per pass), and
# timers wake in the order they were set, so no request is overtaken
# forever. The connection of a parked request holds what arrives
# (pipelined requests are answered after it, in order) and is never
# handed to another worker. Request-scoped globals (the locale, deferred
# broadcasts) are kept across the wait.
#
# Everything here lives outside EventLoop#process: process makes one
# test of $facet_park_on, and a loop that never parks (hello, a SQLite
# app's GETs) runs exactly as before (see docs/performance-data.md).
#
# The request's stack is a fiber-backed Enumerator (a generator: `next`
# runs it until its yielder takes a value), not a Fiber.new. Spinel treats
# any `Fiber.new` in a program as a place where Ruby may run while a
# method holds a String's buffer, and then copies every String argument
# of every FFI call, program-wide (an_ruby_runs_unseen): hello's /json
# went from 4.1 to 10.3 allocations and 13.1k to 17.0k instructions per
# request though no request ran on a Fiber. A generator switches only
# where it is told to (Facet.park_yield, from Ruby, never inside a C
# call), so no FFI call is ever interrupted, and the copies are not made.
module Facet
  # One request set aside.
  class ParkedRequest
    RUNNING = 0
    WAITING = 1 # until Facet.park_wake
    SLEEPING = 2 # until wake_ms
    READY = 3 # woken: resumed this pass

    attr_reader :conn #: Facet::Connection
    attr_reader :req #: Facet::Request
    attr_reader :keep #: bool
    attr_accessor :gen # the request's stack (an Enumerator; nil once done)
    attr_accessor :yielder # its yielder: a value given to it parks the request
    attr_accessor :done #: bool
    attr_accessor :response #: Facet::Response?
    attr_accessor :state #: Integer
    attr_accessor :wake_ms #: Integer
    attr_accessor :failed #: bool
    # Parked by retrying (a SQLite write that met the lock: the request
    # unwound and runs again on a timer), and when it was first tried.
    attr_accessor :retry #: bool
    attr_accessor :start_ms #: Integer
    # Its own scratch buffer for `render json:` (the loop's one would be
    # overwritten by the requests that run while it is parked).
    attr_accessor :scratch #: String

    #: (Facet::Connection, Facet::Request, bool) -> void
    def initialize(conn, req, keep)
      @conn = conn
      @req = req
      @keep = keep
      @gen = nil
      @yielder = nil
      @done = false
      @response = nil
      @state = RUNNING
      @wake_ms = 0
      @failed = false
      @retry = false
      @start_ms = 0
      @scratch = ParkedRequest::NO_SCRATCH
    end

    NO_SCRATCH = "".freeze

    #: () -> Array[Facet::ParkedRequest]
    def self.list
      a = [ParkedRequest.new(Connection.new(-1, 0), Request.new("GET", "/", "HTTP/1.1", "", 0, 0, "", true), true)]
      a.pop
      a
    end
  end

  # What telemetry sets aside while a request is parked (facet/telemetry:
  # Facet.park_telemetry_save).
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

  $facet_park_on = false # this loop runs requests that may block parkable
  $facet_park_cur = nil # the parkable request running now (nil: none)

  # Inside a request that can be parked?
  #: () -> bool
  def self.parking?
    !$facet_park_cur.nil?
  end

  # The parkable request running now (to wake it later), or nil.
  #: () -> Facet::ParkedRequest?
  def self.park_current
    $facet_park_cur
  end

  # Back to the event loop until Facet.park_wake(pr) (nothing when not in
  # a parkable request: the caller then waits as it always did).
  #: () -> bool
  def self.park_wait
    pr = $facet_park_cur
    return false if pr.nil?
    pr.state = ParkedRequest::WAITING
    Facet.park_yield(pr)
    true
  end

  # Back to the event loop for `ms` milliseconds (at least one pass).
  #: (Integer) -> bool
  def self.park_sleep(ms)
    pr = $facet_park_cur
    return false if pr.nil?
    lp = $facet_loop
    return false if lp.nil?
    pr.state = ParkedRequest::SLEEPING
    pr.wake_ms = Native.facet_now_ms + (ms < 0 ? 0 : ms)
    lp.park_timer(pr)
    Facet.park_yield(pr)
    true
  end

  # Makes a waiting request runnable (it resumes in this pass or the next,
  # after those woken before it).
  #: (Facet::ParkedRequest) -> void
  def self.park_wake(pr)
    return if pr.state != ParkedRequest::WAITING
    lp = $facet_loop
    return if lp.nil?
    pr.state = ParkedRequest::READY
    lp.park_ready(pr)
    nil
  end

  # The loop watches `fd` (on) or stops watching it (off); while watched,
  # its readiness calls Facet.park_fd_ready(fd).
  #: (Integer, bool) -> void
  def self.park_watch_fd(fd, on)
    lp = $facet_loop
    lp.park_fd(fd, on) unless lp.nil?
    nil
  end

  # The fiber side of a park: the request-scoped globals are put back when
  # it resumes (other requests ran meanwhile).
  #: (Facet::ParkedRequest) -> void
  def self.park_yield(pr)
    bl = $facet_block_locale
    lo = $facet_locale
    db = $facet_defer_broadcasts
    tm = $facet_telemetry ? Facet.park_telemetry_save : nil
    $facet_park_cur = nil
    $facet_defer_broadcasts = false
    pr.yielder << 0 # (back to EventLoop#park_resume's `next`)
    Facet.park_telemetry_restore(tm) unless tm.nil?
    $facet_park_cur = pr
    $facet_defer_broadcasts = db
    $facet_block_locale = bl
    $facet_locale = lo
    nil
  end

  # ---- hooks other parts redefine --------------------------------------------

  # The telemetry of a request that parks (facet/telemetry redefines these).
  #: () -> Facet::TelemetryParked?
  def self.park_telemetry_save
    nil
  end

  #: (Facet::TelemetryParked?) -> void
  def self.park_telemetry_restore(t)
    nil
  end

  # (the database layer, facet/record:)

  # Does this app's database park by retrying the request (SQLite: a write
  # that meets the lock unwinds with Facet::WriteBusy, App::PARKED) rather
  # than by suspending it (PostgreSQL/MySQL)?
  #: () -> bool
  def self.park_by_retry?
    false
  end

  # Does this app have requests that may block on a database?
  #: () -> bool
  def self.park_requests?
    false
  end

  # Should this request run parkable? (get: a GET or HEAD.)
  #: (bool) -> bool
  def self.park_request?(get)
    false
  end

  # A watched descriptor is readable.
  #: (Integer) -> void
  def self.park_fd_ready(fd)
    nil
  end

  class EventLoop
    # ---- parked requests (see lib/facet/server/park.rb) -------------------------

    # Woken: resumed this pass (after the ones woken before it).
    #: (Facet::ParkedRequest) -> void
    def park_ready(pr)
      @park_runq << pr
      @wait_ms = 0
    end

    #: (Facet::ParkedRequest) -> void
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
        Native.facet_watch(@pfd, fd, 0)
      else
        return unless fd < bf.size
        w = bf[fd]
        return if w.nil? || w.kind != Connection::KIND_PARK
        bf[fd] = nil
        Native.facet_watch(@pfd, fd, 4)
      end
    end

    private

    # Called from process when $facet_park_on: runs the request on a
    # stack of its own. Answers its response, or nil when it parked (park_finish
    # answers it later).
    #: (Facet::Connection, Facet::Request, bool) -> Facet::Response?
    def park_call(c, req, keep)
      return park_try(c, req, keep, nil) if Facet.park_by_retry? && !(req.get? || req.head?)
      unless Facet.park_request?(req.get? || req.head?)
        $facet_defer_broadcasts = FACET_WEBSOCKETS
        begin
          return @app.call(req)
        ensure
          $facet_defer_broadcasts = false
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
      req.facet_scratch = sc
      park_spawn(pr)
      park_resume(pr)
      if pr.state == ParkedRequest::RUNNING
        @park_sc_last = sc # (free once process has written the response)
        return pr.response
      end
      c.parked = true
      @park_n += 1
      nil
    end

    # The request's own stack. (Its own method: a block's captured locals
    # are allocated when the method that holds the block is entered, and
    # park_call is entered by every request of a parking app.)
    #: (Facet::ParkedRequest) -> void
    def park_spawn(pr)
      app = @app
      pr.gen = Enumerator.new do |y|
        pr.yielder = y
        $facet_defer_broadcasts = FACET_WEBSOCKETS
        begin
          pr.response = app.call(pr.req)
        rescue => e
          Facet.log_error(e, "parked request")
          pr.failed = true
        end
        $facet_defer_broadcasts = false
        pr.done = true
      end
      nil
    end

    # The retry form (SQLite writes): the request runs to the end; a write
    # that meets the lock waits for it at most what $facet_park_wait_ms
    # allows -- nothing for the first 2 ms, then a slice that grows with the
    # time the request has waited (2 ms, plus 1 ms per 200 ms waited, up
    # to 5 ms: the loop's other connections wait while it does), so a
    # write that keeps losing the lock to other workers waits for it in
    # SQLite's busy handler as it frees -- and, if it still could not
    # write, the request unwinds (App::PARKED, nothing written) and is set
    # aside on a 1 ms timer, behind the requests set aside before it. At
    # the 5 s busy timeout the last attempt (-2) fails as before; a draining
    # loop does not park (-1). Answers the response, or nil when parked.
    #: (Facet::Connection, Facet::Request, bool, Facet::ParkedRequest?) -> Facet::Response?
    def park_try(c, req, keep, pr)
      now = Native.facet_now_ms
      waited = pr.nil? ? 0 : now - pr.start_ms
      w = waited < 2 ? 0 : 2 + waited / 200
      w = 5 if w > 5
      w = -2 if waited >= 5000
      w = -1 unless @accepting
      $facet_park_wait_ms = w
      $facet_defer_broadcasts = FACET_WEBSOCKETS
      resp = nil
      begin
        resp = @app.call(req)
      ensure
        $facet_park_wait_ms = -1
        $facet_defer_broadcasts = false
      end
      return resp unless resp.equal?(App::PARKED)
      if pr.nil?
        pr = ParkedRequest.new(c, req, keep)
        pr.retry = true
        pr.start_ms = now
        c.parked = true
        @park_n += 1
      end
      pr.state = ParkedRequest::SLEEPING
      pr.wake_ms = Native.facet_now_ms + 1
      park_timer(pr)
      nil
    end

    # Runs the request until it finishes (state RUNNING afterwards) or
    # parks again.
    #: (Facet::ParkedRequest) -> void
    def park_resume(pr)
      if pr.retry
        pr.state = ParkedRequest::RUNNING
        resp = nil
        begin
          resp = park_try(pr.conn, pr.req, pr.keep, pr)
        rescue => e
          Facet.log_error(e, "parked request")
          pr.failed = true
        end
        pr.response = resp unless resp.nil?
        return
      end
      g = pr.gen
      return if g.nil?
      pr.state = ParkedRequest::RUNNING
      $facet_park_cur = pr
      begin
        g.next
      rescue StopIteration
        pr.done = true
      rescue => e
        Facet.log_error(e, "parked request")
        pr.failed = true
        pr.done = true
      end
      $facet_park_cur = nil
      if pr.done
        pr.state = ParkedRequest::RUNNING
        pr.gen = nil
        pr.yielder = nil
      end
    end

    # Once per pass while requests are parked: wake the timers that are
    # due (in the order they were set), then resume the woken requests in
    # the order they were woken, and answer those that finished.
    #: (Integer) -> void
    def park_pass(now)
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
      @park_timers.each do |pr|
        d = pr.wake_ms - now
        d = 0 if d < 0
        t = d if d < t
      end
      t
    end

    # A parked request finished: its answer goes out, and its connection
    # goes on with what it held.
    #: (Facet::ParkedRequest) -> void
    def park_finish(pr)
      @park_n -= 1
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
          Facet.deliver_deferred_broadcasts if FACET_WEBSOCKETS && !$facet_deferred_streams.empty?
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
      else
        c.inbuf = Connection::NO_INPUT
        process(c, pending)
      end
      Facet.deliver_deferred_broadcasts if FACET_WEBSOCKETS && !$facet_deferred_streams.empty?
    end

    # The database socket a parked request waits on is readable.
    #: (Facet::Connection) -> void
    def park_fd_event(w)
      Facet.park_fd_ready(w.fd)
    end
  end
end
