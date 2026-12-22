# The scheduler runs in the job-runner process. Each tick runs at most once,
# even across restarts (claimed in SQLite).
Facet.schedule do
  every 2.seconds, name: "heartbeat" do
    ScheduleRun.create(name: "heartbeat", tick: Facet::Scheduler.current_tick)
  end
  every 1.minute, CleanupJob
  every 1.hour, CleanupJob, at: ":15"
  daily at: "03:00", timezone: "Asia/Tokyo", name: "nightly" do
    Facet.log("nightly maintenance")
  end
  weekly ReportJob, on: :monday, at: "09:30", timezone: "America/New_York", args: { "kind" => "weekly" }
  cron "0 4 * * 1", ReportJob, args: { "kind" => "cron" }
  # Parked jobs are never worked in the tests (FACET_QUEUES leaves the queue
  # out), so this shows overlap prevention: one queued at a time.
  every 1.second, ParkedJob, name: "overlap", without_overlapping: true
end
