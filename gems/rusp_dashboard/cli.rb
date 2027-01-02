# rusp_dashboard's build-time half: the dashboard's controller in tmp/rusp/modules.rb. The rusp command loads it
# (cli/rusp.rb); cli/modules.rb calls what it registers.
module RuspCLI
  ($rusp_cli_tools ||= [[""]].first(0)) << ["Rusp::Dashboard", "dashboard", "rusp_dashboard", ->(mode, _dev, _uses_db) { mode == "app" }, "", "dashboard_module_code"]

  # The manifest lines of the dashboard (telemetry_requires, after Rusp's telemetry).
  #: (String, bool) -> void
  def self.dashboard_requires(m, uses_db)
    m << tool_gem_require("rusp_dashboard", "dashboard")
    m << tool_gem_require("rusp_dashboard", "dashboard_db") if uses_db
    nil
  end

  # RuspDashboardController (app/controllers/rusp_dashboard_controller.rb replaces it).
  #: (String, Array[String], bool) -> String
  def self.dashboard_module_code(parent, info, admin)
    code = +""
    code << "class RuspDashboardController < #{parent}\n  include Rusp::Dashboard::Actions\n  protect_from_forgery\n  before_action :rusp_tool_guard\n\n"
    %w[index show_page trace job retry_job discard_job retry_all discard_all pause_queue resume_queue data].each do |a|
      code << "  def #{a}\n    dash_#{a}\n  end\n\n"
    end
    code << tool_guard_code("dashboard", "Rusp::Dashboard.public?", "Rusp::Dashboard::HOOKS", info, admin) << "end\n\n"
    code
  end
end
