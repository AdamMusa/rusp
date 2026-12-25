class DiscardedJob < Rusp::Job
  discard_on ArgumentError

  def perform(args)
    raise ArgumentError, "never mind"
  end
end
