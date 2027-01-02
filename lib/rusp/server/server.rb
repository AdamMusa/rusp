require_relative "elastic"
require_relative "supervision"

# false (spinel -D RUSP_WEBSOCKETS=false, which `rusp build` passes for an
# app that registers no WebSocket endpoint) folds the event loop's
# WebSocket paths away at compile time; such a build refuses to boot if a
# `cable` route turns up after all (Rusp.run).
RUSP_WEBSOCKETS = true unless defined?(RUSP_WEBSOCKETS)

# false (spinel -D RUSP_LEAN_MASTER=false: `rusp build` passes it for an
# app with its own supervised children or telemetry on, and for
# development and test builds) keeps the master in Ruby; otherwise a compiled server's master is
# the C process of lean_master.rb.
RUSP_LEAN_MASTER = true unless defined?(RUSP_LEAN_MASTER)

# false (spinel -D RUSP_COROUTINES=false: `rusp build` passes it for an app
# with no database and no park point -- sleep in a controller, Rusp.sleep_ms,
# tasks, streams) folds parked requests away: no request runs on a
# coroutine of its own, and RUSP_PARK=1 at run time is refused (park.rb).
RUSP_COROUTINES = true unless defined?(RUSP_COROUTINES)

# Solo (lean_master.rb): this process serves and is its own supervisor
# until the master's work begins; how many workers that master would run,
# and when a solo process stops (quiet) or starts afresh (grown).
$rusp_solo = false
$rusp_solo_workers = 0
$rusp_solo_retire_s = 0
$rusp_solo_recycle_kb = 0
$rusp_solo_recycle_s = 0
$rusp_solo_settle = false # (solo_settle: once, at the first quiet moment)
$rusp_solo_watch = false # (its watchdog not forked yet: tick)
$rusp_solo_text = false # (solo_settle drops the boot's text pages: RUSP_TEXT_RELEASE=0 keeps them)
$rusp_solo_pending = false # (solo_started: after the loop's first pass)
$rusp_solo_stall_ms = 0
$rusp_solo_boot_line = ""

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
                  :shutdown_grace_ms, :header_total_ms, :body_min_rate, :recycle_mb, :recycle_idle_s,
                  :min_workers, :worker_idle_s, :worker0_idle_s, :drain_delay_ms
    # Settings that do not parse ("PORT=80a", "RUSP_WORKERS=four"): the
    # server refuses to start and names each one (Rusp.run). A typo used
    # to read as 0 -- RUSP_WORKERS=four ran one process, no supervisor.
    attr_reader :errors #: Array[String]

    def initialize
      @errors = [""]
      @errors.clear
      @host = ENV["HOST"] || "127.0.0.1"
      @port = env_i("PORT", 3000)
      @errors << "PORT=#{@port} is not a TCP port (1-65535)" if @port < 0 || @port > 65_535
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
      # After that, the body must keep up this average rate (bytes per
      # second since the request began): a body trickled a byte every few
      # seconds held its connection forever.
      @body_min_rate = env_i("RUSP_BODY_MIN_RATE", 1024)
      @write_timeout_ms = env_i("RUSP_WRITE_TIMEOUT_MS", 30_000)
      # A WebSocket that sends nothing for half this long gets a protocol
      # ping (clients answer with a pong, which counts as traffic); one
      # still silent after the whole period is closed. 0 = never.
      @ws_idle_timeout_ms = env_i("RUSP_WS_IDLE_TIMEOUT_MS", 60_000)
      @max_header_bytes = env_i("RUSP_MAX_HEADER_BYTES", 32 * 1024)
      @max_body_bytes = env_i("RUSP_MAX_BODY_BYTES", 8 * 1024 * 1024)
      @max_connections = env_i("RUSP_MAX_CONNECTIONS", 100_000)
      @shutdown_grace_ms = env_i("RUSP_SHUTDOWN_GRACE_MS", 10_000)
      # On SIGTERM, keep accepting and serving this long first, with the
      # health check answering 503 and responses asking clients to close
      # their connections: a load balancer or Kubernetes takes the instance
      # out of rotation before it stops listening. Then the drain as usual.
      @drain_delay_ms = env_i("RUSP_DRAIN_DELAY_MS", 0)
      # Memory release (docs/performance-memory.md): a supervised worker
      # that has answered nothing for RUSP_RECYCLE_IDLE_S seconds, holds
      # no connection, and whose footprint has grown RUSP_RECYCLE_MB past
      # what it started with exits and is replaced by a fresh fork of the
      # master. The allocator keeps a burst's pages (macOS returns none of
      # them); a new process starts from the shared, booted image. 0 = off.
      @recycle_mb = env_i("RUSP_RECYCLE_MB", 4)
      @recycle_idle_s = env_i("RUSP_RECYCLE_IDLE_S", 10)
      # On-demand workers (docs/performance-memory.md), the default: with
      # elastic workers on, RUSP_MIN_WORKERS (1) run while the server is
      # idle; the supervisor forks every other worker at once when the
      # accepting ones are saturated (one more when one is stuck, full of
      # WebSockets or busy), and a worker past the first RUSP_MIN_WORKERS
      # stops once it has held no connection and answered nothing for
      # RUSP_WORKER_IDLE_S seconds. Each process costs ~2-3 MB idle. An
      # explicit RUSP_WORKERS keeps that many running from boot, and so does
      # RUSP_MIN_WORKERS=-1 (every worker forked at boot, then the quiet
      # retire below: the first burst after a start finds them all).
      @min_workers = env_i("RUSP_MIN_WORKERS", (ENV["RUSP_WORKERS"] || "").empty? ? 1 : -1)
      @worker_idle_s = env_i("RUSP_WORKER_IDLE_S", 5)
      # Worker 0 of the default pool stops too after RUSP_WORKER0_IDLE_S
      # seconds of quiet (5, as the others; 0 keeps it): a server that went
      # quiet is the master alone, below 3 MB, within about 7 s, and the next
      # connection forks worker 0, which serves it (a fork and a few ms).
      # RUSP_MIN_WORKERS set: 0 unless set too.
      @worker0_idle_s = env_i("RUSP_WORKER0_IDLE_S", (ENV["RUSP_MIN_WORKERS"] || "").empty? ? 5 : 0)
    end

    #: (String, Integer) -> Integer
    def env_i(name, default)
      v = ENV[name]
      return default if v.nil? || v.empty?
      t = v.strip
      unless t.match?(/\A-?\d+\z/)
        @errors << "#{name}=#{v.inspect} is not a whole number"
        return default
      end
      t.to_i
    end
  end

  # One HTTP connection's buffers and timers (and the few other
  # descriptors a loop watches: the hub, the inbox, parked database
  # sockets). A WebSocket, once upgraded, is no Ruby object at all: its
  # state lives on the C side (Rusp::WsNative), found by descriptor.
  #
  # Fields are declared (and set in `initialize`) words first, flags last:
  # the struct then packs the flags into one word instead of padding each
  # to eight bytes.
  class Connection
    attr_accessor :fd #: Integer
    attr_accessor :inbuf #: String
    attr_accessor :out #: String
    attr_accessor :out_off #: Integer
    attr_accessor :last_ms #: Integer
    attr_accessor :kind #: Integer
    # When the request being read began (EventLoop#sweep_check).
    attr_accessor :head_ms #: Integer
    # A response body still being produced (lib/rusp/server/stream.rb):
    # while set, the connection is paused for further requests.
    attr_accessor :stream #: Rusp::BodyStream?
    attr_accessor :closing #: bool
    attr_accessor :write_wait #: bool
    attr_accessor :paused #: bool
    attr_accessor :corked #: bool
    attr_accessor :held #: bool
    # A request of this connection is parked (lib/rusp/server/park.rb):
    # what arrives waits behind it.
    attr_accessor :parked #: bool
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
    # Nothing read from it yet: a client that has connected and is about
    # to send its first request (a stop lets it, EventLoop#drain_keep?).
    attr_accessor :fresh #: bool

    KIND_HTTP = 0
    KIND_HUB = 2
    KIND_INBOX = 3 # descriptors passed from other workers (Rusp::Elastic)
    KIND_PARK = 4 # a database socket parked requests wait on (park.rb)
    NO_INPUT = "".freeze # inbuf with nothing pending: shared, never written to
    # out with nothing pending: shared, never written to. Responses are
    # built in the loop's one output buffer (EventLoop#process); only what a
    # write leaves behind is copied into a buffer of the connection's own.
    NO_OUTPUT = "".freeze

    #: (Integer, Integer) -> void
    def initialize(fd, now)
      @fd = fd
      @inbuf = NO_INPUT
      @out = NO_OUTPUT
      @out_off = 0
      @last_ms = now
      @kind = 0
      @head_ms = now
      @stream = nil
      @closing = false
      @write_wait = false
      @paused = false
      @corked = false
      @held = false
      @parked = false
      @sh_slot = -1
      @sh_gen = 0
      @borrowed = false
      @lent = false
      @sh_paused = false
      @sh_watch = false
      @born_ms = now
      @fresh = true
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
    # (512) (Native.rusp_gc_policy); also the loop's floor once it starts
    # (the boot's is 2 MB, Memory). RUSP_GC_PCT=0: the runtime's own rule.
    # The room is what a worker's heap holds past its live set between two
    # collections, pages it keeps (the slab) and blocks macOS's allocator
    # keeps: at 2 MB the page app's eight workers peaked at 73-79 MB under
    # load, at 512 KB at 47-49 (docs/performance-memory.md, section 18).
    GC_PCT = (ENV["RUSP_GC_PCT"] || "25").to_i
    GC_HEADROOM_KB = (ENV["RUSP_GC_HEADROOM_KB"] || "512").to_i
    # ...paced (Native.rusp_gc_collect): while the collections' own CPU is
    # more than RUSP_GC_SHARE permille of the loop's (15) the room doubles,
    # up to four times RUSP_GC_HEADROOM_KB; 0 keeps it fixed.
    GC_SHARE = (ENV["RUSP_GC_SHARE"] || "15").to_i
    NO_BYTES = "".b.freeze
    HUB_NO_INPUT = "".b.freeze # a hub ring with no partial record: shared, never written to
    # Shared connections (see "Shared connections"). RUSP_SHARED_CONNECTIONS:
    # unset, while the machine is short of cores; 1, always; 0, never.
    SHARE = ENV["RUSP_SHARED_CONNECTIONS"] != "0"
    # eager: shared always, and a worker inside one pass for SH_BUSY_US
    # counts as held up even while it makes progress (a worker on a slow
    # core, or in a long request, on a quiet machine too); off by default
    # until measured on a quiet machine.
    SHARE_EAGER = ENV["RUSP_SHARED_CONNECTIONS"] == "eager"
    SHARE_ALWAYS = ENV["RUSP_SHARED_CONNECTIONS"] == "1" || SHARE_EAGER
    SH_BUSY_US = 1000
    SH_PARKED = 2 # requests parked on a worker's database connection before it shares (RUSP_SH_PARKED in elastic.rb)
    SH_PER = 256 # connections one worker shares at most (RUSP_SH_PER in elastic.rb)
    SH_PEERS = 7 # workers that hold a duplicate of each
    SH_AGE_MS = 500 # open this long before it is shared
    SH_STUCK_US = 2000 # inside one pass this long: held up
    SH_IDLE_US = 2000 # inside a wait this long, its connections' requests waiting: maybe held up
    SH_RUN_MIN = 50 # ... when it was runnable with no core for this share of the last tick (permille)
    SH_LONG_US = 10_000 # a pass this long (one long request): its loop shares its connections ...
    SH_LONG_MS = 5000 # ... for this long after
    SH_LOOK_US = 250 # at most one look at the other workers this often
    SH_SILENT_MS = 20 # ... or inside a wait this long after a tick with work (SH_LOAD_MIN permille)
    SH_LOAD_MIN = 5
    SH_WAIT_MS = 5 # the longest wait for events in a worker with work that shares connections
    SH_TAKE_MAX = 32 # connections offered per look
    SH_DUPS_MAX = 4096 # duplicates one worker holds at most
    # Descriptors a worker keeps free before it takes others' (one
    # datagram's worth: rusp_el_recv_fds takes up to 64 at once), and what
    # the loop itself holds besides its connections (poller, listener,
    # hub, inbox, database, log), for the estimate that spares a count.
    FD_MARGIN = 64
    FD_BASE = 64

    # WebSocket state (see "WebSockets" below)
    # @rbs @streams: Hash[String, Integer]
    # @rbs @routes: Hash[String, Array[Rusp::Channel]]
    # @rbs @route_q: Array[Array[Rusp::Channel]]
    # @rbs @route_qi: Array[Hash[String, String]]
    # @rbs @idents: Hash[String, Rusp::CableIdent]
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
      @last_work_ms = 0 # when the loop last did something (tick: the quiet spell, idle_block_ms)
      @board_idle = false # idle: blocks until a connection, marked so on the elastic board (tick)
      # solo (solo_tick): the load's last reading, the checks it was past a threshold, the footprint after the first requests
      @solo_last = 0
      @solo_waited = 0
      @solo_sat = 0
      @solo_ran = -1
      @solo_next = 0
      @solo_base_kb = -1
      @solo_served = false
      @solo_boot_ms = 0
      # The collector's floor while busy (GC_BUSY_KB), back to the runtime's
      # own when a second passes without a request.
      @gc_busy = false
      # The boot ran with the runtime's floor at 2 MB (Memory: no collection
      # while booting); from here on a collection leaves this loop's room.
      if GC_PCT > 0 && !Native::INTERPRETED && Memory.rusp_gc_floor_default == 1 && GC_HEADROOM_KB > 0
        Native.rusp_gc_floor_kb(GC_HEADROOM_KB)
      end
      @gc_idle_kb = GC_BUSY_KB > 0 && !Native::INTERPRETED ? Native.rusp_gc_floor_kb(0) : 0
      Native.rusp_gc_policy(GC_HEADROOM_KB, GC_PCT, GC_SHARE) if GC_PCT > 0 && !Native::INTERPRETED
      # Recycling (Config#recycle_mb): supervised single-loop workers only,
      # staggered by slot so that the workers of an idle server are never
      # all being replaced at once. Not under an interpreter (`rusp server`
      # on Fluxpinel): its workers grow by a few MB as they first run the
      # code, and each fresh fork would grow the same, every few seconds.
      slot = $rusp_hub_slot
      @recycle_at = config.workers > 0 && config.threads == 1 && config.recycle_mb > 0 && slot >= 0 && slot < config.workers && !Native::INTERPRETED ? config.recycle_idle_s + slot : 0
      @recycle_kb = config.recycle_mb * 1024
      # On-demand workers (Config#min_workers): a worker past the first
      # min_workers stops once idle; the supervisor forks it again when the
      # load needs it.
      @retire_at = $rusp_on_demand && config.threads == 1 && slot >= 0 && slot >= config.min_workers && slot < config.workers ? config.worker_idle_s : 0
      @retire_at = config.worker0_idle_s if @retire_at == 0 && $rusp_on_demand && config.threads == 1 && slot == 0 && config.min_workers == 1 && config.worker0_idle_s > 0
      # (the default pool: every worker after RUSP_WORKER0_IDLE_S of quiet, so
      # a quiet server is the master alone; the next connection forks worker 0)
      @retire_at = slot >= 0 && slot < config.workers && config.threads == 1 ? config.worker0_idle_s : 0 if $rusp_eager_retire || ($rusp_on_demand && config.min_workers < 0)
      # (a default pool of one worker, development's: it stops when quiet too, and the next connection forks it)
      @retire_at = config.worker0_idle_s if @retire_at == 0 && $rusp_solo_retire && slot == 0 && config.threads == 1
      @retiring = false # left the board to stop (retire_check)
      # The footprint it is measured against: taken once it has served (the
      # second its first requests ran in, tick), not right after the fork,
      # when the pages it shares with the master are not yet its own.
      # Measured from the fork, the first requests' copies of those pages
      # (as a fresh fork makes them again: 1 MB to 17 MB with threads)
      # counted as growth, and a worker was replaced at every quiet spell.
      @base_kb = -1
      # This worker's heartbeat on the supervision board (a store per tick):
      # the master kills a worker whose loop stopped turning.
      @sv_slot = $rusp_sv_base != 0 && config.workers > 0 && slot >= 0 && slot < config.workers ? slot : -1
      # The error budget: more than RUSP_WORKER_ERROR_BUDGET exceptions that
      # escaped a connection's handling or the event loop ($rusp_escapes)
      # within RUSP_WORKER_ERROR_WINDOW_S and this worker is assumed
      # poisoned: it retires gracefully and a fresh fork replaces it. A
      # request that fails is answered 500 and does not count: clients can
      # ask for those at will, and retiring a worker for them would drop
      # its WebSockets. Checked once a second, never per request.
      @err_budget = @sv_slot >= 0 ? config.env_i("RUSP_WORKER_ERROR_BUDGET", 50) : 0
      @err_window = config.env_i("RUSP_WORKER_ERROR_WINDOW_S", 10) * 1000
      @err_base = $rusp_escapes # (what the master counted before the fork is not this worker's)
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
      @ping_owed = 0 # slots the round is behind (see sweep_slice)
      @ping_acc = 0
      @ping_sec = -1
      @accepting = true
      @drain_deadline = 0
      @drain_soft = false # (a hand-over, not a stop: drain_keep?)
      @drain_began = 0
      # WebSockets: the sockets themselves, their subscriptions, streams and
      # output live on the C side (Rusp::WsNative), one context per loop;
      # here, by name, what the C side knows by number.
      @ws = WsNative.rusp_ws_loop(-1, WS_MAX_QUEUE)
      @streams = { "" => 0 } # stream name -> its id on the C side, while subscribed here
      @streams.delete("")
      @stream_names = [""] # ... and back
      # stream name -> the subscriptions that hear its broadcasts in Ruby
      # (live views: Rusp.cable_route_deliver), which no list on the C side holds
      @routes = { "" => [Channel.new] }
      @routes.delete("")
      @route_q = [[Channel.new]] # broadcasts heard so, for the end of the pass (route_drain): who hears each ...
      @route_q.clear
      @route_qi = [Params.table] # ... and its message
      @route_qi.clear
      @drain_at = 0 # when a SIGTERM's drain delay (RUSP_DRAIN_DELAY_MS) ends
      @idents = CableIdent.table # identifier -> Rusp::CableIdent, while subscribed
      @idents_raw = CableIdent.table # the same by the identifier as JSON escapes it (CableIdent#raw)
      @idents_by_cid = [CableIdent.new("")] # ... and by its id on the C side
      @idents_by_cid[0] = nil
      # The app's objects of a socket that hold something of their own
      # (cable_obj): channels by the index the C side keeps with the
      # subscription, connections by descriptor.
      @ch_objs = [Channel.new]
      @ch_objs[0] = nil
      @ch_free = [0]
      @ch_free.pop
      @cc_by_fd = [CableConnection.new]
      @cc_by_fd[0] = nil
      # A socket whose connection holds nothing of its own has no object:
      # the C side keeps its request head (interned: most sockets share
      # one), and one connection object of the loop is pointed at it when
      # its channels run (ws_conn).
      @cc_shared = nil
      # The view of a message's data an action gets (cable_run): one per
      # loop, pointed at each message in turn.
      @cd_view = CableData.new
      # Upgrades answered on the C side (ws_fast): an app with no `connect`
      # of its own has nothing to run at a handshake.
      @ws_fast = false
      if RUSP_WEBSOCKETS && !Native::INTERPRETED && app.cable_enabled && !Rusp.cable_connects?
        app.cable_paths.each { |cp| WsNative.rusp_ws_cable_path(@ws, cp, cp.bytesize) }
        WsNative.rusp_ws_hs_flags(@ws, ($rusp_cable_origins.include?("*") ? 1 : 0) | (ENV["RUSP_FORCE_SSL"] == "1" ? 2 : 0))
        @ws_fast = true
      end
      # The last stream looked up by name, and its id (cable_sid): a
      # channel's `stream_from identifier` names the same frozen String each
      # time.
      @sid_name = ""
      @sid_last = 0
      @corked = ConnList.new # connections with output this pass (flushed once each)
      @corked_spare = ConnList.new
      @nobufs = ConnList.new # sockets whose last write met ENOBUFS (write_blocked)
      # Group commit (one loop per process; opt-in, RUSP_WRITE_BATCH=1):
      # responses written while this pass's transaction is open wait here
      # for its COMMIT.
      @batch = ENV["RUSP_WRITE_BATCH"] == "1" && config.threads <= 1
      @batch_held = ConnList.new
      # Backpressure on broadcasts (see bp_update): whether this loop's
      # WebSockets are behind, and the answers held meanwhile.
      @bp_local = false
      @bp_conns = ConnList.new # held answers, oldest first
      @bp_counts = [0] # broadcasts each held answer made
      @bp_counts.pop
      @bp_streams = [""] # ... and those broadcasts, in order
      @bp_streams.pop
      @bp_payloads = [""]
      @bp_payloads.pop
      @pass_ms = 0
      @wbuf = IO::Buffer.new(READ_SIZE) # a frame split across reads, reassembled (WsNative.rusp_ws_begin)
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
      # Connections over this worker's share that never look idle -- a
      # request parked on the database with pipelined ones behind it --
      # handed on between two requests, with the bytes read but not yet
      # processed (el_pass_busy), and the share they are topped up to.
      @el_shed = 0
      @el_share = 0
      @control = ElasticControl.new($rusp_el_workers)
      @el_verbose = ENV["RUSP_ELASTIC_LOG"] == "1"
      @fdbuf = IO::Buffer.new(64 * 4)
      @acc_buf = IO::Buffer.new(64 * 4) # fds from rusp_accept_batch
      # Descriptors passed to another worker (ws_hand_off, el_move), held
      # open here until it has them (pass_release): the worker, when, the
      # datagram's number and what it was (0 a connection, 1 an upgrade, 2
      # a connection with the requests it had pipelined, el_pass_busy: those
      # bytes in @passed_bytes until the other worker has them).
      @passed_fd = [0]
      @passed_fd.pop
      @passed_to = [0]
      @passed_to.pop
      @passed_ns = [0]
      @passed_ns.pop
      @passed_seq = [0]
      @passed_seq.pop
      @passed_kind = [0]
      @passed_kind.pop
      @passed_mark = [0] # (an upgrade's: its target's pass word when it was sent, pass_release)
      @passed_mark.pop
      @passed_bytes = { 0 => "" }
      @passed_bytes.clear
      @passed_head = 0
      @reclaimed = [0] * 64 # per worker: the last datagram to it this worker took back
      # Shared connections (see "Shared connections" below).
      @sh = @el && SHARE && !Native::INTERPRETED
      @db_share = @sh && Rusp.db_blocks? # (sh_sharing?)
      @sh_pid = 0
      @shbuf = IO::Buffer.new(192 * 4) # descriptors, slots, generations (rusp_el_send_shared)
      @shout = IO::Buffer.new(SH_TAKE_MAX * 3 * 4) # (fd, slot, generation) offered by rusp_sh_look
      @dup_n = 0 # duplicates of other workers' connections held (the table is in C: rusp_sh_add)
      @el_run = 0 # the share of the last tick this loop was runnable with no core (permille)
      @el_load = 0 # the load it published at the last tick (permille)
      @sh_long_ms = -SH_LONG_MS # when this loop last had a pass of SH_LONG_US or more
      @sh_long = false # ... less than SH_LONG_MS ago (sh_sharing?)
      @sh_n = 0 # shared connections this worker owns
      @sh_new = ConnList.new # connections to share at the end of this tick
      @sh_tmp = ConnList.new
      @lent = ConnList.new
      @sh_served = 0 # requests served on other workers' connections
      @sh_logged = 0
      # Descriptor room (el_fd_room): what this worker can still take from
      # other workers, published on the board; below 0 it stops reading its
      # inbox (the senders keep their copies until it reads them).
      @fd_limit = 0
      @fd_room = 1 << 30
      @inbox_paused = false
      # Where HTTP responses are built: one buffer per loop, lent to the
      # connection being answered and taken back once its write is done.
      # A connection keeps bytes of its own only when a write is partial.
      @http_out = +""
      @body_pend = NO_BYTES # a body written apart (flush_apart), and where it is in it
      @body_off = 0
      @body_conn_out = @http_out # the output buffer it follows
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
      $rusp_park_on = RUSP_COROUTINES && id == 0 && config.threads <= 1 && Rusp.park_requests?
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
          Rusp.log_escape(e, "event loop #{@id} crashed; restarting it (RUSP_LOOP_RESTART=1)")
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
      Rusp.log_escape(e, "event loop #{@id} crashed; #{how}")
      $rusp_exit_status = Memory::CRASH_STATUS
    end

    #: () -> String
    def self.date_lines
      "Server: Rusp\r\nDate: " + Native.rusp_http_date + "\r\n"
    end

    private

    def serve_forever
      @pfd = Native.rusp_poller
      raise Error, "could not create poller" if @pfd < 0
      WsNative.rusp_ws_set_poller(@ws, @pfd)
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
          if RUSP_COROUTINES && $rusp_co_state == 1 # (no later than the first coroutine timer: a sleeping Rusp.spawn block)
            d = Co.rusp_co_next_ms
            t = d if d >= 0 && d < t
          end
          n = Native.rusp_wait(@pfd, @events, MAX_EVENTS, t)
        end
        @idle_waits = n == 0 ? @idle_waits + 1 : 0
        gc_asked = false
        now = Native.rusp_now_ms
        @pass_ms = now
        WsNative.rusp_ws_pass(@ws, now) if RUSP_WEBSOCKETS
        tick(now) if now >= @next_tick
        i = 0
        ev = @events
        bf = @by_fd
        $rusp_in_pass = @batch
        $rusp_read_pass = true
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
              else
                c = fd >= 0 && fd < bf.size ? bf[fd] : nil
                if c
                  if c.sh_slot >= 0
                    sh_event(c, kind, now)
                  else
                    flush(c) if (kind & 2) != 0 && c.write_wait
                    readable(c, now) if (kind & 5) != 0 && bf[fd].equal?(c)
                  end
                elsif RUSP_WEBSOCKETS && @n_ws > 0
                  ws_event(fd, kind) # (no Ruby object: a WebSocket, or nothing)
                end
              end
              i += 1
            end
          rescue => e
            # Fault isolation: one connection's failure is its own.
            $rusp_defer_broadcasts = false if RUSP_WEBSOCKETS # (see process)
            Rusp.log_escape(e, "connection #{fd}")
            if c
              close(c)
            elsif RUSP_WEBSOCKETS && fd >= 0 && WsNative.rusp_ws_has(@ws, fd) == 1
              WsNative.rusp_ws_kill(@ws, fd)
              ws_reap
            end
            i += 1
          end
        end
        # Other workers held up with requests waiting on their connections:
        # served here, within the pass.
        sh_look(now) if @dup_n > 0 && @accepting
        sh_lent_check unless @lent.empty?
        $rusp_in_pass = false
        $rusp_read_pass = false
        Rusp.read_end if $rusp_read_open
        batch_release if @batch && (Rusp.write_batch_open? || !@batch_held.empty?)
        # (after the pass's COMMIT: a parked write that runs again opens its
        # own transaction, outside the batch)
        park_pass(now) if RUSP_COROUTINES && @park_n > 0
        # Coroutines' own timers and wakes (a Rusp.spawn block that sleeps,
        # Rusp::Task) when no request is parked: the due ones run each pass
        # (park_pass runs them otherwise).
        Co.run_ready if RUSP_COROUTINES && @park_n == 0 && $rusp_co_state == 1
        route_drain if RUSP_LIVE && !@route_q.empty?
        uncork if !@corked.empty? || (RUSP_WEBSOCKETS && @n_ws > 0 && WsNative.rusp_ws_corked(@ws) > 0)
        pass_release(false, false) if @passed_head < @passed_fd.size
        solo_started if RUSP_LEAN_MASTER && $rusp_solo_pending # (the pass's answers are out)
        if @el_gated && now >= @el_gate_next
          # (every 2 ms at most: under load a pass takes microseconds, and
          # a poll and a board read on each one cost the busy loop)
          @el_gate_next = now + 2
          if el_gate_ok
            @el_gated = false
            listen(@el_mine && @fd_room >= 0)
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
        bp_update(now) if RUSP_WEBSOCKETS && (@bp_local || !@bp_conns.empty? || (@n_ws > 0 && WsNative.rusp_ws_waiting(@ws) > 0))
        # (a draining loop waits for its parked requests too, but not past
        # the drain deadline)
        return if !@accepting && ((@park_n == 0 && @n_ws == 0 && @conns.size <= (@hub ? 1 : 0) + (@inbox ? 1 : 0)) || now >= @drain_deadline)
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
      if @wait_ms > 100 || @wait_ms < 0
        # Out of an idle wait: ticks at 100 ms again, and the master looks at
        # the board now (it sleeps until something happens while all is idle).
        @wait_ms = 100
        @next_tick = now + 100 if @next_tick > now + 100
        SupervisionNative.rusp_sv_wake($rusp_sv_wake) if $rusp_on_demand && $rusp_sv_wake >= 0
      end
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
        conns = @conns.size + @n_ws - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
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
          if @conns.size + @n_ws >= @cfg.max_connections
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
            elsif @conns.size + @n_ws >= @cfg.max_connections
              Native.rusp_close(fd)
            else
              track(Connection.new(fd, now))
            end
          end
          ElasticNative.rusp_el_fd_take($rusp_el_base, $rusp_hub_slot, n) if @el # (its room, until the next tick republishes it)
          return if n < want # the listen queue is empty
        end
      end
      # Alone on the listener and past Elastic::SPREAD_AT: let the others
      # in now (el_check wakes them), not at the next tick.
      if @el && @el_acc_n <= 1 && @conns.size + @n_ws >= Elastic::SPREAD_AT
        el_gate_ok
        el_check(now)
      end
      # Full of HTTP connections (Elastic::HTTP_FULL): say so now, not at
      # the next tick, so the next worker takes the rest of a burst.
      el_full if @el && @conns.size >= Elastic::HTTP_FULL && @accept_batch > 1
    end

    #: (Rusp::Connection) -> void
    def track(c)
      fd = c.fd
      bf = @by_fd
      bf << nil while bf.size <= fd
      bf[fd] = c
      @conns[fd] = c
    end

    # Every path that reads a connection's bytes calls this first: the
    # read snapshot this pass's requests shared ends, so the requests in
    # the bytes read next see every write committed before they arrived,
    # another worker's included (Rusp.read_end, DB.pass_scoped?).
    #: () -> void
    def before_read
      Rusp.read_end if $rusp_read_open
    end

    #: (Rusp::Connection, Integer) -> void
    def readable(c, now)
      before_read
      if c.kind >= Connection::KIND_INBOX
        if c.kind == Connection::KIND_INBOX
          el_receive(now) # datagrams carrying descriptors: not a plain read
        else
          park_fd_event(c) if RUSP_COROUTINES # a database socket parked requests wait on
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
      # An upgrade the C side answers whole (ws_fast): the first bytes of a
      # connection with nothing else going on (and not shared with other
      # workers: its slot is freed on the general way's terms).
      if RUSP_WEBSOCKETS && @ws_fast && c.inbuf.empty? && c.out_off == 0 && c.out.empty? && c.kind == Connection::KIND_HTTP &&
         !c.closing && !c.paused && !c.parked && !c.write_wait && !$rusp_telemetry && c.sh_slot < 0
        return if ws_fast(c, r, now)
      end
      # A connection waiting to write is timed from its last write
      # progress (flush), not from what it sends: a client that pipelines,
      # never reads, and trickles a byte now and then kept its queued
      # output (up to MAX_PENDING_OUT) alive forever.
      c.last_ms = now unless c.write_wait
      c.head_ms = now if c.inbuf.empty? # a new request starts (see tick)
      c.fresh = false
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
      @body_pend = NO_BYTES # (one a request that raised left behind)
      off = 0
      out = c.out
      if out.empty? && c.out_off == 0
        out = @http_out
        out.clear
        out.force_encoding(Encoding::UTF_8) # an upgrade left it binary
        c.out = out
      end
      len = data.bytesize
      draining = !@accepting || $rusp_draining
      while off < len
        body_join(out) unless @body_pend.empty? # (what follows a body goes after it)
        start = off
        req = @parser.parse(data, off)
        if req.nil?
          pst = @parser.status # (its own name: `st` below holds a BodyStream, and one local of two kinds is untyped)
          break if pst == 1
          error_to(out, pst)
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
          unless Rusp.cable_origin_allowed?(req.header("origin"), req.header("host"), Rusp.cable_https?(req.header("x-forwarded-proto")))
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
            # had arrived on their own, and their answers leave with the
            # 101 in one write.
            fd = c.fd
            ws_input_s(fd, data.byteslice(off, len - off).to_s) if off < len
            WsNative.rusp_ws_flush_now(@ws, fd)
            ws_reap
            return
          end
          error_to(out, 400)
          c.closing = true
          off = len
          break
        end
        keep = req.keep_alive && !draining
        if RUSP_COROUTINES && $rusp_park_on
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
      body_join(out) if !@body_pend.empty? && (($rusp_in_pass && Rusp.write_batch_open?) || (RUSP_WEBSOCKETS && !$rusp_deferred_streams.empty?))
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
      # A large body is not copied behind its head: flush writes both from
      # their own bytes (flush_apart).
      apart = response.rusp_body_apart(BODY_APART, req.head?)
      unless keep && !req.head? && response.write_common_to(out, head_blocks)
        response.write_to(out, @date, keep, req.head?)
      end
      if apart
        @body_pend = response.rusp_raw_body
        @body_off = 0
        @body_conn_out = out
      end
      # One large response does not pin its size in the scratch buffers.
      @scratch = +"" if @scratch.bytesize > SCRATCH_KEEP
      @view_scratch = +"" if @view_scratch.bytesize > SCRATCH_KEEP
    end

    # Bodies of at least this many bytes go out from their own bytes, after
    # the head (one writev), instead of being copied into the output buffer.
    BODY_APART = 8192

    # The body written apart (write_response) joins the output buffer it
    # follows: another answer comes after it, the answers are held, or the
    # socket would block (what is left is then kept and sent as before).
    #: (String) -> void
    def body_join(out)
      b = @body_pend
      return if b.empty?
      @body_pend = NO_BYTES
      return unless out.equal?(@body_conn_out)
      off = @body_off
      out << (off == 0 ? b : b.byteslice(off, b.bytesize - off).to_s)
    end

    # The head in `out` (from c.out_off) and the body apart, written with
    # writev while the socket takes them. Whatever it does not take is
    # joined (copied) into `out`, for flush's own loop to keep.
    #: (Rusp::Connection, String) -> void
    def flush_apart(c, out)
      b = @body_pend
      fd = c.fd
      while true
        total = out.bytesize
        off = c.out_off
        len = total - off
        boff = @body_off
        blen = b.bytesize - boff
        w = Native.rusp_writev2(fd, out, off, len, b, boff, blen)
        break if w <= 0
        if w >= len
          c.out_off = total
          @body_off = boff + (w - len)
          if w - len >= blen
            @body_pend = NO_BYTES
            return
          end
        else
          c.out_off = off + w
        end
      end
      body_join(out)
    end

    #: (Rusp::Connection) -> void
    def flush(c)
      return hub_flush_out if c.kind == Connection::KIND_HUB
      out = c.out
      flush_apart(c, out) if !@body_pend.empty? && out.equal?(@body_conn_out)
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
      ws = @ws
      Rusp.log("io worker #{$rusp_hub_slot}: WebSocket writes #{WsNative.rusp_ws_stat(ws, 0)}, partial/EAGAIN #{WsNative.rusp_ws_stat(ws, 1)}, ENOBUFS #{WsNative.rusp_ws_stat(ws, 2)}, ENOBUFS retries #{WsNative.rusp_ws_stat(ws, 3)}, waiting #{WsNative.rusp_ws_stat(ws, 4)}, nobufs list #{WsNative.rusp_ws_stat(ws, 5)}; HTTP ENOBUFS retries #{@io_retries}, nobufs list #{@nobufs.size}; conns #{@conns.size}, sockets #{@n_ws}")
      WsNative.rusp_ws_stat_reset(ws)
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
      why = Rusp.reason_phrase(code)
      r.body = (why.empty? ? "Error" : why) + "\n"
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
      # WebSockets: closed without their callbacks, as the rest
      WsNative.rusp_ws_close_all(@ws) if @n_ws > 0
      @n_ws = 0
      @cc_by_fd.clear
      @cc_shared = nil
      @sid_name = ""
      @sid_last = 0
      @ch_objs.clear
      @ch_objs << nil
      @ch_free.clear
      @streams.each_value { |sid| WsNative.rusp_ws_stream_free(@ws, sid) }
      @streams.clear
      @routes.clear
      @route_q.clear
      @route_qi.clear
      @stream_names.clear
      @stream_names << ""
      @idents.each_value { |id| WsNative.rusp_ws_ident_free(@ws, id.cid) }
      @idents.clear
      @idents_raw.clear
      @idents_by_cid.clear
      @idents_by_cid << nil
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
    # How long an idle loop blocks (tick): until its next decision is due,
    # IDLE_BLOCK_MS at most.
    #: (Integer) -> Integer
    def idle_block_ms(now)
      return 1000 if @release_step > 0 # (the release after a burst: a step a second)
      # (work the tick does on the clock: telemetry's reporters and process
      # stats, broadcasts polled from the database: once a second)
      return 1000 if $rusp_telemetry || ($rusp_cable_db && @id == 0)
      # (a decision already taken -- not recycled, not retired -- is not due again)
      due = -1
      r = @retire_at > 0 ? @last_work_ms + @retire_at * 1000 + 50 : -1
      due = r if r > now
      r = @recycle_at > 0 ? @last_work_ms + @recycle_at * 1000 + 50 : -1
      due = r if r > now && (due < 0 || r < due)
      if $rusp_solo # (solo_tick's quiet spell and recycle)
        r = $rusp_solo_retire_s > 0 ? @last_work_ms + $rusp_solo_retire_s * 1000 + 50 : -1
        due = r if r > now && (due < 0 || r < due)
        r = $rusp_solo_recycle_kb > 0 && @solo_base_kb > 0 ? @last_work_ms + $rusp_solo_recycle_s * 1000 + 50 : -1
        due = r if r > now && (due < 0 || r < due)
      end
      # (at most IDLE_BLOCK_MS: a loop whose master died -- killed, so it
      # sent nothing -- notices within that and drains, see the sweep)
      return IDLE_BLOCK_MS if due < 0 || due - now > IDLE_BLOCK_MS
      due - now
    end

    IDLE_BLOCK_MS = 5000

    def tick(now)
      pass_release(false, true) if @passed_head < @passed_fd.size
      if RUSP_WEBSOCKETS && @n_ws > 0
        WsNative.rusp_ws_riders(@ws, PING_RIDE_MS) # heartbeats that waited long enough for a frame to ride on
        WsNative.rusp_ws_retry(@ws) if WsNative.rusp_ws_stat(@ws, 5) > 0 # writes that met ENOBUFS
      end
      @last_work_ms = now if @worked || @last_work_ms == 0 # (before the second's bookkeeping clears @worked)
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
        @quiet_secs = @worked ? 0 : (now - @last_work_ms) / 1000
        @base_kb = Memory.footprint_kb if @base_kb < 0 && @worked && @recycle_at > 0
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
      solo_tick(now) if RUSP_LEAN_MASTER && $rusp_solo
      if $rusp_solo_settle
        @solo_served = true if @worked
        @solo_boot_ms = now if @solo_boot_ms == 0
        # (after the first requests, or a second of nothing: never on the way to the first answer)
        solo_settle if @idle_waits > 0 && @conns.size == 0 && (@solo_served || now - @solo_boot_ms >= 1000)
      end
      # The watchdog, for what no handler catches (a SIGKILL, the OOM
      # killer): forked once the boot's text went (it inherits less), or a
      # quarter second into a start that is busy from the first request.
      if RUSP_LEAN_MASTER && $rusp_solo_watch && !$rusp_solo_pending && (!$rusp_solo_settle || now - @solo_boot_ms >= 250)
        $rusp_solo_watch = false
        LeanMaster.rusp_lm_watchdog_start(@lfd, @by_fd.size)
      end
      if @accepting && Rusp.stopping? && @drain_at == 0
        @drain_at = now + @cfg.drain_delay_ms
        if @cfg.drain_delay_ms > 0
          $rusp_draining = true
          Rusp.log("stopping in #{@cfg.drain_delay_ms} ms (RUSP_DRAIN_DELAY_MS); the health check answers 503 meanwhile") if @id == 0 && $rusp_hub_slot <= 0
        end
      end
      if @accepting && @drain_at > 0 && now >= @drain_at
        @accepting = false
        @drain_began = now
        el_leave if @el
        watch_listeners(4)
        @drain_deadline = now + @cfg.shutdown_grace_ms
        doomed = []
        @conns.each_value do |c|
          doomed << c if c.kind == Connection::KIND_HTTP && !c.parked && c.inbuf.empty? && c.out.empty? && !drain_keep?(c, now)
        end
        doomed.each { |c| close(c) }
        # Tell cable clients to reconnect (to the next process).
        if RUSP_WEBSOCKETS && @n_ws > 0
          bye = WS_DRAIN
          n = bye.bytesize
          WsNative.rusp_ws_drain_all(@ws, bye, n)
        end
      end
      if now >= @next_sweep
        @next_sweep = now + 1000
        if @master > 1 && @accepting && Native.rusp_getppid != @master
          # (killed without a word: the first worker to notice runs the
          # program again on this socket, unless a process manager restarts
          # the server -- see master_successor)
          heir = master_successor
          Rusp.log(heir > 0 ? "the master (pid #{@master}) is gone; draining, pid #{heir} serves in its place" : "the master (pid #{@master}) is gone; draining")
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
      ws_reap if RUSP_WEBSOCKETS && @n_ws > 0
      # (Last, after the second's checks: a retire or recycle step just taken
      # changes what the loop waits for.) Ten times a second while the loop
      # has work. With no connection and nothing done since the last tick it
      # blocks until a connection comes or its next decision is due
      # (idle_block_ms: a quiet spell's retire, the release after a burst;
      # 5 s at most): an idle worker barely wakes. The board marks it idle,
      # so its silent heartbeat does not look stuck (Elastic).
      # (Only a loop on the listener blocks: one the elastic controller set
      # aside must keep looking at the board to take its place again. And
      # only after a wake-up that found nothing: on one with events this
      # tick runs before they are served -- a connection about to be
      # accepted -- and a loop marked idle is never taken for stuck, even
      # in a long request.)
      idle = @idle_waits > 0 && !@worked && @conns.size <= (@hub ? 1 : 0) + (@inbox ? 1 : 0) && @n_ws == 0 && @stream_conns.empty? && @park_n == 0 && @accepting && !@retiring && @listening && @drain_at == 0 &&
             @passed_head >= @passed_fd.size
      if idle
        @wait_ms = idle_block_ms(now)
        @next_tick = now # (whatever wakes it runs the tick first)
      else
        quiet = !@worked && @conns.size <= (@hub ? 1 : 0) + (@inbox ? 1 : 0) && @n_ws == 0
        @wait_ms = quiet ? 400 : 100 # (400: the board's heartbeat stays within Elastic::STUCK_MS)
        @next_tick = now + @wait_ms
      end
      if idle != @board_idle
        @board_idle = idle
        ElasticNative.rusp_el_set_idle($rusp_el_base, $rusp_hub_slot, idle ? 1 : 0) if @el
      end
      LeanMaster.rusp_lm_solo_beat(idle ? 1 : 0) if RUSP_LEAN_MASTER && $rusp_solo # (the stall watchdog: off while idle)
    end

    # How long the loop may sleep: 100 ms (the tick) normally; a second
    # once it has been idle for a second and nothing needs the tick sooner
    # -- no heartbeat due on WebSockets, no stream, no write waiting for
    # buffers, no broadcast queued or polled for -- so a quiet server
    # wakes once a second per loop, not ten times. Any event brings the
    # 100 ms tick back at once.
    #: () -> Integer
    def idle_wait_ms
      return 0 unless @route_q.empty? # (broadcasts heard in Ruby outside a pass: route_drain)
      return 1 unless @corked.empty? # (output still to send: uncork)
      return 1 if RUSP_WEBSOCKETS && @n_ws > 0 && WsNative.rusp_ws_corked(@ws) > 0 # (paced fan-out)
      w = @wait_ms
      return w if @board_idle # (no connection: blocks until one comes or its next decision, tick)
      return w if @passed_head < @passed_fd.size # (passed descriptors to close: pass_release)
      return w if @idle_waits < 10 || !@accepting
      return w if RUSP_WEBSOCKETS && PING_MS > 0 && @n_ws > 0
      return w unless @nobufs.empty? && @stream_conns.empty? && !@hub_pending && !$rusp_cable_db
      return w if RUSP_WEBSOCKETS && (@bp_local || !@bp_conns.empty? || (@n_ws > 0 && WsNative.rusp_ws_waiting(@ws) > 0))
      # (with elastic workers the board's heartbeat stays within
      # Elastic::STUCK_MS, or a loop holding idle keep-alive connections
      # would look stuck to the supervisor)
      most = @el ? 400 : 1000
      # A short WebSocket idle timeout is looked at four times within it: an
      # idle socket gets its probe, then its close, on time.
      lim = @cfg.ws_idle_timeout_ms
      most = lim / 4 if RUSP_WEBSOCKETS && @n_ws > 0 && lim > 0 && lim / 4 < most
      most < w ? w : most
    end

    # The cable heartbeat interval (default 3 s; the stock client calls a
    # connection stale after 6 s without one). RUSP_CABLE_PING_MS=0: off.
    PING_MS = (ENV["RUSP_CABLE_PING_MS"] || "3000").to_i
    # Most of a 100 ms tick the heartbeat may take (see ws_sweep_slice).
    PING_BUDGET_MS = (ENV["RUSP_CABLE_PING_BUDGET_MS"] || "10").to_i
    # How long a heartbeat waits to ride on a socket's next frame
    # (ws_sweep_slice): the gap between two stays under 4 s against the stock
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
      k = @sweep_at
      k = 0 if k >= TICKS_PER_SWEEP
      @sweep_at = k + 1 >= TICKS_PER_SWEEP ? 0 : k + 1
      ws_sweep_slice(k) if RUSP_WEBSOCKETS && @n_ws > 0
      t = @conns
      # (WebSockets are not in this table: with only the hub and the inbox
      # left there is nothing to walk)
      return if t.size <= (@hub ? 1 : 0) + (@inbox ? 1 : 0)
      slots = t.slot_count
      # Tick k of a round of T covers slots [slots*k/T, slots*(k+1)/T): each
      # connection once per round whatever the table's size.
      from = slots * k / TICKS_PER_SWEEP
      to = slots * (k + 1) / TICKS_PER_SWEEP
      doomed = nil
      if @sh && Native.rusp_pass_max_us >= SH_LONG_US
        @sh_long_ms = now
        ElasticNative.rusp_el_set_slow($rusp_el_base, $rusp_hub_slot, SH_LONG_MS)
      end
      @sh_long = now - @sh_long_ms < SH_LONG_MS
      share = sh_sharing?
      i = from
      while i < to
        c = t.slot(i)
        i += 1
        next if c.nil?
        if sweep_check(c, now)
          doomed = ConnList.new if doomed.nil?
          doomed.push(c)
        elsif share && c.sh_slot < 0 && now - c.born_ms >= SH_AGE_MS && sh_idle?(c)
          @sh_new.push(c)
        end
      end
      sh_share unless @sh_new.empty?
      return if doomed.nil?
      i = 0
      while i < doomed.size
        close(doomed.at(i))
        i += 1
      end
    end

    # The WebSockets' share of tick k (on the C side, by descriptor slot):
    # timeouts and slow consumers, and the heartbeat. With no idle timeout
    # (RUSP_WS_IDLE_TIMEOUT_MS=0) only a socket waiting to write can be cut,
    # so the list of those is looked at once a round instead of the table:
    # 100,000 quiet subscribers then cost the sweep nothing.
    #
    # The heartbeat: the round owes a tick's share of the table (the whole
    # of it every PING_MS); what a tick could not send within its time
    # budget (PING_BUDGET_MS: on loopback a send runs the receiver's TCP
    # input too, and under memory pressure one took ~250 us) is owed to the
    # next ones, at most one round's worth. A socket that sent anything
    # within the interval gets the heartbeat in the same write as its next
    # frame instead of a syscall of its own (10,000 echoing clients took
    # 3,300 extra writes a second otherwise), alone after PING_RIDE_MS if
    # nothing was written meanwhile; an idle one only when nothing is on
    # its way to it (100,000 clients connecting while pings went to every
    # socket left some waiting for their 101 for good).
    #: (Integer) -> void
    def ws_sweep_slice(k)
      ws = @ws
      slots = WsNative.rusp_ws_slots(ws)
      lim = @cfg.ws_idle_timeout_ms
      if lim <= 0
        WsNative.rusp_ws_backlog(ws, WS_STALLED_MS, WS_BACKLOG_PER_SOCKET, @cfg.write_timeout_ms, 1) if k == 0
      else
        WsNative.rusp_ws_sweep(ws, slots * k / TICKS_PER_SWEEP, slots * (k + 1) / TICKS_PER_SWEEP, @cfg.write_timeout_ms, lim)
      end
      return if PING_MS <= 0
      pticks = PING_MS / 100
      pticks = 1 if pticks < 1
      # (slots/pticks a tick exactly, the remainder carried: one socket is
      # pinged every PING_MS, not every tick)
      acc = @ping_acc + slots
      owed = @ping_owed + acc / pticks
      @ping_acc = acc % pticks
      owed = slots if owed > slots
      sec = @date_sec
      if sec != @ping_sec
        @ping_sec = sec
        WsNative.rusp_ws_ping_frame(ws, sec)
      end
      @ping_owed = WsNative.rusp_ws_ping_round(ws, owed, PING_MS, PING_BUDGET_MS)
    end

    # While draining, an idle connection is closed unless its request is
    # already on the way: bytes the kernel holds that the loop has not read
    # yet, or a connection accepted but not yet written to (for the first
    # DRAIN_FRESH_MS of the drain, or as long after its accept): closing
    # either drops a request the client has sent (a SIGHUP reload, a stop).
    # A solo process's hand-over to the master (@drain_soft) keeps every
    # idle keep-alive connection for the first DRAIN_FRESH_MS: a client
    # under load sends its next request within it, which is answered with
    # Connection: close, where a close at once races the request the client
    # is writing (a reset it would see as a failed request).
    # (A parked request's connection is never idle: its answer is pending.)
    DRAIN_FRESH_MS = 1000

    # A lean master killed without a word (SIGKILL, the OOM killer): the
    # pid of the server the first worker to notice runs again on the
    # listening socket (LeanMaster.rusp_lm_successor), 0 if another worker
    # did or none is wanted. As with a solo process's watchdog, none under
    # systemd (INVOCATION_ID set), which restarts the service itself, and
    # RUSP_SOLO_WATCHDOG=0/1 decides. (A master that was PID 1 never gets
    # here: the check above needs @master > 1.)
    #: () -> Integer
    def master_successor
      return 0 unless RUSP_LEAN_MASTER && LeanMaster.rusp_lm_role >= 0
      wd = ENV["RUSP_SOLO_WATCHDOG"].to_s
      return 0 if wd == "0" || (wd != "1" && !ENV["INVOCATION_ID"].to_s.empty?)
      LeanMaster.rusp_lm_successor(@lfd)
    end

    #: (Rusp::Connection, Integer) -> bool
    def drain_keep?(c, now)
      return true if Native.rusp_pending(c.fd) > 0
      return true if @drain_soft && now - @drain_began < DRAIN_FRESH_MS
      c.fresh && (now - @drain_began < DRAIN_FRESH_MS || now - c.last_ms < DRAIN_FRESH_MS)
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
      return idle > @cfg.write_timeout_ms if c.write_wait
      return false if c.parked # its request is waiting for the database, not for the client (park.rb)
      return !@accepting unless c.stream.nil? # a streamed body waiting for its producer is not an idle client
      return idle > @cfg.keepalive_timeout_ms || (!@accepting && !drain_keep?(c, now)) if c.inbuf.empty?
      # idle too long, or a request still incomplete long after it began:
      # its head after RUSP_HEADER_TOTAL_MS, its body once it falls below
      # RUSP_BODY_MIN_RATE on average
      return true if idle > @cfg.header_timeout_ms
      age = now - c.head_ms
      return false if age <= @cfg.header_total_ms
      return true if c.inbuf.byteindex("\r\n\r\n").nil?
      rate = @cfg.body_min_rate
      rate > 0 && age > @cfg.header_total_ms + c.inbuf.bytesize * 1000 / rate
    end

    # More errors than the budget in the window: retire and be replaced.
    def budget_check(now)
      @err_until = now + @err_window if @err_until == 0
      n = $rusp_escapes - @err_base
      if n > @err_budget
        replace_self(now, Memory::POISONED_STATUS,
                     "#{n} escaped errors within #{@err_window / 1000}s (RUSP_WORKER_ERROR_BUDGET=#{@err_budget}): assumed poisoned")
      elsif now >= @err_until
        @err_until = now + @err_window
        @err_base = $rusp_escapes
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
      @drain_began = now
      el_leave if @el
      watch_listeners(4)
      @drain_deadline = now + @cfg.shutdown_grace_ms
    end

    # Quiet, no connection, and grown past its start: stop accepting and let
    # serve_forever return; the worker exits with Memory::RECYCLE_STATUS and
    # the supervisor forks its replacement at once (see Config#recycle_mb).
    def recycle_check(now)
      return if @n_ws > 0 || @conns.size > (@hub ? 1 : 0) + (@inbox ? 1 : 0)
      return if @base_kb < 0 # (it has served nothing yet)
      kb = Memory.footprint_kb
      return if kb < 0 || kb - @base_kb < @recycle_kb
      Rusp.log("worker #{$rusp_hub_slot} recycled after #{@quiet_secs}s idle: #{kb / 1024} MB against #{@base_kb / 1024} MB after its first requests; a fresh fork replaces it")
      $rusp_recycled = true
      @accepting = false
      @drain_began = now
      el_leave if @el
      watch_listeners(4)
      @drain_deadline = now
    end

    # ---- solo (lean_master.rb) ---------------------------------------------------
    #
    # A solo process is its own supervisor: what the master would decide
    # -- a SIGHUP, more load than one worker serves, a quiet spell -- is
    # decided here, on the tick, each by handing over to the program run
    # again in this process on the same socket.


    # After the first pass (the first answer written): the crash handlers
    # and the stall watchdog, the boot lines (in C, as the master writes
    # them), and after a SIGHUP the old generation to reap.
    def solo_started
      $rusp_solo_pending = false
      LeanMaster.rusp_lm_solo_arm(@lfd, $rusp_solo_stall_ms, $rusp_log_level, $rusp_log_json ? 1 : 0)
      old = ENV["RUSP_OLD_PIDS"].to_s
      ENV.delete("RUSP_OLD_PIDS")
      if old.empty?
        w = Rusp.secret_warning
        LeanMaster.rusp_lm_log(1, w) unless w.empty?
        LeanMaster.rusp_lm_log(1, $rusp_solo_boot_line)
      else
        # (the old generation drains already; reaped by solo_tick)
        old.split(",").each { |pid| LeanMaster.rusp_lm_solo_old(pid.to_i) }
        LeanMaster.rusp_lm_log(1, "reloaded; the previous process (#{old}) drains")
      end
    end

    #: (Integer) -> void
    def solo_tick(now)
      LeanMaster.rusp_lm_solo_reap
      return if now < @solo_next
      if Rusp.reload_requested? && !Rusp.stopping?
        Rusp.reload_done
        bin = $0
        unless SupervisionNative.rusp_sv_reexec_check("", bin) == 1
          Rusp.log("SIGHUP: #{bin} --check failed; not reloading (still serving the running version)")
          return
        end
        Rusp.log("SIGHUP: reloading #{bin}; this process's connections drain in the old generation")
        solo_hand_over(now, LeanMaster::SOLO_RELOAD)
        return
      end
      if Rusp.jobs_runner_requested? && !Rusp.stopping?
        # The first job queued (already in the database, the queue): the
        # master with the job runner from its start (RUSP_JOBS_RUNNER=1),
        # this process's connections draining in the old generation.
        Rusp.log("solo: a job was queued; the master takes over with the job runner") if @el_verbose
        Rusp.jobs_before_exec(true)
        solo_hand_over(now, LeanMaster::SOLO_JOBS)
        if $rusp_solo # (it could not: still serving alone, the job waiting)
          ENV.delete("RUSP_JOBS_RUNNER")
          Rusp.jobs_listen
        end
        return
      end
      return unless @accepting
      # Load as the elastic board counts it: the share of the wall clock not
      # spent waiting for events (permille); and the share it was ready to
      # run with no core (the kernel's runnable time), which the load does
      # not show: a loop woken with work and no core is still in its wait.
      waited = Native.rusp_waited_us
      ran = ElasticNative.rusp_runnable_us
      dt = now - @solo_last
      load = dt > 0 && @solo_last > 0 ? 1000 - (waited - @solo_waited) / dt : 0
      run = ran >= 0 && @solo_ran >= 0 && dt > 0 && @solo_last > 0 ? (ran - @solo_ran) / dt : 0
      @solo_last = now
      @solo_waited = waited
      @solo_ran = ran
      # Saturated, or starved of a core with connections to serve (as
      # ElasticControl#tick counts its active loops): the master takes over
      # and its elastic controller adds what pays. Not for connections
      # alone, nor at a busy share: the master would only start workers a
      # load one loop carries leaves idle (each a process's footprint);
      # past Elastic::SPREAD_AT connections, though, as the controller.
      # (Starved only when what it ran plus what it waited a core for fills
      # the tick, as ElasticControl counts it: a loop with little to do on
      # a crowded machine also waits for a core at each wake-up, and more
      # processes would not serve it more.)
      starved = run >= Elastic::STARVED && load + run >= Elastic::SATURATED && @conns.size > 0
      @solo_sat = load >= Elastic::SATURATED || starved ? @solo_sat + 1 : 0
      if $rusp_solo_workers > 1 && (@solo_sat >= 2 || @conns.size >= Elastic::SPREAD_AT)
        Rusp.log("solo: #{@conns.size} connections, load #{load}, runnable #{run}; the master takes over") if @el_verbose
        solo_hand_over(now, LeanMaster::SOLO_GROW)
        return
      end
      @solo_base_kb = Memory.footprint_kb if @solo_base_kb < 0 && @worked && $rusp_solo_recycle_kb > 0
      return unless @conns.size == 0 && !@worked
      Rusp.solo_tick(now) # (a database app: the WAL checkpoint the master's checkpointer would run)
      if $rusp_solo_retire_s > 0 && @quiet_secs >= $rusp_solo_retire_s
        Rusp.log("solo: quiet for #{@quiet_secs}s; the master alone until the next connection") if @el_verbose
        solo_exec(now, LeanMaster::SOLO_IDLE)
      elsif $rusp_solo_recycle_kb > 0 && @solo_base_kb > 0 && @quiet_secs >= $rusp_solo_recycle_s
        kb = Memory.footprint_kb
        if kb - @solo_base_kb >= $rusp_solo_recycle_kb
          Rusp.log("solo: recycled after #{@quiet_secs}s idle: #{kb / 1024} MB against #{@solo_base_kb / 1024} MB after its first requests")
          solo_exec(now, LeanMaster::SOLO_FRESH)
        end
      end
    end

    # The first quiet moment after the first requests: the text pages the
    # boot ran through (most of the binary, run once) are dropped from the
    # resident set; what the requests run faults back in
    # (Native.rusp_text_release). One process alone, before any other
    # thread: RUSP_TEXT_RELEASE=0 keeps them.
    def solo_settle
      $rusp_solo_settle = false
      Native.rusp_text_release if $rusp_solo_text && Native.rusp_text_open == 1
    end

    #: (Integer, Integer) -> void
    def solo_exec(now, mode)
      Rusp.child_exiting # (a database app's connection closed, its WAL checkpointed: the program run again opens its own)
      e = LeanMaster.rusp_lm_solo_exec(mode)
      Rusp.log("solo: cannot run the program again (#{SupervisionNative.rusp_sv_strerror(e)}); still serving alone")
      @solo_next = now + 5000
    end

    #: (Integer, Integer) -> void
    def solo_hand_over(now, mode)
      # (a database app's connection closed first, as a master closes its
      # own before it forks: SQLite keeps a file's shared-memory index
      # mapped and its locks counted per process, a fork holds the mapping
      # but none of the locks, and a connection the fork opened on that
      # state let the master's first worker reset the index under it)
      Rusp.before_fork
      r = LeanMaster.rusp_lm_solo_handover(mode)
      if r != 0
        Rusp.log("solo: cannot run the program again (#{SupervisionNative.rusp_sv_strerror(-r)}); still serving alone")
        @solo_next = now + 5000
        @solo_sat = 0
        return
      end
      # The old generation: a fork, which the kernel's event queue is not
      # part of on every system. A new one with this loop's connections;
      # the listener left to the program run again, and a drain.
      $rusp_solo = false
      # (the old one closed first: a fork has no kqueue of its parent's, so
      # the new one may get the same number, which a close after would end)
      Native.rusp_close(@pfd)
      @pfd = Native.rusp_poller
      @conns.each_value do |c|
        next if c.fd < 0
        Native.rusp_watch(@pfd, c.fd, 0)
        Native.rusp_watch(@pfd, c.fd, 1) if c.write_wait
        Native.rusp_watch(@pfd, c.fd, 5) if c.paused
      end
      @listening = false
      @accepting = false
      @drain_began = now
      @drain_deadline = now + @cfg.shutdown_grace_ms
      @drain_soft = true
      doomed = []
      @conns.each_value do |c|
        doomed << c if c.kind == Connection::KIND_HTTP && !c.parked && c.inbuf.empty? && c.out.empty? && !drain_keep?(c, now)
      end
      doomed.each { |c| close(c) }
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
      idle = @n_ws == 0 && @conns.size <= (@hub ? 1 : 0) + (@inbox ? 1 : 0)
      # One of the WebSocket workers stays while any socket is open.
      idle = false if idle && @el && $rusp_hub_slot < Elastic.ws_workers && Elastic.ws_open?($rusp_el_base)
      # (No spare is kept for the elastic controller: its probe asks the
      # supervisor for the workers it adds, Supervisor#on_demand_tick.)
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
      @drain_began = now
      @drain_deadline = now
    end

    # ---- WebSockets ----------------------------------------------------------------

    WS_WELCOME = WS.frame(1, "{\"type\":\"welcome\"}")
    WS_RESTART = WS.frame(1, "{\"type\":\"disconnect\",\"reason\":\"server_restart\",\"reconnect\":true}")
    WS_UNAUTHORIZED = WS.frame(1, "{\"type\":\"disconnect\",\"reason\":\"unauthorized\",\"reconnect\":false}")
    WS_GOING_AWAY = WS.frame(8, "\x03\xE9")
    WS_CLOSE_NORMAL = WS.frame(8, "\x03\xE8")
    WS_DRAIN = (WS_RESTART + WS_GOING_AWAY).freeze # shutdown: reconnect elsewhere, then the close
    WS_MAX_QUEUE = 8 * 1024 * 1024 # queued for one socket that is not reading: cut it off
    WS_MAX_SUBSCRIPTIONS = (ENV["RUSP_CABLE_MAX_SUBSCRIPTIONS"] || "100").to_i # per connection

    public

    # The subscription of channel `ch` streams from `stream` too (on the C
    # side: one 8-byte entry per subscriber in the stream's list, which a
    # broadcast walks).
    #: (Rusp::Channel, String) -> void
    def cable_stream_from(ch, stream)
      conn = ch.connection
      return if conn.rusp_closed?
      ws = @ws
      sid = cable_sid(stream)
      if sid <= 0
        sid = WsNative.rusp_ws_stream_new(ws)
        return if sid <= 0
        name = stream.frozen? ? stream : stream.dup.freeze
        @streams[name] = sid
        names = @stream_names
        names << "" while names.size <= sid
        names[sid] = name
        # Other workers' broadcasts on it reach this one from now on
        # (before the subscription is confirmed).
        hub = $rusp_hub_base
        me = $rusp_hub_slot
        CableNative.rusp_hub_sub_add(hub, me, Hub.bit(name)) if hub != 0 && me >= 0 && me < $rusp_hub_workers
      end
      Telemetry.cable(5, stream) if $rusp_telemetry # telemetry hook: subscribers per stream
      RequestLog.cable(5, stream, ch.class.name.to_s) if $rusp_rlog
      fd = conn.fd
      cid = ch.rusp_ident.cid
      WsNative.rusp_ws_stream_add(ws, fd, cid, sid)
      cable_stream_gone(sid) if WsNative.rusp_ws_stream_size(ws, sid) == 0
    end

    # The subscription of `ch` hears the broadcasts to `stream` in Ruby,
    # and nothing goes to its socket: each broadcast's message
    # (Rusp.cable_route_info: a live view's handle_info message) reaches
    # Channel#rusp_heard at the end of the pass. Other workers' broadcasts
    # on it reach this one as for stream_from.
    #: (Rusp::Channel, String) -> void
    def cable_route(ch, stream)
      Telemetry.cable(5, stream) if $rusp_telemetry # telemetry hook: subscribers per stream
      list = @routes[stream]
      if list.nil?
        list = [ch]
        name = stream.frozen? ? stream : stream.dup.freeze
        @routes[name] = list
        hub = $rusp_hub_base
        me = $rusp_hub_slot
        CableNative.rusp_hub_sub_add(hub, me, Hub.bit(name)) if hub != 0 && me >= 0 && me < $rusp_hub_workers
        return
      end
      list << ch
    end

    # A message for one subscription alone, at the end of the pass (as a
    # broadcast it hears: Channel#rusp_heard).
    #: (Rusp::Channel, Hash[String, String]) -> void
    def cable_route_one(ch, info)
      @route_q << [ch]
      @route_qi << info
    end

    #: (Array[Rusp::Channel], String) -> void
    def cable_route_queue(list, payload)
      return unless RUSP_LIVE
      return if list.empty?
      info = Rusp.cable_route_info(payload)
      return if info.nil?
      @route_q << list
      @route_qi << info
    end

    # The end of a pass: each broadcast heard in Ruby reaches its
    # subscriptions (one parse per broadcast, however many hear it). What
    # they broadcast in turn waits for the next pass.
    def route_drain
      q = @route_q
      qi = @route_qi
      n = q.size
      i = 0
      while i < n
        begin
          list = q[i]
          t = qi[i]
          m = list.size
          j = 0
          while j < m && j < list.size
            list[j].rusp_heard(t)
            j += 1
          end
        rescue => e
          Rusp.log_escape(e, "broadcast delivery")
        end
        i += 1
      end
      if q.size == n
        q.clear
        qi.clear
        return
      end
      rest = q[n, q.size - n].to_a
      resti = qi[n, qi.size - n].to_a
      q.clear
      qi.clear
      q.concat(rest)
      qi.concat(resti)
    end

    # ... and no longer.
    #: (Rusp::Channel, String) -> void
    def cable_unroute(ch, stream)
      list = @routes[stream]
      return if list.nil?
      i = list.size - 1
      while i >= 0
        if list[i].equal?(ch)
          last = list.pop
          list[i] = last if i < list.size
          break
        end
        i -= 1
      end
      Telemetry.cable(6, stream) if $rusp_telemetry # telemetry hook
      return unless list.empty?
      @routes.delete(stream)
      @hub_filter_stale = true # rebuilt at the next tick
    end

    # The subscription of `ch` leaves every stream.
    #: (Rusp::Channel) -> void
    def cable_stop_streams(ch)
      ws = @ws
      fd = ch.connection.fd
      cid = ch.rusp_ident.cid
      while true
        sid = WsNative.rusp_ws_sub_stream_at(ws, fd, cid, 0)
        break if sid <= 0
        Telemetry.cable(6, sid < @stream_names.size ? @stream_names[sid] : "") if $rusp_telemetry # telemetry hook
        RequestLog.cable(6, sid < @stream_names.size ? @stream_names[sid] : "", ch.class.name.to_s) if $rusp_rlog
        left = WsNative.rusp_ws_stream_del(ws, fd, cid, sid)
        break if left < 0
        cable_stream_gone(sid) if left == 0
      end
    end

    # The streams of channel `ch`, by name.
    #: (Rusp::Channel) -> Array[String]
    def cable_streams_of(ch)
      list = [""]
      list.pop
      ws = @ws
      fd = ch.connection.fd
      cid = ch.rusp_ident.cid
      names = @stream_names
      i = 0
      while true
        sid = WsNative.rusp_ws_sub_stream_at(ws, fd, cid, i)
        break if sid <= 0
        list << names[sid] if sid < names.size
        i += 1
      end
      list
    end

    # The id of a stream subscribed here (0: none). The last one looked up
    # is remembered by the String itself: a channel's `stream_from
    # identifier` and its broadcasts name the same frozen String each time.
    #: (String) -> Integer
    def cable_sid(stream)
      return @sid_last if stream.equal?(@sid_name)
      sid = @streams[stream].to_i
      if sid > 0 && stream.frozen?
        @sid_name = stream
        @sid_last = sid
      end
      sid
    end

    # The last subscriber here left stream sid.
    #: (Integer) -> void
    def cable_stream_gone(sid)
      if @sid_last == sid
        @sid_name = ""
        @sid_last = 0
      end
      names = @stream_names
      if sid < names.size
        name = names[sid]
        @streams.delete(name) if @streams[name].to_i == sid
        names[sid] = ""
      end
      WsNative.rusp_ws_stream_free(@ws, sid)
      @hub_filter_stale = true # rebuilt at the next tick (a stale bit only costs a wake-up)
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

    # Socket fd's kept request head (target and headers), from the C side
    # (CableConnection#rusp_head asks for it: public).
    #: (Integer) -> String
    def cable_head(fd)
      WsNative.rusp_ws_head_bin(@ws, fd).force_encoding(Encoding::UTF_8)
    end

    # Where a WebSocket's kept request head is assembled (Request#rusp_ws_head).
    #: () -> IO::Buffer
    def cable_head_buf
      @wbuf
    end

    # A message's data (a view) to one subscriber, framed on the C side
    # straight from the client's bytes. False: not a view (the caller
    # serializes the Hash).
    #: (Rusp::CableConnection, Rusp::CableIdent, Rusp::CableData) -> bool
    def cable_send_view(conn, ident, data)
      return false unless data.rusp_view?
      return true if conn.rusp_closed?
      b = data.rusp_buf
      WsNative.rusp_ws_send_view(@ws, conn.fd, ident.cid, b, b.size, data.rusp_tok, JSON.escape_html_entities? ? 1 : 0) >= 0
    end

    # A broadcast of a message's data (a view) to this loop's subscribers
    # of `stream`, framed once on the C side from the client's bytes. False
    # when another worker listens too (the caller then makes the payload,
    # which the hub carries).
    #: (String, Rusp::CableData) -> bool
    def cable_deliver_view(stream, data)
      return false unless data.rusp_view?
      return false if !@routes.empty? && @routes.key?(stream) # (heard in Ruby: the payload is parsed)
      return false if @hub && CableNative.rusp_hub_targets($rusp_hub_base, $rusp_hub_slot, Hub.bit(stream)) != 0
      sid = cable_sid(stream)
      return true if sid <= 0
      b = data.rusp_buf
      n = WsNative.rusp_ws_deliver_view(@ws, sid, b, b.size, data.rusp_tok, JSON.escape_html_entities? ? 1 : 0)
      return false if n < 0
      @work += n
      @worked = true
      true
    end

    # One message frame to one subscriber, framed straight into its output
    # on the C side (the payload copied once, from the loop's scratch).
    #: (Rusp::CableConnection, Rusp::CableIdent, String) -> void
    def cable_send(conn, ident, payload)
      return if conn.rusp_closed?
      ws = @ws
      fd = conn.fd
      cid = ident.cid
      n = payload.bytesize
      WsNative.rusp_ws_send(ws, fd, cid, payload, n)
    end

    # A live view's reply as [n, payload] (Rusp::LiveChannel#rusp_out).
    #: (Rusp::CableConnection, Integer, String) -> void
    def cable_send_live(conn, n, payload)
      return if conn.rusp_closed?
      ws = @ws
      fd = conn.fd
      len = payload.bytesize
      WsNative.rusp_ws_send_live(ws, fd, n, payload, len)
    end

    # Corking: output for a connection accumulates during one pass of the
    # event loop and leaves in one write at its end. (WebSockets cork on
    # the C side.)
    def cork(c)
      return if c.corked
      c.corked = true
      @corked.push(c)
    end

    # The end of a pass: every corked connection written, then every corked
    # WebSocket. Fan-out pacing: at most FANOUT_BURST sockets get a shared
    # (broadcast) frame per pass; the rest stay corked for the next pass, 1
    # ms later (see idle_wait_ms). Eight loops writing 50,000 one-packet
    # frames at once overran loopback's input queue (rcvq_maxlen 256):
    # 1,249 packets dropped per 50k broadcast, and the dropped sockets
    # waited out TCP's retransmission timer -- p99 35 s while the server
    # sat at 26% CPU.
    def uncork
      until @corked.empty?
        list = @corked
        @corked = @corked_spare # corks made while flushing go round again
        @corked_spare = list
        i = 0
        n = list.size
        while i < n
          c = list.at(i)
          c.corked = false
          flush(c) if !c.write_wait && live?(c)
          i += 1
        end
        list.clear
      end
      return unless RUSP_WEBSOCKETS && @n_ws > 0
      WsNative.rusp_ws_uncork(@ws, FANOUT_BURST)
      ws_reap
    end

    # Fans one broadcast out to this loop's subscribers, on the C side: the
    # frame is built once per distinct subscription identifier and shared by
    # every socket, and each socket gets one write for the whole pass.
    #: (String, String) -> void
    def cable_deliver(stream, payload)
      Rusp.live_deliver(stream, payload) if $rusp_live # streaming actions subscribed to it (rusp/controller/streaming)
      unless @routes.empty?
        list = @routes[stream]
        cable_route_queue(list, payload) unless list.nil?
      end
      sid = cable_sid(stream)
      return if sid <= 0
      ws = @ws
      n = payload.bytesize
      @work += WsNative.rusp_ws_deliver(ws, sid, payload, n)
      @worked = true
    end

    # Whether a broadcast to `stream` reaches anyone: a subscriber on this
    # loop, or another worker whose subscription filter has the stream's
    # bit (a filter may answer yes for a stream it does not hold, never no
    # for one it does).
    #: (String) -> bool
    def listened?(stream)
      return true if !@routes.empty? && @routes.key?(stream)
      sid = cable_sid(stream)
      return true if sid > 0 && WsNative.rusp_ws_stream_size(@ws, sid) > 0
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
      bit = Hub.bit(stream)
      return if CableNative.rusp_hub_targets(base, me, bit) == 0
      rec = Hub.record(stream, payload).force_encoding(Encoding::BINARY)
      j = 0
      n = @hub_out.size
      while j < n
        # (every worker's slot: a mask of them stopped at the 62nd)
        if CableNative.rusp_hub_wants(base, me, j, bit) == 1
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
        # one per producer slot: workers, the job runner, the master and
        # every app child (Rusp.supervise), whose broadcasts went unread
        CableNative.rusp_hub_nprod(base).times { @hub_in << HUB_NO_INPUT }
      end
      CableNative.rusp_hub_reset(base, me)
      CableNative.rusp_hub_resync(base, me, -1) # (what a predecessor in this slot left half written)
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
      @routes.each_key { |name| CableNative.rusp_hub_sub_stage(Hub.bit(name)) }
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
          # its producer started afresh: the partial record held is void
          @hub_in[p] = HUB_NO_INPUT if CableNative.rusp_hub_restarted(base, me, p) == 1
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
        rest = data.bytesize
        bad = Native::INTERPRETED ? Hub.head_rb(data, used, rest) : CableNative.rusp_hub_head(data, used, rest)
        # (a malformed head can never complete: keeping it grew without bound)
        @hub_in[p] = bad == -2 ? HUB_NO_INPUT : data.byteslice(used, rest - used).to_s
      elsif !pre.empty?
        @hub_in[p] = HUB_NO_INPUT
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
      # (each socket's backlog counted up to WS_BACKLOG_PER_SOCKET, and only
      # while it moved within WS_STALLED_MS: a stalled one is the write
      # timeout's to cut, not a reason to hold every writer)
      total = @n_ws > 0 ? WsNative.rusp_ws_backlog(@ws, WS_STALLED_MS, WS_BACKLOG_PER_SOCKET, @cfg.write_timeout_ms, 0) : 0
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
              uncork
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
      uncork
    end

    # ---- Elastic workers (see elastic.rb) ----------------------------------------

    # Watches this worker's inbox (descriptors other workers pass it).
    def el_join
      # Counted as available from the start (the board's heartbeat).
      ElasticNative.rusp_el_publish($rusp_el_base, $rusp_hub_slot, 0, el_ws_count, 0, @work)
      ElasticNative.rusp_el_set_accepting($rusp_el_base, $rusp_hub_slot, 1)
      ElasticNative.rusp_el_set_me($rusp_el_base, $rusp_hub_slot) # (the sender of its datagrams)
      # (its pass word: shared connections read it, and so does a worker
      # that passed it an upgrade, pass_release, sharing on or off)
      Native.rusp_wait_beat(ElasticNative.rusp_el_pass_addr($rusp_el_base, $rusp_hub_slot))
      Native.rusp_wait_hist(ElasticNative.rusp_el_ph_addr($rusp_el_base, $rusp_hub_slot)) if $rusp_db_grow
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

    # The WebSockets this worker holds as the board counts them: its own
    # and those passed to it that it has not read yet (descriptors in
    # flight; an upgrade's sender counted it at once). A worker that starts
    # with upgrades waiting in its inbox would otherwise publish 0 before
    # reading them, and get the next ones too.
    #: () -> Integer
    def el_ws_count
      @n_ws + ElasticNative.rusp_el_inflight_add($rusp_el_base, $rusp_hub_slot, 0)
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
      http = @conns.size - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
      ElasticNative.rusp_el_publish(base, me, ElasticNative.rusp_el_load(base, me), el_ws_count, http, @work)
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
      ElasticNative.rusp_el_set_parked($rusp_el_base, $rusp_hub_slot, @park_n)
      el_fd_room(now)
      http = @conns.size - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
      ElasticNative.rusp_el_publish($rusp_el_base, $rusp_hub_slot, load, el_ws_count, http, @work)
      # Busy again after a quiet tick: the master, which sleeps while every
      # worker's load is 0, looks at the board now -- the elastic
      # controller's target is read there (Supervisor#on_demand_tick). (A
      # loop that held its connections through the quiet spell was not in
      # an idle wait, so its accepts did not wake it.)
      SupervisionNative.rusp_sv_wake($rusp_sv_wake) if load > 0 && @el_load == 0 && $rusp_on_demand && $rusp_sv_wake >= 0
      @el_load = load
      el_gate_ok # (publishes this worker's count: the accept gate, Elastic.acceptors)
      el_log_counts(now) if @el_verbose && now >= @el_count_log && Elastic.leader == $rusp_hub_slot
      # The first live worker decides how many are active.
      @control.tick(now) if Elastic.leader == $rusp_hub_slot
      el_check(now)
    end

    # May this worker take the next connection? (Elastic gate: at most the
    # accepting workers' mean plus a little.) Also publishes its count.
    #: () -> bool
    def el_gate_ok
      conns = @conns.size + @n_ws - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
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
      Rusp.log("elastic: connections per worker #{parts.join(" ")}; shared slots in use #{ElasticNative.rusp_sh_used(base)}")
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
      listen(mine && !@el_gated && @fd_room >= 0) # (short of descriptors: no new connections, el_fd_room)
      # Alone on the listener, take the whole burst; shared, one per
      # wake-up so connections spread as they arrive.
      @accept_batch = acc.size == 1 ? 64 : 1
      http = @conns.size - (@hub ? 1 : 0) - (@inbox ? 1 : 0)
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
      if n < 2 || $rusp_el_static
        @el_shed = 0
        return
      end
      return if now < @el_quiet_until
      share = (total + n - 1) / n
      # Not for a few connections: with many workers and few connections
      # (24 workers, 64 connections: a share of 3) counts that wobble by
      # one or two moved busy connections back and forth, and each move
      # costs its next request a hand-off. Even out from 4 over the share,
      # and from 1/8 over it once shares are large (workers within about
      # 12% of each other).
      slack = share / 8
      slack = 4 if slack < 4
      # (requests that wait on a server database hold their worker for the
      # whole round trip: an uneven share is an idle worker beside a queue)
      slack = (share / 8 > 1 ? share / 8 : 1) if @db_share
      if http <= share + slack
        @el_shed = 0
        return
      end
      el_move(acc, http - share, share, now)
      # What el_move could not pass (busy: parked requests) goes between
      # two of its requests (el_pass_busy).
      left = @conns.size - (@hub ? 1 : 0) - (@inbox ? 1 : 0) - share
      @el_shed = $rusp_park_on && left > slack ? left - slack : 0
      @el_share = share
    end

    # A connection over this worker's share whose request has just been
    # answered, with the next ones it pipelined read but not processed
    # (`data`): it goes to the active worker holding the fewest, below the
    # share, with those bytes, which that worker processes as if it had
    # read them (el_receive). Under pipelined load a connection always has
    # a request parked on the database or waiting behind one, so el_move
    # never finds it idle: 64 connections accepted by the one worker that
    # ran when they came all stayed on it while the others idled (PostgreSQL
    # page, 16 requests pipelined: 525 req/s and p99 2.6 s against 4.4k and
    # 0.9 s with every worker accepting from the start). False when it
    # stays (its answer not all written, no worker with room, too many
    # bytes for one datagram).
    #: (Rusp::Connection, String) -> bool
    def el_pass_busy(c, data)
      return false if Native::INTERPRETED || c.kind != Connection::KIND_HTTP || c.sh_slot >= 0 || c.borrowed || data.bytesize > ELASTIC_PASS_MAX
      base = $rusp_el_base
      me = $rusp_hub_slot
      t = -1
      fewest = @el_share
      mask = @el_acc_mask
      j = 0
      while j < $rusp_el_workers && j < 62
        if j != me && (mask >> j) & 1 == 1
          h = ElasticNative.rusp_el_http(base, j)
          if h < fewest && ElasticNative.rusp_el_fd_room(base, j) > 0
            t = j
            fewest = h
          end
        end
        j += 1
      end
      if t < 0
        @el_shed = 0 # (every other worker at its share: until the next tick)
        return false
      end
      flush(c)
      return false unless live?(c) && c.out_off == 0 && c.out.empty? && !c.write_wait
      fd = c.fd
      return false if ElasticNative.rusp_el_fd_take(base, t, 1) < 1
      if ElasticNative.rusp_el_send_ws(base, t, fd, data, data.bytesize) != 1
        ElasticNative.rusp_el_fd_give(base, t, 1)
        return false
      end
      ElasticNative.rusp_el_inflight_add(base, t, 1)
      @conns.remove(fd)
      @by_fd[fd] = nil
      ElasticNative.rusp_el_add_http(base, t, 1)
      ElasticNative.rusp_el_add_http(base, me, -1)
      @passed_bytes[fd] = data
      pass_hold(fd, t, ElasticNative.rusp_el_now_ns, ElasticNative.rusp_el_last_seq, 2, 0)
      Rusp.log("elastic: worker #{me} passed a busy connection to worker #{t}") if @el_verbose
      @el_shed -= 1
      true
    end

    # The most bytes a hand-off datagram carries (RUSP_EL_WS_MAX).
    ELASTIC_PASS_MAX = 2000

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
        r = below - h
        fr = ElasticNative.rusp_el_fd_room(base, a) # (descriptors it can take: el_fd_room)
        r = fr if fr < r
        next if r <= 0
        targets << a
        room << r
      end
      return if targets.empty?
      i = 0
      t = 0
      while i < idle.size && t < targets.size
        # One datagram per target: as many as it has room for (<= 64).
        take = room[t]
        take = idle.size - i if take > idle.size - i
        take = 64 if take > 64
        # (the room taken first: no two senders promise the same descriptors)
        take = ElasticNative.rusp_el_fd_take(base, targets[t], take) if take > 0
        if take <= 0
          t += 1
          next
        end
        k = 0
        interp = Native::INTERPRETED # (its FFI passes no buffer: the descriptors go in C's array)
        while k < take
          if interp
            ElasticNative.rusp_el_fd_put(k, idle.at(i + k).fd)
          else
            @fdbuf.set_value(:s32, k * 4, idle.at(i + k).fd)
          end
          k += 1
        end
        sent = interp ? ElasticNative.rusp_el_send_fds_c(base, targets[t], take) : ElasticNative.rusp_el_send_fds(base, targets[t], @fdbuf, take)
        seq = ElasticNative.rusp_el_last_seq
        ElasticNative.rusp_el_fd_give(base, targets[t], take - sent) if sent < take
        ElasticNative.rusp_el_inflight_add(base, targets[t], sent) if sent > 0
        Rusp.log("elastic: worker #{me} passed #{sent} connection(s) to worker #{targets[t]}") if @el_verbose && sent > 0
        k = 0
        ns = sent > 0 ? ElasticNative.rusp_el_now_ns : 0
        while k < sent
          c = idle.at(i + k)
          @conns.remove(c.fd)
          @by_fd[c.fd] = nil
          pass_hold(c.fd, targets[t], ns, seq, 0, 0)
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
      @ws_handed = true
      if RUSP_WEBSOCKETS && @ws_fast && !$rusp_telemetry && ws_fast(c, len, @pass_ms)
        @ws_handed = false
        return
      end
      bytes = @rbuf.get_string(0, len)
      begin
        process(c, bytes)
      rescue => e
        Rusp.log_escape(e, "connection #{c.fd}")
        close(c)
      end
      @ws_handed = false
    end

    # An upgrade request read whole into the read buffer (r bytes), for an
    # app with no `connect` of its own: answered on the C side
    # (WsNative.rusp_ws_hs) -- no String, Request or connection object for
    # it, and the socket is the C side's at once. False leaves the bytes to
    # the general way (anything unusual, or a socket placed elsewhere).
    #: (Rusp::Connection, Integer, Integer) -> bool
    def ws_fast(c, r, now)
      rb = @rbuf
      return false if r < 18 || rb.get_value(:u32, 0) != 0x20544547 # "GET " (any other request: the general way)
      fd = c.fd
      ws = @ws
      mh = @cfg.max_header_bytes
      mf = HttpGuard::MAX_FIELDS
      if @el && !@ws_handed
        t = ws_target
        if t >= 0
          # Another worker's to answer: passed on as read, unparsed here.
          return false if WsNative.rusp_ws_hs(ws, fd, rb, r, now, mh, mf, 1) != 1
          return ws_hand_off_to(c, rb.get_string(0, r), t)
        end
      end
      return false if WsNative.rusp_ws_hs(ws, fd, rb, r, now, mh, mf, 0) != 1
      @work += 1
      @worked = true
      @conns.remove(fd)
      @by_fd[fd] = nil
      @n_ws += 1
      ElasticNative.rusp_el_add_ws($rusp_el_base, $rusp_hub_slot, 1) if @el && !@ws_handed # (a handed one its sender counted)
      el_full if @el && @n_ws == Elastic::WS_FULL
      WsNative.rusp_ws_flush_now(ws, fd)
      ws_reap
      true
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
      ws_hand_off_to(c, data, t)
    end

    # The upgrade request `data` and its socket go to worker t.
    #: (Rusp::Connection, String, Integer) -> bool
    def ws_hand_off_to(c, data, t)
      fd = c.fd
      len = data.bytesize
      return false if ElasticNative.rusp_el_fd_take($rusp_el_base, t, 1) < 1
      if ElasticNative.rusp_el_send_ws($rusp_el_base, t, fd, data, len) != 1
        ElasticNative.rusp_el_fd_give($rusp_el_base, t, 1)
        return false
      end
      ElasticNative.rusp_el_inflight_add($rusp_el_base, t, 1)
      c.out = Connection::NO_OUTPUT # (process lent it the loop's buffer)
      @conns.remove(fd)
      @by_fd[fd] = nil
      # Counted at once (the target publishes its own count at its next
      # tick), so the next upgrades see where this one went.
      ElasticNative.rusp_el_add_ws($rusp_el_base, t, 1)
      pass_hold(fd, t, ElasticNative.rusp_el_now_ns, ElasticNative.rusp_el_last_seq, 1, ElasticNative.rusp_sh_pass($rusp_el_base, t))
      # A slot not running yet: the master forks it now, not at its next look.
      SupervisionNative.rusp_sv_wake($rusp_sv_wake) if $rusp_sv_wake >= 0 && Elastic.starting?(t)
      true
    end

    # A descriptor just passed to worker t in datagram seq: out of this
    # loop's poller now, closed once t has it. Closing it at once, while it
    # was still in flight, sometimes reset the connection (a client saw its
    # welcome, then ECONNRESET: 2-3 of 12,000 upgrades handed over); the
    # reference held here until then keeps the socket alive.
    #: (Integer, Integer, Integer, Integer, Integer, Integer) -> void
    def pass_hold(fd, t, ns, seq, kind, mark)
      Native.rusp_watch(@pfd, fd, 4)
      @passed_fd << fd
      @passed_to << t
      @passed_ns << ns
      @passed_seq << seq
      @passed_kind << kind
      @passed_mark << mark
    end

    # Closes the passed descriptors their worker took (it settled their
    # datagram on the board), oldest first. One it has not taken within
    # PASS_RECLAIM_NS -- short of descriptors, stopped, starved -- is taken
    # back (rusp_el_reclaim: it will drop the datagram unread when it reads
    # it): a connection is served here again, an upgrade is refused with a
    # 503 and closed. A client is answered either way; none waits on a
    # datagram nobody reads. All of them closed when `all` (the loop ends).
    # Looked at after every pass (a closed connection's FIN waits for the
    # last copy to close), and from the tick.
    #: (bool, bool) -> void
    def pass_release(all, poke)
      fds = @passed_fd
      n = fds.size
      i = @passed_head
      if i < n
        base = $rusp_el_base
        me = $rusp_hub_slot
        now = ElasticNative.rusp_el_now_ns
        back = 0
        while i < n
          fd = fds[i]
          t = @passed_to[i]
          seq = @passed_seq[i]
          if all || seq == 0
            @passed_bytes.delete(fd) unless @passed_bytes.empty?
            Native.rusp_close(fd)
          elsif t < 64 && seq <= @reclaimed[t]
            pass_take_back(fd, t, @passed_kind[i])
            back += 1
          elsif ElasticNative.rusp_el_resolved(base, t, me, seq) == 1
            @passed_bytes.delete(fd) unless @passed_bytes.empty?
            Native.rusp_close(fd)
          elsif now - @passed_ns[i] < PASS_RECLAIM_NS
            break
          elsif @passed_kind[i] == 1 && now - @passed_ns[i] < PASS_START_NS && ElasticNative.rusp_sh_pass(base, t) == @passed_mark[i]
            # An upgrade whose worker's loop has not turned since it was
            # sent: starting (a slot forked for it, ws_target, boots first)
            # or waiting for a core. It reads its inbox at its next pass;
            # taken back, the client would get a 503.
            break
          elsif ElasticNative.rusp_el_reclaim(base, t, me, seq) == 1
            @reclaimed[t] = seq if t < 64
            pass_take_back(fd, t, @passed_kind[i])
            back += 1
          else
            @passed_bytes.delete(fd) unless @passed_bytes.empty?
            Native.rusp_close(fd) # (it took it in the meantime)
          end
          i += 1
        end
        Logging.write(Logging::WARN, "elastic: worker #{me} took back #{back} connection(s) another worker had not taken within #{PASS_RECLAIM_NS / 1_000_000} ms") if back > 0
      end
      if i >= n
        fds.clear
        @passed_to.clear
        @passed_ns.clear
        @passed_seq.clear
        @passed_kind.clear
        @passed_mark.clear
        i = 0
      elsif i >= 1024 && i * 2 >= n
        # (the closed ones dropped, so the lists stay short under a steady flow)
        to = @passed_to
        nss = @passed_ns
        sq = @passed_seq
        kd = @passed_kind
        mk = @passed_mark
        j = 0
        while i < n
          fds[j] = fds[i]
          to[j] = to[i]
          nss[j] = nss[i]
          sq[j] = sq[i]
          kd[j] = kd[i]
          mk[j] = mk[i]
          i += 1
          j += 1
        end
        while fds.size > j
          fds.pop
          to.pop
          nss.pop
          sq.pop
          kd.pop
          mk.pop
        end
        i = 0
      end
      @passed_head = i
    end

    # A passed descriptor taken back (pass_release): a keep-alive
    # connection is this loop's again (one handed on busy, el_pass_busy,
    # with its pipelined requests processed here); an upgrade, whose
    # request went with it, is refused (503) and closed.
    #: (Integer, Integer, Integer) -> void
    def pass_take_back(fd, t, kind)
      base = $rusp_el_base
      if kind == 1
        Native.rusp_write(fd, PASS_REFUSED, 0, PASS_REFUSED.bytesize)
        Native.rusp_close(fd)
        ElasticNative.rusp_el_add_ws(base, t, -1)
        ElasticNative.rusp_el_inflight_add(base, t, -1)
        return
      end
      c = Connection.new(fd, Native.rusp_now_ms)
      track(c)
      ElasticNative.rusp_el_inflight_add(base, t, -1) # (it never took it)
      if Native.rusp_watch(@pfd, fd, 0) < 0
        @passed_bytes.delete(fd) if kind == 2
        close(c)
        return
      end
      ElasticNative.rusp_el_add_http(base, t, -1)
      ElasticNative.rusp_el_add_http(base, $rusp_hub_slot, 1)
      return unless kind == 2
      # (the requests it had pipelined, processed here after all)
      data = @passed_bytes.delete(fd)
      process(c, data) unless data.nil? || data.empty?
    end

    PASS_RECLAIM_NS = 200_000_000
    # An upgrade passed to a worker whose loop has not turned since (one
    # starting -- a slot forked for the upgrade, ws_target -- or one
    # waiting for a core on a loaded machine) waits this long instead.
    PASS_START_NS = 3_000_000_000
    PASS_REFUSED = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".freeze

    # The worker for the next WebSocket: the one of the first
    # Elastic.ws_workers holding the fewest (not full), -1 to keep it here.
    # A worker among them keeps it while it holds at most the fewest plus
    # a little: when those workers accept in turn -- the elastic gate
    # evens out their accepts once a few thousand connections are open --
    # sockets stay where they arrive, and a pass (two descriptor syscalls
    # in each process and a wake-up of the other, ~125k instructions per
    # socket) is paid only to even them out.
    #
    # With on-demand workers (the default pool) the others are often not
    # running when a burst of upgrades comes: they retire after a quiet
    # spell and fork again on traffic. Their slots count too: an upgrade
    # handed to one waits in its inbox, which starts it (the master forks a
    # slot whose inbox holds something), and it answers the handshake
    # first thing. Only running workers counted, every socket of a burst
    # shorter than a fork -- 64 clients, 1,000, the first thousands of
    # 10,000 -- stayed on the worker that accepted it, for good (sockets
    # never move), and the echo ran on one core.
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
        if j != me && (Elastic.available?(base, j) || Elastic.startable?(base, j)) && ElasticNative.rusp_el_fd_room(base, j) > 0
          n = ElasticNative.rusp_el_ws(base, j)
          if n < Elastic::WS_FULL && (best < 0 || n < fewest)
            best = j
            fewest = n
          end
        end
        j += 1
      end
      return -1 if best < 0
      # (the accept gate keeps each accepting worker within max(4, mean/32)
      # of their mean: within twice that of the fewest, a socket stays where
      # it was accepted)
      slack = fewest / 16
      slack = 8 if slack < 8
      return -1 if me < k && @n_ws <= fewest + slack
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
      interp = Native::INTERPRETED # (its FFI passes no buffer: the descriptors come from C's array)
      while rounds < 64
        # Short of descriptors: what was passed waits in the inbox (its
        # senders hold their copies until this worker has read it) instead of
        # being dropped by the kernel for want of room.
        # (counted, not estimated, near the limit: what this loop accepted
        # since its tick took descriptors too)
        if el_fd_headroom < FD_MARGIN
          el_inbox_pause
          break
        end
        n = interp ? ElasticNative.rusp_el_recv_fds_c(ib.fd, 64) : ElasticNative.rusp_el_recv_fds(ib.fd, @fdbuf, 64)
        el_fd_lost if n < 0 && ElasticNative.rusp_el_lost > 0
        if n == 0
          # Empty: whatever was passed before this look has arrived; the
          # senders may close their copies (pass_release).
          ElasticNative.rusp_el_drained($rusp_el_base, $rusp_hub_slot)
          break
        end
        rounds += 1
        if n < 0
          d = ElasticNative.rusp_el_dropped
          Rusp.log("elastic: worker #{$rusp_hub_slot} dropped #{d} datagram(s) unread: their sender took the connections back") if d > 0
          next
        end
        el_fd_lost if ElasticNative.rusp_el_lost > 0
        ElasticNative.rusp_el_inflight_add($rusp_el_base, $rusp_hub_slot, -n)
        if ElasticNative.rusp_el_shared_len > 0
          sh_received(n)
          next
        end
        k = 0
        while k < n
          fd = interp ? ElasticNative.rusp_el_fd_at(k) : @fdbuf.get_value(:s32, k * 4)
          k += 1
          if @conns.size + @n_ws >= @cfg.max_connections
            # (the room this worker publishes keeps senders below this)
            Logging.write(Logging::WARN, "elastic: worker #{$rusp_hub_slot} closed a passed connection: at RUSP_MAX_CONNECTIONS (#{@cfg.max_connections})")
            Native.rusp_close(fd)
            next
          end
          c = Connection.new(fd, now)
          track(c)
          if Native.rusp_watch(@pfd, fd, 0) < 0 # (see accept_all)
            close(c)
            next
          end
          ws_received(c) if n == 1 && !interp && ElasticNative.rusp_el_ws_len > 0 # (no hand-offs interpreted: ws_hand_off)
          @el_quiet_until = now + 300
        end
      end
      # Handed connections by a worker over its share: the accepting set may
      # have grown (Elastic::SPREAD_AT) since this loop's last look; take
      # the listener now rather than at the next tick.
      el_check(now) if rounds > 0 && @accepting
    end

    # This worker's descriptor room, ten times a second: the descriptors it
    # can still open less FD_MARGIN, and no more than RUSP_MAX_CONNECTIONS
    # leaves, published for the workers that pass it connections (el_move,
    # ws_target, sh_share). Far from the limit an estimate does (its
    # connections, WebSockets and duplicates plus FD_BASE); near it the
    # process's descriptors are counted. An inbox paused for want of room
    # is read again once there is room.
    #: (Integer) -> void
    def el_fd_room(now)
      @fd_limit = ElasticNative.rusp_fd_limit # (one getrlimit: the limit may be lowered while it runs)
      # What it can promise: its free descriptors less two datagrams' worth
      # (one kept for a receive, one for what it accepts until the next
      # tick) and less what is on its way to it already.
      room = el_fd_headroom - 2 * FD_MARGIN - ElasticNative.rusp_el_inflight_add($rusp_el_base, $rusp_hub_slot, 0)
      cap = @cfg.max_connections - @conns.size - @n_ws
      room = cap if cap < room
      short = room < 0
      was = @fd_room < 0
      @fd_room = room
      ElasticNative.rusp_el_set_room($rusp_el_base, $rusp_hub_slot, room < 0 ? 0 : room)
      el_check(now) if short != was && @accepting # (takes the listener off, or back)
      return unless @inbox_paused && room >= 0
      @inbox_paused = false
      ib = @inbox
      return if ib.nil?
      Native.rusp_watch(@pfd, ib.fd, 6)
      Logging.write(Logging::WARN, "elastic: worker #{$rusp_hub_slot} has descriptors again; reading its inbox")
      el_receive(now)
    end

    # Descriptors this process can still open: estimated far from the
    # limit (its connections, WebSockets and duplicates plus FD_BASE),
    # counted near it.
    #: () -> Integer
    def el_fd_headroom
      @fd_limit = ElasticNative.rusp_fd_limit if @fd_limit == 0
      est = @conns.size + @n_ws + @dup_n + FD_BASE
      return @fd_limit - est if est + 4 * FD_MARGIN < @fd_limit
      open = ElasticNative.rusp_fd_open
      open >= 0 ? @fd_limit - open : @fd_limit - est
    end

    # Within FD_MARGIN descriptors of the limit (or at
    # RUSP_MAX_CONNECTIONS): the inbox is not read until there is room.
    def el_inbox_pause
      return if @inbox_paused
      ib = @inbox
      return if ib.nil?
      @inbox_paused = true
      Native.rusp_watch(@pfd, ib.fd, 5)
      Logging.write(Logging::WARN, "elastic: worker #{$rusp_hub_slot} is within #{FD_MARGIN} descriptors of its limit " \
                                   "(RLIMIT_NOFILE #{@fd_limit}) or at RUSP_MAX_CONNECTIONS: connections passed to it wait in its inbox")
    end

    # The kernel could not hand over every descriptor of a datagram (out
    # of descriptors, or a truncated control message): said, never silent.
    def el_fd_lost
      Logging.write(Logging::ERROR, "elastic: worker #{$rusp_hub_slot} lost descriptors passed to it: out of descriptors " \
                                    "(RLIMIT_NOFILE #{@fd_limit}); those connections are closed")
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
    #   still there a millisecond later (it has not run in between) or it
    #   is starved (Elastic::STARVED of its last tick: the second look would
    #   cost the looking loop one more wait for a core). The loop then asks
    #   its standby poller which duplicates are readable and serves those
    #   of held-up owners whose slot is idle as its own until they are idle
    #   again, taking each just before it serves it (one not reached yet
    #   when this loop loses its core in turn stays free for the others);
    #   the owner keeps the connection.
    # * An owner that finds its connection held by another pauses reads on
    #   it until it is idle. Closing a shared connection shuts it down (the
    #   peer sees the close at once; the duplicates are stale) and frees the
    #   slot; the other holders close their duplicates at their next tick.
    #   Handing one to another worker (Elastic) frees its slot first.
    # * A worker that dies holding one (mid-request) or owning an idle one:
    #   the first worker to notice shuts it down, as the kernel did when
    #   the dead worker was its only holder. A holder counts as dead by its
    #   live bit alone (the board's process ids are written after the
    #   compare-and-swap that takes a slot, so one could be the previous
    #   holder's for an instant); its successor, at its start, hands the
    #   slots it finds held in its name to the others to shut down.
    #
    # WebSockets, the hub and the inbox are never shared (an upgrade takes
    # its connection out of sharing first, sh_detach), nor are more than
    # SH_PER connections of one worker (thousands of connections keep every
    # loop busy anyway). Connections are shared only while the sharing
    # worker waits for a core (SH_RUN_MIN of its last tick), or for
    # SH_LONG_MS after one of its passes took SH_LONG_US or more (one long
    # request: a CPU-bound handler holds up the requests of every other
    # connection of its loop); for that long the others also count it as
    # held up after a millisecond inside one pass, as in
    # RUSP_SHARED_CONNECTIONS=eager (its slow word on the board), and look
    # at it every millisecond. On a quiet machine with short requests
    # nothing of this runs. RUSP_SHARED_CONNECTIONS=1 shares always, =0
    # never.

    # This worker's pass word on the board, its pid, and its standby poller.
    def sh_join
      return unless @sh
      base = $rusp_el_base
      me = $rusp_hub_slot
      @sh_pid = Native.rusp_getpid
      ElasticNative.rusp_el_set_pid(base, me, @sh_pid)
      Native.rusp_wait_beat(ElasticNative.rusp_el_pass_addr(base, me))
      ElasticNative.rusp_sh_config(SH_STUCK_US, SH_IDLE_US, SHARE_ALWAYS ? 0 : SH_RUN_MIN, Elastic::STARVED, SH_SILENT_MS * 1000, SH_LOAD_MIN,
                                   SH_LOOK_US, SH_DUPS_MAX)
      ElasticNative.rusp_sh_set_busy(SHARE_EAGER ? SH_BUSY_US : 0)
      # What a predecessor in this place left: its idle slots freed, its
      # holds handed to the workers that can shut them down.
      ElasticNative.rusp_sh_reclaim(base, me, @sh_pid, Elastic.alive_mask)
    end

    # How long the loop may wait for events while it shares connections:
    # with work this second, SH_WAIT_MS at most (a held-up worker is seen
    # that soon even with no traffic here, and its own pass word says it
    # runs: rusp_sh_stuck); a millisecond while it waits for a connection
    # another worker holds, or for a held-up worker to show it has not run.
    #: (Integer) -> Integer
    def sh_wait_ms(t)
      # (eager, or with a slow worker among the others (SH_LONG_US), with
      # work this second: a millisecond, so a loop with nothing of its own to
      # do looks at the others as often as one may be held up)
      w = !@lent.empty? || ElasticNative.rusp_sh_soon == 1 || ((SHARE_EAGER || ElasticNative.rusp_sh_slow == 1) && @dup_n > 0 && @worked) ? 1 : (@worked ? SH_WAIT_MS : t)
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
    # a core (the kernel's runnable time, SH_RUN_MIN of the last tick), or
    # has SH_PARKED requests or more parked on its database connection
    # (the others then serve its ready ones on theirs: rusp_sh_stuck), or
    # its requests wait on a server database in place (Rusp.db_blocks?: a
    # worker inside a query has the others serve its ready ones), or for
    # SH_LONG_MS after a pass of SH_LONG_US or more (sweep_slice): on a
    # quiet machine with short requests, nothing parked and no database
    # waits nothing is shared.
    #: () -> bool
    def sh_sharing?
      @sh && @accepting && @el_mine && @el_acc_n > 1 && @sh_n < SH_PER && (SHARE_ALWAYS || @db_share || @sh_long || @el_run >= SH_RUN_MIN || @park_n >= SH_PARKED)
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
        fd = out.get_value(:s32, i * 12)
        # (each taken only now: one this loop has not reached when it loses
        # its core stays free for its owner or another worker)
        if ElasticNative.rusp_sh_borrow($rusp_el_base, fd, $rusp_hub_slot, @sh_pid) == 1
          sh_borrow(fd, out.get_value(:s32, i * 12 + 4), out.get_value(:s32, i * 12 + 8), now)
        end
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
        Rusp.log_escape(e, "connection #{fd}")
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
        # (not to a peer without the descriptors for them: el_fd_room)
        peers.each do |p|
          got = ElasticNative.rusp_el_fd_take(base, p, tmp.size)
          sent = got == tmp.size ? ElasticNative.rusp_el_send_shared(base, p, @shbuf, tmp.size) : 0
          ElasticNative.rusp_el_fd_give(base, p, got - sent) if sent < got
          ElasticNative.rusp_el_inflight_add(base, p, sent) if sent > 0
        end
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

    # A shared connection becomes this worker's WebSocket (upgrade): out of
    # sharing for good. Its slot is freed, so the other holders drop their
    # duplicates (and an owner whose connection a borrower upgraded closes
    # its own descriptor the next time it looks, sh_lost); a borrowed one
    # stops being a duplicate here and is watched by this loop's poller.
    #: (Rusp::Connection) -> void
    def sh_detach(c)
      base = $rusp_el_base
      if ElasticNative.rusp_sh_take(base, c.sh_slot, c.sh_gen, $rusp_hub_slot, @sh_pid) == 1
        ElasticNative.rusp_sh_free(base, c.sh_slot, c.sh_gen, $rusp_hub_slot)
      end
      if c.borrowed
        @dup_n = ElasticNative.rusp_sh_keep(c.fd)
        Native.rusp_watch(@pfd, c.fd, 0) unless c.sh_watch
        c.borrowed = false
      else
        @sh_n -= 1
      end
      c.sh_slot = -1
      c.lent = false
      return unless c.sh_paused
      c.sh_paused = false
      Native.rusp_watch(@pfd, c.fd, 6)
    end

    # Every duplicate closed (this worker stops serving other workers'
    # connections: draining, retiring, a restarted loop).
    def sh_drop_dups
      @dup_n = ElasticNative.rusp_sh_drop_all if @dup_n > 0
    end

    # The HTTP/1.1 -> WebSocket handshake (RFC 6455 4.2), then the
    # connection's own `connect` (authentication). From then on the socket
    # is the C side's (WsNative.rusp_ws_open): its Connection is dropped,
    # and the 101 -- with whatever was answered before it on the connection
    # -- becomes its first output.
    #: (Rusp::Connection, Rusp::Request, String) -> bool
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
      fd = c.fd
      conn = @cc_shared || Rusp.cable_connection_build
      conn.rusp_setup(fd, req, self)
      @n_ws += 1
      # (on the board at once, not at the next tick: the next upgrades'
      # placement reads it; a handed one its sender counted)
      ElasticNative.rusp_el_add_ws($rusp_el_base, $rusp_hub_slot, 1) if @el && !@ws_handed
      el_full if @el && @n_ws == Elastic::WS_FULL
      Telemetry.cable(1, req.path) if $rusp_telemetry # telemetry hook
      RequestLog.cable(1, req.path, "") if $rusp_rlog
      closing = 0
      begin
        conn.connect
        out << WS_WELCOME
      rescue UnauthorizedConnection
        out << WS_UNAUTHORIZED
        out << WS_CLOSE_NORMAL
        closing = 1
      end
      conn.rusp_connected
      sh_detach(c) if c.sh_slot >= 0
      @conns.remove(fd)
      @by_fd[fd] = nil
      cc = @cc_by_fd
      head = conn.rusp_head
      shared = closing == 0 && head && conn.rusp_stateless? && conn.rusp_pristine?
      if shared
        # Nothing of its own: the C side keeps the socket's head (below),
        # the object serves the next.
        @cc_shared = conn
      else
        cc << nil while cc.size <= fd
        cc[fd] = conn
        @cc_shared = nil if conn.equal?(@cc_shared)
      end
      off = c.out_off
      bytes = off == 0 ? out : out.byteslice(off, out.bytesize - off).to_s
      n = bytes.bytesize
      ws = @ws
      now = @pass_ms
      if WsNative.rusp_ws_open(ws, fd, now, bytes, n, closing) < 0
        # (no memory for it: closed, as a connection that failed)
        cc[fd] = nil if fd < cc.size
        @n_ws -= 1
        ElasticNative.rusp_el_add_ws($rusp_el_base, $rusp_hub_slot, -1) if @el
        Native.rusp_close(fd)
      elsif shared && head
        WsNative.rusp_ws_head_set(ws, fd, head, head.bytesize)
      end
      c.out = Connection::NO_OUTPUT
      c.out_off = 0
      true
    end

    # An event on a descriptor that has no Connection: a WebSocket's (or
    # one just closed).
    #: (Integer, Integer) -> void
    def ws_event(fd, kind)
      ws = @ws
      return if WsNative.rusp_ws_has(ws, fd) != 1
      WsNative.rusp_ws_writable(ws, fd) if (kind & 2) != 0
      if (kind & 5) != 0 && WsNative.rusp_ws_has(ws, fd) == 1
        before_read
        if Native::INTERPRETED
          got = Native.rusp_read_bin(fd, READ_SIZE)
          r = Native.rusp_read_res
        else
          got = NO_BYTES
          r = Native.rusp_read(fd, @rbuf, READ_SIZE)
        end
        if r == 0 || r < -1
          WsNative.rusp_ws_kill(ws, fd)
        elsif r > 0
          # (a WebSocket's messages are this second's work too: a worker
          # that served only them did not stop the moment its last socket
          # closed, as one quiet all along does)
          @worked = true
          if Native::INTERPRETED
            ws_input_s(fd, got)
          else
            ws_input(fd, r)
          end
          # Its own replies leave now, at the end of the message handler:
          # the client can send its next message while this pass reads the
          # other sockets (the same one write either way). What went to
          # other sockets (broadcasts) stays corked for the pass.
          WsNative.rusp_ws_flush_now(ws, fd)
        end
      end
      ws_reap
    end

    # r bytes read from WebSocket fd into the read buffer: frames are parsed
    # and unmasked where they lie (WsNative.rusp_ws_next; control frames are
    # answered there), and each message goes to the channels in place.
    #: (Integer, Integer) -> void
    def ws_input(fd, r)
      ws = @ws
      rb = @rbuf
      mb = @wbuf
      cap = mb.size
      now = @pass_ms
      return if WsNative.rusp_ws_begin(ws, fd, rb, r, mb, cap, now) < 0
      while true
        k = WsNative.rusp_ws_next(ws)
        break if k <= 0
        n = WsNative.rusp_ws_mlen(ws)
        if k == 1
          ws_message(fd, rb, WsNative.rusp_ws_moff(ws), n)
        elsif k == 2
          ws_message(fd, mb, WsNative.rusp_ws_moff(ws), n)
        else
          # (a message from fragments, or one larger than the buffers)
          big = IO::Buffer.new(n > 0 ? n : 1)
          WsNative.rusp_ws_take(ws, big)
          ws_message(fd, big, 0, n)
        end
      end
      WsNative.rusp_ws_end(ws)
    end

    # The same for bytes in a String (an interpreter's reads, frames
    # pipelined behind the handshake).
    #: (Integer, String) -> void
    def ws_input_s(fd, s)
      ws = @ws
      n0 = s.bytesize
      now = @pass_ms
      return if WsNative.rusp_ws_begin_s(ws, fd, s, n0, now) < 0
      while true
        k = WsNative.rusp_ws_next(ws)
        break if k <= 0
        m = WsNative.rusp_ws_take_bin(ws)
        n = m.bytesize
        b = IO::Buffer.new(n > 0 ? n : 1)
        b.set_string(m, 0)
        ws_message(fd, b, 0, n)
      end
      WsNative.rusp_ws_end(ws)
    end

    # One complete text/binary message in b[p, p + n). The common
    # "message" command goes through the scanner straight to the action;
    # anything else through JSON (cable_message).
    #: (Integer, IO::Buffer, Integer, Integer) -> void
    def ws_message(fd, b, p, n)
      @work += 1
      conn = ws_conn(fd)
      return if conn.nil?
      sc = @scanner
      if sc.message(b, p, p + n)
        r = ws_sub_of(fd, b)
        if r >= 0
          ch = cable_channel(conn, r)
          if ch
            cable_run(ch, b)
            cable_settle(fd, r, ch)
          end
          return
        end
      end
      # A subscribe with an identifier subscribed with already on this
      # loop (every client of a channel after the first): found by its
      # bytes on the C side, no JSON parse, no String.
      if Native::INTERPRETED
        if sc.subscribe?(b, p, p + n)
          id = @idents_raw[b.get_string(sc.id_off, sc.id_len)]
          if id
            cable_subscribe_command(fd, conn, id.name)
            return
          end
        end
      else
        cid = WsNative.rusp_ws_known_sub(@ws, b, p, p + n)
        if cid > 0
          ids = @idents_by_cid
          id = cid < ids.size ? ids[cid] : nil
          if id
            cable_subscribe_id(fd, conn, id.name, id)
            return
          end
        end
      end
      cable_message(fd, conn, b.get_string(p, n))
    end

    # A scanned "message" command runs its action: on a view of the data
    # when the action takes one (Channel#rusp_perform_view), else on the
    # Hash built from it.
    #: (Rusp::Channel, IO::Buffer) -> void
    def cable_run(ch, b)
      sc = @scanner
      action = sc.action
      Telemetry.message_start(ch, action) if $rusp_telemetry # telemetry hook: message trace
      RequestLog.cable(9, action, ch.class.name.to_s) if $rusp_rlog
      unless Native::INTERPRETED
        v = @cd_view
        v.rusp_view(b, sc.tok, @ws)
        done = ch.rusp_run_view(action, v)
        v.rusp_end
        if done
          Telemetry.message_stop(ch, action) if $rusp_telemetry # telemetry hook
          return
        end
      end
      ch.rusp_perform(action, sc.table(b))
      Telemetry.message_stop(ch, action) if $rusp_telemetry # telemetry hook
    rescue => e
      @cd_view.rusp_end
      Rusp.log_error(e, "#{ch.class.name}##{sc.action}")
      Telemetry.message_stop(ch, sc.action) if $rusp_telemetry # telemetry hook (failed: the trace is kept)
    end

    # The subscription of fd the scanned message names, compared as the
    # client escaped its identifier: (object index << 32) | identifier id,
    # or -1.
    #: (Integer, IO::Buffer) -> Integer
    def ws_sub_of(fd, b)
      ws = @ws
      off = @scanner.id_off
      len = @scanner.id_len
      if Native::INTERPRETED
        s = b.get_string(off, len)
        return WsNative.rusp_ws_sub_raw_s(ws, fd, s, len)
      end
      WsNative.rusp_ws_sub_raw(ws, fd, b, off, len)
    end

    # The connection object of socket fd: its own, or (one that holds
    # nothing of its own) the loop's shared one, pointed at it.
    #: (Integer) -> Rusp::CableConnection?
    def ws_conn(fd)
      cc = @cc_by_fd
      c = fd < cc.size ? cc[fd] : nil
      return c if c
      s = @cc_shared
      if s.nil?
        s = Rusp.cable_connection_build
        @cc_shared = s
      end
      s.rusp_bind(fd, self)
      s
    end

    # Socket fd keeps its connection object from now on (a channel object
    # of its own may hold it).
    #: (Integer) -> void
    def cable_keep_conn(fd)
      cc = @cc_by_fd
      return if fd < cc.size && cc[fd]
      s = @cc_shared
      return if s.nil? || s.fd != fd
      s.rusp_head # (its own copy from now on)
      @cc_shared = nil
      cc << nil while cc.size <= fd
      cc[fd] = s
    end

    # The channel object of a subscription (r: object index << 32 |
    # identifier id): its own, or the one its identifier's subscriptions
    # share, pointed at this connection.
    #: (Rusp::CableConnection, Integer) -> Rusp::Channel?
    def cable_channel(conn, r)
      obj = r >> 32
      objs = @ch_objs
      return obj < objs.size ? objs[obj] : nil if obj > 0
      cid = r & 0xffffffff
      ids = @idents_by_cid
      id = cid < ids.size ? ids[cid] : nil
      return nil if id.nil?
      ch = id.shared
      if ch.nil?
        ch = Rusp.channel_build(id.channel)
        return nil if ch.nil?
        id.shared = ch
      end
      ch.rusp_setup(conn, id)
      ch
    end

    # After a shared channel object ran for socket fd: state it took for
    # this subscription (presence entries) makes it the subscription's own.
    #: (Integer, Integer, Rusp::Channel) -> void
    def cable_settle(fd, r, ch)
      return if (r >> 32) > 0 || !ch.rusp_held?
      id = ch.rusp_ident
      id.shared = nil if id.shared.equal?(ch)
      obj = cable_obj_add(ch)
      WsNative.rusp_ws_sub_set_obj(@ws, fd, id.cid, obj)
      cable_keep_conn(fd)
    end

    # Keeps a subscription's channel object; answers the index the C side
    # stores with the subscription.
    #: (Rusp::Channel) -> Integer
    def cable_obj_add(ch)
      objs = @ch_objs
      free = @ch_free
      if free.empty?
        i = objs.size
        objs << ch
        return i
      end
      i = free.pop.to_i
      objs[i] = ch
      i
    end

    #: (Integer) -> void
    def cable_obj_free(i)
      return if i <= 0 || i >= @ch_objs.size
      @ch_objs[i] = nil
      @ch_free << i
    end

    #: (Rusp::Channel, String, Hash[String, untyped]) -> void
    def cable_perform(ch, action, data)
      Telemetry.message_start(ch, action) if $rusp_telemetry # telemetry hook: message trace
      RequestLog.cable(9, action, ch.class.name.to_s) if $rusp_rlog
      ch.rusp_perform(action, data)
      Telemetry.message_stop(ch, action) if $rusp_telemetry # telemetry hook
    rescue => e
      Rusp.log_error(e, "#{ch.class.name}##{action}")
      Telemetry.message_stop(ch, action) if $rusp_telemetry # telemetry hook (failed: the trace is kept)
    end

    # A close frame with `code`, and nothing read or written after it.
    #: (Integer, Integer) -> void
    def ws_fail(fd, code)
      ws = @ws
      s = ((code >> 8) & 255).chr + (code & 255).chr
      n = 2
      WsNative.rusp_ws_send_frame(ws, fd, 8, s, n)
      WsNative.rusp_ws_close_after(ws, fd)
    end

    # Frame bytes for socket fd (copied).
    #: (Integer, String) -> void
    def ws_send_raw(fd, bytes)
      ws = @ws
      n = bytes.bytesize
      WsNative.rusp_ws_send_raw(ws, fd, bytes, n)
    end

    # The cable command protocol: subscribe / unsubscribe / message.
    #: (Integer, Rusp::CableConnection, String) -> void
    def cable_message(fd, conn, text)
      text.force_encoding(Encoding::UTF_8)
      unless text.valid_encoding?
        ws_fail(fd, 1007) # RFC 6455 8.1: text must be UTF-8
        return
      end
      msg = begin
        JSON.parse_untrusted(text)
      rescue JSON::ParserError
        nil
      end
      if msg.is_a?(Array)
        cable_live_message(fd, conn, msg)
        return
      end
      return unless msg.is_a?(Hash)
      cmd = msg["command"].to_s
      ident = msg["identifier"].to_s
      if cmd == "subscribe"
        cable_subscribe_command(fd, conn, ident)
        return
      end
      id = @idents[ident]
      return if id.nil?
      obj = WsNative.rusp_ws_sub_find(@ws, fd, id.cid)
      return if obj < 0
      r = (obj << 32) | id.cid
      ch = cable_channel(conn, r)
      if cmd == "unsubscribe"
        cable_drop(fd, ch, obj, id)
      elsif cmd == "message"
        return if ch.nil?
        data = begin
          JSON.parse_untrusted(msg["data"].to_s)
        rescue JSON::ParserError
          nil
        end
        return unless data.is_a?(Hash)
        cable_perform(ch, data["action"].to_s, data)
        cable_settle(fd, r, ch)
      end
    end

    # A live view's message in its short form, [n, data]: the data object
    # of a "message" command for the subscription with identifier
    # {"channel":"Live","n":n} (rusp.js sends its live events this way; the
    # envelope would be most of a click's bytes).
    #: (Integer, Rusp::CableConnection, Array[untyped]) -> void
    def cable_live_message(fd, conn, msg)
      return unless msg.size == 2 && msg[0].is_a?(Integer)
      data = msg[1]
      return unless data.is_a?(Hash)
      id = @idents["{\"channel\":\"Live\",\"n\":" + msg[0].to_s + "}"]
      return if id.nil?
      obj = WsNative.rusp_ws_sub_find(@ws, fd, id.cid)
      return if obj < 0
      r = (obj << 32) | id.cid
      ch = cable_channel(conn, r)
      return if ch.nil?
      cable_perform(ch, data["action"].to_s, data)
      cable_settle(fd, r, ch)
    end

    #: (Integer, Rusp::CableConnection, String) -> void
    def cable_subscribe_command(fd, conn, ident)
      cable_subscribe_id(fd, conn, ident, @idents[ident])
    end

    # A subscribe with identifier `ident`, interned on this loop as `known`
    # (nil: not yet).
    #: (Integer, Rusp::CableConnection, String, Rusp::CableIdent?) -> void
    def cable_subscribe_id(fd, conn, ident, known)
      ws = @ws
      return if known && WsNative.rusp_ws_sub_find(ws, fd, known.cid) >= 0
      # Each subscription is a channel object and stream entries: a client
      # sending endless distinct identifiers would grow memory without bound.
      if WsNative.rusp_ws_sub_count(ws, fd) >= WS_MAX_SUBSCRIPTIONS || ident.bytesize > 4096
        ws_send_raw(fd, WS.frame(1, "{\"identifier\":" + JSON.generate(ident[0, 256].to_s) + ",\"type\":\"reject_subscription\"}"))
        return
      end
      # An identifier other sockets on this loop subscribed with is parsed
      # already (100,000 clients of one channel: one parse, not 100,000).
      name = known ? known.channel : ""
      if name.empty?
        idh = begin
          JSON.parse_untrusted(ident)
        rescue JSON::ParserError
          nil
        end
        name = idh.is_a?(Hash) ? idh["channel"].to_s : ""
      end
      # The identifier's shared object, when its class holds no state.
      ch = known ? known.shared : nil
      ch = Rusp.channel_build(name) if ch.nil? && !name.empty?
      if ch.nil?
        ws_send_raw(fd, WS.frame(1, "{\"identifier\":" + JSON.generate(ident) + ",\"type\":\"reject_subscription\"}"))
        return
      end
      if known
        id = known
        id.refs += 1
      else
        id = cable_ident(ident)
      end
      id.channel = name if id.channel.empty?
      cid = id.cid
      shared = ch.rusp_stateless?
      obj = shared ? 0 : cable_obj_add(ch)
      if WsNative.rusp_ws_sub_add(ws, fd, cid, obj, WS_MAX_SUBSCRIPTIONS) != 1
        cable_obj_free(obj)
        cable_release_ident(id)
        return
      end
      # (set up before anything else can raise: the C side holds the
      # subscription now, and dropping it -- the socket closed after an
      # error -- runs the channel's stop_all_streams)
      ch.rusp_setup(conn, id)
      if shared
        id.shared = ch
        ch.rusp_reset
      else
        cable_keep_conn(fd) # (a channel object of its own may hold its connection)
      end
      ch.rusp_subscription(Channel::SUB_SETUP)
      begin
        ch.subscribed
      rescue => e
        Rusp.log_error(e, "#{name}#subscribed")
        ch.reject
      end
      ch.rusp_subscription(Channel::SUB_READY)
      if ch.rejected?
        ch.stop_all_streams
        ch.rusp_subscription(Channel::SUB_END)
        WsNative.rusp_ws_sub_del(ws, fd, cid)
        cable_obj_free(obj)
        ch.rusp_reset if shared
        cable_release_ident(id)
        RequestLog.cable(8, "", ch.class.name.to_s) if $rusp_rlog
        ws_send_raw(fd, WS.frame(1, "{\"identifier\":" + id.quoted + ",\"type\":\"reject_subscription\"}"))
      else
        cable_settle(fd, (obj << 32) | cid, ch) if shared
        Telemetry.cable(3, ch.class.name.to_s) if $rusp_telemetry # telemetry hook
        RequestLog.cable(3, "", ch.class.name.to_s) if $rusp_rlog
        f = id.confirm_frame
        n = f.bytesize
        WsNative.rusp_ws_confirm(ws, fd, cid, f, n)
      end
    end

    # Interned per loop while anything is subscribed with it; the C side
    # keeps its bytes (as the client escapes it, and the prefix of its
    # messages) under a small id.
    #: (String) -> Rusp::CableIdent
    def cable_ident(name)
      id = @idents[name]
      if id.nil?
        id = CableIdent.new(name.freeze)
        ws = @ws
        raw = id.raw
        prefix = id.prefix
        rl = raw.bytesize
        pl = prefix.bytesize
        cid = WsNative.rusp_ws_ident_new(ws, raw, rl, prefix, pl)
        id.cid = cid
        @idents[name] = id
        @idents_raw[raw] = id
        if cid > 0
          a = @idents_by_cid
          a << nil while a.size <= cid
          a[cid] = id
        end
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
      cid = id.cid
      return if cid <= 0
      @idents_by_cid[cid] = nil if cid < @idents_by_cid.size
      WsNative.rusp_ws_ident_free(@ws, cid)
      id.cid = 0
    end

    # A subscription ends: its streams, its `unsubscribed`, then the C side
    # forgets it.
    #: (Integer, Rusp::Channel?, Integer, Rusp::CableIdent) -> void
    def cable_drop(fd, ch, obj, id)
      if ch
        Telemetry.cable(4, ch.class.name.to_s) if $rusp_telemetry # telemetry hook
        RequestLog.cable(4, "", ch.class.name.to_s) if $rusp_rlog
        ch.stop_all_streams
        ch.rusp_subscription(Channel::SUB_END)
        begin
          ch.unsubscribed
        rescue => e
          Rusp.log_error(e, "#{ch.class.name}#unsubscribed")
        end
      end
      WsNative.rusp_ws_sub_del(@ws, fd, id.cid)
      cable_obj_free(obj)
      cable_release_ident(id)
    end

    # The WebSockets the C side marked dead (closed by the client, a
    # protocol error, a timeout, a slow consumer, a failed write): each
    # one's callbacks, then it is let go. Called between events, never from
    # inside an app's callback.
    #: () -> void
    def ws_reap
      ws = @ws
      while true
        fd = WsNative.rusp_ws_dead_pop(ws)
        break if fd < 0
        ws_close(fd)
      end
    end

    # A WebSocket ends: every subscription's `unsubscribed`, the
    # connection's `disconnect` (anything they send it is dropped), then
    # the C side frees it and closes the descriptor.
    #: (Integer) -> void
    def ws_close(fd)
      ws = @ws
      @n_ws -= 1
      ElasticNative.rusp_el_add_ws($rusp_el_base, $rusp_hub_slot, -1) if @el
      conn = ws_conn(fd)
      cc = @cc_by_fd
      cc[fd] = nil if fd < cc.size
      if conn
        Telemetry.cable(2, "") if $rusp_telemetry # telemetry hook
        RequestLog.cable(2, "", "") if $rusp_rlog
        conn.rusp_close
        guard = WS_MAX_SUBSCRIPTIONS + 8
        while guard > 0
          guard -= 1
          r = WsNative.rusp_ws_sub_at(ws, fd, 0)
          break if r < 0
          cid = r & 0xffffffff
          ids = @idents_by_cid
          id = cid < ids.size ? ids[cid] : nil
          if id.nil?
            WsNative.rusp_ws_sub_del(ws, fd, cid)
          else
            cable_drop(fd, cable_channel(conn, r), r >> 32, id)
          end
        end
        begin
          conn.disconnect
        rescue => e
          Rusp.log_error(e, "cable disconnect")
        end
      end
      WsNative.rusp_ws_free(ws, fd)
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
    # @rbs @dyn_arg: Hash[Integer, String]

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
      @solo_idle = false # (a default pool of one worker: solo_wait)
      @solo_refork = false
      @slot_pid = [0]
      @slot_pid.pop
      @stuck_checks = 0 # consecutive checks with no worker able to accept
      @grown_at = 0
      @verbose = ENV["RUSP_ELASTIC_LOG"] == "1"
      # The tree's children and groups, and the rules that act on them,
      # are in C (SupervisionNative: rusp_sv_*); a child is its index there.
      @web = 0 # the web group's index
      @shutdown = false
      @ckpt_process = false
      @status_path = Supervision.status_path
      @status_failed = false
      @wake_r = -1
      # dynamic children: free heartbeat and hub slots, the next index
      @dyn_beats = [0]
      @dyn_beats.pop
      @dyn_hubs = [0]
      @dyn_hubs.pop
      @dyn_next = 0
      @dyn_arg = {} # a dynamic child's arg: (its child index)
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
      lean_child if RUSP_LEAN_MASTER # (a process the lean master started: does not return)
      # (opened before any fork: every process of this program inherits it)
      Native.rusp_text_open if Native::TEXT_RELEASE
      extra = 0 # broadcast hub slots for app and dynamic children
      extra = Rusp::SUPERVISED.size + (Rusp::DYNAMIC_GROUPS.empty? ? 0 : Supervision::DYN_HUB) if RUSP_SUPERVISION_TREE
      Hub.setup(@cfg.workers, extra)
      $rusp_sv_base = SupervisionNative.rusp_sv_create
      # A worker whose loop has not ticked for RUSP_WORKER_STALL_MS is killed
      # and replaced (0: never). It must exceed the longest request the app
      # runs in its loop.
      SupervisionNative.rusp_sv_init($rusp_sv_base, Supervision.env_i("RUSP_WORKER_STALL_MS", 10_000), $rusp_telemetry ? 1 : 0,
                                     Memory::CRASH_STATUS, Memory::DB_SETUP_STATUS, Memory::RETIRE_STATUS, Memory::RECYCLE_STATUS,
                                     Memory::POISONED_STATUS, Memory::MEMCAP_STATUS)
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
      # The default pool (RUSP_WORKERS and RUSP_MIN_WORKERS unset) starts
      # every worker, but worker 0 first: the listener opens and worker 0
      # serves while the others fork (on_demand_tick). After
      # RUSP_WORKER0_IDLE_S of quiet the others stop, leaving the master and
      # one warm worker, and the first traffic after that forks them again.
      @eager = !@on_demand && n > 1 && @cfg.threads == 1 && @cfg.min_workers < 0 && ENV["RUSP_WORKERS"].to_s.empty? && Elastic.enabled? && !$rusp_el_pinned
      @eager_boot = @eager
      @od_quiet = false # (on_demand_tick: every worker idle at the last look)
      @od_awake_until = 0 # (on_demand_wait: woken through the wake pipe, looks until then)
      @eager_work0 = -1 # (eager_tick: worker 0's work count when the pool shrank)
      @on_demand = true if @eager
      $rusp_eager_retire = @eager && @cfg.worker0_idle_s > 0
      $rusp_on_demand = @on_demand # (workers past min_workers stop when idle)
      # A default pool of one worker (development: Rusp.dev_workers?, or one
      # core) has no elastic board, so no on-demand pool; its worker stops
      # after RUSP_WORKER0_IDLE_S of quiet all the same, as worker 0 of a
      # larger default pool does: a quiet `rusp server` is the master alone
      # (the worker's own pages, 10-30 MB, go back), and the next connection
      # forks the worker, which serves it (solo_wait).
      @solo_idle = n == 1 && !@on_demand && @cfg.threads == 1 && @cfg.min_workers == 1 && @cfg.worker0_idle_s > 0 &&
                   ENV["RUSP_WORKERS"].to_s.empty?
      $rusp_solo_retire = @solo_idle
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
      count = SupervisionNative.rusp_sv_leaves
      k = 0
      while k < count
        ci = SupervisionNative.rusp_sv_leaf(k)
        k += 1
        kind = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_KIND)
        idx = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_IDX)
        if !jobs_decided && idx != DB_STEP_IDX
          # (after the database step, which tells whether jobs wait, and
          # before any other process forks: they inherit whether an enqueue
          # wakes us for a lazily started job runner)
          @jobs_started = Rusp.jobs_runner_at_boot?
          jobs_decided = true
        end
        open_listener if kind == Supervision::WORKER && @lfd < 0
        next if kind == Supervision::WORKER && idx >= first
        next if kind == Supervision::JOBS && !@jobs_started
        if kind == Supervision::STEP
          run_boot_step(ci, idx)
        else
          launch(ci)
          wait_ready(ci) if RUSP_SUPERVISION_TREE && SupervisionNative.rusp_sv_c_int(ci, Supervision::F_READY_MS) > 0
        end
      end
      open_listener if @lfd < 0
      @grown_at = Native.rusp_now_ms
      publish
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
          js = SupervisionNative.rusp_sv_find(JOBS_IDX)
          launch(js) if js >= 0 && SupervisionNative.rusp_sv_c_int(js, Supervision::F_STATE) == Supervision::S_IDLE
        end
        begin_shutdown if Rusp.stopping? && !@shutdown
        shutdown_tick if @shutdown
        if @on_demand && !Rusp.stopping?
          on_demand_wait
          on_demand_tick
        elsif @solo_idle && !Rusp.stopping?
          solo_wait
        else
          SupervisionNative.rusp_sv_sleep(@wake_r, 50) # (a request to the master ends it early)
        end
        Rusp.master_tick(Native.rusp_now_ms) unless Rusp.stopping? || @ckpt_process
        Telemetry.master_tick(Native.rusp_now_ms) if $rusp_telemetry # (its memory for the dashboard)
        while true
          pid = SupervisionNative.rusp_sv_reap # (pid and status as integers: typed code, a smaller binary)
          if pid < 0
            @children.clear # nothing left to reap
            break
          end
          break if pid == 0
          SupervisionNative.rusp_sv_task_release_pid($rusp_sv_base, pid) # (the unique tasks it was running)
          idx = @children.delete(pid)
          next if idx.nil?
          @slot_pid[idx] = 0 if idx < n && @slot_pid[idx] == pid
          hub_gone(idx, pid) if idx < n || idx == JOBS_IDX
          # The tree decides (in C): a retirement or a recycle is replaced at
          # once; otherwise the child's restart policy and its group's
          # intensity and strategy.
          SupervisionNative.rusp_sv_exit(pid, Rusp.stopping? ? 1 : 0, $rusp_db_setup != 0 ? 1 : 0)
          obey
        end
        SupervisionNative.rusp_sv_tick # (kill deadlines, stalls, heartbeats, due restarts, cool-downs)
        obey
        requests(Native.rusp_now_ms) if RUSP_SUPERVISION_TREE
        publish
        answer_requests if RUSP_SUPERVISION_TREE
      end
      shutdown_tick if @shutdown # (the steps left hold no process: the system group's tasks)
      publish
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
      @web = SupervisionNative.rusp_sv_g_find("web")
    end

    # One group (and, inside it, its nested groups): answers its index.
    # Its settings are the defaults (RUSP_MAX_RESTARTS,
    # RUSP_MAX_RESTARTS_WITHIN_S, RUSP_GROUP_COOLDOWN_S) and the app's
    # Rusp.supervision_group; the web group allows one restart per worker
    # in the window, at least the default: a pool of identical children.
    def make_group(name, parent, depth, n, parents, first, beats)
      st = [Supervision::ONE_FOR_ONE, -1, -1, -1] # strategy, max restarts, within (ms), cool-down (ms); -1: the default
      group_settings(name, st) if RUSP_SUPERVISION_TREE # (Rusp.supervision_group)
      g = SupervisionNative.rusp_sv_g_add(name, st[0], st[1], st[2], st[3], parent, depth, name == "web" ? n : 0)
      case name
      when "system"
        SupervisionNative.rusp_sv_c_add(g, "database", Supervision::STEP, DB_STEP_IDX, Supervision::TEMPORARY, 10_000, 0, -1) if $rusp_db_step != 0
        if Rusp.checkpointer?
          SupervisionNative.rusp_sv_c_add(g, "checkpointer", @ckpt_process ? Supervision::CHECKPOINTER : Supervision::TASK, CHECKPOINT_IDX,
                                          Supervision::PERMANENT, 5000, 0, -1)
        end
      when "jobs"
        SupervisionNative.rusp_sv_c_add(g, "jobs", Supervision::JOBS, JOBS_IDX, Supervision::PERMANENT, @cfg.shutdown_grace_ms + @cfg.drain_delay_ms + 5000, 0, -1) if Rusp.jobs_enabled?
      when "web"
        w = 0
        while w < n
          # (a worker enforces RUSP_SHUTDOWN_GRACE_MS itself; the kill is the backstop)
          SupervisionNative.rusp_sv_c_add(g, "", Supervision::WORKER, w, Supervision::PERMANENT, @cfg.shutdown_grace_ms + @cfg.drain_delay_ms + 2000, 0, -1)
          w += 1
        end
      end
      tree_entries(g, name, depth, n, parents, first, beats) if RUSP_SUPERVISION_TREE # (the app's children and nested groups)
      g
    end

    # A boot step, synchronously: what follows it starts once it is done.
    def run_boot_step(ci, idx)
      t0 = Native.rusp_now_ms
      SupervisionNative.rusp_sv_step_begin(ci)
      publish
      why = ""
      if idx == DB_STEP_IDX
        # (it logs and exits with 1 when the setup fails: nothing has started before it)
        Rusp.boot_database_in_child($rusp_db_step == 1)
        $rusp_db_step = 0
      else
        why = app_step(ci) if RUSP_SUPERVISION_TREE
      end
      took = Native.rusp_now_ms - t0
      SupervisionNative.rusp_sv_step_end(ci, why, took)
      id = SupervisionNative.rusp_sv_c_str(ci, 0)
      abort_startup(Supervision.msg(5, id, why, "", 0, 0, 0)) unless why.empty?
      Rusp.log(Supervision.msg(6, id, "", "", took, 0, 0))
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
        shutdown_tick
        SupervisionNative.rusp_sv_tick # (the kill deadlines)
        obey
        SupervisionNative.rusp_sv_sleep(-1, 20)
        while true
          pid = SupervisionNative.rusp_sv_reap
          if pid < 0
            @children.clear
            break
          end
          break if pid == 0
          SupervisionNative.rusp_sv_exit(pid, 1, 0) unless @children.delete(pid).nil?
        end
      end
      File.delete(@status_path) if !@status_path.empty? && File.exist?(@status_path)
      exit(1)
    end

    # Starts (or restarts) a child: the tree's bookkeeping, then its fork.
    #: (Integer) -> void
    def launch(ci)
      fork_child(ci) if SupervisionNative.rusp_sv_launch(ci) == 1
    end

    #: (Integer) -> void
    def fork_child(ci)
      kind = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_KIND)
      if kind == Supervision::WORKER
        idx = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_IDX)
        spawn(idx) if @slot_pid[idx] == 0
      elsif kind == Supervision::JOBS
        spawn(JOBS_IDX)
      else
        spawn_service(ci)
      end
    end

    # What the tree's last decision asks of Ruby, in order: log lines,
    # telemetry events, forks.
    def obey
      while true
        k = SupervisionNative.rusp_sv_q_next
        break if k == 0
        if k == Supervision::Q_LOG
          Logging.write(SupervisionNative.rusp_sv_q_n(0), SupervisionNative.rusp_sv_q_s(0))
        elsif k == Supervision::Q_LAUNCH
          fork_child(SupervisionNative.rusp_sv_q_n(0))
        elsif k == Supervision::Q_SPAWN
          spawn(SupervisionNative.rusp_sv_q_n(0))
        elsif k == Supervision::Q_EMIT
          emit_sv if $rusp_telemetry
        elsif k == Supervision::Q_DBFAIL
          $rusp_db_setup_failed = true
          $rusp_stopping = true
        elsif k == Supervision::Q_REMOVE
          dyn_freed if RUSP_SUPERVISION_TREE
        end
      end
    end

    # The tree's telemetry events (Q_EMIT): rusp.supervisor.exit,
    # group_failed and group_retry.
    def emit_sv
      ev = SupervisionNative.rusp_sv_q_n(0)
      a = SupervisionNative.rusp_sv_q_n(1).to_f
      b = SupervisionNative.rusp_sv_q_n(2).to_f
      m = { "held" => a }
      m = { "uptime" => a, "restarts" => b } if ev == 1
      m = { "restarts" => a, "within" => b, "cooldown" => SupervisionNative.rusp_sv_q_n(3).to_f } if ev == 2
      meta = { "group" => SupervisionNative.rusp_sv_q_s(2), "reason" => SupervisionNative.rusp_sv_q_s(0) }
      child = SupervisionNative.rusp_sv_q_s(1)
      meta["child"] = child unless child.empty?
      action = SupervisionNative.rusp_sv_q_s(3)
      meta["action"] = action unless action.empty?
      Telemetry.emit(ev == 1 ? "rusp.supervisor.exit" : ev == 2 ? "rusp.supervisor.group_failed" : "rusp.supervisor.group_retry", m, meta)
    end

    # SIGTERM/SIGINT: children stop in the reverse of the tree's order, one
    # step at a time (all the workers are one step); a step's children
    # that outlive their shutdown timeout are killed.
    def begin_shutdown
      @shutdown = true
      SupervisionNative.rusp_sv_shutdown_begin
    end

    def shutdown_tick
      SupervisionNative.rusp_sv_shutdown_step
      obey
    end

    # Whether on-demand placement may fork this worker slot (not while it
    # waits out a backoff or its group is failed).
    #: (Integer) -> bool
    def slot_free?(j)
      SupervisionNative.rusp_sv_slot_free(j) == 1
    end

    # The web group is failed: a crash loop held for its cool-down.
    def web_failed?
      SupervisionNative.rusp_sv_g_int(@web, Supervision::G_FAILED) == 1
    end

    # The state for /up, the dashboard and `bin/<app> supervisor`: into the
    # shared mapping and tmp/supervisor.txt, when something changed (and
    # once a second while children report heartbeats). Built in C.
    def publish
      return unless SupervisionNative.rusp_sv_pub_tree(@cfg.port, @status_path) < 0
      Rusp.log(Supervision.msg(27, @status_path, "", "", 0, 0, 0)) unless @status_failed
      @status_failed = true
    end

    # Zero-downtime reload (SIGHUP): replace this process's program with
    # the binary now at $0 (deploy by moving the new build into place
    # first), keeping the PID and the listening socket. The new program
    # boots, forks fresh workers on the inherited socket, then asks the
    # old generation to drain (SIGTERM: finish in-flight requests, exit).
    # Connections keep being accepted throughout. A binary that does not
    # boot (`--check`) is not exec'd; the old one keeps serving.
    # (The check, the environment and the exec are C: SupervisionNative.)
    def reexec
      Rusp.reload_done
      bin = $0
      # Under `rusp server` the app is a script run by an interpreter
      # (RUSP_INTERPRETER): check and re-run "interpreter script" instead.
      interp = Native::INTERPRETED ? ENV["RUSP_INTERPRETER"].to_s : ""
      what = interp.empty? ? "SIGHUP" : "reload"
      ok = SupervisionNative.rusp_sv_reexec_check(interp, bin) == 1
      Rusp.dev_reload_checked(ok) unless interp.empty? # (development: rusp/server/dev_loop)
      unless ok
        Rusp.log(interp.empty? ? "SIGHUP: #{bin} --check failed; not reloading (still serving the running version)" :
                                 "reload: the new code does not boot (see above); still serving the running version")
        return
      end
      pids = @children.keys.map(&:to_s).join(",")
      Rusp.jobs_before_exec(@jobs_started)
      Rusp.log(interp.empty? ? "SIGHUP: reloading #{bin}; the current processes (#{pids}) drain once the new ones run" :
                               "reload: running the new code; the current processes (#{pids}) drain once the new ones run")
      $stderr.flush
      e = SupervisionNative.rusp_sv_reexec(interp, bin, @lfd, pids, ARGV.join("\x1f"))
      Rusp.log("#{what}: exec failed (#{SupervisionNative.rusp_sv_strerror(e)}); still serving")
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

    # A worker's or the job runner's life, in its own process: forked from
    # this master, or started by the lean master (lean_master.rb).
    #: (Integer, Rusp::App, Integer, Rusp::Config) -> void
    def self.child_main(idx, app, lfd, cfg)
      # This process's hub slot; a worker's event loop also watches its
      # wake pipe (the job runner only sends).
      if idx == JOBS_IDX
        $rusp_hub_slot = cfg.workers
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

    #: (Integer) -> void
    def spawn(idx)
      app = @app
      lfd = @lfd
      cfg = @cfg
      Rusp.before_fork
      workers = @cfg.workers
      SupervisionNative.rusp_sv_wbeat($rusp_sv_base, idx, 0) if idx < workers # (no heartbeat yet: its predecessor's is gone)
      pid = Process.fork do
        Supervisor.child_main(idx, app, lfd, cfg)
      end
      @children[pid] = idx
      @starts[idx] = Native.rusp_now_ms
      if idx != JOBS_IDX
        @slot_pid[idx] = pid
        @grown_at = @starts[idx] # (on_demand_tick: give it a moment to join the board)
      end
      started(idx, pid)
      Rusp.log(idx == JOBS_IDX ? "job runner booted (pid #{pid})" : "worker #{idx} booted (pid #{pid})") unless (@on_demand && idx >= @cfg.min_workers && idx != JOBS_IDX) || (@solo_refork && idx == 0)
    end

    # An app child (Rusp.supervise) or the checkpointer in its own process:
    # forked from the master with the app loaded, serving no HTTP.
    #: (Integer) -> void
    def spawn_service(ci)
      lfd = @lfd
      kind = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_KIND)
      sidx = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_IDX)
      app = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_APP)
      id = SupervisionNative.rusp_sv_c_str(ci, 0)
      owner = SupervisionNative.rusp_sv_c_str(ci, 1)
      arg = ""
      arg = @dyn_arg[ci].to_s if RUSP_SUPERVISION_TREE
      beat = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_BEAT)
      hub = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_HUB)
      restarts = SupervisionNative.rusp_sv_c_int(ci, Supervision::F_RESTARTS)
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
      @children[pid] = sidx
      @starts[sidx] = Native.rusp_now_ms
      started(sidx, pid)
      Rusp.log(Supervision.msg(28, SupervisionNative.rusp_sv_c_str(ci, 3), "", "", pid, 0, 0))
    end

    #: (Integer, Integer) -> void
    def started(idx, pid)
      SupervisionNative.rusp_sv_started(idx, pid, @starts[idx].to_i)
    end

    # ---- On-demand workers (Config#min_workers) ----
    #
    # Every 50 ms, from the elastic board (elastic.rb): fork the workers
    # the elastic controller is about to activate (its probe's target,
    # ElasticControl#tick), and one when no worker can accept (all stuck in
    # long requests or full of WebSockets). Nothing else forks for load: a
    # worker the controller's probe does not keep would sit idle at a
    # process's footprint (2-3 MB), and under a load one loop carries (the
    # hello app at 64 connections) every one forked at a burst did. A
    # worker past the first min_workers stops by itself once idle
    # (EventLoop#retire_check) and is not restarted.
    def on_demand_tick
      base = $rusp_el_base
      n = @cfg.workers
      now = Native.rusp_now_ms
      # Worker 0 has set the database up and serves: a later worker 0
      # (forked again after an idle spell) does not repeat the setup.
      $rusp_db_setup = 0 if $rusp_db_setup != 0 && @slot_pid[0] != 0 && Elastic.available?(base, 0)
      # (a wake-up -- a worker out of its idle wait -- keeps the master looking
      # for a second, until the workers' loads are on the board)
      @od_quiet = now >= @od_awake_until && on_demand_quiet?(base, n)
      return if @eager && eager_tick(base, n)
      return if @od_quiet
      live = 0
      avail = 0
      blocked = 0 # on the board to accept, but stuck in a long request or full of WebSockets
      inboxed = false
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
        elsif slot_free?(j) && !web_failed? && ElasticNative.rusp_el_inbox(base, j) >= 0 && Memory.rusp_fd_wait(ElasticNative.rusp_el_inbox(base, j), 0) == 1
          # Connections passed to a worker that stopped before reading them,
          # or upgrades placed on a slot not running (EventLoop#ws_target):
          # every such slot at once, so a burst spread over four is not
          # started one slot per look. (One waiting out its backoff reads
          # them when it restarts.)
          spawn(j)
          inboxed = true
        end
        j += 1
      end
      return if inboxed
      acc = Elastic.acceptors(base)
      # (A worker off the board -- stopping, recycling, draining -- is not stuck.)
      @stuck_checks = avail == 0 && blocked > 0 ? @stuck_checks + 1 : 0
      # A worker forked a moment ago may not be on the board yet.
      settling = now < @grown_at + 300
      # (no forks for load while the web group is failed: its crash loop is held)
      return if live >= n || settling || web_failed?
      kw = Elastic.ws_workers
      if live < kw && Elastic.ws_open?(base)
        # WebSockets spread over the first kw workers (EventLoop#ws_target).
        grow(live, n, kw, "websockets")
        return
      end
      want = ElasticNative.rusp_el_want(base)
      loaded = false
      acc.each { |a| loaded = true if ElasticNative.rusp_el_load(base, a) >= LOADED }
      if want > live && loaded
        # The elastic controller's next target (a probe): forked now, so
        # the workers it adds have started by the time it adds them. (Only
        # under load: after a burst the target stays where it was until a
        # loaded worker's controller lowers it, and the idle workers do not
        # run it -- following it then forked the extras that had just
        # stopped, over and over.)
        grow(live, n, want, "elastic target")
      elsif @stuck_checks >= 2
        grow(live, n, live + 1, "stuck")
      end
    end

    # 50 ms between looks at the board. With no worker running (every one
    # stopped for being idle, RUSP_MIN_WORKERS=0), the wait is on the
    # listener: a connection forks worker 0 at once and waits for it in
    # the listen queue (~1-2 ms).
    # The default pool (Supervisor#run): the other workers fork as soon as
    # worker 0 is on the board, and again at the first traffic after they
    # stopped for a quiet spell. True when it forked.
    #: (Integer, Integer) -> bool
    def eager_tick(base, n)
      live = 0
      @slot_pid.each { |p| live += 1 if p != 0 }
      if live >= n
        @eager_work0 = -1
        return true
      end
      if live == 0
        # Every worker stopped for the quiet spell: the next connection forks
        # worker 0 (on_demand_wait), and the rest follow once it serves.
        @eager_boot = true
        return false
      end
      if @eager_boot
        return false unless @slot_pid[0] != 0 && Elastic.available?(base, 0)
        @eager_boot = false
        grow(live, n, n, "boot")
        return true
      end
      # Traffic: worker 0's work count (requests, messages) moved since the
      # pool shrank.
      w = ElasticNative.rusp_el_work(base, 0)
      if @eager_work0 < 0
        @eager_work0 = w
        return false
      end
      return false if w <= @eager_work0
      @eager_work0 = -1
      grow(live, n, n, "traffic after a quiet spell")
      true
    end

    # Nothing for on_demand_tick to decide: no worker runs (on_demand_wait
    # forks one for the next connection), or every running one is idle and
    # every stopped slot's inbox is empty. Board reads only, no allocation:
    # an idle server's master wakes 20 times a second and does no more.
    #: (Integer, Integer) -> bool
    def on_demand_quiet?(base, n)
      j = 0
      while j < n
        if @slot_pid[j] != 0
          return false if ElasticNative.rusp_el_load(base, j) > 0 || !Elastic.available?(base, j)
        elsif ElasticNative.rusp_el_inbox(base, j) >= 0 && Memory.rusp_fd_wait(ElasticNative.rusp_el_inbox(base, j), 0) == 1
          return false
        end
        j += 1
      end
      true
    end

    # A worker's load (permille of the wall clock) that counts as load for
    # following the elastic controller's target.
    LOADED = 200

    # While every worker is idle the master sleeps until something happens
    # (a child's exit, a worker out of its idle wait, a request: all through
    # the wake pipe; with no worker, a connection on the listener). It wakes
    # on the clock only for what the tree has scheduled: 50 ms while a
    # worker waits out its restart backoff or the web group its cool-down,
    # a second while other children run (the job runner, the app's: their
    # heartbeats), 5 s when it checkpoints a database's WAL.
    #: () -> Integer
    def quiet_sleep_ms
      return 50 if web_failed?
      j = 0
      while j < @cfg.workers
        return 50 if @slot_pid[j] == 0 && !slot_free?(j) # (a restart due after its backoff)
        j += 1
      end
      return 1000 if @jobs_started || @children.size > live_workers
      Rusp.checkpointer? && !@ckpt_process ? 5000 : -1
    end

    def live_workers
      live = 0
      @slot_pid.each { |p| live += 1 if p != 0 }
      live
    end

    def on_demand_wait
      live = 0
      @slot_pid.each { |p| live += 1 if p != 0 }
      if live > 0 || web_failed? || !slot_free?(0)
        # A quarter of a second while every worker is idle (a child's exit and a
        # request to the master wake it at once through the wake pipe), so an
        # idle server's master costs no CPU; 50 ms otherwise.
        woke = SupervisionNative.rusp_sv_sleep(@wake_r, @od_quiet ? quiet_sleep_ms : 50)
        @od_awake_until = Native.rusp_now_ms + 1000 if woke == 1
      elsif Memory.rusp_fd_wait(@lfd, quiet_sleep_ms) == 1 # (the master alone: a connection wakes it at once)
        spawn(0)
        @grown_at = Native.rusp_now_ms
      end
    end

    # The master's wait with a default pool of one worker (@solo_idle):
    # while the worker runs (or waits out a restart's backoff), 50 ms or a
    # wake-up; once it stopped for being quiet, the listener: a connection
    # forks it again at once. (It had set the database up: not again.)
    def solo_wait
      if @slot_pid[0] != 0 || web_failed? || !slot_free?(0)
        SupervisionNative.rusp_sv_sleep(@wake_r, 50)
      elsif Memory.rusp_fd_wait(@lfd, 50) == 1
        $rusp_db_setup = 0
        @solo_refork = true
        spawn(0)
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
      @stuck_checks = 0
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
  end
end

require_relative "park"
# The tree's opt-in parts (an app's children, groups, boot steps, dynamic
# children, unique tasks): only when the app uses them (supervision.rb).
require_relative "supervision_tree" if RUSP_SUPERVISION_TREE
# The master as a C process that never runs the program (compiled servers
# with the fixed tree).
require_relative "lean_master" if RUSP_LEAN_MASTER
