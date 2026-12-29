# The look the built-in tools share (the admin panel, the job monitor, the
# mail inbox, the dashboard): one stylesheet (/rusp-tools.css, from
# lib/rusp/assets/tools.css), one script (/rusp-tools.js: the theme toggle,
# confirmations, shortcuts), the page shell (a sidebar with an icon per
# section and per mounted tool, a header, toasts for flashes) and the icons:
# small line icons drawn for Rusp (24x24, 2px strokes in currentColor),
# written inline into the pages -- no icon font, no request, no CDN.
#
#   ToolIcons.svg("trash")             # <svg class="ico" ...>...</svg>
#   ToolIcons.svg("mail", "ico lg")
module Rusp
  module ToolIcons
    PATHS = {
      "home" => "<path d=\"M3 11l9-7 9 7\"/><path d=\"M5 10v10h5v-6h4v6h5V10\"/>",
      "grid" => "<rect x=\"3\" y=\"3\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"14\" y=\"3\" width=\"7\" height=\"7\" rx=\"1.5\"/>" \
                "<rect x=\"3\" y=\"14\" width=\"7\" height=\"7\" rx=\"1.5\"/><rect x=\"14\" y=\"14\" width=\"7\" height=\"7\" rx=\"1.5\"/>",
      "table" => "<rect x=\"3\" y=\"4\" width=\"18\" height=\"16\" rx=\"2\"/><path d=\"M3 10h18M3 15h18M9 10v10\"/>",
      "users" => "<circle cx=\"9\" cy=\"8\" r=\"3.5\"/><path d=\"M2.5 20c.8-3.6 3.4-5.5 6.5-5.5s5.7 1.9 6.5 5.5\"/>" \
                 "<path d=\"M16 4.6a3.5 3.5 0 0 1 0 6.8M18.5 14.8c1.6.9 2.6 2.6 3 5.2\"/>",
      "shield" => "<path d=\"M12 3l8 3v6c0 4.5-3.4 8-8 9-4.6-1-8-4.5-8-9V6z\"/><path d=\"M9 12l2 2 4-4\"/>",
      "list" => "<path d=\"M9 6h12M9 12h12M9 18h12\"/><circle cx=\"4.5\" cy=\"6\" r=\"1\"/><circle cx=\"4.5\" cy=\"12\" r=\"1\"/><circle cx=\"4.5\" cy=\"18\" r=\"1\"/>",
      "layers" => "<path d=\"M12 3l9 5-9 5-9-5z\"/><path d=\"M3 13l9 5 9-5\"/>",
      "mail" => "<rect x=\"3\" y=\"5\" width=\"18\" height=\"14\" rx=\"2\"/><path d=\"M3.5 6.5l8.5 6.5 8.5-6.5\"/>",
      "inbox" => "<path d=\"M3 13l3-8h12l3 8v6a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1z\"/><path d=\"M3 13h5l1.5 3h5l1.5-3h5\"/>",
      "activity" => "<path d=\"M3 12h4l3-7 4 14 3-7h4\"/>",
      "search" => "<circle cx=\"11\" cy=\"11\" r=\"6.5\"/><path d=\"M16 16l4.5 4.5\"/>",
      "eye" => "<path d=\"M2 12s3.6-7 10-7 10 7 10 7-3.6 7-10 7S2 12 2 12z\"/><circle cx=\"12\" cy=\"12\" r=\"3\"/>",
      "pencil" => "<path d=\"M15.5 4.5l4 4L8 20H4v-4z\"/><path d=\"M13 7l4 4\"/>",
      "trash" => "<path d=\"M4 7h16M10 11v6M14 11v6\"/><path d=\"M6 7l1 13h10l1-13M9 7V4h6v3\"/>",
      "plus" => "<path d=\"M12 5v14M5 12h14\"/>",
      "download" => "<path d=\"M12 4v11M7 10l5 5 5-5\"/><path d=\"M4 19h16\"/>",
      "refresh" => "<path d=\"M20 11a8 8 0 0 0-14.3-4.3L4 9\"/><path d=\"M4 4v5h5\"/><path d=\"M4 13a8 8 0 0 0 14.3 4.3L20 15\"/><path d=\"M20 20v-5h-5\"/>",
      "pause" => "<rect x=\"6\" y=\"5\" width=\"4\" height=\"14\" rx=\"1\"/><rect x=\"14\" y=\"5\" width=\"4\" height=\"14\" rx=\"1\"/>",
      "play" => "<path d=\"M7 4.5v15l12-7.5z\"/>",
      "clock" => "<circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M12 7v5l3 2\"/>",
      "check" => "<path d=\"M4.5 12.5l5 5 10-11\"/>",
      "x" => "<path d=\"M6 6l12 12M18 6L6 18\"/>",
      "alert" => "<path d=\"M12 3.5l9.5 16.5h-19z\"/><path d=\"M12 10v4M12 17.2v.3\"/>",
      "paperclip" => "<path d=\"M20 11.5l-8.3 8.3a5 5 0 0 1-7.1-7.1l8.7-8.7a3.4 3.4 0 0 1 4.8 4.8l-8.6 8.6a1.7 1.7 0 0 1-2.4-2.4l7.9-7.9\"/>",
      "logout" => "<path d=\"M10 4H5v16h5\"/><path d=\"M14 8l4 4-4 4M18 12H9\"/>",
      "moon" => "<path d=\"M20 14.5A8 8 0 0 1 9.5 4a8 8 0 1 0 10.5 10.5z\"/>",
      "menu" => "<path d=\"M4 6h16M4 12h16M4 18h16\"/>",
      "code" => "<path d=\"M8 7l-5 5 5 5M16 7l5 5-5 5\"/>",
      "file" => "<path d=\"M6 3h8l5 5v13H6z\"/><path d=\"M14 3v5h5\"/>",
      "database" => "<ellipse cx=\"12\" cy=\"5.5\" rx=\"8\" ry=\"2.5\"/><path d=\"M4 5.5v13c0 1.4 3.6 2.5 8 2.5s8-1.1 8-2.5v-13\"/><path d=\"M4 12c0 1.4 3.6 2.5 8 2.5s8-1.1 8-2.5\"/>",
    }

    #: (String, String) -> String
    def self.svg(name, css = "ico")
      body = PATHS[name] || PATHS["file"].to_s
      "<svg class=\"#{css}\" viewBox=\"0 0 24 24\" width=\"18\" height=\"18\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" " \
        "stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\" focusable=\"false\">#{body}</svg>"
    end
  end
  module ToolShell
    # [label, icon, path] of each mounted tool (their mounts register).
    LINKS = [["", "", ""]]
    LINKS.clear

    #: (String, String, String) -> void
    def self.register(label, icon, path)
      LINKS.delete_if { |l| l[0] == label }
      LINKS << [label, icon, path]
      nil
    end

    #: (String) -> String
    def self.h(s)
      Rusp.escape_html(s)
    end

    # The app's name, as the brand's second line.
    #: () -> String
    def self.app_label
      n = Native::INTERPRETED ? File.basename(Dir.pwd) : File.basename($0)
      n.empty? ? "Rusp" : n
    end

    # <head> through the sidebar's top: the stylesheet and script, the
    # live root, the brand.
    #: (String, String, String, String) -> String
    def self.head(title, extra, body_class, root)
      o = +"<!doctype html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
      o << "<meta name=\"color-scheme\" content=\"light dark\"><meta name=\"robots\" content=\"noindex\"><title>" << h(title) << "</title>"
      o << "<link rel=\"stylesheet\" href=\"" << h(Rusp.asset_path("/rusp-tools.css")) << "\">"
      o << "<script src=\"" << h(Rusp.asset_path("/rusp-tools.js")) << "\" defer></script>" << extra
      o << "</head><body" << (body_class.empty? ? "" : " class=\"" + h(body_class) + "\"") << ">" << root
      o
    end

    #: (String, String, String) -> String
    def self.brand(href, label, icon)
      "<a class=\"brand\" href=\"" + h(href) + "\"><span class=\"logo\">" + ToolIcons.svg(icon) + "</span><span>" + h(label) +
        "<small>" + h(ToolShell.app_label) + "</small></span></a>"
    end

    #: (String, String, String, bool) -> String
    def self.item(label, icon, href, on)
      "<li><a href=\"" + h(href) + "\"" + (on ? " aria-current=\"page\"" : "") + ">" + ToolIcons.svg(icon) + "<span>" + h(label) + "</span></a></li>"
    end

    # The other mounted tools, as a group of the sidebar.
    #: (String) -> String
    def self.tools_group(current)
      o = +""
      LINKS.each do |l|
        next if l[0] == current
        o << item(l[0].to_s, l[1].to_s, l[2].to_s, false)
      end
      o.empty? ? "" : "</ul><p class=\"group\">Tools</p><ul>" + o
    end

    # A flash as a toast (it fades by itself: CSS only).
    #: (String, bool) -> String
    def self.toast(text, ok)
      return "" if text.empty?
      "<div class=\"toast " + (ok ? "ok" : "err") + "\" role=\"status\">" + ToolIcons.svg(ok ? "check" : "alert") + "<span>" + h(text) + "</span></div>"
    end

    # An empty state: an icon, a line, a hint.
    #: (String, String, String) -> String
    def self.empty(icon, text, hint)
      "<div class=\"empty\">" + ToolIcons.svg(icon, "ico lg") + "<p>" + text + "</p>" + (hint.empty? ? "" : "<p class=\"hint\">" + hint + "</p>") + "</div>"
    end

    # A whole page of a tool but the admin (whose layout knows its
    # resources): nav is [label, icon, href, "1" when current] per item.
    #: (String, String, String, String, Array[Array[String]], String, String, String, String, String) -> String
    def self.layout(title, tool, icon, base, nav, top, body, notice, extra, root)
      o = ToolShell.head(title + " · " + tool, extra, "", root)
      o << "<input type=\"checkbox\" id=\"adm-nav\" class=\"nav-toggle\" aria-hidden=\"true\" tabindex=\"-1\"><div class=\"shell\">"
      o << "<aside class=\"side\" aria-label=\"" << h(tool) << " navigation\">" << ToolShell.brand(base, tool, icon) << "<nav><ul>"
      nav.each { |n| o << item(n[0].to_s, n[1].to_s, n[2].to_s, n[3] == "1") }
      o << ToolShell.tools_group(tool) << "</ul></nav></aside><div class=\"main\"><header class=\"top\">"
      o << "<label for=\"adm-nav\" class=\"menu-btn\" aria-label=\"Menu\">" << ToolIcons.svg("menu") << "</label>" << top
      o << "<button type=\"button\" class=\"icon-btn\" data-theme-toggle aria-label=\"Toggle dark mode\" title=\"Toggle dark mode\">" << ToolIcons.svg("moon") << "</button>"
      o << "</header><main id=\"main\" tabindex=\"-1\">" << body << "</main></div></div>" << ToolShell.toast(notice, true)
      o
    end
  end
end
