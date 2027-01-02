# Rusp: a full-stack Ruby web framework that Spinel compiles to one
# native executable. See README.md.
require_relative "rusp/support/environment" # RUSP_ENV, .env, Rusp.configure (first: they set ENV)
require_relative "rusp/crypto/base64"
require_relative "rusp/crypto/digest"
require_relative "rusp/crypto/secure_random"
require_relative "rusp/support/json"
require_relative "rusp/support/rails_compat"
require_relative "rusp/server/native"
require_relative "rusp/server/memory" # the runtime's memory defaults, footprint reading
require_relative "rusp/server/params"
require_relative "rusp/controller/uploads"
require_relative "rusp/crypto/aes_gcm"
require_relative "rusp/server/request"
require_relative "rusp/server/response"
require_relative "rusp/routing/router"
require_relative "rusp/controller/controller"
require_relative "rusp/controller/web"
require_relative "rusp/view/form_builder"
require_relative "rusp/cable/cable"
require_relative "rusp/controller/api"
require_relative "rusp/controller/middleware"
require_relative "rusp/controller/app"
require_relative "rusp/server/server"
require_relative "rusp/support/logging"
require_relative "rusp/support/request_log" # request logs (Started ... Completed), the instrumentation events gems subscribe to (before rusp/support/events, which redefines its event-bus hooks)
require_relative "rusp/support/maintenance"
# rusp build leaves out what an app does not use: -D RUSP_REDIRECTS=false
# (no `redirect(...)` route), -D RUSP_LIVE=false (no live view).
RUSP_REDIRECTS = true unless defined?(RUSP_REDIRECTS)
RUSP_LIVE = true unless defined?(RUSP_LIVE)
require_relative "rusp/routing/redirect_controller" if RUSP_REDIRECTS
require_relative "rusp/view/i18n"
require_relative "rusp/view/helpers"
require_relative "rusp/view/turbo"
require_relative "rusp/view/live" if RUSP_LIVE
require_relative "rusp/telemetry/telemetry" # telemetry: events, metrics, traces (off unless enabled)

# Rusp implements these itself (lib/rusp/{json,base64,digest,secure_random}.rb,
# Ruby over OS APIs, no Spinel packages); application code reaches them
# under the names it knows, and a `require "base64"` (securerandom,
# digest, digest/sha1, digest/sha2, digest/md5) in the app or a gem
# resolves to them too (lib/rusp/stdlib, first on the build's feature path).
# (`require "json"` stays Spinel's json package: Spinel compiles a core
# value's #to_json as a builtin of that package.)
JSON = Rusp::JSON
Base64 = Rusp::Base64
Digest = Rusp::Digest
SecureRandom = Rusp::SecureRandom

$rusp_stopping = false
# A server-database app's worker count (rusp/record's default_workers):
# grow past one worker per core only while it pays (ElasticControl), and
# the boot banner's line about it.
$rusp_db_grow = false
$rusp_db_banner = ""
# Stopping, but still serving for RUSP_DRAIN_DELAY_MS: the health check
# answers 503 so load balancers stop sending (lib/rusp/server/server.rb).
$rusp_draining = false
# This binary carries TLS termination (lib/rusp/server/tls_server.rb sets it).
$rusp_tls_built = false
# Set by the event loop for the request it dispatches when it can retry
# it: a write that meets SQLite's lock waits for it at most this many ms
# (0: not at all), then unwinds the request (Rusp::WriteBusy,
# App::PARKED) instead of waiting longer; -1: no parking, the write waits
# up to the busy timeout as before (Rusp::DB.parkable?).
$rusp_park_wait_ms = -1
$rusp_qc_on = false # the database layer's query cache is on (a controller action runs)
# The writers' queue ticket of the request the event loop dispatches, kept
# by the loop across its attempts (Rusp::DB.park_turn); -1: none.
$rusp_park_ticket = -1
$rusp_jobs_waiting = false
$rusp_reload = false
$rusp_errors = 0 # errors logged by this process
# Exceptions that escaped a connection's handling or the event loop (a
# worker's error budget, EventLoop#budget_check). A request's own failure
# (its 500) is not one: it is the client's answer, and a client can ask for
# as many as it likes.
$rusp_escapes = 0
$rusp_hub_fd = -1
$rusp_loop = nil

