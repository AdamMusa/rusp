class DoomedJob < Facet::Job
  retry_on attempts: 1

  def perform(args)
    if Facet.cache.read("doomed:fixed").nil?
      raise "broken on purpose"
    end
    ScheduleRun.create(name: "doomed:retried")
  end
end
