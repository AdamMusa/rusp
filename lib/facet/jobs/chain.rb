# Job chains (Laravel's Bus::chain): jobs that run one after another, each
# only once the previous one succeeded.
#
#   chain = Facet::Chain.new(args: { "podcast_id" => 7 })
#             .add(ProcessPodcastJob, "step" => "process")
#             .add(OptimizePodcastJob)
#             .add(ReleasePodcastJob)
#             .on_failure(PodcastFailedJob)   # a job failed for good: the rest never runs (Laravel's catch)
#             .dispatch
#   chain.id
#   Facet::Chain.find(id).position / .total / .finished? / .failed?
#
# Each job gets the chain's args merged under its own. A job that raises
# is retried as its class says (retry_on); only when it fails for good, or
# is discarded, does the chain stop and on_failure run, with the chain's
# args plus "failed_job" (its class) and "chain_id". The chain's state is a
# row of facet_chains in the app's database; the next job is enqueued in
# the job runner as the previous one finishes.
module Facet
  class Chain
    attr_reader :id, :total, :position, :status

    def initialize(args: nil)
      @id = 0
      @args = args.nil? ? {} : args
      @jobs = [""]
      @jobs.pop
      @job_args = []
      @catch = ""
      @total = 0
      @position = 0
      @status = "pending"
    end

    def add(job, args = {})
      @jobs << Batch.class_name(job)
      @job_args << args
      self
    end

    def on_failure(job)
      @catch = Batch.class_name(job)
      self
    end

    def self.setup!
      DB.execute("CREATE TABLE IF NOT EXISTS facet_chains (id #{DB.pk_sql}, steps TEXT NOT NULL, position INTEGER NOT NULL DEFAULT 0, " \
                 "total INTEGER NOT NULL, status #{DB.kind == 0 ? "TEXT" : "varchar(16)"} NOT NULL, catch_job TEXT NOT NULL, " \
                 "args TEXT NOT NULL, created_at bigint NOT NULL, finished_at bigint NOT NULL DEFAULT 0)")
    end

    # Stores the chain and enqueues its first job.
    def dispatch
      raise Error, "an empty chain" if @jobs.empty?
      Chain.setup!
      steps = []
      @jobs.each_with_index { |c, i| steps << [c, JSON.generate(@job_args[i])] }
      now = Time.now.to_i
      DB.transaction do
        DB.execute("INSERT INTO facet_chains (steps, total, status, catch_job, args, created_at) VALUES (?, ?, 'running', ?, ?, ?)",
                   [JSON.generate(steps), @jobs.size, @catch, JSON.generate(@args), now])
        @id = DB.last_insert_row_id.to_i
        Chain.push_step(@id, @jobs[0], JSON.generate(@args), JSON.generate(@job_args[0]))
      end
      @total = @jobs.size
      @status = "running"
      self
    end

    #: (Integer, String, String, String) -> void
    def self.push_step(id, cname, chain_args, own_args)
      a = JSON.parse(chain_args)
      a = {} unless a.is_a?(Hash)
      o = JSON.parse(own_args)
      o.each { |k, v| a[k] = v } if o.is_a?(Hash)
      a["_chain_id"] = id
      Jobs.push(cname, a, Time.now.to_i, Batch.queue_of(cname), 0, 0)
    end

    def self.find(id)
      Chain.setup!
      rows = DB.execute("SELECT * FROM facet_chains WHERE id = ?", [id.to_i])
      return nil if rows.empty?
      c = Chain.new
      c.facet_load(rows[0])
      c
    end

    def facet_load(r)
      @id = r["id"].to_i
      @total = r["total"].to_i
      @position = r["position"].to_i
      @status = r["status"].to_s
      @catch = r["catch_job"].to_s
    end

    def finished?
      @status == "finished"
    end

    def failed?
      @status == "failed"
    end

    def as_json
      { "id" => @id, "total" => @total, "position" => @position, "status" => @status }
    end

    # A chained job finished (ok) or failed for good: the next one, or
    # on_failure.
    #: (Integer, bool, String) -> void
    def self.progress(id, ok, cname)
      Chain.setup!
      rows = DB.execute("SELECT * FROM facet_chains WHERE id = ?", [id])
      return if rows.empty?
      r = rows[0]
      return unless r["status"].to_s == "running"
      if ok
        pos = r["position"].to_i + 1
        steps = JSON.parse(r["steps"].to_s)
        if pos >= r["total"].to_i
          DB.execute("UPDATE facet_chains SET position = ?, status = 'finished', finished_at = ? WHERE id = ?", [pos, Time.now.to_i, id])
        else
          DB.transaction do
            DB.execute("UPDATE facet_chains SET position = ? WHERE id = ?", [pos, id])
            step = steps[pos]
            Chain.push_step(id, step[0].to_s, r["args"].to_s, step[1].to_s)
          end
        end
      else
        DB.execute("UPDATE facet_chains SET status = 'failed', finished_at = ? WHERE id = ?", [Time.now.to_i, id])
        c = r["catch_job"].to_s
        unless c.empty?
          a = JSON.parse(r["args"].to_s)
          a = {} unless a.is_a?(Hash)
          a["chain_id"] = id
          a["failed_job"] = cname
          Jobs.push(c, a, Time.now.to_i, Batch.queue_of(c), 0, 0)
        end
      end
    end
  end

  module Jobs
    def self.chain_progress(args_json, ok, cname)
      return unless args_json.include?("\"_chain_id\"")
      a = JSON.parse(args_json)
      return unless a.is_a?(Hash)
      Chain.progress(a["_chain_id"].to_i, ok, cname)
    end
  end

  class Job
    # The chain this job belongs to (0 outside one).
    def chain_id
      a = arguments
      return 0 unless a.is_a?(Hash)
      a["_chain_id"].to_i
    end
  end
end
