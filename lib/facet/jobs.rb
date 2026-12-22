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
               ["unique_key", "TEXT"], ["failed_at", "INTEGER"]]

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
      have = DB.execute("PRAGMA table_info(facet_jobs)").map { |r| r["name"].to_s }
      COLUMNS.each do |c|
        DB.execute("ALTER TABLE facet_jobs ADD COLUMN #{c[0]} #{c[1]}") unless have.include?(c[0])
      end
      DB.execute("CREATE INDEX IF NOT EXISTS index_facet_jobs_ready ON facet_jobs (status, run_at)")
      DB.execute("CREATE TABLE IF NOT EXISTS facet_job_locks (key TEXT PRIMARY KEY, job_id INTEGER, expires_at INTEGER NOT NULL)")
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
      id = DB.synchronize { DB.conn.last_insert_row_id }
      DB.execute("UPDATE facet_job_locks SET job_id = ? WHERE key = ?", [id, key]) if key
      id
    end

    # Takes a named lock until `expires_at` (or until released). Answers
    # whether this caller got it; atomic across processes.
    def self.lock(key, expires_at)
      ensure_setup
      DB.execute("DELETE FROM facet_job_locks WHERE key = ? AND expires_at <= ?", [key, Time.now.to_i])
      DB.execute("INSERT OR IGNORE INTO facet_job_locks (key, job_id, expires_at) VALUES (?, 0, ?)", [key, expires_at])
      DB.synchronize { DB.conn.changes } == 1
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
      sql = +"SELECT id, class_name, args, attempts, queue, unique_key FROM facet_jobs WHERE status = 'ready' AND run_at <= ?"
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
    def self.work_one
      now = Time.now.to_i
      rows = DB.execute(claim_sql, [now])
      return false if rows.empty?
      row = rows[0]
      id = row["id"].to_i
      # The claim is a compare-and-set, so two runners never take one job.
      DB.execute("UPDATE facet_jobs SET status = 'running' WHERE id = ? AND status = 'ready'", [id])
      claimed = DB.synchronize { DB.conn.changes }
      return true if claimed == 0
      cname = row["class_name"].to_s
      queue = row["queue"].to_s
      ukey = row["unique_key"].to_s
      attempts = row["attempts"].to_i + 1
      job = Facet.facet_job_for(cname)
      begin
        raise Error, "unknown job class #{cname} (not compiled into this binary)" if job.nil?
        execute(job, JSON.parse(row["args"].to_s), id, queue, attempts)
        DB.execute("DELETE FROM facet_jobs WHERE id = ?", [id])
        unlock(ukey)
      rescue => e
        rule = job.nil? ? ["retry", 1, 0] : job.facet_rule_for(e)
        msg = "#{e.class}: #{e.message}"
        max = rule[1].to_i
        if rule[0] == "discard"
          DB.execute("DELETE FROM facet_jobs WHERE id = ?", [id])
          unlock(ukey)
          Facet.log("job #{cname}##{id} discarded: #{msg}")
        elsif attempts >= max
          DB.execute("UPDATE facet_jobs SET status = 'dead', attempts = ?, last_error = ?, failed_at = ? WHERE id = ?",
                     [attempts, msg, Time.now.to_i, id])
          unlock(ukey)
          Facet.log("job #{cname}##{id} failed for good after #{attempts} attempts: #{msg}")
        else
          delay = backoff(rule[2].to_i, attempts)
          DB.execute("UPDATE facet_jobs SET status = 'ready', attempts = ?, last_error = ?, run_at = ? WHERE id = ?",
                     [attempts, msg, Time.now.to_i + delay, id])
          Facet.log("job #{cname}##{id} failed (attempt #{attempts}/#{max}), retrying in #{delay}s: #{msg}")
        end
      end
      true
    end

    def self.run_hooks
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
      { "counts" => totals, "queues" => queues, "failed" => failed }
    end

    def self.retry_job(id)
      DB.execute("UPDATE facet_jobs SET status = 'ready', attempts = 0, run_at = ?, failed_at = NULL WHERE id = ? AND status = 'dead'",
                 [Time.now.to_i, id.to_i])
      DB.synchronize { DB.conn.changes } > 0
    end

    def self.discard_job(id)
      DB.execute("DELETE FROM facet_jobs WHERE id = ? AND status <> 'running'", [id.to_i])
      DB.synchronize { DB.conn.changes } > 0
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

  if ENV["FACET_ENV"] == "development" || ENV["FACET_JOBS_DASHBOARD"] == "1"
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
