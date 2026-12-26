require_relative "elastic"
require_relative "supervision"

# false (spinel -D RUSP_WEBSOCKETS=false, which `rusp build` passes for an
# app that registers no WebSocket endpoint) folds the event loop's
# WebSocket paths away at compile time; such a build refuses to boot if a
# `cable` route turns up after all (Rusp.run).
RUSP_WEBSOCKETS = true unless defined?(RUSP_WEBSOCKETS)

# Listening sockets besides the main one (RUSP_PORTS, see Rusp.extra_listeners).
$rusp_extra_lfds = [0]
$rusp_extra_lfds.pop

module Rusp
  # RUSP_PORTS=a-b: also listen on every other port of the range (same
  # host), each socket shared by every worker like the main one. Clients
  # on one machine are capped by the 4-tuple (source address, source port,
  # server address, server port): one server port gives each source
  # address at most the ephemeral range (16k-55k ports); several server
  # ports multiply that (bench/scale_run.rb). After a SIGHUP re-exec the
  # sockets are inherited, named by RUSP_EXTRA_LISTEN_FDS.
  #: (Rusp::Config, bool) -> void
  def self.extra_listeners(cfg, inherited)
    list = $rusp_extra_lfds
    if inherited
      ENV["RUSP_EXTRA_LISTEN_FDS"].to_s.split(",").each { |x| list << x.to_i if x.to_i > 0 }
      return
    end
    spec = ENV["RUSP_PORTS"].to_s
    return if spec.empty?
    parts = spec.split("-")
    lo = parts[0].to_i
    hi = parts.size > 1 ? parts[1].to_i : lo
    names = +""
    port = lo
    while port <= hi
      if port != cfg.port
        fd = Native.rusp_listen(cfg.host, port, cfg.backlog)
        if fd < 0
          log("cannot listen on #{cfg.host}:#{port} (RUSP_PORTS: #{Rusp.listen_error(fd)})")
          exit(1)
        end
        list << fd
        names << "," unless names.empty?
        names << fd.to_s
      end
      port += 1
    end
    ENV["RUSP_EXTRA_LISTEN_FDS"] = names
  end

  # Group commit's hooks for the event loop (opt-in: RUSP_WRITE_BATCH=1); the
  # database layer (rusp/record/base.rb) replaces them. An app without it
  # never opens a batch.
  def self.write_batch_open?
    false
  end

  def self.write_batch_commit
    true
  end

  def self.write_batch_failed?
    false
  end

  class Config
    attr_accessor :host, :port, :workers, :threads, :backlog,
                  :keepalive_timeout_ms, :header_timeout_ms, :write_timeout_ms, :ws_idle_timeout_ms,
                  :max_header_bytes, :max_body_bytes, :max_connections,
                  :shutdown_grace_ms, :header_total_ms, :recycle_mb, :recycle_idle_s,
                  :min_workers, :worker_idle_s

    def initialize
      @host = ENV["HOST"] || "127.0.0.1"
      @port = (ENV["PORT"] || "3000").to_i
      # Default: one single-loop worker process per core. Each has its own
      # heap and GC, and a crash takes down one core's connections, not all.
      # RUSP_WORKERS=1 RUSP_THREADS=N keeps state in one shared process.
      @workers = env_i("RUSP_WORKERS", -1)
      @threads = env_i("RUSP_THREADS", 1)
      @backlog = 65_535 # (the kernel caps it at somaxconn)
      @keepalive_timeout_ms = env_i("RUSP_KEEPALIVE_TIMEOUT_MS", 15_000)
      @header_timeout_ms = env_i("RUSP_HEADER_TIMEOUT_MS", 10_000)
      # A request head must be complete this long after its first byte,
      # however slowly it trickles in (slowloris resets the idle timer
      # with a byte every few seconds).
      @header_total_ms = env_i("RUSP_HEADER_TOTAL_MS", 30_000)
      @write_timeout_ms = env_i("RUSP_WRITE_TIMEOUT_MS", 30_000)
      # A WebSocket that sends nothing for half this long gets a protocol
      # ping (clients answer with a pong, which counts as traffic); one
      # still silent after the whole period is closed. 0 = never.
      @ws_idle_timeout_ms = env_i("RUSP_WS_IDLE_TIMEOUT_MS", 60_000)
      @max_header_bytes = env_i("RUSP_MAX_HEADER_BYTES", 32 * 1024)
      @max_body_bytes = env_i("RUSP_MAX_BODY_BYTES", 8 * 1024 * 1024)
      @max_connections = env_i("RUSP_MAX_CONNECTIONS", 100_000)
      @shutdown_grace_ms = env_i("RUSP_SHUTDOWN_GRACE_MS", 10_000)
      # Memory release (docs/performance-memory.md): a supervised worker
      # that has answered nothing for RUSP_RECYCLE_IDLE_S seconds, holds
      # no connection, and whose footprint has grown RUSP_RECYCLE_MB past
      # what it started with exits and is replaced by a fresh fork of the
      # master. The allocator keeps a burst's pages (macOS returns none of
      # them); a new process starts from the shared, booted image. 0 = off.
      @recycle_mb = env_i("RUSP_RECYCLE_MB", 4)
      @recycle_idle_s = env_i("RUSP_RECYCLE_IDLE_S", 10)
      # On-demand workers (docs/performance-memory.md), opt-in: with
      # RUSP_MIN_WORKERS set and elastic workers on (the default), only
      # that many run while the server is idle; the supervisor forks more
      # when every accepting worker is saturated (or stuck, or full of
      # WebSockets) and none is spare, and a worker past the first
      # RUSP_MIN_WORKERS stops once it has held no connection and answered
      # nothing for RUSP_WORKER_IDLE_S seconds. Each process costs ~3 MB
      # of RSS idle. Unset, every worker is forked at boot (the elastic
      # controller still decides how many accept): forking them under the
      # first burst cost that cell up to 30% of its throughput, and page
      # JSON at 1,024 pipelined connections a p99 of 1.3 s instead of
      # 0.25 s (docs/performance-http.md, Part 6).
      @min_workers = env_i("RUSP_MIN_WORKERS", -1)
      @worker_idle_s = env_i("RUSP_WORKER_IDLE_S", 5)
    end

    #: (String, Integer) -> Integer
    def env_i(name, default)
      v = ENV[name]
      v.nil? || v.empty? ? default : v.to_i
    end
  end

  # One client connection's buffers and timers.
  #
  # Fields are declared (and set in `initialize`) words first, flags last:
  # the struct then packs the eight flags into one word instead of padding
  # each to eight bytes: 96 bytes instead of 152, two allocation classes
  # smaller for every open socket (with head_ms/qbytes sharing a field).
  class Connection
    attr_accessor :fd #: Integer
    attr_accessor :inbuf #: String
    attr_accessor :out #: String
    attr_accessor :out_off #: Integer
    attr_accessor :last_ms #: Integer
    attr_accessor :kind #: Integer
    attr_accessor :cable #: Rusp::CableConnection?
    # WebSockets: frames waiting behind `out`, oldest first -- broadcast
    # frames shared with other sockets (never copied) and, last, at most
    # one buffer of the socket's own still being added to (not frozen).
    # nil until a socket first has more than `out` queued.
    attr_accessor :q #: Array[String]?
    # @rbs @hq: Integer
    # A response body still being produced (lib/rusp/server/stream.rb):
    # while set, the connection is paused for further requests.
    attr_accessor :stream #: Rusp::BodyStream?
    attr_accessor :closing #: bool
    attr_accessor :write_wait #: bool
    attr_accessor :paused #: bool
    attr_accessor :corked #: bool
    attr_accessor :held #: bool
    # out is a broadcast frame shared with other sockets (EventLoop#cable_deliver):
    # never written to; ws_out copies it into a buffer of the socket's own first.
    attr_accessor :out_shared #: bool
    # A request of this connection is parked (lib/rusp/server/park.rb):
    # what arrives waits behind it.
    attr_accessor :parked #: bool
    # WebSockets: the cable heartbeat goes out with the next frame written
    # to it (EventLoop#ping_round, #ws_out).
    attr_accessor :ping_next #: bool
    # Shared with other workers (EventLoop, "Shared connections"): its slot
    # on the elastic board (-1: not shared) and the slot's generation.
    attr_accessor :sh_slot #: Integer
    attr_accessor :sh_gen #: Integer
    # Another worker's connection this loop is serving for it (one request
    # while its owner is held up).
    attr_accessor :borrowed #: bool
    # Found held by another worker (on the loop's lent list until it is
    # idle again); sh_paused: and found so twice, reads paused meanwhile.
    attr_accessor :lent #: bool
    attr_accessor :sh_paused #: bool
    # A borrowed connection registered in this loop's poller (a request
    # that did not finish in one go).
    attr_accessor :sh_watch #: bool
    attr_accessor :born_ms #: Integer

    KIND_HTTP = 0
    KIND_WEBSOCKET = 1
    KIND_HUB = 2
    KIND_INBOX = 3 # descriptors passed from other workers (Rusp::Elastic)
    KIND_PARK = 4 # a database socket parked requests wait on (park.rb)
    NO_INPUT = "".freeze # inbuf with nothing pending: shared, never written to
    # out with nothing pending: shared, never written to. Responses are
    # built in the loop's one output buffer (EventLoop#process); only what a
    # write leaves behind is copied into a buffer of the connection's own.
    NO_OUTPUT = "".freeze

    # HTTP: when the request being read began (EventLoop#sweep_check).
    # WebSockets: the bytes in q, own buffers counted once sealed
    # (EventLoop#ws_seal). One field for both -- a connection is one kind
    # or the other, and the upgrade zeroes it -- which keeps the struct a
    # size class smaller.
    #: () -> Integer
    def head_ms
      @hq
    end

    #: (Integer) -> void
    def head_ms=(v)
      @hq = v
    end

    #: () -> Integer
    def qbytes
      @hq
    end

    #: (Integer) -> void
    def qbytes=(v)
      @hq = v
    end

    #: (Integer, Integer) -> void
    def initialize(fd, now)
      @fd = fd
      @inbuf = NO_INPUT
      @out = NO_OUTPUT
      @out_off = 0
      @last_ms = now
      @kind = 0
      @cable = nil
      @hq = now
      @q = nil
      @stream = nil
      @closing = false
      @write_wait = false
      @paused = false
      @corked = false
      @held = false
      @out_shared = false
      @parked = false
      @ping_next = false
      @sh_slot = -1
      @sh_gen = 0
      @borrowed = false
      @lent = false
      @sh_paused = false
      @sh_watch = false
      @born_ms = now
    end
  end

  # fd -> Connection: an Array indexed by descriptor (a process's fds are
  # small and dense), so a connection costs one 8-byte slot here, not a
  # Hash entry (~160 bytes), and finding it is an index, not a hash.
  class ConnTable
    # @rbs @count: Integer

    def initialize
      @slots = ConnTable.slots
      @count = 0
    end

    def self.slots
      a = [Connection.new(-1, 0)]
      a[0] = nil
      a
    end

    #: (Integer) -> Rusp::Connection?
    def [](fd)
      fd >= 0 && fd < @slots.size ? @slots[fd] : nil
    end

    #: (Integer, Rusp::Connection) -> void
    def []=(fd, c)
      s = @slots
      s << nil while s.size <= fd
      @count += 1 if s[fd].nil?
      s[fd] = c
    end

    #: (Integer) -> bool
    def key?(fd)
      !self[fd].nil?
    end

    #: (Integer) -> Rusp::Connection?
    def remove(fd) # not `delete`: an untyped `x.delete("k")` elsewhere would bind to it
      c = self[fd]
      return nil if c.nil?
      @slots[fd] = nil
      @count -= 1
      c
    end

    #: () -> Integer
    def size
      @count
    end

    # Slots, for walks spread over several ticks (EventLoop#sweep_slice).
    #: () -> Integer
    def slot_count
      @slots.size
    end

    #: (Integer) -> Rusp::Connection?
    def slot(i)
      @slots[i]
    end

    def each_value
      s = @slots
      i = 0
      while i < s.size
        c = s[i]
        yield c if c
        i += 1
      end
    end

    def clear
      @slots = ConnTable.slots
      @count = 0
    end
  end

  # Connections with typed access, no allocation per use: the sockets
  # corked during a pass.
  class ConnList
    def initialize
      @items = [Connection.new(-1, 0)]
      @items.pop
    end

    #: (Rusp::Connection) -> void
    def push(c)
      @items << c
    end

    #: () -> Integer
    def size
      @items.size
    end

    #: () -> bool
    def empty?
      @items.empty?
    end

    #: (Integer) -> Rusp::Connection
    def at(i)
      @items[i]
    end

    def clear
      @items.clear
    end

    #: (Integer, Rusp::Connection) -> void
    def put(i, c)
      @items[i] = c
    end

    # Keeps the first n.
    #: (Integer) -> void
    def truncate(n)
      @items.pop while @items.size > n
    end
  end

  # One event loop per core. Each owns a kqueue/epoll instance and the
  # connections it accepted; nothing is shared between loops but the
  # listening socket and the (read-only) app, so loops never take locks.
  class EventLoop
    MAX_EVENTS = 1024
    SCRATCH_KEEP = 1 << 20 # bytes a scratch buffer may keep between requests
    READ_SIZE = 65536
    MAX_PENDING_OUT = 1024 * 1024
    GC_IDLE_PCT = 50 # collect while idle once the next collection is this far due
    # The collector's floor in KB while the loop answers requests
    # (RUSP_GC_BUSY_KB; 0: the runtime's, SPINEL_GC_THRESHOLD_KB or 256 KB,
    # always). A larger budget collects less often under load at the cost
    # of that much more garbage per worker, which goes when the load does.
    GC_BUSY_KB = (ENV["RUSP_GC_BUSY_KB"] || "0").to_i
    # The collector's next trigger: what survived a collection plus
    # RUSP_GC_PCT percent of it (25), at least RUSP_GC_HEADROOM_KB more
    # (2048) (Native.rusp_gc_policy). RUSP_GC_PCT=0: the runtime's own rule.
    GC_PCT = (ENV["RUSP_GC_PCT"] || "25").to_i
    GC_HEADROOM_KB = (ENV["RUSP_GC_HEADROOM_KB"] || "2048").to_i
    NO_BYTES = "".b.freeze
    # Shared connections (see "Shared connections"). RUSP_SHARED_CONNECTIONS:
    # unset, while the machine is short of cores; 1, always; 0, never.
    SHARE = ENV["RUSP_SHARED_CONNECTIONS"] != "0"
    SHARE_ALWAYS = ENV["RUSP_SHARED_CONNECTIONS"] == "1"
    SH_PER = 256 # connections one worker shares at most (RUSP_SH_PER in elastic.rb)
    SH_PEERS = 7 # workers that hold a duplicate of each
    SH_AGE_MS = 500 # open this long before it is shared
    SH_STUCK_US = 2000 # inside one pass this long: held up
    SH_IDLE_US = 2000 # inside a wait this long, its connections' requests waiting: maybe held up
    SH_RUN_MIN = 50 # ... when it was runnable with no core for this share of the last tick (permille)
    SH_LOOK_US = 250 # at most one look at the other workers this often
    SH_SILENT_MS = 20 # ... or inside a wait this long after a tick with work (SH_LOAD_MIN permille)
    SH_LOAD_MIN = 5
    SH_WAIT_MS = 5 # the longest wait for events in a worker with work that shares connections
    SH_TAKE_MAX = 32 # connections taken per look
    SH_DUPS_MAX = 4096 # duplicates one worker holds at most

    # WebSocket state (see "WebSockets" below)
    # @rbs @streams: Hash[String, Rusp::CableStream]
    # @rbs @idents: Hash[String, Rusp::CableIdent]
    # @rbs @out_pool: Array[String]
    # @rbs @heads: Hash[String, String]

    #: (Integer, Rusp::App, Integer, Rusp::Config) -> void
    def initialize(id, app, lfd, config)
      @id = id
      @app = app
      @lfd = lfd
      @lfds = $rusp_extra_lfds # more listeners (RUSP_PORTS)
      @lfd_max = 0
      @lfds.each { |x| @lfd_max = x if x > @lfd_max }
      @cfg = config
      @conns = ConnTable.new
      @events = IO::Buffer.new(MAX_EVENTS * 8)
      @rbuf = IO::Buffer.new(READ_SIZE)
      @parser = Parser.new(config.max_header_bytes, config.max_body_bytes)
      @pfd = -1
      @date = EventLoop.date_lines
      @date_sec = Time.now.to_i
      @hb = [""] # head blocks (see head_blocks)
      @hb_date = ""
      @hb_sec = ""
      @worked = false # requests answered in the current second
      @release_step = 0 # after a burst: 3 = collect garbage, 1 = return memory to the OS
      @quiet_secs = 0 # whole seconds without a request
      # The collector's floor while busy (GC_BUSY_KB), back to the runtime's
      # own when a second passes without a request.
      @gc_busy = false
      @gc_idle_kb = GC_BUSY_KB > 0 && !Native::INTERPRETED ? Native.rusp_gc_floor_kb(0) : 0
      Native.rusp_gc_policy(GC_HEADROOM_KB, GC_PCT) if GC_PCT > 0 && !Native::INTERPRETED
      # Recycling (Config#recycle_mb): supervised single-loop workers only,
      # staggered by slot so that the workers of an idle server are never
      # all being replaced at once.
      slot = $rusp_hub_slot
      @recycle_at = config.workers > 0 && config.threads == 1 && config.recycle_mb > 0 && slot >= 0 && slot < config.workers ? config.recycle_idle_s + slot : 0
      @recycle_kb = config.recycle_mb * 1024
      # On-demand workers (Config#min_workers): a worker past the first
      # min_workers stops once idle; the supervisor forks it again when the
      # load needs it.
      @retire_at = $rusp_on_demand && config.threads == 1 && slot >= 0 && slot >= config.min_workers && slot < config.workers ? config.worker_idle_s : 0
      @retiring = false # left the board to stop (retire_check)
      @base_kb = @recycle_at > 0 ? Memory.footprint_kb : 0
      # This worker's heartbeat on the supervision board (a store per tick):
      # the master kills a worker whose loop stopped turning.
      @sv_slot = $rusp_sv_base != 0 && config.workers > 0 && slot >= 0 && slot < config.workers ? slot : -1
      # The error budget: more than RUSP_WORKER_ERROR_BUDGET errors logged
      # (requests' 500s, escaped exceptions) within RUSP_WORKER_ERROR_WINDOW_S
      # and this worker is assumed poisoned: it retires gracefully and a
      # fresh fork replaces it. Checked once a second, never per request.
      @err_budget = @sv_slot >= 0 ? config.env_i("RUSP_WORKER_ERROR_BUDGET", 50) : 0
      @err_window = config.env_i("RUSP_WORKER_ERROR_WINDOW_S", 10) * 1000
      @err_base = $rusp_errors # (what the master had logged before the fork is not this worker's)
      @err_until = 0
      # The hard memory cap (RUSP_WORKER_MAX_MB, 0: none): a worker whose
      # footprint passes it, busy or not, finishes its in-flight requests and
      # is replaced (recycling, above, covers idle workers that grew).
      @max_kb = @sv_slot >= 0 ? config.env_i("RUSP_WORKER_MAX_MB", 0) * 1024 : 0
      @next_tick = 0
      @next_sweep = 0
      # Housekeeping walks a slice of the connection table per tick, so
      # 100,000 sockets never stall the loop for one long pass: the sweep
      # covers the table once a second, the cable ping once every
      # PING_MS (see tick).
      @sweep_at = 0
      @idle_waits = 0 # wake-ups in a row that found nothing (see idle_wait_ms)
      @last_tick = 0
      @io_writes = 0 # (IO_STATS counters)
      @io_partial = 0
      @io_nobufs = 0
      @io_retries = 0
      @ping_cursor = 0 # next slot the ping round visits
      @ping_owed = 0 # slots the round is behind (see sweep_slice)
      @ping_acc = 0
      @ping_frame = WS_IDLE_OUT
      @ping_sec = 0
      # Sockets whose heartbeat waits to ride on their next frame, and
      # since when (ping_round); sent alone after PING_RIDE_MS.
      @ping_riders = ConnList.new
      @ping_riders_ms = [0]
      @ping_riders_ms.pop
      @ping_riders_head = 0
      @accepting = true
      @drain_deadline = 0
      @streams = CableStream.table # stream name -> its subscribers on this loop
      @idents = CableIdent.table # identifier -> Rusp::CableIdent, while subscribed
      @idents_raw = CableIdent.table # the same by the identifier as JSON escapes it (CableIdent#raw)
      @corked = ConnList.new # sockets with frames queued this pass (flushed once each)
      @corked_spare = ConnList.new
      @nobufs = ConnList.new # sockets whose last write met ENOBUFS (write_blocked)
      # Group commit (one loop per process; opt-in, RUSP_WRITE_BATCH=1):
      # responses written while this pass's transaction is open wait here
      # for its COMMIT.
      @batch = ENV["RUSP_WRITE_BATCH"] == "1" && config.threads <= 1
      @batch_held = ConnList.new
      @fdbuf_out = IO::Buffer.new(256 * 4) # descriptors for ws_send_shared
      @sent_out = IO::Buffer.new(256 * 8) # and what each write answered
      # The last batch join (ws_share): sockets sharing @join_src that get
      # @join_add share @join_res. Released at the end of the pass.
      @join_src = WS_IDLE_OUT
      @join_add = WS_IDLE_OUT
      @join_res = WS_IDLE_OUT
      @out_pool = [+""] # drained WebSocket output buffers, reused
      @out_pool.pop
      # Backpressure on broadcasts (see bp_update): WebSockets waiting to
      # write, whether this loop's are behind, and the answers held meanwhile.
      @ws_waiting = ConnList.new
      @bp_local = false
      @bp_conns = ConnList.new # held answers, oldest first
      @bp_counts = [0] # broadcasts each held answer made
      @bp_counts.pop
      @bp_streams = [""] # ... and those broadcasts, in order
      @bp_streams.pop
      @bp_payloads = [""]
      @bp_payloads.pop
      @pass_ms = 0
      @ws_sink = "".b # where frames for a socket being cut off go
      @ws_tmp = "".b # a socket's queued frames, gathered for one write (ws_flush_queue)
      @wbuf = IO::Buffer.new(READ_SIZE) # a frame split across reads, reassembled
      @scanner = CableScanner.new
      @heads = Params.table # interned request heads of WebSockets (see cable_intern_head)
      @hub_out = [""] # bytes for each worker's ring, waiting for room (see hub_publish)
      @hub_out.pop
      @hub_off = [0]
      @hub_off.pop
      @hub_in = [""] # a partial record from each sender
      @hub_in.pop
      @hub_pending = false
      @hub_filter_stale = false # streams left since the hub filter was built
      @hub = nil
      # The hot path finds a connection by its fd in a plain array (fds are
      # small integers); @conns, keyed the same, is for iteration and size.
      @by_fd = [Connection.new(-1, 0)]
      @by_fd.pop
      # Sharing one listener with other loops or processes, accept one
      # connection per wake-up, so they spread over the loops as they
      # arrive (the kernel wakes every loop); alone, take the whole burst.
      @accept_batch = config.workers > 1 || config.threads > 1 ? 1 : 64
      # Elastic workers (see elastic.rb): one loop per process only.
      @el = id == 0 && config.threads <= 1 && Elastic.enabled?
      @listening = false
      @inbox = nil
      @n_ws = 0 # WebSockets on this loop
      @ws_handed = false # processing an upgrade another worker handed over
      @work = 0 # requests, WebSocket messages and deliveries so far
      @cpu_last = 0
      @cpu_used = 0 # this process's CPU time at the last tick (us)
      @run_used = -1 # its time ready to run with no core, at the last tick (us; -1: not yet)
      @wall_last = 0
      @el_epoch = -1
      @el_quiet_until = 0
      @el_acc_mask = 0 # the accepting workers (bit j), for the accept gate
      @el_acc_n = 0
      @el_mine = true # this worker is one of them
      @el_gated = false # off the listener for holding more than its share
      @el_rescue = false # taking from the queue while off the listener (serve_forever)
      @el_gate_next = 0 # the next look while off the listener
      @el_count_log = 0 # RUSP_ELASTIC_LOG: open connections per worker, once a second
      @el_mask = 0
      @control = ElasticControl.new($rusp_el_workers)
      @el_verbose = ENV["RUSP_ELASTIC_LOG"] == "1"
      @fdbuf = IO::Buffer.new(64 * 4)
      @acc_buf = IO::Buffer.new(64 * 4) # fds from rusp_accept_batch
      # Descriptors passed to another worker (ws_hand_off, el_move), held
      # open here until it has them (pass_release): the worker, and when.
      @passed_fd = [0]
      @passed_fd.pop
      @passed_to = [0]
      @passed_to.pop
      @passed_ns = [0]
      @passed_ns.pop
      @passed_head = 0
      # Shared connections (see "Shared connections" below).
      @sh = @el && SHARE && !Native::INTERPRETED
      @sh_pid = 0
      @shbuf = IO::Buffer.new(192 * 4) # descriptors, slots, generations (rusp_el_send_shared)
      @shout = IO::Buffer.new(SH_TAKE_MAX * 3 * 4) # (fd, slot, generation) taken by rusp_sh_look
      @dup_n = 0 # duplicates of other workers' connections held (the table is in C: rusp_sh_add)
      @el_run = 0 # the share of the last tick this loop was runnable with no core (permille)
      @sh_n = 0 # shared connections this worker owns
      @sh_new = ConnList.new # connections to share at the end of this tick
      @sh_tmp = ConnList.new
      @lent = ConnList.new
      @sh_served = 0 # requests served on other workers' connections
      @sh_logged = 0
      # Where HTTP responses are built: one buffer per loop, lent to the
      # connection being answered and taken back once its write is done.
      # A connection keeps bytes of its own only when a write is partial.
      @http_out = +""
      # Where `render json:` and `transmit` serialize (Request#rusp_scratch):
      # copied into an output buffer right after, so reused for the next.
      @scratch = +""
      # ...and where a template renders before its layout wraps it into
      # @scratch: a page rendered into fresh Strings grew them by doubling,
      # ~130 KB of garbage per room page, a collection every millisecond.
      @view_scratch = +""
      @cable_scratch = +"" # the same for Channel#transmit
      @stream_conns = [Connection.new(-1, 0)] # connections writing a streamed body
      @stream_conns.pop
      # A supervised worker's master: if it is gone (killed -9), this
      # worker drains and exits instead of serving on unsupervised, holding
      # the port a restarted server needs.
      @master = config.workers > 0 && id == 0 ? Native.rusp_getppid : 0
      # A forked worker under a niced parent: back to the parent's priority
      # (see Native.rusp_restore_priority).
      Native.rusp_restore_priority if @master > 1 && !Native::INTERPRETED
      # Parked requests (park.rb): one loop per process only.
      @park_runq = ParkedRequest.list # woken, resumed in this order
      @park_runq_spare = ParkedRequest.list
      @park_timers = ParkedRequest.list # sleeping, in the order they were set
      @park_timers_spare = ParkedRequest.list
      @park_n = 0 # parked requests not yet answered
      @park_waited = 0 # us waited for events with requests parked (busy for el_tick)
      @wait_ms = 100 # how long the poller may sleep
      @park_sc_pool = [+""] # scratch buffers of parked requests, reused
      @park_sc_pool.pop
      @park_sc_last = nil
      $rusp_park_on = id == 0 && config.threads <= 1 && Rusp.park_requests?
      $rusp_loop = self if id == 0
    end

    # Runs until shutdown. Let it crash: an error at loop level (outside
    # any one connection; Rusp.crash!) is logged with its backtrace, this
    # loop's connections are closed, and the worker exits with
    # Memory::CRASH_STATUS, so the supervisor replaces it with a fresh fork
    # of the master, whose state is pristine (the master serves nothing).
    # An exception in a request is still that request's 500, and one that
    # escapes a connection closes that connection only (serve_forever).
    # RUSP_LOOP_RESTART=1 restarts the loop in place instead, keeping the
    # process (for setups that cannot afford a fork); Rusp.crash! ends the
    # process either way.
    LOOP_RESTART = ENV["RUSP_LOOP_RESTART"] == "1"

    def run
      while true
        begin
          serve_forever
          break
        rescue Crash => e
          crashed(e)
          break
        rescue => e
          unless LOOP_RESTART && @cfg.workers > 0
            crashed(e)
            break
          end
          Rusp.log_error(e, "event loop #{@id} crashed; restarting it (RUSP_LOOP_RESTART=1)")
          close_all(true) # the hub socket pair survives: it cannot be reopened
          Native.rusp_close(@pfd) if @pfd >= 0
          @pfd = -1
          @accepting = true
          break if Rusp.stopping?
        end
      end
      close_all
    end

    def crashed(e)
      how = @cfg.workers > 0 ? "the worker exits and the supervisor starts a fresh one" : "the server stops"
      Rusp.log_error(e, "event loop #{@id} crashed; #{how}")
      $rusp_exit_status = Memory::CRASH_STATUS
    end

    #: () -> String
    def self.date_lines
      "Server: Rusp\r\nDate: " + Time.now.httpdate + "\r\n"
    end

    private

    def serve_forever
      @pfd = Native.rusp_poller
      raise Error, "could not create poller" if @pfd < 0
      @listening = false
      if @el
        el_join
      else
        listen(true)
      end
      hub_fd = $rusp_hub_fd
      if @id == 0 && hub_fd && hub_fd >= 0
        h = @hub
        if h.nil?
          h = Connection.new(hub_fd, Native.rusp_now_ms)
          h.kind = Connection::KIND_HUB
          track(h)
          @hub = h
        end
        h.write_wait = false # a restarted loop has a new poller
        Native.rusp_watch(@pfd, hub_fd, 0)
        hub_join
      end
      el_check(Native.rusp_now_ms) if @el
      # (what the master's boot and this worker's own start touched)
      Native.rusp_text_release if Native::TEXT_RELEASE && @cfg.threads <= 1 && Native.rusp_text_open == 1
      SupervisionNative.rusp_sv_wbeat($rusp_sv_base, @sv_slot, Native.rusp_now_ms) if @sv_slot >= 0 # (accepting from now on)
      gc_asked = false # (at most one request per idle moment)
      while true
        interp = Native::INTERPRETED
        if interp
          n = Native.rusp_wait_ev(@pfd, MAX_EVENTS, 100)
        elsif !gc_asked && Native.rusp_gc_due(GC_IDLE_PCT) == 1
          # A collection is half due: if nothing is ready right now, have it
          # run here, between requests (at this loop's back-edge), instead
          # of in the middle of the next one.
          n = Native.rusp_wait(@pfd, @events, MAX_EVENTS, 0)
          if n == 0
            Native.rusp_gc_request
            gc_asked = true
            next
          end
        elsif @park_n > 0
          # Waiting with requests parked on the database is this loop's
          # work, as a blocking read would be: it does not count as idle
          # for the elastic controller (el_tick), or a loop serving parked
          # requests would look unloaded and the active workers -- with them
          # the database connections in use -- would stay few.
          w0 = Native.rusp_waited_us
          t = @wait_ms
          t = sh_wait_ms(t) if @dup_n > 0 || @sh_n > 0 || !@lent.empty?
          n = Native.rusp_wait(@pfd, @events, MAX_EVENTS, t)
          @park_waited += Native.rusp_waited_us - w0
        else
          t = @el_gated ? 2 : idle_wait_ms
          t = sh_wait_ms(t) if @dup_n > 0 || @sh_n > 0 || !@lent.empty?
          n = Native.rusp_wait(@pfd, @events, MAX_EVENTS, t)
        end
        @idle_waits = n == 0 ? @idle_waits + 1 : 0
        gc_asked = false
        now = Native.rusp_now_ms
        @pass_ms = now
        tick(now) if now >= @next_tick
        i = 0
        ev = @events
        bf = @by_fd
        $rusp_in_pass = @batch
        while i < n
          # One rescue frame per wake-up, not per event: an error closes the
          # connection whose event raised it, and the pass goes on.
          c = nil
          fd = -1
          begin
            while i < n
              if interp
                e = Native.rusp_ev(i)
                fd = e & 0xffffffff
                kind = e >> 32
              else
                fd = ev.get_value(:s32, i * 8)
                kind = ev.get_value(:s32, i * 8 + 4)
              end
              c = nil
              if fd == @lfd || (fd <= @lfd_max && @lfds.include?(fd))
                accept_all(fd, now) if @accepting
              elsif fd >= 0 && fd < bf.size
                c = bf[fd]
                if c
                  if c.sh_slot >= 0
                    sh_event(c, kind, now)
                  else
                    flush(c) if (kind & 2) != 0 && c.write_wait
                    readable(c, now) if (kind & 5) != 0 && bf[fd].equal?(c)
                  end
                end
              end
              i += 1
            end
          rescue => e
            # Fault isolation: one connection's failure is its own.
            $rusp_defer_broadcasts = false if RUSP_WEBSOCKETS # (see process)
            Rusp.log_error(e, "connection #{fd}")
            close(c) if c
            i += 1
          end
        end
        # Other workers held up with requests waiting on their connections:
        # served here, within the pass.
        sh_look(now) if @dup_n > 0 && @accepting
        sh_lent_check unless @lent.empty?
        $rusp_in_pass = false
        batch_release if @batch && (Rusp.write_batch_open? || !@batch_held.empty?)
        # (after the pass's COMMIT: a parked write that runs again opens its
        # own transaction, outside the batch)
        park_pass(now) if @park_n > 0
        uncork unless @corked.empty?
        pass_release(false, false) if @passed_head < @passed_fd.size
        if @el_gated && now >= @el_gate_next
          # (every 2 ms at most: under load a pass takes microseconds, and
          # a poll and a board read on each one cost the busy loop)
          @el_gate_next = now + 2
          if el_gate_ok
            @el_gated = false
            listen(@el_mine)
          elsif Memory.rusp_fd_wait(@lfd, 0) == 1
            # Connections waiting in the listen queue while this worker is
            # off it: the workers on it are not keeping up (starved of a
            # core on a loaded machine: at 50,000 connects 8,754 failed).
            # Take a few anyway.
            @el_rescue = true
            accept_all(@lfd, now)
            @el_rescue = false
          end
        end
        bp_update(now) if RUSP_WEBSOCKETS && (@bp_local || !@ws_waiting.empty? || !@bp_conns.empty?)
        # (a draining loop waits for its parked requests too, but not past
        # the drain deadline)
        return if !@accepting && ((@park_n == 0 && @conns.size <= (@hub ? 1 : 0) + (@inbox ? 1 : 0)) || now >= @drain_deadline)
      end
    end

    # Takes the listener into (or out of) this loop's poller.
    #: (bool) -> void
    def listen(on)
      return if on == @listening
      @listening = on
      ElasticNative.rusp_el_set_listening($rusp_el_base, $rusp_hub_slot, on ? 1 : 0) if @el
      watch_listeners(on ? 3 : 4)
    end

    #: (Integer) -> void
    def watch_listeners(mode)
      Native.rusp_watch(@pfd, @lfd, mode)
      @lfds.each { |x| Native.rusp_watch(@pfd, x, mode) }
    end

    #: (Integer, Integer) -> void
    def accept_all(lfd, now)
      # Accept balance: macOS wakes every loop waiting on the shared
      # listener and the first to call accept wins (at 10k connections
      # workers held 452 to 1,464 each). A worker past the accepting
      # workers' mean plus a little leaves the listener to the others and
      # looks again within 2 ms (serve_forever), so that the least loaded
      # one is never left waiting on a stale count. (Handing the connection
      # on instead slowed accepts enough to overflow the listen queue.)
      left = @accept_batch
      if @el_rescue
        left = 8
      elsif @el && @el_acc_n > 1
        # (up to 64 at a time while within the share: one per wake-up
        # emptied the listen queue too slowly for a burst of thousands)
        conns = @conns.size - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
        left = ElasticNative.rusp_el_room($rusp_el_base, $rusp_hub_slot, conns, @el_acc_mask)
        if left <= 0
          # Over its share: off the listener while another accepting worker
          # is on it (looking again within 2 ms); never the last one off
          # (that left nobody accepting for a while on a loaded machine:
          # 17,426 of 50,000 connects failed).
          if ElasticNative.rusp_el_others_listening($rusp_el_base, @el_acc_mask, $rusp_hub_slot) > 0
            @el_gated = true
            listen(false)
            return
          end
          left = 1
        end
        left = 64 if left > 64
      end
      if Native::INTERPRETED
        while left > 0
          fd = Native.rusp_accept(lfd)
          return if fd < 0
          left -= 1
          if @conns.size >= @cfg.max_connections
            Native.rusp_close(fd)
            next
          end
          c = Connection.new(fd, now)
          track(c)
          # The kernel can refuse the registration (out of memory with
          # 100k+ sockets): a connection the poller never reports would hang.
          close(c) if Native.rusp_watch(@pfd, fd, 0) < 0
        end
      else
        # Accepted and registered in C, up to 64 at a time: one native call
        # and one kevent per batch (a refused registration comes back as
        # -(fd + 1): that connection is closed, it would never be read).
        buf = @acc_buf
        while left > 0
          want = left > 64 ? 64 : left
          n = Native.rusp_accept_batch(lfd, @pfd, buf, want)
          return if n <= 0
          left -= n
          i = 0
          while i < n
            fd = buf.get_value(:s32, i * 4)
            i += 1
            if fd < 0
              Native.rusp_close(-fd - 1)
            elsif @conns.size >= @cfg.max_connections
              Native.rusp_close(fd)
            else
              track(Connection.new(fd, now))
            end
          end
          return if n < want # the listen queue is empty
        end
      end
      # Alone on the listener and past Elastic::SPREAD_AT: let the others
      # in now (el_check wakes them), not at the next tick.
      if @el && @el_acc_n <= 1 && @conns.size >= Elastic::SPREAD_AT
        el_gate_ok
        el_check(now)
      end
      # Full of HTTP connections (Elastic::HTTP_FULL): say so now, not at
      # the next tick, so the next worker takes the rest of a burst.
      el_full if @el && @conns.size - @n_ws >= Elastic::HTTP_FULL && @accept_batch > 1
    end

    #: (Rusp::Connection) -> void
    def track(c)
      fd = c.fd
      bf = @by_fd
      bf << nil while bf.size <= fd
      bf[fd] = c
      @conns[fd] = c
    end

    #: (Rusp::Connection, Integer) -> void
    def readable(c, now)
      if c.kind >= Connection::KIND_INBOX
        if c.kind == Connection::KIND_INBOX
          el_receive(now) # datagrams carrying descriptors: not a plain read
        else
          park_fd_event(c) # a database socket parked requests wait on
        end
        return
      end
      if Native::INTERPRETED
        got = Native.rusp_read_bin(c.fd, READ_SIZE)
        r = Native.rusp_read_res
      else
        got = NO_BYTES
        r = Native.rusp_read(c.fd, @rbuf, READ_SIZE)
      end
      return if r == -1
      if r <= 0
        close(c)
        return
      end
      # A connection waiting to write is timed from its last write
      # progress (flush), not from what it sends: a client that pipelines,
      # never reads, and trickles a byte now and then kept its queued
      # output (up to MAX_PENDING_OUT) alive forever.
      c.last_ms = now unless c.write_wait
      if RUSP_WEBSOCKETS && c.kind == Connection::KIND_WEBSOCKET
        @rbuf.set_string(got, 0) if Native::INTERPRETED # frames are parsed in @rbuf
        ws_read(c, r)
        # Its own replies leave now, uncorked at the end of the
        # message handler: the client can send its next message while this
        # pass reads the other sockets (the same one write either way).
        # What went to other sockets (broadcasts) stays corked for the pass.
        if c.corked && !c.write_wait && live?(c)
          c.corked = false
          ws_flush(c)
        end
        return
      end
      c.head_ms = now if c.inbuf.empty? # a new request starts (see tick)
      chunk = Native::INTERPRETED ? got : @rbuf.get_string(0, r)
      # A partial request grows in place (a non-empty inbuf is always this
      # connection's own String): `inbuf + chunk` copied the whole buffer on
      # every read, so a body sent in small segments cost quadratic time
      # (8 MB in 100-byte writes: 23 s of CPU). See docs/security.md.
      data = c.inbuf.empty? ? chunk : (c.inbuf << chunk)
      if c.kind == Connection::KIND_HUB
        hub_process(c, data)
        return
      end
      # Responses still waiting for the socket to take them: no new ones
      # are made until they have gone (as a server that awaits its write
      # before reading on). Answering more while the client is not reading
      # grew a buffer per connection up to MAX_PENDING_OUT -- a gigabyte
      # over 1,024 pipelining connections -- and every request waited
      # behind it.
      c.paused = true if c.write_wait && c.kind == Connection::KIND_HTTP
      if c.paused || c.closing || c.parked
        # Output is backed up: hold the bytes (bounded) until it drains.
        if data.bytesize > @cfg.max_body_bytes + @cfg.max_header_bytes
          close(c)
        else
          c.inbuf = data
        end
        return
      end
      process(c, data)
    end

    # Parses and answers every complete request in `data` (pipelining),
    # writing all responses with a single write.
    #: (Rusp::Connection, String) -> void
    def process(c, data)
      @worked = true
      off = 0
      out = c.out
      if out.empty? && c.out_off == 0
        out = @http_out
        out.clear
        out.force_encoding(Encoding::UTF_8) # an upgrade left it binary
        c.out = out
      end
      len = data.bytesize
      draining = !@accepting
      while off < len
        start = off
        req = @parser.parse(data, off)
        if req.nil?
          st = @parser.status
          break if st == 1
          error_to(out, st)
          c.closing = true
          off = len
          break
        end
        off = @parser.next_off
        req.fd = c.fd
        req.rusp_scratch = @scratch
        req.rusp_view_scratch = @view_scratch
        @work += 1
        if RUSP_WEBSOCKETS && @app.cable_enabled && @app.cable_path?(req.path)
          unless Rusp.cable_origin_allowed?(req.header("origin"), req.header("host"))
            error_to(out, 403) # cross-site WebSocket hijacking (lib/rusp/security/origin.rb)
            c.closing = true
            off = len
            break
          end
          # The first request on the connection, nothing written yet: the
          # socket and its bytes may go to the worker whose turn it is.
          return if start == 0 && out.empty? && @el && ws_hand_off(c, data)
          if upgrade(c, req, out)
            # Frames pipelined behind the handshake are read as if they
            # had arrived on their own.
            c.inbuf = off < len ? data.byteslice(off, len - off).to_s : WS_NO_INPUT
            flush(c)
            ws_read(c, 0) if !c.inbuf.empty? && live?(c)
            return
          end
          error_to(out, 400)
          c.closing = true
          off = len
          break
        end
        keep = req.keep_alive && !draining
        if $rusp_park_on
          # (the request's own stack and everything else of parking live in park.rb)
          response = park_call(c, req, keep)
          if response.nil?
            # Parked: what came before it is answered now, what follows
            # waits behind it (park_finish).
            c.inbuf = off >= len ? Connection::NO_INPUT : data.byteslice(off, len - off).to_s
            flush(c)
            return
          end
        elsif RUSP_WEBSOCKETS
          # Broadcasts made while the request runs go out after its
          # response (Rusp.deliver_deferred_broadcasts, below). No
          # begin/ensure here: that was a setjmp and an unwind save per
          # request. App#call rescues what an action raises; anything that
          # still escapes lands in serve_forever's rescue, which clears
          # the flag.
          $rusp_defer_broadcasts = true
          response = @app.call(req)
          $rusp_defer_broadcasts = false
        else
          response = @app.call(req)
        end
        st = response.stream
        unless st.nil?
          # A streamed body: the head now, the body as the stream makes it;
          # requests pipelined behind it wait until it ends.
          stream_start(c, st, response, req, keep, out)
          break
        end
        write_response(out, req, response, keep)
        unless keep
          c.closing = true
          off = len
          break
        end
        if out.bytesize >= MAX_PENDING_OUT
          c.paused = true
          break
        end
      end
      # Nothing consumed: keep the String itself (no copy; it grows in place).
      c.inbuf = off >= len ? Connection::NO_INPUT : (off == 0 ? data : data.byteslice(off, len - off))
      if $rusp_in_pass && Rusp.write_batch_open?
        # Answers written while the pass's transaction is open go out after
        # its COMMIT (batch_release), from a buffer of their own.
        c.out = out.byteslice(0, out.bytesize).to_s if out.equal?(@http_out)
        unless c.held
          c.held = true
          @batch_held.push(c)
        end
        return
      end
      # Subscribers that are behind: the answer and its broadcasts wait
      # (bp_hold), so a closed-loop writer cannot outrun the readers.
      return if RUSP_WEBSOCKETS && !$rusp_deferred_streams.empty? && @batch_held.empty? && bp_hold(c, out)
      flush(c)
      # (not while answers of this pass are held for its group commit: the
      # broadcasts of their writes go out after them, in batch_release)
      Rusp.deliver_deferred_broadcasts if RUSP_WEBSOCKETS && !$rusp_deferred_streams.empty? && @batch_held.empty?
    end

    # The end of a pass with group commit: COMMIT, then send the answers it
    # held and the broadcasts it made (or, if the commit failed, close those
    # connections unanswered and drop the broadcasts).
    def batch_release
      # what after-commit callbacks broadcast waits for the held answers:
      # the client that wrote hears its own answer before the broadcast of
      # its write, as without group commit (EventLoop#process)
      $rusp_defer_broadcasts = RUSP_WEBSOCKETS
      ok = Rusp.write_batch_commit
      $rusp_defer_broadcasts = false
      ok = false if Rusp.write_batch_failed?
      list = @batch_held
      if ok && RUSP_WEBSOCKETS && !$rusp_deferred_streams.empty? && bp_behind($rusp_deferred_streams)
        # Subscribers are behind (bp_hold): the batch's answers wait, then
        # its broadcasts, in that order.
        last = -1
        i = 0
        while i < list.size
          last = i if live?(list.at(i))
          i += 1
        end
        if last >= 0
          i = 0
          while i < list.size
            c = list.at(i)
            c.held = false
            # (the last one carries the broadcasts: they follow every answer)
            bp_park(c, i == last) if live?(c)
            i += 1
          end
          list.clear
          return
        end
      end
      i = 0
      n = list.size
      while i < n
        c = list.at(i)
        c.held = false
        if live?(c)
          if ok
            flush(c) unless c.write_wait
            sh_settle(c) if c.sh_slot >= 0 && live?(c)
          else
            close(c)
          end
        end
        i += 1
      end
      list.clear
      if RUSP_WEBSOCKETS && !$rusp_deferred_streams.empty?
        if ok
          Rusp.deliver_deferred_broadcasts
        else
          $rusp_deferred_streams.clear
          $rusp_deferred_payloads.clear
        end
      end
    end

    # The output buffer is UTF-8 text; pipelined responses share it. A
    # binary body (a file) is appended as UTF-8-tagged bytes, so it never
    # meets another response's non-ASCII text with a different encoding.
    # (`encoding == BINARY` is a flag test; comparing two Encoding objects
    # went through boxed equality.)
    #: (String, Rusp::Request, Rusp::Response, bool) -> void
    def write_response(out, req, response, keep)
      body = response.rusp_raw_body
      if body.encoding == Encoding::BINARY && !body.ascii_only?
        response.body = body.dup.force_encoding(Encoding::UTF_8)
      end
      unless keep && !req.head? && response.write_common_to(out, head_blocks)
        response.write_to(out, @date, keep, req.head?)
      end
      # One large response does not pin its size in the scratch buffers.
      @scratch = +"" if @scratch.bytesize > SCRATCH_KEEP
      @view_scratch = +"" if @view_scratch.bytesize > SCRATCH_KEEP
    end

    #: (Rusp::Connection) -> void
    def flush(c)
      return ws_flush(c) if RUSP_WEBSOCKETS && c.kind == Connection::KIND_WEBSOCKET
      return hub_flush_out if c.kind == Connection::KIND_HUB
      out = c.out
      total = out.bytesize
      fd = c.fd
      start = c.out_off
      while c.out_off < total
        # Every argument a plain local: then Spinel hands C the String's
        # own bytes. With an expression among them it passed a copy of the
        # whole output buffer, made for every write.
        off = c.out_off
        len = total - off
        w = Native.rusp_write(fd, out, off, len)
        if w == -1 || w == -3
          # Still blocked, but the socket took some: that is progress
          # (sweep_check times a waiting connection from it).
          c.last_ms = Native.rusp_now_ms if c.write_wait && off > start
          http_keep_rest(c, out, off, total)
          write_blocked(c, w == -3)
          return
        end
        if w < 0
          close(c)
          return
        end
        c.out_off += w
      end
      # Written: the connection holds no buffer while idle.
      c.out = Connection::NO_OUTPUT
      @http_out = +"" if out.equal?(@http_out) && total > 1024 * 1024 # a huge burst: let it go
      c.out_off = 0
      if c.write_wait
        c.write_wait = false
        c.last_ms = Native.rusp_now_ms
        Native.rusp_watch(@pfd, c.fd, 2)
      end
      if c.closing
        close(c)
      elsif c.paused && !c.parked
        st = c.stream
        if st.nil?
          c.paused = false
          pending = c.inbuf
          process(c, pending) unless pending.empty?
        elsif !st.busy
          stream_continue(c, st)
        end
      end
    end

    # ---- streamed bodies (lib/rusp/server/stream.rb) ------------------------------

    #: (Rusp::Connection, Rusp::BodyStream, Rusp::Response, Rusp::Request, bool, String) -> void
    def stream_start(c, st, response, req, keep, out)
      if st.length < 0 && req.version != "HTTP/1.1"
        st.raw = true # HTTP/1.0: no chunked encoding; the body ends with the connection
        keep = false
      end
      st.keep = keep
      response.write_stream_head(out, @date, keep, st)
      if req.head?
        st.abort
      else
        st.conn = c
        st.adopt(self)
      end
      c.stream = st
      c.paused = true
      @stream_conns << c
    end

    # The socket took everything so far: more from the stream, while it
    # is ready and the socket keeps up. After a few rounds the poller
    # brings it back (other connections get their turn); a stream that
    # waits is woken by the tick (stream_tick) or a broadcast.
    #: (Rusp::Connection, Rusp::BodyStream) -> void
    def stream_continue(c, st)
      st.busy = true
      rounds = 0
      while live?(c) && c.stream.equal?(st)
        if st.done
          st.busy = false
          stream_finish(c, st)
          return
        end
        now = Native.rusp_now_ms
        break unless st.ready?(now)
        if rounds == 8
          c.write_wait = true
          Native.rusp_watch(@pfd, c.fd, 1)
          break
        end
        out = c.out
        if out.empty? && c.out_off == 0
          out = @http_out
          out.clear
          c.out = out
        end
        st.pump(out)
        c.last_ms = now
        @worked = true
        flush(c)
        break if c.write_wait
        rounds += 1
      end
      st.busy = false
    end

    #: (Rusp::Connection, Rusp::BodyStream) -> void
    def stream_finish(c, st)
      c.stream = nil
      @stream_conns.delete(c)
      if st.failed || !st.keep
        close(c)
        return
      end
      c.paused = false
      pending = c.inbuf
      process(c, pending) unless pending.empty?
      sh_settle(c) if c.sh_slot >= 0 && live?(c)
    end

    # The connection closed under a stream: the producer stops (a
    # streaming action sees ClientDisconnected where it waits).
    #: (Rusp::Connection) -> void
    def stream_gone(c)
      st = c.stream
      c.stream = nil
      @stream_conns.delete(c)
      st.abort if st && !st.done
    end

    # From the tick: streams whose wait is over get pumped at the end of
    # this pass.
    #: (Integer) -> void
    def stream_tick(now)
      @stream_conns.each do |c|
        st = c.stream
        cork(c) if st && !st.busy && !c.write_wait && !st.done && st.ready?(now)
      end
    end

    # The socket takes no more for now: wait until it drains (the poller
    # says when), or -- the kernel out of network buffers (ENOBUFS), which
    # no readiness event announces -- retry from the next tick. Either
    # way the bytes stay queued and the connection stays open.
    #: (Rusp::Connection, bool) -> void
    def write_blocked(c, nobufs)
      return if c.write_wait
      c.write_wait = true
      if RUSP_WEBSOCKETS && c.kind == Connection::KIND_WEBSOCKET
        # Waiting from now: the write timeout and the stalled test count
        # from here (or from its last progress, ws_flush), not from the last
        # time the client sent anything.
        c.last_ms = @pass_ms
        unless c.held
          c.held = true # (on a WebSocket: listed in @ws_waiting)
          @ws_waiting.push(c)
        end
      end
      # (A refused registration is retried from the tick, like ENOBUFS.)
      @nobufs.push(c) if nobufs || Native.rusp_watch(@pfd, c.fd, 1) < 0
    end

    # Ten times a second: writes that met ENOBUFS go again.
    def retry_nobufs
      list = @nobufs
      @nobufs = ConnList.new
      i = 0
      while i < list.size
        c = list.at(i)
        i += 1
        next unless c.write_wait && live?(c)
        c.write_wait = false
        @io_retries += 1 if IO_STATS
        flush(c)
      end
    end

    # RUSP_IO_STATS=1: once a second, what this loop's writes met (a
    # profiling aid; off by default, the counters are not touched then).
    IO_STATS = ENV["RUSP_IO_STATS"] == "1"
    # Sockets a loop writes a shared (broadcast) frame to per pass; the
    # rest go 1 ms later. 0: no limit. (uncork)
    FANOUT_BURST = (ENV["RUSP_FANOUT_BURST"] || "512").to_i

    #: () -> void
    def io_stats_log
      Rusp.log("io worker #{$rusp_hub_slot}: shared writes #{@io_writes}, partial/EAGAIN #{@io_partial}, ENOBUFS #{@io_nobufs}, ENOBUFS retries #{@io_retries}, waiting #{@ws_waiting.size}, nobufs list #{@nobufs.size}, conns #{@conns.size}")
      @io_writes = 0
      @io_partial = 0
      @io_nobufs = 0
      @io_retries = 0
    end

    # A partial write from the loop's buffer: the rest moves into a buffer
    # of the connection's own, so the loop's is free for the next one.
    #: (Rusp::Connection, String, Integer, Integer) -> void
    def http_keep_rest(c, out, off, total)
      return unless out.equal?(@http_out)
      c.out = out.byteslice(off, total - off).to_s
      c.out_off = 0
    end

    # Response#write_common_to's head blocks, rebuilt with the Date line or
    # when the security headers change.
    #: () -> Array[String]
    def head_blocks
      hb = @hb
      return hb if @hb_date.equal?(@date) && @hb_sec.equal?($rusp_security_headers)
      hb = Response.head_blocks(@date)
      @hb = hb
      @hb_date = @date
      @hb_sec = $rusp_security_headers
      hb
    end

    def error_to(out, code)
      r = Response.new
      r.status = code
      r.body = (REASONS[code] || "Error") + "\n"
      r.write_to(out, @date, false, false)
    end

    # Is `c` still one of this loop's open connections? (Its fd may have
    # been closed and reused by a newer connection.)
    #: (Rusp::Connection) -> bool
    def live?(c)
      fd = c.fd
      fd >= 0 && fd < @by_fd.size && @by_fd[fd].equal?(c)
    end

    def close(c)
      return unless live?(c)
      # (shared: unless another worker holds it right now)
      return if c.sh_slot >= 0 && !sh_closing(c)
      stream_gone(c) unless c.stream.nil?
      @conns.remove(c.fd)
      @by_fd[c.fd] = nil
      Native.rusp_close(c.fd)
      if RUSP_WEBSOCKETS && c.kind == Connection::KIND_WEBSOCKET
        @n_ws -= 1
        cable_disconnected(c)
      end
      @hub = nil if c.kind == Connection::KIND_HUB
      @inbox = nil if c.kind == Connection::KIND_INBOX
    end

    def close_all(keep_hub = false)
      pass_release(true, false)
      hub = @hub
      inbox = @inbox
      sh_drop_dups
      @conns.each_value do |c|
        sh_closing(c) if c.sh_slot >= 0
        Native.rusp_close(c.fd) unless keep_hub && (c.kind == Connection::KIND_HUB || c.kind == Connection::KIND_INBOX)
      end
      @lent.clear
      @sh_n = 0
      @conns.clear
      @by_fd.clear
      @n_ws = 0
      if keep_hub && hub
        track(hub)
      else
        @hub = nil
      end
      if keep_hub && inbox
        track(inbox)
      else
        @inbox = nil
      end
    end

    # Housekeeping, ten times a second: the Date header, idle and slow
    # clients (slowloris), stuck writers, and graceful shutdown.
    def tick(now)
      @next_tick = now + 100
      pass_release(false, true) if @passed_head < @passed_fd.size
      ping_riders_send(now) if RUSP_WEBSOCKETS && @ping_riders_head < @ping_riders.size
      SupervisionNative.rusp_sv_wbeat($rusp_sv_base, @sv_slot, now) if @sv_slot >= 0
      retry_nobufs unless @nobufs.empty?
      hub_tick unless @hub.nil?
      el_tick(now) if @el
      stream_tick(now) unless @stream_conns.empty?
      sh_tick(now) if @dup_n > 0 || @sh_n > 0 || !@lent.empty?
      Rusp.cable_db_poll(self, now) if $rusp_cable_db && @id == 0 # broadcasts from other servers (database adapter)
      Telemetry.tick(now) if $rusp_telemetry # telemetry hook: process stats, heartbeat
      sec = Time.now.to_i
      if sec != @date_sec
        @date_sec = sec
        @date = EventLoop.date_lines
        io_stats_log if IO_STATS
        @app.tick(sec) # once a second: maintenance mode (rusp/support/maintenance)
        @quiet_secs = @worked ? 0 : @quiet_secs + 1
        if @gc_idle_kb > 0 && @worked != @gc_busy
          @gc_busy = @worked
          Native.rusp_gc_floor_kb(@worked ? GC_BUSY_KB : @gc_idle_kb)
        end
        if @worked
          @worked = false
          @release_step = 3
        elsif @release_step == 3
          # Quiet after a burst. Dead Strings still own their (page-sized)
          # buffers until the GC sweeps them, and nothing allocates while
          # idle, so ask for a collection now (it runs at the next allocation)...
          @release_step = 2
          # The loop's own buffers keep the size the burst grew them to (a
          # large page, a long JSON, pipelined answers): fresh, small ones,
          # and the old ones become garbage for this collection.
          @http_out = +""
          @scratch = +""
          @cable_scratch = +""
          @out_pool.clear
          GC.start
        elsif @release_step == 2
          @release_step = 1
        elsif @release_step == 1
          # ...and two seconds later hand the freed pages back to the OS, so
          # RSS falls back instead of staying at the burst's peak (glibc:
          # malloc_trim; macOS 27's allocator keeps them, see native.rb).
          @release_step = 0
          Native.rusp_malloc_release
          # and the text pages the burst ran through
          Native.rusp_text_release if Native::TEXT_RELEASE && @cfg.threads <= 1
        end
        if @el_verbose && @sh_served != @sh_logged
          @sh_logged = @sh_served
          Rusp.log("elastic: worker #{$rusp_hub_slot} has served #{@sh_served} request(s) on other workers' connections " \
                   "")
        end
        budget_check(now) if @err_budget > 0 && @accepting
        memory_cap_check(now) if @max_kb > 0 && @accepting
        recycle_check(now) if @recycle_at > 0 && @quiet_secs >= @recycle_at && @accepting
        retire_check(now) if @retire_at > 0 && @quiet_secs >= @retire_at && @accepting
      end
      if @accepting && Rusp.stopping?
        @accepting = false
        el_leave if @el
        watch_listeners(4)
        @drain_deadline = now + @cfg.shutdown_grace_ms
        doomed = []
        @conns.each_value do |c|
          if RUSP_WEBSOCKETS && c.kind == Connection::KIND_WEBSOCKET
            # Tell cable clients to reconnect (to the next process).
            out = ws_out(c)
            out << WS_RESTART
            out << WS_GOING_AWAY
            c.closing = true
          elsif c.kind == Connection::KIND_HTTP && c.inbuf.empty? && c.out.empty?
            doomed << c
          end
        end
        doomed.each { |c| close(c) }
      end
      if now >= @next_sweep
        @next_sweep = now + 1000
        if @master > 1 && @accepting && Native.rusp_getppid != @master
          Rusp.log("the master (pid #{@master}) is gone; draining")
          $rusp_stopping = true
        end
      end
      # A tick that came late (the loop slept through an idle second, see
      # idle_wait_ms) does the housekeeping of every tick it skipped, so
      # each connection is still looked at once a second.
      slices = @last_tick > 0 ? (now - @last_tick) / 100 : 1
      slices = 1 if slices < 1
      slices = TICKS_PER_SWEEP if slices > TICKS_PER_SWEEP
      @last_tick = now
      while slices > 0
        sweep_slice(now)
        slices -= 1
      end
    end

    # How long the loop may sleep: 100 ms (the tick) normally; a second
    # once it has been idle for a second and nothing needs the tick sooner
    # -- no heartbeat due on WebSockets, no stream, no write waiting for
    # buffers, no broadcast queued or polled for -- so a quiet server
    # wakes once a second per loop, not ten times. Any event brings the
    # 100 ms tick back at once.
    #: () -> Integer
    def idle_wait_ms
      return 1 unless @corked.empty? # (paced fan-out still to send: uncork)
      w = @wait_ms
      return w if @passed_head < @passed_fd.size # (passed descriptors to close: pass_release)
      return w if @idle_waits < 10 || !@accepting
      return w if RUSP_WEBSOCKETS && PING_MS > 0 && @n_ws > 0
      return w unless @nobufs.empty? && @stream_conns.empty? && !@hub_pending && !$rusp_cable_db
      return w if RUSP_WEBSOCKETS && (@bp_local || !@ws_waiting.empty? || !@bp_conns.empty?)
      1000
    end

    # The cable heartbeat interval (default 3 s; the stock client calls a
    # connection stale after 6 s without one). RUSP_CABLE_PING_MS=0: off.
    PING_MS = (ENV["RUSP_CABLE_PING_MS"] || "3000").to_i
    # Most of a 100 ms tick the heartbeat may take (see ping_round).
    PING_BUDGET_MS = (ENV["RUSP_CABLE_PING_BUDGET_MS"] || "10").to_i
    # How long a heartbeat waits to ride on a socket's next frame
    # (ping_round): the gap between two stays under 4 s against the stock
    # client's 6 s.
    PING_RIDE_MS = 500
    TICKS_PER_SWEEP = 10 # ticks of 100 ms: every connection checked once a second

    # One tick's share of the housekeeping. Each connection is looked at
    # once a second (timeouts, slow consumers) and pinged once every
    # PING_MS, a slice of the table at a time: with 100,000 sockets a full
    # pass every second (and a ping to every one at once every three) held
    # the loop for tens of milliseconds, and broadcasts queued behind it.
    #: (Integer) -> void
    def sweep_slice(now)
      t = @conns
      slots = t.slot_count
      return if slots == 0
      # Tick k of a round of T covers slots [slots*k/T, slots*(k+1)/T): each
      # connection once per round whatever the table's size. (A cursor
      # advancing slots/T + 1 a tick went round in far fewer ticks when the
      # table was small: with 20 slots it pinged every socket every 2 s, with
      # one slot every 100 ms -- a client that reads until 1.5 s of quiet
      # never returned.)
      k = @sweep_at
      k = 0 if k >= TICKS_PER_SWEEP
      @sweep_at = k + 1 >= TICKS_PER_SWEEP ? 0 : k + 1
      from = slots * k / TICKS_PER_SWEEP
      to = slots * (k + 1) / TICKS_PER_SWEEP
      pinging = false
      if RUSP_WEBSOCKETS && PING_MS > 0
        pticks = PING_MS / 100
        pticks = 1 if pticks < 1
        # The round owes a tick's share of the table (the whole of it every
        # PING_MS); what a tick could not send within its time budget is
        # owed to the next ones, at most one round's worth.
        # (slots/pticks a tick exactly, the remainder carried: one socket
        # is pinged every PING_MS, not every tick)
        acc = @ping_acc + slots
        owed = @ping_owed + acc / pticks
        @ping_acc = acc % pticks
        owed = slots if owed > slots
        @ping_owed = owed
        pinging = true
        sec = @date_sec
        if sec != @ping_sec || @ping_frame.empty?
          @ping_sec = sec
          @ping_frame = WS.frame(1, "{\"type\":\"ping\",\"message\":#{sec}}").freeze
        end
      end
      doomed = nil
      if RUSP_WEBSOCKETS && @cfg.ws_idle_timeout_ms <= 0 && @conns.size - @n_ws - (@hub ? 1 : 0) - (@inbox ? 1 : 0) == 0
        # Only WebSockets here and no idle timeout for them
        # (RUSP_WS_IDLE_TIMEOUT_MS=0): the sweep's one question is then a
        # write stuck too long, and only a socket that blocked can be one,
        # so the list of those is walked (once a round) instead of the
        # table -- 100,000 quiet subscribers cost the sweep nothing.
        doomed = sweep_ws_waiting(now) if k == 0
      else
        share = sh_sharing?
        i = from
        while i < to
          c = t.slot(i)
          i += 1
          next if c.nil?
          reason = sweep_check(c, now)
          if reason
            doomed = ConnList.new if doomed.nil?
            doomed.push(c)
          elsif share && c.sh_slot < 0 && now - c.born_ms >= SH_AGE_MS && sh_idle?(c)
            @sh_new.push(c)
          end
        end
        sh_share unless @sh_new.empty?
      end
      ping_round(t, slots, now) if pinging
      return if doomed.nil?
      i = 0
      while i < doomed.size
        close(doomed.at(i))
        i += 1
      end
    end

    # WebSockets that blocked on a write since the last round and still
    # wait: those the write timeout or the queue cap now cut loose.
    #: (Integer) -> Rusp::ConnList?
    # (The list itself is kept by bp_update: it drops the sockets that
    # drained or closed at the end of each pass.)
    def sweep_ws_waiting(now)
      list = @ws_waiting
      return nil if list.empty?
      doomed = nil
      i = 0
      n = list.size
      while i < n
        c = list.at(i)
        i += 1
        next unless live?(c) && c.write_wait
        if sweep_check(c, now)
          doomed = ConnList.new if doomed.nil?
          doomed.push(c)
        end
      end
      doomed
    end

    # The heartbeat for the slots this tick owes, sent in batches of 16 and
    # stopped once PING_BUDGET_MS of this tick went to it: the rest waits
    # for the next tick. On loopback a send runs the receiver's TCP input
    # too, and under memory pressure one took ~250 us: the 33,000 pings a
    # second of 100,000 sockets kept all eight workers in sendto and left
    # a connect storm's handshakes unanswered. Within the budget the ping
    # interval stretches under overload instead.
    #: (Rusp::ConnTable, Integer, Integer) -> void
    def ping_round(t, slots, now)
      frame = @ping_frame
      owed = @ping_owed
      i = @ping_cursor
      i = 0 if i >= slots
      queued = 0
      seen = 0
      while owed > 0
        c = t.slot(i)
        i += 1
        i = 0 if i >= slots
        owed -= 1
        seen += 1
        if !c.nil? && RUSP_WEBSOCKETS && c.kind == Connection::KIND_WEBSOCKET && !c.ping_next && !c.closing
          if now - c.last_ms < PING_MS
            # The client sent something within the interval: an answer is
            # likely on its way, and the heartbeat goes out in the same
            # write (ws_out) instead of a syscall of its own -- 10,000
            # echoing clients took 3,300 extra writes a second otherwise.
            # Alone after PING_RIDE_MS if nothing was written meanwhile.
            c.ping_next = true
            @ping_riders.push(c)
            @ping_riders_ms << now
          elsif ping_due?(c)
            # Queued (corked) with anything else due this pass; a socket with
            # nothing else queued just points at the shared frame.
            ws_share(c, frame)
            queued += 1
          end
        end
        # Out with every 16 pings, and a look at the clock then and every
        # 64 slots (a ping_due? is a getsockopt): a send that takes a
        # millisecond under load overruns the budget by at most 16.
        if queued == 16 || seen == 64
          seen = 0
          if queued > 0
            queued = 0
            uncork
          end
          break if Native.rusp_now_ms - now >= PING_BUDGET_MS
        end
      end
      @ping_cursor = i
      @ping_owed = owed
    end

    # Heartbeats that waited PING_RIDE_MS for a frame to ride on go alone.
    #: (Integer) -> void
    def ping_riders_send(now)
      list = @ping_riders
      times = @ping_riders_ms
      n = list.size
      i = @ping_riders_head
      frame = @ping_frame
      while i < n && now - times[i] >= PING_RIDE_MS
        c = list.at(i)
        i += 1
        next unless c.ping_next
        c.ping_next = false
        ws_share(c, frame) if live?(c) && ping_due?(c)
      end
      if i >= n
        list.clear
        times.clear
        i = 0
      elsif i >= 1024 && i * 2 >= n
        j = 0
        while i < n
          list.put(j, list.at(i))
          times[j] = times[i]
          i += 1
          j += 1
        end
        list.truncate(j)
        times.pop while times.size > j
        i = 0
      end
      @ping_riders_head = i
    end

    # A socket gets the heartbeat only when nothing is on its way to it:
    # no output of ours queued or waiting for room, and the kernel's send
    # queue empty -- which also means its handshake response (the first
    # bytes it is sent) has left. A socket with data in flight has no need
    # of a ping this round. (100,000 clients connecting while pings went to
    # every socket left some of them waiting for their 101 for good.)
    #: (Rusp::Connection) -> bool
    def ping_due?(c)
      return false if c.closing || c.write_wait
      o = c.out
      return false unless o.equal?(WS_IDLE_OUT) || o.equal?(Connection::NO_OUTPUT)
      Native.rusp_unsent(c.fd) <= 0 # (-1: the platform cannot tell)
    end

    # Should the sweep close `c`?
    #: (Rusp::Connection, Integer) -> bool
    def sweep_check(c, now)
      return false if c.kind == Connection::KIND_HUB || c.kind == Connection::KIND_INBOX
      if c.sh_slot >= 0 && !c.borrowed
        # Shared: idle since its last request on any worker; not idle at
        # all while another worker holds it.
        st = ElasticNative.rusp_sh_state($rusp_el_base, c.sh_slot, c.sh_gen)
        return true if st < 0
        return false if (st & 0xff) == 2 && (st >> 8) != $rusp_hub_slot
        last = ElasticNative.rusp_sh_last($rusp_el_base, c.sh_slot)
        c.last_ms = last if last > c.last_ms
      end
      idle = now - c.last_ms
      if RUSP_WEBSOCKETS && c.kind == Connection::KIND_WEBSOCKET
        # Slow consumers: a socket that has not drained for the write
        # timeout, or whose queue passed 8 MB, is cut loose. (Only a
        # socket waiting to write can be either: an idle one costs one
        # field read here, not a look at its buffer.)
        return true if c.write_wait && (idle > @cfg.write_timeout_ms || ws_queued(c) > WS_MAX_QUEUE)
        # Idle: nothing read from it (a pong included) for the idle
        # timeout. Half way there it is sent a protocol ping, which an
        # RFC 6455 client answers by itself; a dead peer or one that holds
        # sockets open without reading is closed when the period ends.
        lim = @cfg.ws_idle_timeout_ms
        return false if lim <= 0 || idle <= lim / 2
        return true if idle > lim
        ws_share(c, WS_PROBE) unless c.closing
        return false
      end
      return idle > @cfg.write_timeout_ms if c.write_wait
      return false if c.parked # its request is waiting for the database, not for the client (park.rb)
      return !@accepting unless c.stream.nil? # a streamed body waiting for its producer is not an idle client
      return idle > @cfg.keepalive_timeout_ms || !@accepting if c.inbuf.empty?
      # idle too long, or a head still incomplete long after it began
      idle > @cfg.header_timeout_ms ||
        (now - c.head_ms > @cfg.header_total_ms && c.inbuf.byteindex("\r\n\r\n").nil?)
    end

    # More errors than the budget in the window: retire and be replaced.
    def budget_check(now)
      @err_until = now + @err_window if @err_until == 0
      n = $rusp_errors - @err_base
      if n > @err_budget
        replace_self(now, Memory::POISONED_STATUS,
                     "#{n} errors within #{@err_window / 1000}s (RUSP_WORKER_ERROR_BUDGET=#{@err_budget}): assumed poisoned")
      elsif now >= @err_until
        @err_until = now + @err_window
        @err_base = $rusp_errors
      end
    end

    def memory_cap_check(now)
      kb = Memory.footprint_kb
      return if kb <= @max_kb
      replace_self(now, Memory::MEMCAP_STATUS, "#{kb / 1024} MB, past RUSP_WORKER_MAX_MB=#{@max_kb / 1024}")
    end

    # Retires this worker to be replaced by a fresh fork: it stops accepting,
    # finishes its in-flight requests (within RUSP_SHUTDOWN_GRACE_MS) and
    # exits with `status`.
    def replace_self(now, status, why)
      Rusp.log("worker #{$rusp_hub_slot} retiring: #{why}; a fresh worker replaces it")
      $rusp_exit_status = status
      @accepting = false
      el_leave if @el
      watch_listeners(4)
      @drain_deadline = now + @cfg.shutdown_grace_ms
    end

    # Quiet, no connection, and grown past its start: stop accepting and let
    # serve_forever return; the worker exits with Memory::RECYCLE_STATUS and
    # the supervisor forks its replacement at once (see Config#recycle_mb).
    def recycle_check(now)
      return if @conns.size > (@hub ? 1 : 0) + (@inbox ? 1 : 0)
      kb = Memory.footprint_kb
      return if kb < 0 || kb - @base_kb < @recycle_kb
      Rusp.log("worker #{$rusp_hub_slot} recycled after #{@quiet_secs}s idle: #{kb / 1024} MB against #{@base_kb / 1024} MB at start; a fresh fork replaces it")
      $rusp_recycled = true
      @accepting = false
      el_leave if @el
      watch_listeners(4)
      @drain_deadline = now
    end

    # Idle, holding no connection, and not one of the first min_workers:
    # the worker stops, in two steps a second apart. First it leaves the
    # board (the others take over new connections at once) and stops
    # listening; a worker that had picked it for an idle connection in the
    # meantime may still pass one, which its own el_check hands on to the
    # accepting workers. A second later, if it is still idle and holds
    # nothing, it exits with Memory::RETIRE_STATUS, which the supervisor
    # does not restart; otherwise it takes its place on the board again.
    # (Decided here, between events: no connection is accepted meanwhile.)
    def retire_check(now)
      idle = @conns.size <= (@hub ? 1 : 0) + (@inbox ? 1 : 0)
      # One of the WebSocket workers stays while any socket is open.
      idle = false if idle && @el && $rusp_hub_slot < Elastic.ws_workers && Elastic.ws_open?($rusp_el_base)
      if idle && @el
        # Not the first spare while an accepting worker is busy: that one
        # is the spare the supervisor keeps for the elastic controller to
        # add (and would only fork again).
        base = $rusp_el_base
        me = $rusp_hub_slot
        acc = Elastic.acceptors(base)
        busy = false
        acc.each { |a| busy = true if a != me && ElasticNative.rusp_el_load(base, a) >= Memory::BUSY }
        if busy
          j = 0
          first = -1
          while j < $rusp_el_workers && first < 0
            first = j if j != me && !acc.include?(j) && Elastic.available?(base, j)
            j += 1
          end
          idle = false if first < 0 || first > me
        end
      end
      if !idle
        if @retiring
          @retiring = false
          ElasticNative.rusp_el_set_accepting($rusp_el_base, $rusp_hub_slot, 1) if @el
          el_leave_epoch($rusp_hub_slot) if @el
        end
        return
      end
      unless @retiring
        @retiring = true
        el_leave if @el
        listen(false)
        return
      end
      Rusp.log("on-demand: worker #{$rusp_hub_slot} idle for #{@quiet_secs}s; stopping") if @el_verbose
      $rusp_retired = true
      @accepting = false
      @drain_deadline = now
    end

    # ---- WebSockets ----------------------------------------------------------------

    WS_WELCOME = WS.frame(1, "{\"type\":\"welcome\"}")
    WS_RESTART = WS.frame(1, "{\"type\":\"disconnect\",\"reason\":\"server_restart\",\"reconnect\":true}")
    WS_UNAUTHORIZED = WS.frame(1, "{\"type\":\"disconnect\",\"reason\":\"unauthorized\",\"reconnect\":false}")
    WS_GOING_AWAY = WS.frame(8, "\x03\xE9")
    WS_CLOSE_NORMAL = WS.frame(8, "\x03\xE8")
    # The output buffer of a socket with nothing queued: shared, never
    # written to (ws_out swaps in a real buffer first), so an idle socket
    # holds no buffer of its own.
    WS_PROBE = "\x89\x00".b.freeze # a protocol ping, empty payload (sweep_check)
    WS_IDLE_OUT = "".b.freeze
    WS_NO_INPUT = "".b.freeze
    WS_MAX_QUEUE = 8 * 1024 * 1024 # queued for one socket that is not reading: cut it off
    WS_JOIN_MAX = 32 * 1024 # a pass's broadcasts shared as one batch up to this size (ws_share; each join copies the batch)
    WS_MAX_SUBSCRIPTIONS = (ENV["RUSP_CABLE_MAX_SUBSCRIPTIONS"] || "100").to_i # per connection

    public

    # Adds a subscriber to a stream; answers the stream's entry (the
    # channel keeps it, so leaving needs no lookup).
    #: (String, Rusp::Channel) -> Rusp::CableStream
    def cable_subscribe(stream, channel)
      st = cable_stream(stream)
      if st.nil?
        st = CableStream.new(stream.frozen? ? stream : stream.dup.freeze)
        @streams[st.name] = st
        # Other workers' broadcasts on it reach this one from now on
        # (before the subscription is confirmed).
        hub = $rusp_hub_base
        me = $rusp_hub_slot
        CableNative.rusp_hub_sub_add(hub, me, Hub.bit(st.name)) if hub != 0 && me >= 0 && me < $rusp_hub_workers
      end
      Telemetry.cable(5, st.name) if $rusp_telemetry # telemetry hook: subscribers per stream
      st.add(channel)
      st
    end

    #: (Rusp::CableStream, Rusp::Channel) -> void
    def cable_unsubscribe(st, channel)
      Telemetry.cable(6, st.name) if $rusp_telemetry # telemetry hook
      st.remove(channel)
      if st.subs.empty? && @streams[st.name].equal?(st)
        @streams.delete(st.name)
        @hub_filter_stale = true # rebuilt at the next tick (a stale bit only costs a wake-up)
      end
    end

    # A WebSocket's request head (target + headers), interned while small
    # and few: clients that send the same ones (an API client, a health
    # check, a load generator) share one String instead of one each.
    #: (String) -> String
    def cable_intern_head(h)
      return h if h.bytesize > 512
      t = @heads
      x = t[h]
      return x if x
      h.freeze
      t[h] = h if t.size < 256
      h
    end

    #: () -> String
    def cable_scratch
      @cable_scratch
    end

    # Where a WebSocket's kept request head is assembled (Request#rusp_ws_head).
    #: () -> IO::Buffer
    def cable_head_buf
      @wbuf
    end

    # One message frame to one subscriber, built in its output buffer.
    #: (Rusp::CableConnection, Rusp::CableIdent, String) -> void
    def cable_send(conn, ident, payload)
      return if conn.rusp_closed?
      out = ws_out(conn.rusp_sock)
      prefix = ident.prefix
      WS.header_into(out, 1, prefix.bytesize + payload.bytesize + 1)
      out << prefix
      out << payload
      out << 125 # }
    end

    # The socket's output buffer, registered for the end-of-pass write;
    # a heartbeat waiting to ride (ping_round) goes in first.
    #: (Rusp::Connection) -> String
    def ws_out(c)
      out = ws_out_buf(c)
      if c.ping_next
        c.ping_next = false
        out << @ping_frame unless c.closing
      end
      out
    end

    # Corking: frames for a socket accumulate during
    # one pass of the event loop and leave in one write at its end, so a
    # burst of broadcasts costs one syscall per socket, not one per message.
    #: (Rusp::Connection) -> String
    def ws_out_buf(c)
      unless c.corked
        c.corked = true
        @corked.push(c)
      end
      out = c.out
      # Empty: the shared idle buffer (WS_IDLE_OUT, NO_OUTPUT) -- an own
      # buffer is never left empty between calls. (`empty?` is a length
      # test; Spinel compiles a String `equal?` to a call.)
      if out.empty?
        out = @out_pool.pop || "".b
        c.out = out
      elsif ws_queued(c) > WS_MAX_QUEUE
        # A slow consumer: nothing more is queued for it, and the end of
        # this pass closes it (ws_flush).
        c.closing = true
        sink = @ws_sink
        sink.clear
        return sink
      else
        q = c.q
        if c.out_shared || (q && !q.empty?)
          # Frames are queued behind `out`: new bytes go into an own buffer
          # at the end of the queue (shared frames ahead stay shared).
          last = q && !q.empty? ? q[q.size - 1] : WS_IDLE_OUT
          return last unless last.frozen?
          own = @out_pool.pop || "".b
          if q.nil?
            c.q = [own]
          else
            q << own
          end
          return own
        end
      end
      out
    end

    # Bytes queued for a WebSocket: what is left of `out` and the queue.
    #: (Rusp::Connection) -> Integer
    def ws_queued(c)
      c.out.bytesize - c.out_off + c.qbytes
    end

    # The own buffer at the end of a socket's queue takes no more bytes:
    # counted, and frozen so that later ones go into a new one.
    #: (Rusp::Connection) -> void
    def ws_seal(c)
      q = c.q
      return if q.nil? || q.empty?
      last = q[q.size - 1]
      return if last.frozen?
      c.qbytes += last.bytesize
      last.freeze
    end

    # A broadcast's frame to the run of corked sockets from i that share it
    # (nothing else queued, nothing pending): one native call writes it to
    # each. Answers how many sockets it took (0: fewer than two; flush them
    # one by one).
    #: (Rusp::ConnList, Integer, Integer, Integer) -> Integer
    def ws_send_shared(list, i, n, cap)
      return 0 if Native::INTERPRETED # (descriptor buffers stay on the C side there)
      f = list.at(i).out
      fb = @fdbuf_out
      k = 0
      j = i
      cap = 256 if cap > 256
      while j < n && k < cap
        d = list.at(j)
        # (corked: a socket listed twice -- flushed early by its own read,
        # then queued again -- is taken once.)
        break unless d.corked && d.out_shared && d.out_off == 0 && d.qbytes == 0 && (d.q.nil? || d.q.empty?) && !d.write_wait && !d.closing
        o = d.out # (a local: `d.out.equal?` would box a new String handle per socket)
        break unless o.equal?(f) && live?(d)
        d.corked = false
        fb.set_value(:s32, k * 4, d.fd)
        k += 1
        j += 1
      end
      if k < 2
        list.at(i).corked = true if k == 1 # (taken back: flushed one by one)
        return 0
      end
      len = f.bytesize
      res = @sent_out
      Native.rusp_write_all(fb, k, f, len, res)
      @io_writes += k if IO_STATS
      m = 0
      while m < k
        d = list.at(i + m)
        w = res.get_value(:s64, m * 8)
        if w == len
          d.out = WS_IDLE_OUT
          d.out_shared = false
        elsif w == -2
          close(d)
        else
          # Partial (or none, or ENOBUFS: -3): the rest of the shared
          # frame waits for room.
          if IO_STATS
            if w == -3
              @io_nobufs += 1
            else
              @io_partial += 1
            end
          end
          d.out_off = w > 0 ? w : 0
          write_blocked(d, w == -3)
        end
        m += 1
      end
      k
    end

    def cork(c)
      return if c.corked
      c.corked = true
      @corked.push(c)
    end

    def uncork
      # Fan-out pacing: at most FANOUT_BURST sockets get a shared frame per
      # pass; the rest stay corked for the next pass, 1 ms later (see
      # idle_wait_ms). Eight loops writing 50,000 one-packet frames at once
      # overran loopback's input queue (rcvq_maxlen 256): 1,249 packets
      # dropped per 50k broadcast, and the dropped sockets waited out TCP's
      # retransmission timer -- p99 35 s while the server sat at 26% CPU.
      budget = FANOUT_BURST > 0 ? FANOUT_BURST : 1 << 40
      deferred = nil
      until @corked.empty?
        list = @corked
        @corked = @corked_spare # corks made while flushing (a close's callbacks) go round again
        @corked_spare = list
        i = 0
        n = list.size
        while i < n
          c = list.at(i)
          if c.out_shared && budget <= 0 && live?(c)
            deferred = ConnList.new if deferred.nil?
            deferred.push(c) # (still corked: the next pass sends it)
            i += 1
            next
          end
          if c.out_shared && i + 1 < n
            k = ws_send_shared(list, i, n, budget)
            if k > 0
              budget -= k
              i += k
              next
            end
          end
          budget -= 1 if c.out_shared
          c.corked = false
          flush(c) if !c.write_wait && live?(c)
          i += 1
        end
        list.clear
      end
      unless deferred.nil?
        i = 0
        while i < deferred.size
          @corked.push(deferred.at(i))
          i += 1
        end
      end
      @join_src = WS_IDLE_OUT
      @join_add = WS_IDLE_OUT
      @join_res = WS_IDLE_OUT
    end

    # Fans one broadcast out to this loop's subscribers: the frame is built
    # once per distinct subscription identifier, and each socket gets one
    # write for the whole batch (see ws_out).
    #: (String) -> Rusp::CableStream?
    def cable_stream(name)
      @streams[name]
    end

    #: (String, String) -> void
    def cable_deliver(stream, payload)
      Rusp.live_deliver(stream, payload) if $rusp_live # streaming actions subscribed to it (rusp/controller/streaming)
      st = cable_stream(stream)
      return if st.nil?
      @work += st.size
      last = nil
      frame = WS_IDLE_OUT
      frames = nil
      i = 0
      n = st.size
      while i < n
        sock = st.sock_at(i)
        id = st.ident_at(i)
        i += 1
        unless id.equal?(last)
          # Identifiers are interned, so subscribers that share one
          # compare by identity: no hashing on the common path. (Frames
          # are never written to once built: sockets share them.)
          if last.nil?
            frame = WS.prefixed_frame(id.prefix, payload).freeze
          else
            if frames.nil?
              frames = Params.table # (typed String => String: the frame stays unboxed)
              frames[last.name] = frame
            end
            name = id.name
            if frames.key?(name)
              frame = frames[name].to_s
            else
              frame = WS.prefixed_frame(id.prefix, payload).freeze
              frames[name] = frame
            end
          end
          last = id
        end
        ws_share(sock, frame)
      end
    end

    # Queues a frame that other sockets share (never written to): a socket
    # with nothing queued writes it itself at the end of the pass, no copy
    # (ws_out copies it first if more follows).
    #
    # A socket that already shares this pass's earlier broadcasts gets
    # their concatenation with this frame, built once for all the sockets
    # that shared the same batch: k broadcasts in one pass cost one
    # copy of each batch, not k frame copies per socket, and every
    # subscriber still leaves in one write_all at the end of the pass.
    #: (Rusp::Connection, String) -> void
    def ws_share(sock, frame)
      o = sock.out
      if o.empty? && !sock.closing # (idle: see ws_out)
        unless sock.corked
          sock.corked = true
          @corked.push(sock)
        end
        sock.out = frame
        sock.out_shared = true
      elsif sock.out_shared && sock.out_off == 0 && sock.qbytes == 0 && (sock.q.nil? || sock.q.empty?) &&
            !sock.write_wait && !sock.closing && o.bytesize + frame.bytesize <= WS_JOIN_MAX
        # (nothing queued behind `out`: the join keeps the order)
        if o.equal?(@join_src) && frame.equal?(@join_add)
          sock.out = @join_res
        else
          j = String.new(capacity: o.bytesize + frame.bytesize) # (binary: a capacity-only String is)
          j << o
          j << frame
          j.freeze # (shared, like the frames: see cable_deliver)
          @join_src = o
          @join_add = frame
          @join_res = j
          sock.out = j
        end
        unless sock.corked # (a socket flushed early by its own read and queued again)
          sock.corked = true
          @corked.push(sock)
        end
      else
        # Behind something already: queued by reference, not copied.
        cork(sock)
        if ws_queued(sock) > WS_MAX_QUEUE
          sock.closing = true # (a slow consumer: ws_flush closes it)
          return
        end
        ws_seal(sock)
        q = sock.q
        if q.nil?
          sock.q = [frame]
        else
          q << frame
        end
        sock.qbytes += frame.bytesize
      end
    end

    # Whether a broadcast to `stream` reaches anyone: a subscriber on this
    # loop, or another worker whose subscription filter has the stream's
    # bit (a filter may answer yes for a stream it does not hold, never no
    # for one it does).
    #: (String) -> bool
    def listened?(stream)
      st = @streams[stream]
      return true if !st.nil? && st.size > 0
      return false if @hub.nil?
      CableNative.rusp_hub_targets($rusp_hub_base, $rusp_hub_slot, Hub.bit(stream)) != 0
    end

    # Queues a broadcast for every other live worker; it goes into their
    # rings at the end of this pass (hub_flush_out), with whatever else
    # this pass broadcast.
    #: (String, String) -> void
    def hub_publish(stream, payload)
      h = @hub
      return if h.nil?
      base = $rusp_hub_base
      me = $rusp_hub_slot
      # Only the workers with subscribers for this stream (their filters
      # in the hub): an app whose sockets all live on this worker writes
      # no ring and wakes nobody.
      mask = CableNative.rusp_hub_targets(base, me, Hub.bit(stream))
      return if mask == 0
      rec = Hub.record(stream, payload).force_encoding(Encoding::BINARY)
      j = 0
      n = @hub_out.size
      while j < n
        if j < 62 && (mask >> j) & 1 == 1
          o = @hub_out[j]
          if o.bytesize - @hub_off[j] > Hub::MAX_BACKLOG
            Rusp.log("broadcast hub: dropping a message for stalled worker #{j}")
          else
            o << rec
          end
        end
        j += 1
      end
      cork(h)
    end

    private

    # This loop is the process's hub endpoint: drop what a predecessor in
    # this slot left unread, say we are here, and catch up.
    def hub_join
      base = $rusp_hub_base
      return if base == 0
      me = $rusp_hub_slot
      if @hub_out.empty?
        $rusp_hub_workers.times do
          @hub_out << "".b
          @hub_off << 0
        end
        ($rusp_hub_workers + 2).times { @hub_in << WS_NO_INPUT }
      end
      CableNative.rusp_hub_reset(base, me)
      @hub_filter_stale = true # a restarted loop may still have streams
      hub_filter_rebuild
      CableNative.rusp_hub_set_alive(base, me, 1)
      Rusp.hub_joined
    end

    # The wake pipe was readable (its bytes are only a doorbell).
    def hub_process(c, data)
      hub_drain
      hub_flush_out if @hub_pending # a receiver made room
      # The active set changed, or a worker died or started: take the new role now.
      el_check(Native.rusp_now_ms) if @el && (ElasticNative.rusp_el_epoch($rusp_el_base) != @el_epoch || Elastic.alive_mask != @el_mask)
    end

    # Ten times a second: anything a lost wake-up left behind, and
    # queued bytes waiting for room.
    def hub_tick
      hub_drain
      hub_flush_out if @hub_pending
      hub_filter_rebuild if @hub_filter_stale
    end

    # This worker's subscription filter, from the streams it still has.
    def hub_filter_rebuild
      @hub_filter_stale = false
      base = $rusp_hub_base
      me = $rusp_hub_slot
      return if base == 0 || me < 0 || me >= $rusp_hub_workers
      CableNative.rusp_hub_sub_begin
      @streams.each_key { |name| CableNative.rusp_hub_sub_stage(Hub.bit(name)) }
      CableNative.rusp_hub_sub_commit(base, me)
    end

    # Reads every ring addressed to this worker.
    def hub_drain
      base = $rusp_hub_base
      return if base == 0
      me = $rusp_hub_slot
      CableNative.rusp_hub_awake(base, me)
      # While this worker's WebSockets are behind (bp_update), a little at a
      # time: what stays in the rings holds the senders' writers (their
      # bp_hub_behind) instead of growing this worker's socket queues.
      max_rounds = @bp_local ? 1 : 16
      p = 0
      n = @hub_in.size
      while p < n
        if p != me
          rounds = 0
          while rounds < max_rounds
            if Native::INTERPRETED
              bytes = CableNative.rusp_hub_get_bin(base, me, p, READ_SIZE)
              break if bytes.empty?
              hub_input(p, bytes)
            else
              got = CableNative.rusp_hub_get(base, me, p, @rbuf, READ_SIZE)
              break if got <= 0
              hub_input(p, @rbuf.get_string(0, got))
            end
            rounds += 1
          end
        end
        p += 1
      end
    end

    #: (Integer, String) -> void
    def hub_input(p, chunk)
      pre = @hub_in[p]
      data = pre.empty? ? chunk : pre + chunk
      used = Hub.each_record(data) do |stream, payload|
        if stream.getbyte(0) == 0
          Rusp.hub_control(stream, payload)
        else
          cable_deliver(stream, payload)
        end
      end
      if used < data.bytesize
        @hub_in[p] = data.byteslice(used, data.bytesize - used).to_s
      elsif !pre.empty?
        @hub_in[p] = WS_NO_INPUT
      end
    end

    # The end of a pass: what this pass broadcast goes into the other
    # workers' rings (each put wakes its receiver unless it is already
    # due to look). What does not fit waits for the receiver to make room.
    def hub_flush_out
      base = $rusp_hub_base
      return if base == 0
      me = $rusp_hub_slot
      pending = false
      j = 0
      n = @hub_out.size
      while j < n
        o = @hub_out[j]
        unless o.empty?
          off = @hub_off[j]
          len = o.bytesize - off
          off += CableNative.rusp_hub_put(base, me, j, o, off, len) # plain locals: no copy
          if off >= o.bytesize
            if o.bytesize > 65_536
              @hub_out[j] = "".b
            else
              o.clear
            end
            @hub_off[j] = 0
          elsif CableNative.rusp_hub_alive(base, j) == 0
            o.clear # its worker is gone; the next one starts afresh
            @hub_off[j] = 0
          else
            @hub_off[j] = off
            pending = true
          end
        end
        j += 1
      end
      @hub_pending = pending
    end

    # ---- Backpressure on broadcasts ----------------------------------------------
    #
    # A broadcast is one frame shared by its subscribers, but a socket that
    # is still writing earlier frames queues a copy of its own. Writers in a
    # closed loop (a chat under load: post, get the answer, post again) can
    # produce frames faster than a thousand readers take them, and every
    # reader then held a queue up to WS_MAX_QUEUE: 2.6 GB at 1,000 clients
    # (a chat app's fan-out, docs/performance-memory.md). So the publisher
    # waits instead, as on a full bounded channel: the
    # answer to a request that broadcast is held, with its broadcasts,
    # while subscribers it reaches are behind: this loop's own WebSockets
    # (more than WS_BACKLOG bytes waiting to be written, until they are
    # back under a quarter of it), or another worker's (its flag in the
    # hub, Rusp::Hub). Reads, and requests that broadcast nothing, are not
    # held; nothing is dropped. At most WS_BACKLOG_PER_SOCKET of one
    # socket's queue counts, and a socket that has taken nothing for
    # WS_STALLED_MS counts no more: a dead client is the sweep's to cut
    # off (WS_MAX_QUEUE, the write timeout), not a reason to hold everyone
    # for long. (A slow client can go seconds without taking a byte: the
    # kernel holds ~150 KB in its send buffer and the client's receive
    # queue several hundred more, all of which it reads first.)
    WS_BACKLOG = (ENV["RUSP_WS_BACKLOG_KB"] || "4096").to_i * 1024
    WS_BACKLOG_PER_SOCKET = 256 * 1024
    WS_STALLED_MS = 10_000

    # Holds `c`'s answer and this request's broadcasts if subscribers are
    # behind (or answers are held already: they keep their order).
    #: (Rusp::Connection, String) -> bool
    def bp_hold(c, out)
      return false unless bp_behind($rusp_deferred_streams)
      c.out = out.byteslice(0, out.bytesize).to_s if out.equal?(@http_out)
      bp_park(c, true)
      true
    end

    # Must answers that broadcast to these streams wait?
    #: (Array[String]) -> bool
    def bp_behind(streams)
      return true if !@bp_conns.empty? || @bp_local || bp_hub_behind
      base = $rusp_hub_base
      return false if base == 0
      me = $rusp_hub_slot
      i = 0
      while i < streams.size
        return true if CableNative.rusp_hub_backlogged(base, me, Hub.bit(streams[i])) == 1
        i += 1
      end
      false
    end

    # Holds `c` (its answer in a buffer of its own already), and with it,
    # when `take`, the broadcasts made so far ($rusp_deferred_*).
    #: (Rusp::Connection, bool) -> void
    def bp_park(c, take)
      c.paused = true # (further requests on it wait too: flush resumes them)
      @bp_conns.push(c)
      streams = $rusp_deferred_streams
      unless take
        @bp_counts << 0
        return
      end
      @bp_counts << streams.size
      i = 0
      while i < streams.size
        @bp_streams << streams[i]
        @bp_payloads << $rusp_deferred_payloads[i]
        i += 1
      end
      $rusp_deferred_streams.clear
      $rusp_deferred_payloads.clear
    end

    # The end of a pass with WebSockets waiting to write or answers held:
    # how far behind this loop's sockets are, the flag other workers read,
    # and the held answers once nothing they reach is behind.
    #: (Integer) -> void
    def bp_update(now)
      list = @ws_waiting
      total = 0
      kept = 0
      i = 0
      n = list.size
      while i < n
        c = list.at(i)
        i += 1
        if c.write_wait && live?(c)
          list.put(kept, c)
          kept += 1
          if now - c.last_ms < WS_STALLED_MS
            q = ws_queued(c)
            total += q > WS_BACKLOG_PER_SOCKET ? WS_BACKLOG_PER_SOCKET : q
          end
        else
          c.held = false
        end
      end
      list.truncate(kept)
      was = @bp_local
      @bp_local = was ? total > WS_BACKLOG / 4 : total > WS_BACKLOG
      if @bp_local != was
        base = $rusp_hub_base
        me = $rusp_hub_slot
        if base != 0 && me >= 0 && me < $rusp_hub_workers
          CableNative.rusp_hub_set_backlog(base, me, @bp_local ? 1 : 0)
          # Caught up: producers holding answers for us look again now, and
          # what waits in our rings comes in at full speed.
          unless @bp_local
            j = 0
            while j < $rusp_hub_workers
              CableNative.rusp_hub_wake(base, j) if j != me && CableNative.rusp_hub_alive(base, j) == 1
              j += 1
            end
            unless @hub.nil?
              hub_drain
              uncork unless @corked.empty?
            end
          end
        end
      end
      bp_release if !@bp_conns.empty? && !@bp_local && !bp_hub_behind && !bp_remote_behind
    end

    # Broadcasts for another worker that its ring has not taken yet (it
    # is busy): past WS_HUB_BACKLOG for one, writers wait for it too.
    WS_HUB_BACKLOG = 1024 * 1024

    #: () -> bool
    def bp_hub_behind
      return false unless @hub_pending
      j = 0
      n = @hub_out.size
      while j < n
        return true if @hub_out[j].bytesize - @hub_off[j] > WS_HUB_BACKLOG
        j += 1
      end
      false
    end

    # Is another worker that the held broadcasts reach still behind?
    #: () -> bool
    def bp_remote_behind
      base = $rusp_hub_base
      return false if base == 0
      me = $rusp_hub_slot
      list = @bp_streams
      i = 0
      while i < list.size
        return true if CableNative.rusp_hub_backlogged(base, me, Hub.bit(list[i])) == 1
        i += 1
      end
      false
    end

    # Sends the held answers and then their broadcasts, oldest first (a
    # connection closed meanwhile still has its broadcasts delivered: its
    # write happened).
    def bp_release
      conns = @bp_conns
      counts = @bp_counts
      streams = @bp_streams
      payloads = @bp_payloads
      @bp_conns = ConnList.new
      @bp_counts = [0]
      @bp_counts.pop
      @bp_streams = [""]
      @bp_streams.pop
      @bp_payloads = [""]
      @bp_payloads.pop
      k = 0
      i = 0
      while i < conns.size
        c = conns.at(i)
        flush(c) if live?(c) && !c.write_wait
        m = counts[i]
        j = 0
        while j < m
          hub_publish(streams[k], payloads[k])
          cable_deliver(streams[k], payloads[k])
          k += 1
          j += 1
        end
        i += 1
      end
      uncork unless @corked.empty?
    end

    # ---- Elastic workers (see elastic.rb) ----------------------------------------

    # Watches this worker's inbox (descriptors other workers pass it).
    def el_join
      # Counted as available from the start (the board's heartbeat).
      ElasticNative.rusp_el_publish($rusp_el_base, $rusp_hub_slot, 0, @n_ws, 0, @work)
      ElasticNative.rusp_el_set_accepting($rusp_el_base, $rusp_hub_slot, 1)
      sh_join
      fd = ElasticNative.rusp_el_inbox($rusp_el_base, $rusp_hub_slot)
      return if fd < 0
      ib = @inbox
      if ib.nil?
        ib = Connection.new(fd, Native.rusp_now_ms)
        ib.kind = Connection::KIND_INBOX
        track(ib)
        @inbox = ib
      end
      Native.rusp_watch(@pfd, fd, 0)
    end

    # This worker stops accepting (shutdown, recycling): the others take
    # over at once instead of when the master sees it exit.
    def el_leave
      base = $rusp_el_base
      me = $rusp_hub_slot
      ElasticNative.rusp_el_set_accepting(base, me, 0)
      el_leave_epoch(me)
      sh_drop_dups # (stops serving other workers' connections)
    end

    # This worker just became full of WebSockets: say so now (not at the
    # next tick) and let the others take new connections at once.
    def el_full
      base = $rusp_el_base
      me = $rusp_hub_slot
      http = @conns.size - @n_ws - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
      ElasticNative.rusp_el_publish(base, me, ElasticNative.rusp_el_load(base, me), @n_ws, http, @work)
      el_leave_epoch(me)
      el_check(Native.rusp_now_ms)
    end

    # A new epoch on the board, and every other live worker woken to see it.
    #: (Integer) -> void
    def el_leave_epoch(me)
      base = $rusp_el_base
      ElasticNative.rusp_el_set_active(base, ElasticNative.rusp_el_active(base))
      hub = $rusp_hub_base
      return if hub == 0
      j = 0
      while j < $rusp_el_workers
        CableNative.rusp_hub_wake(hub, j) if j != me && CableNative.rusp_hub_alive(hub, j) == 1
        j += 1
      end
    end

    # Ten times a second: publish this worker's load and counts.
    #: (Integer) -> void
    def el_tick(now)
      # Load: the share of the wall clock not spent waiting for events
      # (permille). Unlike CPU time it counts time this loop was ready to
      # run but had no core -- on a busy machine that is still a full loop.
      waited = Native.rusp_waited_us - @park_waited # (parked waits are work: serve_forever)
      dt = now - @wall_last
      load = dt > 0 && @wall_last > 0 ? 1000 - (waited - @cpu_last) / dt : 0
      load = 0 if load < 0
      @cpu_last = waited
      used = ElasticNative.rusp_cpu_us
      cpu = dt > 0 && @wall_last > 0 ? (used - @cpu_used) / dt : 0
      @cpu_used = used
      ran = ElasticNative.rusp_runnable_us
      run = ran >= 0 && @run_used >= 0 && dt > 0 && @wall_last > 0 ? (ran - @run_used) / dt : 0
      @run_used = ran
      @wall_last = now
      ElasticNative.rusp_el_set_cpu($rusp_el_base, $rusp_hub_slot, cpu > 1000 ? 1000 : cpu)
      run = run > 1000 ? 1000 : (run < 0 ? 0 : run)
      @el_run = run
      ElasticNative.rusp_el_set_run($rusp_el_base, $rusp_hub_slot, run)
      http = @conns.size - @n_ws - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
      ElasticNative.rusp_el_publish($rusp_el_base, $rusp_hub_slot, load, @n_ws, http, @work)
      el_gate_ok # (publishes this worker's count: the accept gate, Elastic.acceptors)
      el_log_counts(now) if @el_verbose && now >= @el_count_log && Elastic.leader == $rusp_hub_slot
      # The first live worker decides how many are active.
      @control.tick(now) if Elastic.leader == $rusp_hub_slot
      el_check(now)
    end

    # Takes this worker's role: accept new connections or not; hand idle
    # HTTP connections to the workers that do, or even them out between
    # those.
    #: (Integer) -> void
    # May this worker take the next connection? (Elastic gate: at most the
    # accepting workers' mean plus a little.) Also publishes its count.
    #: () -> bool
    def el_gate_ok
      conns = @conns.size - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
      ElasticNative.rusp_el_gate($rusp_el_base, $rusp_hub_slot, conns, @el_acc_mask) == 1
    end

    #: (Integer) -> void
    def el_log_counts(now)
      @el_count_log = now + 1000
      base = $rusp_el_base
      parts = []
      j = 0
      while j < $rusp_el_workers
        parts << ElasticNative.rusp_el_conns(base, j).to_s
        j += 1
      end
      Rusp.log("elastic: connections per worker #{parts.join(" ")}")
    end

    def el_check(now)
      return unless @accepting # draining: nothing moves
      base = $rusp_el_base
      me = $rusp_hub_slot
      @el_epoch = ElasticNative.rusp_el_epoch(base)
      @el_mask = Elastic.alive_mask
      acc = Elastic.acceptors(base)
      mine = acc.empty? || acc.include?(me)
      m = 0
      acc.each { |a| m |= (1 << a) if a < 62 }
      # Workers that just joined the accepting set start at once.
      acc.each { |a| ElasticNative.rusp_el_poke(base, a) if a != me && (@el_acc_mask >> a) & 1 == 0 } if acc.size > @el_acc_n
      @el_acc_mask = m
      @el_acc_n = acc.size
      @el_mine = mine
      sh_drop_dups unless mine # (an inactive worker serves no other worker's connections)
      @el_gated = false if !mine || acc.size < 2
      listen(mine && !@el_gated)
      # Alone on the listener, take the whole burst; shared, one per
      # wake-up so connections spread as they arrive.
      @accept_batch = acc.size == 1 ? 64 : 1
      http = @conns.size - @n_ws - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
      return if http <= 0
      n = acc.size
      total = http
      acc.each { |a| total += ElasticNative.rusp_el_http(base, a) if a != me }
      unless mine
        # Full of HTTP connections (Elastic::HTTP_FULL) is not leaving: it
        # keeps and serves what it holds while the others take new ones.
        return if http >= Elastic::HTTP_FULL
        # Nor when the active workers would end up past SPREAD_AT each:
        # consolidating thousands of connections only to spread them
        # again passed them back and forth.
        return if total >= Elastic::SPREAD_AT * (n < 1 ? 1 : n)
        # Leaving: everything goes, filling the active workers up to an
        # even share each.
        n = 1 if n < 1
        el_move(acc, http, (total + n - 1) / n, now) unless $rusp_el_static
        return
      end
      # Evening out between active workers: not while counts are settling
      # after a move (the board lags by up to a tick).
      return if n < 2 || now < @el_quiet_until || $rusp_el_static
      share = (total + n - 1) / n
      # Not for a few connections: with many workers and few connections
      # (24 workers, 64 connections: a share of 3) counts that wobble by
      # one or two moved busy connections back and forth, and each move
      # costs its next request a hand-off. Even out from 4 over the share,
      # and from 1/8 over it once shares are large (workers within about
      # 12% of each other).
      slack = share / 8
      slack = 4 if slack < 4
      return if http <= share + slack
      el_move(acc, http - share, share, now)
    end

    # Passes up to `count` idle HTTP connections to the workers in `acc`
    # (other than this one) that hold fewer than `below` HTTP connections,
    # topping each up to `below`.
    #: (Array[Integer], Integer, Integer, Integer) -> void
    def el_move(acc, count, below, now)
      base = $rusp_el_base
      me = $rusp_hub_slot
      count = Elastic::MOVE_MAX if count > Elastic::MOVE_MAX
      idle = ConnList.new
      @conns.each_value do |c|
        if idle.size < count && c.kind == Connection::KIND_HTTP && c.inbuf.empty? && c.out.empty? && c.out_off == 0 &&
           !c.closing && !c.paused && !c.parked && !c.write_wait && !c.borrowed && (c.sh_slot < 0 || sh_unshare(c))
          idle.push(c)
        end
      end
      return if idle.empty?
      targets = [0]
      targets.pop
      room = [0]
      room.pop
      acc.each do |a|
        next if a == me
        h = ElasticNative.rusp_el_http(base, a)
        next if h >= below
        targets << a
        room << below - h
      end
      return if targets.empty?
      i = 0
      t = 0
      while i < idle.size && t < targets.size
        # One datagram per target: as many as it has room for (<= 64).
        take = room[t]
        take = idle.size - i if take > idle.size - i
        take = 64 if take > 64
        if take <= 0
          t += 1
          next
        end
        k = 0
        while k < take
          @fdbuf.set_value(:s32, k * 4, idle.at(i + k).fd)
          k += 1
        end
        sent = ElasticNative.rusp_el_send_fds(base, targets[t], @fdbuf, take)
        Rusp.log("elastic: worker #{me} passed #{sent} connection(s) to worker #{targets[t]}") if @el_verbose && sent > 0
        k = 0
        ns = sent > 0 ? ElasticNative.rusp_el_now_ns : 0
        while k < sent
          c = idle.at(i + k)
          @conns.remove(c.fd)
          @by_fd[c.fd] = nil
          pass_hold(c.fd, targets[t], ns)
          k += 1
        end
        i += sent
        room[t] -= sent
        # Until the receiver publishes its own count, others see the move.
        ElasticNative.rusp_el_add_http(base, targets[t], sent) if sent > 0
        t += 1 if sent < take || room[t] <= 0
      end
      return if i == 0
      ElasticNative.rusp_el_add_http(base, me, -i)
      @el_quiet_until = now + 300
    end

    # An upgrade another worker handed over (ws_hand_off): its request is
    # processed as if read from the socket here. Its failure is its own,
    # not the inbox's.
    #: (Rusp::Connection) -> void
    def ws_received(c)
      len = ElasticNative.rusp_el_ws_take(@rbuf)
      return if len <= 0
      bytes = @rbuf.get_string(0, len)
      @ws_handed = true
      begin
        process(c, bytes)
      rescue => e
        Rusp.log_error(e, "connection #{c.fd}")
        close(c)
      end
      @ws_handed = false
    end

    # WebSocket placement. A worker's sockets share its one core, so the
    # echo of 64 clients ran on one core against servers that use every
    # one; spread over a few workers it runs on as many. An upgrade
    # request (the first request on its connection) stays, or goes with
    # its socket to the first Elastic.ws_workers worker holding the fewest
    # (ws_target); that worker answers the handshake. Not a socket that
    # already carries channel state: placement happens before `connect`.
    #: (Rusp::Connection, String) -> bool
    def ws_hand_off(c, data)
      return false if Native::INTERPRETED || @ws_handed || c.sh_slot >= 0 # (one taken from another worker stays)
      t = ws_target
      return false if t < 0
      fd = c.fd
      len = data.bytesize
      return false if ElasticNative.rusp_el_send_ws($rusp_el_base, t, fd, data, len) != 1
      c.out = Connection::NO_OUTPUT # (process lent it the loop's buffer)
      @conns.remove(fd)
      @by_fd[fd] = nil
      # Counted at once (the target publishes its own count at its next
      # tick), so the next upgrades see where this one went.
      ElasticNative.rusp_el_add_ws($rusp_el_base, t, 1)
      pass_hold(fd, t, ElasticNative.rusp_el_now_ns)
      true
    end

    # A descriptor just passed to worker t: out of this loop's poller now,
    # closed once t has it. Closing it at once, while it was still in
    # flight, sometimes reset the connection (a client saw its welcome,
    # then ECONNRESET: 2-3 of 12,000 upgrades handed over); the reference
    # held here until then keeps the socket alive.
    #: (Integer, Integer, Integer) -> void
    def pass_hold(fd, t, ns)
      Native.rusp_watch(@pfd, fd, 4)
      @passed_fd << fd
      @passed_to << t
      @passed_ns << ns
    end

    # Closes the passed descriptors whose worker has them (it found its
    # inbox empty after they were sent), oldest first; after PASS_HOLD_NS
    # in any case (a worker that died: its successor takes the inbox).
    # All of them when `all` (the loop ends). Looked at after every pass
    # (a closed connection's FIN waits for the last copy to close), and
    # from the tick with `poke`.
    #: (bool, bool) -> void
    def pass_release(all, poke)
      fds = @passed_fd
      n = fds.size
      i = @passed_head
      if i < n
        base = $rusp_el_base
        now = ElasticNative.rusp_el_now_ns
        while i < n
          ns = @passed_ns[i]
          t = @passed_to[i]
          unless all || now - ns > PASS_HOLD_NS || ElasticNative.rusp_el_received(base, t, ns) == 1
            # It may have emptied its inbox in the moment between the send
            # and the clock read here: an empty datagram has it look again
            # (and publish a later time).
            ElasticNative.rusp_el_poke(base, t) if poke
            break
          end
          Native.rusp_close(fds[i])
          i += 1
        end
      end
      if i >= n
        fds.clear
        @passed_to.clear
        @passed_ns.clear
        i = 0
      elsif i >= 1024 && i * 2 >= n
        # (the closed ones dropped, so the lists stay short under a steady flow)
        to = @passed_to
        nss = @passed_ns
        j = 0
        while i < n
          fds[j] = fds[i]
          to[j] = to[i]
          nss[j] = nss[i]
          i += 1
          j += 1
        end
        while fds.size > j
          fds.pop
          to.pop
          nss.pop
        end
        i = 0
      end
      @passed_head = i
    end

    PASS_HOLD_NS = 5_000_000_000

    # The worker for the next WebSocket: the one of the first
    # Elastic.ws_workers holding the fewest (running, not full), -1 to keep
    # it here. A worker among them keeps it while it holds at most the
    # fewest plus a little: when those workers accept in turn -- the
    # elastic gate evens out their accepts once a few thousand
    # connections are open -- sockets stay where they arrive, and a pass
    # (two descriptor syscalls in each process and a wake-up of the
    # other, ~125k instructions per socket) is paid only to even them out.
    #: () -> Integer
    def ws_target
      base = $rusp_el_base
      k = Elastic.ws_workers
      return -1 if k <= 1
      me = $rusp_hub_slot
      best = -1
      fewest = 0
      j = 0
      while j < k
        if j != me && Elastic.available?(base, j)
          n = ElasticNative.rusp_el_ws(base, j)
          if n < Elastic::WS_FULL && (best < 0 || n < fewest)
            best = j
            fewest = n
          end
        end
        j += 1
      end
      return -1 if best < 0
      return -1 if me < k && @n_ws <= fewest + 1 + fewest / 32
      best
    end

    # Descriptors other workers passed to this one: new connections here.
    #: (Integer) -> void
    def el_receive(now)
      ib = @inbox
      return if ib.nil?
      unless @accepting
        # Draining (shutdown, recycling, retiring): a connection or an
        # upgrade passed now would be closed with the rest when the loop
        # ends a moment later. It stays in the inbox for this slot's
        # successor, which watches the inbox from its start (el_join).
        Native.rusp_watch(@pfd, ib.fd, 4)
        return
      end
      rounds = 0
      while rounds < 64
        n = ElasticNative.rusp_el_recv_fds(ib.fd, @fdbuf, 64)
        if n == 0
          # Empty: whatever was passed before this look has arrived; the
          # senders may close their copies (pass_release).
          ElasticNative.rusp_el_drained($rusp_el_base, $rusp_hub_slot)
          break
        end
        rounds += 1
        next if n < 0
        if ElasticNative.rusp_el_shared_len > 0
          sh_received(n)
          next
        end
        k = 0
        while k < n
          fd = @fdbuf.get_value(:s32, k * 4)
          k += 1
          if @conns.size >= @cfg.max_connections
            Native.rusp_close(fd)
            next
          end
          c = Connection.new(fd, now)
          track(c)
          if Native.rusp_watch(@pfd, fd, 0) < 0 # (see accept_all)
            close(c)
            next
          end
          ws_received(c) if n == 1 && ElasticNative.rusp_el_ws_len > 0
          @el_quiet_until = now + 300
        end
      end
      # Handed connections by a worker over its share: the accepting set may
      # have grown (Elastic::SPREAD_AT) since this loop's last look; take
      # the listener now rather than at the next tick.
      el_check(now) if rounds > 0 && @accepting
    end

    # ---- Shared connections ----------------------------------------------------
    #
    # A worker is one process with one event loop, and each keep-alive
    # connection belongs to the worker that accepted it. On a crowded
    # machine a worker loses its core now and then -- preempted in the
    # middle of a pass, or woken with requests ready and left waiting for a
    # core -- and every connection it owns waits with it, for as long as
    # the kernel keeps it off (tens of milliseconds at a load of a few
    # hundred): the tail of the latency, though no pass needs that long.
    # So the active workers share their keep-alive connections, and one
    # that runs serves the waiting requests of one that does not:
    #
    # * A connection open for SH_AGE_MS that has answered (idle: nothing of
    #   it buffered here) gets a slot on the elastic board and a duplicate
    #   descriptor in up to SH_PEERS other active workers (SCM_RIGHTS over
    #   their inboxes, up to 64 a datagram). They register it in a standby
    #   poller of their own that nothing waits on: no wake-up, no cost per
    #   request.
    # * The slot says who holds the connection. Before anything reads or
    #   writes it, the worker takes it (idle -> busy, a compare-and-swap);
    #   once nothing of it is left in that process (the answer written, no
    #   partial request, no stream, nothing parked) it is idle again. The
    #   owner pays these two atomic operations per request.
    # * Every loop stores its clock on the board as it starts waiting for
    #   events and as the wait returns (in rusp_wait, which reads that clock
    #   anyway), and counts its socket reads and writes there (rusp_read,
    #   rusp_write). After a pass (at most every SH_LOOK_US) a loop looks at
    #   the others:
    #   one inside the same pass for SH_STUCK_US without a read or a write
    #   (preempted, or in one long request) is held up; so is one inside
    #   its wait for SH_IDLE_US while the kernel keeps it from a core
    #   (SH_RUN_MIN), or for SH_SILENT_MS though it had work (a loop with
    #   work comes back from its wait at least every SH_WAIT_MS: it is
    #   stopped or starved), if its connections' requests are ready and
    #   still there a millisecond later (it has not run in between). The loop
    #   then asks its standby poller which duplicates are readable, takes
    #   those of held-up owners whose slot is idle, and serves them as its
    #   own until they are idle again; the owner keeps the connection.
    # * An owner that finds its connection held by another pauses reads on
    #   it until it is idle. Closing a shared connection shuts it down (the
    #   peer sees the close at once; the duplicates are stale) and frees the
    #   slot; the other holders close their duplicates at their next tick.
    #   Handing one to another worker (Elastic) frees its slot first.
    # * A worker that dies holding one (mid-request) or owning an idle one:
    #   the first worker to notice shuts it down, as the kernel did when
    #   the dead worker was its only holder.
    #
    # WebSockets, the hub and the inbox are never shared, nor are more than
    # SH_PER connections of one worker (thousands of connections keep every
    # loop busy anyway). Connections are shared only while the sharing
    # worker waits for a core (SH_RUN_MIN of its last tick): on a quiet
    # machine nothing of this runs. RUSP_SHARED_CONNECTIONS=1 shares
    # always, =0 never.

    # This worker's pass word on the board, its pid, and its standby poller.
    def sh_join
      return unless @sh
      base = $rusp_el_base
      me = $rusp_hub_slot
      @sh_pid = Native.rusp_getpid
      ElasticNative.rusp_el_set_pid(base, me, @sh_pid)
      Native.rusp_wait_beat(ElasticNative.rusp_el_pass_addr(base, me))
      ElasticNative.rusp_sh_config(SH_STUCK_US, SH_IDLE_US, SHARE_ALWAYS ? 0 : SH_RUN_MIN, SH_SILENT_MS * 1000, SH_LOAD_MIN, SH_LOOK_US,
                                   SH_DUPS_MAX)
      # Slots of a predecessor in this place that nobody holds: free.
      ElasticNative.rusp_sh_reclaim(base, me, @sh_pid, Elastic.alive_mask)
    end

    # How long the loop may wait for events while it shares connections:
    # with work this second, SH_WAIT_MS at most (a held-up worker is seen
    # that soon even with no traffic here, and its own pass word says it
    # runs: rusp_sh_stuck); a millisecond while it waits for a connection
    # another worker holds, or for a held-up worker to show it has not run.
    #: (Integer) -> Integer
    def sh_wait_ms(t)
      w = !@lent.empty? || ElasticNative.rusp_sh_soon == 1 ? 1 : (@worked ? SH_WAIT_MS : t)
      t < 0 || t > w ? w : t
    end

    # An event on a shared connection: taken first (it may be held by the
    # worker serving it while this one was held up), settled after.
    #: (Rusp::Connection, Integer, Integer) -> void
    def sh_event(c, kind, now)
      r = ElasticNative.rusp_sh_take($rusp_el_base, c.sh_slot, c.sh_gen, $rusp_hub_slot, @sh_pid)
      if r != 1
        sh_lost(c, r)
        return
      end
      c.lent = false # (sh_lent_check drops it)
      fd = c.fd
      bf = @by_fd
      flush(c) if (kind & 2) != 0 && c.write_wait
      readable(c, now) if (kind & 5) != 0 && bf[fd].equal?(c)
      sh_settle(c) if bf[fd].equal?(c) && c.sh_slot >= 0
    end

    # Another worker holds the connection (0): usually it has read what
    # woke this loop already (this loop was held up with the event in
    # hand), so nothing is done but to watch for it to be idle again
    # (sh_lent_check); found held a second time (more arrived meanwhile),
    # reads pause here until then. Gone (-1): closed there, or by this
    # worker's own hand-off: this descriptor goes.
    #: (Rusp::Connection, Integer) -> void
    def sh_lost(c, r)
      if r < 0
        c.sh_slot = -1
        @sh_n -= 1 unless c.borrowed
        if c.borrowed
          @dup_n = ElasticNative.rusp_sh_forget(c.fd)
          c.borrowed = false
        end
        close(c)
        return
      end
      if c.lent
        unless c.sh_paused
          c.sh_paused = true
          Native.rusp_watch(@pfd, c.fd, 5)
        end
        return
      end
      c.lent = true
      @lent.push(c)
    end

    # Share this tick's idle connections? Only while this loop waits for
    # a core (the kernel's runnable time, SH_RUN_MIN of the last tick):
    # on a quiet machine nothing is shared and nothing changes.
    #: () -> bool
    def sh_sharing?
      @sh && @accepting && @el_mine && @el_acc_n > 1 && @sh_n < SH_PER && (SHARE_ALWAYS || @el_run >= SH_RUN_MIN)
    end

    # Nothing of the connection left in this process?
    #: (Rusp::Connection) -> bool
    def sh_idle?(c)
      c.kind == Connection::KIND_HTTP && c.inbuf.empty? && c.out_off == 0 && c.out.empty? && !c.write_wait &&
        !c.paused && !c.parked && c.stream.nil? && !c.closing && !c.held
    end

    # Idle again: the slot says so. A borrowed connection goes back to
    # being a duplicate (out of this loop's poller and tables).
    #: (Rusp::Connection) -> void
    def sh_settle(c)
      return unless sh_idle?(c)
      base = $rusp_el_base
      if c.borrowed && ElasticNative.rusp_sh_owner_gone(base, c.sh_slot, @el_mask) == 1
        close(c) # its owner died: closed, as its death closed the rest
        return
      end
      return if ElasticNative.rusp_sh_release(base, c.sh_slot, c.sh_gen, $rusp_hub_slot, c.last_ms) != 0
      return unless c.borrowed
      fd = c.fd
      ElasticNative.rusp_sh_done(fd)
      Native.rusp_watch(@pfd, fd, 4) if c.sh_watch
      @conns.remove(fd)
      @by_fd[fd] = nil
    end

    # Serves the waiting requests of held-up workers (see above). Called
    # after every pass; looks at most every SH_LOOK_US.
    #: (Integer) -> void
    def sh_look(now)
      out = @shout
      n = ElasticNative.rusp_sh_look($rusp_el_base, $rusp_hub_slot, @sh_pid, now, out, SH_TAKE_MAX)
      @dup_n = ElasticNative.rusp_sh_dups
      i = 0
      while i < n
        sh_borrow(out.get_value(:s32, i * 12), out.get_value(:s32, i * 12 + 4), out.get_value(:s32, i * 12 + 8), now)
        i += 1
      end
    end

    # One request (or more, pipelined) of another worker's connection,
    # served here; the connection stays registered here only while it is
    # not idle.
    #: (Integer, Integer, Integer, Integer) -> void
    def sh_borrow(fd, s, g, now)
      c = Connection.new(fd, now)
      c.sh_slot = s
      c.sh_gen = g
      c.borrowed = true
      track(c)
      @sh_served += 1
      begin
        readable(c, now)
        sh_settle(c) if live?(c)
      rescue => e
        $rusp_defer_broadcasts = false if RUSP_WEBSOCKETS
        Rusp.log_error(e, "connection #{fd}")
        close(c)
      end
      return unless live?(c)
      # Not done in one go (a partial request, a blocked write, a stream,
      # a parked request): this loop's poller watches it until it is idle.
      # (A blocked write found it unregistered: watched for writes too.)
      c.sh_watch = true
      ok = Native.rusp_watch(@pfd, fd, 0) >= 0
      ok = Native.rusp_watch(@pfd, fd, 1) >= 0 if ok && c.write_wait
      close(c) unless ok
    end

    # Connections another worker held: reads resume once idle; closed if
    # it closed them, or if it died holding them (sh_tick).
    def sh_lent_check
      list = @lent
      base = $rusp_el_base
      i = 0
      keep = 0
      while i < list.size
        c = list.at(i)
        i += 1
        next unless live?(c) && c.lent && c.sh_slot >= 0
        st = ElasticNative.rusp_sh_state(base, c.sh_slot, c.sh_gen)
        if st < 0
          c.lent = false
          sh_lost(c, -1)
          next
        end
        if (st & 0xff) == 1 || (st >> 8) == $rusp_hub_slot
          c.lent = false
          if c.sh_paused
            c.sh_paused = false
            Native.rusp_watch(@pfd, c.fd, 6)
          end
          next
        end
        list.put(keep, c)
        keep += 1
      end
      list.truncate(keep)
    end

    # Before closing a shared connection: taken (or already held), shut
    # down for every holder, its slot freed. False when another worker
    # holds it right now (it stays open, served there).
    #: (Rusp::Connection) -> bool
    def sh_closing(c)
      base = $rusp_el_base
      r = ElasticNative.rusp_sh_take(base, c.sh_slot, c.sh_gen, $rusp_hub_slot, @sh_pid)
      return false if r == 0
      if r == 1
        Native.rusp_shutdown(c.fd)
        ElasticNative.rusp_sh_free(base, c.sh_slot, c.sh_gen, $rusp_hub_slot)
      end
      @dup_n = ElasticNative.rusp_sh_forget(c.fd) if c.borrowed
      @sh_n -= 1 unless c.borrowed
      c.sh_slot = -1
      c.borrowed = false
      c.lent = false
      true
    end

    # Before handing a shared connection to another worker (Elastic): no
    # longer shared (the other holders drop their duplicates). False when
    # another worker holds it right now.
    #: (Rusp::Connection) -> bool
    def sh_unshare(c)
      base = $rusp_el_base
      r = ElasticNative.rusp_sh_take(base, c.sh_slot, c.sh_gen, $rusp_hub_slot, @sh_pid)
      return false if r == 0
      ElasticNative.rusp_sh_free(base, c.sh_slot, c.sh_gen, $rusp_hub_slot) if r == 1
      c.sh_slot = -1
      @sh_n -= 1
      # (reads paused while another worker held it: on again, whether it
      # goes or, the others having no room, stays)
      c.lent = false
      if c.sh_paused
        c.sh_paused = false
        Native.rusp_watch(@pfd, c.fd, 6)
      end
      true
    end

    # The workers that get duplicates of this worker's connections: the
    # next SH_PEERS accepting ones after it, in turn.
    #: () -> Array[Integer]
    def sh_peers
      out = [0]
      out.pop
      n = $rusp_el_workers
      me = $rusp_hub_slot
      k = 1
      while k < n && out.size < SH_PEERS
        j = (me + k) % n
        out << j if (@el_acc_mask >> j) & 1 == 1
        k += 1
      end
      out
    end

    # Shares the connections the sweep found (sweep_slice): a slot each,
    # and their duplicates to the peers, 64 to a datagram.
    def sh_share
      list = @sh_new
      peers = sh_peers
      base = $rusp_el_base
      me = $rusp_hub_slot
      i = 0
      full = peers.empty?
      while i < list.size && !full
        tmp = @sh_tmp
        tmp.clear
        while i < list.size && tmp.size < 64 && !full
          c = list.at(i)
          i += 1
          next unless live?(c) && c.sh_slot < 0 && sh_idle?(c) && @sh_n < SH_PER
          s = ElasticNative.rusp_sh_alloc(base, me, @sh_pid)
          if s < 0
            full = true
            next
          end
          g = ElasticNative.rusp_sh_gen(base, s)
          c.sh_slot = s
          c.sh_gen = g
          @sh_n += 1
          k = tmp.size
          @shbuf.set_value(:s32, k * 4, c.fd)
          @shbuf.set_value(:s32, (64 + k) * 4, s)
          @shbuf.set_value(:s32, (128 + k) * 4, g)
          tmp.push(c)
        end
        next if tmp.empty?
        peers.each { |p| ElasticNative.rusp_el_send_shared(base, p, @shbuf, tmp.size) }
        # (taken busy when allocated: no peer serves it before this)
        k = 0
        while k < tmp.size
          c = tmp.at(k)
          k += 1
          ElasticNative.rusp_sh_release(base, c.sh_slot, c.sh_gen, me, c.last_ms)
        end
        tmp.clear
      end
      list.clear
    end

    # Duplicates another worker shared (el_receive): into the standby
    # poller.
    #: (Integer) -> void
    def sh_received(n)
      ok = @sh && @accepting && @el_mine
      @dup_n = ElasticNative.rusp_sh_add($rusp_el_base, @fdbuf, n, ok ? 1 : 0)
    end

    # Ten times a second: duplicates of connections closed or handed on
    # elsewhere are closed here; a connection whose holder died mid-request
    # (its answer is lost), or whose owner died while nobody held it, is
    # shut down.
    #: (Integer) -> void
    def sh_tick(now)
      base = $rusp_el_base
      me = $rusp_hub_slot
      alive = @el_mask
      @dup_n = ElasticNative.rusp_sh_reap_dups(base, me, @sh_pid, alive) if @dup_n > 0
      list = @lent
      i = 0
      while i < list.size
        c = list.at(i)
        i += 1
        next unless live?(c) && c.lent && c.sh_slot >= 0
        close(c) if ElasticNative.rusp_sh_reap(base, c.sh_slot, c.sh_gen, me, @sh_pid, alive) == 1
      end
    end

    # Every duplicate closed (this worker stops serving other workers'
    # connections: draining, retiring, a restarted loop).
    def sh_drop_dups
      @dup_n = ElasticNative.rusp_sh_drop_all if @dup_n > 0
    end

    # The HTTP/1.1 -> WebSocket handshake (RFC 6455 4.2), then the
    # connection's own `connect` (authentication).
    def upgrade(c, req, out)
      # (single headers looked up in the raw block: no Hash of them all)
      key = req.header("sec-websocket-key")
      return false unless req.get? && key && req.header("upgrade").to_s.downcase == "websocket" &&
                          req.header("connection").to_s.downcase.include?("upgrade") && req.header("sec-websocket-version") == "13"
      proto = req.header("sec-websocket-protocol").to_s.include?("actioncable-v1-json") ? "Sec-WebSocket-Protocol: actioncable-v1-json\r\n" : ""
      # From here the buffer carries binary frames; responses pipelined
      # before the upgrade may hold UTF-8 text, so make it plain bytes.
      out.force_encoding(Encoding::BINARY)
      out << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " <<
             WS.accept_key(key) << "\r\n" << proto << "\r\n"
      conn = Rusp.cable_connection_build
      conn.rusp_setup(c, req, self)
      c.kind = Connection::KIND_WEBSOCKET
      c.qbytes = 0 # (it held head_ms)
      @n_ws += 1
      el_full if @el && @n_ws == Elastic::WS_FULL
      c.cable = conn
      Telemetry.cable(1, req.path) if $rusp_telemetry # telemetry hook
      begin
        conn.connect
        out << WS_WELCOME
      rescue UnauthorizedConnection
        out << WS_UNAUTHORIZED
        out << WS_CLOSE_NORMAL
        c.closing = true
      end
      conn.rusp_connected
      true
    end

    # Bytes arrived on a WebSocket: r new bytes in the read buffer, after
    # whatever partial frame the socket held. Frames are parsed and
    # unmasked where they lie; only a partial frame is copied out.
    #: (Rusp::Connection, Integer) -> void
    def ws_read(c, r)
      pre = c.inbuf
      if pre.empty?
        b = @rbuf
        len = r
      else
        n = pre.bytesize
        len = n + r
        # The frame is still incomplete after this read: append the new
        # bytes and wait (pre is this socket's own String). Copying the
        # partial frame into a buffer and back out on every read made a
        # 1 MiB frame trickled in small segments cost quadratic time.
        if ws_frame_need(pre) > len
          pre << @rbuf.get_string(0, r)
          return
        end
        b = @wbuf
        b = IO::Buffer.new(len) if len > READ_SIZE # one big message: a buffer of its own
        b.set_string(pre, 0)
        b.copy(@rbuf, n, r, 0) if r > 0
      end
      used = ws_frames(c, b, len)
      return unless live?(c)
      if used < len
        c.inbuf = b.get_string(used, len - used)
      elsif !pre.empty?
        c.inbuf = WS_NO_INPUT
      end
    end

    # Bytes the frame starting at s[0] takes, header and mask included;
    # 0 when its header is not all there yet or the frame is past the
    # message cap (ws_frames then decides, and fails it).
    #: (String) -> Integer
    def ws_frame_need(s)
      n = s.bytesize
      return 0 if n < 2
      b1 = s.getbyte(1).to_i
      plen = b1 & 0x7f
      hdr = 2
      if plen == 126
        return 0 if n < 4
        plen = (s.getbyte(2).to_i << 8) | s.getbyte(3).to_i
        hdr = 4
      elsif plen == 127
        return 0 if n < 10
        # (No shift loop: Spinel would type a value grown by shifting in a
        # loop as a Bignum. Top bytes set: far past the cap.)
        return 0 if s.getbyte(2).to_i != 0 || s.getbyte(3).to_i != 0 || s.getbyte(4).to_i != 0 ||
                    s.getbyte(5).to_i != 0 || s.getbyte(6).to_i != 0
        plen = (s.getbyte(7).to_i << 16) | (s.getbyte(8).to_i << 8) | s.getbyte(9).to_i
        hdr = 10
      end
      return 0 if plen > WS_MAX_MESSAGE
      hdr + ((b1 & 0x80) != 0 ? 4 : 0) + plen
    end

    # Client frames (always masked) in b[0, len): fragmentation, ping/pong,
    # close, the 1 MiB message cap; messages go to the channels. Answers
    # how many bytes were consumed.
    #: (Rusp::Connection, IO::Buffer, Integer) -> Integer
    def ws_frames(c, b, len)
      conn = c.cable
      off = 0
      while len - off >= 2 && !c.closing
        b0 = b.get_value(:U8, off)
        b1 = b.get_value(:U8, off + 1)
        fin = (b0 & 0x80) != 0
        op = b0 & 0x0f
        if (b1 & 0x80) == 0 || (b0 & 0x70) != 0
          ws_fail(c, 1002) # clients must mask; no extension was negotiated
          return len
        end
        plen = b1 & 0x7f
        hdr = 2
        if plen == 126
          break if len - off < 4
          plen = (b.get_value(:U8, off + 2) << 8) | b.get_value(:U8, off + 3)
          hdr = 4
        elsif plen == 127
          break if len - off < 10
          # A 64-bit length: anything with its top five bytes set is far
          # past the cap. (No shift loop: Spinel would type a value grown
          # by shifting in a loop as a Bignum.)
          if b.get_value(:U8, off + 2) != 0 || b.get_value(:U8, off + 3) != 0 || b.get_value(:U8, off + 4) != 0 ||
             b.get_value(:U8, off + 5) != 0 || b.get_value(:U8, off + 6) != 0
            ws_fail(c, 1009)
            return len
          end
          plen = (b.get_value(:U8, off + 7) << 16) | (b.get_value(:U8, off + 8) << 8) | b.get_value(:U8, off + 9)
          hdr = 10
        end
        if plen > WS_MAX_MESSAGE
          ws_fail(c, 1009)
          return len
        end
        if op >= 8 && (plen > 125 || !fin)
          ws_fail(c, 1002) # control frames are short and never fragmented
          return len
        end
        need = hdr + 4 + plen
        break if len - off < need
        m = off + hdr
        p = m + 4
        WS.unmask(b, m, p, plen) if plen > 0
        off += need
        if op == 0x1 || op == 0x2
          unless conn.frag.nil?
            ws_fail(c, 1002) # a new message inside a fragmented one
            return len
          end
          if fin
            ws_message(c, b, p, plen)
          else
            conn.frag = b.get_string(p, plen)
            conn.frag_op = op
          end
        elsif op == 0x0
          f = conn.frag
          if f.nil?
            ws_fail(c, 1002) # a continuation of nothing
            return len
          end
          f << b.get_string(p, plen)
          if f.bytesize > WS_MAX_MESSAGE
            ws_fail(c, 1009)
            return len
          end
          if fin
            conn.frag = nil
            cable_message(c, f)
          end
        elsif op == 0x8
          ws_out(c) << WS.frame(8, plen >= 2 ? b.get_string(p, 2) : "")
          c.closing = true
        elsif op == 0x9
          ws_out(c) << WS.frame(0xA, b.get_string(p, plen))
        elsif op == 0xA
          nil
        else
          ws_fail(c, 1002)
          return len
        end
      end
      off
    end

    def ws_fail(c, code)
      ws_out(c) << WS.frame(8, ((code >> 8) & 255).chr + (code & 255).chr)
      c.closing = true
    end

    # The output of a WebSocket. Once drained, its buffer goes back to
    # the pool and the socket holds the shared empty one.
    #: (Rusp::Connection) -> void
    def ws_flush(c)
      if ws_queued(c) > WS_MAX_QUEUE
        close(c)
        return
      end
      q = c.q
      return ws_flush_queue(c, q) if q && !q.empty?
      out = c.out
      total = out.bytesize
      off = c.out_off
      fd = c.fd
      while off < total
        # Every argument a plain local: Spinel then hands C the String's
        # own bytes (no copy of the buffer per write).
        len = total - off
        w = Native.rusp_write(fd, out, off, len)
        if w == -1 || w == -3
          c.out_off = off
          http_keep_rest(c, out, off, total) # (the handshake's 101, from the loop's buffer)
          write_blocked(c, w == -3)
          return
        end
        if w < 0
          close(c)
          return
        end
        off += w
        c.last_ms = @pass_ms if c.write_wait # draining: not stalled (sweep_check, bp_update)
      end
      c.out_off = 0
      ws_drop_head(c, out, total)
      ws_drained(c)
    end

    # `out` has been written: back to the shared empty buffer (an own one
    # of up to 16 KB goes back to the pool).
    #: (Rusp::Connection, String, Integer) -> void
    def ws_drop_head(c, out, total)
      if c.out_shared
        c.out_shared = false
        c.out = WS_IDLE_OUT
      elsif !out.empty? # (not the idle buffer: see ws_out)
        c.out = WS_IDLE_OUT
        if total <= 16_384 && @out_pool.size < 64 && !out.frozen? && !out.equal?(@http_out)
          out.clear
          @out_pool << out
        end
      end
    end

    # Nothing is left to write.
    #: (Rusp::Connection) -> void
    def ws_drained(c)
      if c.write_wait
        c.write_wait = false
        Native.rusp_watch(@pfd, c.fd, 2)
      end
      close(c) if c.closing
    end

    # Writes `out` and the frames queued behind it, up to 64 KB a write,
    # gathered in the loop's buffer (the frames themselves stay shared).
    #: (Rusp::Connection, Array[String]) -> void
    def ws_flush_queue(c, q)
      ws_seal(c)
      fd = c.fd
      out = c.out
      if out.equal?(@http_out)
        # (the handshake's 101 in the loop's buffer: copied out first)
        c.out = out.byteslice(c.out_off, out.bytesize - c.out_off).to_s
        c.out_off = 0
      end
      tmp = @ws_tmp
      while true
        out = c.out
        off = c.out_off
        tmp.clear
        if off == 0
          tmp << out
        else
          tmp << out.byteslice(off, out.bytesize - off).to_s
        end
        i = 0
        while i < q.size && tmp.bytesize < 65_536
          tmp << q[i]
          i += 1
        end
        len = tmp.bytesize
        if len == 0
          ws_drop_head(c, out, 0)
          ws_drained(c)
          return
        end
        w = Native.rusp_write(fd, tmp, 0, len)
        if w == -1 || w == -3
          write_blocked(c, w == -3)
          return
        end
        if w < 0
          close(c)
          return
        end
        c.last_ms = @pass_ms if c.write_wait # draining: not stalled (sweep_check, bp_update)
        # Consume w bytes: the rest of `out`, then whole frames, then part
        # of one, which becomes the new `out`.
        rest = out.bytesize - off
        if w < rest
          c.out_off = off + w
          next
        end
        w -= rest
        ws_drop_head(c, out, out.bytesize)
        c.out_off = 0
        while !q.empty?
          e = q.shift
          c.qbytes -= e.bytesize
          if w < e.bytesize
            c.out = e
            c.out_shared = e.frozen?
            c.out_off = w
            w = 0
            break
          end
          w -= e.bytesize
        end
        if q.empty?
          c.qbytes = 0
          if c.out.equal?(WS_IDLE_OUT)
            ws_drained(c)
            return
          end
          # (the part-written frame is the last: written as `out` alone)
          return ws_flush(c)
        end
        if c.out.equal?(WS_IDLE_OUT)
          e = q.shift
          c.qbytes -= e.bytesize
          c.out = e
          c.out_shared = e.frozen?
        end
      end
    end

    # One complete text/binary message in b[p, p + n). The common
    # "message" command goes through the scanner straight to the action;
    # anything else through JSON (cable_message).
    #: (Rusp::Connection, IO::Buffer, Integer, Integer) -> void
    def ws_message(c, b, p, n)
      @work += 1
      sc = @scanner
      conn = c.cable
      if conn && sc.message(b, p, p + n)
        ch = conn.rusp_first_sub
        if ch && sc.ident_is?(b, ch.rusp_ident.raw)
          cable_perform(ch, sc.action, sc.data)
          return
        end
        more = conn.rusp_more_subs
        if more
          i = 0
          while i < more.size
            ch = more[i]
            if sc.ident_is?(b, ch.rusp_ident.raw)
              cable_perform(ch, sc.action, sc.data)
              return
            end
            i += 1
          end
        end
      end
      # A subscribe with an identifier subscribed with already on this
      # loop (every client of a channel after the first): no JSON parse.
      if conn && sc.subscribe?(b, p, p + n)
        id = @idents_raw[b.get_string(sc.id_off, sc.id_len)]
        if id
          cable_subscribe_command(c, conn, id.name)
          return
        end
      end
      cable_message(c, b.get_string(p, n))
    end

    #: (Rusp::Channel, String, Hash[String, untyped]) -> void
    def cable_perform(ch, action, data)
      Telemetry.message_start(ch, action) if $rusp_telemetry # telemetry hook: message trace
      ch.rusp_perform(action, data)
      Telemetry.message_stop(ch, action) if $rusp_telemetry # telemetry hook
    rescue => e
      Rusp.log_error(e, "#{ch.class.name}##{action}")
      Telemetry.message_stop(ch, action) if $rusp_telemetry # telemetry hook (failed: the trace is kept)
    end

    # The cable command protocol: subscribe / unsubscribe / message.
    #: (Rusp::Connection, String) -> void
    def cable_message(c, text)
      text.force_encoding(Encoding::UTF_8)
      unless text.valid_encoding?
        ws_fail(c, 1007) # RFC 6455 8.1: text must be UTF-8
        return
      end
      conn = c.cable
      msg = begin
        JSON.parse_untrusted(text)
      rescue JSON::ParserError
        nil
      end
      return unless msg.is_a?(Hash)
      cmd = msg["command"].to_s
      ident = msg["identifier"].to_s
      if cmd == "subscribe"
        cable_subscribe_command(c, conn, ident)
      elsif cmd == "unsubscribe"
        ch = conn.rusp_sub(ident)
        if ch
          conn.rusp_remove_sub(ch)
          cable_drop(ch)
        end
      elsif cmd == "message"
        ch = conn.rusp_sub(ident)
        return if ch.nil?
        data = begin
          JSON.parse_untrusted(msg["data"].to_s)
        rescue JSON::ParserError
          nil
        end
        return unless data.is_a?(Hash)
        cable_perform(ch, data["action"].to_s, data)
      end
    end

    #: (Rusp::Connection, Rusp::CableConnection, String) -> void
    def cable_subscribe_command(c, conn, ident)
      return if conn.rusp_sub(ident)
      # Each subscription is a channel object and stream entries: a client
      # sending endless distinct identifiers would grow memory without bound.
      if conn.rusp_sub_count >= WS_MAX_SUBSCRIPTIONS || ident.bytesize > 4096
        ws_out(c) << WS.frame(1, "{\"identifier\":" + JSON.generate(ident[0, 256].to_s) + ",\"type\":\"reject_subscription\"}")
        return
      end
      # An identifier other sockets on this loop subscribed with is parsed
      # already (100,000 clients of one channel: one parse, not 100,000).
      known = @idents[ident]
      name = known ? known.channel : ""
      if name.empty?
        idh = begin
          JSON.parse_untrusted(ident)
        rescue JSON::ParserError
          nil
        end
        name = idh.is_a?(Hash) ? idh["channel"].to_s : ""
      end
      ch = name.empty? ? nil : Rusp.channel_build(name)
      if ch.nil?
        ws_out(c) << WS.frame(1, "{\"identifier\":" + JSON.generate(ident) + ",\"type\":\"reject_subscription\"}")
        return
      end
      id = cable_ident(ident)
      id.channel = name if id.channel.empty?
      ch.rusp_setup(conn, id)
      begin
        ch.subscribed
      rescue => e
        Rusp.log_error(e, "#{name}#subscribed")
        ch.reject
      end
      if ch.rejected?
        ch.stop_all_streams
        cable_release_ident(id)
        ws_out(c) << WS.frame(1, "{\"identifier\":" + id.quoted + ",\"type\":\"reject_subscription\"}")
      else
        conn.rusp_add_sub(ch)
        Telemetry.cable(3, ch.class.name.to_s) if $rusp_telemetry # telemetry hook
        ws_share(c, id.confirm_frame)
      end
    end

    # Interned per loop while anything is subscribed with it.
    #: (String) -> Rusp::CableIdent
    def cable_ident(name)
      id = @idents[name]
      if id.nil?
        id = CableIdent.new(name.freeze)
        @idents[name] = id
        @idents_raw[id.raw] = id
      end
      id.refs += 1
      id
    end

    #: (Rusp::CableIdent) -> void
    def cable_release_ident(id)
      id.refs -= 1
      return if id.refs > 0
      @idents.delete(id.name)
      @idents_raw.delete(id.raw)
    end

    #: (Rusp::Channel) -> void
    def cable_drop(ch)
      Telemetry.cable(4, ch.class.name.to_s) if $rusp_telemetry # telemetry hook
      ch.stop_all_streams
      begin
        ch.unsubscribed
      rescue => e
        Rusp.log_error(e, "#{ch.class.name}#unsubscribed")
      end
      cable_release_ident(ch.rusp_ident)
    end

    #: (Rusp::Connection) -> void
    def cable_disconnected(c)
      conn = c.cable
      return if conn.nil?
      Telemetry.cable(2, "") if $rusp_telemetry # telemetry hook
      conn.rusp_close
      conn.rusp_take_subs.each { |ch| cable_drop(ch) }
      begin
        conn.disconnect
      rescue => e
        Rusp.log_error(e, "cable disconnect")
      end
    end
  end

  # A worker process: one event loop thread per core, watched by the main
  # thread, which restarts any loop thread that dies.
  class Server
    #: (Rusp::App, Integer, Rusp::Config) -> void
    def initialize(app, lfd, config)
      @app = app
      @lfd = lfd
      @cfg = config
    end

    # One event loop, on this process's only thread. Programs that never
    # touch Thread link Spinel's single-threaded runtime, which skips the
    # thread-local bookkeeping the threaded one does on every call frame.
    # `require "rusp/server/threads"` swaps in a multi-loop version of this method.
    def run
      if @cfg.threads > 1
        Rusp.log("RUSP_THREADS=#{@cfg.threads} needs `require \"rusp/threads\"`; running one loop per worker")
      end
      EventLoop.new(0, @app, @lfd, @cfg).run
    end
  end

  # The master process. It owns the listening socket and supervises every
  # long-running process of the server as a tree of child specifications
  # (lib/rusp/server/supervision.rb): the web workers, the job runner, the
  # app's own children (Rusp.supervise), the WAL checkpointer. A child
  # that exits is handled by its restart policy and its group's strategy,
  # with a per-child backoff and a per-group restart intensity, so a child
  # that dies at boot cannot spin and a crash loop is reported (logs,
  # telemetry, a 503 from /up) instead of hidden.
  #
  # It maps the broadcast hub (Rusp::Hub) before it forks anything, so
  # the workers exchange broadcasts directly; it only tells them when one
  # of them is gone.
  class Supervisor
    JOBS_IDX = 1_000
    CHECKPOINT_IDX = 1_001
    DB_STEP_IDX = 1_002
    APP_IDX = 2_000 # an app child: APP_IDX + its index in Rusp::SUPERVISED
    DYN_IDX = 100_000 # dynamic children: DYN_IDX and up
    # @rbs @children: Hash[Integer, Integer]
    # @rbs @starts: Hash[Integer, Integer]
    # @rbs @specs: Hash[Integer, Rusp::ChildSpec]

    def initialize(app, lfd, config)
      @app = app
      @lfd = lfd
      @cfg = config
      @children = {}
      @starts = {}
      @jobs_started = false
      # On-demand workers (Config#min_workers): which slots run, and the
      # ones asked to stop for being idle (not restarted when they exit).
      @on_demand = false
      @slot_pid = [0]
      @slot_pid.pop
      @sat_checks = 0 # consecutive checks with every accepting worker saturated
      @stuck_checks = 0 # ... with no worker able to accept
      @busy_checks = 0 # ... with an accepting worker past Memory::BUSY and none spare
      @grown_at = 0
      @verbose = ENV["RUSP_ELASTIC_LOG"] == "1"
      # The tree: children by process index, groups in start order.
      @specs = {}
      @groups = [SupervisionGroup.new("")]
      @groups.pop
      @web = SupervisionGroup.new("web")
      @shutdown = false
      @stop_order = [ChildSpec.new("", 0, 0)] # every child, in stop order (the reverse of the tree)
      @stop_order.pop
      @stop_i = 0
      @step_sent = false
      @ckpt_process = false
      @dirty = true
      @heartbeats = false
      @published_ms = 0
      @started_wall = Supervision.wall_ms
      @status_path = Supervision.status_path
      @status_failed = false
      @wake_r = -1
      # Replacements (crashes, stalls, retirements), newest last, with the
      # time from the exit to the successor accepting: the dashboard's log.
      @ev_wall = [0]
      @ev_wall.pop
      @ev_child = [""]
      @ev_child.pop
      @ev_what = [""]
      @ev_what.pop
      @ev_reason = [""]
      @ev_reason.pop
      @ev_ms = [0]
      @ev_ms.pop
      @ev_first = 0 # events dropped from the front (indexes stay valid)
      # A worker whose loop has not ticked for this long is killed and
      # replaced (0: never). It must exceed the longest request the app
      # runs in its loop.
      @stall_ms = Supervision.env_i("RUSP_WORKER_STALL_MS", 10_000)
      # dynamic children: free heartbeat and hub slots, the next index
      @dyn_beats = [0]
      @dyn_beats.pop
      @dyn_hubs = [0]
      @dyn_hubs.pop
      @dyn_next = 0
      # answers to requests, sent once the state they describe is published
      @ans_slot = [0]
      @ans_slot.pop
      @ans_res = [0]
      @ans_res.pop
      @ans_pid = [0]
      @ans_pid.pop
      @ans_err = [""]
      @ans_err.pop
    end

    def run
      # (opened before any fork: every process of this program inherits it)
      Native.rusp_text_open if Native::TEXT_RELEASE
      extra = 0 # broadcast hub slots for app and dynamic children
      extra = Rusp::SUPERVISED.size + (Rusp::DYNAMIC_GROUPS.empty? ? 0 : Supervision::DYN_HUB) if RUSP_SUPERVISION_TREE
      Hub.setup(@cfg.workers, extra)
      $rusp_sv_base = SupervisionNative.rusp_sv_create
      fds = CableNative.rusp_pipe2 # (Rusp.supervisor's requests wake the master)
      if fds >= 0
        @wake_r = fds & 0xffffffff
        $rusp_sv_wake = fds >> 32
        SupervisionNative.rusp_sv_sigchld($rusp_sv_wake) # (a child's death wakes the loop)
      end
      n = @cfg.workers
      dyn_pools(n) if RUSP_SUPERVISION_TREE
      n.times { @slot_pid << 0 }
      # Elastic workers send new connections to as few workers as the load
      # needs, so the others need not exist until it needs them.
      @on_demand = n > 1 && @cfg.threads == 1 && @cfg.min_workers >= 0 && @cfg.min_workers < n && Elastic.enabled? && !$rusp_el_pinned
      $rusp_on_demand = @on_demand # (workers past min_workers stop when idle)
      first = @on_demand ? [@cfg.min_workers, 1].max : n
      if $rusp_db_setup != 0 && (!@on_demand || first > 1)
        # Several workers start at once: the setup runs first, as the
        # database boot step.
        $rusp_db_step = $rusp_db_setup
        $rusp_db_setup = 0
      end
      build_tree(n)
      # Children start in tree order: system, the app's groups, jobs, web.
      # Boot steps run where they stand, each before what follows it; the
      # listening socket opens just before the first worker.
      jobs_decided = false
      all_leaves.each do |s|
        if !jobs_decided && s.idx != DB_STEP_IDX
          # (after the database step, which tells whether jobs wait, and
          # before any other process forks: they inherit whether an enqueue
          # wakes us for a lazily started job runner)
          @jobs_started = Rusp.jobs_runner_at_boot?
          jobs_decided = true
        end
        open_listener if s.ctype == Supervision::WORKER && @lfd < 0
        next if s.ctype == Supervision::WORKER && s.idx >= first
        next if s.ctype == Supervision::JOBS && !@jobs_started
        if s.ctype == Supervision::STEP
          run_boot_step(s)
        else
          launch_child(s, Native.rusp_now_ms)
          wait_ready(s) if RUSP_SUPERVISION_TREE && s.ready_ms > 0
        end
      end
      open_listener if @lfd < 0
      @grown_at = Native.rusp_now_ms
      publish(@grown_at)
      Rusp.boot_log(@cfg) # (after the fork: the first worker starts while the master logs)
      retire_previous_generation
      # The boot's text pages: the master runs little more than this loop.
      Native.rusp_text_release if Native::TEXT_RELEASE
      # Until every child has stopped after SIGTERM/SIGINT. (With nothing
      # running -- on-demand workers all idle, a failed group in its
      # cool-down -- the master keeps watching.)
      until Rusp.stopping? && @children.empty?
        reexec if Rusp.reload_requested? && !Rusp.stopping?
        # A lazily started job runner: the first enqueue asks for it.
        if !@jobs_started && !Rusp.stopping? && Rusp.jobs_runner_requested?
          @jobs_started = true
          js = @specs[JOBS_IDX]
          launch_child(js, Native.rusp_now_ms) if !js.nil? && js.state == Supervision::S_IDLE
        end
        begin_shutdown if Rusp.stopping? && !@shutdown
        shutdown_tick(Native.rusp_now_ms) if @shutdown
        if @on_demand && !Rusp.stopping?
          on_demand_wait
          on_demand_tick
        else
          SupervisionNative.rusp_sv_sleep(@wake_r, 50) # (a request to the master ends it early)
        end
        Rusp.master_tick(Native.rusp_now_ms) unless Rusp.stopping? || @ckpt_process
        while true
          pid = SupervisionNative.rusp_sv_reap # (pid and status as integers: typed code, a smaller binary)
          if pid < 0
            @children.clear # nothing left to reap
            break
          end
          break if pid == 0
          sig = SupervisionNative.rusp_sv_wsig # (the signal that ended it, 0: none)
          code = SupervisionNative.rusp_sv_wcode # (its exit status, -1: a signal)
          SupervisionNative.rusp_sv_task_release_pid($rusp_sv_base, pid) # (the unique tasks it was running)
          idx = @children.delete(pid)
          next if idx.nil?
          @slot_pid[idx] = 0 if idx < n && @slot_pid[idx] == pid
          hub_gone(idx, pid) if idx < n || idx == JOBS_IDX
          s = @specs[idx]
          next if s.nil?
          now = Native.rusp_now_ms
          s.os_pid = 0
          s.kill_at = 0
          s.exited_ms = now
          s.exit_reason = describe(sig, code)
          s.exited_wall = Supervision.wall_ms
          @dirty = true
          if Rusp.stopping?
            s.state = Supervision::S_STOPPED
            s.in_batch = false
            next
          end
          if idx == 0 && $rusp_db_setup != 0 && sig == 0 && code == Memory::DB_SETUP_STATUS
            $rusp_db_setup_failed = true
            $rusp_stopping = true
            next
          end
          if idx < n && sig == 0 && s.stop_reason == Supervision::STOP_NONE
            # Stopped for being idle (EventLoop#retire_check): the load forks it again.
            if code == Memory::RETIRE_STATUS
              s.state = Supervision::S_IDLE
              s.exit_reason = "idle"
              next
            end
            if code == Memory::RECYCLE_STATUS
              s.exit_reason = "recycled"
              spawn(idx) # it gave its memory back (Config#recycle_mb); nothing failed
              next
            end
            if code == Memory::POISONED_STATUS || code == Memory::MEMCAP_STATUS
              # past its error budget or its memory cap: replaced at once, not a crash
              what = code == Memory::POISONED_STATUS ? "error budget" : "memory cap"
              s.exit_reason = "retired: " + what
              Rusp.log(Supervision.msg(1, s.log_name, what, "", pid, 0, 0))
              note_event(s, what, Supervision.msg(2, "", "", "", pid, 0, 0))
              spawn(idx)
              next
            end
          end
          child_exited(s, sig != 0 || code != 0, pid, now)
        end
        tree_tick(Native.rusp_now_ms)
        requests(Native.rusp_now_ms) if RUSP_SUPERVISION_TREE
        publish(Native.rusp_now_ms)
        answer_requests if RUSP_SUPERVISION_TREE
      end
      shutdown_tick(Native.rusp_now_ms) if @shutdown # (the steps left hold no process: the system group's tasks)
      publish(Native.rusp_now_ms)
      File.delete(@status_path) if !@status_path.empty? && File.exist?(@status_path)
      Rusp.log("all workers stopped")
    end

    private

    # ---- The tree -------------------------------------------------------------

    # system, then the app's root groups (in the order first named), then
    # jobs, then web. In each group its built-in children come first, then
    # the app's children and nested groups in the order they were declared.
    def build_tree(n)
      if Rusp.checkpointer?
        # (in the master: no process, no memory of its own; RUSP_CHECKPOINTER=process
        # moves it into a child of its own, so not even SQLite runs in the master)
        @ckpt_process = ENV["RUSP_CHECKPOINTER"] == "process"
      end
      parents = {} # group -> its parent: nested groups
      first = {} # group -> the first declaration naming it (its place)
      roots = ["system"]
      tree_roots(roots, parents, first) if RUSP_SUPERVISION_TREE # (the app's groups)
      roots << "jobs"
      roots << "web"
      beats = SupervisionNative.rusp_sv_beats_max
      roots.each { |nm| make_group(nm, -1, 0, n, parents, first, beats) }
      @web = group_named("web")
      @web.strategy = Supervision::ONE_FOR_ONE
    end

    # One group (and, inside it, its nested groups): answers its index.
    def make_group(name, parent, depth, n, parents, first, beats)
      g = configured_group(name, n)
      g.position = @groups.size
      g.parent = parent
      g.level = depth
      @groups << g
      case name
      when "system"
        if $rusp_db_step != 0
          d = ChildSpec.new("database", Supervision::STEP, DB_STEP_IDX)
          d.restart = Supervision::TEMPORARY
          add_child(g, d)
        end
        if Rusp.checkpointer?
          c = ChildSpec.new("checkpointer", @ckpt_process ? Supervision::CHECKPOINTER : Supervision::TASK, CHECKPOINT_IDX)
          c.shutdown_ms = 5000
          add_child(g, c)
        end
      when "jobs"
        if Rusp.jobs_enabled?
          j = ChildSpec.new("jobs", Supervision::JOBS, JOBS_IDX)
          j.shutdown_ms = @cfg.shutdown_grace_ms + 5000
          add_child(g, j)
        end
      when "web"
        w = 0
        while w < n
          c = ChildSpec.new("worker.#{w}", Supervision::WORKER, w)
          # (a worker enforces RUSP_SHUTDOWN_GRACE_MS itself; the kill is the backstop)
          c.shutdown_ms = @cfg.shutdown_grace_ms + 2000
          add_child(g, c)
          w += 1
        end
      end
      tree_entries(g, name, n, parents, first, beats) if RUSP_SUPERVISION_TREE # (the app's children and nested groups)
      g.position
    end

    #: (Rusp::SupervisionGroup, Rusp::ChildSpec) -> void
    def add_child(g, c)
      c.gi = g.position
      g.members << c
      @specs[c.idx] = c
    end

    #: (String) -> Rusp::SupervisionGroup
    def group_named(name)
      @groups.each { |g| return g if g.name == name }
      @web
    end

    # The children of a group and of the groups nested in it, in start order.
    #: (Rusp::SupervisionGroup) -> Array[Rusp::ChildSpec]
    def leaves(g)
      out = [ChildSpec.new("", 0, 0)]
      out.pop
      collect_leaves(g, out)
      out
    end

    def collect_leaves(g, out)
      g.members.each do |m|
        if m.ctype == Supervision::GROUP
          collect_leaves(@groups[m.subgroup], out)
        else
          out << m
        end
      end
    end

    # Every child of the tree, in start order.
    def all_leaves
      out = [ChildSpec.new("", 0, 0)]
      out.pop
      @groups.each { |g| collect_leaves(g, out) if g.parent < 0 }
      out
    end

    def ancestor_failed?(g)
      p = g.parent
      while p >= 0
        return true if @groups[p].in_failure
        p = @groups[p].parent
      end
      false
    end

    # A group with the defaults (RUSP_MAX_RESTARTS, RUSP_MAX_RESTARTS_WITHIN_S,
    # RUSP_GROUP_COOLDOWN_S) and the app's Rusp.supervision_group settings.
    # The web group allows one restart per worker in the window, at least
    # the default: a pool of identical children.
    def configured_group(name, n)
      g = SupervisionGroup.new(name)
      g.max_restarts = n if name == "web" && n > g.max_restarts
      group_settings(g) if RUSP_SUPERVISION_TREE # (Rusp.supervision_group)
      g
    end

    # A boot step, synchronously: what follows it starts once it is done.
    def run_boot_step(s)
      t0 = Native.rusp_now_ms
      s.state = Supervision::S_RUNNING
      s.started_wall = Supervision.wall_ms
      @dirty = true
      publish(t0)
      why = ""
      if s.idx == DB_STEP_IDX
        # (it logs and exits with 1 when the setup fails: nothing has started before it)
        Rusp.boot_database_in_child($rusp_db_step == 1)
        $rusp_db_step = 0
      else
        why = app_step(s) if RUSP_SUPERVISION_TREE
      end
      took = Native.rusp_now_ms - t0
      s.state = why.empty? ? Supervision::S_DONE : Supervision::S_FAILED
      s.exit_reason = why.empty? ? Supervision.msg(3, "", "", "", took, 0, 0) : Supervision.msg(4, why, "", "", took, 0, 0)
      s.exited_wall = Supervision.wall_ms
      @dirty = true
      abort_startup(Supervision.msg(5, s.child_id, why, "", 0, 0, 0)) unless why.empty?
      Rusp.log(Supervision.msg(6, s.child_id, "", "", took, 0, 0))
    end

    # Just before the first worker: until now connections were refused.
    def open_listener
      return if @lfd >= 0
      lfd = Rusp.open_listener(@cfg)
      abort_startup(Supervision.msg(7, @cfg.host, "", "", @cfg.port, 0, 0)) if lfd < 0
      @lfd = lfd
    end

    # A boot step failed (or a ready child did not come up, or the socket
    # would not open): what started is stopped, in reverse order, and the
    # program exits with 1. No worker has accepted anything.
    def abort_startup(msg)
      Logging.write(Logging::ERROR, Supervision.msg(8, msg, "", "", 0, 0, 0))
      $rusp_stopping = true
      begin_shutdown
      until @children.empty?
        now = Native.rusp_now_ms
        shutdown_tick(now)
        tree_tick(now)
        sleep 0.02
        while true
          pid, _st = begin
            Process.wait2(-1, Process::WNOHANG)
          rescue Errno::ECHILD
            @children.clear
            [nil, nil]
          end
          break if pid.nil?
          idx = @children.delete(pid)
          next if idx.nil?
          sp = @specs[idx]
          sp.os_pid = 0 unless sp.nil?
        end
      end
      File.delete(@status_path) if !@status_path.empty? && File.exist?(@status_path)
      exit(1)
    end

    # Starts (or restarts) one child. A restart counts in its restarts.
    #: (Rusp::ChildSpec, Integer) -> void
    def launch_child(s, now)
      return if s.ctype == Supervision::STEP || s.ctype == Supervision::GROUP
      s.restarts += 1 if s.started_wall > 0
      s.in_batch = false
      s.stop_reason = Supervision::STOP_NONE
      case s.ctype
      when Supervision::WORKER
        spawn(s.idx) if @slot_pid[s.idx] == 0
      when Supervision::JOBS
        spawn(JOBS_IDX)
      when Supervision::TASK
        s.state = Supervision::S_RUNNING
        s.os_pid = 0
        s.started_ms = now
        s.started_wall = Supervision.wall_ms
      else
        spawn_service(s)
      end
      @dirty = true
    end

    # Sends SIGTERM; SIGKILL follows at the child's shutdown deadline.
    #: (Rusp::ChildSpec, Integer, Integer) -> void
    def halt_child(s, why, now)
      s.stop_reason = why
      s.state = Supervision::S_STOPPING
      s.kill_at = now + s.shutdown_ms
      signal(s.os_pid)
      @dirty = true
    end

    # A child exited on its own (or after the master stopped it for a
    # sibling or a stale heartbeat): its restart policy, its group's
    # intensity and strategy decide what happens.
    #: (Rusp::ChildSpec, bool, Integer, Integer) -> void
    def child_exited(s, failed, pid, now)
      g = @groups[s.gi]
      why = s.stop_reason
      s.stop_reason = Supervision::STOP_NONE
      if RUSP_SUPERVISION_TREE && why == Supervision::STOP_REMOVE
        Rusp.log(Supervision.msg(9, s.log_name, s.exit_reason, "", pid, 0, 0))
        dyn_remove(s)
        return
      end
      if why == Supervision::STOP_STRATEGY
        s.state = g.in_failure ? Supervision::S_HELD : Supervision::S_WAITING # restarts with its group's batch
        return
      end
      abnormal = failed || why == Supervision::STOP_HEARTBEAT || why == Supervision::STOP_STALL
      if why == Supervision::STOP_STALL
        s.exit_reason = Supervision.msg(10, s.exit_reason, "", "", @stall_ms, 0, 0)
      end
      s.exit_reason = Supervision.msg(11, s.exit_reason, "", "", s.heartbeat_ms / 1000, 0, 0) if why == Supervision::STOP_HEARTBEAT
      if s.restart == Supervision::TEMPORARY || (s.restart == Supervision::TRANSIENT && !abnormal)
        s.state = Supervision::S_EXITED
        s.in_batch = false
        Rusp.log(Supervision.msg(12, s.log_name, s.exit_reason, Supervision::POLICIES[s.restart], pid, 0, 0))
        emit_exit(s, g, "exited", now)
        dyn_remove(s) if RUSP_SUPERVISION_TREE && s.ctype == Supervision::DYNAMIC
        return
      end
      lived = now - s.started_ms
      # A fresh process at once; one that keeps dying within a second of
      # starting backs off (100 ms doubling to 5 s).
      delay = lived < 1000 ? [s.backoff_ms * 2, 5000].min : 0
      note_event(s, why == Supervision::STOP_STALL ? "stall" : why == Supervision::STOP_HEARTBEAT ? "heartbeat" : "crash",
                 Supervision.msg(13, s.exit_reason, "", "", pid, 0, 0))
      s.backoff_ms = delay
      if g.in_failure
        s.state = Supervision::S_HELD
        s.in_batch = false
        Rusp.log(Supervision.msg(14, s.log_name, s.exit_reason, g.name, pid, 0, 0))
        emit_exit(s, g, "held", now)
        return
      end
      g.restart_log << now
      if g.recent_restarts(now) > g.max_restarts
        s.state = Supervision::S_HELD
        s.in_batch = false
        fail_group(g, Supervision.msg(15, s.log_name, s.exit_reason, "", pid, 0, 0), now)
        emit_exit(s, g, "held", now)
        return
      end
      Rusp.log(Supervision.msg(16, s.log_name, s.exit_reason, "", pid, delay, 0))
      emit_exit(s, g, "restart", now)
      s.state = Supervision::S_BACKOFF
      s.restart_at = now + delay
      if g.strategy == Supervision::ONE_FOR_ONE
        launch_child(s, now) if delay == 0
        return
      end
      # rest_for_one / one_for_all: the siblings it takes along are stopped
      # (last first, one at a time: tree_tick) and everyone restarts in order.
      if RUSP_SUPERVISION_TREE # (the fixed groups are one_for_one)
        s.in_batch = true
        mark_siblings(g, g.members.index(s).to_i, now + delay)
      end
    end

    # A replacement for the dashboard's log; its latency is filled in when
    # the successor accepts (tree_tick).
    #: (Rusp::ChildSpec, String, String) -> void
    def note_event(s, what, reason)
      if @ev_wall.size >= 64
        @ev_wall.shift
        @ev_child.shift
        @ev_what.shift
        @ev_reason.shift
        @ev_ms.shift
        @ev_first += 1
      end
      @ev_wall << Supervision.wall_ms
      @ev_child << s.log_name
      @ev_what << what
      @ev_reason << reason
      @ev_ms << -1
      s.event_slot = @ev_first + @ev_wall.size - 1
      @dirty = true
    end

    # Past its restart intensity: the group's stopped children stay down
    # until the cool-down ends; /up answers 503 meanwhile.
    #: (Rusp::SupervisionGroup, String, Integer) -> void
    def fail_group(g, last, now)
      g.in_failure = true
      g.failure_count += 1
      g.retry_at = now + g.cooldown_ms
      g.reason = Supervision.msg(17, last, "", "", g.restart_log.size, g.within_ms / 1000, g.max_restarts)
      g.pending = false
      leaves(g).each do |m|
        if m.os_pid == 0 && (m.state == Supervision::S_BACKOFF || m.state == Supervision::S_WAITING)
          m.state = Supervision::S_HELD
        end
        m.in_batch = false
      end
      Logging.write(Logging::ERROR, Supervision.msg(18, g.name, g.reason, "", g.cooldown_ms / 1000, 0, 0))
      emit_sv("rusp.supervisor.group_failed", "restarts", g.restart_log.size, "within", g.within_ms / 1000, "cooldown", g.cooldown_ms / 1000,
              "", g.name, g.reason, "") if $rusp_telemetry
      @dirty = true
      escalate(g, now) if RUSP_SUPERVISION_TREE # (a nested group's parent)
    end

    # The cool-down is over: a fresh count, and the held children start
    # again, in order.
    #: (Rusp::SupervisionGroup, Integer) -> void
    def retry_group(g, now)
      g.in_failure = false
      g.restart_log.clear
      reset_nested(g) if RUSP_SUPERVISION_TREE # (the groups inside it get a fresh count too)
      mine = leaves(g)
      held = 0
      mine.each { |m| held += 1 if m.state == Supervision::S_HELD }
      Logging.write(Logging::WARN, Supervision.msg(19, g.name, "", "", held, 0, 0))
      emit_sv("rusp.supervisor.group_retry", "held", held, "", 0, "", 0, "", g.name, g.reason, "") if $rusp_telemetry
      g.reason = ""
      mine.each { |m| launch_child(m, now) if m.state == Supervision::S_HELD }
      @dirty = true
    end

    #: (Rusp::ChildSpec, Rusp::SupervisionGroup, String, Integer) -> void
    def emit_exit(s, g, action, now)
      emit_sv("rusp.supervisor.exit", "uptime", now - s.started_ms, "restarts", s.restarts, "", 0, s.child_id, g.name, s.exit_reason, action) if $rusp_telemetry
    end

    # The tree's telemetry events, built in one place (empty names are left out).
    #: (String, String, Integer, String, Integer, String, Integer, String, String, String, String) -> void
    def emit_sv(event, k1, v1, k2, v2, k3, v3, child, group, reason, action)
      m = { k1 => v1.to_f }
      m[k2] = v2.to_f unless k2.empty?
      m[k3] = v3.to_f unless k3.empty?
      meta = { "group" => group, "reason" => reason }
      meta["child"] = child unless child.empty?
      meta["action"] = action unless action.empty?
      Telemetry.emit(event, m, meta)
    end

    # Every turn of the loop: kill deadlines, heartbeats, due restarts,
    # batches (rest_for_one, one_for_all), cool-downs.
    #: (Integer) -> void
    def tree_tick(now)
      @specs.each_value do |s|
        next if s.os_pid == 0
        if s.event_slot >= 0
          # its predecessor's exit to its first loop pass (accepting); for
          # other children, to their fork
          ready = s.ctype == Supervision::WORKER ? SupervisionNative.rusp_sv_wbeat_at($rusp_sv_base, s.idx) : s.started_ms
          if ready > 0
            i = s.event_slot - @ev_first
            if i >= 0 && i < @ev_ms.size
              @ev_ms[i] = ready - s.exited_ms
              Rusp.log(Supervision.msg(20, s.log_name, "", "", ready - s.exited_ms, 0, 0)) if s.ctype == Supervision::WORKER
            end
            s.event_slot = -1
            @dirty = true
          end
        end
        if s.ctype == Supervision::WORKER && @stall_ms > 0 && s.stop_reason == Supervision::STOP_NONE && !@shutdown
          beat = SupervisionNative.rusp_sv_wbeat_at($rusp_sv_base, s.idx)
          # Stuck, not starved: once a worker misses its heartbeat (no loop
          # pass for 200 ms) its CPU time is noted, and it is killed only
          # when it has run RUSP_WORKER_STALL_MS on a CPU since without a
          # pass -- a loop that spins. One that waits for a CPU (a loaded
          # machine: a password hash that takes a second of CPU may take
          # far longer than that on the clock), is stopped, or sits in a
          # blocking call is left alone.
          # (no heartbeat yet: still starting, the database setup of worker 0)
          if beat > 0 && now - beat > 200
            cpu = SupervisionNative.rusp_sv_cpu_ms(s.os_pid)
            if s.stall_mark == 0 || s.stall_beat != beat
              s.stall_mark = now
              s.stall_beat = beat
              s.stall_cpu = cpu
            elsif cpu >= 0 && s.stall_cpu >= 0 && cpu - s.stall_cpu >= @stall_ms
              Logging.write(Logging::WARN, Supervision.msg(21, s.log_name, "", "", s.os_pid, cpu - s.stall_cpu, @stall_ms))
              s.stop_reason = Supervision::STOP_STALL
              s.exit_reason = Supervision.msg(22, "", "", "", (now - beat) / 1000, 0, 0)
              kill9(s.os_pid)
              next
            end
          end
        end
        if s.kill_at > 0 && now >= s.kill_at
          kill9(s.os_pid)
          s.kill_at = 0
          Rusp.log(Supervision.msg(23, s.log_name, "", "", s.os_pid, s.shutdown_ms, 0))
        elsif s.heartbeat_ms > 0 && s.stop_reason == Supervision::STOP_NONE && !@shutdown
          age = SupervisionNative.rusp_sv_beat_age($rusp_sv_base, s.beat)
          age = now - s.started_ms if age < 0 # (none yet: counted from its start)
          if age > s.heartbeat_ms
            Logging.write(Logging::WARN, Supervision.msg(24, s.log_name, "", "", s.os_pid, age / 1000, s.heartbeat_ms / 1000))
            halt_child(s, Supervision::STOP_HEARTBEAT, now)
          end
        end
      end
      return if @shutdown
      @groups.each { |g| group_tick(g, now) }
    end

    #: (Rusp::SupervisionGroup, Integer) -> void
    def group_tick(g, now)
      return if ancestor_failed?(g) # (its retry restarts this subtree too)
      if g.in_failure
        retry_group(g, now) if now >= g.retry_at
        return
      end
      if g.pending
        # the batch's running members stop one at a time, last first
        batch = leaves(g)
        i = batch.size - 1
        while i >= 0
          m = batch[i]
          if m.in_batch && m.os_pid != 0
            halt_child(m, Supervision::STOP_STRATEGY, now) if m.state != Supervision::S_STOPPING
            return
          end
          i -= 1
        end
        return if now < g.batch_at
        g.pending = false
        batch.each do |m|
          next unless m.in_batch
          m.in_batch = false
          if m.restart == Supervision::TEMPORARY && m.state == Supervision::S_WAITING
            m.state = Supervision::S_EXITED
          else
            launch_child(m, now)
          end
        end
        return
      end
      g.members.each do |m|
        next if m.ctype == Supervision::GROUP
        launch_child(m, now) if m.state == Supervision::S_BACKOFF && m.os_pid == 0 && now >= m.restart_at
      end
    end

    # SIGTERM/SIGINT: children stop in the reverse of the tree's order, one
    # step at a time (all the workers are one step); a step's children
    # that outlive their shutdown timeout are killed.
    def begin_shutdown
      @shutdown = true
      @stop_order.clear
      all_leaves.reverse_each { |s| @stop_order << s }
      @stop_i = 0
      @step_sent = false
      @specs.each_value do |s|
        s.in_batch = false
        s.state = Supervision::S_STOPPED if s.os_pid == 0 && s.ctype != Supervision::STEP
      end
      @groups.each { |g| g.pending = false }
      @dirty = true
    end

    #: (Integer) -> void
    def shutdown_tick(now)
      while @stop_i < @stop_order.size
        j = @stop_i + 1
        if @stop_order[@stop_i].ctype == Supervision::WORKER
          j += 1 while j < @stop_order.size && @stop_order[j].ctype == Supervision::WORKER
        end
        unless @step_sent
          first = @stop_order[@stop_i]
          if @stop_i == 0 || @stop_order[@stop_i - 1].gi != first.gi
            Rusp.log(Supervision.msg(25, @groups[first.gi].name, "", "", 0, 0, 0))
          end
          k = @stop_i
          while k < j
            s = @stop_order[k]
            halt_child(s, Supervision::STOP_SHUTDOWN, now) if s.os_pid != 0
            s.state = Supervision::S_STOPPED if s.os_pid == 0 && s.ctype != Supervision::STEP
            k += 1
          end
          @step_sent = true
        end
        k = @stop_i
        while k < j
          return if @stop_order[k].os_pid != 0
          k += 1
        end
        @stop_i = j
        @step_sent = false
      end
    end

    # Whether on-demand placement may fork this worker slot (not while it
    # waits out a backoff or its group is failed).
    #: (Integer) -> bool
    def slot_free?(j)
      s = @specs[j]
      s.nil? || s.state == Supervision::S_IDLE
    end

    # The state for /up, the dashboard and `bin/<app> supervisor`: into the
    # shared mapping and tmp/supervisor.txt, when something changed (and
    # once a second while children report heartbeats).
    #: (Integer) -> void
    def publish(now)
      return unless @dirty || (@heartbeats && now - @published_ms >= 1000)
      @dirty = false
      @published_ms = now
      wall = Supervision.wall_ms
      me = Native.rusp_getpid
      # (the text is assembled in C: one call per record)
      SupervisionNative.rusp_sv_out_master(me, @cfg.port, @started_wall, wall)
      failed = 0
      reason = +""
      @groups.each do |g|
        next unless g.in_failure
        failed += 1
        reason << "; " unless reason.empty?
        reason << Supervision.msg(26, g.name, g.reason, "", 0, 0, 0)
      end
      @groups.each { |g| publish_group(g, now, wall, me) if g.parent < 0 }
      i = 0
      while i < @ev_wall.size
        SupervisionNative.rusp_sv_out_event(@ev_wall[i], @ev_child[i], @ev_what[i], @ev_reason[i], @ev_ms[i])
        i += 1
      end
      if SupervisionNative.rusp_sv_out_publish($rusp_sv_base, reason, failed, @status_path) < 0
        Rusp.log(Supervision.msg(27, @status_path, "", "", 0, 0, 0)) unless @status_failed
        @status_failed = true
      end
    end

    # A group's record, then its members' in order (nested groups depth first).
    #: (Rusp::SupervisionGroup, Integer, Integer, Integer) -> void
    def publish_group(g, now, wall, me)
      retry_wall = g.in_failure ? wall + g.retry_at - now : 0
      parent = g.parent >= 0 ? @groups[g.parent].name : ""
      SupervisionNative.rusp_sv_out_group(g.name, g.strategy, g.max_restarts, g.within_ms / 1000, g.cooldown_ms / 1000, g.in_failure ? 1 : 0,
                                         g.recent_restarts(now), retry_wall, g.reason, parent, g.level)
      g.members.each do |s|
        if s.ctype == Supervision::GROUP
          publish_group(@groups[s.subgroup], now, wall, me)
          next
        end
        age = s.heartbeat_ms > 0 && s.os_pid != 0 ? SupervisionNative.rusp_sv_beat_age($rusp_sv_base, s.beat) : -1
        pid = s.ctype == Supervision::TASK && s.state == Supervision::S_RUNNING ? me : s.os_pid
        SupervisionNative.rusp_sv_out_child(g.name, s.child_id, s.ctype, s.restart, s.shutdown_ms, s.state, pid, s.started_wall, s.restarts,
                                           s.exit_reason, s.exited_wall, s.heartbeat_ms, age >= 0 ? wall - age : 0, g.level)
      end
    end

    # Zero-downtime reload (SIGHUP): replace this process's program with
    # the binary now at $0 (deploy by moving the new build into place
    # first), keeping the PID and the listening socket. The new program
    # boots, forks fresh workers on the inherited socket, then asks the
    # old generation to drain (SIGTERM: finish in-flight requests, exit).
    # Connections keep being accepted throughout. A binary that does not
    # boot (`--check`) is not exec'd; the old one keeps serving.
    def reexec
      Rusp.reload_done
      bin = $0
      # Under `rusp server` the app is a script run by an interpreter
      # (RUSP_INTERPRETER): check and re-run "interpreter script" instead.
      interp = Native::INTERPRETED ? ENV["RUSP_INTERPRETER"].to_s : ""
      return reexec_interpreted(interp, bin) unless interp.empty?
      unless system(bin, "--check")
        Rusp.log("SIGHUP: #{bin} --check failed; not reloading (still serving the running version)")
        return
      end
      pids = @children.keys.map(&:to_s).join(",")
      ENV["RUSP_LISTEN_FD"] = @lfd.to_s
      ENV["RUSP_OLD_PIDS"] = pids
      Rusp.jobs_before_exec(@jobs_started)
      Rusp.log("SIGHUP: reloading #{bin}; the current processes (#{pids}) drain once the new ones run")
      $stderr.flush
      begin
        exec([bin, bin], *ARGV)
      rescue SystemCallError => e
        ENV.delete("RUSP_LISTEN_FD")
        ENV.delete("RUSP_OLD_PIDS")
        Rusp.log("SIGHUP: exec failed (#{e.message}); still serving")
      end
    end

    # reexec for an interpreted app: `interp script --check`, then exec it.
    def reexec_interpreted(interp, script)
      unless system(interp, script, "--check")
        Rusp.log("reload: the new code does not boot (see above); still serving the running version")
        return
      end
      pids = @children.keys.map(&:to_s).join(",")
      ENV["RUSP_LISTEN_FD"] = @lfd.to_s
      ENV["RUSP_OLD_PIDS"] = pids
      Rusp.jobs_before_exec(@jobs_started)
      Rusp.log("reload: running the new code; the current processes (#{pids}) drain once the new ones run")
      $stderr.flush
      begin
        exec([interp, interp], script, *ARGV)
      rescue SystemCallError => e
        ENV.delete("RUSP_LISTEN_FD")
        ENV.delete("RUSP_OLD_PIDS")
        Rusp.log("reload: exec failed (#{e.message}); still serving")
      end
    end

    # After a reload: the processes the previous program started are our
    # children still (same PID); they drain and are reaped like any other.
    def retire_previous_generation
      old = ENV["RUSP_OLD_PIDS"].to_s
      return if old.empty?
      ENV.delete("RUSP_OLD_PIDS")
      sleep 0.2 # the new workers are polling the socket by now
      old.split(",").each do |p|
        pid = p.to_i
        signal(pid) if pid > 0
      end
      Rusp.log("reloaded; asked #{old.split(",").size} previous process(es) to drain")
    end

    #: (Integer) -> void
    def spawn(idx)
      app = @app
      lfd = @lfd
      cfg = @cfg
      Rusp.before_fork
      workers = @cfg.workers
      SupervisionNative.rusp_sv_wbeat($rusp_sv_base, idx, 0) if idx < workers # (no heartbeat yet: its predecessor's is gone)
      pid = Process.fork do
        # This process's hub slot; a worker's event loop also watches its
        # wake pipe (the job runner only sends).
        if idx == JOBS_IDX
          $rusp_hub_slot = workers
        else
          $rusp_hub_slot = idx
          $rusp_hub_fd = $rusp_hub_rfds[idx] if idx < $rusp_hub_rfds.size
        end
        SupervisionNative.rusp_sv_sigchld(-1)
        Telemetry.forked(idx) if $rusp_telemetry # telemetry hook: this child's shared-memory slot
        Rusp.install_signal_handlers
        if idx == JOBS_IDX
          Native.rusp_close(lfd) # the job runner serves no HTTP
          Rusp.run_job_runner
        else
          if idx == 0 && $rusp_db_setup != 0
            # (Rusp.run: the database setup, here instead of in a child)
            begin
              Rusp.boot_database($rusp_db_setup == 1)
            rescue => e
              Rusp.log_error(e, "database setup")
              exit!(Memory::DB_SETUP_STATUS)
            end
          end
          Server.new(app, lfd, cfg).run
        end
        Rusp.child_exiting
        exit!($rusp_exit_status != 0 ? $rusp_exit_status : $rusp_recycled ? Memory::RECYCLE_STATUS : $rusp_retired ? Memory::RETIRE_STATUS : 0)
      end
      @children[pid] = idx
      @starts[idx] = Native.rusp_now_ms
      if idx != JOBS_IDX
        @slot_pid[idx] = pid
        @grown_at = @starts[idx] # (on_demand_tick: give it a moment to join the board)
      end
      started(idx, pid)
      Rusp.log(idx == JOBS_IDX ? "job runner booted (pid #{pid})" : "worker #{idx} booted (pid #{pid})") unless @on_demand && idx >= @cfg.min_workers && idx != JOBS_IDX
    end

    # An app child (Rusp.supervise) or the checkpointer in its own process:
    # forked from the master with the app loaded, serving no HTTP.
    def spawn_service(s)
      lfd = @lfd
      kind = s.ctype
      app = s.app_index
      id = s.child_id
      owner = s.owner_group
      arg = s.arg
      beat = s.beat
      hub = s.hub_slot
      restarts = s.restarts
      Rusp.before_fork
      SupervisionNative.rusp_sv_beat_reset($rusp_sv_base, beat) if beat >= 0
      pid = Process.fork do
        $rusp_hub_slot = hub # its own producer slot: Rusp.broadcast reaches the workers
        $rusp_hub_base = 0 if hub < 0 # (none left: its broadcasts reach no one)
        $rusp_hub_fd = -1
        $rusp_telemetry = false # (telemetry has a slot per worker and the job runner only)
        $rusp_sv_beat = beat
        SupervisionNative.rusp_sv_sigchld(-1)
        Rusp.install_signal_handlers
        Native.rusp_close(lfd)
        $rusp_extra_lfds.each { |fd| Native.rusp_close(fd) }
        code = 0
        if kind == Supervision::CHECKPOINTER
          Rusp.run_checkpointer
        elsif RUSP_SUPERVISION_TREE
          code = run_app_child(kind, app, id, owner, arg, beat, restarts)
        end
        Rusp.child_exiting
        exit!(code)
      end
      @children[pid] = s.idx
      @starts[s.idx] = Native.rusp_now_ms
      started(s.idx, pid)
      Rusp.log(Supervision.msg(28, s.log_name, "", "", pid, 0, 0))
    end

    #: (Integer, Integer) -> void
    def started(idx, pid)
      s = @specs[idx]
      return if s.nil?
      s.os_pid = pid
      s.state = Supervision::S_RUNNING
      s.started_ms = @starts[idx].to_i
      s.started_wall = Supervision.wall_ms
      s.stop_reason = Supervision::STOP_NONE
      s.kill_at = 0
      s.in_batch = false
      @dirty = true
    end
    # ---- On-demand workers (Config#min_workers) ----
    #
    # Every 50 ms, from the elastic board (elastic.rb): fork workers when
    # the ones accepting are all saturated and none is spare for the
    # elastic controller to add (twice as many as run, up to `workers`);
    # one when no worker can accept (all stuck in long requests or full of
    # WebSockets); one spare when an accepting worker is past
    # Memory::BUSY and none is spare. A worker past the first min_workers
    # stops by itself once idle (EventLoop#retire_check) and is not
    # restarted.
    def on_demand_tick
      base = $rusp_el_base
      n = @cfg.workers
      now = Native.rusp_now_ms
      live = 0
      avail = 0
      blocked = 0 # on the board to accept, but stuck in a long request or full of WebSockets
      j = 0
      while j < n
        pid = @slot_pid[j]
        if pid != 0
          live += 1
          if Elastic.available?(base, j) && ElasticNative.rusp_el_ws(base, j) < Elastic::WS_FULL
            avail += 1
          elsif ElasticNative.rusp_el_accepting(base, j) == 1
            blocked += 1
          end
        elsif slot_free?(j) && !@web.in_failure && ElasticNative.rusp_el_inbox(base, j) >= 0 && Memory.rusp_fd_wait(ElasticNative.rusp_el_inbox(base, j), 0) == 1
          # Connections passed to a worker that stopped before reading them.
          # (One waiting out its backoff reads them when it restarts.)
          spawn(j)
          return
        end
        j += 1
      end
      acc = Elastic.acceptors(base)
      sat = false
      busy = false
      # (only workers that are really accepting count: acceptors falls back to every live one)
      if avail > 0
        sat = true
        acc.each do |a|
          l = ElasticNative.rusp_el_load(base, a)
          sat = false if l < Elastic::SATURATED
          busy = true if l >= Memory::BUSY
        end
      end
      spare = avail > acc.size
      @sat_checks = sat && !spare ? @sat_checks + 1 : 0
      @busy_checks = busy && !spare ? @busy_checks + 1 : 0
      # (A worker off the board -- stopping, recycling, draining -- is not stuck.)
      @stuck_checks = avail == 0 && blocked > 0 ? @stuck_checks + 1 : 0
      # A worker forked a moment ago may not be on the board yet.
      settling = now < @grown_at + 300
      # (no forks for load while the web group is failed: its crash loop is held)
      return if live >= n || settling || @web.in_failure
      kw = Elastic.ws_workers
      if live < kw && Elastic.ws_open?(base)
        # WebSockets spread over the first kw workers (EventLoop#ws_target).
        grow(live, n, kw, "websockets")
        return
      end
      want = ElasticNative.rusp_el_want(base)
      if want > live
        # The elastic controller's next target (a probe): forked now, so
        # the workers it adds have started by the time it adds them.
        grow(live, n, want, "elastic target")
      elsif @sat_checks >= 2
        # Saturated: every worker is forked at once (the elastic controller
        # then activates them as its probes pay off). Doubling took three
        # rounds of fork-and-warm-up to reach eight, inside the first cell.
        grow(live, n, n, "saturated")
      elsif @stuck_checks >= 2
        grow(live, n, live + 1, "stuck")
      elsif @busy_checks >= 4
        # One spare ahead of the elastic controller: when it adds a worker
        # it gets one that has finished starting, not one forking now.
        grow(live, n, live + 1, "busy")
      end
    end

    # 50 ms between looks at the board. With no worker running (every one
    # stopped for being idle, RUSP_MIN_WORKERS=0), the wait is on the
    # listener: a connection forks worker 0 at once and waits for it in
    # the listen queue (~1-2 ms).
    def on_demand_wait
      live = 0
      @slot_pid.each { |p| live += 1 if p != 0 }
      if live > 0 || @web.in_failure || !slot_free?(0)
        SupervisionNative.rusp_sv_sleep(@wake_r, 50)
      elsif Memory.rusp_fd_wait(@lfd, 50) == 1
        spawn(0)
        @grown_at = Native.rusp_now_ms
      end
    end

    # Forks free slots, lowest first, until `want` workers run.
    def grow(live, n, want, why)
      want = n if want > n
      added = 0
      j = 0
      while j < n && live + added < want
        if @slot_pid[j] == 0 && slot_free?(j)
          spawn(j)
          added += 1
        end
        j += 1
      end
      @sat_checks = 0
      @stuck_checks = 0
      @busy_checks = 0
      @grown_at = Native.rusp_now_ms
      Rusp.log("on-demand: #{why}; #{added} worker(s) forked (#{live + added} of #{n})") if @verbose
    end

    # A child is gone: other workers stop queueing for its slot (its
    # successor starts with an empty ring), and drop the presence entries
    # it owned (one of them -- the first live worker -- logs it).
    #: (Integer, Integer) -> void
    def hub_gone(idx, pid)
      base = $rusp_hub_base
      return if base == 0
      CableNative.rusp_hub_set_alive(base, idx, 0) if idx < @cfg.workers
      logger = -1
      i = 0
      while i < @cfg.workers
        if CableNative.rusp_hub_alive(base, i) == 1
          logger = i
          break
        end
        i += 1
      end
      Hub.publish_blocking("\0presence:down", "#{pid}:#{logger}")
    end

    #: (Integer) -> void
    def signal(pid)
      Process.kill("TERM", pid)
    rescue StandardError
      nil
    end

    #: (Integer) -> void
    def kill9(pid)
      Process.kill("KILL", pid)
    rescue StandardError
      nil
    end

    #: (Integer, Integer) -> String
    def describe(sig, code)
      return Supervision.msg(29, "", "", "", sig, 0, 0) if sig != 0
      Supervision.msg(code == Memory::CRASH_STATUS ? 30 : 31, "", "", "", code, 0, 0)
    end
  end
end

require_relative "park"
# The tree's opt-in parts (an app's children, groups, boot steps, dynamic
# children, unique tasks): only when the app uses them (supervision.rb).
require_relative "supervision_tree" if RUSP_SUPERVISION_TREE
