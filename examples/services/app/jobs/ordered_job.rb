# Records the order jobs ran in (priorities, queues).
class OrderedJob < Facet::Job
  def perform(args)
    ScheduleRun.create(name: "ordered:#{args["label"]}")
  end
end
