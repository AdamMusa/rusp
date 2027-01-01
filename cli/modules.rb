# The tools an app mounts in config/routes.rb (docs/modules.md):
#
#   mount Rusp::Admin => "/admin"                           # gem rusp_admin (gems/rusp_admin)
#   mount Rusp::Dashboard => "/dashboard"                   # gem rusp_dashboard
#   mount Rusp::Jobs => "/jobs"                             # gem rusp_jobs
#   mount Rusp::Mailbox => "/mail" if Rusp.env.development? # gem rusp_mail
#   mount MyAdmin => "/admin"                               # anything with self.rusp_mount(router, path)
#
# Each of Rusp's tools is a first-party gem, versioned with Rusp, that
# `rusp new` puts in the Gemfile: its library, its build-time code and its
# generators live in gems/rusp_<tool>/ (rusp_auth holds the authentication
# generator, two-factor sign-in and OAuth). No tool gem uses another's code:
# the permissions the admin enforces (Rusp::Authorization) are core, beside
# the policies, so each gem can be swapped for another on its own.
# `rusp build` reads the mount lines as text. A tool is compiled in only
# when a line mounts it and the Gemfile names its gem (the mailbox only in
# development builds), so an app that deletes the line (and the gem)
# builds the binary it would have had without the tool. A mount line
# whose gem the Gemfile lacks stops the build with the line to add. Each mount line becomes `X.rusp_mount(self, "/path")` in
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
  MODULE_TOOLS = [["Rusp::Admin", "admin"], ["Rusp::Dashboard", "dashboard"], ["Rusp::Jobs", "jobs"], ["Rusp::Mailbox", "mailbox"], ["Rusp::Auth", "auth"]]
  # [tool, the first-party gem that is it]
  TOOL_GEMS = [["admin", "rusp_admin"], ["dashboard", "rusp_dashboard"], ["jobs", "rusp_jobs"], ["mailbox", "rusp_mail"], ["auth", "rusp_auth"]]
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

  # Does a line mount the tool? A mount line whose gem the Gemfile does not
  # name stops the build (as a database.yml adapter without its gem does).
  def self.tool_mounted?(tool)
    line = mount_lines.find { |l| mount_tool(l[0].to_s) == tool }
    return false if line.nil?
    tool_gem_required(tool, line)
    true
  end

  # The gem of a tool ("" for another).
  #: (String) -> String
  def self.tool_gem(tool)
    TOOL_GEMS.each { |t| return t[1].to_s if t[0] == tool }
    ""
  end

  $rusp_cli_tool_gems_ok = [""].first(0)   # the tool gems this command found in the Gemfile
  $rusp_cli_tool_dirs = [["", ""]].first(0) # [gem, directory] (tool_gem_dir)
  $rusp_cli_tool_lib = false                # a tool gem is compiled in: rusp's lib/ on Spinel's -I
  $rusp_cli_tool_lib_line = false           # this manifest put rusp's lib/ on $LOAD_PATH (Fluxpinel)

  # config/routes.rb mounts a tool: its gem must be in the Gemfile (an app
  # without a Gemfile, from before gems, is not asked).
  #: (String, Array[String]) -> void
  def self.tool_gem_required(tool, line)
    g = tool_gem(tool)
    return if $rusp_cli_tool_gems_ok.include?(g) || !File.exist?("Gemfile")
    die(tool_gem_problem(line)) unless gems_gemfile_names(Dir.pwd).include?(g)
    $rusp_cli_tool_gems_ok << g
  end

  # What is wrong with a mount line [constant, path, line number] whose gem
  # the Gemfile lacks.
  #: (Array[String]) -> String
  def self.tool_gem_problem(line)
    "config/routes.rb:#{line[2]} mounts #{line[0]}, but the Gemfile has no gem \"#{tool_gem(mount_tool(line[0].to_s))}\": " \
      "add it (rusp gems:check --fix adds it), or delete the mount line to leave the tool out"
  end

  # The tool gems the app needs and its Gemfile does not name: [gem, why]
  # (rusp check and rusp gems:check report them; --fix adds the lines). A
  # mount line needs its tool's gem; the app's own use of Rusp::TOTP or
  # Rusp::OAuth needs rusp_auth. An app without a Gemfile is not asked.
  #: () -> Array[Array[String]]
  def self.tool_gems_missing
    out = [[""]].first(0)
    return out unless File.exist?("Gemfile")
    names = gems_gemfile_names(Dir.pwd)
    mount_lines.each do |l|
      g = tool_gem(mount_tool(l[0].to_s))
      out << [g, "config/routes.rb:#{l[2]} mounts #{l[0]}"] unless g.empty? || names.include?(g) || out.any? { |o| o[0] == g }
    end
    unless names.include?("rusp_auth")
      what = auth_gem_uses
      out << ["rusp_auth", "the app uses #{what}"] unless what.empty?
    end
    out
  end

  # What of rusp_auth the app's own code uses ("" for nothing).
  #: () -> String
  def self.auth_gem_uses
    used = services_used
    return "Rusp::TOTP" if used.include?("totp")
    return "Rusp::OAuth" if used.include?("oauth")
    return "a model's `auth` line" if auth_macro_used?
    ""
  end

  # A library of rusp_auth that the app's own code uses (what): the Gemfile
  # must name rusp_auth.
  #: (String, String) -> String
  def self.auth_gem_file(f, what)
    if File.exist?("Gemfile") && !$rusp_cli_tool_gems_ok.include?("rusp_auth")
      names = gems_gemfile_names(Dir.pwd)
      unless names.include?("rusp_auth")
        die("the app uses #{what}, but the Gemfile has no gem \"rusp_auth\": add it (rusp gems:check --fix adds it)")
      end
      $rusp_cli_tool_gems_ok << "rusp_auth"
    end
    tool_gem_file("rusp_auth", f)
  end

  # The directory of a first-party tool gem (rusp_admin, rusp_auth, ...):
  # the app's vendor/gems copy, else the one Rusp carries (gems/) or
  # RubyGems installed.
  #: (String) -> String
  def self.tool_gem_dir(g)
    $rusp_cli_tool_dirs.each { |d| return d[1].to_s if d[0] == g }
    it = gems_integration_named(g.delete_prefix("rusp_"), Dir.pwd)
    die(missing_gem_message(g, "the build compiles it in")) if it.nil?
    $rusp_cli_tool_dirs << [g, it.dir]
    it.dir
  end

  # A file of a tool gem, as a require_relative target (no .rb).
  #: (String, String) -> String
  def self.tool_gem_file(g, f)
    File.join(tool_gem_dir(g), f)
  end

  # The manifest line that requires a tool gem's file. The tools require
  # Rusp's core by name (`require "rusp/routing/mounts"`), so rusp's lib/
  # goes on the load path: Spinel's -I when compiled (gems_include_roots),
  # $LOAD_PATH under Fluxpinel (tool_lib_line).
  #: (String, String) -> String
  def self.tool_gem_require(g, f)
    path = tool_gem_file(g, f)
    $rusp_cli_tool_lib = true
    tool_lib_line + "require_relative #{path.dump}\n"
  end

  # Under Fluxpinel, rusp's lib/ on $LOAD_PATH, once per manifest ("" when compiled: -I).
  #: () -> String
  def self.tool_lib_line
    return "" unless $rusp_cli_interpreted == true && !$rusp_cli_tool_lib_line
    $rusp_cli_tool_lib_line = true
    "$LOAD_PATH.unshift(#{File.join(RUSP_HOME, "lib").dump}) # (Rusp's tool gems require its core by name)\n"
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
    routes.include?("docs/modules.md") # (the comments rusp new writes: the health check, the mount lines)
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
    out << "auth" if uses_db && mode != "runner" && tool_mounted?("auth") # (test builds too: the app's tests sign in)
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
          # the mount line's options (`only: [...]`) go to rusp_mount
          opts = (cond.nil? ? rest : rest[0, rest.length - cond[1].to_s.length]).to_s.sub(/\s+#.*\z/, "").strip.sub(/\A,\s*/, "").strip
          out << m[1].to_s << const << ".rusp_mount(self, " << m[3].to_s << (opts.empty? ? "" : ", " + opts) << ")" << tail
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
    # (Router#authenticate, for a build that compiles none of the tools a block wraps)
    m << "require_relative #{File.join(lib, "rusp/routing/mounts").dump}\n" if routes_authenticate?
    if auth
      m << "require_relative #{File.join(lib, "rusp/controller/authorization").dump}\n" # permissions and groups (with the admin, or named by the app)
    end
    if tools.include?("auth") || auth_macro_used? # (the routes, or a model's `auth` line)
      auth_gem_file("auth", "a model's `auth` line") unless tools.include?("auth") # (the Gemfile must name rusp_auth)
      m << tool_gem_require("rusp_auth", "auth")
    end
    m << tool_gem_require("rusp_jobs", "monitor") if tools.include?("jobs")
    m << tool_gem_require("rusp_mail", "inbox") if tools.include?("mailbox")
    m << "$rusp_dashboard_mounted = true\n" if tools.include?("dashboard")
    nil
  end

  # Does config/routes.rb wrap mount lines in `authenticate ... do`?
  def self.routes_authenticate?
    return false unless File.exist?("config/routes.rb")
    File.read("config/routes.rb").lines.any? { |l| l.match?(/\A\s*authenticate\b/) }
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
    has_user = current_user_provided?
    users = admin_find_model(admin_models, "User")
    admin_col = !users.nil? && users.column?("admin")
    routes = File.exist?("config/routes.rb") ? File.read("config/routes.rb") : ""
    [has_user ? "1" : "", admin_col ? "1" : "", routes.include?("\"/sign_in\"") || user_provider_path == "/" ? "1" : ""]
  end

  # Does the app have current_user? Its own (an Authentication concern, a
  # `def current_user`), or a mounted tool's that gives one with the session
  # methods a login uses (start_new_session_for, terminate_session): the
  # tools in $rusp_cli_user_providers (a tool gem's build-time half adds
  # itself: rusp_auth's engine).
  #: () -> bool
  def self.current_user_provided?
    ctrl = Dir.glob("app/controllers/**/*.rb").map { |f| File.read(f) }.join("\n")
    ctrl.include?("def current_user") || ctrl.include?("include Authentication") || !user_provider_path.empty?
  end

  # Do start_new_session_for and terminate_session exist (the app's concern, or a provider's)?
  #: () -> bool
  def self.session_methods_provided?
    concern = File.exist?("app/controllers/concerns/authentication.rb") ? File.read("app/controllers/concerns/authentication.rb") : ""
    (concern.include?("def start_new_session_for") && concern.include?("def terminate_session")) || !user_provider_path.empty?
  end

  # Where a tool that provides current_user is mounted ("" when none is).
  #: () -> String
  def self.user_provider_path
    ($rusp_cli_user_providers || [""].first(0)).each do |t|
      mount_lines.each { |l| return l[1].to_s if mount_tool(l[0].to_s) == t }
    end
    ""
  end

  # The before_action of a mounted tool's controller: its public setting;
  # an `authenticate` block around its mount line (a signed-in user the
  # rule accepts) or a routes constraint (which alone decides); the app's
  # authenticate_with rules; then the default: open in development and
  # test (this machine), closed (404) anywhere else. The mail inbox has its
  # own guard first (development, this machine) and then the
  # authenticate block's.
  #: (String, String, String, Array[String], bool) -> String
  def self.tool_guard_code(name, public_expr, hooks_expr, info, admin)
    c = +"  def rusp_tool_guard\n    @rusp_authorized = true\n"
    if name == "mailbox"
      c << "    acc = Rusp.tool_auth(\"mailbox\")\n    unless acc.nil?\n      rusp_tool_authenticate(acc)\n      return\n    end\n"
      c << "    return unless Rusp.tool_login?(\"mailbox\")\n" # (deprecated: Rusp::Mailbox.authenticate :admin)
    else
      c << "    Rusp::Telemetry.ignore_request\n" if name == "dashboard"
      c << "    return if #{public_expr}\n"
      c << "    acc = Rusp.tool_auth(#{name.dump})\n    unless acc.nil?\n      return unless rusp_tool_authenticate(acc)\n    end\n"
      c << "    opened = !acc.nil? || Rusp.tool_constrained?(#{name.dump})\n"
      c << "    hooks = #{hooks_expr}\n    unless hooks.empty?\n      ok = true\n      hooks.each do |hk|\n"
      c << "        allowed = begin\n          hk.call(self) ? true : false\n        rescue => e\n          Rusp.log_error(e, #{(name + " authenticate_with").dump})\n          false\n        end\n"
      c << "        ok = false unless allowed\n      end\n      return if ok\n      return rusp_tool_refuse(\"You may not use this page.\")\n    end\n"
      c << "    return if opened\n"
      # no rule: open in development and test (this machine), closed elsewhere
      c << "    unless Rusp.tool_login?(#{name.dump})\n      return if Rusp.tool_open_env? && Rusp.dev_client?(request)\n"
      c << "      return rusp_tool_closed\n    end\n"
    end
    # (deprecated: Rusp::<Tool>.authenticate :admin, a signed-in admin)
    sign_in = info[2] == "1" ? "\"/sign_in\"" : "\"\""
    admin_login = admin ? "(Rusp::Admin.has_login? ? Rusp::Admin.login_path : #{sign_in})" : sign_in
    if info[0] == "1" && info[1] == "1"
      c << "    u = current_user\n    return if !u.nil? && u.admin?\n    if u.nil?\n"
      c << "      to = #{admin_login}\n"
      c << "      if request.get? && !to.empty?\n        session[:return_to] = request.target\n        redirect_to to, status: :see_other\n        return\n      end\n"
      c << "      head(:unauthorized)\n      return\n    end\n"
      c << "    rusp_tool_refuse(\"Only admins may use this page.\")\n"
    else
      c << "    rusp_tool_refuse(\"No access rule: sign in as an admin needs users with an admin column (rusp generate authentication), or set one with authenticate_with (docs/modules.md).\")\n"
    end
    c << "  end\n\n"
    # authenticate :user, ->(u) { ... } do ... end: true when the request may go on
    c << "  def rusp_tool_authenticate(acc)\n"
    if info[0] == "1"
      # signed out: the app's sign-in page (else the admin's login), back here after
      user_login = info[2] == "1" ? "\"/sign_in\"" : (admin ? "(Rusp::Admin.has_login? ? Rusp::Admin.login_path : \"\")" : "\"\"")
      c << "    u = current_user\n    if u.nil?\n      to = #{user_login}\n"
      c << "      if request.get? && !to.empty?\n        session[:return_to] = request.target\n        redirect_to to, status: :see_other\n"
      c << "      else\n        head(:unauthorized)\n      end\n      return false\n    end\n"
      c << "    return true if acc.allows?(u)\n    head(:not_found)\n    false\n  end\n\n"
    else
      c << "    rusp_tool_refuse(\"authenticate in config/routes.rb needs the app's current_user (rusp generate authentication).\")\n    false\n  end\n\n"
    end
    unless name == "mailbox"
      what = name == "dashboard" ? "The dashboard" : "The job monitor"
      const = name == "jobs" ? "Rusp::Jobs" : "Rusp::Dashboard"
      path = name == "jobs" ? "/jobs" : "/dashboard"
      c << "  def rusp_tool_closed\n    render html: \"<!doctype html><html lang=\\\"en\\\"><head><meta charset=\\\"utf-8\\\"><meta name=\\\"robots\\\" content=\\\"noindex\\\">" \
           "<meta name=\\\"viewport\\\" content=\\\"width=device-width, initial-scale=1\\\"><title>Not found</title></head>" \
           "<body style=\\\"font:16px/1.5 system-ui,sans-serif;max-width:600px;margin:15vh auto;padding:0 20px\\\">" \
           "<h1>#{what} is closed here</h1><p>It opens without a sign-in only in development and test. Elsewhere, let people in " \
           "from <code>config/routes.rb</code>:</p><pre style=\\\"background:#f4f4f5;padding:12px;border-radius:8px;overflow:auto\\\">" \
           "authenticate :user, -&gt;(u) { u.admin? } do\\n  mount #{const} =&gt; \\\"#{path}\\\"\\nend</pre>" \
           "<p>(or a <code>constraints</code> block around the mount line; docs/modules.md)</p></body></html>\", status: 404\n  end\n\n"
    end
    c << "  def rusp_tool_refuse(msg)\n    render html: \"<!doctype html><html lang=\\\"en\\\"><head><meta charset=\\\"utf-8\\\"><meta name=\\\"robots\\\" content=\\\"noindex\\\">" \
         "<title>Not allowed</title></head><body style=\\\"font:16px/1.5 system-ui,sans-serif;max-width:560px;margin:15vh auto;padding:0 20px\\\">" \
         "<h1>Not allowed</h1><p>\" + Rusp.escape_html(msg) + \"</p></body></html>\", status: 403\n  end\n"
    c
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

  # The empty inbox's snippet: a delivery through one of the app's own
  # mailers, as the app would write it (`UserMailer.welcome(user).deliver_later`);
  # the app's mailers first, the generated authentication's last.
  #: () -> String
  def self.mail_snippet
    best = ""
    scan_classes("app/mailers").each do |c|
      cls = c[0].to_s
      next if cls.end_with?("Preview") || cls == "ApplicationMailer"
      m = c[2].find { |mm| mm[0].to_s != "initialize" && !mm[0].to_s.end_with?("?") && !mm[0].to_s.end_with?("!") }
      next if m.nil?
      args = m[1].to_s.split(",").map do |a|
        a = a.strip.sub(/\s*=.*\z/, "")
        (km = a.match(/\A(\w+):/)) ? "#{km[1]}: #{km[1]}" : a.delete_prefix("&").delete_prefix("**").delete_prefix("*")
      end.reject(&:empty?)
      line = "#{cls}.#{m[0]}#{args.empty? ? "" : "(" + args.join(", ") + ")"}.deliver_later"
      return line unless cls == "AuthenticationMailer"
      best = line if best.empty?
    end
    best.empty? ? "UserMailer.welcome(user).deliver_later   # after: rusp generate mailer User welcome" : best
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
      code << "  def jobs_snippet\n    #{job_snippet.dump}\n  end\n\n"
      code << tool_guard_code("jobs", "Rusp::JobsMonitor.public?", "Rusp::JobsMonitor::HOOKS", info, admin) << "end\n\n"
    end
    if tools.include?("mailbox") && !tool_controller_overridden?("mailbox")
      used = true
      code << "class RuspMailboxController < #{parent}\n  include Rusp::MailInbox::Actions\n  protect_from_forgery\n  before_action :rusp_mailbox_guard\n  before_action :rusp_tool_guard\n\n"
      [%w[index index], %w[show show], %w[html html], %w[text text], %w[raw raw], %w[attachment attachment], %w[destroy destroy],
       %w[clear clear], %w[poll poll], %w[send_test test]].each do |pair|
        code << "  def #{pair[0]}\n    inbox_#{pair[1]}\n  end\n\n"
      end
      code << "  def inbox_snippet\n    #{mail_snippet.dump}\n  end\n\n"
      code << tool_guard_code("mailbox", "", "", info, admin) << "end\n\n"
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

  # The Gemfile lines of the tools a new app has (rusp new --skip-auth,
  # --skip-admin, ... leave theirs out; --api mounts none). The
  # development mailbox's goes in the development group
  # (new_app_dev_tool_gems). write_skeleton adds the versions.
  #: (bool) -> String
  def self.new_app_tool_gems(api)
    return "" if api
    skipped = $rusp_new_skip_tools
    lines = +""
    lines << "gem \"rusp_auth\" # authentication (rusp generate authentication), two-factor, OAuth, permissions\n" unless skipped.include?("auth")
    lines << "gem \"rusp_admin\" # the admin panel: mount Rusp::Admin\n" unless skipped.include?("admin")
    lines << "gem \"rusp_dashboard\" # the dashboard: mount Rusp::Dashboard\n" unless skipped.include?("dashboard")
    lines << "gem \"rusp_jobs\" # the job monitor: mount Rusp::Jobs\n" unless skipped.include?("jobs")
    return "" if lines.empty?
    "\n# Rusp's tools (docs/modules.md in Rusp), each mounted in config/routes.rb: delete\n# a gem and its mount line to leave the tool out of the binary.\n" + lines
  end

  #: (bool) -> String
  def self.new_app_dev_tool_gems(api)
    return "" if api || $rusp_new_skip_tools.include?("mailbox")
    "  gem \"rusp_mail\" # the mail the app sends, at /mail: mount Rusp::Mailbox\n"
  end

  # config/routes.rb of a new app: the health check route, the
  # tools mounted, each on one line, and how to open them in production.
  #: (Array[String]) -> String
  def self.new_app_routes(skipped)
    r = +"Rusp.routes do\n  # The page at \"/\". Until the app has one, development shows Rusp's welcome page there.\n  # root \"posts#index\"\n\n"
    r << "  # Health status on /up: 200 once the app boots and serves, 503 when a probe fails.\n"
    r << "  # For load balancers, uptime monitors and the Dockerfile's HEALTHCHECK (docs/modules.md).\n"
    r << "  get \"up\" => \"rusp/health#show\", as: :rusp_health_check\n"
    r << "  # health_probe :database                                       # SELECT 1 on every check\n"
    r << "  # health_probe(:cache) { Rusp.cache.write(\"health\", 1); true }\n"
    tools = +""
    tools << "  mount Rusp::Auth => \"/\"             # sign up, sign in, passwords... (config/initializers/auth.rb)\n" unless skipped.include?("auth")
    tools << "  mount Rusp::Admin => \"/admin\"\n" unless skipped.include?("admin")
    tools << "  mount Rusp::Dashboard => \"/dashboard\"\n" unless skipped.include?("dashboard")
    tools << "  mount Rusp::Jobs => \"/jobs\"\n" unless skipped.include?("jobs")
    tools << "  mount Rusp::Mailbox => \"/mail\" if Rusp.env.development?\n" unless skipped.include?("mailbox")
    unless tools.empty?
      r << "\n  # Rusp's tools (docs/modules.md): change a path, delete a line to leave a tool\n"
      r << "  # out of the binary, or mount another module at the same path.\n"
      open = %w[dashboard jobs].reject { |t| skipped.include?(t) }
      unless open.empty?
        r << "  # The dashboard and the job monitor open without a sign-in in development and\n"
        r << "  # test; elsewhere they are closed (404) until you let people in, in every\n  # environment:\n  #\n"
        r << "  #   authenticate :user, ->(u) { u.admin? } do\n"
        r << "  #     mount Rusp::Dashboard => \"/dashboard\"\n" if open.include?("dashboard")
        r << "  #     mount Rusp::Jobs => \"/jobs\"\n" if open.include?("jobs")
        r << "  #   end\n"
      end
      r << tools
    end
    r << "end\n"
    r
  end

  # config/admin.rb of a new app: the panel's settings only (who may use
  # it is app/controllers/admin/application_controller.rb).
  NEW_ADMIN_CONFIG = <<~'RUBY'
    # The admin panel's settings (docs/admin.md in Rusp). Who may use it, and
    # how its login signs in: app/controllers/admin/application_controller.rb.
    # The first admin: `bin/rusp admin:create you@example.com`.
    Rusp::Admin.brand "APP_BRAND"

    # Dashboard widgets:
    # Rusp::Admin.metric("Users") { User.count }
  RUBY

  # app/controllers/admin/application_controller.rb: who may use the admin
  # panel and how its login form signs in and out, as plain methods over
  # the app's authentication. sign_in: the login form's code (nil: no login
  # form, signed-out visitors go to sign_in_path); rule: authorize_admin's body.
  #: (String?, String, String) -> String
  def self.admin_controller_source(sign_in, rule, sign_in_path)
    c = +"# Who may use the admin panel (docs/admin.md in Rusp), and how its login signs in\n"
    c << "# and out, through the app's authentication. The panel's pages run under this\n"
    c << "# controller, so its filters apply to them too.\nmodule Admin\nend\n\n"
    c << "class Admin::ApplicationController < Rusp::Admin::Controller\n  before_action :authenticate_admin\n\n  private\n\n"
    c << "  # Every page but the login form: signed out, to the login; signed in, only\n  # the users authorize_admin accepts.\n"
    c << "  def authenticate_admin\n    return if admin_login_page?\n    user = current_user\n"
    if sign_in.nil?
      c << "    if user.nil?\n      session[:return_to] = request.target if request.get?\n      redirect_to #{sign_in_path.dump}, alert: \"Please sign in to continue.\"\n      return\n    end\n"
    else
      c << "    return redirect_to_admin_login if user.nil?\n"
    end
    c << "    refuse_admin unless authorize_admin(user)\n  end\n\n"
    unless sign_in.nil?
      c << sign_in
      c << "  def sign_out_admin\n    terminate_session\n  end\n\n"
    end
    c << rule
    c << "end\n"
    c
  end

  # sign_in_admin over Rusp's generated authentication (start_new_session_for).
  #: (bool) -> String
  def self.admin_sign_in_code(two_factor)
    c = +"  # The login form: the user, or nil.#{two_factor ? " (Accounts with two-factor sign-in use /sign_in.)" : ""}\n"
    c << "  def sign_in_admin(email, password)\n    user = User.find_by(email: email.to_s.strip.downcase)\n"
    c << "    return nil if user.nil?\n    return nil unless user.authenticate(password.to_s)\n"
    c << "    return nil if user.two_factor_enabled?\n" if two_factor
    c << "    start_new_session_for(user)\n    user\n  end\n\n"
    c
  end

  # authorize_admin: superusers and members of a group with a permission.
  ADMIN_RULE_STAFF = "  # Who may use the panel: superusers (users.admin) and members of a group with a\n" \
                     "  # permission; per model and action the permissions decide (the Groups page).\n" \
                     "  def authorize_admin(user)\n    Rusp::Authorization.staff?(user)\n  end\n"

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
      gen_authentication_mount # `mount Rusp::Auth => "/"` (gems/rusp_auth/cli.rb)
      $rusp_auth_quiet = false
    end
    if !skipped.include?("admin")
      if auth
        write(ADMIN_CONFIG, NEW_ADMIN_CONFIG.sub("APP_BRAND", camelize(name.tr("-", "_")) + " admin"))
        write("app/controllers/admin/application_controller.rb", admin_controller_source(admin_sign_in_code(true), ADMIN_RULE_STAFF, "/sign_in"))
        write("app/admin/user_admin.rb", NEW_USER_ADMIN)
      else
        write(ADMIN_CONFIG, "# The admin panel (docs/admin.md in Rusp). Without users it is behind HTTP Basic;\n" \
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
    need_app!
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

module RuspCLI
  # ---- the older places of the tools' settings (rusp check, rusp check --fix) ---------------
  #
  # These settings now live in the routes and in controllers; older apps have them in config files:
  #
  #   Rusp.health_check "/up", database: true   -> config/routes.rb: get "up" => "rusp/health#show", as: :rusp_health_check
  #                                                (health_probe :database next to it)
  #   Rusp.health_probe(:x) { ... }             -> config/routes.rb: health_probe(:x) { ... }
  #   Rusp.dashboard authorize: ...             -> mount Rusp::Dashboard, inside authenticate ... do
  #   Rusp::Jobs.authenticate :admin            -> authenticate :user, ->(u) { u.admin? } do mount ... end
  #   Rusp::Admin.sign_in_with / sign_out_with / authorize
  #                                             -> app/controllers/admin/application_controller.rb
  #
  # The old calls keep working; `rusp check` reports each with where it
  # moves, `rusp check --fix` moves those it can move without guessing.

  DEPRECATED_TOOL_CALLS = [
    [/\ARusp\.health_check\b/, "Rusp.health_check", "the health check is its route in config/routes.rb: get \"up\" => \"rusp/health#show\", as: :rusp_health_check (and health_probe :database next to it for database: true)"],
    [/\ARusp\.health_probe\b/, "Rusp.health_probe", "probes sit next to the health check's route in config/routes.rb: health_probe(:name) { ... }"],
    [/\ARusp\.dashboard\b/, "Rusp.dashboard", "mount Rusp::Dashboard => \"/dashboard\" in config/routes.rb; who may see it: authenticate :user, ->(u) { u.admin? } do ... end around the mount line"],
    [/\ARusp::(Dashboard|Jobs|Mailbox)\.authenticate\s*\(?\s*:admin\b/, "Rusp::<Tool>.authenticate :admin", "authenticate :user, ->(u) { u.admin? } do ... end around the tool's mount line in config/routes.rb"],
    [/\ARusp::Admin\.(sign_in_with|sign_out_with|authorize)\b/, "Rusp::Admin hooks", "app/controllers/admin/application_controller.rb: sign_in_admin, sign_out_admin and authorize_admin, plain methods over the app's authentication (docs/admin.md)"]
  ].freeze

  # The config files the old calls sat in.
  #: () -> Array[String]
  def self.tool_config_files
    (["config/application.rb", "config/app.rb", "config/admin.rb"] + Dir.glob("config/initializers/*.rb").sort.reject { |f| f == "config/initializers/telemetry.rb" } +
     Dir.glob("config/environments/*.rb").sort).select { |f| File.file?(f) }
  end

  # [file, line, the call's name, where it moves] of each old call.
  #: () -> Array[Array[String]]
  def self.tool_deprecations
    out = [[""]].first(0)
    tool_config_files.each do |f|
      File.read(f).lines.each_with_index do |l, i|
        code = l.strip
        next if code.start_with?("#")
        DEPRECATED_TOOL_CALLS.each do |d|
          next unless code.match?(d[0])
          name = d[1].to_s
          name = code[/\ARusp::Admin\.\w+/].to_s if name == "Rusp::Admin hooks"
          name = code[/\ARusp::\w+\.authenticate/].to_s + " :admin" if name.start_with?("Rusp::<Tool>")
          out << [f, (i + 1).to_s, name, d[2].to_s]
        end
      end
    end
    out
  end

  # A sign_in_with block that ends in an `if` with no else answers, compiled,
  # what a call inside it last answered when the `if` is false: a wrong
  # password could sign in.
  #: (String) -> bool
  def self.sign_in_hook_ends_in_bare_if?(src)
    block = src[/^\s*Rusp::Admin\.sign_in_with\s+do\b.*?^end\b/m].to_s
    return false if block.empty?
    body = block.lines[1..-2].to_a.map(&:strip).reject { |x| x.empty? || x.start_with?("#") }
    return false if body.empty? || body.last != "end"
    depth = 0
    body.reverse_each do |x|
      depth += 1 if x == "end"
      depth -= 1 if x.match?(/\A(if|unless|case|while|until|begin)\b/) || x.match?(/\bdo(\s*\|[^|]*\|)?\z/)
      return !body.include?("else") && x.match?(/\A(if|unless)\b/) if depth.zero?
    end
    false
  end

  # rusp check: each old call as a warning, with where it moves.
  #: (Array[Array[String]]) -> void
  def self.check_tool_deprecations(warns)
    return unless File.exist?("config/routes.rb")
    movable = tool_movable
    tool_deprecations.each do |d|
      how = movable.include?(d[0] + ":" + d[1]) ? "rusp check --fix (moves it), or by hand: #{d[3]}" : "move it by hand: #{d[3]}"
      check_add(warns, "deprecated", d[0], d[1], "", "#{d[2]} (deprecated; still works)", how)
    end
    if File.exist?(admin_config_file) && sign_in_hook_ends_in_bare_if?(File.read(admin_config_file))
      check_add(warns, "security", admin_config_file, "", "", "the Rusp::Admin.sign_in_with block ends in an `if` with no `else`: compiled, it can answer a non-nil value for a wrong password",
                "rusp check --fix (moves the login into app/controllers/admin/application_controller.rb), or end the block with `ok ? user : nil`")
    end
  end

  # "file:line" of the old calls --fix moves.
  #: () -> Array[String]
  def self.tool_movable
    out = [""].first(0)
    tool_fix_plan.each { |p| out << p[0].to_s + ":" + p[1].to_s }
    out
  end

  # [file, line, kind, argument] of each old call --fix can move:
  # health (path, "1" for database:), probe (the probe's code), tool_login
  # (tool), admin (the hooks rusp new wrote).
  #: () -> Array[Array[String]]
  def self.tool_fix_plan
    plan = [[""]].first(0)
    return plan unless tools_app?
    routes = File.read("config/routes.rb")
    tool_deprecations.each do |d|
      f = d[0].to_s
      next if f.start_with?("config/environments/") # (per environment: no single place in the routes)
      line = File.read(f).lines[d[1].to_i - 1].to_s.strip
      if (m = line.match(/\ARusp\.health_check\s*\(?\s*(false|nil|"[^"]*"|'[^']*')\s*(?:,\s*database:\s*(true|false)\s*)?\)?\s*\z/))
        arg = m[1].to_s
        plan << [f, d[1], "health", arg == "false" || arg == "nil" ? "" : arg[1..-2].to_s, m[2].to_s == "true" ? "1" : ""]
      elsif (m = line.match(/\ARusp\.(health_probe\s*\(.*\{.*\}\s*)\z/)) && line.count("{") == line.count("}")
        plan << [f, d[1], "probe", m[1].to_s, ""]
      elsif (m = line.match(/\ARusp::(Dashboard|Jobs|Mailbox)\.authenticate\s*\(?\s*:admin\s*\)?\s*\z/))
        tool = m[1].to_s.downcase
        plan << [f, d[1], "tool_login", tool, ""] if tool_mounted?(tool) && !routes.match?(/^\s*authenticate\b/)
      end
    end
    plan.concat(admin_hooks_plan)
    plan
  end

  # The hooks of config/admin.rb, when they are those rusp new wrote (either
  # shape) over its generated authentication: [file, line, "admin", rule, two_factor] per hook line.
  #: () -> Array[Array[String]]
  def self.admin_hooks_plan
    out = [[""]].first(0)
    f = admin_config_file
    return out if !File.exist?(f) || File.exist?(ADMIN_APP_CONTROLLER)
    concern = File.exist?("app/controllers/concerns/authentication.rb") ? File.read("app/controllers/concerns/authentication.rb") : ""
    return out unless concern.include?("def start_new_session_for") && concern.include?("def terminate_session")
    src = File.read(f)
    sin = src[/^Rusp::Admin\.sign_in_with\s+do\b.*?^end\s*$/m].to_s
    return out if sin.empty?
    flat = sin.gsub(/\s+/, " ")
    return out unless flat.include?("User.find_by(email: email") && flat.include?("authenticate(password") && flat.include?("start_new_session_for(user)")
    rule = ""
    src.lines.each do |l|
      x = l.strip
      next unless x.start_with?("Rusp::Admin.authorize")
      rule = "staff" if x.match?(/\ARusp::Admin\.authorize\s*\{\s*\|\s*\w+\s*,\s*user\s*\|\s*Rusp::Authorization\.staff\?\(user\)\s*\}\z/)
      rule = "admin" if x.match?(/\ARusp::Admin\.authorize\s*\{\s*\|\s*\w+\s*,\s*user\s*\|\s*!user\.nil\?\s*&&\s*user\.admin\?\s*\}\z/)
      rule = "?" if rule.empty?
    end
    return out if rule.empty? || rule == "?"
    outs = src.lines.select { |l| l.strip.start_with?("Rusp::Admin.sign_out_with") }
    return out unless outs.all? { |l| l.strip.match?(/\ARusp::Admin\.sign_out_with\s*\{\s*\|\s*(\w+)\s*\|\s*\1\.terminate_session\s*\}\z/) }
    two = flat.include?("two_factor_enabled?") ? "1" : ""
    src.lines.each_with_index do |l, i|
      out << [f, (i + 1).to_s, "admin", rule, two] if l.strip.match?(/\ARusp::Admin\.(sign_in_with|sign_out_with|authorize)\b/)
    end
    out
  end

  # rusp check --fix: moves the old calls it can (tool_fix_plan).
  #: (Array[String]) -> void
  def self.fix_tool_deprecations(done)
    return unless File.exist?("config/routes.rb")
    plan = tool_fix_plan
    return if plan.empty?
    routes = File.read("config/routes.rb").lines
    removed = {} # file => line numbers to delete
    health = plan.find { |p| p[2] == "health" }
    probes = plan.select { |p| p[2] == "probe" }
    unless health.nil? && probes.empty?
      hi = routes.index { |l| !l.strip.start_with?("#") && l.include?("rusp/health#show") }
      if !health.nil? && health[3].to_s.empty?
        routes.delete_at(hi) unless hi.nil? # Rusp.health_check false: no /up
        done << "health check: turned off as config/routes.rb says it (Rusp.health_check false removed)"
      else
        path = health.nil? ? "/up" : health[3].to_s
        line = "  get #{path.delete_prefix("/").dump} => \"rusp/health#show\", as: :rusp_health_check\n"
        # (the comment an older rusp new wrote above the line names Rusp.health_check)
        if !hi.nil? && hi >= 3 && routes[hi - 1].to_s.include?("database: true in config/application.rb") && routes[hi - 2].to_s.include?("Rusp.health_check")
          routes[(hi - 3)..(hi - 1)] = ["  # Health status on /up: 200 once the app boots and serves, 503 when a probe fails.\n",
                                        "  # For load balancers, uptime monitors and the Dockerfile's HEALTHCHECK (docs/modules.md).\n"]
          hi -= 1
        end
        if hi.nil?
          at = routes.index { |l| l.match?(/\A\s*Rusp\.routes\s+do\b/) }
          hi = at.nil? ? 0 : at + 1
          routes.insert(hi, line)
        else
          routes[hi] = line
        end
        extra = [""].first(0)
        extra << "  health_probe :database\n" if !health.nil? && health[4] == "1"
        probes.each { |p| extra << "  #{p[3]}\n" }
        routes.insert(hi + 1, *extra) unless extra.empty?
        done << "health check: in config/routes.rb (get \"up\" => \"rusp/health#show\"#{extra.empty? ? "" : ", with its probes"})"
      end
      ([health] + probes).compact.each { |p| (removed[p[0]] ||= []) << p[1].to_i }
    end
    tools = plan.select { |p| p[2] == "tool_login" }
    unless tools.empty?
      nums = [0].first(0)
      routes.each_with_index do |l, i|
        m = l.chomp.match(MOUNT_LINE)
        nums << i + 1 if !m.nil? && tools.any? { |t| mount_tool(m[2].to_s) == t[3] }
      end
      groups = [[0]].first(0)
      nums.each { |n| groups.last && groups.last.last == n - 1 ? groups.last << n : groups << [n] }
      groups.reverse_each do |g|
        ind = routes[g.first - 1].to_s[/\A\s*/].to_s
        body = g.map { |n| "  " + routes[n - 1].to_s }
        routes[(g.first - 1)..(g.last - 1)] = ["#{ind}authenticate :user, ->(u) { u.admin? } do\n"] + body + ["#{ind}end\n"]
      end
      tools.each { |p| (removed[p[0]] ||= []) << p[1].to_i }
      done << "#{tools.map { |t| t[3] }.join(", ")}: behind authenticate :user, ->(u) { u.admin? } in config/routes.rb (Rusp::<Tool>.authenticate :admin removed)"
    end
    File.write("config/routes.rb", routes.join)
    admin = plan.select { |p| p[2] == "admin" }
    unless admin.empty?
      rule = admin[0][3] == "staff" ? ADMIN_RULE_STAFF : "  # Who may use the panel: users whose admin column is true.\n  def authorize_admin(user)\n    user.admin?\n  end\n"
      write(ADMIN_APP_CONTROLLER, admin_controller_source(admin_sign_in_code(admin[0][4] == "1"), rule, "/sign_in"))
      # the hooks' whole blocks, not only their first lines
      src = File.read(admin_config_file)
      src = src.sub(/^Rusp::Admin\.sign_in_with\s+do\b.*?^end[ \t]*\n?/m, "")
      src = src.lines.reject { |l| l.strip.match?(/\ARusp::Admin\.(sign_out_with|authorize)\b/) }.join
      src = src.gsub(/^# The login form: answer the user, or nil\.\n/, "")
      src = src.gsub(/^# Who may use the panel: superusers.*?\n(?:#[^\n]*\n)*/, "") # (the comment rusp new wrote above authorize)
      write_or_drop_admin_config(src)
      done << "admin: its login and access in #{ADMIN_APP_CONTROLLER} (the hooks of #{admin_config_file} moved there)"
    end
    removed.each do |f, nums|
      next unless File.exist?(f)
      lines = File.read(f).lines
      nums.sort.reverse_each { |n| lines.delete_at(n - 1) }
      if f == admin_config_file
        write_or_drop_admin_config(lines.join)
      elsif f.start_with?("config/initializers/") && lines.all? { |l| l.strip.empty? || l.strip.start_with?("#") }
        File.delete(f) # (an initializer that held only the moved calls)
      else
        File.write(f, lines.join)
      end
    end
  end

  # The admin's settings file keeps the panel's settings; with none left it
  # goes. (An older config/admin.rb moves to config/initializers/admin.rb.)
  #: (String) -> void
  def self.write_or_drop_admin_config(src)
    old = admin_config_file
    File.delete(old) if File.exist?(old)
    return if src.lines.all? { |l| l.strip.empty? || l.strip.start_with?("#") }
    mkdir_p(File.dirname(ADMIN_CONFIG))
    File.write(ADMIN_CONFIG, src.gsub(/\n{3,}/, "\n\n"))
  end
end
