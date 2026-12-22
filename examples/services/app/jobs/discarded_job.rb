class DiscardedJob < Facet::Job
  discard_on ArgumentError

  def perform(args)
    raise ArgumentError, "never mind"
  end
end
