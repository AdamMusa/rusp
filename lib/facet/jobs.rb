# Background jobs, durable in SQLite (like Rails' Solid Queue).
#
#   class WelcomeEmailJob < Facet::Job
#     retry_on attempts: 5
#     def perform(args)
#       user = User.find(args["user_id"])
#       ...
#     end
#   end
#
#   WelcomeEmailJob.perform_later("user_id" => user.id)
#   WelcomeEmailJob.set(wait: 60).perform_later(...)
#
# Jobs run in their own process under the supervisor, so a job that
# crashes, leaks or hangs never touches the processes serving requests.
# A failed job is retried with exponential backoff, then kept as "dead".
module Facet
  JOB_CLASSES = []
  JOB_RETRIES = {}

  class Job
    def self.inherited(sub)
      JOB_CLASSES << sub.name.to_s
    end

    def self.retry_on(attempts: 5)
      JOB_RETRIES[name.to_s] = attempts
    end

    def self.max_attempts
      JOB_RETRIES[name.to_s] || 5
    end

    def self.perform_later(args = {})
      Jobs.enqueue(name.to_s, args, 0)
    end

    def self.perform_now(args = {})
      new.perform(JSON.parse(JSON.generate(args)))
    end

    def self.set(wait: 0)
      ScheduledJob.new(name.to_s, wait.to_i)
    end
  end

  class ScheduledJob
    def initialize(class_name, wait)
      @class_name = class_name
      @wait = wait
    end

    def perform_later(args = {})
      Jobs.enqueue(@class_name, args, @wait)
    end
  end

  module Jobs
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
      DB.execute("CREATE INDEX IF NOT EXISTS index_facet_jobs_ready ON facet_jobs (status, run_at)")
    end

    def self.enqueue(class_name, args, wait)
      now = Time.now.to_i
      DB.execute("INSERT INTO facet_jobs (class_name, args, run_at, created_at) VALUES (?, ?, ?, ?)",
                 [class_name, JSON.generate(args), now + wait, now])
      DB.synchronize { DB.conn.last_insert_row_id }
    end

    def self.counts
      out = {}
      DB.execute("SELECT status, COUNT(*) AS n FROM facet_jobs GROUP BY status").each { |r| out[r["status"].to_s] = r["n"].to_i }
      out
    end

    # Claims and runs one due job; answers false when there was none.
    def self.work_one
      now = Time.now.to_i
      rows = DB.execute("SELECT id, class_name, args, attempts FROM facet_jobs WHERE status = 'ready' AND run_at <= ? ORDER BY run_at, id LIMIT 1", [now])
      return false if rows.empty?
      row = rows[0]
      id = row["id"].to_i
      # The claim is a compare-and-set, so two runners never take one job.
      DB.execute("UPDATE facet_jobs SET status = 'running' WHERE id = ? AND status = 'ready'", [id])
      claimed = DB.synchronize { DB.conn.changes }
      return true if claimed == 0
      cname = row["class_name"].to_s
      attempts = row["attempts"].to_i + 1
      begin
        klass = Object.const_get(cname)
        klass.new.perform(JSON.parse(row["args"].to_s))
        DB.execute("DELETE FROM facet_jobs WHERE id = ?", [id])
      rescue => e
        max = Object.const_get(cname).max_attempts rescue 5
        msg = "#{e.class}: #{e.message}"
        if attempts >= max
          DB.execute("UPDATE facet_jobs SET status = 'dead', attempts = ?, last_error = ? WHERE id = ?", [attempts, msg, id])
          Facet.log("job #{cname}##{id} failed for good after #{attempts} attempts: #{msg}")
        else
          delay = 2**attempts
          DB.execute("UPDATE facet_jobs SET status = 'ready', attempts = ?, last_error = ?, run_at = ? WHERE id = ?",
                     [attempts, msg, Time.now.to_i + delay, id])
          Facet.log("job #{cname}##{id} failed (attempt #{attempts}/#{max}), retrying in #{delay}s: #{msg}")
        end
      end
      true
    end

    # The job process's main loop. Jobs left 'running' by a runner that
    # died are put back first: at-least-once delivery.
    def self.run_forever
      DB.execute("UPDATE facet_jobs SET status = 'ready' WHERE status = 'running'")
      Facet.log("job runner started")
      until Facet.stopping?
        did = false
        begin
          did = work_one
        rescue => e
          Facet.log_error(e, "job runner")
        end
        sleep 0.2 unless did
      end
      Facet.log("job runner stopped")
    end
  end

  def self.jobs_enabled?
    !JOB_CLASSES.empty?
  end

  def self.run_job_runner
    Jobs.setup!
    Jobs.run_forever
  end
end
