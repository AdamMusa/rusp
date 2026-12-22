class CleanupJob < Facet::Job
  queue_as :maintenance

  def perform(args)
    ScheduleRun.where("name = 'heartbeat' AND created_at < datetime('now', '-1 day')").delete_all
  end
end
