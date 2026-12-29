# The tools an app mounts in config/routes.rb (docs/modules.md):
#
#   mount Rusp::Admin => "/admin"                           # lib/rusp/admin, cli/admin.rb
#   mount Rusp::Dashboard => "/dashboard"                   # lib/rusp/telemetry/dashboard*.rb
#   mount Rusp::Jobs => "/jobs"                             # lib/rusp/jobs/monitor.rb
#   mount Rusp::Mailbox => "/mail" if Rusp.env.development? # lib/rusp/mailer/inbox.rb
#   mount MyAdmin => "/admin"                               # anything with self.rusp_mount(router, path)
#
# `rusp build` reads the mount lines as text. A tool is compiled in only
# when a line mounts it (the mailbox only in development builds), so an
# app that deletes a line builds the binary it would have had without the
# tool. Each mount line becomes `X.rusp_mount(self, "/path")` in
# build/routes.rb (the routes block's router is `self`); a tool left out
# of this build becomes `nil`, so the line numbers stay the same.
#
# build/modules.rb holds what knows the app: the mounted tools'
# controllers (RuspDashboardController, RuspJobsController,
# RuspMailboxController, each a subclass of ApplicationController with
# the default access rule: a signed-in admin), the parts of
# Rusp::Authorization that read the users table, and `admin:create`.
# An app file app/controllers/rusp_<tool>_controller.rb replaces the
# generated controller.
$rusp_auth_quiet = false        # gen_authentication and gen_admin without their closing notes (rusp new)
$rusp_cli_admin_create = false  # build/modules.rb defines Rusp::Admin.dispatch_command

