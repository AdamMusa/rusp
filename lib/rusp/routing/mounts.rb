# Mounting a tool in config/routes.rb:
#
#   mount Rusp::Admin => "/admin"
#   mount Rusp::Dashboard => "/dashboard"
#   mount Rusp::Jobs => "/jobs"
#   mount Rusp::Mailbox => "/mail" if Rusp.env.development?
#   mount MyAdmin => "/admin"                    # any module with self.rusp_mount
#
# `rusp build` reads each `mount X => "/path"` line and compiles it as
# `X.rusp_mount(self, "/path")` inside the routes block (the router is
# `self` there), so anything that answers rusp_mount(router, path) can be
# mounted: Rusp's tools, a gem's, the app's own. A mount inside `scope`
# or `constraints(...)` gets their path prefix and conditions, like any
# route. The tools Rusp ships are compiled into the binary only when a
# line mounts them; removing the line removes the tool.
#
# These helpers are what every tool's rusp_mount shares.
module Rusp
  # A mount path, normalized: leading slash, no trailing slash; `default`
  # when the path is empty, "/" or not a plain path.
  #: (String, String) -> String
  def self.tool_path(path, default)
    p = path.to_s.strip
    p = "/" + p unless p.start_with?("/")
    p = p[0, p.length - 1].to_s while p.length > 1 && p.end_with?("/")
    return default if p == "/" || p.include?("//") || p.include?("..") || p.include?("?") || p.include?("#") || p.include?(":")
    p
  end

  # Is RUSP_ENV production (or unset, which is production)?
  def self.tool_production?
    e = ENV["RUSP_ENV"].to_s
    e.empty? || e == "production"
  end

  # The boot-time warning for a tool left open to everyone in production.
  #: (String, String, String) -> void
  def self.tool_warn_public(name, path, setting)
    return unless Rusp.tool_production?
    msg = "warning: #{name} at #{path} is open to everyone (#{setting}); anyone who finds it can see and change what it shows"
    $stderr.puts("rusp: " + msg)
    nil
  end
end
