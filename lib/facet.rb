# Facet: a Rails-flavoured web framework that Spinel compiles to one
# native executable. See README.md.
require_relative "facet/crypto/base64"
require_relative "facet/crypto/digest"
require_relative "facet/crypto/secure_random"
require_relative "facet/support/json"
require_relative "facet/support/rails_compat"
require_relative "facet/server/native"
require_relative "facet/server/memory" # the runtime's memory defaults, footprint reading
require_relative "facet/server/params"
require_relative "facet/controller/uploads"
require_relative "facet/crypto/aes_gcm"
require_relative "facet/server/request"
require_relative "facet/server/response"
require_relative "facet/routing/router"
require_relative "facet/controller/controller"
require_relative "facet/controller/web"
require_relative "facet/view/form_builder"
require_relative "facet/cable/cable"
require_relative "facet/controller/api"
require_relative "facet/controller/middleware"
require_relative "facet/controller/app"
require_relative "facet/server/server"
require_relative "facet/support/logging"
require_relative "facet/support/maintenance"
require_relative "facet/routing/redirect_controller"
require_relative "facet/view/i18n"
require_relative "facet/view/helpers"
require_relative "facet/view/turbo"
require_relative "facet/view/live"
require_relative "facet/telemetry/telemetry" # telemetry: events, metrics, traces (off unless enabled)

# Facet implements these itself (lib/facet/{json,base64,digest,secure_random}.rb,
# Ruby over OS APIs, no Spinel packages); application code reaches them
# under the names it knows.
JSON = Facet::JSON
Base64 = Facet::Base64
Digest = Facet::Digest
SecureRandom = Facet::SecureRandom

$facet_stopping = false
$facet_jobs_waiting = false
$facet_reload = false
$facet_hub_fd = -1
$facet_loop = nil

