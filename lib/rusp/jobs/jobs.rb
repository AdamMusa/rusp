# Background jobs, durable in SQLite.
#
#   class WelcomeEmailJob < Rusp::Job
#     queue_as :mailers                 # named queue (default "default")
#     queue_with_priority 10            # lower runs first (default 0)
#     unique_for 60                     # drop duplicates (same args) for 60 s
#     retry_on Net::ReadTimeout, wait: :exponentially_longer, attempts: 8
#     discard_on Rusp::RecordNotFound
#     retry_on attempts: 5              # every other error
#     before_perform :log_start         # or a block: before_perform { |job| ... }
#     after_perform { |job| Rusp.log("sent #{job.arguments["user_id"]}") }
#
#     def perform(args)
#       user = User.find(args["user_id"])
#       ...
#     end
#   end
#
#   WelcomeEmailJob.perform_later("user_id" => user.id)
#   WelcomeEmailJob.set(wait: 60).perform_later(...)
#   WelcomeEmailJob.set(wait_until: Time.now + 3600, queue: :low, priority: 5).perform_later(...)
#
# Jobs run in their own process under the supervisor, so a job that
# crashes, leaks or hangs never touches the processes serving requests.
# A failed job is retried with backoff, then kept as failed ("dead") until
# it is retried or discarded (see the /rusp/jobs dashboard). The same
# process runs the scheduler (rusp/scheduler), queued event listeners
# and the presence sweeper: they register RUNNER_HOOKS.
require_relative "../server/peer" # development's /rusp/jobs: clients on this machine only
$rusp_jobs_history = false # finished jobs kept for the job monitor (gem rusp_jobs's monitor.rb sets it)

