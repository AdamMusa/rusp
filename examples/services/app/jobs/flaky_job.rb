class FlakyError < StandardError
end

# Fails twice, then succeeds: retry_on with a per-error policy, callbacks.
class FlakyJob < Facet::Job
  retry_on FlakyError, wait: 0, attempts: 3
  before_perform :count_attempt
  after_perform { |job| ScheduleRun.create(name: "flaky:done:#{job.executions}") }

  def perform(args)
    raise FlakyError, "not yet" if Facet.cache.read("flaky:attempts").to_s.to_i < 3
  end

  private

  def count_attempt
    Facet.cache.increment("flaky:attempts")
  end
end
