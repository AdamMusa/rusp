class UniqueJob < Facet::Job
  queue_as :held
  unique_for 60

  def perform(args)
  end
end
