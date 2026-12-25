# Sits in a queue the runner does not work (see RUSP_QUEUES in the tests).
class ParkedJob < Rusp::Job
  queue_as :parked

  def perform(args)
  end
end
