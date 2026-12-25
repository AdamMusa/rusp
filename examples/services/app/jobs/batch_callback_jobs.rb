# The callbacks of a demo batch record that they ran (and with which args).
class BatchSuccessJob < Rusp::Job
  def perform(args)
    ScheduleRun.create(name: "batch:success:#{args["batch_id"]}:#{args["label"]}")
  end
end

class BatchFailureJob < Rusp::Job
  def perform(args)
    ScheduleRun.create(name: "batch:failure:#{args["batch_id"]}")
  end
end

class BatchCompleteJob < Rusp::Job
  def perform(args)
    ScheduleRun.create(name: "batch:complete:#{args["batch_id"]}")
  end
end
