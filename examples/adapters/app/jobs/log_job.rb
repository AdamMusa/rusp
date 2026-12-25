# Runs in the job-runner process: writes a row the test looks for.
class LogJob < Rusp::Job
  def perform(args)
    JobLog.create!(message: args["message"].to_s)
  end
end
