# rusp_jobs's build-time half: the job monitor's library and controller. The rusp command loads it
# (cli/rusp.rb); cli/modules.rb calls what it registers.
module RuspCLI
  ($rusp_cli_tools ||= [[""]].first(0)) << ["Rusp::Jobs", "jobs", "rusp_jobs", ->(mode, _dev, uses_db) { uses_db && mode == "app" }, "jobs_requires", "jobs_module_code"]

  #: (String, Array[String]) -> void
  def self.jobs_requires(m, tools)
    m << tool_gem_require("rusp_jobs", "monitor") if tools.include?("jobs")
    nil
  end

  # RuspJobsController (app/controllers/rusp_jobs_controller.rb replaces it).
  #: (String, Array[String], bool) -> String
  def self.jobs_module_code(parent, info, admin)
    code = +""
    code << "class RuspJobsController < #{parent}\n  include Rusp::JobsMonitor::Actions\n  protect_from_forgery\n  before_action :rusp_tool_guard\n\n"
    [%w[index index], %w[show show], %w[data data], %w[recurring recurring], %w[retry_job retry], %w[discard_job discard],
     %w[retry_all retry_all], %w[discard_all discard_all], %w[pause pause], %w[resume resume]].each do |pair|
      code << "  def #{pair[0]}\n    jobs_#{pair[1]}\n  end\n\n"
    end
    code << "  def jobs_snippet\n    #{job_snippet.dump}\n  end\n\n"
    code << tool_guard_code("jobs", "Rusp::JobsMonitor.public?", "Rusp::JobsMonitor::HOOKS", info, admin) << "end\n\n"
    code
  end

  # The empty job monitor's snippet: one of the app's jobs enqueued as the
  # app would write it (`CleanupJob.perform_later(user)`).
  #: () -> String
  def self.job_snippet
    scan_classes("app/jobs").each do |c|
      cls = c[0].to_s
      next if cls == "ApplicationJob" || !cls.end_with?("Job")
      m = c[2].find { |mm| mm[0].to_s == "perform" }
      next if m.nil?
      args = m[1].to_s.split(",").map do |a|
        a = a.strip.sub(/\s*=.*\z/, "")
        (km = a.match(/\A(\w+):/)) ? "#{km[1]}: #{km[1]}" : a.delete_prefix("&").delete_prefix("**").delete_prefix("*")
      end.reject(&:empty?)
      return "#{cls}.perform_later#{args.empty? ? "" : "(" + args.join(", ") + ")"}"
    end
    "CleanupJob.perform_later   # after: rusp generate job Cleanup"
  end
end
