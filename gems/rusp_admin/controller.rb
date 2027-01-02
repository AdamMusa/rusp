# The admin panel's actions. Who may use the panel is the app's own
# controller, which `rusp new` (and `rusp generate admin`) writes:
#
#   # app/controllers/admin/application_controller.rb
#   class Admin::ApplicationController < Rusp::Admin::Controller
#     before_action :authenticate_admin
#     private
#     def authenticate_admin ... end              # every page but the login form
#     def sign_in_admin(email, password) ... end  # the login form: the user, or nil
#     def sign_out_admin ... end
#     def authorize_admin(user) ... end           # may this user use the panel?
#   end
#
# `rusp build` writes Rusp::Admin::Controller (a subclass of the app's
# ApplicationController, so the app's authentication and filters apply)
# and the panel's controller under the app's (tmp/rusp/admin.rb):
#
#   class RuspAdminController < Admin::ApplicationController
#     def index; admin_index; end
#     ...
#   end
#
# Without that file (an app from before it), RuspAdminController is a
# subclass of ApplicationController guarded by rusp_admin_guard, which asks
# the hooks of config/initializers/admin.rb (Rusp::Admin.sign_in_with, authorize, ...).
# Every mutating action is a POST/PATCH/DELETE checked for its CSRF token;
# forms write only the resource's declared, non-readonly form fields.
module Rusp
  module Admin
    module Actions
      # ---- access ----------------------------------------------------------------------

      # before_action of an app without app/controllers/admin/application_controller.rb:
      # the hooks of config/initializers/admin.rb.
      def rusp_admin_guard
        rusp_admin_mark
        authenticate_admin
      end

      # The signed-in user, its id and its label for the audit log: tmp/rusp/admin.rb's
      # controller defines them over the app's current_user. These defaults
      # (no user; HTTP Basic's name) are what a controller of the admin that
      # is not that one answers, so every class with these actions has them.
      def rusp_admin_user
        nil
      end

      def rusp_admin_user_id
        @rusp_admin_basic.to_s
      end

      def rusp_admin_user_label
        @rusp_admin_basic.to_s
      end

      # before_action of every admin page (first).
      def rusp_admin_mark
        @rusp_authorized = true # the admin does its own checks (verify_authorized)
        @rusp_admin_basic = ""
      end

      # ---- what the app's Admin::ApplicationController calls or overrides ------------------

      # The login form, its submit and signing out are for everyone.
      def admin_login_page?
        an = action_name.to_s
        an == "login" || an == "login_create" || an == "logout"
      end

      # Signed out: to the admin's login page (else the app's sign-in), back
      # to this page after.
      def redirect_to_admin_login
        to = Admin.has_login? ? Admin.login_path : Admin.config.sign_in
        if to.empty?
          head(:unauthorized)
          return
        end
        session[:return_to] = request.target if request.get?
        redirect_to to, status: :see_other
      end

      # Signed in, but not allowed: 403.
      def refuse_admin
        render html: adm_bare_page("Not allowed", "Your account may not use the admin panel."), status: 403
      end

      # The login form: the user, or nil (the default asks Rusp::Admin.sign_in_with).
      def sign_in_admin(email, password)
        hook = Admin::SIGN_IN.last
        return nil if hook.nil?
        hook.call(self, email, password)
      end

      # Signing out (the default runs the Rusp::Admin.sign_out_with hooks).
      def sign_out_admin
        Admin::SIGN_OUT.each do |hk|
          begin
            hk.call(self)
          rescue => e
            Rusp.log_error(e, "Rusp::Admin.sign_out_with")
          end
        end
        nil
      end

      # May this signed-in user use the panel? (the default: Rusp::Admin.authorize)
      def authorize_admin(user)
        rule = Admin::AUTH.last
        return false if rule.nil?
        rule.call(request, user) ? true : false
      end

      # Every page but the login form (the default: the hooks of config/initializers/admin.rb,
      # Rusp::Admin.http_basic and/or Rusp::Admin.authorize).
      def authenticate_admin
        return if admin_login_page?
        cfg = Admin.config
        rules = adm_rules_allow
        unless rules.nil?
          return if rules
          user0 = rusp_admin_user
          if user0.nil? && Admin.has_login? && request.get?
            session[:return_to] = request.target
            redirect_to Admin.login_path
            return
          end
          render html: adm_bare_page("Not allowed", "Your account may not use the admin panel."), status: 403
          return
        end
        if cfg.basic?
          cred = http_basic_credentials
          if cred.nil? || !Admin.basic_ok?(cred[0].to_s, cred[1].to_s)
            request_http_basic_authentication("Admin")
            return
          end
          @rusp_admin_basic = cred[0].to_s
          return if Admin::AUTH.empty?
        end
        rule = Admin::AUTH.last
        user = rusp_admin_user
        return if !rule.nil? && rule.call(request, user)
        if user.nil? && Admin.has_login? && !cfg.basic?
          session[:return_to] = request.target if request.get?
          redirect_to Admin.login_path, status: :see_other
          return
        end
        if user.nil? && !cfg.sign_in.empty? && request.get? && !cfg.basic?
          session[:return_to] = request.target
          redirect_to cfg.sign_in, alert: "Please sign in to continue."
          return
        end
        if rule.nil? && !cfg.basic?
          render html: adm_bare_page("Admin panel locked", "Allow access with Rusp::Admin.authorize or Rusp::Admin.http_basic " \
                                     "(with a password) in config/initializers/admin.rb."), status: 403
          return
        end
        if user.nil?
          render html: adm_bare_page("Sign in required", "Sign in to use the admin panel."), status: 401
        else
          render html: adm_bare_page("Not allowed", "Your account may not use the admin panel."), status: 403
        end
      end

      def adm_bare_page(title, msg)
        "<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">" \
          "<meta name=\"robots\" content=\"noindex\"><title>" + Admin.h(title) + "</title><link rel=\"stylesheet\" href=\"" +
          Admin.h(Rusp.asset_path("/rusp-tools.css")) + "\"></head><body><main class=\"bare\"><h1>" + Admin.h(title) + "</h1><p>" +
          Admin.h(msg) + "</p></main></body></html>\n"
      end

      # May the current user run `action` on `rec` (nil: on the resource)?
      # The user's permission for it, the resource's `actions` list, the model's policy (the queries
      # index? show? create? update? destroy? or the custom action's own
      # query) and the resource's authorize? must all agree.
      def adm_can?(res, action, rec)
        return false unless adm_permitted?(res, action) # the user's permissions (Rusp::Authorization)
        builtin = Admin.builtin_for(action)
        return false if Admin::BUILTIN_ACTIONS.include?(builtin) && !res.allows?(action)
        r = rec.nil? ? res.rusp_new_record : rec
        u = rusp_admin_user
        return false unless r.rusp_admin_policy(u, Admin.policy_query(action))
        res.authorize?(u, action, r) ? true : false
      end

      def adm_resource
        r = Admin.find_resource(params[:resource].to_s)
        adm_not_found("There is no such resource.") if r.nil?
        r
      end

      def adm_record(res)
        id = params[:id].to_s
        rec = id.match?(/\A\d+\z/) ? res.rusp_find(id.to_i) : nil
        adm_not_found("This #{res.singular.downcase} does not exist (or was deleted).") if rec.nil?
        rec
      end

      def adm_not_found(msg)
        render html: adm_layout("Not found", adm_crumbs(nil, "Not found", ""), adm_message_page("Not found", msg), ""), status: 404
      end

      def adm_forbidden
        render html: adm_layout("Not allowed", adm_crumbs(nil, "Not allowed", ""), adm_message_page("Not allowed", "You are not allowed to do that."), ""),
               status: 403
      end

      def adm_page(title, res, crumb, body, current, status)
        render html: adm_layout(title, adm_crumbs(res, crumb, ""), body, current), status: status
      end

      # ---- audit -----------------------------------------------------------------------

      def adm_audit(action, res, rec, changes)
        Admin.audit!(rusp_admin_user_id, rusp_admin_user_label, action, res.slug, rec.id.to_s, res.title_of(rec), changes, request.remote_ip)
      end

      # The record's visible fields as {field: [value, null]} (what a delete removed).
      def adm_snapshot(res, rec)
        pairs = Admin.rows
        res.fields_for(res.show_fields).each do |f|
          next if f.computed? || f.file?
          pairs << [f.column, rec.rusp_admin_text(f.column), ""]
        end
        parts = Admin.strs
        pairs.each do |p|
          key = p[0].to_s
          v = Admin.sensitive?(key) ? "[FILTERED]" : p[1].to_s
          parts << Admin.json_str(key) + ":[" + Admin.json_str(v) + ",null]"
        end
        "{" + parts.join(",") + "}"
      end

      # ---- assignment ------------------------------------------------------------------

      # Writes the submitted form fields (only the resource's form fields
      # that are not readonly; anything else in the request is ignored).
      # Answers error messages for values the model refused (bad enum labels).
      def adm_assign(res, rec)
        errs = Admin.strs
        @adm_file_changes = Admin.rows
        pk = res.param_key + "["
        return errs unless params.keys.any? { |k| k.start_with?(pk) } || params.files?
        sub = begin
          params.require(res.param_key)
        rescue Rusp::ParameterMissing
          nil
        end
        return errs if sub.nil?
        res.fields_for(res.form_fields).each do |f|
          next if f.read_only || f.computed? || f.widget == "readonly"
          if f.file?
            sub.files(f.name).each do |file|
              next if file.size == 0 && file.original_filename.to_s.empty?
              rec.rusp_admin_attach(f.name, file)
              @adm_file_changes << [f.name, "", file.original_filename.to_s]
            end
            next
          end
          col = f.column
          next unless sub.key?(col)
          v = sub[col].to_s
          next if f.type == "password" && v.empty?
          if f.type == "datetime" && v.match?(/\A\d{4}-\d\d-\d\dT\d\d:\d\d/) # datetime-local -> stored form
            v = v.sub("T", " ")
            v += ":00" if v.length == 16
          end
          begin
            rec.rusp_admin_assign(col, v)
          rescue ArgumentError => e
            errs << f.label + ": " + e.message
          end
        end
        if res.lock_version && rec.persisted? && sub.key?("lock_version") # the version the form was rendered from
          rec.rusp_admin_assign("lock_version", sub["lock_version"].to_s)
        end
        errs
      end

      def adm_changes(rec)
        c = Admin.changes_json(rec.changes)
        fc = @adm_file_changes
        fc.nil? || fc.empty? ? c : Admin.merge_json(c, Admin.pairs_json(fc))
      end

      # ---- pages -----------------------------------------------------------------------

      def admin_home
        adm_page("Dashboard", nil, "", adm_home_html, "", 200)
      end

      def admin_index
        res = adm_resource
        return if res.nil?
        return adm_forbidden unless adm_can?(res, "index", nil)
        q = Query.new(res, params)
        records = q.rel.to_a
        adm_page(res.label, res, "", adm_index_html(res, q, records), res.slug, 200)
      end

      def admin_export
        res = adm_resource
        return if res.nil?
        return adm_forbidden unless adm_can?(res, "export", nil)
        q = Query.new(res, params, false)
        fields = res.fields_for(res.export_fields)
        records = q.rel.to_a
        titles = { "" => Admin.table }
        titles.delete("")
        fields.each { |f| titles[f.name] = Admin.belongs_to_titles(res, records, f) if f.belongs_to? }
        csv = +""
        csv << fields.map { |f| Admin.csv_cell(f.label) }.join(",") << "\r\n"
        records.each do |rec|
          cells = Admin.strs
          fields.each do |f|
            v = if f.computed?
                  res.rusp_computed(f.name, rec)
                elsif f.file?
                  rec.rusp_admin_files(f.name).map { |x| x[0].to_s }.join(" ")
                elsif f.belongs_to?
                  id = rec.rusp_admin_text(f.column)
                  t = titles[f.name]
                  t.nil? || t[id].nil? ? id : t[id].to_s
                else
                  rec.rusp_admin_text(f.column)
                end
            cells << Admin.csv_cell(v)
          end
          csv << cells.join(",") << "\r\n"
        end
        send_data csv, filename: res.slug + "-" + Time.now.utc.strftime("%Y%m%d-%H%M%S") + ".csv", type: "text/csv; charset=utf-8"
      end

      # JSON for the belongs_to lookups: [{"id": "5", "label": "..."}]
      def admin_lookup
        res = adm_resource
        return if res.nil?
        return adm_forbidden unless adm_can?(res, "index", nil)
        term = params[:q].to_s.strip
        rel = res.rusp_relation
        unless term.empty?
          if res.search_fields.empty?
            tf = res.field(res.title_field)
            if tf && !tf.computed?
              rel = rel.where(res.qcol(tf.column) + " " + DB.like_op + " ? ESCAPE '\\'", "%" + Admin.like_escape(term) + "%")
            end
          else
            t = Admin.table
            t["q"] = term
            rel = Query.new(res, Params.wrap(t)).rel
          end
        end
        out = [Admin.table]
        out.clear
        rel.limit(20).to_a.each do |r|
          h = Admin.table
          h["id"] = r.id.to_s
          h["label"] = res.title_of(r)
          out << h
        end
        render json: out
      end

      def admin_show
        res = adm_resource
        return if res.nil?
        rec = adm_record(res)
        return if rec.nil?
        return adm_forbidden unless adm_can?(res, "show", rec)
        title = res.title_of(rec)
        adm_page(title, res, title, adm_show_html(res, rec), res.slug, 200)
      end

      def admin_new
        res = adm_resource
        return if res.nil?
        return adm_forbidden unless adm_can?(res, "new", nil)
        rec = res.rusp_new_record
        adm_assign(res, rec) # prefill from the query string (book[author_id]=5)
        adm_page("New " + res.singular.downcase, res, "New", adm_form_html(res, rec, Admin.strs), res.slug, 200)
      end

      def admin_create
        res = adm_resource
        return if res.nil?
        return adm_forbidden unless adm_can?(res, "create", nil)
        rec = res.rusp_new_record
        errs = adm_assign(res, rec)
        return adm_validated(res, rec, errs, "New " + res.singular.downcase, "New") if adm_validating?
        if errs.empty?
          changes = adm_changes(rec)
          if rec.save
            adm_audit("create", res, rec, changes)
            redirect_to Admin.url(res.slug, rec.id.to_s), notice: res.singular + " was created.", status: :see_other
            return
          end
        else
          rec.valid?
        end
        adm_page("New " + res.singular.downcase, res, "New", adm_form_html(res, rec, errs), res.slug, 422)
      end

      def admin_edit
        res = adm_resource
        return if res.nil?
        rec = adm_record(res)
        return if rec.nil?
        return adm_forbidden unless adm_can?(res, "edit", rec)
        adm_page("Edit " + res.title_of(rec), res, "Edit", adm_form_html(res, rec, Admin.strs), res.slug, 200)
      end

      def admin_update
        res = adm_resource
        return if res.nil?
        rec = adm_record(res)
        return if rec.nil?
        return adm_forbidden unless adm_can?(res, "update", rec)
        errs = adm_assign(res, rec)
        return adm_validated(res, rec, errs, "Edit " + res.title_of(rec), "Edit") if adm_validating?
        status = 422
        if errs.empty?
          changes = adm_changes(rec)
          ok = begin
            rec.save
          rescue Rusp::StaleObjectError
            errs << "Someone else changed this #{res.singular.downcase} while you were editing it. Reload the page to see their changes."
            status = 409
            false
          end
          if ok
            adm_audit("update", res, rec, changes) unless changes == "{}"
            redirect_to Admin.url(res.slug, rec.id.to_s), notice: res.singular + " was updated.", status: :see_other
            return
          end
        else
          rec.valid?
        end
        adm_page("Edit " + res.title_of(rec), res, "Edit", adm_form_html(res, rec, errs), res.slug, status)
      end

      # The live form's check on change (Rusp::ToolLive sends the form with
      # _rusp_validate=1): the record's errors, nothing saved, with the
      # access and CSRF checks of a save.
      def adm_validating?
        "#{params[:_rusp_validate]}" == "1"
      end

      def adm_validated(res, rec, errs, title, crumb)
        rec.valid?
        @adm_validating = true
        adm_page(title, res, crumb, adm_form_html(res, rec, errs), res.slug, 200)
      end

      def admin_confirm_destroy
        res = adm_resource
        return if res.nil?
        rec = adm_record(res)
        return if rec.nil?
        return adm_forbidden unless adm_can?(res, "destroy", rec)
        adm_page("Delete " + res.title_of(rec), res, "Delete", adm_delete_html(res, rec), res.slug, 200)
      end

      # Destroys one record (callbacks and dependents run); answers an error
      # message, or "" when it is gone.
      def adm_destroy_one(res, rec, action)
        snap = adm_snapshot(res, rec)
        title = res.title_of(rec)
        id = rec.id.to_s
        err = begin
          rec.destroy
          rec.destroyed? ? "" : (rec.errors.empty? ? "it could not be deleted" : rec.errors.full_messages.join(", "))
        rescue => e
          Rusp.log_error(e, "admin destroy")
          e.message
        end
        if err.empty?
          Admin.audit!(rusp_admin_user_id, rusp_admin_user_label, action, res.slug, id, title, snap, request.remote_ip)
        end
        err
      end

      def admin_destroy
        res = adm_resource
        return if res.nil?
        rec = adm_record(res)
        return if rec.nil?
        return adm_forbidden unless adm_can?(res, "destroy", rec)
        id = rec.id.to_s
        err = adm_destroy_one(res, rec, "destroy")
        if err.empty?
          if turbo_stream_request?
            render_turbo_stream turbo_stream.remove("row-" + res.slug + "-" + id)
          else
            redirect_to Admin.url(res.slug), notice: res.singular + " was deleted.", status: :see_other
          end
        else
          redirect_to Admin.url(res.slug, id), alert: "Could not delete: " + err, status: :see_other
        end
      end

      def adm_selected_ids
        ids = Admin.ints
        params.keys.each do |k|
          m = k.match(/\Aids\[(\d+)\]\z/)
          ids << m[1].to_s.to_i if m && params[k].to_s != "0"
        end
        params[:ids].to_s.split(",").each { |x| ids << x.strip.to_i if x.strip.match?(/\A\d+\z/) }
        ids.uniq
      end

      def admin_bulk
        res = adm_resource
        return if res.nil?
        back = Admin.url(res.slug)
        name = params[:bulk_action].to_s
        ids = adm_selected_ids
        if ids.empty?
          redirect_back fallback_location: back, alert: "Select at least one #{res.singular.downcase}.", status: :see_other
          return
        end
        records = res.rusp_relation.where(id: ids).to_a
        if name == "delete"
          return adm_forbidden unless adm_can?(res, "destroy", nil)
          done = 0
          failed = Admin.strs
          records.each do |rec|
            unless adm_can?(res, "destroy", rec)
              failed << res.title_of(rec) + " (not allowed)"
              next
            end
            title = res.title_of(rec)
            err = adm_destroy_one(res, rec, "destroy")
            if err.empty?
              done += 1
            else
              failed << title + " (" + err + ")"
            end
          end
          notice = "Deleted #{done} #{done == 1 ? res.singular.downcase : res.label.downcase}."
          if failed.empty?
            redirect_back fallback_location: back, notice: notice, status: :see_other
          else
            redirect_back fallback_location: back, notice: notice, alert: "Not deleted: " + failed.join("; "), status: :see_other
          end
          return
        end
        a = res.bulk_action(name)
        return adm_not_found("There is no bulk action #{name}.") if a.nil?
        allowed = records.select { |r| adm_can?(res, name, r) }
        return adm_forbidden if allowed.empty?
        result = res.rusp_bulk_action(name, allowed)
        rr = Admin.action_result(result, a.label)
        if rr[0] == true
          allowed.each { |rec| adm_audit(name, res, rec, Admin.changes_json(rec.previous_changes)) }
          redirect_back fallback_location: back, notice: rr[1].to_s, status: :see_other
        else
          redirect_back fallback_location: back, alert: rr[1].to_s, status: :see_other
        end
      end

      def admin_member_action
        res = adm_resource
        return if res.nil?
        rec = adm_record(res)
        return if rec.nil?
        name = params[:name].to_s
        a = res.member_action(name)
        return adm_not_found("There is no action #{name}.") if a.nil?
        return adm_forbidden unless adm_can?(res, name, rec)
        result = res.rusp_member_action(name, rec)
        rr = Admin.action_result(result, a.label)
        to = Admin.url(res.slug, rec.id.to_s)
        if rr[0] == true
          adm_audit(name, res, rec, Admin.changes_json(rec.previous_changes))
          redirect_to to, notice: rr[1].to_s, status: :see_other
        else
          redirect_to to, alert: rr[1].to_s, status: :see_other
        end
      end

      # PATCH .../:id/toggle/:field -- the index page's inline switches
      # (a Turbo Stream replaces the cell; without JavaScript, a redirect).
      def admin_toggle
        res = adm_resource
        return if res.nil?
        rec = adm_record(res)
        return if rec.nil?
        f = res.field(params[:field].to_s)
        return adm_not_found("No such field.") if f.nil? || !f.boolean? || f.read_only || !res.form_fields.include?(f.name)
        return adm_forbidden unless adm_can?(res, "toggle", rec)
        on = Record.truthy?(rec.rusp_admin_text(f.column))
        rec.rusp_admin_assign(f.column, on ? "0" : "1")
        changes = Admin.changes_json(rec.changes)
        ok = rec.save
        adm_audit("update", res, rec, changes) if ok
        if turbo_stream_request?
          render_turbo_stream turbo_stream.replace("cell-tg-" + res.slug + "-" + rec.id.to_s + "-" + f.name, html: Rusp.raw(adm_toggle_cell(res, f, rec)))
        elsif ok
          redirect_back fallback_location: Admin.url(res.slug), notice: res.singular + " was updated.", status: :see_other
        else
          redirect_back fallback_location: Admin.url(res.slug), alert: rec.errors.full_messages.join(", "), status: :see_other
        end
      end

      def admin_search
        q = params[:q].to_s.strip
        q = q[0, 200].to_s
        hits = [Hit.new(nil, Admin.rows)]
        hits.clear
        unless q.empty?
          Admin.resources.each do |res|
            next if res.search_fields.empty? || !adm_can?(res, "index", nil)
            t = Admin.table
            t["q"] = q
            list = Query.new(res, Params.wrap(t)).rel.limit(5).to_a
            next if list.empty?
            found = Admin.rows
            list.each { |r| found << [res.title_of(r), r.id.to_s] }
            hits << Hit.new(res, found)
          end
        end
        adm_page("Search", nil, "Search", adm_search_html(q, hits), "search", 200)
      end

      def admin_audit
        return adm_not_found("The audit log is off.") unless Admin.config.audit
        resource = params[:resource].to_s
        action = params[:event].to_s
        user = params[:user].to_s.strip
        page = params[:page].to_s.to_i
        page = 1 if page < 1
        per = 50
        total = Admin.audit_count(resource, action, user)
        entries = Admin.audit_rows(resource, "", action, user, page, per)
        adm_page("Audit log", nil, "Audit log", adm_audit_index_html(entries, total, page, per, resource, action, user), "audit", 200)
      end

      def admin_audit_show
        e = Admin.audit_entry(params[:id].to_s.to_i)
        return adm_not_found("No such audit entry.") if e.nil?
        render html: adm_layout("Audit entry", [["Dashboard", Admin.url], ["Audit log", Admin.url("audit")], ["#" + e["id"].to_s, ""]],
                                adm_audit_show_html(e), "audit")
      end
    end
  end
end