module RuspCLI
  # [constant in config/routes.rb, tool]
  MODULE_TOOLS = [["Rusp::Admin", "admin"], ["Rusp::Dashboard", "dashboard"], ["Rusp::Jobs", "jobs"], ["Rusp::Mailbox", "mailbox"]]
  MOUNT_LINE = /\A(\s*)mount\s+([A-Z][\w:]*)\s*(?:=>|,\s*at:)\s*(["'][^"']*["'])(.*)\z/

  # Every mount line of config/routes.rb: [constant, path, line number].
  #: () -> Array[Array[String]]
  def self.mount_lines
    out = [[""]].first(0)
    return out unless File.exist?("config/routes.rb")
    File.read("config/routes.rb").split("\n").each_with_index do |line, i|
      m = line.match(MOUNT_LINE)
      next if m.nil?
      lit = m[3].to_s
      out << [m[2].to_s, lit[1, lit.length - 2].to_s, (i + 1).to_s]
    end
    out
  end

  # The tool a constant names ("" for any other).
  def self.mount_tool(const)
    MODULE_TOOLS.each { |t| return t[1].to_s if t[0] == const }
    ""
  end

  def self.tool_mounted?(tool)
    mount_lines.any? { |l| mount_tool(l[0].to_s) == tool }
  end

  # The path a tool is mounted at ("" when it is not).
  def self.tool_mount_path(tool)
    mount_lines.each { |l| return l[1].to_s if mount_tool(l[0].to_s) == tool }
    ""
  end

  # Does the app mount its tools in config/routes.rb (as every app `rusp
  # new` makes does)? Then a tool is in the build exactly when a line
  # mounts it. An app with none of that keeps the older defaults: the
  # admin whenever app/admin has resources, the dashboard at
  # /rusp/dashboard in development builds.
  def self.tools_app?
    return true if mount_lines.any? { |l| !mount_tool(l[0].to_s).empty? }
    routes = File.exist?("config/routes.rb") ? File.read("config/routes.rb") : ""
    routes.include?("docs/modules.md") # (the comment rusp new writes above the mount lines)
  end

  # Which tools this build compiles in. mode/dev as for build; the
  # mailbox only in development builds, the dashboard and the job
  # monitor not in test or runner builds.
  #: (String, bool, bool) -> Array[String]
  def self.tools_compiled(mode, dev, uses_db)
    out = [""].first(0)
    out << "admin" if uses_db && tool_mounted?("admin")
    out << "dashboard" if mode == "app" && tool_mounted?("dashboard")
    out << "jobs" if uses_db && mode == "app" && tool_mounted?("jobs")
    out << "mailbox" if uses_db && mode == "app" && dev && tool_mounted?("mailbox")
    out
  end

  # Is Rusp::Authorization compiled in: with the admin, or named by the app.
  def self.authorization_used?(tools)
    tools.include?("admin") || app_source_match?(/Rusp::Authorization\b|\bhas_permission\?|\bpermission\?\(|\ballowed_to\?/) ||
      Dir.glob("app/views/**/*.erb").any? { |f| File.read(f).match?(/\bhas_permission\?|\ballowed_to\?/) }
  end

  # build/routes.rb: config/routes.rb with each mount line compiled;
  # answers the file the manifest loads.
  #: (String, Array[String]) -> String
  def self.compile_routes(root, tools)
    src = File.read("config/routes.rb")
    return File.join(root, "config/routes") if mount_lines.empty?
    out = +""
    src.split("\n", -1).each_with_index do |line, i|
      m = line.match(MOUNT_LINE)
      if m.nil?
        out << line
      else
        const = m[2].to_s
        tool = mount_tool(const)
        rest = m[4].to_s
        cond = rest.match(/\A\s*,?[^#]*?\s((?:if|unless)\s.+)\z/)
        tail = cond.nil? ? "" : " " + cond[1].to_s
        if tool.empty? || tools.include?(tool)
          out << m[1].to_s << const << ".rusp_mount(self, " << m[3].to_s << ")" << tail
        else
          out << m[1].to_s << "nil # mount " << const << " (not in this build)"
        end
      end
      out << "\n" unless i == src.split("\n", -1).size - 1
    end
    File.write("build/routes.rb", out)
    File.join(root, "build/routes")
  end

  # The health check (GET /up) of an app that mounts its tools is the
  # route its config/routes.rb draws (`rusp new` writes one): without
  # that line, and without a Rusp.health_check call, there is none. Apps
  # from before keep the implicit /up.
  def self.health_check_off?
    return false unless tools_app?
    routes = File.read("config/routes.rb").lines.reject { |l| l.strip.start_with?("#") }.join
    return false if routes.include?("rusp/health#show") || routes.match?(/^\s*health_check\b/)
    Dir.glob("{config,app}/**/*.rb").none? do |f|
      File.read(f).lines.any? { |l| !l.strip.start_with?("#") && l.match?(/Rusp\.health_check\b/) }
    end
  end

  # Does a config file set config.admin / dashboard / jobs / mailbox (then
  # lib/rusp/support/tool_settings.rb is loaded after the configuration)?
  def self.tool_settings_used?
    Dir.glob("config/{application.rb,environments/*.rb,initializers/*.rb}").any? do |f|
      File.read(f).lines.any? { |l| !l.strip.start_with?("#") && l.match?(/config\.(admin|dashboard|jobs|mailbox)\./) }
    end
  end

  # Manifest lines for the tools' libraries, after Rusp's own services
  # (the job queue and the mailer must be loaded first).
  #: (String, String, Array[String], bool) -> void
  def self.tools_requires(m, lib, tools, auth)
    m << "require_relative #{File.join(lib, "rusp/auth/authorization").dump}\n" if auth
    m << "require_relative #{File.join(lib, "rusp/jobs/monitor").dump}\n" if tools.include?("jobs")
    m << "require_relative #{File.join(lib, "rusp/mailer/inbox").dump}\n" if tools.include?("mailbox")
    m << "$rusp_dashboard_mounted = true\n" if tools.include?("dashboard")
    nil
  end

  # app/controllers/rusp_<tool>_controller.rb: the app's own controller
  # for a tool (it replaces the generated one).
  def self.tool_controller_overridden?(tool)
    File.exist?("app/controllers/rusp_#{tool}_controller.rb")
  end

  # Is f one of those files? (Loaded after the tools' own code.)
  def self.tool_controller_file?(f)
    MODULE_TOOLS.any? { |t| f == "app/controllers/rusp_#{t[1]}_controller.rb" }
  end

  # What the default access rule may call: [has current_user, users have admin, sign-in path code].
  #: () -> Array[String]
  def self.tools_auth_info
    ctrl = Dir.glob("app/controllers/**/*.rb").map { |f| File.read(f) }.join("\n")
    has_user = ctrl.include?("def current_user") || ctrl.include?("include Authentication")
    users = admin_find_model(admin_models, "User")
    admin_col = !users.nil? && users.column?("admin")
    routes = File.exist?("config/routes.rb") ? File.read("config/routes.rb") : ""
    [has_user ? "1" : "", admin_col ? "1" : "", routes.include?("\"/sign_in\"") ? "1" : ""]
  end

  # The before_action of a mounted tool's controller: its public setting,
  # then the app's authenticate_with rules, then the default (a signed-in
  # admin; signed-out visitors go to the admin's login page or /sign_in).
  #: (String, String, String, Array[String], bool) -> String
  def self.tool_guard_code(name, public_expr, hooks_expr, info, admin)
    c = +"  def rusp_tool_guard\n    @rusp_authorized = true\n"
    c << "    Rusp::Telemetry.ignore_request\n" if name == "dashboard"
    c << "    return if #{public_expr}\n"
    c << "    hooks = #{hooks_expr}\n    unless hooks.empty?\n      ok = true\n      hooks.each do |hk|\n"
    c << "        allowed = begin\n          hk.call(self) ? true : false\n        rescue => e\n          Rusp.log_error(e, #{(name + " authenticate_with").dump})\n          false\n        end\n"
    c << "        ok = false unless allowed\n      end\n      return if ok\n      return rusp_tool_refuse(\"You may not use this page.\")\n    end\n"
    # no rule: open in development and test (this machine), closed elsewhere
    c << "    unless Rusp.tool_login?(#{name.dump})\n      return if Rusp.tool_open_env? && Rusp.dev_client?(request)\n"
    c << "      return rusp_tool_closed\n    end\n"
    if info[0] == "1" && info[1] == "1"
      c << "    u = current_user\n    return if !u.nil? && u.admin?\n    if u.nil?\n"
      login = admin ? "(Rusp::Admin.has_login? ? Rusp::Admin.login_path : #{info[2] == "1" ? "\"/sign_in\"" : "\"\""})" : (info[2] == "1" ? "\"/sign_in\"" : "\"\"")
      c << "      to = #{login}\n"
      c << "      if request.get? && !to.empty?\n        session[:return_to] = request.target\n        redirect_to to, status: :see_other\n        return\n      end\n"
      c << "      head(:unauthorized)\n      return\n    end\n"
      c << "    rusp_tool_refuse(\"Only admins may use this page.\")\n"
    else
      c << "    rusp_tool_refuse(\"No access rule: sign in as an admin needs users with an admin column (rusp generate authentication), or set one with authenticate_with (docs/modules.md).\")\n"
    end
    c << "  end\n\n"
    what = name == "dashboard" ? "The dashboard" : name == "jobs" ? "The job monitor" : "The mail inbox"
    setting = name == "jobs" ? "Rusp::Jobs" : name == "dashboard" ? "Rusp::Dashboard" : "Rusp::Mailbox"
    c << "  def rusp_tool_closed\n    render html: \"<!doctype html><html lang=\\\"en\\\"><head><meta charset=\\\"utf-8\\\"><meta name=\\\"robots\\\" content=\\\"noindex\\\">" \
         "<title>Not found</title></head><body style=\\\"font:16px/1.5 system-ui,sans-serif;max-width:560px;margin:15vh auto;padding:0 20px\\\">" \
         "<h1>#{what} is closed here</h1><p>Outside development it opens only with an access rule: <code>#{setting}.authenticate :admin</code> " \
         "(signed-in admins) in config/initializers, or <code>config.#{name}.public = true</code> (docs/modules.md).</p></body></html>\", status: 404\n  end\n\n"
    c << "  def rusp_tool_refuse(msg)\n    render html: \"<!doctype html><html lang=\\\"en\\\"><head><meta charset=\\\"utf-8\\\"><meta name=\\\"robots\\\" content=\\\"noindex\\\">" \
         "<title>Not allowed</title></head><body style=\\\"font:16px/1.5 system-ui,sans-serif;max-width:560px;margin:15vh auto;padding:0 20px\\\">" \
         "<h1>Not allowed</h1><p>\" + Rusp.escape_html(msg) + \"</p></body></html>\", status: 403\n  end\n"
    c
  end

  # build/modules.rb (written only when something in it is used; removed
  # otherwise, so no trace of a removed tool stays in build/).
  #: (Array[String], bool, bool) -> bool
  def self.compile_modules(tools, auth, uses_db)
    path = "build/modules.rb"
    $rusp_cli_admin_create = false
    parent = File.exist?("app/controllers/application_controller.rb") ? "ApplicationController" : "Rusp::Controller"
    info = tools_auth_info
    admin = tools.include?("admin")
    code = +"# Generated by `rusp build` from config/routes.rb (the mounted tools). Do not edit.\n"
    used = false
    if tools.include?("dashboard") && !tool_controller_overridden?("dashboard")
      used = true
      code << "class RuspDashboardController < #{parent}\n  include Rusp::Dashboard::Actions\n  protect_from_forgery\n  before_action :rusp_tool_guard\n\n"
      %w[index show_page trace job retry_job discard_job retry_all discard_all pause_queue resume_queue data].each do |a|
        code << "  def #{a}\n    dash_#{a}\n  end\n\n"
      end
      code << tool_guard_code("dashboard", "Rusp::Dashboard.public?", "Rusp::Dashboard::HOOKS", info, admin) << "end\n\n"
    end
    if tools.include?("jobs") && !tool_controller_overridden?("jobs")
      used = true
      code << "class RuspJobsController < #{parent}\n  include Rusp::JobsMonitor::Actions\n  protect_from_forgery\n  before_action :rusp_tool_guard\n\n"
      [%w[index index], %w[show show], %w[data data], %w[recurring recurring], %w[retry_job retry], %w[discard_job discard],
       %w[retry_all retry_all], %w[discard_all discard_all], %w[pause pause], %w[resume resume]].each do |pair|
        code << "  def #{pair[0]}\n    jobs_#{pair[1]}\n  end\n\n"
      end
      code << tool_guard_code("jobs", "Rusp::JobsMonitor.public?", "Rusp::JobsMonitor::HOOKS", info, admin) << "end\n\n"
    end
    if tools.include?("mailbox") && !tool_controller_overridden?("mailbox")
      used = true
      code << "class RuspMailboxController < #{parent}\n  include Rusp::MailInbox::Actions\n  protect_from_forgery\n  before_action :rusp_mailbox_guard\n\n"
      [%w[index index], %w[show show], %w[html html], %w[text text], %w[raw raw], %w[attachment attachment], %w[destroy destroy],
       %w[clear clear], %w[poll poll]].each do |pair|
        code << "  def #{pair[0]}\n    inbox_#{pair[1]}\n  end\n\n"
      end
      code << "end\n\n"
    end
    if auth && uses_db
      used = true
      code << "module Rusp\n  module Authorization\n"
      admin_models.each { |mdl| code << "    model #{mdl.table.dump}\n" unless mdl.cls == "Session" || mdl.table.empty? }
      code << "    permission \"groups.manage\", \"Can manage groups and their permissions\"\n" if admin
      users = admin_find_model(admin_models, "User")
      if !users.nil? && info[1] == "1"
        label = users.column?("email") ? "u.email.to_s" : (users.column?("name") ? "u.name.to_s" : "u.id.to_s")
        code << "\n    def self.superuser?(u)\n      !u.nil? && u.admin? ? true : false\n    end\n"
        code << "\n    def self.any_superuser?\n      User.where(admin: true).count > 0\n    end\n"
        code << "\n    def self.user_id(u)\n      u.nil? ? 0 : u.id.to_i\n    end\n"
        code << "\n    def self.user_choices\n      out = [[\"\"]]\n      out.clear\n      User.order(:id).limit(500).each { |u| out << [u.id.to_s, #{label}] }\n      out\n    end\n"
      elsif !users.nil?
        code << "\n    def self.user_id(u)\n      u.nil? ? 0 : u.id.to_i\n    end\n"
      end
      code << "  end\nend\n\n"
      if admin && !users.nil? && info[1] == "1" && users.secure_password && users.column?("email")
        code << ADMIN_CREATE_CODE
        $rusp_cli_admin_create = true # build: Rusp::Admin.dispatch_command(ARGV) before the db: tasks
      end
    end
    if used
      File.write(path, code)
    elsif File.exist?(path)
      File.delete(path)
    end
    used
  end

  # bin/<app> admin:create EMAIL [--password PW] (rusp admin:create): makes
  # (or promotes) a superuser. The password: --password, else
  # RUSP_ADMIN_CREATE_PASSWORD.
  ADMIN_CREATE_CODE = <<~'RUBY'
    module Rusp
      module Admin
        def self.dispatch_command(argv)
          return unless argv[0].to_s == "admin:create"
          email = ""
          password = ENV["RUSP_ADMIN_CREATE_PASSWORD"].to_s
          i = 1
          while i < argv.size
            a = argv[i].to_s
            if a == "--password" || a == "-p"
              password = argv[i + 1].to_s
              i += 1
            elsif a.start_with?("--password=")
              password = a[11, a.length - 11].to_s
            elsif !a.start_with?("-")
              email = a.strip.downcase
            end
            i += 1
          end
          if email.empty? || !email.include?("@")
            $stderr.puts "usage: admin:create EMAIL [--password PW] (or RUSP_ADMIN_CREATE_PASSWORD)"
            exit(1)
          end
          Rusp.migrate!
          user = User.find_by(email: email)
          created = user.nil?
          user = User.new(email: email) if user.nil?
          if created && password.empty?
            $stderr.puts "admin:create: a new user needs a password (--password PW, or RUSP_ADMIN_CREATE_PASSWORD)"
            exit(1)
          end
          user.password = password unless password.empty?
          user.admin = true
          if user.save
            puts(created ? "Created admin #{email}." : "#{email} is now an admin.")
            exit(0)
          end
          $stderr.puts "admin:create: #{user.errors.full_messages.join(", ")}"
          exit(1)
        end
      end
    end
  RUBY

  # The admin controller's extra actions and permission check when the
  # routes mount the admin (compile_admin adds this to RuspAdminController).
  #: (bool, bool) -> String
  def self.admin_mount_code(auth, has_user)
    c = +""
    [%w[login login], %w[login_create login_create], %w[logout logout], %w[groups groups], %w[group_new group_new],
     %w[group_create group_create], %w[group_edit group_edit], %w[group_update group_update], %w[group_destroy group_destroy]].each do |pair|
      c << "  def #{pair[0]}\n    admin_#{pair[1]}\n  end\n\n"
    end
    if auth
      c << "  def rusp_admin_permitted?(code)\n    u = rusp_admin_user\n"
      c << "    return !@rusp_admin_basic.to_s.empty? || !Rusp::Admin::RULES.empty? if u.nil?\n"
      c << "    return Rusp::Authorization.allowed?(u, code) unless Rusp::Authorization::HOOKS.empty?\n"
      c << "    list = @rusp_admin_perms\n    if list.nil?\n      list = Rusp::Authorization.permissions_of(u)\n      @rusp_admin_perms = list\n    end\n"
      c << "    list.include?(code)\n  end\n\n"
      c << "  def rusp_admin_first_admin_hint?\n    !Rusp::Authorization.any_superuser?\n  end\n\n"
    end
    c
  end

  # The admin's routes come from the mount line (Rusp::Admin.rusp_mount),
  # not from build/admin.rb.
  def self.admin_routes_from_mount?
    tool_mounted?("admin")
  end

  # ---- rusp new ---------------------------------------------------------------------------

  # config/routes.rb of a new app: the tools mounted, each on one line.
  #: (Array[String]) -> String
  def self.new_app_routes(skipped)
    r = +"Rusp.routes do\n  # The page at \"/\". Until the app has one, development shows Rusp's welcome page there.\n  # root \"posts#index\"\n\n"
    r << "  # 200 when the app boots and serves, for load balancers and uptime monitors (and the\n"
    r << "  # Dockerfile's HEALTHCHECK). Delete the line to turn it off; Rusp.health_check \"/up\",\n"
    r << "  # database: true in config/application.rb also checks the database (docs/modules.md).\n"
    r << "  get \"/up\", to: \"rusp/health#show\", as: \"health_check\"\n"
    tools = +""
    tools << "  mount Rusp::Admin => \"/admin\"\n" unless skipped.include?("admin")
    tools << "  mount Rusp::Dashboard => \"/dashboard\"\n" unless skipped.include?("dashboard")
    tools << "  mount Rusp::Jobs => \"/jobs\"\n" unless skipped.include?("jobs")
    tools << "  mount Rusp::Mailbox => \"/mail\" if Rusp.env.development?\n" unless skipped.include?("mailbox")
    unless tools.empty?
      r << "\n  # Rusp's tools (docs/modules.md): change a path, delete a line to leave a tool\n"
      r << "  # out of the binary, or mount another module at the same path.\n" << tools
    end
    r << "end\n"
    r
  end

  # config/admin.rb of a new app with authentication: the admin's login
  # goes through the app's own sign-in code.
  NEW_ADMIN_CONFIG = <<~'RUBY'
    # The admin panel at the path config/routes.rb mounts it on (docs/admin.md,
    # docs/modules.md in Rusp). It is always behind a login: make the first
    # admin with `bin/rusp admin:create you@example.com`.
    Rusp::Admin.brand "APP_BRAND"

    # The login form: answer the user, or nil.
    Rusp::Admin.sign_in_with do |controller, email, password|
      user = User.find_by(email: email.to_s.strip.downcase)
      ok = !user.nil? && user.authenticate(password.to_s) && !user.two_factor_enabled?
      controller.start_new_session_for(user) if ok
      ok ? user : nil
    end
    Rusp::Admin.sign_out_with { |controller| controller.terminate_session }

    # Who may use the panel: superusers (users.admin) and users with a
    # permission (their groups'); per model and action the permissions
    # decide (the Groups page). Another rule: Rusp::Admin.authenticate_with { |controller| ... }
    Rusp::Admin.authorize { |request, user| Rusp::Authorization.staff?(user) }

    # Dashboard widgets:
    # Rusp::Admin.metric("Users") { User.count }
  RUBY

  # app/admin/user_admin.rb of a new app: no lists, so the table, the form
  # and the filters follow the users table on every build (a new column
  # shows up by itself); declaring a list fixes it.
  NEW_USER_ADMIN = <<~'RUBY'
    # The admin resource for User (Users at /admin/users). With no lists
    # declared, every build reads them from the schema: a column added to
    # users appears by itself. Declare one to fix it (docs/admin.md in Rusp):
    class UserAdmin < Rusp::Admin::Resource
      menu "Accounts"
      title_field :email
      # columns :id, :email, :admin, :created_at
      # filters :admin, :created_at
      # form :email, :admin, :password
      # readonly :email_confirmed_at
    end
  RUBY

  # `rusp new`: the tools and authentication, unless left out.
  #: (String, Array[String]) -> void
  def self.new_app_tools(name, skipped)
    auth = !skipped.include?("auth")
    if auth
      $rusp_auth_quiet = true
      gen_authentication
      $rusp_auth_quiet = false
    end
    if !skipped.include?("admin")
      if auth
        write("config/admin.rb", NEW_ADMIN_CONFIG.sub("APP_BRAND", camelize(name.tr("-", "_")) + " admin"))
        write("app/admin/user_admin.rb", NEW_USER_ADMIN)
      else
        write("config/admin.rb", "# The admin panel (docs/admin.md in Rusp). Without users it is behind HTTP Basic;\n" \
                                 "# without RUSP_ADMIN_PASSWORD it stays locked.\n" \
                                 "Rusp::Admin.http_basic ENV[\"RUSP_ADMIN_USER\"] || \"admin\", ENV[\"RUSP_ADMIN_PASSWORD\"].to_s\n")
      end
    end
  end

  # ---- rusp admin:create --------------------------------------------------------------------

  # rusp admin:create EMAIL [--password PW]: a superuser (or makes an
  # existing user one), like a db: task, through the app's development
  # build. Without --password a password is asked for (twice, not echoed).
  #: (Array[String]) -> void
  def self.admin_create(args)
    die("not a Rusp app (no config/routes.rb here)") unless File.exist?("config/routes.rb")
    die("rusp admin:create: the routes do not mount Rusp::Admin") unless tool_mounted?("admin")
    email = ""
    password = ENV["RUSP_ADMIN_CREATE_PASSWORD"].to_s
    i = 0
    while i < args.size
      a = args[i].to_s
      if a == "--password" || a == "-p"
        password = args[i + 1].to_s
        i += 2
        next
      elsif a.start_with?("--password=")
        password = a.delete_prefix("--password=")
      elsif !a.start_with?("-")
        email = a
      end
      i += 1
    end
    die("usage: rusp admin:create EMAIL [--password PW]") if email.empty?
    if password.empty? && $stdin.tty?
      password = admin_prompt_password("Password: ")
      again = admin_prompt_password("Password (again): ")
      die("rusp admin:create: the passwords differ") unless password == again
    end
    ENV["RUSP_ADMIN_CREATE_PASSWORD"] = password
    interp = dev_interpreter
    if interp.empty?
      run_app(["admin:create", email], {}, true)
      return
    end
    # on the interpreter, as `rusp server` runs the app: no compile
    die("could not compile SQLite as a shared library (see above)") unless build_sqlite("shared")
    ENV["DYLD_LIBRARY_PATH"] = sqlite_dir
    ENV["LD_LIBRARY_PATH"] = sqlite_dir
    ENV["PATH"] = sqlite_dir + File::PATH_SEPARATOR + ENV["PATH"].to_s if windows_host? # (Windows finds a DLL on PATH)
    ENV["RUSP_ENV"] = ENV["RUSP_ENV"] || "development"
    main = build("app", true, false)
    exec([interp, interp], main, "admin:create", email)
  end

  def self.admin_prompt_password(label)
    $stdout.write(label)
    $stdout.flush
    system("stty -echo 2>/dev/null")
    line = $stdin.gets.to_s
    system("stty echo 2>/dev/null")
    $stdout.write("\n")
    line.chomp
  end

  # ---- rusp check / rusp build --report -----------------------------------------------------

  # `rusp check`: the mounted tools, and those left open in production.
  def self.doctor_modules
    lines = mount_lines
    return if lines.empty?
    names = lines.map { |l| (mount_tool(l[0].to_s).empty? ? l[0].to_s : mount_tool(l[0].to_s)) + " " + l[1].to_s }
    check(true, "mounted", names.join(", "))
    prod = File.exist?("config/environments/production.rb") ? File.read("config/environments/production.rb") : ""
    app = File.exist?(app_config_file) ? File.read(app_config_file) : ""
    conf = (prod + "\n" + app).lines.reject { |l| l.strip.start_with?("#") }.join
    [["dashboard", "config.dashboard.public", "RUSP_DASHBOARD_PUBLIC"], ["jobs", "config.jobs.public", "RUSP_JOBS_PUBLIC"]].each do |t|
      next unless tool_mounted?(t[0].to_s)
      if conf.gsub(/[ \t]+/, " ").include?(t[1].to_s + " = true") || ENV[t[2].to_s] == "1"
        warn_line("#{t[0]} access", "#{t[1]} = true: #{tool_mount_path(t[0].to_s)} is open to everyone in production")
      end
    end
  end

  # `rusp build --report`: which tools this release build has.
  def self.modules_report_lines
    out = [""].first(0)
    lines = mount_lines
    MODULE_TOOLS.each do |t|
      tool = t[1].to_s
      path = tool_mount_path(tool)
      state = if path.empty?
                "not mounted (not in the binary)"
              elsif tool == "mailbox"
                "mounted at #{path}: development builds only (not in this binary)"
              else
                "mounted at #{path}: in the binary"
              end
      out << "  #{tool.ljust(10)} #{state}"
    end
    lines.each do |l|
      out << "  #{l[0]} mounted at #{l[1]} (rusp_mount)" if mount_tool(l[0].to_s).empty?
    end
    out
  end
end
