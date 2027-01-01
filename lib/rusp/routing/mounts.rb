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
# Who may use a mounted tool is decided in the routes too:
#
#   authenticate :user, ->(u) { u.admin? } do   # signed in, and the rule holds
#     mount Rusp::Dashboard => "/dashboard"
#     mount Rusp::Jobs => "/jobs"
#   end
#   constraints ->(req) { req.header("x-ops") == "1" } do
#     mount Rusp::Jobs => "/jobs"                # the constraint alone decides
#   end
#
# A tool mounted inside either opens in every environment to the requests
# they let through. Mounted outside both, it opens without a sign-in in
# development and test (to this machine) and is closed (404) anywhere else.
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

  # `authenticate :user, ->(u) { ... } do ... end` around mount lines: who
  # may use the tools mounted inside (signed in, and the rule, when given,
  # answers true for the user).
  class ToolAuth
    attr_reader :scope #: String

    def initialize(scope, check)
      @scope = scope
      @check = check
    end

    # Does the rule let this signed-in user in?
    def allows?(user)
      c = @check
      return true if c.nil?
      c.call(user) ? true : false
    end
  end

  # The controllers of mounted tools that have their own login (the admin's
  # rusp_mount adds its controller): an authenticate block may not wrap them.
  OWN_LOGIN_TOOLS = [""]
  OWN_LOGIN_TOOLS.clear

  # The authenticate blocks the routes are inside while they are drawn.
  TOOL_AUTH_SCOPE = [ToolAuth.new("", nil)]
  TOOL_AUTH_SCOPE.clear
  # Per mounted tool: its authenticate rule, and whether a routes
  # constraint around its mount line decides who gets in.
  TOOL_AUTH_NAMES = [""]
  TOOL_AUTH_NAMES.clear
  TOOL_AUTH = [ToolAuth.new("", nil)]
  TOOL_AUTH.clear
  TOOL_CONSTRAINED = [""]
  TOOL_CONSTRAINED.clear

  class Router
    # `authenticate :user, ->(u) { u.admin? } do ... end`: the tools mounted
    # inside need a signed-in user (current_user) the rule accepts; signed
    # out, a visitor is sent to sign in, and a user the rule refuses gets
    # 404. It wraps mount lines only: an app's own routes are guarded by
    # their controllers (before_action).
    def authenticate(scope = :user, rule = nil, &block)
      from = @routes.size
      TOOL_AUTH_SCOPE << ToolAuth.new(scope.to_s, rule)
      instance_eval(&block)
      TOOL_AUTH_SCOPE.pop
      i = from
      n = @routes.size
      while i < n
        rt = @routes[i]
        cp = rt.controller_path
        if OWN_LOGIN_TOOLS.include?(cp)
          raise ArgumentError, "authenticate ... do: #{rt.verb} #{rt.pattern} belongs to a tool with its own login; mount it outside the block"
        end
        unless cp.start_with?("rusp_")
          raise ArgumentError, "authenticate ... do: #{rt.verb} #{rt.pattern} is not a mounted tool; guard your own routes in their controller (before_action)"
        end
        i += 1
      end
      nil
    end

    # Is a request constraint (a lambda, a RouteConstraint, a host or
    # subdomain) around the routes being drawn?
    def tool_constrained?
      @constraint_scope.each do |c|
        return true if c.is_a?(Proc) || c.is_a?(RouteConstraint)
        if c.is_a?(Hash)
          c.each do |k, _v|
            ks = k.to_s
            return true if ks == "subdomain" || ks == "host" || ks == "domain"
          end
        end
      end
      false
    end
  end

  # A tool's rusp_mount: note the authenticate block or constraint it is
  # mounted inside.
  #: (Rusp::Router, String) -> void
  def self.tool_mount_access(r, tool)
    i = TOOL_AUTH_NAMES.index(tool)
    unless i.nil?
      TOOL_AUTH_NAMES.delete_at(i)
      TOOL_AUTH.delete_at(i)
    end
    TOOL_CONSTRAINED.delete(tool)
    a = TOOL_AUTH_SCOPE.last
    unless a.nil?
      TOOL_AUTH_NAMES << tool
      TOOL_AUTH << a
    end
    TOOL_CONSTRAINED << tool if a.nil? && r.tool_constrained?
    nil
  end

  # The authenticate rule a tool is mounted inside (nil: none).
  #: (String) -> Rusp::ToolAuth?
  def self.tool_auth(tool)
    i = TOOL_AUTH_NAMES.index(tool)
    return nil if i.nil?
    TOOL_AUTH[i]
  end

  # Is the tool mounted inside a routes constraint (which alone decides)?
  #: (String) -> bool
  def self.tool_constrained?(tool)
    TOOL_CONSTRAINED.include?(tool)
  end

  # The tools whose app put them behind the admin's login with the
  # deprecated `Rusp::Dashboard.authenticate :admin` (and Jobs, Mailbox);
  # `authenticate :user, ->(u) { u.admin? } do` in config/routes.rb replaces it.
  TOOL_LOGIN = [""]
  TOOL_LOGIN.clear

  #: (String) -> void
  def self.tool_login(tool)
    TOOL_LOGIN << tool unless TOOL_LOGIN.include?(tool)
    nil
  end

  #: (String) -> bool
  def self.tool_login?(tool)
    TOOL_LOGIN.include?(tool)
  end

  # Where a tool with no access rule opens without a login: development
  # and test (to clients on this machine). Anywhere else it stays closed.
  def self.tool_open_env?
    e = ENV["RUSP_ENV"].to_s
    e == "development" || e == "test"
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

  # The routes a mount drew (rusp routes marks them "(mount Rusp::Auth)"):
  # a module that draws routes calls router.rusp_mount_source(name) before
  # and router.rusp_mount_source("") after.
  class MountSource
    attr_reader :name #: String
    attr_reader :routes #: Array[Rusp::Route]

    #: (String) -> void
    def initialize(name)
      @name = name
      @routes = [Route.new("GET", "/", "x", "x", "")]
      @routes.clear
    end
  end

  MOUNT_SOURCES = [MountSource.new("")]
  MOUNT_SOURCES.clear
  MOUNT_FROM = [0]

  class Router
    #: (String) -> void
    def rusp_mount_source(name)
      if name.empty?
        src = MOUNT_SOURCES.last
        if src
          i = MOUNT_FROM[0]
          while i < @routes.size
            src.routes << @routes[i]
            i += 1
          end
        end
      else
        MOUNT_SOURCES << MountSource.new(name)
        MOUNT_FROM[0] = @routes.size
      end
      nil
    end
  end

  class Route
    # One row of `routes`, with the mount that drew the route.
    #: () -> Array[String]
    def table_row
      from = ""
      MOUNT_SOURCES.each { |s| from = s.name if s.routes.include?(self) }
      [@name.to_s, @verb, @pattern, from.empty? ? target_text : target_text + "  (mount " + from + ")"]
    end
  end
end