module Facet
  VERSION = "0.1.0"
  APP = App.new
  CONFIG = Config.new

  # Facet.routes do
  #   root "pages#home"
  #   resources :posts
  # end
  def self.routes(&block)
    APP.router.draw(&block)
  end

  # config/app.rb: Facet.storage_service :s3 (or :disk) compiles the S3
  # service in (facet/storage/s3) and makes it the default;
  # FACET_STORAGE_SERVICE overrides it at run time.
  def self.storage_service(name)
    $facet_storage_service = name.to_s
  end

  def self.app
    APP
  end

  def self.config
    CONFIG
  end

  # TERM or INT arrived (see Native.facet_signals_install), or the
  # program asked ($facet_stopping).
  def self.stopping?
    $facet_stopping || Native.facet_sig_stop != 0
  end

  # HUP arrived: the supervisor re-executes itself (zero-downtime reload).
  def self.reload_requested?
    $facet_reload || Native.facet_sig_reload != 0
  end

  def self.reload_done
    $facet_reload = false
    Native.facet_sig_reload_clear
  end

  def self.threaded?
    false
  end

  # Shared-state lock. A no-op in the default single-threaded workers;
  # facet/threads replaces it with a real (reentrant) lock.
  def self.synchronize
    yield
  end

  # Whether the app has a database (facet/record is compiled in): only then
  # is there anything to set up in a child before the workers fork.
  def self.database?
    defined?(Facet::DB) ? true : false
  end

  # Facet::DB.readonly? (config/app.rb, DATABASE_READONLY=1) when the app
  # has a database.
  def self.database_readonly?
    if defined?(Facet::DB)
      Facet::DB.readonly?
    else
      false
    end
  end

  # Extension points: facet/record and facet/jobs redefine these.
  def self.boot_database(migrate)
    0
  end

  # Worker processes when FACET_WORKERS is not set: one per core
  # (facet/record runs more for a PostgreSQL/MySQL app, whose workers
  # spend part of each request waiting on their database socket).
  def self.default_workers
    Native.facet_ncpu
  end

  def self.jobs_enabled?
    false
  end

  # The job runner (facet/jobs redefines these): start it with the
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

  # Called in the master before each fork (facet/record closes its
  # database connection, which a child must not inherit).
  def self.before_fork
    nil
  end

  # Called in the master on each turn of its supervision loop (every
  # ~50 ms), with the monotonic clock in ms: periodic work that must not
  # run on a worker's event loop (facet/record checkpoints the SQLite WAL
  # here).
  def self.master_tick(now_ms)
    nil
  end

  # Around each controller action (Controller#facet_process): facet/record
  # gives a GET's reads one SQLite read transaction.
  def self.request_begin(get)
    nil
  end

  def self.request_done
    nil
  end

  # Called in a worker or the job runner after it has drained, just before
  # it exits (facet/record closes its database connection, so SQLite
  # checkpoints the WAL and the next process to open the file finds it
  # clean instead of having to recover the wal-index).
  def self.child_exiting
    nil
  end

  def self.run_job_runner
    nil
  end

  # In C (lib/facet/server/native.rb): no Ruby `trap`, which would make Spinel
  # copy every String passed to C.
  def self.install_signal_handlers
    Native.facet_signals_install
  end

  # Leveled, optionally JSON (see facet/logging).
  def self.log(msg)
    Logging.write(Logging::INFO, msg)
  end

  def self.log_error(e, context)
    Telemetry.error_seen(e, context) if $facet_telemetry # telemetry hook: grouped errors, failed trace
    bt = (e.backtrace || []).first(5).join("\n    ")
    Logging.write(Logging::ERROR, "#{context}: #{e.class}: #{e.message}\n    #{bt}")
  end

  # Boots the app and serves until SIGTERM/SIGINT.
  #
  #   FACET_WORKERS=N   worker processes under a supervisor (default: one
  #                     per core; 0 serves in this process, no supervisor)
  #   FACET_THREADS=N   event loops per worker (default 1; 0 = one per core)
  #   FACET_ENV=development  log every request, show exception details
  #   PORT, HOST        where to listen (default 127.0.0.1:3000)
  JOBS_WAITING_STATUS = 3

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
      $facet_jobs_waiting = true
      return
    end
    return if st.success?
    log("database setup failed (#{st.signaled? ? "signal #{st.termsig}" : "status #{st.exitstatus}"}); not starting")
    exit(1)
  end

  # The secret's warnings and the "listening on" line: logged by the
  # master once its first worker is forked (Supervisor#run), or before a
  # lone process starts serving.
  def self.boot_log(cfg)
    Facet.check_secret
    log("Facet #{VERSION} listening on http://#{cfg.host}:#{cfg.port} " \
        "(#{[cfg.workers, 1].max} worker(s) x #{cfg.threads} event loops, #{APP.router.routes.size} routes)")
    $stdout.flush
  end

  def self.run(port: nil, host: nil)
    cfg = CONFIG
    # A single-loop worker needs one OS thread, not one per core: re-exec
    # once with the Spinel runtime sized for that (it reads SPINEL_WORKERS
    # at startup). This takes each worker from ~15 MB to ~6 MB resident.
    if ENV["SPINEL_WORKERS"].nil? && cfg.threads == 1 && Facet.threaded?
      ENV["SPINEL_WORKERS"] = "1"
      begin
        exec([$0, $0], *ARGV) # argv form: no shell, so paths with spaces work
      rescue SystemCallError
        nil # could not re-exec (e.g. $0 not a path): run as we are
      end
    end
    cfg.port = port unless port.nil?
    cfg.host = host unless host.nil?
    dev = ENV["FACET_ENV"] == "development"
    APP.log_requests = dev || ENV["FACET_LOG"] == "1"
    APP.show_exceptions = dev
    APP.boot!
    if !FACET_WEBSOCKETS && APP.cable_enabled
      # (facet build found no `cable` route in the program's sources)
      log("this binary was built without WebSocket support, but the routes register a `cable` endpoint; rebuild with FACET_WEBSOCKETS=1 facet build")
      exit(1)
    end
    # About to serve: settle the secret now (every worker shares it), and
    # log its warnings with the boot line once the first worker is forked
    # (boot_log): the first log line costs ~0.5 ms (local time zone, the
    # secrets filter) that need not delay the first response.
    serving = !(ARGV.include?("--check") || ARGV.include?("routes") || ARGV.include?("db:migrate") || Maintenance.command?(ARGV))
    if serving
      Facet.secret
    else
      Facet.check_secret unless ARGV.include?("--check") || ARGV.include?("routes")
    end
    if ARGV.include?("routes")
      puts APP.routes_table
      return
    end
    return Maintenance.command(ARGV) if Maintenance.command?(ARGV) # bin/<app> down / up
    return if ARGV.include?("--check") # booted: routes, controllers, callbacks resolve
    if ARGV.include?("db:migrate")
      n = boot_database(true)
      puts "#{n} migration(s) applied"
      return
    end
    # Pending migrations (and the job tables, search indexes) are set up
    # once, before any worker forks -- in a short-lived child when there
    # will be workers, so the master itself never opens SQLite. On macOS,
    # the system SQLite initializes Apple's logging (os_signpost), which
    # is not safe to inherit across fork(): children of a master that had
    # opened a database crashed (SIGSEGV) on their own first open.
    cfg.workers = Facet.default_workers if cfg.workers < 0
    migrate = ENV["FACET_MIGRATE"] != "0"
    if cfg.workers > 0
      jobs_listen # before the queue is looked at: an enqueue after this wakes the master
      # (no database, or a read-only one with no db: command to run: no
      # child to fork and wait for before the socket opens -- boot_database
      # does nothing for a read-only database)
      boot_database_in_child(migrate) if database? && !(database_readonly? && ARGV.none? { |a| a.to_s.start_with?("db:") })
    else
      boot_database(migrate)
    end
    # After a SIGHUP reload the listening socket is inherited, not opened.
    inherited = ENV["FACET_LISTEN_FD"].to_s
    ENV.delete("FACET_LISTEN_FD")
    lfd = inherited.empty? ? Native.facet_listen(cfg.host, cfg.port, cfg.backlog) : inherited.to_i
    if lfd < 0
      log("cannot listen on #{cfg.host}:#{cfg.port} (#{lfd == -3 ? "address in use or not permitted" : "error #{lfd}"})")
      exit(1)
    end
    extra_listeners(cfg, !inherited.empty?) # FACET_PORTS (server.rb)
    cfg.workers = Facet.default_workers if cfg.workers < 0
    cfg.threads = Native.facet_ncpu if cfg.threads <= 0
    install_signal_handlers
    if cfg.workers <= 0
      boot_log(cfg)
      Server.new(APP, lfd, cfg).run
    else
      Supervisor.new(APP, lfd, cfg).run
    end
    log("shut down cleanly")
  end
end
