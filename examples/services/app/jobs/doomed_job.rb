class DoomedJob < Rusp::Job
  retry_on attempts: 1

  def perform(args)
    if Rusp.cache.read("doomed:fixed").nil?
      raise "broken on purpose"
    end
    ScheduleRun.create(name: "doomed:retried")
  end
end
