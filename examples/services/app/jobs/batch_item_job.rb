# One item of a demo batch: fails for good when told to.
class BatchItemJob < Facet::Job
  retry_on attempts: 1

  def perform(args)
    sleep 0.5 if args["slow"] == true
    raise "item #{args["n"]} failed" if args["fail"] == true
    Facet.cache.increment("batch:#{batch_id}:items")
  end
end
