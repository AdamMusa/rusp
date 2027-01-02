# The admin when config/routes.rb mounts it (`mount Rusp::Admin => "/admin"`):
# its own login page, signing out, the Groups page (roles and their
# permissions). The login goes through the app's authentication in its
# Admin::ApplicationController (app/controllers/admin/application_controller.rb,
# rusp new writes it): sign_in_admin, sign_out_admin, authorize_admin
# (controller.rb).
#
# Older apps connect it with hooks in config/initializers/admin.rb, which still work
# (deprecated; `rusp check --fix` moves them into that controller):
#
#   Rusp::Admin.sign_in_with { |controller, email, password| ... }   # the user, or nil
#   Rusp::Admin.sign_out_with { |controller| controller.terminate_session }
#   Rusp::Admin.authorize { |request, user| Rusp::Authorization.staff?(user) }
#   Rusp::Admin.authenticate_with { |controller| ... }   # instead of authorize: the app's own rule
#
# There is no setting that opens the admin to everyone: without a rule
# that lets a request in, the panel shows its login page (signed out) or
# refuses (403). Per model and action, the panel asks the permissions of
# Rusp::Authorization ("posts.view", "posts.change", ...) through
# rusp_admin_permitted?, which `rusp build` writes into the controller.
module Rusp
  module Admin
    SIGN_IN = []
    SIGN_OUT = []
    RULES = []
    MOUNTED = [0]
    LOGIN = [0]

    # Rusp::Admin.sign_in_with { |controller, email, password| user_or_nil }
    def self.sign_in_with(&block)
      SIGN_IN << block
      nil
    end

    # Rusp::Admin.sign_out_with { |controller| ... }
    def self.sign_out_with(&block)
      SIGN_OUT << block
      nil
    end

    # Rusp::Admin.authenticate_with { |controller| true_or_false }: who may
    # use the panel, decided by the app (several rules must all pass);
    # replaces the authorize rules.
    def self.authenticate_with(&block)
      RULES << block
      nil
    end

    def self.mounted?
      MOUNTED[0] == 1
    end

    def self.login_path
      CONFIG.path + "/login"
    end

    # Does the admin have its login page: a sign_in_admin of the app's
    # Admin::ApplicationController (rusp build: Admin.controller_login!), or a
    # Rusp::Admin.sign_in_with hook?
    def self.has_login?
      MOUNTED[0] == 1 && (LOGIN[0] == 1 || !SIGN_IN.empty?)
    end

    def self.controller_login!
      LOGIN[0] = 1
      nil
    end

    # `mount Rusp::Admin => "/admin"` (RUSP_ADMIN_PATH moves it, RUSP_ADMIN=0
    # turns it off).
    #: (Rusp::Router, String) -> void
    def self.rusp_mount(r, at)
      env = ENV["RUSP_ADMIN_PATH"].to_s
      p = Rusp.tool_path(env.empty? ? at : env, "/admin")
      CONFIG.path = p
      return if ENV["RUSP_ADMIN"] == "0"
      MOUNTED[0] = 1
      Rusp::OWN_LOGIN_TOOLS << "rusp_admin" unless Rusp::OWN_LOGIN_TOOLS.include?("rusp_admin") # (no authenticate block around it)
      r.cable "#{p}/cable" # the panel's live view (Rusp::ToolLive)
      ToolShell.register("Admin", "shield", p)
      r.get p + "/login", to: "rusp_admin#login"
      r.post p + "/login", to: "rusp_admin#login_create"
      r.post p + "/logout", to: "rusp_admin#logout"
      r.delete p + "/logout", to: "rusp_admin#logout"
      r.get p + "/groups", to: "rusp_admin#groups"
      r.get p + "/groups/new", to: "rusp_admin#group_new"
      r.post p + "/groups", to: "rusp_admin#group_create"
      r.get p + "/groups/:id/edit", to: "rusp_admin#group_edit"
      r.patch p + "/groups/:id", to: "rusp_admin#group_update"
      r.delete p + "/groups/:id", to: "rusp_admin#group_destroy"
      [["get", "", "home"], ["get", "/search", "search"], ["get", "/audit", "audit"], ["get", "/audit/:id", "audit_entry"],
       ["get", "/:resource", "index"], ["post", "/:resource", "create"], ["get", "/:resource/new", "new"],
       ["get", "/:resource/export", "export"], ["get", "/:resource/lookup", "lookup"], ["post", "/:resource/bulk", "bulk"],
       ["get", "/:resource/:id", "show"], ["get", "/:resource/:id/edit", "edit"], ["get", "/:resource/:id/delete", "confirm_destroy"],
       ["patch", "/:resource/:id", "update"], ["put", "/:resource/:id", "update"], ["delete", "/:resource/:id", "destroy"],
       ["post", "/:resource/:id/actions/:name", "run_action"], ["patch", "/:resource/:id/toggle/:field", "toggle"]].each do |rt|
        to = "rusp_admin#" + rt[2].to_s
        path = p + rt[1].to_s
        case rt[0]
        when "get" then r.get path, to: to
        when "post" then r.post path, to: to
        when "patch" then r.patch path, to: to
        when "put" then r.put path, to: to
        else r.delete path, to: to
        end
      end
      nil
    end

    # The permission an admin action needs on its resource: view, add,
    # change, delete, or a custom action's own name.
    def self.permission_for(action)
      case action
      when "index", "show", "export", "lookup", "search" then "view"
      when "new", "create" then "add"
      when "edit", "update", "toggle" then "change"
      when "destroy" then "delete"
      else action
      end
    end

    module Actions
      # (rusp build writes the real one when Rusp::Authorization is compiled in)
      def rusp_admin_permitted?(code)
        true
      end

      # (rusp build: true when the app has no superuser yet)
      def rusp_admin_first_admin_hint?
        false
      end

      def adm_permitted?(res, action)
        rusp_admin_permitted?(res.slug + "." + Admin.permission_for(action))
      end

      # The rules of Rusp::Admin.authenticate_with: nil when there are none.
      def adm_rules_allow
        return nil if Admin::RULES.empty?
        Admin::RULES.each do |rule|
          ok = begin
            rule.call(self) ? true : false
          rescue => e
            Rusp.log_error(e, "Rusp::Admin.authenticate_with")
            false
          end
          return false unless ok
        end
        true
      end

      # ---- login --------------------------------------------------------------------------

      def adm_login_page(email, error)
        o = +"<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        o << "<meta name=\"color-scheme\" content=\"light dark\"><meta name=\"robots\" content=\"noindex\"><title>Log in · " << Admin.h(Admin.config.brand)
        o << "</title><link rel=\"stylesheet\" href=\"" << Admin.h(Rusp.asset_path("/rusp-tools.css")) << "\"></head><body><main class=\"bare\">"
        o << "<h1>" << Admin.h(Admin.config.brand) << "</h1>"
        o << "<div class=\"flash err\" role=\"alert\">" << Admin.h(error) << "</div>" unless error.empty?
        n = flash.alert
        o << "<div class=\"flash err\" role=\"alert\">" << Admin.h(n) << "</div>" if error.empty? && !n.nil? && !n.to_s.empty?
        if rusp_admin_first_admin_hint?
          o << "<div class=\"panel\" id=\"first-admin\"><p><strong>No admin account yet.</strong> Create one, then log in here:</p>"
          o << "<p><code>bin/rusp admin:create you@example.com</code></p>"
          o << "<p class=\"hint\">or in <code>bin/rusp console</code>: <code>User.create!(email: \"you@example.com\", password: \"...\", admin: true)</code>"
          o << " (or <code>user.update!(admin: true)</code> on an existing user).</p></div>"
        end
        o << "<form method=\"post\" action=\"" << Admin.h(Admin.login_path) << "\" class=\"edit\">" << adm_token
        o << "<div class=\"fld\"><label for=\"adm-email\">Email</label><input type=\"email\" id=\"adm-email\" name=\"email\" autocomplete=\"username\" required autofocus value=\""
        o << Admin.h(email) << "\"></div><div class=\"fld\" style=\"margin-top:12px\"><label for=\"adm-password\">Password</label>"
        o << "<input type=\"password\" id=\"adm-password\" name=\"password\" autocomplete=\"current-password\" required></div>"
        o << "<div class=\"actions\" style=\"margin-top:16px\"><button type=\"submit\" class=\"btn primary\">Log in</button></div></form>"
        o << "</main></body></html>\n"
        o
      end

      def admin_login
        if rusp_view?("rusp_admin/login")
          @admin_login_error = ""
          return render("rusp_admin/login")
        end
        render html: adm_login_page("", "")
      end

      # (rusp build: true when the app's current_user follows a sign-in, so a
      # login that started no session is refused)
      def rusp_admin_session_check?
        false
      end

      def admin_login_create
        email = params[:email].to_s
        password = params[:password].to_s
        user = nil
        unless email.empty? || password.empty?
          user = begin
            sign_in_admin(email, password)
          rescue => e
            Rusp.log_error(e, "sign_in_admin")
            nil
          end
        end
        # a sign-in that answered something but signed nobody in (no session) is refused
        if !user.nil? && rusp_admin_session_check? && rusp_admin_user.nil?
          Rusp.log("admin login refused: the sign-in answered a user but started no session")
          user = nil
        end
        if user.nil?
          msg = "Please enter the correct email and password for a staff account."
          if rusp_view?("rusp_admin/login")
            @admin_login_error = msg
            return render("rusp_admin/login", status: 422)
          end
          render html: adm_login_page(email, msg), status: 422
          return
        end
        back = session[:return_to].to_s
        session.delete(:return_to)
        back = Admin.url unless back.start_with?("/") && !back.start_with?("//") # a local page: the admin, or the tool that sent the visitor here
        redirect_to back, status: :see_other
      end

      def admin_logout
        begin
          sign_out_admin
        rescue => e
          Rusp.log_error(e, "sign_out_admin")
        end
        redirect_to Admin.login_path, notice: "Logged out.", status: :see_other
      end

      # ---- groups ---------------------------------------------------------------------------

      def adm_groups_allowed?
        rusp_admin_permitted?("groups.manage")
      end

      def admin_groups
        return adm_forbidden unless adm_groups_allowed?
        o = +"<div class=\"head actions\"><h1>Groups</h1><a class=\"btn primary\" href=\"" << Admin.h(Admin.url("groups", "new")) << "\">Add group</a></div>"
        o << "<p class=\"hint\">A group (a role) holds permissions; its members have them. Superusers have every permission.</p>"
        list = Rusp::Authorization.groups
        if list.empty?
          o << "<div class=\"empty\"><p>No groups yet.</p></div>"
        else
          o << "<div class=\"table-wrap\"><table class=\"data\"><thead><tr><th>Name</th><th>Members</th><th>Permissions</th><th></th></tr></thead><tbody>"
          list.each do |g|
            o << "<tr><td><a href=\"" << Admin.h(Admin.url("groups", g[0].to_s, "edit")) << "\">" << Admin.h(g[1]) << "</a></td><td>" << Admin.h(g[2])
            o << "</td><td>" << Admin.h(g[3]) << "</td><td class=\"row-actions\"><a href=\"" << Admin.h(Admin.url("groups", g[0].to_s, "edit")) << "\">Edit</a></td></tr>"
          end
          o << "</tbody></table></div>"
        end
        adm_page("Groups", nil, "Groups", o, "groups", 200)
      end

      def adm_group_form(id, name, codes, members, error)
        action = id > 0 ? Admin.url("groups", id.to_s) : Admin.url("groups")
        o = +"<div class=\"head\"><h1>" << (id > 0 ? "Edit group" : "New group") << "</h1></div>"
        o << "<div class=\"errors\" role=\"alert\"><p>" << Admin.h(error) << "</p></div>" unless error.empty?
        o << "<form class=\"edit\" method=\"post\" action=\"" << Admin.h(action) << "\">" << adm_token
        o << "<input type=\"hidden\" name=\"_method\" value=\"patch\">" if id > 0
        o << "<div class=\"fld\"><label for=\"grp-name\">Name</label><input id=\"grp-name\" name=\"name\" required maxlength=\"100\" value=\"" << Admin.h(name) << "\"></div>"
        o << "<h2 style=\"margin-top:18px\">Permissions</h2><div class=\"table-wrap\"><table class=\"data\"><thead><tr><th>Records</th>"
        Rusp::Authorization::ACTIONS.each { |a| o << "<th>" << Admin.h(a) << "</th>" }
        o << "</tr></thead><tbody>"
        Rusp::Authorization::MODEL_TABLES.each do |t|
          o << "<tr><td>" << Admin.h(t) << "</td>"
          Rusp::Authorization::ACTIONS.each do |a|
            c = t + "." + a
            o << "<td><input type=\"checkbox\" name=\"perm[" << Admin.h(c) << "]\" value=\"1\" aria-label=\"" << Admin.h(c) << "\"" << (codes.include?(c) ? " checked" : "") << "></td>"
          end
          o << "</tr>"
        end
        o << "</tbody></table></div>"
        unless Rusp::Authorization::CUSTOM_CODES.empty?
          o << "<h2 style=\"margin-top:18px\">Other permissions</h2><ul class=\"plain\">"
          Rusp::Authorization::CUSTOM_CODES.each_with_index do |c, i|
            o << "<li><label><input type=\"checkbox\" name=\"perm[" << Admin.h(c) << "]\" value=\"1\"" << (codes.include?(c) ? " checked" : "") << "> "
            o << Admin.h(Rusp::Authorization::CUSTOM_LABELS[i].to_s) << " <code class=\"muted\">" << Admin.h(c) << "</code></label></li>"
          end
          o << "</ul>"
        end
        users = Rusp::Authorization.user_choices
        o << "<h2 style=\"margin-top:18px\">Members</h2>"
        if users.empty?
          o << "<p class=\"hint\">No users yet.</p>"
        else
          o << "<ul class=\"plain\">"
          users.each do |u|
            o << "<li><label><input type=\"checkbox\" name=\"member[" << Admin.h(u[0]) << "]\" value=\"1\"" << (members.include?(u[0].to_s) ? " checked" : "") << "> "
            o << Admin.h(u[1]) << "</label></li>"
          end
          o << "</ul>"
        end
        o << "<div class=\"actions sticky\"><button type=\"submit\" class=\"btn primary\">Save</button>"
        o << "<a class=\"btn ghost\" href=\"" << Admin.h(Admin.url("groups")) << "\">Cancel</a></div></form>"
        if id > 0
          o << "<p style=\"margin-top:16px\">" << adm_button_form("Delete group", Admin.url("groups", id.to_s), "delete", "Delete this group? Its members lose its permissions.", "btn danger") << "</p>"
        end
        o
      end

      # perm[...] and member[...] checkboxes of the request.
      def adm_group_params(prefix)
        out = Admin.strs
        params.keys.each do |k|
          ks = k.to_s
          next unless ks.start_with?(prefix + "[") && ks.end_with?("]")
          out << ks[(prefix.length + 1)..-2].to_s if params[k].to_s == "1"
        end
        out
      end

      def admin_group_new
        return adm_forbidden unless adm_groups_allowed?
        adm_page("New group", nil, "Groups", adm_group_form(0, "", Admin.strs, Admin.strs, ""), "groups", 200)
      end

      def admin_group_edit
        return adm_forbidden unless adm_groups_allowed?
        id = params[:id].to_s.to_i
        name = Rusp::Authorization.group_name(id)
        return adm_not_found("There is no such group.") if name.empty?
        adm_page("Edit group", nil, "Groups", adm_group_form(id, name, Rusp::Authorization.group_permissions(id), Rusp::Authorization.group_members(id), ""), "groups", 200)
      end

      def adm_group_save(id)
        return adm_forbidden unless adm_groups_allowed?
        name = params[:name].to_s
        codes = adm_group_params("perm")
        members = adm_group_params("member")
        gid = Rusp::Authorization.save_group(id, name, codes, members)
        if gid <= 0
          adm_page("Group", nil, "Groups", adm_group_form(id, name, codes, members, "Give the group a name no other group has."), "groups", 422)
          return
        end
        adm_audit_group(id > 0 ? "update" : "create", gid, name, codes, members)
        redirect_to Admin.url("groups"), notice: "Saved group #{name.strip}.", status: :see_other
      end

      def admin_group_create
        adm_group_save(0)
      end

      def admin_group_update
        id = params[:id].to_s.to_i
        return adm_not_found("There is no such group.") if Rusp::Authorization.group_name(id).empty?
        adm_group_save(id)
      end

      def admin_group_destroy
        return adm_forbidden unless adm_groups_allowed?
        id = params[:id].to_s.to_i
        name = Rusp::Authorization.group_name(id)
        return adm_not_found("There is no such group.") if name.empty?
        Rusp::Authorization.delete_group(id)
        adm_audit_group("destroy", id, name, Admin.strs, Admin.strs)
        redirect_to Admin.url("groups"), notice: "Deleted group #{name}.", status: :see_other
      end

      def adm_audit_group(action, id, name, codes, members)
        return unless Admin.config.audit
        changes = Admin.pairs_json([["permissions", "", codes.join(", ")], ["members", "", members.join(", ")]])
        Admin.audit!(rusp_admin_user_id, rusp_admin_user_label, action, "groups", id.to_s, name, changes, request.remote_ip)
      end
    end
  end
end
