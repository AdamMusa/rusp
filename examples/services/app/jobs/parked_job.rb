# Sits in a queue the runner does not work (see FACET_QUEUES in the tests).
class ParkedJob < Facet::Job
  queue_as :parked

  def perform(args)
  end
end