module Rusp
  JOB_CLASSES = []
  JOB_RETRIES = {}
  JOB_QUEUES = {}
  JOB_PRIORITIES = {}
  JOB_UNIQUE = {}
  JOB_RULES = []
  JOB_CALLBACKS = []
  # Procs the job runner calls on every pass of its loop (each throttles
  # itself): the scheduler, the presence sweeper, cache expiry.
  RUNNER_HOOKS = []
  # How many of them are no reason to start a runner at boot (the SQLite
  # cache's sweep unless the cache is SQLite's: jobs_runner_at_boot?).
  $rusp_runner_quiet_hooks = 0
  # Procs it also calls but that are no reason to run it: the runner's own
  # telemetry (an app with no jobs and nothing else for the runner to do
  # has no runner process to report on).
  RUNNER_RIDERS = []

  # A queue other than the database's (an integration's, e.g. Redis):
  # subclass this and register an instance by name at load time; config/app.rb
  # picks it with Rusp.job_queue :name (RUSP_JOBS_ADAPTER overrides, and
  # "database" goes back to the built-in queue). The Rusp::Job API, retries,
  # batches and the runner stay the same.
  class JobQueue
    # Enqueues; answers the job id (0 for a dropped unique duplicate).
    def push(class_name, args, run_at, queue, priority, unique)
      0
    end

    # Claims and runs one due job; false when there was none.
    #: () -> bool
    def work_one
      false
    end

    # At runner start: jobs a dead runner held go back to the queue.
    def recover
      nil
    end
  end

  JOB_QUEUE_ADAPTERS = {} # name -> Rusp::JobQueue
  $rusp_job_queue = "" # "" = the database queue

  #: (String, Rusp::JobQueue) -> void
  def self.register_job_queue(name, queue)
    JOB_QUEUE_ADAPTERS[name.to_s] = queue
    nil
  end

  # config/app.rb: Rusp.job_queue :redis (or :database, the default).
  def self.job_queue(name)
    n = ENV["RUSP_JOBS_ADAPTER"].to_s
    n = name.to_s if n.empty?
    if n == "database" || n.empty?
      $rusp_job_queue = ""
      return nil
    end
    raise ArgumentError, "job_queue: :#{n} is not compiled in (database, #{JOB_QUEUE_ADAPTERS.keys.join(", ")})" unless JOB_QUEUE_ADAPTERS.key?(n)
    $rusp_job_queue = n
    nil
  end
  # Which queues the runner works, in order; "*" = every other queue.
  # RUSP_QUEUES="critical,default,*" overrides.
  JOB_QUEUE_ORDER = []

  WAIT_DEFAULT = -2     # 2**attempts seconds (the historical default)
  WAIT_POLYNOMIAL = -1  # attempts**4 + 2 seconds (wait: :polynomially_longer)

  class JobRule
    attr_reader :owner, :kind, :error, :attempts, :wait

    def initialize(owner, kind, error, attempts, wait)
      @owner = owner
      @kind = kind
      @error = error
      @attempts = attempts
      @wait = wait
    end
  end

  class JobCallback
    attr_reader :owner, :kind, :method_name, :block

    def initialize(owner, kind, method_name, block)
      @owner = owner
      @kind = kind
      @method_name = method_name
      @block = block
    end
  end

  class Job
    attr_accessor :arguments, :job_id, :executions, :queue_name

    # The class and its ancestors, by name: inherited settings are looked
    # up along it. `rusp build` defines it for every job class
    # (tmp/rusp/services.rb), so nothing walks classes at run time.
    RUSP_LINEAGE = ["Rusp::Job"]

    def self.rusp_lineage
      RUSP_LINEAGE
    end

    def rusp_lineage
      RUSP_LINEAGE
    end

    def self.inherited(sub)
      JOB_CLASSES << sub.name.to_s
    end

    # ---- class-level DSL -----------------------------------------------------

    def self.queue_as(queue)
      JOB_QUEUES[name.to_s] = queue.to_s
    end

    def self.queue_with_priority(priority)
      JOB_PRIORITIES[name.to_s] = priority.to_i
    end

    # A job with the same class and arguments is not enqueued again while
    # one is waiting or running, for at most `seconds`.
    # perform_later answers 0 for a dropped duplicate.
    def self.unique_for(seconds)
      JOB_UNIQUE[name.to_s] = seconds.to_i
    end

    # retry_on attempts: 5                       -> every error (default 5)
    # retry_on Timeout, wait: 10, attempts: 3    -> this error class only
    # wait: seconds, :exponentially_longer or :polynomially_longer
    def self.retry_on(*errors, wait: nil, attempts: 5)
      w = if wait.nil? then errors.empty? ? WAIT_DEFAULT : 3
          elsif wait.is_a?(Symbol) then WAIT_POLYNOMIAL
          else wait.to_i
          end
      if errors.empty?
        JOB_RETRIES[name.to_s] = attempts.to_i
        JOB_RULES << JobRule.new(name.to_s, "default", nil, attempts.to_i, w) unless w == WAIT_DEFAULT
      else
        errors.each { |e| JOB_RULES << JobRule.new(name.to_s, "retry", e, attempts.to_i, w) }
      end
    end

    # The job is dropped (not retried, not kept) when it raises one of these.
    def self.discard_on(*errors)
      errors.each { |e| JOB_RULES << JobRule.new(name.to_s, "discard", e, 0, 0) }
    end

    def self.before_perform(*names, &block)
      names.each { |n| JOB_CALLBACKS << JobCallback.new(name.to_s, "before", n.to_s, nil) }
      JOB_CALLBACKS << JobCallback.new(name.to_s, "before", "rusp_block", block) if block
    end

    def self.after_perform(*names, &block)
      names.each { |n| JOB_CALLBACKS << JobCallback.new(name.to_s, "after", n.to_s, nil) }
      JOB_CALLBACKS << JobCallback.new(name.to_s, "after", "rusp_block", block) if block
    end

    def self.max_attempts
      v = Jobs.lookup(JOB_RETRIES, rusp_lineage)
      v.nil? ? 5 : v.to_i
    end

    def self.queue_name
      v = Jobs.lookup(JOB_QUEUES, rusp_lineage)
      v.nil? ? "default" : v.to_s
    end

    def self.priority
      v = Jobs.lookup(JOB_PRIORITIES, rusp_lineage)
      v.nil? ? 0 : v.to_i
    end

    def self.unique_seconds
      v = Jobs.lookup(JOB_UNIQUE, rusp_lineage)
      v.nil? ? 0 : v.to_i
    end


    # ---- enqueueing ----------------------------------------------------------------

    # Answers the job id (0 when a unique job was already queued).
    # perform_later("user_id" => 1) hands perform that Hash; a job's
    # forms, perform_later(user, "note"), hand perform the same arguments
    # (a record found again by its class and id: Jobs.active_job_args).
    def self.perform_later(*args, **kw)
      Jobs.push(name.to_s, Jobs.active_job_args(args, kw), Time.now.to_i, queue_name, priority, unique_seconds)
    end

    # Runs it here and now, with callbacks (no queue, no retries).
    def self.perform_now(*args, **kw)
      job = new
      Jobs.execute(job, JSON.parse(JSON.generate(Jobs.active_job_args(args, kw))), 0, queue_name, 1)
    end

    def self.set(wait: 0, wait_until: nil, queue: nil, priority: nil)
      at = wait_until.nil? ? Time.now.to_i + wait.to_i : wait_until.to_i
      ScheduledJob.new(name.to_s, at, queue.nil? ? queue_name : queue.to_s,
                       priority.nil? ? self.priority : priority.to_i, unique_seconds)
    end

    def perform(args)
      nil
    end

    # A job's arguments: the positional ones, and the keywords (by
    # name; rusp build writes this for a perform that takes some).
    def rusp_perform_aj(a, k)
      perform(*a)
    end

    # Symbol callbacks (`before_perform :log_start`) are called through
    # this method; `rusp build` overrides it in each job class that
    # declares some, as a `case` over the literal names.
    def rusp_callback(name)
      raise Error, "#{rusp_lineage[0]}: callback #{name} is not compiled (run rusp build)"
    end

    # The rule for an error this job raised: [kind, attempts, wait].
    def rusp_rule_for(e)
      Jobs.rule_for(rusp_lineage, e)
    end
  end

  # Job class name -> a new instance. `rusp build` writes the real table
  # (tmp/rusp/services.rb) as a `case` over every job class of the app and
  # the framework; this default knows none.
  def self.rusp_job_for(name)
    nil
  end

  class ScheduledJob
    def initialize(class_name, run_at, queue, priority, unique)
      @class_name = class_name
      @run_at = run_at
      @queue = queue
      @priority = priority
      @unique = unique
    end

    def perform_later(*args, **kw)
      Jobs.push(@class_name, Jobs.active_job_args(args, kw), @run_at, @queue, @priority, @unique)
    end
  end

  module Jobs
    COLUMNS = [["queue", "TEXT NOT NULL DEFAULT 'default'"], ["priority", "INTEGER NOT NULL DEFAULT 0"],
               ["unique_key", "TEXT"], ["failed_at", "INTEGER"], ["started_at", "INTEGER"], ["backtrace", "TEXT"]]
    # Finished jobs kept for the dashboard (while telemetry is on) and the job monitor.
    DONE_KEEP = 1000

    def self.setup!
      DB.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS rusp_jobs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          class_name TEXT NOT NULL,
          args TEXT NOT NULL,
          status TEXT NOT NULL DEFAULT 'ready',
          attempts INTEGER NOT NULL DEFAULT 0,
          run_at INTEGER NOT NULL,
          last_error TEXT,
          created_at INTEGER NOT NULL
        )
      SQL
      # Columns added after the first release: databases created by an
      # older Rusp get them here.
      have = DB.columns("rusp_jobs")
      COLUMNS.each do |c|
        DB.execute("ALTER TABLE rusp_jobs ADD COLUMN #{c[0]} #{c[1]}") unless have.include?(c[0]) # rusp:disable security/sql-interpolation (column names from COLUMNS, no input)
      end
      DB.execute("CREATE INDEX IF NOT EXISTS index_rusp_jobs_ready ON rusp_jobs (status, run_at)")
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_job_locks (key TEXT PRIMARY KEY, job_id INTEGER, expires_at INTEGER NOT NULL)")
      # Paused queues (the runner skips them) and recently finished jobs.
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_job_queues (queue TEXT PRIMARY KEY, paused INTEGER NOT NULL DEFAULT 0)")
      DB.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS rusp_jobs_done (
          id INTEGER PRIMARY KEY, class_name TEXT NOT NULL, queue TEXT NOT NULL, args TEXT NOT NULL,
          attempts INTEGER NOT NULL, created_at INTEGER NOT NULL, started_at INTEGER NOT NULL, finished_at INTEGER NOT NULL
        )
      SQL
      $rusp_jobs_ready = true
    end

    def self.ensure_setup
      setup! unless $rusp_jobs_ready == true
    end

    # A class-level setting, inherited: the class's own, else its parent's.
    def self.lookup(table, lineage)
      lineage.each do |n|
        v = table[n]
        return v unless v.nil?
      end
      nil
    end

    def self.rule_for(lineage, e)
      JOB_RULES.each do |r|
        next unless r.kind != "default" && lineage.include?(r.owner) && e.is_a?(r.error)
        return [r.kind, r.attempts, r.wait]
      end
      JOB_RULES.each do |r|
        return ["retry", r.attempts, r.wait] if r.kind == "default" && lineage.include?(r.owner)
      end
      v = lookup(JOB_RETRIES, lineage)
      ["retry", v.nil? ? 5 : v.to_i, WAIT_DEFAULT]
    end

    # Compatibility: enqueue(class_name, args, wait_seconds).
    def self.enqueue(class_name, args, wait)
      push(class_name, args, Time.now.to_i + wait.to_i, "default", 0, 0)
    end

    def self.push(class_name, args, run_at, queue, priority, unique)
      unless $rusp_job_queue.empty? # an integration's queue (Rusp.job_queue)
        q = JOB_QUEUE_ADAPTERS[$rusp_job_queue]
        return q.push(class_name, args, run_at, queue, priority, unique) unless q.nil?
      end
      ensure_setup
      now = Time.now.to_i
      json = JSON.generate(args)
      key = nil
      if unique > 0
        key = class_name + ":" + json
        return 0 unless lock(key, now + unique)
      end
      DB.execute("INSERT INTO rusp_jobs (class_name, args, run_at, created_at, queue, priority, unique_key) VALUES (?, ?, ?, ?, ?, ?, ?)",
                 [class_name, json, run_at, now, queue.to_s, priority.to_i, key])
      id = DB.last_insert_row_id
      DB.execute("UPDATE rusp_job_locks SET job_id = ? WHERE key = ?", [id, key]) if key
      JobsNative.rusp_jobs_wake if $rusp_jobs_lazy # a lazily started runner: ask the master for it
      Telemetry.job_enqueued(class_name, queue.to_s) if $rusp_telemetry # telemetry hook
      RequestLog.enqueued(class_name, id, queue.to_s, json) if $rusp_rl_on
      Jobs.rusp_changed if $rusp_jobs_history # open job monitors show it (gem rusp_jobs)
      id
    end

    # A job was enqueued, started, finished or failed: gem rusp_jobs's monitor
    # redefines these (its live view renders again); no-ops without it.
    def self.rusp_changed
      nil
    end

    # (the runner's loop: a change held back by the monitor's throttle)
    def self.rusp_changed_flush
      nil
    end

    # Takes a named lock until `expires_at` (or until released). Answers
    # whether this caller got it; atomic across processes.
    def self.lock(key, expires_at)
      ensure_setup
      DB.execute("DELETE FROM rusp_job_locks WHERE key = ? AND expires_at <= ?", [key, Time.now.to_i])
      DB.execute("INSERT OR IGNORE INTO rusp_job_locks (key, job_id, expires_at) VALUES (?, 0, ?)", [key, expires_at])
      DB.changes == 1
    end

    def self.unlock(key)
      DB.execute("DELETE FROM rusp_job_locks WHERE key = ?", [key]) unless key.nil? || key.empty?
    end

    def self.counts
      out = {}
      DB.execute("SELECT status, COUNT(*) AS n FROM rusp_jobs GROUP BY status").each { |r| out[r["status"].to_s] = r["n"].to_i }
      out
    end

    # Runs `job.perform(args)` between its callbacks.
    def self.execute(job, args, id, queue, executions)
      return execute_logged(job, args, id, queue, executions) if $rusp_rl_on
      execute_unlogged(job, args, id, queue, executions)
    end

    # The same, with the request log's Performing / Performed lines (and
    # the perform.active_job event).
    def self.execute_logged(job, args, id, queue, executions)
      cname = job.rusp_lineage[0].to_s
      t0 = RequestLog.performing(cname, id, queue, args)
      begin
        result = execute_unlogged(job, args, id, queue, executions)
      rescue => e
        RequestLog.performed(cname, id, queue, t0, "#{e.class.name} (#{e.message})")
        raise e
      end
      RequestLog.performed(cname, id, queue, t0, "")
      result
    end

    def self.execute_unlogged(job, args, id, queue, executions)
      job.arguments = args
      job.job_id = id
      job.queue_name = queue
      job.executions = executions
      chain = job.rusp_lineage
      JOB_CALLBACKS.each { |cb| run_callback(job, cb) if cb.kind == "before" && chain.include?(cb.owner) }
      result = if args.is_a?(Hash) && args.key?("_aj_args")
                 kwh = args["_aj_kw"]
                 job.rusp_perform_aj(Jobs.aj_deserialize_list(args["_aj_args"]), kwh.is_a?(Hash) ? Jobs.aj_deserialize(kwh) : {})
               else
                 job.perform(args)
               end
      JOB_CALLBACKS.each { |cb| run_callback(job, cb) if cb.kind == "after" && chain.include?(cb.owner) }
      result
    end

    # What perform_later stores: a Hash given alone (or as keywords) as it
    # is, as Rusp's jobs take it; any other arguments as a list of job arguments,
    # {"_aj_args" => [...]}, a record as {"_aj_globalid" => "gid://rusp/User/1"}
    # (Symbols and Symbol keys come back as Strings).
    def self.active_job_args(args, kw)
      return kw if args.empty?
      return args[0] if args.size == 1 && kw.empty? && args[0].is_a?(Hash) && Jobs.aj_plain?(args[0])
      out = { "_aj_args" => args.map { |a| Jobs.aj_serialize(a) } }
      out["_aj_kw"] = Jobs.aj_serialize(kw) unless kw.empty?
      out
    end

    # A Hash of JSON values with no record in it.
    def self.aj_plain?(h)
      h.each_value do |v|
        return false if v.is_a?(Record)
        return false if v.is_a?(Hash) && !Jobs.aj_plain?(v)
        return false if v.is_a?(Array) && v.any? { |x| x.is_a?(Record) }
      end
      true
    end

    def self.aj_serialize(v)
      return { "_aj_globalid" => "gid://rusp/#{v.class.name}/#{v.id}" } if v.is_a?(Record)
      return v.to_s if v.is_a?(Symbol)
      return v.map { |x| Jobs.aj_serialize(x) } if v.is_a?(Array)
      if v.is_a?(Hash)
        out = {}
        v.each { |k, x| out[k.to_s] = Jobs.aj_serialize(x) }
        return out
      end
      return v.utc.strftime("%Y-%m-%dT%H:%M:%S.%6NZ") if v.is_a?(Time)
      v
    end

    def self.aj_deserialize_list(list)
      list.is_a?(Array) ? list.map { |x| Jobs.aj_deserialize(x) } : [Jobs.aj_deserialize(list)]
    end

    def self.aj_deserialize(v)
      if v.is_a?(Hash)
        gid = v["_aj_globalid"]
        unless gid.nil?
          parts = gid.to_s.delete_prefix("gid://").split("/")
          rec = Record.model_class(parts[1].to_s).find_by(id: parts[2].to_s)
          raise RecordNotFound, "Couldn't find #{parts[1]} with 'id'=#{parts[2]} (a job's argument)" if rec.nil?
          return rec
        end
        out = {}
        v.each { |k, x| out[k] = Jobs.aj_deserialize(x) }
        return out
      end
      return v.map { |x| Jobs.aj_deserialize(x) } if v.is_a?(Array)
      v
    end

    def self.run_callback(job, cb)
      blk = cb.block
      if blk
        blk.call(job)
      else
        job.rusp_callback(cb.method_name)
      end
    end

    def self.backoff(wait, attempts)
      return 2**attempts if wait == WAIT_DEFAULT
      return attempts**4 + 2 if wait == WAIT_POLYNOMIAL
      wait
    end

    def self.queue_order
      list = JOB_QUEUE_ORDER
      env = ENV["RUSP_QUEUES"].to_s
      list = env.split(",").map(&:strip) unless env.empty?
      list
    end

    def self.claim_sql
      order = queue_order
      sql = +"SELECT id, class_name, args, attempts, queue, unique_key, created_at FROM rusp_jobs WHERE status = 'ready' AND run_at <= ?"
      sql << " AND queue NOT IN (SELECT queue FROM rusp_job_queues WHERE paused = 1)"
      return sql + " ORDER BY priority, run_at, id LIMIT 1" if order.empty?
      named = order.reject { |q| q == "*" }
      quoted = named.map { |q| "'" + q.gsub("'", "''") + "'" }
      sql << " AND queue IN (#{quoted.join(", ")})" unless order.include?("*") || named.empty?
      sql << " ORDER BY CASE queue"
      named.each_with_index { |q, i| sql << " WHEN #{quoted[i]} THEN #{i}" }
      sql << " ELSE #{named.size} END, priority, run_at, id LIMIT 1"
      sql
    end

    # Claims and runs one due job; answers false when there was none.
    # (The runner's own bookkeeping SQL is kept out of the telemetry:
    # $rusp_tm_quiet; the job's queries are in its trace.)
    def self.work_one
      unless $rusp_job_queue.empty? # an integration's queue (Rusp.job_queue)
        q = JOB_QUEUE_ADAPTERS[$rusp_job_queue]
        return q.work_one unless q.nil?
      end
      now = Time.now.to_i
      $rusp_tm_quiet = true
      rows = DB.execute(claim_sql, [now])
      return false if rows.empty?
      row = rows[0]
      id = row["id"].to_i
      # The claim is a compare-and-set, so two runners never take one job.
      started = (Time.now.to_f * 1000).to_i
      Jobs.locked_write("UPDATE rusp_jobs SET status = 'running', started_at = ? WHERE id = ? AND status = 'ready'", [started, id])
      claimed = DB.changes
      return true if claimed == 0
      Jobs.rusp_changed if $rusp_jobs_history
      cname = row["class_name"].to_s
      queue = row["queue"].to_s
      ukey = row["unique_key"].to_s
      attempts = row["attempts"].to_i + 1
      job = Rusp.rusp_job_for(cname)
      Telemetry.job_start(cname, queue, id, attempts) if $rusp_telemetry # telemetry hook: job trace
      $rusp_tm_quiet = false
      begin
        raise Error, "unknown job class #{cname} (not compiled into this binary)" if job.nil?
        execute(job, JSON.parse(row["args"].to_s), id, queue, attempts)
        $rusp_tm_quiet = true
        if ukey.empty? && !row["args"].to_s.include?("\"_batch_id\"")
          Jobs.finished(id)
        else
          # (a unique job's row goes before its lock; a batch counts its
          # jobs' rows when cancelled)
          Jobs.locked_write("DELETE FROM rusp_jobs WHERE id = ?", [id])
          unlock(ukey)
        end
        Jobs.batch_progress(row["args"].to_s, true) # rusp/jobs/batch
        Jobs.chain_progress(row["args"].to_s, true, cname) # rusp/jobs/chain
        if $rusp_telemetry || $rusp_jobs_history # the dashboard's or the job monitor's "done" list
          begin
            record_done(id, cname, queue, row["args"].to_s, attempts, row["created_at"].to_i, started)
          rescue => e2
            Rusp.log_error(e2, "job history")
          end
        end
        Telemetry.job_stop(cname, queue, attempts, 0) if $rusp_telemetry # telemetry hook
      rescue => e
        $rusp_tm_quiet = true
        rule = job.nil? ? ["retry", 1, 0] : job.rusp_rule_for(e)
        msg = "#{e.class}: #{e.message}"
        bt = (e.backtrace || []).first(15).join("\n")
        max = rule[1].to_i
        if rule[0] == "discard"
          Jobs.locked_write("DELETE FROM rusp_jobs WHERE id = ?", [id])
          unlock(ukey)
          Rusp.log("job #{cname}##{id} discarded: #{msg}")
          Jobs.batch_progress(row["args"].to_s, false)
          Jobs.chain_progress(row["args"].to_s, false, cname)
          Telemetry.job_failed(e, cname, queue, attempts, 3, 0) if $rusp_telemetry # telemetry hook
        elsif attempts >= max
          Jobs.locked_write("UPDATE rusp_jobs SET status = 'dead', attempts = ?, last_error = ?, failed_at = ?, backtrace = ? WHERE id = ?",
                     [attempts, msg, Time.now.to_i, bt, id])
          unlock(ukey)
          Rusp.log("job #{cname}##{id} failed for good after #{attempts} attempts: #{msg}")
          Jobs.batch_progress(row["args"].to_s, false)
          Jobs.chain_progress(row["args"].to_s, false, cname)
          Telemetry.job_failed(e, cname, queue, attempts, 2, 0) if $rusp_telemetry # telemetry hook
        else
          delay = backoff(rule[2].to_i, attempts)
          Jobs.locked_write("UPDATE rusp_jobs SET status = 'ready', attempts = ?, last_error = ?, run_at = ?, backtrace = ? WHERE id = ?",
                     [attempts, msg, Time.now.to_i + delay, bt, id])
          Rusp.log("job #{cname}##{id} failed (attempt #{attempts}/#{max}), retrying in #{delay}s: #{msg}")
          Telemetry.job_failed(e, cname, queue, attempts, 1, delay) if $rusp_telemetry # telemetry hook
        end
      end
      Jobs.rusp_changed if $rusp_jobs_history
      true
    ensure
      $rusp_tm_quiet = false
    end

    # The runner's bookkeeping writes (claiming, finishing, retrying) take
    # their turn on the writers' queue when the workers use it
    # (RUSP_WRITE_QUEUE=1: DB.write_queue?), so the runner and the workers'
    # transactions hand SQLite's write lock over in arrival order instead of
    # meeting in the busy handler. Without the queue nobody else takes that
    # lock, and the write goes straight to SQLite.
    #: (String, Array[untyped]) -> void
    def self.locked_write(sql, binds)
      if DB.kind == 0 && DB.write_queue?
        lock = DB.path + "-wlock"
        got = SQLite.rusp_sq_wlock(lock, 1) == 0
        begin
          DB.execute(sql, binds)
        ensure
          SQLite.rusp_sq_wlock(lock, 0) if got
        end
      else
        DB.execute(sql, binds)
      end
      nil
    end

    # Finished jobs' rows go in one DELETE (flush_done: when the runner has
    # nothing to do, or DONE_BATCH of them wait) instead of one write each.
    # A runner that dies before the flush leaves them 'running', and the next
    # one runs them again: at-least-once, as for a job interrupted midway.
    DONE_BATCH = 16
    $rusp_jobs_done = [0]
    $rusp_jobs_done.clear

    #: (Integer) -> void
    def self.finished(id)
      $rusp_jobs_done << id
      Jobs.flush_done if $rusp_jobs_done.size >= DONE_BATCH
    end

    def self.flush_done
      ids = $rusp_jobs_done
      return if ids.empty?
      sql = +"DELETE FROM rusp_jobs WHERE id IN ("
      binds = []
      ids.each_with_index do |i, n|
        sql << (n == 0 ? "?" : ", ?")
        binds << i
      end
      sql << ")"
      Jobs.locked_write(sql, binds)
      ids.clear
    end

    # A batch's job finished (ok) or failed for good: rusp/jobs/batch
    # redefines this; without batches it does nothing.
    def self.batch_progress(args_json, ok)
      nil
    end

    # A chained job finished or failed for good: rusp/jobs/chain redefines this.
    def self.chain_progress(args_json, ok, cname)
      nil
    end

    # A finished job, kept (the newest DONE_KEEP) for the dashboard.
    def self.record_done(id, cname, queue, args, attempts, created_at, started_ms)
      DB.execute("INSERT OR REPLACE INTO rusp_jobs_done (id, class_name, queue, args, attempts, created_at, started_at, finished_at) " \
                 "VALUES (?, ?, ?, ?, ?, ?, ?, ?)", [id, cname, queue, args, attempts, created_at, started_ms, (Time.now.to_f * 1000).to_i])
      DB.execute("DELETE FROM rusp_jobs_done WHERE id <= ?", [id - DONE_KEEP]) if id % 100 == 0
    end

    def self.run_hooks
      $rusp_tm_quiet = true # framework bookkeeping, not app SQL (telemetry)
      RUNNER_HOOKS.each do |h|
        begin
          h.call
        rescue => e
          Rusp.log_error(e, "job runner hook")
        end
      end
      RUNNER_RIDERS.each do |h|
        begin
          h.call
        rescue => e
          Rusp.log_error(e, "job runner hook")
        end
      end
    end

    # The job process's main loop. Jobs left 'running' by a runner that
    # died are put back first: at-least-once delivery.
    def self.run_forever
      DB.execute("UPDATE rusp_jobs SET status = 'ready' WHERE status = 'running'")
      unless $rusp_job_queue.empty? # an integration's queue: jobs of runners that died
        q = JOB_QUEUE_ADAPTERS[$rusp_job_queue]
        q.recover unless q.nil?
      end
      Rusp.log("job runner started")
      # (the boot's text pages: the runner's loop and its jobs fault theirs back in)
      Native.rusp_text_release if Native::TEXT_RELEASE && Native.rusp_text_open == 1
      until Rusp.stopping?
        did = false
        run_hooks
        Jobs.rusp_changed_flush if $rusp_jobs_history
        begin
          did = work_one
          Jobs.flush_done unless did
        rescue => e
          Rusp.log_error(e, "job runner")
        end
        sleep(RUNNER_HOOKS.empty? ? 0.2 : 0.1) unless did
      end
      begin
        Jobs.flush_done
      rescue => e
        Rusp.log_error(e, "job runner")
      end
      Rusp.log("job runner stopped")
    end

    # ---- the dashboard (/rusp/jobs) -------------------------------------------------

    def self.dashboard
      ensure_setup
      now = Time.now.to_i
      totals = { "ready" => 0, "scheduled" => 0, "running" => 0, "failed" => 0 }
      queues = {}
      DB.execute("SELECT queue, status, run_at > ? AS later, COUNT(*) AS n FROM rusp_jobs GROUP BY queue, status, later", [now]).each do |r|
        st = r["status"].to_s
        key = if st == "dead" then "failed"
              elsif st == "running" then "running"
              elsif r["later"].to_i == 1 then "scheduled"
              else "ready"
              end
        n = r["n"].to_i
        totals[key] = totals[key].to_i + n
        q = r["queue"].to_s
        qh = queues[q]
        if qh.nil?
          qh = { "ready" => 0, "scheduled" => 0, "running" => 0, "failed" => 0 }
          queues[q] = qh
        end
        qh[key] = qh[key].to_i + n
      end
      failed = DB.execute("SELECT id, class_name, queue, args, attempts, last_error, failed_at FROM rusp_jobs WHERE status = 'dead' ORDER BY id DESC LIMIT 100").map do |r|
        { "id" => r["id"].to_i, "class" => r["class_name"].to_s, "queue" => r["queue"].to_s,
          "args" => r["args"].to_s, "attempts" => r["attempts"].to_i, "error" => r["last_error"].to_s,
          "failed_at" => r["failed_at"].to_i }
      end
      { "counts" => totals, "queues" => queues, "failed" => failed, "paused" => paused_queues }
    end

    def self.retry_job(id)
      DB.execute("UPDATE rusp_jobs SET status = 'ready', attempts = 0, run_at = ?, failed_at = NULL WHERE id = ? AND status = 'dead'",
                 [Time.now.to_i, id.to_i])
      DB.changes > 0
    end

    def self.discard_job(id)
      DB.execute("DELETE FROM rusp_jobs WHERE id = ? AND status <> 'running'", [id.to_i])
      DB.changes > 0
    end

    # Every failed job (of one queue, or all) back to ready; answers how many.
    def self.retry_all_failed(queue = "")
      if queue.to_s.empty?
        DB.execute("UPDATE rusp_jobs SET status = 'ready', attempts = 0, run_at = ?, failed_at = NULL WHERE status = 'dead'", [Time.now.to_i])
      else
        DB.execute("UPDATE rusp_jobs SET status = 'ready', attempts = 0, run_at = ?, failed_at = NULL WHERE status = 'dead' AND queue = ?",
                   [Time.now.to_i, queue.to_s])
      end
      DB.changes
    end

    # Every failed job (of one queue, or all) deleted; answers how many.
    def self.discard_all_failed(queue = "")
      if queue.to_s.empty?
        DB.execute("DELETE FROM rusp_jobs WHERE status = 'dead'")
      else
        DB.execute("DELETE FROM rusp_jobs WHERE status = 'dead' AND queue = ?", [queue.to_s])
      end
      DB.changes
    end

    # A paused queue keeps its jobs; the runner takes none of them until
    # it is resumed. Jobs already running finish.
    def self.pause_queue(queue)
      ensure_setup
      DB.execute("INSERT INTO rusp_job_queues (queue, paused) VALUES (?, 1) ON CONFLICT(queue) DO UPDATE SET paused = 1", [queue.to_s])
      true
    end

    def self.resume_queue(queue)
      ensure_setup
      DB.execute("UPDATE rusp_job_queues SET paused = 0 WHERE queue = ?", [queue.to_s])
      true
    end

    def self.paused_queues
      ensure_setup
      DB.execute("SELECT queue FROM rusp_job_queues WHERE paused = 1 ORDER BY queue").map { |r| r["queue"].to_s }
    end

    STATES = %w[ready scheduled running failed done]

    # Jobs in one state (ready, scheduled, running, failed, done), newest
    # first, optionally of one queue.
    def self.list(state, queue = "", limit = 50)
      ensure_setup
      now = Time.now.to_i
      q = queue.to_s
      qsql = q.empty? ? "" : " AND queue = ?"
      if state == "done"
        sql = "SELECT id, class_name, queue, args, attempts, created_at, started_at, finished_at FROM rusp_jobs_done WHERE 1 = 1" + qsql +
              " ORDER BY finished_at DESC LIMIT #{limit.to_i}"
        rows = q.empty? ? DB.execute(sql) : DB.execute(sql, [q])
        return rows.map { |r| job_row(r, "done") }
      end
      cond = case state
             when "scheduled" then "status = 'ready' AND run_at > #{now}"
             when "running" then "status = 'running'"
             when "failed" then "status = 'dead'"
             else "status = 'ready' AND run_at <= #{now}"
             end
      order = state == "failed" ? "failed_at DESC, id DESC" : state == "scheduled" ? "run_at, id" : "priority, run_at, id"
      sql = "SELECT id, class_name, queue, args, attempts, created_at, run_at, started_at, failed_at, last_error, priority, status " \
            "FROM rusp_jobs WHERE #{cond}#{qsql} ORDER BY #{order} LIMIT #{limit.to_i}"
      rows = q.empty? ? DB.execute(sql) : DB.execute(sql, [q])
      rows.map { |r| job_row(r, state) }
    end

    # One job by id (waiting, running, failed or recently done), or nil.
    def self.find(id)
      ensure_setup
      rows = DB.execute("SELECT id, class_name, queue, args, attempts, created_at, run_at, started_at, failed_at, last_error, " \
                        "backtrace, priority, status FROM rusp_jobs WHERE id = ?", [id.to_i])
      unless rows.empty?
        r = rows[0]
        st = r["status"].to_s
        state = st == "dead" ? "failed" : st == "running" ? "running" : r["run_at"].to_i > Time.now.to_i ? "scheduled" : "ready"
        h = job_row(r, state)
        h["backtrace"] = r["backtrace"].to_s
        return h
      end
      rows = DB.execute("SELECT id, class_name, queue, args, attempts, created_at, started_at, finished_at FROM rusp_jobs_done WHERE id = ?", [id.to_i])
      rows.empty? ? nil : job_row(rows[0], "done")
    end

    # A row as a Hash of Strings (the dashboard's view of a job).
    def self.job_row(r, state)
      h = { "state" => state }
      h["id"] = r["id"].to_s
      h["class"] = r["class_name"].to_s
      h["queue"] = r["queue"].to_s
      h["args"] = r["args"].to_s
      h["attempts"] = r["attempts"].to_s
      h["created_at"] = r["created_at"].to_s
      h["run_at"] = r["run_at"].to_s
      h["started_at"] = r["started_at"].to_s
      h["failed_at"] = r["failed_at"].to_s
      h["finished_at"] = r["finished_at"].to_s
      h["error"] = r["last_error"].to_s
      h["priority"] = r["priority"].to_s
      h["backtrace"] = ""
      h
    end

    # Per queue: [ready, scheduled, running, failed, done in the last hour,
    # paused (0/1)], every queue that has jobs or is paused.
    def self.queue_stats
      ensure_setup
      now = Time.now.to_i
      out = { "" => [0] }
      out.clear
      DB.execute("SELECT queue, status, run_at > ? AS later, COUNT(*) AS n FROM rusp_jobs GROUP BY queue, status, later", [now]).each do |r|
        q = r["queue"].to_s
        a = out[q] || [0, 0, 0, 0, 0, 0]
        out[q] = a
        st = r["status"].to_s
        i = st == "dead" ? 3 : st == "running" ? 2 : r["later"].to_i == 1 ? 1 : 0
        a[i] = a[i] + r["n"].to_i
      end
      DB.execute("SELECT queue, COUNT(*) AS n FROM rusp_jobs_done WHERE finished_at > ? GROUP BY queue", [(now - 3600) * 1000]).each do |r|
        q = r["queue"].to_s
        a = out[q] || [0, 0, 0, 0, 0, 0]
        out[q] = a
        a[4] = r["n"].to_i
      end
      paused_queues.each do |q|
        a = out[q] || [0, 0, 0, 0, 0, 0]
        out[q] = a
        a[5] = 1
      end
      out
    end

    # Jobs finished per minute over the last hour (oldest first).
    def self.done_per_minute(queue = "")
      ensure_setup
      now_min = Time.now.to_i / 60
      counts = Array.new(60, 0)
      sql = "SELECT finished_at / 60000 AS m, COUNT(*) AS n FROM rusp_jobs_done WHERE finished_at > ?" +
            (queue.to_s.empty? ? "" : " AND queue = ?") + " GROUP BY m"
      binds = queue.to_s.empty? ? [(now_min - 59) * 60_000] : [(now_min - 59) * 60_000, queue.to_s]
      DB.execute(sql, binds).each do |r|
        i = r["m"].to_i - (now_min - 59)
        counts[i] = r["n"].to_i if i >= 0 && i < 60
      end
      counts
    end
  end

  # GET /rusp/jobs: counts per queue, failed jobs (and the schedule, with
  # rusp/scheduler). POST /rusp/jobs/:id/retry and /rusp/jobs/:id/discard
  # (JSON requests only). Mounted in development, or with
  # RUSP_JOBS_DASHBOARD=1.
  class JobsController < Controller
    skip_forgery_protection

    def index
      data = Jobs.dashboard
      rusp_dashboard_extra(data)
      render json: data
    end

    def retry_job
      return if rusp_json_only
      ok = Jobs.retry_job(params[:id].to_s.to_i)
      render json: { "ok" => ok }, status: ok ? 200 : 404
    end

    def discard_job
      return if rusp_json_only
      ok = Jobs.discard_job(params[:id].to_s.to_i)
      render json: { "ok" => ok }, status: ok ? 200 : 404
    end

    # Hand-written dispatch (`rusp build` generates it for app controllers).
    def self.rusp_action_id(name)
      case name
      when "index" then 0
      when "retry_job" then 1
      when "discard_job" then 2
      else -1
      end
    end

    def rusp_action(id)
      return nil unless Rusp.jobs_api_allowed?(self) # the dashboard's access rules, when it is compiled in
      case id
      when 0 then index
      when 1 then retry_job
      when 2 then discard_job
      else rusp_no_action(id)
      end
      nil
    end

    private

    # Cross-site forms cannot send JSON without a CORS preflight.
    def rusp_json_only
      return false if request.content_type == "application/json"
      render json: { "error" => "send JSON (Content-Type: application/json)" }, status: 415
      true
    end

    def rusp_dashboard_extra(data)
      data
    end
  end

  CONTROLLERS["Rusp::JobsController"] = JobsController

  # /rusp/jobs is the JSON side of the job monitor; with the operations
  # dashboard compiled in (rusp/dashboard_db) it follows the dashboard's
  # access rules and is mounted with it.
  def self.jobs_api_allowed?(controller)
    Rusp.jobs_api_basic_ok?(controller)
  end

  # Outside development /rusp/jobs (failed jobs' arguments and errors,
  # retry, discard) needs HTTP Basic with RUSP_JOBS_PASSWORD; without one
  # set it answers 403. (RUSP_JOBS_DASHBOARD=1 used to open it to anyone.)
  def self.jobs_api_basic_ok?(controller)
    return true if ENV["RUSP_ENV"] == "development" && Rusp.dev_client?(controller.request) # (a client on this machine)
    pw = ENV["RUSP_JOBS_PASSWORD"].to_s
    if pw.empty?
      controller.render json: { "error" => "the job monitor needs RUSP_JOBS_PASSWORD outside development" }, status: 403
      return false
    end
    cred = controller.http_basic_credentials
    if cred && Rusp.secure_compare(Digest::SHA256.hexdigest(cred[1]), Digest::SHA256.hexdigest(pw))
      return true
    end
    controller.request_http_basic_authentication("Rusp jobs")
    false
  end

  $rusp_jobs_routes = false
  if ENV["RUSP_ENV"] == "development" || ENV["RUSP_JOBS_DASHBOARD"] == "1"
    $rusp_jobs_routes = true
    Rusp.routes do
      get "/rusp/jobs", to: "rusp/jobs#index"
      post "/rusp/jobs/:id/retry", to: "rusp/jobs#retry_job"
      post "/rusp/jobs/:id/discard", to: "rusp/jobs#discard_job"
    end
  end

  def self.jobs_enabled?
    return false if DB.readonly? # nowhere to keep a queue
    !JOB_CLASSES.empty? || !RUNNER_HOOKS.empty?
  end

  # ---- starting the job runner lazily ----------------------------------------------
  #
  # Every database app links the framework's own jobs (mail delivery, and
  # notifications and event listeners when used), so a runner process
  # would sit idle in apps that never enqueue (~4.5 MB). The Supervisor
  # starts it with the workers only when the app defines jobs of its own,
  # has runner hooks that must run (a schedule, an exporter, SQLite cache
  # sweeps; not the telemetry's heartbeat of the runner itself), finds jobs
  # already queued at boot, or had one before a SIGHUP reload.
  # Otherwise the first enqueue starts it: the job is in the database
  # (that is the queue) before the worker sends the master SIGUSR2; the
  # master notices within one 50 ms turn of its loop and forks the runner,
  # which then stays up (and is restarted if it dies) like an eager one.
  FRAMEWORK_JOBS = ["Rusp::MailDeliveryJob", "Rusp::NotificationDeliveryJob", "Rusp::ListenerJob"]
  $rusp_jobs_listening = false # master: the SIGUSR2 handler is installed
  $rusp_jobs_lazy = false      # inherited by the workers: wake the master on enqueue

  module JobsNative
    ffi_source <<-C
      #include <signal.h>
      #include <string.h>
      #include <unistd.h>

      static volatile sig_atomic_t rusp_jobs_asked;
      static void rusp_jobs_on_signal(int sig) { (void)sig; rusp_jobs_asked = 1; }
      /* the master that listens, recorded before it forks: its workers
         inherit it */
      static pid_t rusp_jobs_master;

      /* Master: SIGUSR2 (from a worker that queued a job) asks for the
         job runner. 0, or -1 if the handler could not be installed. */
      intptr_t rusp_jobs_listen(void) {
        rusp_jobs_master = getpid();
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = rusp_jobs_on_signal;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_RESTART;
        return sigaction(SIGUSR2, &sa, NULL) == 0 ? 0 : -1;
      }

      intptr_t rusp_jobs_asked_p(void) { return rusp_jobs_asked ? 1 : 0; }

      /* Before exec (reload): a caught signal reverts to its default
         action across exec, which for SIGUSR2 is to terminate; ignored,
         it stays ignored until the new program installs its handler. */
      intptr_t rusp_jobs_ignore(void) { return signal(SIGUSR2, SIG_IGN) == SIG_ERR ? -1 : 0; }

      /* Worker: wake the master after queueing a job -- the one recorded
         at listen, and only while it is still this process's parent: a
         worker whose master died was reparented, and the process that
         adopted it (init, a service manager) must not get the signal. */
      intptr_t rusp_jobs_wake(void) {
        pid_t m = rusp_jobs_master;
        /* (a solo process listened itself: the runner is its own to ask
           for, by a hand-over to the master on its next tick) */
        if (m == getpid()) { rusp_jobs_asked = 1; return 0; }
        if (m <= 1 || getppid() != m) return -1;
        return (intptr_t)kill(m, SIGUSR2);
      }

      /* A process of the lean master (lib/rusp/server/lean_master.rb): its
         master is its parent, the C process that starts the runner on
         SIGUSR2, not the process that listened during the set-up. */
      intptr_t rusp_jobs_master_parent(void) {
        rusp_jobs_master = getppid();
        return 0;
      }
    C

    ffi_func :rusp_jobs_listen, [], :long
    ffi_func :rusp_jobs_asked_p, [], :long
    ffi_func :rusp_jobs_ignore, [], :long
    ffi_func :rusp_jobs_wake, [], :long
    ffi_func :rusp_jobs_master_parent, [], :long
  end

  def self.jobs_listen
    return nil unless Rusp.jobs_enabled?
    $rusp_jobs_listening = JobsNative.rusp_jobs_listen == 0
    nil
  end

  def self.jobs_runner_at_boot?
    return false unless Rusp.jobs_enabled?
    was = ENV["RUSP_JOBS_RUNNER"].to_s
    ENV.delete("RUSP_JOBS_RUNNER")
    return true if was == "1" || $rusp_jobs_waiting || !$rusp_jobs_listening
    return true if RUNNER_HOOKS.size > $rusp_runner_quiet_hooks || Rusp.runner_sweeps?
    return true if ENV["RUSP_JOBS_EAGER"] == "1"
    JOB_CLASSES.each { |c| return true unless FRAMEWORK_JOBS.include?(c) }
    $rusp_jobs_lazy = true
    false
  end

  def self.jobs_lazy?
    $rusp_jobs_lazy
  end

  # Expired entries of a shared cache to sweep from the runner, at boot
  # (rusp/support/cache_store redefines it).
  def self.runner_sweeps?
    false
  end

  #: (bool) -> void
  def self.jobs_lazy!(on)
    $rusp_jobs_lazy = on
    JobsNative.rusp_jobs_master_parent if on # (an enqueue wakes the lean master, this process's parent)
    nil
  end

  def self.jobs_listening?
    $rusp_jobs_listening
  end

  def self.jobs_runner_requested?
    $rusp_jobs_lazy && JobsNative.rusp_jobs_asked_p == 1
  end

  # In the database-setup child: anything queued (or left running by a
  # runner that died) that the runner must pick up?
  def self.jobs_waiting?
    return false unless Rusp.jobs_enabled?
    !DB.execute("SELECT id FROM rusp_jobs WHERE status IN ('ready', 'running') LIMIT 1").empty?
  rescue => e
    true # cannot tell: start the runner
  end

  def self.jobs_before_exec(runner_started)
    return nil unless $rusp_jobs_listening
    JobsNative.rusp_jobs_ignore
    # the new program starts its runner at once if this one had one
    ENV["RUSP_JOBS_RUNNER"] = runner_started ? "1" : "0"
    nil
  end

  def self.run_job_runner
    Jobs.setup!
    Jobs.run_forever
  end

  # The job tables exist before any worker forks (so a request can enqueue
  # before the runner has booted): a writable database's boot_database ends
  # with this hook.
  def self.after_boot_database
    Jobs.setup!
  end
end

# `class ApplicationJob < ActiveJob::Base` (docs/migrating.md): the same
# class as Rusp::Job, under the name an app's jobs inherit.
module ActiveJob
  Base = Rusp::Job
end
