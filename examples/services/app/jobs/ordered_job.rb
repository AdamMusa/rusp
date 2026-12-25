# Records the order jobs ran in (priorities, queues).
class OrderedJob < Rusp::Job
  def perform(args)
    ScheduleRun.create(name: "ordered:#{args["label"]}")
  end
end
