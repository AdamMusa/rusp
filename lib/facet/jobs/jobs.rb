# Background jobs, durable in SQLite (like Rails' Solid Queue).
#
#   class WelcomeEmailJob < Facet::Job
#     queue_as :mailers                 # named queue (default "default")
#     queue_with_priority 10            # lower runs first (default 0)
#     unique_for 60                     # drop duplicates (same args) for 60 s
#     retry_on Net::ReadTimeout, wait: :exponentially_longer, attempts: 8
#     discard_on Facet::RecordNotFound
#     retry_on attempts: 5              # every other error
#     before_perform :log_start         # or a block: before_perform { |job| ... }
#     after_perform { |job| Facet.log("sent #{job.arguments["user_id"]}") }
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
# it is retried or discarded (see the /facet/jobs dashboard). The same
# process runs the scheduler (facet/scheduler), queued event listeners
# and the presence sweeper: they register RUNNER_HOOKS.
module Facet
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

  # A queue other than the database's (an integration's, e.g. Redis):
  # subclass this and register an instance by name at load time; config/app.rb
  # picks it with Facet.job_queue :name (FACET_JOBS_ADAPTER overrides, and
  # "database" goes back to the built-in queue). The Facet::Job API, retries,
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

  JOB_QUEUE_ADAPTERS = {} # name -> Facet::JobQueue
  $facet_job_queue = "" # "" = the database queue

  #: (String, Facet::JobQueue) -> void
  def self.register_job_queue(name, queue)
    JOB_QUEUE_ADAPTERS[name.to_s] = queue
    nil
  end

  # config/app.rb: Facet.job_queue :redis (or :database, the default).
  def self.job_queue(name)
    n = ENV["FACET_JOBS_ADAPTER"].to_s
    n = name.to_s if n.empty?
    if n == "database" || n.empty?
      $facet_job_queue = ""
      return nil
    end
    raise ArgumentError, "job_queue: :#{n} is not compiled in (database, #{JOB_QUEUE_ADAPTERS.keys.join(", ")})" unless JOB_QUEUE_ADAPTERS.key?(n)
    $facet_job_queue = n
    nil
  end
  # Which queues the runner works, in order; "*" = every other queue.
  # FACET_QUEUES="critical,default,*" overrides.
  JOB_QUEUE_ORDER = []

  WAIT_DEFAULT = -2     # 2**attempts seconds (the historical default)
  WAIT_POLYNOMIAL = -1  # attempts**4 + 2 seconds (Rails' :polynomially_longer)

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
    # up along it. `facet build` defines it for every job class
    # (build/services.rb), so nothing walks classes at run time.
    FACET_LINEAGE = ["Facet::Job"]

    def self.facet_lineage
      FACET_LINEAGE
    end

    def facet_lineage
      FACET_LINEAGE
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
    # one is waiting or running, for at most `seconds` (Laravel's
    # ShouldBeUnique). perform_later answers 0 for a dropped duplicate.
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
      JOB_CALLBACKS << JobCallback.new(name.to_s, "before", "facet_block", block) if block
    end

    def self.after_perform(*names, &block)
      names.each { |n| JOB_CALLBACKS << JobCallback.new(name.to_s, "after", n.to_s, nil) }
      JOB_CALLBACKS << JobCallback.new(name.to_s, "after", "facet_block", block) if block
    end

    def self.max_attempts
      v = Jobs.lookup(JOB_RETRIES, facet_lineage)
      v.nil? ? 5 : v.to_i
    end

    def self.queue_name
      v = Jobs.lookup(JOB_QUEUES, facet_lineage)
      v.nil? ? "default" : v.to_s
    end

    def self.priority
      v = Jobs.lookup(JOB_PRIORITIES, facet_lineage)
      v.nil? ? 0 : v.to_i
    end

    def self.unique_seconds
      v = Jobs.lookup(JOB_UNIQUE, facet_lineage)
      v.nil? ? 0 : v.to_i
    end


    # ---- enqueueing ----------------------------------------------------------------

    # Answers the job id (0 when a unique job was already queued).
    def self.perform_later(args = {})
      Jobs.push(name.to_s, args, Time.now.to_i, queue_name, priority, unique_seconds)
    end

    # Runs it here and now, with callbacks (no queue, no retries).
    def self.perform_now(args = {})
      job = new
      Jobs.execute(job, JSON.parse(JSON.generate(args)), 0, queue_name, 1)
    end

    def self.set(wait: 0, wait_until: nil, queue: nil, priority: nil)
      at = wait_until.nil? ? Time.now.to_i + wait.to_i : wait_until.to_i
      ScheduledJob.new(name.to_s, at, queue.nil? ? queue_name : queue.to_s,
                       priority.nil? ? self.priority : priority.to_i, unique_seconds)
    end

    def perform(args)
      nil
    end

    # Symbol callbacks (`before_perform :log_start`) are called through
    # this method; `facet build` overrides it in each job class that
    # declares some, as a `case` over the literal names.
    def facet_callback(name)
      raise Error, "#{facet_lineage[0]}: callback #{name} is not compiled (run facet build)"
    end

    # The rule for an error this job raised: [kind, attempts, wait].
    def facet_rule_for(e)
      Jobs.rule_for(facet_lineage, e)
    end
  end

  # Job class name -> a new instance. `facet build` writes the real table
  # (build/services.rb) as a `case` over every job class of the app and
  # the framework; this default knows none.
  def self.facet_job_for(name)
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

    def perform_later(args = {})
      Jobs.push(@class_name, args, @run_at, @queue, @priority, @unique)
    end
  end

  module Jobs
    COLUMNS = [["queue", "TEXT NOT NULL DEFAULT 'default'"], ["priority", "INTEGER NOT NULL DEFAULT 0"],
               ["unique_key", "TEXT"], ["failed_at", "INTEGER"], ["started_at", "INTEGER"], ["backtrace", "TEXT"]]
    # Finished jobs kept for the dashboard (while telemetry is on).
    DONE_KEEP = 1000

    def self.setup!
      DB.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS facet_jobs (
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
      # older Facet get them here.
      have = DB.columns("facet_jobs")
      COLUMNS.each do |c|
        DB.execute("ALTER TABLE facet_jobs ADD COLUMN #{c[0]} #{c[1]}") unless have.include?(c[0])
      end
      DB.execute("CREATE INDEX IF NOT EXISTS index_facet_jobs_ready ON facet_jobs (status, run_at)")
      DB.execute("CREATE TABLE IF NOT EXISTS facet_job_locks (key TEXT PRIMARY KEY, job_id INTEGER, expires_at INTEGER NOT NULL)")
      # Paused queues (the runner skips them) and recently finished jobs.
      DB.execute("CREATE TABLE IF NOT EXISTS facet_job_queues (queue TEXT PRIMARY KEY, paused INTEGER NOT NULL DEFAULT 0)")
      DB.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS facet_jobs_done (
          id INTEGER PRIMARY KEY, class_name TEXT NOT NULL, queue TEXT NOT NULL, args TEXT NOT NULL,
          attempts INTEGER NOT NULL, created_at INTEGER NOT NULL, started_at INTEGER NOT NULL, finished_at INTEGER NOT NULL
        )
      SQL
      $facet_jobs_ready = true
    end

    def self.ensure_setup
      setup! unless $facet_jobs_ready == true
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
      unless $facet_job_queue.empty? # an integration's queue (Facet.job_queue)
        q = JOB_QUEUE_ADAPTERS[$facet_job_queue]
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
      DB.execute("INSERT INTO facet_jobs (class_name, args, run_at, created_at, queue, priority, unique_key) VALUES (?, ?, ?, ?, ?, ?, ?)",
                 [class_name, json, run_at, now, queue.to_s, priority.to_i, key])
      id = DB.last_insert_row_id
      DB.execute("UPDATE facet_job_locks SET job_id = ? WHERE key = ?", [id, key]) if key
      JobsNative.facet_jobs_wake if $facet_jobs_lazy # a lazily started runner: ask the master for it
      Telemetry.job_enqueued(class_name, queue.to_s) if $facet_telemetry # telemetry hook
      id
    end

    # Takes a named lock until `expires_at` (or until released). Answers
    # whether this caller got it; atomic across processes.
    def self.lock(key, expires_at)
      ensure_setup
      DB.execute("DELETE FROM facet_job_locks WHERE key = ? AND expires_at <= ?", [key, Time.now.to_i])
      DB.execute("INSERT OR IGNORE INTO facet_job_locks (key, job_id, expires_at) VALUES (?, 0, ?)", [key, expires_at])
      DB.changes == 1
    end

    def self.unlock(key)
      DB.execute("DELETE FROM facet_job_locks WHERE key = ?", [key]) unless key.nil? || key.empty?
    end

    def self.counts
      out = {}
      DB.execute("SELECT status, COUNT(*) AS n FROM facet_jobs GROUP BY status").each { |r| out[r["status"].to_s] = r["n"].to_i }
      out
    end

    # Runs `job.perform(args)` between its callbacks.
    def self.execute(job, args, id, queue, executions)
      job.arguments = args
      job.job_id = id
      job.queue_name = queue
      job.executions = executions
      chain = job.facet_lineage
      JOB_CALLBACKS.each { |cb| run_callback(job, cb) if cb.kind == "before" && chain.include?(cb.owner) }
      result = job.perform(args)
      JOB_CALLBACKS.each { |cb| run_callback(job, cb) if cb.kind == "after" && chain.include?(cb.owner) }
      result
    end

    def self.run_callback(job, cb)
      blk = cb.block
      if blk
        blk.call(job)
      else
        job.facet_callback(cb.method_name)
      end
    end

    def self.backoff(wait, attempts)
      return 2**attempts if wait == WAIT_DEFAULT
      return attempts**4 + 2 if wait == WAIT_POLYNOMIAL
      wait
    end

    def self.queue_order
      list = JOB_QUEUE_ORDER
      env = ENV["FACET_QUEUES"].to_s
      list = env.split(",").map(&:strip) unless env.empty?
      list
    end

    def self.claim_sql
      order = queue_order
      sql = +"SELECT id, class_name, args, attempts, queue, unique_key, created_at FROM facet_jobs WHERE status = 'ready' AND run_at <= ?"
      sql << " AND queue NOT IN (SELECT queue FROM facet_job_queues WHERE paused = 1)"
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
    # $facet_tm_quiet; the job's queries are in its trace.)
    def self.work_one
      unless $facet_job_queue.empty? # an integration's queue (Facet.job_queue)
        q = JOB_QUEUE_ADAPTERS[$facet_job_queue]
        return q.work_one unless q.nil?
      end
      now = Time.now.to_i
      $facet_tm_quiet = true
      rows = DB.execute(claim_sql, [now])
      return false if rows.empty?
      row = rows[0]
      id = row["id"].to_i
      # The claim is a compare-and-set, so two runners never take one job.
      started = (Time.now.to_f * 1000).to_i
      DB.execute("UPDATE facet_jobs SET status = 'running', started_at = ? WHERE id = ? AND status = 'ready'", [started, id])
      claimed = DB.changes
      return true if claimed == 0
      cname = row["class_name"].to_s
      queue = row["queue"].to_s
      ukey = row["unique_key"].to_s
      attempts = row["attempts"].to_i + 1
      job = Facet.facet_job_for(cname)
      Telemetry.job_start(cname, queue, id, attempts) if $facet_telemetry # telemetry hook: job trace
      $facet_tm_quiet = false
      begin
        raise Error, "unknown job class #{cname} (not compiled into this binary)" if job.nil?
        execute(job, JSON.parse(row["args"].to_s), id, queue, attempts)
        $facet_tm_quiet = true
        DB.execute("DELETE FROM facet_jobs WHERE id = ?", [id])
        unlock(ukey)
        Jobs.batch_progress(row["args"].to_s, true) # facet/jobs/batch
        Jobs.chain_progress(row["args"].to_s, true, cname) # facet/jobs/chain
        if $facet_telemetry
          begin
            record_done(id, cname, queue, row["args"].to_s, attempts, row["created_at"].to_i, started)
          rescue => e2
            Facet.log_error(e2, "job history")
          end
          Telemetry.job_stop(cname, queue, attempts, 0) # telemetry hook
        end
      rescue => e
        $facet_tm_quiet = true
        rule = job.nil? ? ["retry", 1, 0] : job.facet_rule_for(e)
        msg = "#{e.class}: #{e.message}"
        bt = (e.backtrace || []).first(15).join("\n")
        max = rule[1].to_i
        if rule[0] == "discard"
          DB.execute("DELETE FROM facet_jobs WHERE id = ?", [id])
          unlock(ukey)
          Facet.log("job #{cname}##{id} discarded: #{msg}")
          Jobs.batch_progress(row["args"].to_s, false)
          Jobs.chain_progress(row["args"].to_s, false, cname)
          Telemetry.job_failed(e, cname, queue, attempts, 3, 0) if $facet_telemetry # telemetry hook
        elsif attempts >= max
          DB.execute("UPDATE facet_jobs SET status = 'dead', attempts = ?, last_error = ?, failed_at = ?, backtrace = ? WHERE id = ?",
                     [attempts, msg, Time.now.to_i, bt, id])
          unlock(ukey)
          Facet.log("job #{cname}##{id} failed for good after #{attempts} attempts: #{msg}")
          Jobs.batch_progress(row["args"].to_s, false)
          Jobs.chain_progress(row["args"].to_s, false, cname)
          Telemetry.job_failed(e, cname, queue, attempts, 2, 0) if $facet_telemetry # telemetry hook
        else
          delay = backoff(rule[2].to_i, attempts)
          DB.execute("UPDATE facet_jobs SET status = 'ready', attempts = ?, last_error = ?, run_at = ?, backtrace = ? WHERE id = ?",
                     [attempts, msg, Time.now.to_i + delay, bt, id])
          Facet.log("job #{cname}##{id} failed (attempt #{attempts}/#{max}), retrying in #{delay}s: #{msg}")
          Telemetry.job_failed(e, cname, queue, attempts, 1, delay) if $facet_telemetry # telemetry hook
        end
      end
      true
    ensure
      $facet_tm_quiet = false
    end

    # A batch's job finished (ok) or failed for good: facet/jobs/batch
    # redefines this; without batches it does nothing.
    def self.batch_progress(args_json, ok)
      nil
    end

    # A chained job finished or failed for good: facet/jobs/chain redefines this.
    def self.chain_progress(args_json, ok, cname)
      nil
    end

    # A finished job, kept (the newest DONE_KEEP) for the dashboard.
    def self.record_done(id, cname, queue, args, attempts, created_at, started_ms)
      DB.execute("INSERT OR REPLACE INTO facet_jobs_done (id, class_name, queue, args, attempts, created_at, started_at, finished_at) " \
                 "VALUES (?, ?, ?, ?, ?, ?, ?, ?)", [id, cname, queue, args, attempts, created_at, started_ms, (Time.now.to_f * 1000).to_i])
      DB.execute("DELETE FROM facet_jobs_done WHERE id <= ?", [id - DONE_KEEP]) if id % 100 == 0
    end

    def self.run_hooks
      $facet_tm_quiet = true # framework bookkeeping, not app SQL (telemetry)
      RUNNER_HOOKS.each do |h|
        begin
          h.call
        rescue => e
          Facet.log_error(e, "job runner hook")
        end
      end
    end

    # The job process's main loop. Jobs left 'running' by a runner that
    # died are put back first: at-least-once delivery.
    def self.run_forever
      DB.execute("UPDATE facet_jobs SET status = 'ready' WHERE status = 'running'")
      unless $facet_job_queue.empty? # an integration's queue: jobs of runners that died
        q = JOB_QUEUE_ADAPTERS[$facet_job_queue]
        q.recover unless q.nil?
      end
      Facet.log("job runner started")
      until Facet.stopping?
        did = false
        run_hooks
        begin
          did = work_one
        rescue => e
          Facet.log_error(e, "job runner")
        end
        sleep(RUNNER_HOOKS.empty? ? 0.2 : 0.1) unless did
      end
      Facet.log("job runner stopped")
    end

    # ---- the dashboard (/facet/jobs) -------------------------------------------------

    def self.dashboard
      ensure_setup
      now = Time.now.to_i
      totals = { "ready" => 0, "scheduled" => 0, "running" => 0, "failed" => 0 }
      queues = {}
      DB.execute("SELECT queue, status, run_at > ? AS later, COUNT(*) AS n FROM facet_jobs GROUP BY queue, status, later", [now]).each do |r|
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
      failed = DB.execute("SELECT id, class_name, queue, args, attempts, last_error, failed_at FROM facet_jobs WHERE status = 'dead' ORDER BY id DESC LIMIT 100").map do |r|
        { "id" => r["id"].to_i, "class" => r["class_name"].to_s, "queue" => r["queue"].to_s,
          "args" => r["args"].to_s, "attempts" => r["attempts"].to_i, "error" => r["last_error"].to_s,
          "failed_at" => r["failed_at"].to_i }
      end
      { "counts" => totals, "queues" => queues, "failed" => failed, "paused" => paused_queues }
    end

    def self.retry_job(id)
      DB.execute("UPDATE facet_jobs SET status = 'ready', attempts = 0, run_at = ?, failed_at = NULL WHERE id = ? AND status = 'dead'",
                 [Time.now.to_i, id.to_i])
      DB.changes > 0
    end

    def self.discard_job(id)
      DB.execute("DELETE FROM facet_jobs WHERE id = ? AND status <> 'running'", [id.to_i])
      DB.changes > 0
    end

    # Every failed job (of one queue, or all) back to ready; answers how many.
    def self.retry_all_failed(queue = "")
      if queue.to_s.empty?
        DB.execute("UPDATE facet_jobs SET status = 'ready', attempts = 0, run_at = ?, failed_at = NULL WHERE status = 'dead'", [Time.now.to_i])
      else
        DB.execute("UPDATE facet_jobs SET status = 'ready', attempts = 0, run_at = ?, failed_at = NULL WHERE status = 'dead' AND queue = ?",
                   [Time.now.to_i, queue.to_s])
      end
      DB.changes
    end

    # Every failed job (of one queue, or all) deleted; answers how many.
    def self.discard_all_failed(queue = "")
      if queue.to_s.empty?
        DB.execute("DELETE FROM facet_jobs WHERE status = 'dead'")
      else
        DB.execute("DELETE FROM facet_jobs WHERE status = 'dead' AND queue = ?", [queue.to_s])
      end
      DB.changes
    end

    # A paused queue keeps its jobs; the runner takes none of them until
    # it is resumed. Jobs already running finish.
    def self.pause_queue(queue)
      ensure_setup
      DB.execute("INSERT INTO facet_job_queues (queue, paused) VALUES (?, 1) ON CONFLICT(queue) DO UPDATE SET paused = 1", [queue.to_s])
      true
    end

    def self.resume_queue(queue)
      ensure_setup
      DB.execute("UPDATE facet_job_queues SET paused = 0 WHERE queue = ?", [queue.to_s])
      true
    end

    def self.paused_queues
      ensure_setup
      DB.execute("SELECT queue FROM facet_job_queues WHERE paused = 1 ORDER BY queue").map { |r| r["queue"].to_s }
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
        sql = "SELECT id, class_name, queue, args, attempts, created_at, started_at, finished_at FROM facet_jobs_done WHERE 1 = 1" + qsql +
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
            "FROM facet_jobs WHERE #{cond}#{qsql} ORDER BY #{order} LIMIT #{limit.to_i}"
      rows = q.empty? ? DB.execute(sql) : DB.execute(sql, [q])
      rows.map { |r| job_row(r, state) }
    end

    # One job by id (waiting, running, failed or recently done), or nil.
    def self.find(id)
      ensure_setup
      rows = DB.execute("SELECT id, class_name, queue, args, attempts, created_at, run_at, started_at, failed_at, last_error, " \
                        "backtrace, priority, status FROM facet_jobs WHERE id = ?", [id.to_i])
      unless rows.empty?
        r = rows[0]
        st = r["status"].to_s
        state = st == "dead" ? "failed" : st == "running" ? "running" : r["run_at"].to_i > Time.now.to_i ? "scheduled" : "ready"
        h = job_row(r, state)
        h["backtrace"] = r["backtrace"].to_s
        return h
      end
      rows = DB.execute("SELECT id, class_name, queue, args, attempts, created_at, started_at, finished_at FROM facet_jobs_done WHERE id = ?", [id.to_i])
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
      DB.execute("SELECT queue, status, run_at > ? AS later, COUNT(*) AS n FROM facet_jobs GROUP BY queue, status, later", [now]).each do |r|
        q = r["queue"].to_s
        a = out[q] || [0, 0, 0, 0, 0, 0]
        out[q] = a
        st = r["status"].to_s
        i = st == "dead" ? 3 : st == "running" ? 2 : r["later"].to_i == 1 ? 1 : 0
        a[i] = a[i] + r["n"].to_i
      end
      DB.execute("SELECT queue, COUNT(*) AS n FROM facet_jobs_done WHERE finished_at > ? GROUP BY queue", [(now - 3600) * 1000]).each do |r|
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
      sql = "SELECT finished_at / 60000 AS m, COUNT(*) AS n FROM facet_jobs_done WHERE finished_at > ?" +
            (queue.to_s.empty? ? "" : " AND queue = ?") + " GROUP BY m"
      binds = queue.to_s.empty? ? [(now_min - 59) * 60_000] : [(now_min - 59) * 60_000, queue.to_s]
      DB.execute(sql, binds).each do |r|
        i = r["m"].to_i - (now_min - 59)
        counts[i] = r["n"].to_i if i >= 0 && i < 60
      end
      counts
    end
  end

  # GET /facet/jobs: counts per queue, failed jobs (and the schedule, with
  # facet/scheduler). POST /facet/jobs/:id/retry and /facet/jobs/:id/discard
  # (JSON requests only). Mounted in development, or with
  # FACET_JOBS_DASHBOARD=1.
  class JobsController < Controller
    skip_forgery_protection

    def index
      data = Jobs.dashboard
      facet_dashboard_extra(data)
      render json: data
    end

    def retry_job
      return if facet_json_only
      ok = Jobs.retry_job(params[:id].to_s.to_i)
      render json: { "ok" => ok }, status: ok ? 200 : 404
    end

    def discard_job
      return if facet_json_only
      ok = Jobs.discard_job(params[:id].to_s.to_i)
      render json: { "ok" => ok }, status: ok ? 200 : 404
    end

    # Hand-written dispatch (`facet build` generates it for app controllers).
    def self.facet_action_id(name)
      case name
      when "index" then 0
      when "retry_job" then 1
      when "discard_job" then 2
      else -1
      end
    end

    def facet_action(id)
      return nil unless Facet.jobs_api_allowed?(self) # the dashboard's access rules, when it is compiled in
      case id
      when 0 then index
      when 1 then retry_job
      when 2 then discard_job
      else facet_no_action(id)
      end
      nil
    end

    private

    # Cross-site forms cannot send JSON without a CORS preflight.
    def facet_json_only
      return false if request.content_type == "application/json"
      render json: { "error" => "send JSON (Content-Type: application/json)" }, status: 415
      true
    end

    def facet_dashboard_extra(data)
      data
    end
  end

  CONTROLLERS["Facet::JobsController"] = JobsController

  # /facet/jobs is the JSON side of the job monitor; with the operations
  # dashboard compiled in (facet/dashboard_db) it follows the dashboard's
  # access rules and is mounted with it.
  def self.jobs_api_allowed?(controller)
    Facet.jobs_api_basic_ok?(controller)
  end

  # Outside development /facet/jobs (failed jobs' arguments and errors,
  # retry, discard) needs HTTP Basic with FACET_JOBS_PASSWORD; without one
  # set it answers 403. (FACET_JOBS_DASHBOARD=1 used to open it to anyone.)
  def self.jobs_api_basic_ok?(controller)
    return true if ENV["FACET_ENV"] == "development"
    pw = ENV["FACET_JOBS_PASSWORD"].to_s
    if pw.empty?
      controller.render json: { "error" => "the job monitor needs FACET_JOBS_PASSWORD outside development" }, status: 403
      return false
    end
    cred = controller.http_basic_credentials
    if cred && Facet.secure_compare(Digest::SHA256.hexdigest(cred[1]), Digest::SHA256.hexdigest(pw))
      return true
    end
    controller.request_http_basic_authentication("Facet jobs")
    false
  end

  $facet_jobs_routes = false
  if ENV["FACET_ENV"] == "development" || ENV["FACET_JOBS_DASHBOARD"] == "1"
    $facet_jobs_routes = true
    Facet.routes do
      get "/facet/jobs", to: "facet/jobs#index"
      post "/facet/jobs/:id/retry", to: "facet/jobs#retry_job"
      post "/facet/jobs/:id/discard", to: "facet/jobs#discard_job"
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
  # has runner hooks (schedule, SQLite cache sweeps, telemetry ticks),
  # finds jobs already queued at boot, or had one before a SIGHUP reload.
  # Otherwise the first enqueue starts it: the job is in the database
  # (that is the queue) before the worker sends the master SIGUSR2; the
  # master notices within one 50 ms turn of its loop and forks the runner,
  # which then stays up (and is restarted if it dies) like an eager one.
  FRAMEWORK_JOBS = ["Facet::MailDeliveryJob", "Facet::NotificationDeliveryJob", "Facet::ListenerJob"]
  $facet_jobs_listening = false # master: the SIGUSR2 handler is installed
  $facet_jobs_lazy = false      # inherited by the workers: wake the master on enqueue

  module JobsNative
    ffi_source <<~C
      #include <signal.h>
      #include <string.h>
      #include <unistd.h>

      static volatile sig_atomic_t facet_jobs_asked;
      static void facet_jobs_on_signal(int sig) { (void)sig; facet_jobs_asked = 1; }

      /* Master: SIGUSR2 (from a worker that queued a job) asks for the
         job runner. 0, or -1 if the handler could not be installed. */
      long facet_jobs_listen(void) {
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_handler = facet_jobs_on_signal;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_RESTART;
        return sigaction(SIGUSR2, &sa, NULL) == 0 ? 0 : -1;
      }

      long facet_jobs_asked_p(void) { return facet_jobs_asked ? 1 : 0; }

      /* Before exec (reload): a caught signal reverts to its default
         action across exec, which for SIGUSR2 is to terminate; ignored,
         it stays ignored until the new program installs its handler. */
      long facet_jobs_ignore(void) { return signal(SIGUSR2, SIG_IGN) == SIG_ERR ? -1 : 0; }

      /* Worker: wake the master (its parent) after queueing a job. */
      long facet_jobs_wake(void) {
        pid_t p = getppid();
        return p > 1 ? (long)kill(p, SIGUSR2) : -1;
      }
    C

    ffi_func :facet_jobs_listen, [], :long
    ffi_func :facet_jobs_asked_p, [], :long
    ffi_func :facet_jobs_ignore, [], :long
    ffi_func :facet_jobs_wake, [], :long
  end

  def self.jobs_listen
    return nil unless Facet.jobs_enabled?
    $facet_jobs_listening = JobsNative.facet_jobs_listen == 0
    nil
  end

  def self.jobs_runner_at_boot?
    return false unless Facet.jobs_enabled?
    was = ENV["FACET_JOBS_RUNNER"].to_s
    ENV.delete("FACET_JOBS_RUNNER")
    return true if was == "1" || $facet_jobs_waiting || !$facet_jobs_listening
    return true unless RUNNER_HOOKS.empty?
    return true if ENV["FACET_JOBS_EAGER"] == "1"
    JOB_CLASSES.each { |c| return true unless FRAMEWORK_JOBS.include?(c) }
    $facet_jobs_lazy = true
    false
  end

  def self.jobs_runner_requested?
    $facet_jobs_lazy && JobsNative.facet_jobs_asked_p == 1
  end

  # In the database-setup child: anything queued (or left running by a
  # runner that died) that the runner must pick up?
  def self.jobs_waiting?
    return false unless Facet.jobs_enabled?
    !DB.execute("SELECT id FROM facet_jobs WHERE status IN ('ready', 'running') LIMIT 1").empty?
  rescue => e
    true # cannot tell: start the runner
  end

  def self.jobs_before_exec(runner_started)
    return nil unless $facet_jobs_listening
    JobsNative.facet_jobs_ignore
    # the new program starts its runner at once if this one had one
    ENV["FACET_JOBS_RUNNER"] = runner_started ? "1" : "0"
    nil
  end

  def self.run_job_runner
    Jobs.setup!
    Jobs.run_forever
  end

  # The job tables exist before any worker forks (so a request can enqueue
  # before the runner has booted).
  class << self
    alias_method :facet_boot_database_without_jobs, :boot_database
  end

  def self.boot_database(migrate)
    n = facet_boot_database_without_jobs(migrate)
    Jobs.setup! unless DB.readonly? # a read-only database holds no job queue
    n
  end
end
