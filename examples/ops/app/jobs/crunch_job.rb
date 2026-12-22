# Runs in the job-runner process: CrunchJob.perform_later("mode" => "fail")
class CrunchJob < Facet::Job
  retry_on attempts: 1

  def perform(args)
    raise RuntimeError, "crunch failed on purpose" if args["mode"] == "fail"
    Note.count
  end
end
