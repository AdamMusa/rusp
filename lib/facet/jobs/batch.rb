# Job batches (Laravel's Bus::batch, Sidekiq Pro batches):
#
#   batch = Facet::Batch.new("import", args: { "import_id" => 7 })
#             .add(ImportRowJob, "row" => 1)
#             .add(ImportRowJob, "row" => 2)
#             .on_success(ImportDoneJob)    # every job succeeded            (Laravel's then)
#             .on_failure(ImportFailedJob)  # the first job that fails for good (catch)
#             .on_complete(ImportCleanupJob) # finished or cancelled, either way (finally)
#             .dispatch
#   batch.id
#
#   b = Facet::Batch.find(id)
#   b.total_jobs / pending_jobs / failed_jobs / processed_jobs / progress (0..100)
#   b.finished? / b.cancelled? / b.cancel / b.as_json
#
#   class ImportRowJob < Facet::Job
#     def perform(args)
#       return if batch&.cancelled?
#       batch_id                              # the batch's id (0 outside one)
#     end
#   end
#
# Callback jobs are enqueued with the batch's `args` plus "batch_id". A job
# counts once: when it succeeds, or when it fails for good (retries used
# up, or discard_on); retrying a dead job later does not change the counts.
# `cancel` deletes the batch's waiting jobs and runs `on_complete`. Batches live
# in `facet_batches` in the app's database, so progress is visible from any
# worker.
module Facet
  class Batch
    attr_reader :id, :name, :total_jobs, :pending_jobs, :failed_jobs, :created_at, :finished_at, :cancelled_at

    def initialize(name = "", args: nil)
      @id = 0
      @name = name.to_s
      @args = args.nil? ? {} : args
      @jobs = [""]
      @jobs.pop
      @job_args = []
      @then = ""
      @catch = ""
      @finally = ""
      @total_jobs = 0
      @pending_jobs = 0
      @failed_jobs = 0
      @created_at = 0
      @finished_at = 0
      @cancelled_at = 0
    end

    def self.class_name(job)
      job.is_a?(String) ? job : job.name.to_s
    end

    def add(job, args = {})
      @jobs << Batch.class_name(job)
      @job_args << args
      self
    end

    def on_success(job)
      @then = Batch.class_name(job)
      self
    end

    def on_failure(job)
      @catch = Batch.class_name(job)
      self
    end

    def on_complete(job)
      @finally = Batch.class_name(job)
      self
    end

    def self.setup!
      DB.execute("CREATE TABLE IF NOT EXISTS facet_batches (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, " \
                 "total INTEGER NOT NULL, pending INTEGER NOT NULL, failed INTEGER NOT NULL DEFAULT 0, " \
                 "then_job TEXT NOT NULL DEFAULT '', catch_job TEXT NOT NULL DEFAULT '', finally_job TEXT NOT NULL DEFAULT '', " \
                 "args TEXT NOT NULL DEFAULT '{}', created_at INTEGER NOT NULL, finished_at INTEGER NOT NULL DEFAULT 0, " \
                 "cancelled_at INTEGER NOT NULL DEFAULT 0)")
    end

    # Stores the batch and enqueues its jobs (in one transaction: a runner
    # never sees half a batch).
    def dispatch
      Batch.setup!
      now = Time.now.to_i
      n = @jobs.size
      DB.transaction do
        DB.execute("INSERT INTO facet_batches (name, total, pending, then_job, catch_job, finally_job, args, created_at) " \
                   "VALUES (?, ?, ?, ?, ?, ?, ?, ?)", [@name, n, n, @then, @catch, @finally, JSON.generate(@args), now])
        @id = DB.last_insert_row_id.to_i
        @jobs.each_with_index do |cname, i|
          a = JSON.parse(JSON.generate(@job_args[i]))
          a = {} unless a.is_a?(Hash)
          a["_batch_id"] = @id # last key: Batch#cancel finds the batch's rows by it
          Jobs.push(cname, a, now, Batch.queue_of(cname), 0, 0)
        end
      end
      @total_jobs = n
      @pending_jobs = n
      @created_at = now
      Batch.finish(@id) if n == 0
      self
    end

    # The queue a job class declared (queue_as), through a throwaway instance.
    def self.queue_of(cname)
      job = Facet.facet_job_for(cname)
      raise Error, "unknown job class #{cname} (not compiled into this binary)" if job.nil?
      v = Jobs.lookup(JOB_QUEUES, job.facet_lineage)
      v.nil? ? "default" : v.to_s
    end

    def self.find(id)
      Batch.setup!
      rows = DB.execute("SELECT * FROM facet_batches WHERE id = ?", [id.to_i])
      return nil if rows.empty?
      b = Batch.new(rows[0]["name"].to_s)
      b.facet_load(rows[0])
      b
    end

    def facet_load(r)
      @id = r["id"].to_i
      @total_jobs = r["total"].to_i
      @pending_jobs = r["pending"].to_i
      @failed_jobs = r["failed"].to_i
      @created_at = r["created_at"].to_i
      @finished_at = r["finished_at"].to_i
      @cancelled_at = r["cancelled_at"].to_i
      @then = r["then_job"].to_s
      @catch = r["catch_job"].to_s
      @finally = r["finally_job"].to_s
    end

    def processed_jobs
      @total_jobs - @pending_jobs
    end

    def progress
      @total_jobs == 0 ? 100 : (processed_jobs * 100) / @total_jobs
    end

    def finished?
      @finished_at > 0
    end

    def cancelled?
      @cancelled_at > 0
    end

    def failed?
      @failed_jobs > 0
    end

    def reload
      b = Batch.find(@id)
      return self if b.nil?
      @total_jobs = b.total_jobs
      @pending_jobs = b.pending_jobs
      @failed_jobs = b.failed_jobs
      @finished_at = b.finished_at
      @cancelled_at = b.cancelled_at
      self
    end

    # Deletes the waiting jobs, marks the batch cancelled and runs on_complete.
    def cancel
      return self if cancelled? || finished?
      now = Time.now.to_i
      DB.execute("DELETE FROM facet_jobs WHERE status = 'ready' AND args LIKE ?", ["%\"_batch_id\":#{@id}}"])
      running = DB.execute("SELECT COUNT(*) AS n FROM facet_jobs WHERE args LIKE ?", ["%\"_batch_id\":#{@id}}"])[0]["n"].to_i
      DB.execute("UPDATE facet_batches SET cancelled_at = ?, pending = ? WHERE id = ?", [now, running, @id])
      @cancelled_at = now
      @pending_jobs = running
      Batch.finish(@id) if running == 0
      self
    end

    def as_json(**_o)
      { "id" => @id, "name" => @name, "total_jobs" => @total_jobs, "pending_jobs" => @pending_jobs,
        "processed_jobs" => processed_jobs, "failed_jobs" => @failed_jobs, "progress" => progress,
        "finished" => finished?, "cancelled" => cancelled?, "created_at" => @created_at, "finished_at" => @finished_at }
    end

    def self.recent(limit = 20)
      Batch.setup!
      DB.execute("SELECT * FROM facet_batches ORDER BY id DESC LIMIT ?", [limit.to_i]).map do |r|
        b = Batch.new(r["name"].to_s)
        b.facet_load(r)
        b.as_json
      end
    end

    # One of the batch's jobs is done (ok) or failed for good.
    def self.progress(id, ok)
      Batch.setup!
      if ok
        DB.execute("UPDATE facet_batches SET pending = pending - 1 WHERE id = ? AND pending > 0", [id])
      else
        DB.execute("UPDATE facet_batches SET pending = pending - 1, failed = failed + 1 WHERE id = ? AND pending > 0", [id])
      end
      rows = DB.execute("SELECT * FROM facet_batches WHERE id = ?", [id])
      return if rows.empty?
      r = rows[0]
      if !ok && r["failed"].to_i == 1 && !r["catch_job"].to_s.empty? && r["cancelled_at"].to_i == 0
        Batch.enqueue_callback(r["catch_job"].to_s, r["args"].to_s, id)
      end
      Batch.finish(id) if r["pending"].to_i <= 0
    end

    # Marks the batch finished (once) and enqueues on_success / on_complete.
    def self.finish(id)
      DB.execute("UPDATE facet_batches SET finished_at = ? WHERE id = ? AND finished_at = 0", [Time.now.to_i, id])
      return if DB.changes == 0
      r = DB.execute("SELECT * FROM facet_batches WHERE id = ?", [id])[0]
      if r["failed"].to_i == 0 && r["cancelled_at"].to_i == 0 && !r["then_job"].to_s.empty?
        Batch.enqueue_callback(r["then_job"].to_s, r["args"].to_s, id)
      end
      Batch.enqueue_callback(r["finally_job"].to_s, r["args"].to_s, id) unless r["finally_job"].to_s.empty?
    end

    def self.enqueue_callback(cname, args_json, id)
      a = JSON.parse(args_json.empty? ? "{}" : args_json)
      a = {} unless a.is_a?(Hash)
      a["batch_id"] = id
      Jobs.push(cname, a, Time.now.to_i, Batch.queue_of(cname), 0, 0)
    end
  end

  module Jobs
    # Called by the runner after each job (see work_one): batch bookkeeping.
    def self.batch_progress(args_json, ok)
      return unless args_json.include?("\"_batch_id\"")
      a = JSON.parse(args_json)
      return unless a.is_a?(Hash)
      Batch.progress(a["_batch_id"].to_i, ok)
    end
  end

  class Job
    # The batch this job belongs to (0 / nil outside one).
    def batch_id
      a = arguments
      return 0 unless a.is_a?(Hash)
      a["_batch_id"].to_i
    end

    def batch
      id = batch_id
      id == 0 ? nil : Batch.find(id)
    end
  end
end
