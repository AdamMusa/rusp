# The look the built-in tools share (the admin panel, the job monitor, the
# mail inbox, the dashboard): one stylesheet (/rusp-tools.css, from
# lib/rusp/assets/tools.css), one script (/rusp-tools.js: the theme toggle,
# confirmations, shortcuts), the page shell (a sidebar with an icon per
# section and per mounted tool, a header, toasts for flashes) and the icons:
# small line icons drawn for Rusp (24x24, 2px strokes in currentColor), one
# SVG sprite served with the stylesheet (/rusp-tools.svg) -- no icon font,
# no CDN.
#
#   ToolIcons.svg("trash")             # <svg class="ico" ...>...</svg>
#   ToolIcons.svg("mail", "ico lg")
module Rusp
  module ToolIcons
    # An icon of the sprite (/rusp-tools.svg, from lib/rusp/assets/tools.svg:
    # one cached file; a page carries a short reference per icon).
    #: (String, String) -> String
    def self.svg(name, css = "ico")
      "<svg class=\"#{css}\" width=\"18\" height=\"18\" aria-hidden=\"true\" focusable=\"false\"><use href=\"#{Rusp.asset_path("/rusp-tools.svg")}##{name}\"/></svg>"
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

    # A page with nothing to show yet: an illustration, a title, one line
    # of explanation, actions (buttons or forms, HTML), a snippet to copy
    # (text; "" for none) and a link to the docs. `text` and `actions` are
    # HTML; the rest is escaped.
    #: (String, String, String, String, String, String, String) -> String
    def self.blank(art, title, text, actions, snippet, docs_href, docs_label)
      o = +"<section class=\"blank\" aria-labelledby=\"blank-title\"><div class=\"art\" aria-hidden=\"true\">" << art << "</div>"
      o << "<h2 id=\"blank-title\">" << h(title) << "</h2><p class=\"lede\">" << text << "</p>"
      o << "<div class=\"blank-acts\">" << actions << "</div>" unless actions.empty?
      unless snippet.empty?
        o << "<div class=\"snippet\"><code id=\"blank-snippet\">" << h(snippet) << "</code>"
        o << "<button type=\"button\" class=\"icon-act\" data-copy=\"blank-snippet\" title=\"Copy\" aria-label=\"Copy the code\">" << ToolIcons.svg("copy") << "</button></div>"
      end
      o << "<p class=\"blank-docs\"><a href=\"" << h(docs_href) << "\" target=\"_blank\" rel=\"noopener\">" << ToolIcons.svg("book", "ico sm") << h(docs_label) << "</a></p>" unless docs_href.empty?
      o << "</section>"
      o
    end

    # Rusp's documentation on GitHub (the same pages as the repository's docs/).
    #: (String) -> String
    def self.docs(page)
      "https://github.com/AdamMusa/rusp/blob/main/docs/" + page
    end

    # A whole page of a tool but the admin (whose layout knows its
    # resources): nav is [label, icon, href, "1" when current] per item.
    #: (String, String, String, String, Array[Array[String]], String, String, String, String, String) -> String
    def self.layout(title, tool, icon, base, nav, top, body, notice, extra, root)
      ToolShell.head(title + " · " + tool, extra, "", root) + ToolShell.shell(tool, icon, base, nav, top, body, notice)
    end

    # The page's body without the head: the sidebar (nav), the top bar, the
    # main part and the notice (a live view that renders the whole shell
    # uses it: the dashboard's tabs follow a live navigation).
    #: (String, String, String, Array[Array[String]], String, String, String) -> String
    def self.shell(tool, icon, base, nav, top, body, notice)
      o = +"<input type=\"checkbox\" id=\"adm-nav\" class=\"nav-toggle\" aria-hidden=\"true\" tabindex=\"-1\"><div class=\"shell\">"
      o << "<aside class=\"side\" aria-label=\"" << h(tool) << " navigation\">" << ToolShell.brand(base, tool, icon) << "<nav><ul>"
      nav.each { |n| o << item(n[0].to_s, n[1].to_s, n[2].to_s, n[3] == "1") }
      o << ToolShell.tools_group(tool) << "</ul></nav></aside><div class=\"main\"><header class=\"top\">"
      o << "<label for=\"adm-nav\" class=\"menu-btn\" aria-label=\"Menu\">" << ToolIcons.svg("menu") << "</label>" << top
      o << "<button type=\"button\" class=\"icon-btn\" data-theme-toggle aria-label=\"Toggle dark mode\" title=\"Toggle dark mode\">" << ToolIcons.svg("moon") << "</button>"
      o << "</header><main id=\"main\" tabindex=\"-1\">" << body << "</main></div></div>" << ToolShell.toast(notice, true)
      o
    end
  end

  # The empty states' illustrations: inline SVG in the accent colour (and a
  # tint of it), so they follow light and dark with the rest of the page.
  module ToolArt
    OPEN = "<svg class=\"art-svg\" viewBox=\"0 0 200 140\" width=\"200\" height=\"140\" fill=\"none\" stroke-linecap=\"round\" stroke-linejoin=\"round\">" \
           "<ellipse class=\"tint\" cx=\"100\" cy=\"76\" rx=\"76\" ry=\"58\"/>"

    # An open tray with a letter floating down into it.
    #: () -> String
    def self.inbox
      OPEN + "<g class=\"spark\"><path d=\"M40 34v8M36 38h8\"/><path d=\"M160 46v6M157 49h6\"/><circle cx=\"152\" cy=\"24\" r=\"2\"/></g>" \
        "<g transform=\"rotate(-8 100 40)\"><rect class=\"paper\" x=\"74\" y=\"20\" width=\"52\" height=\"36\" rx=\"5\"/>" \
        "<path class=\"ink\" d=\"M77 24l23 17 23-17\"/></g>" \
        "<path class=\"ink fill\" d=\"M46 84l16-26h76l16 26v24a7 7 0 0 1-7 7H53a7 7 0 0 1-7-7z\"/>" \
        "<path class=\"ink\" d=\"M46 84h30l7 11h34l7-11h30\"/><path class=\"soft\" d=\"M70 126h60\"/></svg>"
    end

    # A stack of queues, all clear.
    #: () -> String
    def self.jobs
      OPEN + "<g class=\"spark\"><path d=\"M44 40v8M40 44h8\"/><circle cx=\"158\" cy=\"34\" r=\"2\"/></g>" \
        "<rect class=\"ink fill\" x=\"58\" y=\"84\" width=\"84\" height=\"20\" rx=\"6\"/>" \
        "<rect class=\"ink fill\" x=\"58\" y=\"60\" width=\"84\" height=\"20\" rx=\"6\"/>" \
        "<rect class=\"ink fill\" x=\"58\" y=\"36\" width=\"84\" height=\"20\" rx=\"6\"/>" \
        "<path class=\"soft\" d=\"M68 46h30M68 70h22M68 94h36\"/>" \
        "<circle class=\"badge-c\" cx=\"140\" cy=\"98\" r=\"15\"/><path class=\"on-badge\" d=\"M133 98l5 5 9-10\"/><path class=\"soft\" d=\"M70 126h60\"/></svg>"
    end

    # A shield with a check: nothing has failed.
    #: () -> String
    def self.all_clear
      OPEN + "<g class=\"spark\"><path d=\"M46 42v8M42 46h8\"/><path d=\"M156 52v6M153 55h6\"/></g>" \
        "<path class=\"ink fill\" d=\"M100 26l34 12v26c0 22-14 38-34 46-20-8-34-24-34-46V38z\"/>" \
        "<path class=\"ink\" d=\"M86 70l10 10 19-21\"/><path class=\"soft\" d=\"M70 126h60\"/></svg>"
    end

    # A quiet chart: an axis, a flat line and one live dot.
    #: () -> String
    def self.chart
      OPEN + "<rect class=\"ink fill\" x=\"46\" y=\"30\" width=\"108\" height=\"80\" rx=\"8\"/>" \
        "<path class=\"soft\" d=\"M58 52h84M58 72h84M58 92h84\"/>" \
        "<path class=\"ink\" d=\"M58 92h22l8-6 8 6h18l8-14 8 14h12\"/>" \
        "<circle class=\"badge-c pulse\" cx=\"142\" cy=\"92\" r=\"5\"/><path class=\"soft\" d=\"M70 126h60\"/></svg>"
    end

    # A table waiting for its first row.
    #: () -> String
    def self.records
      OPEN + "<g class=\"spark\"><path d=\"M44 38v8M40 42h8\"/><circle cx=\"160\" cy=\"40\" r=\"2\"/></g>" \
        "<rect class=\"ink fill\" x=\"50\" y=\"30\" width=\"100\" height=\"78\" rx=\"8\"/>" \
        "<path class=\"ink\" d=\"M50 50h100\"/><path class=\"soft\" d=\"M62 66h50M62 80h36M62 94h44\"/>" \
        "<circle class=\"badge-c\" cx=\"146\" cy=\"102\" r=\"15\"/><path class=\"on-badge\" d=\"M146 95v14M139 102h14\"/><path class=\"soft\" d=\"M70 126h60\"/></svg>"
    end
  end
end