module Rusp
  VERSION = "0.1.0.alpha5.1"
  # Exit status of a boot refused for its configuration (a setting that
  # does not parse; rusp/server/tls_server: a certificate or OpenSSL that
  # cannot be loaded):
  # EX_CONFIG, which the documented systemd unit does not restart on
  # (RestartPreventExitStatus=78), so a bad deploy fails once instead of
  # looping.
  CONFIG_ERROR_STATUS = 78
  APP = App.new
  CONFIG = Config.new

  # A Regexp built from a String, compiled once per process and kept: a
  # pattern compiled on every call (Regexp.new, or a regexp literal with
  # #{...} in it) is never freed, so a request that builds one leaks a
  # little memory each time. Sources come from code (a validation's
  # pattern, a header parameter's name), so the table stays small; it is
  # bounded all the same.
  REGEXPS = {} # source => Regexp (a constant's type comes from its value)
  REGEXPS_I = {} # source => Regexp, ignoring case

  # (Its parameters are typed; the Regexp it answers is left to inference:
  # Spinel pins no Regexp type in a signature.)
  # @rbs source: String
  # @rbs ignore_case: bool
  def self.regexp(source, ignore_case = false)
    t = ignore_case ? REGEXPS_I : REGEXPS
    r = t[source]
    return r if r
    r = ignore_case ? Regexp.new(source, Regexp::IGNORECASE) : Regexp.new(source)
    t[source] = r if t.size < 256
    r
  end

  # Rusp.routes do
  #   root "pages#home"
  #   resources :posts
  # end
  def self.routes(&block)
    APP.router.draw(&block)
  end

  # config/application.rb: Rusp.app_folders "components/*/app" -- more
  # folders laid out like app/ (models/, controllers/, views/...): `rusp
  # build` reads the literal globs and compiles their code with app/'s, and
  # loads the config/routes.rb beside each. packs/*/app needs no line.
  # Nothing happens at run time.
  def self.app_folders(*globs)
    nil
  end

  # config/app.rb: Rusp.storage_service :gcs (or :disk, :s3, :azure...)
  # makes that service the default; `rusp build` compiles in the
  # integration that provides it. RUSP_STORAGE_SERVICE overrides it at
  # run time (among the services compiled in).
  #   Rusp.storage_service :mirror, primary: :disk, mirrors: [:s3, :gcs]
  # writes to every service and reads from the primary (rusp/storage/mirror).
  #   Rusp.storage_service :disk, also: [:s3]
  # compiles S3 in as well, for RUSP_STORAGE_SERVICE=s3 to pick at run time.
  $rusp_storage_primary = ""
  STORAGE_MIRRORS = [""]
  STORAGE_MIRRORS.pop
  def self.storage_service(name, primary: nil, mirrors: nil, also: nil)
    $rusp_storage_service = name.to_s
    $rusp_storage_primary = primary.to_s unless primary.nil?
    mirrors.each { |m| STORAGE_MIRRORS << m.to_s unless STORAGE_MIRRORS.include?(m.to_s) } unless mirrors.nil?
    nil
  end

  def self.app
    APP
  end

  def self.config
    CONFIG
  end

  # TERM or INT arrived (see Native.rusp_signals_install), or the
  # program asked ($rusp_stopping).
  def self.stopping?
    $rusp_stopping || Native.rusp_sig_stop != 0
  end

  # HUP arrived: the supervisor re-executes itself (zero-downtime reload).
  def self.reload_requested?
    $rusp_reload || Native.rusp_sig_reload != 0
  end

  def self.reload_done
    $rusp_reload = false
    Native.rusp_sig_reload_clear
  end

  # After the boot check of an interpreted reload: a no-op here; development
  # builds redefine it (rusp/server/dev_loop: the error page shows a failure).
  #: (bool) -> void
  def self.dev_reload_checked(ok)
    nil
  end

  def self.threaded?
    false
  end

  # Shared-state lock. A no-op in the default single-threaded workers;
  # rusp/threads replaces it with a real (reentrant) lock.
  def self.synchronize
    yield
  end

  # Whether the app has a database (rusp/record is compiled in): only then
  # is there anything to set up in a child before the workers fork.
  def self.database?
    defined?(Rusp::DB) ? true : false
  end

  # connected_to's routing (role, database, shard, prevent_writes) is
  # per process; a streaming action's fiber takes it along across its
  # parks (Rusp::LiveStream#resume_fiber). rusp/record/multi_db replaces
  # these; without it there is nothing to carry.
  #: () -> Array[String]
  def self.db_route_state
    a = [""]
    a.pop
    a
  end

  #: (Array[String]) -> void
  def self.db_route_restore(state)
    nil
  end

  # Rusp::DB.readonly? (config/app.rb, DATABASE_READONLY=1) when the app
  # has a database.
  def self.database_readonly?
    if defined?(Rusp::DB)
      Rusp::DB.readonly?
    else
      false
    end
  end

  # Extension points: rusp/record and rusp/jobs redefine these.
  def self.boot_database(migrate)
    0
  end

  # What `bin/<app> db:migrate` says when nothing was pending (rusp/record
  # redefines it with the app's migrations).
  #: () -> String
  def self.nothing_to_migrate
    "Nothing to migrate: the app has no database"
  end

  # What a writable database's boot_database runs last (rusp/jobs: the job
  # tables). A plain redefinition, not an alias chain (see DB.sql_ran).
  def self.after_boot_database
    nil
  end

  # Windows: the server as a supervised child process (rusp/server/windows,
  # which a Windows build loads, redefines it); exits there when it is done.
  def self.windows_supervise(cfg)
    false
  end

  # Worker processes when RUSP_WORKERS is not set: one per core
  # (rusp/record runs more for a PostgreSQL/MySQL app, whose workers
  # spend part of each request waiting on their database socket). In
  # development one web worker (dev_workers?).
  def self.default_workers
    return 1 if dev_workers?
    Native.rusp_ncpu
  end

  # Development: one web worker unless RUSP_WORKERS says otherwise. Every
  # worker under `rusp server` holds its own copy of the interpreted
  # program's heap (tens of MB each), and a page served by one worker
  # reloads as fast as by eight.
  #: () -> bool
  def self.dev_workers?
    ENV["RUSP_ENV"].to_s == "development"
  end

  # The boot log's line about a server database (rusp/record): where it
  # is, how many workers, whether queries park.
  #: (Rusp::Config) -> String
  def self.db_banner(cfg)
    $rusp_db_banner
  end

  def self.jobs_enabled?
    false
  end

  # The job runner (rusp/jobs redefines these): start it with the
  # workers? -- or only once a worker asks (jobs_runner_requested?).
  # jobs_listen runs in the master before the database child;
  # jobs_waiting? runs in that child; jobs_before_exec before a reload.
  def self.jobs_runner_at_boot?
    jobs_enabled?
  end

  def self.jobs_runner_requested?
    false
  end

  def self.jobs_listen
    nil
  end

  def self.jobs_waiting?
    false
  end

  def self.jobs_before_exec(runner_started)
    nil
  end

  # The lazily started job runner's flags, for the lean master's hand-off
  # (rusp/jobs redefines these).
  def self.jobs_lazy?
    false
  end

  #: (bool) -> void
  def self.jobs_lazy!(on)
    nil
  end

  def self.jobs_listening?
    false
  end

  # Called in the master before each fork (rusp/record closes its
  # database connection, which a child must not inherit).
  def self.before_fork
    nil
  end

  # Called in the master on each turn of its supervision loop (every
  # ~50 ms), with the monotonic clock in ms: periodic work that must not
  # run on a worker's event loop (rusp/record checkpoints the SQLite WAL
  # here).
  def self.master_tick(now_ms)
    nil
  end

  # A solo process (lib/rusp/server/lean_master.rb) has no master to run
  # master_tick: its event loop calls this on a quiet tick instead
  # (rusp/record checkpoints the SQLite WAL it wrote since the last one).
  def self.solo_tick(now_ms)
    nil
  end

  # The WAL checkpointer (rusp/record redefines these for a writable
  # SQLite database): whether the supervision tree has one, and its loop
  # when it runs as a process of its own (RUSP_CHECKPOINTER=process; by
  # default master_tick does the work inside the master).
  def self.checkpointer?
    false
  end

  def self.run_checkpointer
    nil
  end

  # What the lean master (lib/rusp/server/lean_master.rb) watches to know
  # when the checkpointer has work: the WAL's path ("" none), and how often
  # it looks (ms).
  def self.checkpoint_wal
    ""
  end

  def self.checkpoint_ms
    0
  end

  # Around each controller action (Controller#rusp_process): rusp/record
  # gives a GET's reads one SQLite read transaction.
  def self.request_begin(get)
    nil
  end

  def self.request_done
    nil
  end

  # The event loop's pass and the read snapshot it lets its requests
  # share (rusp/record replaces read_end): the loop sets $rusp_read_pass
  # while it serves what one wake-up brought, and calls read_end, while
  # $rusp_read_open, before it reads a socket and when the pass ends.
  $rusp_read_pass = false
  $rusp_read_open = false

  def self.read_end
    $rusp_read_open = false
    nil
  end

  # Called in a worker or the job runner after it has drained, just before
  # it exits (rusp/record closes its database connection, so SQLite
  # checkpoints the WAL and the next process to open the file finds it
  # clean instead of having to recover the wal-index).
  def self.child_exiting
    nil
  end

  def self.run_job_runner
    nil
  end

  # In C (lib/rusp/server/native.rb): no Ruby `trap`, which would make Spinel
  # copy every String passed to C.
  # `rusp server` from the app's preloader (cli/preload_server.rb): the app
  # loaded and booted up to its socket, waiting for the command. The line
  # it reads is what the command chose, tab-separated NAME=value (PORT,
  # HOST, RUSP_LOG_COLOR); an empty one (the preloader let it go) ends it.
  #: (untyped, bool) -> void
  def self.hold(cfg, dev)
    ENV.delete("RUSP_HOLD")
    # The database set up while it waits, in a child as the boot step would
    # (the master never opens SQLite), when that applies no migration and
    # finds no queued job: the same setup, done before the command. (The
    # preloader lets this process go if the databases change meanwhile.)
    if $rusp_db_step != 0 || $rusp_db_setup != 0
      migrate = $rusp_db_step == 1 || $rusp_db_setup == 1
      pid = Process.fork do
        code = 3
        begin
          unless tasks_pending?
            boot_database(migrate)
            code = jobs_waiting? ? 3 : 0
          end
        rescue => e
          code = 3 # (left to the boot step after the command, which reports it)
        end
        exit!(code)
      end
      _, st = Process.wait2(pid)
      if !st.signaled? && st.exitstatus == 0
        $rusp_db_step = 0
        $rusp_db_setup = 0
      end
    end
    $stdout.puts "rusp:held" # (the preloader's fork waits for this line)
    $stdout.flush
    go = $stdin.gets.to_s.chomp
    exit(0) if go.empty?
    go.split("\t").each do |kv|
      k, v = kv.split("=", 2)
      ENV[k.to_s] = v.to_s unless k.to_s.empty?
    end
    cfg.port = ENV["PORT"].to_i unless ENV["PORT"].to_s.empty?
    cfg.host = ENV["HOST"].to_s unless ENV["HOST"].to_s.empty?
    RequestLog.boot(APP.log_requests, dev) # (the colour: the command's terminal, not the preloader's pipe)
  end

  def self.install_signal_handlers
    Native.rusp_signals_install
  end

  # Leveled, optionally JSON (see rusp/logging).
  def self.log(msg)
    Logging.write(Logging::INFO, msg)
  end

  # An invariant of this process broke (a corrupted cache, an impossible
  # state): the process ends -- past every request's rescue -- and the
  # supervisor replaces it with a fresh fork of the master. Requests in
  # flight on it are cut off.
  def self.crash!(reason)
    raise Crash, reason.to_s
  end

  # An exception that got past the handling of its connection, or out of
  # the event loop: logged, and counted against the worker's error budget.
  def self.log_escape(e, context)
    $rusp_escapes += 1
    RequestLog.abandon unless $rusp_rl.nil? # (the request it escaped from logs what it had)
    log_error(e, context)
  end

  def self.log_error(e, context)
    count_error(e, context)
    bt = (e.backtrace || []).first(5).join("\n    ")
    Logging.write(Logging::ERROR, "#{context}: #{e.class}: #{e.message}\n    #{bt}")
  end

  # An error counted (the worker's error count, telemetry) without a log
  # line of its own: a logged request writes it after its Completed line.
  def self.count_error(e, context)
    $rusp_errors += 1
    Telemetry.error_seen(e, context) if $rusp_telemetry # telemetry hook: grouped errors, failed trace
    nil
  end

  # Boots the app and serves until SIGTERM/SIGINT.
  #
  #   RUSP_WORKERS=N   worker processes under a supervisor (default: one
  #                     per core; 0 serves in this process, no supervisor)
  #   RUSP_THREADS=N   event loops per worker (default 1; 0 = one per core)
  #   RUSP_ENV=development  log every request, show exception details
  #   PORT, HOST        where to listen (default 127.0.0.1:3000)
  JOBS_WAITING_STATUS = 3

  # The listening socket (and RUSP_PORTS' others); < 0, logged, when it
  # cannot be opened.
  #: (Rusp::Config) -> Integer
  def self.open_listener(cfg)
    lfd = Native.rusp_listen(cfg.host, cfg.port, cfg.backlog)
    if lfd < 0
      log("cannot listen on #{cfg.host}:#{cfg.port} (#{Rusp.listen_error(lfd)})")
      return lfd
    end
    extra_listeners(cfg, false) # RUSP_PORTS (server.rb)
    lfd
  end

  # Why Native.rusp_listen refused (its negative answer).
  #: (Integer) -> String
  def self.listen_error(code)
    return "another server is already listening there" if code == -5
    return "address in use or not permitted" if code == -3
    "error #{code}"
  end

  def self.boot_database_in_child(migrate)
    pid = Process.fork do
      code = 0
      begin
        boot_database(migrate)
        code = JOBS_WAITING_STATUS if jobs_waiting? # queued jobs: start the job runner with the workers
      rescue => e
        log_error(e, "database setup")
        code = 1
      end
      exit!(code)
    end
    _, st = Process.wait2(pid)
    if !st.signaled? && st.exitstatus == JOBS_WAITING_STATUS
      $rusp_jobs_waiting = true
      return
    end
    return if st.success?
    log("database setup failed (#{st.signaled? ? "signal #{st.termsig}" : "status #{st.exitstatus}"}); not starting")
    exit(1)
  end

  # The secret's warnings and the "listening on" line: logged by the
  # master once its first worker is forked (Supervisor#run), or before a
  # lone process starts serving.
  # In development (text logs, not a reload) it is the block `rusp server`
  # shows under its own boot lines: version, environment, pid, the address,
  # how to stop.
  def self.boot_log(cfg)
    Rusp.check_secret
    if Rusp.env.development? && !Logging.json? && ENV["RUSP_OLD_PIDS"].to_s.empty?
      puts "* Rusp #{VERSION} (#{[cfg.workers, 1].max} worker(s) x #{cfg.threads} event loops, #{APP.router.routes.size} routes)\n" \
           "*  Environment: #{Rusp.env}\n*          PID: #{Native.rusp_getpid}\n" \
           "* Listening on http://#{cfg.host}:#{cfg.port}\nUse Ctrl-C to stop"
    else
      log(boot_line(cfg))
    end
    b = Rusp.db_banner(cfg)
    log(b) unless b.empty?
    $stdout.flush
  end

  #: (Rusp::Config) -> String
  def self.boot_line(cfg)
    "Rusp #{VERSION} listening on http://#{cfg.host}:#{cfg.port} " \
      "(#{[cfg.workers, 1].max} worker(s) x #{cfg.threads} event loops, #{APP.router.routes.size} routes)"
  end

  def self.run(port: nil, host: nil)
    cfg = CONFIG
    # A single-loop worker needs one OS thread, not one per core: re-exec
    # once with the Spinel runtime sized for that (it reads SPINEL_WORKERS
    # at startup). This takes each worker from ~15 MB to ~6 MB resident.
    if ENV["SPINEL_WORKERS"].nil? && cfg.threads == 1 && Rusp.threaded?
      ENV["SPINEL_WORKERS"] = "1"
      begin
        exec([$0, $0], *ARGV) # argv form: no shell, so paths with spaces work
      rescue SystemCallError
        nil # could not re-exec (e.g. $0 not a path): run as we are
      end
    end
    cfg.port = port unless port.nil?
    cfg.host = host unless host.nil?
    # A certificate given to a binary without TLS would be served as plain
    # HTTP by an operator who believes TLS is on. (db: commands run in the
    # tasks binary with the server's environment: not refused there.)
    if !$rusp_tls_built && (!ENV["RUSP_TLS_CERT"].to_s.empty? || !ENV["RUSP_TLS_KEY"].to_s.empty?) &&
       ARGV.none? { |a| a.to_s.start_with?("db:") }
      cfg.errors << "this binary was built without TLS; rebuild with RUSP_TLS=1 (or config.tls_certificate), or unset RUSP_TLS_CERT"
    end
    unless cfg.errors.empty?
      # (before anything starts: a reload's --check fails too, and the
      # running version keeps serving)
      cfg.errors.each { |e| log("cannot start: #{e}") }
      exit(CONFIG_ERROR_STATUS)
    end
    return Supervision.command(ARGV) if Supervision.command?(ARGV) # bin/<app> supervisor
    log("RUSP_PARK=1 ignored: this binary was built without parked requests (rusp build found no park point; rebuild with RUSP_COROUTINES=1)") if !RUSP_COROUTINES && ENV["RUSP_PARK"] == "1"
    dev = ENV["RUSP_ENV"] == "development"
    # RUSP_LOG / RUSP_SHOW_EXCEPTIONS (config.log_requests / show_exceptions) override the environment's default
    APP.log_requests = ENV["RUSP_LOG"] == "1" || (dev && ENV["RUSP_LOG"] != "0")
    APP.show_exceptions = ENV["RUSP_SHOW_EXCEPTIONS"] == "1" || (dev && ENV["RUSP_SHOW_EXCEPTIONS"] != "0")
    RequestLog.boot(APP.log_requests, dev) # what a request logs, and how
    Rusp.credentials_boot_check # config.require_master_key: no key, no boot
    APP.boot!
    if !RUSP_WEBSOCKETS && APP.cable_enabled
      # (rusp build found no `cable` route in the program's sources)
      log("this binary was built without WebSocket support, but the routes register a `cable` endpoint; rebuild with RUSP_WEBSOCKETS=1 rusp build")
      exit(1)
    end
    # About to serve: settle the secret now (every worker shares it), and
    # log its warnings with the boot line once the first worker is forked
    # (boot_log): the first log line costs ~0.5 ms (local time zone, the
    # secrets filter) that need not delay the first response.
    serving = !(ARGV.include?("--check") || ARGV.include?("routes") || ARGV[0] == "config" || ARGV.include?("db:migrate") || Maintenance.command?(ARGV))
    # No secret in production: refuse to serve (and a reload's --check
    # refuses the new program), as sessions, signed cookies and tokens
    # signed with a secret made at boot break on every restart.
    # (db: commands and a static export sign nothing that outlives them.)
    if (serving || ARGV.include?("--check")) && ARGV.none? { |a| a.to_s.start_with?("db:") } && ARGV[0] != "export" &&
       Rusp.secret_missing?
      log("cannot start: SECRET_KEY_BASE is not set for the #{ENV["RUSP_ENV"] || "production"} environment. Set SECRET_KEY_BASE " \
          "to 64 or more random hex characters (openssl rand -hex 64), or secret_key_base in the encrypted credentials " \
          "(config/credentials.yml.enc with RUSP_MASTER_KEY); SECRET_KEY_BASE_DUMMY=1 uses a random one per boot (for tests " \
          "and benchmarks: sessions and signed cookies do not survive a restart)")
      exit(CONFIG_ERROR_STATUS)
    end
    if serving
      Rusp.secret
    else
      Rusp.check_secret unless ARGV.include?("--check") || ARGV.include?("routes") || ARGV[0] == "config"
    end
    if ARGV.include?("routes")
      puts APP.routes_table
      return
    end
    if ARGV[0] == "config" # the settings and where each came from (rusp/support/environment)
      Rusp.print_configuration
      return
    end
    return Maintenance.command(ARGV) if Maintenance.command?(ARGV) # bin/<app> down / up
    return if ARGV.include?("--check") # booted: routes, controllers, callbacks resolve
    if ARGV.include?("db:migrate")
      # The preloader's background check (cli/preload.rb): applies nothing;
      # says what db:migrate would say only when nothing is pending on the
      # one SQLite database, else exits 3
      exit(3) if ENV["RUSP_MIGRATE_DRY"].to_s == "1" && (!RUSP_DB_TASKS || DB.kind != 0 || !db_command.empty? || tasks_pending?)
      n = boot_database(true)
      if n == 0
        puts Rusp.nothing_to_migrate
      elsif !$rusp_migrate_say # (each one printed itself)
        puts "#{n} migration(s) applied"
      end
      # Under the preloader (cli/preload.rb): what the next db:migrate will
      # say, all being applied now, for it to answer at once
      next_file = ENV["RUSP_MIGRATE_NEXT"].to_s
      if !next_file.empty? && n > 0 && RUSP_DB_TASKS && DB.kind == 0 && db_command.empty? && version_arg < 0 && !tasks_pending?
        File.write(next_file, Rusp.nothing_to_migrate + "\n")
      end
      return
    end
    windows_supervise(cfg) # (returns only on POSIX, or with RUSP_WORKERS=0)
    # Pending migrations (and the job tables, search indexes) are set up
    # once, before any worker forks -- in a short-lived child when there
    # will be workers, so the master itself never opens SQLite. On macOS,
    # the system SQLite initializes Apple's logging (os_signpost), which
    # is not safe to inherit across fork(): children of a master that had
    # opened a database crashed (SIGSEGV) on their own first open.
    cfg.workers = Rusp.default_workers if cfg.workers < 0
    migrate = ENV["RUSP_MIGRATE"] != "0"
    if cfg.workers > 0
      jobs_listen # before the queue is looked at: an enqueue after this wakes the master
      # (no database, or a read-only one with no db: command to run: no
      # child to fork and wait for before the socket opens -- boot_database
      # does nothing for a read-only database)
      no_db_command = ARGV.none? { |a| a.to_s.start_with?("db:") }
      if database? && !(database_readonly? && no_db_command)
        if no_db_command && !jobs_enabled? && (cfg.min_workers >= 0 || ENV["RUSP_WORKERS"].to_s.empty?)
          # On-demand workers, and the default pool (which forks the rest as
          # soon as worker 0 serves): worker 0 sets the database up before it
          # serves (Supervisor#spawn), and no other worker starts until it
          # does -- one fork and one database open fewer on the way to the
          # first response than a setup child of its own. (Where the
          # supervisor starts several workers at once, it runs this as the
          # database boot step instead.)
          $rusp_db_setup = migrate ? 1 : 2
        elsif no_db_command
          # the supervision tree's first boot step (system/database)
          $rusp_db_step = migrate ? 1 : 2
        else
          boot_database_in_child(migrate)
        end
      end
    else
      boot_database(migrate)
    end
    # After a SIGHUP reload the listening socket is inherited, not opened.
    # Under the master it is opened last (Supervisor: just before the
    # first worker forks), so nothing connects to a half-started app.
    inherited = ENV["RUSP_LISTEN_FD"].to_s
    ENV.delete("RUSP_LISTEN_FD")
    cfg.workers = Rusp.default_workers if cfg.workers < 0
    cfg.threads = Native.rusp_ncpu if cfg.threads <= 0
    lfd = inherited.empty? ? -1 : inherited.to_i
    extra_listeners(cfg, true) unless inherited.empty? # RUSP_PORTS (server.rb)
    install_signal_handlers
    hold(cfg, dev) if ENV["RUSP_HOLD"].to_s == "1"
    if cfg.workers <= 0
      Supervision.run_steps_here if RUSP_SUPERVISION_TREE
      if lfd < 0
        lfd = open_listener(cfg)
        exit(1) if lfd < 0
      end
      boot_log(cfg)
      if RUSP_SUPERVISION_TREE
        children = SUPERVISED.count { |sp| !sp.is_step }
        log("#{children} supervised child(ren) (Rusp.supervise) not started: they need the master (RUSP_WORKERS > 0)") if children > 0
      end
      Server.new(APP, lfd, cfg).run
    else
      Supervisor.new(APP, lfd, cfg).run
    end
    if $rusp_db_setup_failed
      log("database setup failed; not starting")
      exit(1)
    end
    log("shut down cleanly")
  end
end
