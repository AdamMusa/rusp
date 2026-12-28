# The welcome page: what GET / shows in development while config/routes.rb
# has no root route. `rusp build` loads this file only into development
# builds (`rusp server`, `rusp build --dev`), after the app's routes, and
# calls Rusp::Welcome.mount! there; release builds never carry it, so `/`
# without a root is a plain 404 in production.
#
# The page is one response with nothing else to fetch: inline CSS, small
# inline line icons, the system font stack, light and dark schemes, and a
# few lines of script for the copy buttons (the page works without them).
# Its one focal point is the name, set in type and animated in CSS alone
# (transform, opacity and background-position; still under
# prefers-reduced-motion).
module Rusp
  # What the build knows: [app name, Spinel revision, database]
  WELCOME_INFO = ["", "", ""]
  # [mounted (0/1)]
  WELCOME_STATE = [0]

  module Welcome
    # The built-in tools the page links to when the app's routes mount them:
    # [name, what it shows, default path, controller, action]. A tool is
    # found by its controller's index route, else by a GET route at its path.
    TOOLS = [["Admin", "Browse and edit your records", "/admin", "rusp_admin", "home"],
             ["Dashboard", "Requests, errors, queries and traces", "/dashboard", "rusp/dashboard", "index"],
             ["Jobs", "Queued, running and failed jobs", "/jobs", "", ""],
             ["Mail", "Previews of the mail your app sends", "/mail", "", ""]]

    SCAFFOLD = "bin/rusp generate scaffold Post title:string body:text"
    DOCS = "https://github.com/AdamMusa/rusp/tree/main/docs"
    GUIDES_MAP = "https://github.com/AdamMusa/rusp/blob/main/docs/rails-guides.md"
    GUIDES = "https://guides.rubyonrails.org/"
    DEPLOY = "https://github.com/AdamMusa/rusp/blob/main/docs/deploy.md"
    SOURCE = "https://github.com/AdamMusa/rusp"
    CHANGELOG = "https://github.com/AdamMusa/rusp/blob/main/CHANGELOG.md"
    SPONSOR = "https://github.com/sponsors/AdamMusa"

    # Routes GET / to the page when the environment is development and
    # nothing else answers / (no root route, no single-page app at /).
    #: (String, String, String) -> void
    def self.mount!(app, spinel, database)
      WELCOME_INFO[0] = app
      WELCOME_INFO[1] = spinel
      WELCOME_INFO[2] = database
      return nil unless Rusp.env.development?
      return nil if ENV["RUSP_WELCOME"] == "0"
      router = APP.router
      return nil unless router.static_route("GET", "/").nil?
      return nil unless router.spa_file.empty?
      return nil if router.spa_prefixes.include?("/")
      router.get("/", to: "rusp/welcome#show")
      WELCOME_STATE[0] = 1
      nil
    end

    def self.mounted?
      WELCOME_STATE[0] == 1
    end

    # [name, description, path] of each built-in tool the routes mount.
    #: () -> Array[Array[String]]
    def self.tools
      out = [["", "", ""]]
      out.pop
      routes = APP.router.routes
      TOOLS.each do |t|
        path = ""
        ctrl = t[3].to_s
        unless ctrl.empty?
          routes.each do |r|
            next unless path.empty? && r.verb == "GET" && r.controller_path == ctrl && r.action == t[4].to_s
            next if r.pattern.include?(":") || r.pattern.include?("*")
            path = r.pattern
          end
        end
        path = t[2].to_s if path.empty? && !APP.router.static_route("GET", t[2].to_s).nil?
        out << [t[0].to_s, t[1].to_s, path] unless path.empty?
      end
      out
    end

    #: (String) -> String
    def self.h(s)
      Rusp.escape_html(s)
    end

    # A 24px line icon.
    #: (String) -> String
    def self.icon(paths)
      "<svg width=\"22\" height=\"22\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.8\" " \
        "stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\" focusable=\"false\">#{paths}</svg>"
    end

    ARROW = "<svg class=\"arrow\" width=\"14\" height=\"14\" viewBox=\"0 0 24 24\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" " \
            "stroke-linecap=\"round\" stroke-linejoin=\"round\" aria-hidden=\"true\" focusable=\"false\"><path d=\"M7 17 17 7M9 7h8v8\"/></svg>"
    FAVICON = "/icon.svg" # (the app's own icon, public/icon.svg)

    # A command with its copy button (shown once the script runs).
    #: (String, String) -> String
    def self.command(text, label)
      "<div class=\"cmd\"><code>#{h(text)}</code>" \
        "<button type=\"button\" class=\"copy\" data-copy=\"#{h(text)}\" aria-label=\"#{h(label)}\" hidden>" \
        "<span class=\"copy-label\">Copy</span></button></div>"
    end

    ICON_SCAFFOLD = "<path d=\"m12 3-9 4.5 9 4.5 9-4.5Z\"/><path d=\"m3 12 9 4.5 9-4.5\"/><path d=\"m3 16.5 9 4.5 9-4.5\"/>"
    ICON_BOOK = "<path d=\"M2 5.5c3-1.4 6.5-1.4 10 1 3.5-2.4 7-2.4 10-1V19c-3-1.4-6.5-1.4-10 1-3.5-2.4-7-2.4-10-1Z\"/><path d=\"M12 6.5V20\"/>"
    ICON_DOCS = "<path d=\"M14 3H7a2 2 0 0 0-2 2v14a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2V8Z\"/><path d=\"M14 3v5h5\"/><path d=\"M9 13h6M9 17h4\"/>"
    ICON_COMPARE = "<path d=\"M8 3v18\"/><path d=\"M16 3v18\"/><path d=\"m4 8 4-4 4 4\"/><path d=\"m12 16 4 4 4-4\"/>"
    ICON_DEPLOY = "<path d=\"M12 15V3\"/><path d=\"m7 8 5-5 5 5\"/><path d=\"M5 15v4a2 2 0 0 0 2 2h10a2 2 0 0 0 2-2v-4\"/>"
    ICON_SOURCE = "<path d=\"m8 7-5 5 5 5\"/><path d=\"m16 7 5 5-5 5\"/><path d=\"m14 4-4 16\"/>"
    ICON_CHANGELOG = "<path d=\"M8 6h13M8 12h13M8 18h13\"/><circle cx=\"4\" cy=\"6\" r=\"1\"/><circle cx=\"4\" cy=\"12\" r=\"1\"/><circle cx=\"4\" cy=\"18\" r=\"1\"/>"
    ICON_SPONSOR = "<path d=\"M12 20s-7-4.4-9.2-9A5 5 0 0 1 12 6a5 5 0 0 1 9.2 5c-2.2 4.6-9.2 9-9.2 9Z\"/>"
    # Each built-in tool's icon, by name.
    TOOL_ICONS = { "Admin" => "<rect x=\"3\" y=\"4\" width=\"18\" height=\"16\" rx=\"2\"/><path d=\"M3 10h18M9 10v10\"/>",
                   "Dashboard" => "<path d=\"M3 12h4l3-7 4 14 3-7h4\"/>",
                   "Jobs" => "<circle cx=\"12\" cy=\"12\" r=\"9\"/><path d=\"M12 7v5l3 2\"/>",
                   "Mail" => "<rect x=\"3\" y=\"5\" width=\"18\" height=\"14\" rx=\"2\"/><path d=\"m3 7 9 6 9-6\"/>" }

    # The name, letter by letter: each letter rises in after the one before
    # it, and one moving gradient runs through all four (see .word in CSS).
    WORD = "<span class=\"l1\" aria-hidden=\"true\">R</span><span class=\"l2\" aria-hidden=\"true\">u</span>" \
           "<span class=\"l3\" aria-hidden=\"true\">s</span><span class=\"l4\" aria-hidden=\"true\">p</span>"

    # One resource card: an icon, a title and one line; a link when href is given.
    #: (String, String, String, String, String) -> String
    def self.card(icon_paths, title, line, href, extra)
      body = "<span class=\"icon\">#{icon(icon_paths)}</span><span class=\"card-text\"><span class=\"card-title\">#{h(title)}" \
             "#{href.start_with?("http") ? ARROW : ""}</span><span class=\"card-line\">#{line}</span></span>"
      if href.empty?
        "<li class=\"card card-wide\"><div class=\"card-row\">#{body}</div>#{extra}</li>\n"
      else
        rel = href.start_with?("http") ? " rel=\"noopener\"" : ""
        "<li class=\"card\"><a class=\"card-row\" href=\"#{h(href)}\"#{rel}>#{body}</a></li>\n"
      end
    end

    # The whole page.
    #: (String, String) -> String
    def self.document(nonce, port)
      app = WELCOME_INFO[0].to_s
      app = "Your app" if app.empty?
      spinel = WELCOME_INFO[1].to_s
      spinel = spinel[0, 7].to_s if spinel.length > 7
      spinel = "unknown" if spinel.empty?
      db = WELCOME_INFO[2].to_s
      db = "no database" if db.empty?
      env = Rusp.env.to_s
      n = nonce.empty? ? "" : " nonce=\"#{h(nonce)}\""
      out = +"<!doctype html>\n<html lang=\"en\">\n<head>\n<meta charset=\"utf-8\">\n"
      out << "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
      out << "<meta name=\"color-scheme\" content=\"light dark\">\n<meta name=\"robots\" content=\"noindex\">\n"
      out << "<title>#{h(app)} · Rusp</title>\n<link rel=\"icon\" href=\"#{FAVICON}\">\n"
      out << "<style#{n}>#{CSS}</style>\n</head>\n<body>\n<div class=\"page\" id=\"rusp-welcome\">\n<main class=\"wrap\">\n"
      # the name, the versions
      out << "<header class=\"hero\">\n<h1 id=\"title\" class=\"word\" aria-label=\"Rusp\">#{WORD}</h1>\n"
      out << "<dl class=\"versions\">\n"
      [["Rusp", VERSION], ["Spinel", spinel], ["Ruby", RUBY_VERSION.to_s]].each do |f|
        out << "<div><dt>#{h(f[0].to_s)}</dt><dd>#{h(f[1].to_s)}</dd></div>\n"
      end
      out << "</dl>\n<dl class=\"versions runtime\">\n"
      [["Environment", env], ["Port", port], ["Database", db]].each do |f|
        out << "<div><dt>#{h(f[0].to_s)}</dt><dd>#{h(f[1].to_s)}</dd></div>\n"
      end
      out << "</dl>\n</header>\n"
      # the welcome and the one first instruction
      out << "<section class=\"intro\" aria-labelledby=\"welcome\">\n<h2 id=\"welcome\">#{h(app)} is running.</h2>\n"
      out << "<p>To put your own page here, set a root route in <code>config/routes.rb</code>:</p>\n"
      out << "<pre class=\"snippet\"><code><span class=\"k\">Rusp</span>.routes <span class=\"k\">do</span>\n" \
             "  <span class=\"hl\">root <span class=\"s\">\"posts#index\"</span></span>\n<span class=\"k\">end</span></code></pre>\n</section>\n"
      # the resources
      out << "<section aria-labelledby=\"next\">\n<h2 id=\"next\" class=\"sr-only\">Next steps</h2>\n<ul class=\"cards\">\n"
      out << card(ICON_SCAFFOLD, "Generate a scaffold", "A model, its migration, a controller, views and tests for one resource.", "",
                  command(SCAFFOLD, "Copy the scaffold command"))
      out << card(ICON_BOOK, "Rails Guides", "Models, routes, views, jobs and mail, the way you know them.", GUIDES, "")
      out << card(ICON_DOCS, "Rusp guides", "Building, deploying, and everything Rusp adds.", DOCS, "")
      out << card(ICON_COMPARE, "What is different", "Guide by guide, the few places where Rusp differs.", GUIDES_MAP, "")
      out << card(ICON_DEPLOY, "Deploy", "One binary to your server: builds, TLS, workers and zero-downtime restarts.", DEPLOY, "")
      out << card(ICON_SOURCE, "Source code", "Rusp on GitHub: issues, discussions and pull requests.", SOURCE, "")
      out << card(ICON_CHANGELOG, "Changelog", "What is new in each release.", CHANGELOG, "")
      out << card(ICON_SPONSOR, "Sponsor Rusp", "Help keep Rusp fast and free.", SPONSOR, "")
      tools.each do |t|
        name = t[0].to_s
        out << card(TOOL_ICONS[name].to_s, name, "#{h(t[1].to_s)} <code>#{h(t[2].to_s)}</code>", t[2].to_s, "")
      end
      out << "</ul>\n</section>\n</main>\n"
      out << "<footer class=\"wrap foot\"><p>This page shows in development while <code>config/routes.rb</code> has no root route. " \
             "In production, <code>/</code> without one answers 404.</p></footer>\n"
      out << "</div>\n<p class=\"sr-only\" id=\"copy-status\" aria-live=\"polite\"></p>\n"
      out << "<script#{n}>#{SCRIPT}</script>\n</body>\n</html>\n"
      out
    end

    SCRIPT = <<~JS
      (function () {
        var status = document.getElementById("copy-status");
        function fallback(text) {
          var t = document.createElement("textarea");
          t.value = text;
          t.setAttribute("readonly", "");
          t.style.position = "fixed";
          t.style.opacity = "0";
          document.body.appendChild(t);
          t.select();
          var ok = false;
          try { ok = document.execCommand("copy"); } catch (e) { ok = false; }
          document.body.removeChild(t);
          return ok;
        }
        document.querySelectorAll("button[data-copy]").forEach(function (b) {
          var label = b.querySelector(".copy-label");
          var timer = 0;
          b.hidden = false;
          function done(ok) {
            b.setAttribute("data-state", ok ? "copied" : "failed");
            label.textContent = ok ? "Copied" : "Press Ctrl+C";
            status.textContent = ok ? "Copied to the clipboard" : "Could not copy; select the command and copy it";
            clearTimeout(timer);
            timer = setTimeout(function () { b.removeAttribute("data-state"); label.textContent = "Copy"; status.textContent = ""; }, 1800);
          }
          b.addEventListener("click", function () {
            var text = b.getAttribute("data-copy");
            if (navigator.clipboard && window.isSecureContext) {
              navigator.clipboard.writeText(text).then(function () { done(true); }, function () { done(fallback(text)); });
            } else {
              done(fallback(text));
            }
          });
        });
      })();
    JS

    CSS = <<~CSS
      :root{color-scheme:light dark;--bg:#fbf9f8;--text:#1c1917;--muted:#5f5753;--faint:#78706c;--line:#ebe5e2;--card:#fff;
      --code-bg:#f5f0ee;--accent:#be123c;--accent-soft:rgba(225,29,72,.07);--ring:#e11d48;--glow:rgba(244,63,94,.12);
      --shadow:0 1px 2px rgba(28,25,23,.04),0 6px 20px -12px rgba(28,25,23,.12)}
      @media (prefers-color-scheme:dark){:root{--bg:#0f0d0c;--text:#f5f5f4;--muted:#b4aca8;--faint:#958c88;--line:#2a2422;--card:#171413;
      --code-bg:#1d1918;--accent:#fb7185;--accent-soft:rgba(251,113,133,.1);--ring:#fb7185;--glow:rgba(244,63,94,.14);
      --shadow:0 1px 2px rgba(0,0,0,.4),0 10px 30px -18px rgba(0,0,0,.7)}}
      *,*::before,*::after{box-sizing:border-box}
      html{-webkit-text-size-adjust:100%;text-size-adjust:100%}
      body{margin:0;background:var(--bg);color:var(--text);font:16px/1.6 ui-sans-serif,system-ui,-apple-system,"Segoe UI",Roboto,"Helvetica Neue",Arial,sans-serif;-webkit-font-smoothing:antialiased}
      code,pre{font-family:ui-monospace,SFMono-Regular,"SF Mono",Menlo,Consolas,"Liberation Mono",monospace}
      a{color:var(--accent);text-underline-offset:3px}
      a:focus-visible,button:focus-visible{outline:2px solid var(--ring);outline-offset:3px;border-radius:10px}
      .sr-only{position:absolute;width:1px;height:1px;padding:0;margin:-1px;overflow:hidden;clip:rect(0,0,0,0);white-space:nowrap;border:0}
      .page{position:relative;min-height:100vh;display:flex;flex-direction:column;overflow:hidden;isolation:isolate}
      .page::before{content:"";position:absolute;z-index:-1;left:50%;top:-320px;width:1000px;height:760px;transform:translateX(-50%);background:radial-gradient(closest-side,var(--glow),transparent)}
      .wrap{width:100%;max-width:880px;margin:0 auto;padding-left:24px;padding-right:24px}
      main{flex:1}
      .hero{padding-top:88px;text-align:center}
      .word{position:relative;display:inline-block;margin:0;padding:0 .06em .1em;font-size:clamp(5rem,15vw,9rem);line-height:1;letter-spacing:-.05em;font-weight:800;
      --g:linear-gradient(90deg,#881337,#e11d48 22%,#f97316 50%,#e11d48 78%,#881337);--sheen:rgba(255,255,255,.55)}
      .word::before{content:"";position:absolute;z-index:-1;left:50%;top:55%;width:150%;height:130%;transform:translate(-50%,-50%);border-radius:50%;
      background:radial-gradient(closest-side,rgba(244,63,94,.22),transparent);animation:glow 7s ease-in-out infinite alternate}
      .word span{display:inline-block;color:transparent;background-image:linear-gradient(105deg,transparent 42%,var(--sheen) 50%,transparent 58%),var(--g);
      background-size:9em 100%,4.5em 100%;background-repeat:repeat-x;-webkit-background-clip:text;background-clip:text;
      animation:rise 1.1s cubic-bezier(.16,.84,.3,1) both,flow 8s linear infinite}
      .word .l1{--x:0em;animation-delay:.05s,0s}
      .word .l2{--x:-.62em;animation-delay:.17s,0s}
      .word .l3{--x:-1.2em;animation-delay:.29s,0s}
      .word .l4{--x:-1.68em;animation-delay:.41s,0s}
      @keyframes rise{from{opacity:0;transform:translateY(.32em) scale(.94)}to{opacity:1;transform:none}}
      @keyframes flow{from{background-position:calc(var(--x) + 3em) 0,var(--x) 0}to{background-position:calc(var(--x) - 6em) 0,calc(var(--x) - 4.5em) 0}}
      @media (prefers-color-scheme:dark){.word{--g:linear-gradient(90deg,#fb7185,#fda4af 22%,#fdba74 50%,#fda4af 78%,#fb7185);--sheen:rgba(255,255,255,.85)}
      .word::before{background:radial-gradient(closest-side,rgba(244,63,94,.2),transparent)}}
      @keyframes glow{from{opacity:.65;transform:translate(-50%,-50%) scale(.92)}to{opacity:1;transform:translate(-50%,-50%) scale(1.06)}}
      .versions{display:flex;flex-wrap:wrap;justify-content:center;gap:4px 18px;margin:14px 0 0;color:var(--muted);font:14px/1.6 ui-monospace,SFMono-Regular,Menlo,Consolas,monospace}
      .versions.runtime{margin-top:2px;color:var(--faint);font-size:13px}
      .versions div{display:flex;gap:6px}
      .versions dt{color:var(--faint)}
      .versions dd{margin:0;color:var(--text);font-weight:600}
      .versions.runtime dd{color:var(--muted);font-weight:500}
      .intro{max-width:34rem;margin:48px auto 0;text-align:center}
      .intro h2{margin:0 0 6px;font-size:1.375rem;letter-spacing:-.015em;font-weight:700}
      .intro p{margin:0;color:var(--muted);text-wrap:pretty}
      .intro p code,.card-line code,.foot code{font-size:.88em;padding:.1em .35em;border-radius:6px;background:var(--accent-soft);color:var(--text)}
      .snippet{display:inline-block;margin:18px auto 0;padding:14px 22px;border:1px solid var(--line);border-radius:12px;background:var(--code-bg);text-align:left;font-size:14.5px;line-height:1.7;overflow-x:auto;max-width:100%}
      .snippet .k{color:var(--faint)}
      .snippet .hl{color:var(--text);font-weight:600}
      .snippet .s{color:var(--accent)}
      .cards{list-style:none;display:grid;grid-template-columns:1fr 1fr;gap:16px;margin:56px 0 0;padding:0}
      .card{min-width:0;border:1px solid var(--line);border-radius:16px;background:var(--card);box-shadow:var(--shadow);transition:border-color .15s,transform .15s}
      .card:has(a:hover){border-color:color-mix(in srgb,var(--accent) 45%,var(--line))}
      .card-wide{grid-column:1/-1;padding-bottom:20px}
      .card-row{display:flex;gap:16px;align-items:flex-start;height:100%;padding:20px 22px;color:inherit;text-decoration:none;border-radius:16px}
      .card-wide .card-row{height:auto;padding-bottom:14px}
      .icon{flex:none;display:grid;place-items:center;width:40px;height:40px;border-radius:11px;background:var(--accent-soft);color:var(--accent)}
      .card-text{display:flex;flex-direction:column;gap:2px;min-width:0}
      .card-title{display:inline-flex;align-items:center;gap:6px;font-weight:650;font-size:1rem;letter-spacing:-.01em}
      .card-title .arrow{color:var(--faint)}
      .card-line{color:var(--muted);font-size:14.5px}
      .cmd{display:flex;align-items:center;gap:10px;margin:0 22px 0 78px;padding:8px 8px 8px 14px;border:1px solid var(--line);border-radius:10px;background:var(--code-bg)}
      .cmd code{flex:1;min-width:0;overflow-wrap:anywhere;font-size:13.5px;line-height:1.7}
      .copy{flex:none;padding:5px 12px;border:1px solid var(--line);border-radius:8px;background:var(--card);color:var(--text);font-family:inherit;font-size:12.5px;font-weight:600;line-height:1.4;cursor:pointer}
      .copy:hover{border-color:var(--accent);color:var(--accent)}
      .copy[data-state=copied]{border-color:#16a34a;color:#16a34a}
      .foot{padding-top:64px;padding-bottom:40px;text-align:center;color:var(--faint);font-size:13.5px}
      .foot p{margin:0 auto;max-width:40rem;text-wrap:pretty}
      @media (max-width:640px){.wrap{padding-left:16px;padding-right:16px}.hero{padding-top:56px}
      .intro{margin-top:36px}.cards{grid-template-columns:1fr;margin-top:40px;gap:12px}.card-row{padding:18px}.cmd{margin:0 18px}.foot{padding-top:48px}}
      @media (prefers-reduced-motion:reduce){*{transition:none!important}.word span,.word::before{animation:none}
      .word span{background-image:var(--g);background-size:4.5em 100%;background-position:var(--x) 0}}
    CSS
  end

  class WelcomeController < Controller
    def show
      response.headers["Cache-Control"] = "no-store"
      render html: Welcome.document(content_security_policy_nonce, (ENV["PORT"] || "3000").to_s)
    end

    # Framework controllers write the dispatch `rusp build` generates for
    # app controllers (see Controller.rusp_action_id).
    def self.rusp_action_id(name)
      name == "show" ? 0 : -1
    end

    def rusp_action(id)
      id == 0 ? show : rusp_no_action(id)
    end
  end
  CONTROLLERS["Rusp::WelcomeController"] = WelcomeController
end
