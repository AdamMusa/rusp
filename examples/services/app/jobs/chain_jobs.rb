# A demo chain: each step records that it ran, in order; one can fail.
class ChainStepJob < Rusp::Job
  retry_on attempts: 1

  def perform(args)
    raise "step #{args["step"]} failed" if args["fail"].to_s == args["step"].to_s
    ScheduleRun.create(name: "chain:#{chain_id}:#{args["step"]}:#{args["label"]}")
  end
end

class ChainFailedJob < Rusp::Job
  def perform(args)
    ScheduleRun.create(name: "chain:#{args["chain_id"]}:failed:#{args["failed_job"]}")
  end
end
