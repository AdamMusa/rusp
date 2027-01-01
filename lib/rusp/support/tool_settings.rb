# config.admin / config.dashboard / config.jobs / config.mailbox: the
# settings of the tools config/routes.rb mounts (docs/modules.md).
#
#   config.admin.path = "/backoffice"     # RUSP_ADMIN_PATH
#   config.dashboard.enabled = false      # RUSP_DASHBOARD=0: no routes at run time
#   config.jobs.public = true             # RUSP_JOBS_PUBLIC=1 (the admin has no public)
#
# path= moves a tool, enabled = false turns it off at run time (deleting
# its mount line leaves it out of the binary), public = true opens the
# dashboard or the job monitor to everyone. `rusp build` loads this file
# after rusp/support/configuration only when a config file uses them.
module Rusp
  class Configuration
    class Tool
      def initialize(c, name, path_var, on_var, public_var)
        @c = c
        @name = name
        @path_var = path_var
        @on_var = on_var
        @public_var = public_var
      end

      def path=(v)
        @c.knob(@name + ".path", @path_var, v.to_s)
      end

      def enabled=(v)
        @c.knob(@name + ".enabled", @on_var, v ? "1" : "0")
      end

      def public=(v)
        raise ArgumentError, "config.#{@name}.public is not a setting (the admin is always behind its login; the mailbox is for development only)" if @public_var.empty?
        @c.knob(@name + ".public", @public_var, v ? "1" : "0")
      end
    end

    def admin
      Tool.new(self, "admin", "RUSP_ADMIN_PATH", "RUSP_ADMIN", "")
    end

    def dashboard
      Tool.new(self, "dashboard", "RUSP_DASHBOARD_PATH", "RUSP_DASHBOARD", "RUSP_DASHBOARD_PUBLIC")
    end

    def jobs
      Tool.new(self, "jobs", "RUSP_JOBS_PATH", "RUSP_JOBS_MONITOR", "RUSP_JOBS_PUBLIC")
    end

    def mailbox
      Tool.new(self, "mailbox", "RUSP_MAIL_INBOX_PATH", "RUSP_MAIL_INBOX", "")
    end
  end
end
