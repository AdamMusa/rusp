# The admin panel's HTML. Pages are built as strings (every value goes
# through Admin.h), mixed into the generated admin controller with
# Rusp::Admin::Actions. Forms use Rusp::FormBuilder. The page loads two
# small embedded files, /rusp-tools.css and /rusp-tools.js (dark/light,
# select-all, confirmations, keyboard shortcuts, belongs_to lookups), plus
# rusp.js for the inline Turbo Stream toggles.
module Rusp
  module Admin
    module Views
      # ---- layout ---------------------------------------------------------------------

      def adm_layout(title, crumbs, body, current)
        cfg = Admin.config
        extra = "<meta name=\"csrf-param\" content=\"authenticity_token\"><meta name=\"csrf-token\" content=\"" + Admin.h(form_authenticity_token) + "\">" \
                "<script src=\"" + Admin.h(Rusp.asset_path("/rusp.js")) + "\" defer></script>" \
                "<meta name=\"action-cable-url\" content=\"" + Admin.h(Admin.url("cable")) + "\">"
        o = ToolShell.head(title + " · " + cfg.brand, extra, "", ToolLive.root_open("admin", Admin.path))
        o << "<a class=\"skip\" href=\"#main\">Skip to content</a>"
        o << "<input type=\"checkbox\" id=\"adm-nav\" class=\"nav-toggle\" aria-hidden=\"true\" tabindex=\"-1\">"
        o << "<div class=\"shell\"><aside class=\"side\" aria-label=\"Admin navigation\">"
        o << ToolShell.brand(Admin.url, cfg.brand, "shield")
        o << "<nav><ul>"
        o << ToolShell.item("Dashboard", "grid", Admin.url, current == "")
        groups = Admin.strs
        Admin.resources.each { |r| groups << r.menu_group unless groups.include?(r.menu_group) }
        groups.each do |g|
          o << "</ul><p class=\"group\">" << Admin.h(g) << "</p><ul>" unless g.empty?
          Admin.resources.each do |r|
            next unless r.menu_group == g
            next unless adm_can?(r, "index", nil)
            o << ToolShell.item(r.label, adm_icon(r), Admin.url(r.slug), current == r.slug)
          end
        end
        o << "</ul><p class=\"group\">System</p><ul>"
        o << ToolShell.item("Groups", "shield", Admin.url("groups"), current == "groups") if Admin.mounted? && adm_groups_allowed?
        o << ToolShell.item("Audit log", "list", Admin.url("audit"), current == "audit") if Admin.config.audit
        o << ToolShell.tools_group("Admin")
        o << "</ul></nav></aside><div class=\"main\"><header class=\"top\">"
        o << "<label for=\"adm-nav\" class=\"menu-btn\" aria-label=\"Menu\">" << ToolIcons.svg("menu") << "</label>"
        o << "<form class=\"gsearch\" role=\"search\" method=\"get\" action=\"" << Admin.h(Admin.url("search")) << "\">" << ToolIcons.svg("search")
        o << "<input type=\"search\" name=\"q\" aria-label=\"Search all records\" placeholder=\"Search everything  ( / )\" value=\""
        o << Admin.h(current == "search" ? params["q"].to_s : "") << "\"></form>"
        o << "<button type=\"button\" class=\"icon-btn\" data-theme-toggle aria-label=\"Toggle dark mode\" title=\"Toggle dark mode\">" << ToolIcons.svg("moon") << "</button>"
        who = rusp_admin_user_label
        o << "<span class=\"who\"><span class=\"avatar\" aria-hidden=\"true\">" << Admin.h(who[0, 1].to_s) << "</span>" << Admin.h(who) << "</span>" unless who.empty?
        if Admin.has_login?
          o << "<form method=\"post\" action=\"" << Admin.h(Admin.url("logout")) << "\" class=\"inline\">"
          o << adm_token << "<button class=\"icon-act\" type=\"submit\" title=\"Log out\" aria-label=\"Log out\">" << ToolIcons.svg("logout") << "</button></form>"
        elsif !cfg.sign_out.empty?
          o << "<form method=\"post\" action=\"" << Admin.h(cfg.sign_out) << "\" class=\"inline\"><input type=\"hidden\" name=\"_method\" value=\"delete\">"
          o << adm_token << "<button class=\"icon-act\" type=\"submit\" title=\"Sign out\" aria-label=\"Sign out\">" << ToolIcons.svg("logout") << "</button></form>"
        end
        o << "</header><main id=\"main\" tabindex=\"-1\">"
        if crumbs.size > 1
          o << "<nav class=\"crumbs\" aria-label=\"Breadcrumb\"><ol>"
          crumbs.each_with_index do |c, i|
            if i == crumbs.size - 1 || c[1].empty?
              o << "<li aria-current=\"page\">" << Admin.h(c[0]) << "</li>"
            else
              o << "<li><a href=\"" << Admin.h(c[1]) << "\">" << Admin.h(c[0]) << "</a></li>"
            end
          end
          o << "</ol></nav>"
        end
        n = flash.notice
        a = flash.alert
        o << ToolShell.toast(n.to_s, true) unless n.nil?
        o << ToolShell.toast(a.to_s, false) unless a.nil?
        o << body
        o << "</main></div></div>" << ToolLive.root_close << "</body></html>\n"
        o
      end

      # A resource's icon in the sidebar and on the dashboard's cards.
      def adm_icon(res)
        s = res.slug
        return "users" if s.include?("user") || s.include?("member") || s.include?("account") || s.include?("people")
        return "mail" if s.include?("mail") || s.include?("message")
        return "file" if s.include?("post") || s.include?("page") || s.include?("article") || s.include?("doc")
        return "shield" if s.include?("session") || s.include?("role") || s.include?("permission")
        "table"
      end

      def adm_nav_item(label, href, active)
        "<li><a href=\"" + Admin.h(href) + "\"" + (active ? " aria-current=\"page\"" : "") + ">" + Admin.h(label) + "</a></li>"
      end

      def adm_token
        "<input type=\"hidden\" name=\"authenticity_token\" value=\"" + Admin.h(form_authenticity_token) + "\">"
      end

      def adm_crumbs(res, extra, href)
        c = Admin.rows
        c << ["Dashboard", Admin.url]
        c << [res.label, Admin.url(res.slug)] unless res.nil?
        c << [extra, href] unless extra.empty?
        c
      end

      def adm_button_form(label, action, method, confirm, css)
        o = +"<form method=\"post\" action=\"" + Admin.h(action) + "\" class=\"inline\""
        o << " data-confirm=\"" << Admin.h(confirm) << "\"" unless confirm.empty?
        o << ">"
        o << "<input type=\"hidden\" name=\"_method\" value=\"" << Admin.h(method) << "\">" unless method == "post"
        o << adm_token << "<button type=\"submit\" class=\"" << css << "\">" << Admin.h(label) << "</button></form>"
        o
      end

      def adm_message_page(title, message)
        body = +"<div class=\"empty\"><h1>" + Admin.h(title) + "</h1><p>" + Admin.h(message) + "</p>"
        body << "<p><a class=\"btn\" href=\"" << Admin.h(Admin.url) << "\">Back to the dashboard</a></p></div>"
        body
      end

      # ---- values -------------------------------------------------------------------

      def adm_time(v)
        return "" if v.empty?
        "<time datetime=\"" + Admin.h(v.sub(" ", "T")) + "\">" + Admin.h(v[0, 16].to_s) + "</time>"
      end

      def adm_files_html(rec, f, thumbs)
        o = +""
        rec.rusp_admin_files(f.name).each do |file|
          name = file[0].to_s
          url = file[1].to_s
          ctype = file[2].to_s
          if thumbs && ctype.start_with?("image/")
            o << "<a href=\"" << Admin.h(url) << "\" class=\"thumb\"><img src=\"" << Admin.h(url) << "\" alt=\"" << Admin.h(name) << "\" loading=\"lazy\"></a> "
          else
            o << "<a href=\"" << Admin.h(url) << "\">" << Admin.h(name) << "</a> "
          end
        end
        o
      end

      # One field's value as HTML (index cells and show pages).
      def adm_value_html(res, f, rec, titles, full)
        if f.computed?
          return Admin.h(res.rusp_computed(f.name, rec))
        end
        return adm_files_html(rec, f, true) if f.file?
        v = rec.rusp_admin_text(f.column)
        if f.belongs_to?
          return "<span class=\"muted\">&mdash;</span>" if v.empty?
          t = titles[v]
          t = "#" + v if t.nil?
          return "<a href=\"" + Admin.h(Admin.url(f.target, v)) + "\">" + Admin.h(t) + "</a>"
        end
        if f.boolean?
          yes = Record.truthy?(v)
          return "<span class=\"badge " + (yes ? "yes" : "no") + "\">" + (yes ? "Yes" : "No") + "</span>"
        end
        return "<span class=\"badge\">" + Admin.h(v) + "</span>" if f.enum? && !v.empty?
        return adm_time(v) if f.date?
        if f.widget == "url" && (v.start_with?("https://") || v.start_with?("http://"))
          return "<a href=\"" + Admin.h(v) + "\" rel=\"noopener noreferrer nofollow\">" + Admin.h(full ? v : adm_trunc(v, 60)) + "</a>"
        end
        return "<a href=\"mailto:" + Admin.h(v) + "\">" + Admin.h(v) + "</a>" if f.widget == "email" && !v.empty?
        return "" if v.empty?
        if full
          return "<div class=\"prose\">" + Admin.h(v).gsub("\n", "<br>") + "</div>" if f.type == "text"
          return Admin.h(v)
        end
        Admin.h(adm_trunc(v, f.type == "text" ? 80 : 120))
      end

      def adm_trunc(s, n)
        s.length > n ? s[0, n - 1].to_s + "…" : s
      end

      # ---- dashboard ------------------------------------------------------------------

      def adm_home_html
        o = +"<div class=\"head\"><h1>Dashboard</h1></div><section class=\"cards\" aria-label=\"Record counts\">"
        Admin.resources.each do |r|
          next unless adm_can?(r, "index", nil)
          n = r.rusp_relation.count
          o << "<a class=\"card\" href=\"" << Admin.h(Admin.url(r.slug)) << "\"><span class=\"k\"><span class=\"lbl\">" << Admin.h(r.label) << "</span>"
          o << ToolIcons.svg(adm_icon(r)) << "</span><span class=\"num\">" << n.to_s << "</span></a>"
        end
        Admin::METRICS.each_with_index do |m, i|
          v = begin
            m.call.to_s
          rescue => e
            Rusp.log_error(e, "admin metric")
            "error"
          end
          o << "<div class=\"card metric\"><span class=\"k\"><span class=\"lbl\">" << Admin.h(Admin::METRIC_LABELS[i].to_s) << "</span>" << ToolIcons.svg("activity")
          o << "</span><span class=\"num\">" << Admin.h(v) << "</span></div>"
        end
        o << "</section><div class=\"grid2\">"
        Admin::LISTS.each_with_index do |l, i|
          o << "<section class=\"panel\"><h2>" << Admin.h(Admin::LIST_LABELS[i].to_s) << "</h2><ul class=\"plain\">"
          begin
            l.call.each do |pair|
              href = pair[1].to_s
              if href.start_with?("/") && !href.start_with?("//")
                o << "<li><a href=\"" << Admin.h(href) << "\">" << Admin.h(pair[0].to_s) << "</a></li>"
              else
                o << "<li>" << Admin.h(pair[0].to_s) << "</li>"
              end
            end
          rescue => e
            Rusp.log_error(e, "admin list")
          end
          o << "</ul></section>"
        end
        shown = 0
        Admin.resources.each do |r|
          next if shown >= 6 || !adm_can?(r, "index", nil)
          list = r.rusp_relation.reorder(Rusp.sql(r.qcol(r.recent_field) + " DESC")).limit(5).to_a
          next if list.empty?
          shown += 1
          o << "<section class=\"panel\"><h2>Recent " << Admin.h(r.label.downcase) << "</h2><ul class=\"plain\">"
          list.each do |rec|
            o << "<li><a href=\"" << Admin.h(Admin.url(r.slug, rec.id.to_s)) << "\">" << Admin.h(r.title_of(rec)) << "</a>"
            ts = r.recent_field == "id" ? "" : rec.rusp_admin_text(r.recent_field)
            o << " <span class=\"muted\">" << adm_time(ts) << "</span>" unless ts.empty?
            o << "</li>"
          end
          o << "</ul></section>"
        end
        if Admin.config.audit
          entries = Admin.audit_rows("", "", "", "", 1, 10)
          unless entries.empty?
            o << "<section class=\"panel\"><h2>Recent activity</h2>" << adm_audit_table(entries, false)
            o << "<p><a href=\"" << Admin.h(Admin.url("audit")) << "\">Full audit log</a></p></section>"
          end
        end
        o << "</div>"
        o
      end

      # ---- index ----------------------------------------------------------------------

      # A resource with no records at all: what will be here, the first one
      # to create, and the line of code that creates one.
      def adm_blank_index(res, base)
        acts = ""
        if adm_can?(res, "new", nil)
          acts = "<a class=\"btn primary\" href=\"" + Admin.h(base + "/new") + "\">" + ToolIcons.svg("plus") + "New " + Admin.h(res.singular.downcase) + "</a>"
        end
        arg = ""
        res.fields_for(res.form_fields).each do |f|
          next unless arg.empty? && (f.type == "string" || f.type == "text") && !f.read_only
          arg = f.column + ": \"Hello\""
        end
        ToolShell.blank(ToolArt.records, "No " + res.label.downcase + " yet",
                        "Records you create here, or that your app saves anywhere else, appear in this list as they are written.",
                        acts, res.model_name + ".create!(" + arg + ")", ToolShell.docs("admin.md"), "How the admin works")
      end

      def adm_index_html(res, q, records)
        base = Admin.url(res.slug)
        cols = res.fields_for(res.columns)
        titles = { "" => Admin.table }
        titles.delete("")
        cols.each { |f| titles[f.name] = Admin.belongs_to_titles(res, records, f) if f.belongs_to? }
        o = +"<div class=\"head\"><h1>" + Admin.h(res.label) + " <span class=\"count\">" + q.total.to_s + "</span></h1><div class=\"actions\">"
        if adm_can?(res, "export", nil)
          o << "<a class=\"btn\" href=\"" << Admin.h(base + "/export" + q.query_string(Admin.table)) << "\" download>" << ToolIcons.svg("download") << "Export CSV</a>"
        end
        if adm_can?(res, "new", nil)
          o << "<a class=\"btn primary\" data-key=\"n\" href=\"" << Admin.h(base + "/new") << "\">" << ToolIcons.svg("plus") << "New " << Admin.h(res.singular.downcase) << "</a>"
        end
        o << "</div></div>"
        if records.empty? && q.total == 0 && q.q.empty? && q.active.empty? && q.scope.empty?
          o << adm_blank_index(res, base)
          return o
        end
        unless res.scope_names.empty?
          o << "<nav class=\"tabs\" aria-label=\"Scopes\">"
          all_q = q.query_string({ "scope" => "", "page" => "" })
          o << "<a href=\"" << Admin.h(base + all_q) << "\"" << (q.scope.empty? ? " aria-current=\"page\"" : "") << ">All</a>"
          res.scope_names.each do |s|
            n = res.rusp_scope(res.rusp_relation, s).count
            o << "<a href=\"" << Admin.h(base + q.query_string({ "scope" => s, "page" => "" })) << "\"" << (q.scope == s ? " aria-current=\"page\"" : "")
            o << ">" << Admin.h(Record.humanize(s)) << " <span class=\"count\">" << n.to_s << "</span></a>"
          end
          o << "</nav>"
        end
        # search and filters (GET)
        o << "<form class=\"toolbar\" method=\"get\" action=\"" << Admin.h(base) << "\" role=\"search\">"
        o << "<input type=\"hidden\" name=\"scope\" value=\"" << Admin.h(q.scope) << "\">" unless q.scope.empty?
        unless res.search_fields.empty?
          o << "<label class=\"sr\" for=\"adm-q\">Search " << Admin.h(res.label.downcase) << "</label>"
          o << "<input id=\"adm-q\" type=\"search\" name=\"q\" value=\"" << Admin.h(q.q) << "\" placeholder=\"Search " << Admin.h(res.label.downcase) << "\" data-search>"
        end
        filters = res.fields_for(res.filter_fields)
        unless filters.empty?
          open = q.active.empty? ? "" : " open"
          o << "<details class=\"filters\"" << open << "><summary>Filters"
          o << " <span class=\"count\">" << q.active.size.to_s << "</span>" unless q.active.empty?
          o << "</summary><div class=\"filter-grid\">"
          filters.each { |f| o << adm_filter_html(f, q) }
          o << "</div></details>"
        end
        o << "<button type=\"submit\" class=\"btn\">Apply</button>"
        o << "<a class=\"btn ghost\" href=\"" << Admin.h(base) << "\">Reset</a>" unless q.active.empty? && q.q.empty?
        o << "</form>"
        if records.empty?
          o << "<div class=\"empty\">" << ToolIcons.svg(q.q.empty? && q.active.empty? ? adm_icon(res) : "search", "ico lg")
          o << "<p>No " << Admin.h(res.label.downcase) << (q.q.empty? && q.active.empty? ? " yet." : " match.") << "</p>"
          o << "<p class=\"hint\">Try other words, or reset the filters.</p>" unless q.q.empty? && q.active.empty?
          o << "<p><a class=\"btn primary\" href=\"" << Admin.h(base + "/new") << "\">Create one</a></p>" if adm_can?(res, "new", nil)
          o << "</div>"
          return o
        end
        can_delete = adm_can?(res, "destroy", nil)
        bulk = can_delete || !res.bulk_actions.empty?
        outside = +""
        if bulk
          o << "<form id=\"adm-bulk\" method=\"post\" action=\"" << Admin.h(base + "/bulk") << "\" data-bulk>" << adm_token
        end
        o << "<div class=\"table-wrap\"><table class=\"data\"><thead><tr>"
        o << "<th class=\"sel\"><input type=\"checkbox\" data-select-all aria-label=\"Select all\"></th>" if bulk
        cols.each do |f|
          if f.sortable && (res.columns.include?(f.name) || f.name == "id")
            active = q.sort_column == f.name
            next_dir = active && q.dir == "asc" ? "desc" : "asc"
            aria = active ? (q.dir == "asc" ? "ascending" : "descending") : "none"
            arrow = active ? (q.dir == "asc" ? " &#9650;" : " &#9660;") : ""
            o << "<th aria-sort=\"" << aria << "\"><a href=\"" << Admin.h(base + q.query_string({ "sort" => f.name, "dir" => next_dir, "page" => "" }))
            o << "\">" << Admin.h(f.label) << arrow << "</a></th>"
          else
            o << "<th>" << Admin.h(f.label) << "</th>"
          end
        end
        o << "<th><span class=\"sr\">Actions</span></th></tr></thead><tbody>"
        records.each do |rec|
          id = rec.id.to_s
          o << "<tr id=\"row-" << Admin.h(res.slug) << "-" << Admin.h(id) << "\">"
          o << "<td class=\"sel\"><input type=\"checkbox\" name=\"ids[" << Admin.h(id) << "]\" value=\"1\" aria-label=\"Select " << Admin.h(res.title_of(rec)) << "\"></td>" if bulk
          cols.each do |f|
            o << "<td data-label=\"" << Admin.h(f.label) << "\">"
            if f.boolean? && !f.read_only && res.form_fields.include?(f.name) && adm_can?(res, "toggle", rec)
              fid = "tg-" + res.slug + "-" + id + "-" + f.name
              o << adm_toggle_cell(res, f, rec)
              outside << "<form id=\"" << Admin.h(fid) << "\" method=\"post\" action=\"" << Admin.h(Admin.url(res.slug, id, "toggle", f.name))
              outside << "\" data-rusp-stream><input type=\"hidden\" name=\"_method\" value=\"patch\">" << adm_token << "</form>"
            else
              tt = titles[f.name]
              o << adm_value_html(res, f, rec, tt.nil? ? Admin.table : tt, false)
            end
            o << "</td>"
          end
          o << "<td class=\"row-actions\">"
          o << "<div class=\"row-acts\">"
          o << "<a class=\"icon-act\" href=\"" << Admin.h(Admin.url(res.slug, id)) << "\" title=\"View\" aria-label=\"View\">" << ToolIcons.svg("eye") << "</a>" if adm_can?(res, "show", rec)
          o << "<a class=\"icon-act\" href=\"" << Admin.h(Admin.url(res.slug, id, "edit")) << "\" title=\"Edit\" aria-label=\"Edit\">" << ToolIcons.svg("pencil") << "</a>" if adm_can?(res, "edit", rec)
          if adm_can?(res, "destroy", rec)
            o << "<a class=\"icon-act danger\" href=\"" << Admin.h(Admin.url(res.slug, id, "delete")) << "\" title=\"Delete\" aria-label=\"Delete\">" << ToolIcons.svg("trash") << "</a>"
          end
          o << "</div>"
          o << "</td></tr>"
        end
        o << "</tbody></table></div>"
        if bulk
          o << "<div class=\"bulkbar\"><label for=\"adm-bulk-action\">With selected</label><select id=\"adm-bulk-action\" name=\"bulk_action\">"
          o << "<option value=\"delete\" data-confirm=\"Delete the selected " << Admin.h(res.label.downcase) << "?\">Delete</option>" if can_delete
          res.bulk_actions.each do |a|
            o << "<option value=\"" << Admin.h(a.name) << "\" data-confirm=\"" << Admin.h(a.confirm) << "\">" << Admin.h(a.label) << "</option>"
          end
          o << "</select><button type=\"submit\" class=\"btn\">Apply</button></div></form>"
        end
        o << outside
        o << adm_pager(base, q)
        o
      end

      def adm_toggle_cell(res, f, rec)
        id = rec.id.to_s
        on = Record.truthy?(rec.rusp_admin_text(f.column))
        fid = "tg-" + res.slug + "-" + id + "-" + f.name
        "<span id=\"cell-" + Admin.h(fid) + "\"><button type=\"submit\" form=\"" + Admin.h(fid) + "\" class=\"switch\" role=\"switch\" aria-checked=\"" +
          (on ? "true" : "false") + "\" aria-label=\"" + Admin.h(f.label + ": " + res.title_of(rec)) + "\"><span></span></button></span>"
      end

      def adm_filter_html(f, q)
        key = "f[" + f.name + "]"
        cur = q.active[f.name].to_s
        fid = "adm-f-" + f.name
        o = +"<div class=\"fld\">"
        if f.date?
          o << "<span class=\"lbl\">" << Admin.h(f.label) << "</span><span class=\"range\">"
          o << "<input type=\"date\" name=\"" << Admin.h("f[" + f.name + "_from]") << "\" value=\"" << Admin.h(q.active[f.name + "_from"].to_s) << "\" aria-label=\"" << Admin.h(f.label) << " from\">"
          o << "<input type=\"date\" name=\"" << Admin.h("f[" + f.name + "_to]") << "\" value=\"" << Admin.h(q.active[f.name + "_to"].to_s) << "\" aria-label=\"" << Admin.h(f.label) << " to\"></span></div>"
          return o
        end
        o << "<label for=\"" << Admin.h(fid) << "\">" << Admin.h(f.label) << "</label>"
        if f.boolean?
          o << "<select id=\"" << Admin.h(fid) << "\" name=\"" << Admin.h(key) << "\"><option value=\"\">Any</option>"
          o << "<option value=\"1\"" << (cur == "1" ? " selected" : "") << ">Yes</option><option value=\"0\"" << (cur == "0" ? " selected" : "") << ">No</option></select>"
        elsif !f.choices.empty?
          o << "<select id=\"" << Admin.h(fid) << "\" name=\"" << Admin.h(key) << "\"><option value=\"\">Any</option>"
          f.choices.each { |c| o << "<option value=\"" << Admin.h(c) << "\"" << (cur == c ? " selected" : "") << ">" << Admin.h(Record.humanize(c)) << "</option>" }
          o << "</select>"
        elsif f.belongs_to?
          o << "<select id=\"" << Admin.h(fid) << "\" name=\"" << Admin.h(key) << "\"><option value=\"\">Any</option>"
          Admin.choices_for(f, cur).each do |c|
            o << "<option value=\"" << Admin.h(c[1].to_s) << "\"" << (cur == c[1].to_s ? " selected" : "") << ">" << Admin.h(c[0].to_s) << "</option>"
          end
          o << "</select>"
        else
          type = f.numeric? ? "number" : "text"
          o << "<input id=\"" << Admin.h(fid) << "\" type=\"" << type << "\" name=\"" << Admin.h(key) << "\" value=\"" << Admin.h(cur) << "\">"
        end
        o << "</div>"
        o
      end

      def adm_pager(base, q)
        return "" if q.pages <= 1 && q.total <= q.per_page
        first = (q.page_number - 1) * q.per_page + 1
        last = first + q.per_page - 1
        last = q.total if last > q.total
        o = +"<nav class=\"pager\" aria-label=\"Pagination\"><span class=\"muted\">" + first.to_s + "&ndash;" + last.to_s + " of " + q.total.to_s + "</span><span>"
        if q.page_number > 1
          o << "<a rel=\"prev\" href=\"" << Admin.h(base + q.query_string({ "page" => (q.page_number - 1).to_s })) << "\">&larr; Prev</a>"
        end
        lo = q.page_number - 2
        lo = 1 if lo < 1
        hi = lo + 4
        hi = q.pages if hi > q.pages
        p = lo
        while p <= hi
          if p == q.page_number
            o << "<span aria-current=\"page\">" << p.to_s << "</span>"
          else
            o << "<a href=\"" << Admin.h(base + q.query_string({ "page" => p.to_s })) << "\">" << p.to_s << "</a>"
          end
          p += 1
        end
        if q.page_number < q.pages
          o << "<a rel=\"next\" href=\"" << Admin.h(base + q.query_string({ "page" => (q.page_number + 1).to_s })) << "\">Next &rarr;</a>"
        end
        o << "</span></nav>"
        o
      end

      # ---- show -----------------------------------------------------------------------

      def adm_show_html(res, rec)
        id = rec.id.to_s
        title = res.title_of(rec)
        o = +"<div class=\"head\"><h1>" + Admin.h(title) + "</h1><div class=\"actions\">"
        res.member_actions.each do |a|
          next unless adm_can?(res, a.name, rec)
          o << adm_button_form(a.label, Admin.url(res.slug, id, "actions", a.name), "post", a.confirm, "btn")
        end
        o << "<a class=\"btn primary\" data-key=\"e\" href=\"" << Admin.h(Admin.url(res.slug, id, "edit")) << "\">Edit</a>" if adm_can?(res, "edit", rec)
        o << "<a class=\"btn danger\" href=\"" << Admin.h(Admin.url(res.slug, id, "delete")) << "\">Delete</a>" if adm_can?(res, "destroy", rec)
        o << "</div></div><section class=\"panel\"><dl class=\"props\">"
        fields = res.fields_for(res.show_fields)
        fields.each do |f|
          titles = f.belongs_to? ? Admin.belongs_to_titles(res, [rec], f) : Admin.table
          o << "<dt>" << Admin.h(f.label) << "</dt><dd>"
          v = adm_value_html(res, f, rec, titles, true)
          o << (v.empty? ? "<span class=\"muted\">&mdash;</span>" : v) << "</dd>"
        end
        o << "</dl></section>"
        res.children.each do |ch|
          target = Admin.find_resource(ch.target)
          rel = rec.rusp_admin_children(ch.name)
          next if rel.nil?
          total = rel.count
          o << "<section class=\"panel\"><div class=\"head\"><h2>" << Admin.h(ch.label) << " <span class=\"count\">" << total.to_s << "</span></h2>"
          unless target.nil?
            if !ch.fk.empty? && adm_can?(target, "new", nil)
              o << "<a class=\"btn\" href=\"" << Admin.h(Admin.url(target.slug, "new") + "?" + Params.escape(target.param_key + "[" + ch.fk + "]") + "=" + id) << "\">Add</a>"
            end
          end
          o << "</div>"
          if total == 0
            o << "<p class=\"muted\">None.</p></section>"
            next
          end
          o << "<ul class=\"plain\">"
          rel.limit(10).to_a.each do |c|
            if target.nil?
              o << "<li>#" << Admin.h(c.id.to_s) << "</li>"
            else
              o << "<li><a href=\"" << Admin.h(Admin.url(target.slug, c.id.to_s)) << "\">" << Admin.h(target.title_of(c)) << "</a></li>"
            end
          end
          o << "</ul>"
          if !target.nil? && total > 10 && !ch.fk.empty?
            tf = target.field_by_column(ch.fk)
            if tf
              o << "<p><a href=\"" << Admin.h(Admin.url(target.slug) + "?" + Params.escape("f[" + tf.name + "]") + "=" + id) << "\">View all " << total.to_s << "</a></p>"
            end
          end
          o << "</section>"
        end
        if Admin.config.audit
          entries = Admin.audit_rows(res.slug, id, "", "", 1, 10)
          unless entries.empty?
            o << "<section class=\"panel\"><h2>History</h2>" << adm_audit_table(entries, false) << "</section>"
          end
        end
        o
      end

      def adm_delete_html(res, rec)
        id = rec.id.to_s
        o = +"<div class=\"head\"><h1>Delete " + Admin.h(res.singular.downcase) + "?</h1></div><section class=\"panel\">"
        o << "<p>You are about to delete <strong>" << Admin.h(res.title_of(rec)) << "</strong>. This cannot be undone.</p>"
        warn = Admin.strs
        res.children.each do |ch|
          rel = rec.rusp_admin_children(ch.name)
          next if rel.nil?
          n = rel.count
          warn << n.to_s + " " + ch.label.downcase if n > 0
        end
        o << "<p>Associated records: " << Admin.h(warn.join(", ")) << " (each follows its association's <code>dependent:</code> rule).</p>" unless warn.empty?
        o << "<div class=\"actions\">" << adm_button_form("Delete", Admin.url(res.slug, id), "delete", "", "btn danger")
        o << "<a class=\"btn ghost\" href=\"" << Admin.h(Admin.url(res.slug, id)) << "\">Cancel</a></div></section>"
        o
      end

      # ---- forms ------------------------------------------------------------------------

      def adm_form_html(res, rec, extra_errors)
        persisted = rec.persisted?
        action = persisted ? Admin.url(res.slug, rec.id.to_s) : Admin.url(res.slug)
        f = FormBuilder.new(self, rec, res.param_key)
        heading = persisted ? "Edit " + res.title_of(rec) : "New " + res.singular.downcase
        o = +"<div class=\"head\"><h1>" + Admin.h(heading) + "</h1></div>"
        files = res.fields_for(res.form_fields).any? { |fld| fld.file? }
        o << "<form class=\"edit\" method=\"post\" action=\"" + Admin.h(action) + "\"" + (files ? " enctype=\"multipart/form-data\"" : "") + " novalidate data-rusp-validate>"
        o << adm_token
        o << "<input type=\"hidden\" name=\"_method\" value=\"patch\">" if persisted
        if res.lock_version
          o << "<input type=\"hidden\" name=\"" << Admin.h(res.param_key + "[lock_version]") << "\" value=\"" << Admin.h(rec.rusp_admin_text("lock_version")) << "\">"
        end
        msgs = @adm_validating ? extra_errors : rec.errors.full_messages + extra_errors # (checked as typed: each field's own, below)
        unless msgs.empty?
          o << "<div class=\"errors\" role=\"alert\" tabindex=\"-1\" data-focus><p>" << msgs.size.to_s << (msgs.size == 1 ? " error" : " errors") << " prohibited this " << Admin.h(res.singular.downcase) << " from being saved:</p><ul>"
          msgs.each { |m| o << "<li>" << Admin.h(m) << "</li>" }
          o << "</ul></div>"
        end
        o << "<div class=\"form-grid\">"
        res.fields_for(res.form_fields).each { |fld| o << adm_input_html(res, fld, f, rec) }
        o << "</div><div class=\"actions sticky\"><button type=\"submit\" class=\"btn primary\">" << (persisted ? "Save changes" : "Create " + Admin.h(res.singular.downcase)) << "</button>"
        back = persisted ? Admin.url(res.slug, rec.id.to_s) : Admin.url(res.slug)
        o << "<a class=\"btn ghost\" href=\"" << Admin.h(back) << "\">Cancel</a></div></form>"
        o
      end

      def adm_input_html(res, fld, f, rec)
        col = fld.column
        fid = f.field_id(col)
        wide = fld.widget == "textarea" || fld.type == "attachments"
        o = +"<div class=\"fld" + (wide ? " wide" : "") + "\">"
        if fld.widget == "toggle"
          o << "<span class=\"check\">" << f.check_box(col).to_s << "<label for=\"" << Admin.h(fid) << "\">" << Admin.h(fld.label) << "</label></span>"
        elsif fld.file?
          o << "<label for=\"" << Admin.h(fid) << "\">" << Admin.h(fld.label) << "</label>"
        else
          o << "<label for=\"" << Admin.h(fid) << "\">" << Admin.h(fld.label)
          o << " <abbr title=\"required\" aria-label=\"required\">*</abbr>" if fld.required
          o << "</label>"
        end
        ro = fld.read_only || fld.widget == "readonly" || fld.computed?
        if ro
          v = fld.computed? ? res.rusp_computed(fld.name, rec) : rec.rusp_admin_text(col)
          o << "<div class=\"ro\" id=\"" << Admin.h(fid) << "\">" << (v.empty? ? "&mdash;" : Admin.h(v)) << "</div>"
        else
          hint = fld.help.empty? ? "" : fid + "_hint"
          case fld.widget
          when "textarea" then o << f.text_area(col, rows: fld.rows, placeholder: fld.placeholder, "aria-describedby": hint).to_s
          when "number" then o << f.number_field(col, step: fld.type == "float" ? "any" : "1", placeholder: fld.placeholder, "aria-describedby": hint).to_s
          when "email" then o << f.email_field(col, placeholder: fld.placeholder, "aria-describedby": hint).to_s
          when "url" then o << f.url_field(col, placeholder: fld.placeholder, "aria-describedby": hint).to_s
          when "color" then o << f.color_field(col, placeholder: fld.placeholder, "aria-describedby": hint).to_s
          when "password" then o << f.password_field(col, autocomplete: "new-password", placeholder: fld.placeholder, "aria-describedby": hint).to_s
          when "hidden" then o << f.hidden_field(col, placeholder: fld.placeholder, "aria-describedby": hint).to_s
          when "date" then o << f.date_field(col, "aria-describedby": hint).to_s
          when "datetime" then o << f.datetime_field(col, "aria-describedby": hint).to_s
          when "toggle" then o << ""
          when "select"
            pairs = Admin.rows
            fld.choices.each { |c| pairs << [Record.humanize(c), c] }
            o << f.select(col, pairs, selected: rec.rusp_admin_text(col), include_blank: !fld.required).to_s
          when "belongs_to"
            cur = rec.rusp_admin_text(col)
            target = Admin.find_resource(fld.target)
            if target
              o << "<input type=\"search\" class=\"lookup\" aria-label=\"Search " << Admin.h(target.label.downcase) << "\" placeholder=\"Search " << Admin.h(target.label.downcase)
              o << "\" data-lookup=\"" << Admin.h(Admin.url(target.slug, "lookup")) << "\" data-for=\"" << Admin.h(fid) << "\" hidden>"
            end
            o << f.select(col, Admin.choices_for(fld, cur), selected: cur, include_blank: !fld.required).to_s
          when "file", "files"
            current = adm_files_html(rec, fld, true)
            o << "<div class=\"current\">" << current << "</div>" unless current.empty?
            o << f.file_field(fld.name, multiple: fld.widget == "files").to_s
          else
            o << f.text_field(col, placeholder: fld.placeholder, "aria-describedby": hint).to_s
          end
          o << "<small class=\"hint\" id=\"" << Admin.h(hint) << "\">" << Admin.h(fld.help) << "</small>" unless hint.empty?
        end
        if @adm_validating # shown once the field was used (rusp-feedback-for)
          o << "<div rusp-feedback-for=\"" << Admin.h(res.param_key + "[" + col + "]") << "\">" << f.error(col).to_s << "</div>"
        else
          o << f.error(col).to_s
          o << f.error(fld.name).to_s if fld.name != col
        end
        o << "</div>"
        o
      end

      # ---- search, audit ---------------------------------------------------------------

      def adm_search_html(q, hits)
        o = +"<div class=\"head\"><h1>Search</h1></div>"
        o << "<form class=\"toolbar\" method=\"get\" action=\"" << Admin.h(Admin.url("search")) << "\" role=\"search\">"
        o << "<label class=\"sr\" for=\"adm-gq\">Search everything</label><input id=\"adm-gq\" type=\"search\" name=\"q\" value=\"" << Admin.h(q) << "\" data-search autofocus>"
        o << "<button class=\"btn\" type=\"submit\">Search</button></form>"
        return o if q.empty?
        if hits.empty?
          o << "<div class=\"empty\"><p>Nothing matches &ldquo;" << Admin.h(q) << "&rdquo;.</p></div>"
          return o
        end
        o << "<div class=\"grid2\">"
        hits.each do |hit|
          r = hit.resource
          next if r.nil?
          o << "<section class=\"panel\"><h2><a href=\"" << Admin.h(Admin.url(r.slug) + "?q=" + Params.escape(q)) << "\">" << Admin.h(r.label) << "</a></h2><ul class=\"plain\">"
          hit.found.each { |p| o << "<li><a href=\"" << Admin.h(Admin.url(r.slug, p[1].to_s)) << "\">" << Admin.h(p[0].to_s) << "</a></li>" }
          o << "</ul></section>"
        end
        o << "</div>"
        o
      end

      def adm_audit_table(entries, full)
        o = +"<div class=\"table-wrap\"><table class=\"data\"><thead><tr><th>When</th><th>Who</th><th>Action</th><th>Record</th>"
        o << "<th>Changed</th>" if full
        o << "</tr></thead><tbody>"
        entries.each do |e|
          o << "<tr><td data-label=\"When\"><a href=\"" << Admin.h(Admin.url("audit", e["id"].to_s)) << "\">" << adm_time(e["created_at"].to_s) << "</a></td>"
          o << "<td data-label=\"Who\">" << Admin.h(e["user_label"].to_s.empty? ? e["user_id"].to_s : e["user_label"].to_s) << "</td>"
          o << "<td data-label=\"Action\"><span class=\"badge\">" << Admin.h(e["action"].to_s) << "</span></td><td data-label=\"Record\">"
          res = Admin.find_resource(e["resource"].to_s)
          label = (res.nil? ? e["resource"].to_s : res.singular) + " " + (e["record_label"].to_s.empty? ? "#" + e["record_id"].to_s : e["record_label"].to_s)
          if !res.nil? && !e["record_id"].to_s.empty? && e["action"].to_s != "destroy"
            o << "<a href=\"" << Admin.h(Admin.url(res.slug, e["record_id"].to_s)) << "\">" << Admin.h(label) << "</a>"
          else
            o << Admin.h(label)
          end
          o << "</td>"
          if full
            names = Admin.parse_changes(e["changes"].to_s).map { |c| c[0].to_s }
            o << "<td data-label=\"Changed\">" << Admin.h(adm_trunc(names.join(", "), 80)) << "</td>"
          end
          o << "</tr>"
        end
        o << "</tbody></table></div>"
        o
      end

      def adm_audit_index_html(entries, total, page, per, resource, action, user)
        base = Admin.url("audit")
        o = +"<div class=\"head\"><h1>Audit log <span class=\"count\">" + total.to_s + "</span></h1></div>"
        o << "<form class=\"toolbar\" method=\"get\" action=\"" << Admin.h(base) << "\">"
        o << "<label class=\"sr\" for=\"adm-ar\">Resource</label><select id=\"adm-ar\" name=\"resource\"><option value=\"\">All resources</option>"
        Admin.resources.each { |r| o << "<option value=\"" << Admin.h(r.slug) << "\"" << (r.slug == resource ? " selected" : "") << ">" << Admin.h(r.label) << "</option>" }
        o << "</select><label class=\"sr\" for=\"adm-aa\">Action</label><select id=\"adm-aa\" name=\"event\"><option value=\"\">All actions</option>"
        %w[create update destroy toggle bulk_destroy action].each do |a|
          o << "<option value=\"" << a << "\"" << (a == action ? " selected" : "") << ">" << a << "</option>"
        end
        o << "</select><label class=\"sr\" for=\"adm-au\">User</label><input id=\"adm-au\" type=\"search\" name=\"user\" value=\"" << Admin.h(user) << "\" placeholder=\"User\">"
        o << "<button type=\"submit\" class=\"btn\">Apply</button></form>"
        if entries.empty?
          o << "<div class=\"empty\"><p>No entries.</p></div>"
          return o
        end
        o << adm_audit_table(entries, true)
        pages = total == 0 ? 1 : (total + per - 1) / per
        if pages > 1
          t = Admin.table
          t["resource"] = resource unless resource.empty?
          t["event"] = action unless action.empty?
          t["user"] = user unless user.empty?
          o << "<nav class=\"pager\" aria-label=\"Pagination\"><span class=\"muted\">Page " << page.to_s << " of " << pages.to_s << "</span><span>"
          if page > 1
            t["page"] = (page - 1).to_s
            o << "<a rel=\"prev\" href=\"" << Admin.h(base + Admin.encode_query(t)) << "\">&larr; Newer</a>"
          end
          if page < pages
            t["page"] = (page + 1).to_s
            o << "<a rel=\"next\" href=\"" << Admin.h(base + Admin.encode_query(t)) << "\">Older &rarr;</a>"
          end
          o << "</span></nav>"
        end
        o
      end

      def adm_audit_show_html(e)
        o = +"<div class=\"head\"><h1>Audit entry #" + Admin.h(e["id"].to_s) + "</h1></div><section class=\"panel\"><dl class=\"props\">"
        [["When", e["created_at"].to_s], ["Who", e["user_label"].to_s + (e["user_id"].to_s.empty? ? "" : " (id " + e["user_id"].to_s + ")")],
         ["Action", e["action"].to_s], ["Resource", e["resource"].to_s], ["Record", e["record_label"].to_s + " #" + e["record_id"].to_s],
         ["IP address", e["ip"].to_s]].each do |pair|
          o << "<dt>" << Admin.h(pair[0]) << "</dt><dd>" << Admin.h(pair[1]) << "</dd>"
        end
        o << "</dl></section>"
        changes = Admin.parse_changes(e["changes"].to_s)
        unless changes.empty?
          o << "<section class=\"panel\"><h2>Changes</h2><div class=\"table-wrap\"><table class=\"data\"><thead><tr><th>Field</th><th>Before</th><th>After</th></tr></thead><tbody>"
          changes.each do |c|
            before = c[3].to_s == "1" ? "<span class=\"muted\">&mdash;</span>" : "<del>" + Admin.h(c[1].to_s) + "</del>"
            after = c[4].to_s == "1" ? "<span class=\"muted\">&mdash;</span>" : "<ins>" + Admin.h(c[2].to_s) + "</ins>"
            o << "<tr><th scope=\"row\">" << Admin.h(c[0].to_s) << "</th><td>" << before << "</td><td>" << after << "</td></tr>"
          end
          o << "</tbody></table></div></section>"
        end
        o
      end
    end
  end
end
