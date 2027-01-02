# The development loop in the browser, under `rusp server` only (`rusp
# build` loads this file with peer.rb into the sources `rusp server` runs on
# the interpreter; a compiled build, release or `--dev`, has none of it):
#
# * An HTML request that raises gets the development error page: the
#   exception, the app's file and line with the code around it, the
#   backtrace (the app's frames first) and the suggestion the checks made
#   for that line ("did you mean 'new'?"), instead of a text dump.
# * While the app's sources don't build, or the new code doesn't boot on a
#   reload (the previous version keeps serving), every HTML page request
#   gets that error on the same page, until the next change fixes it.
# * With RUSP_LIVE_RELOAD=1 (what `rusp server` sets), every HTML page gets
#   a small script (/rusp/dev/live.js, with the response's CSP nonce). It
#   opens one WebSocket (/rusp/dev/socket, the cable protocol) and waits:
#   the server pushes {boot, state, change, files, problems} when something
#   happened -- a file saved, a reload, an error that appeared or went
#   away, what the checks found -- and nothing in between. A stylesheet
#   edit swaps the stylesheets in place; a template or Ruby edit refreshes
#   the page with Turbo 8's morphing (scroll, focus and the field being
#   typed in kept), a full reload without Turbo; a Stimulus controller edit
#   registers that controller again; an error shows its page and the next
#   good build takes it away. A live view (Rusp::Live) renders again in
#   place over its own socket, with its state, and the page's client rides
#   that socket instead of opening its own. Where no WebSocket connects,
#   the client waits on /rusp/dev/live?since=..., which the server holds
#   until something changes (or 30 s). None of it writes a request log line.
#
# The state comes from tmp/rusp_dev/, written by `rusp server`
# (cli/devloop.rb) and by the reload's boot check (Rusp.dev_reload_checked);
# `rusp server` posts /rusp/dev/notify when it changed, and the worker that
# gets it broadcasts the news to every page (and every live view).
module Rusp
  module DevLoop
    # This program's boot: a reload runs a new program, with a new value.
    BOOT = "#{Native.rusp_getpid}-#{(Time.now.to_f * 1000).to_i}"
    STATE = "tmp/rusp_dev"

    #: () -> bool
    def self.live?
      ENV["RUSP_LIVE_RELOAD"] == "1"
    end

    #: (String) -> String
    def self.read(name)
      p = File.join(STATE, name)
      File.exist?(p) ? File.read(p) : ""
    end

    # What blocks the app's pages: the sources' build error, else the
    # reload's boot error, else the errors `rusp server`'s checks found
    # (check.txt: errors only, warnings block nothing); "" when none.
    #: () -> String
    def self.blocking_kind
      return "build" if File.exist?(File.join(STATE, "build.txt"))
      return "boot" if File.exist?(File.join(STATE, "boot.txt"))
      return "check" unless check_errors.empty?
      ""
    end

    # The checks' errors: [file, line, message] each.
    #: () -> Array[Array[String]]
    def self.check_errors
      out = [[""]].first(0)
      read("check.txt").each_line do |l|
        m = l.chomp.match(/\A(.+?):(\d+):\d+: (.*) \[[^\]]+\]\z/)
        next if m.nil?
        e = [""].first(0)
        e << m[1].to_s << m[2].to_s << m[3].to_s
        out << e
      end
      out
    end

    # A request the checks' errors do not block: the files the pages load
    # (so the error page has its styles), Rusp's own paths (the live-reload
    # client and its socket among them).
    #: (String) -> bool
    def self.passes_checks?(path)
      return true if path.start_with?("/rusp/") || path.start_with?("/assets/") || path == "/favicon.ico"
      return true if !ASSETS.empty? && ASSETS.key?(path)
      !File.extname(path).empty? && !DevReload.file(path).empty?
    end

    # Changes whenever an error appears, changes or goes away.
    #: () -> String
    def self.state
      s = +""
      %w[build.txt boot.txt check.txt].each do |f|
        p = File.join(STATE, f)
        s << f << ":" << File.size(p).to_s << ":" << File.mtime(p).to_f.to_s << ";" if File.exist?(p)
      end
      s
    end

    #: () -> String
    def self.change
      read("change.txt").strip
    end

    # The page's WebSocket, the stream its news goes out on, and the one
    # live views hear it on (Rusp::LiveChannel#rusp_listen).
    SOCKET = "/rusp/dev/socket"
    STREAM = "rusp:dev"
    LIVE_STREAM = "rusp_live:rusp_dev"
    # How long /rusp/dev/live?since= waits for news before it answers anyway.
    HOLD_MS = 30_000

    # GET /rusp/dev/live: {"boot", "state", "change", "files" (what the last
    # change saved), "problems": [{file, line, message}], "sig"}; "sig" names
    # this answer (/rusp/dev/live?since=sig waits until another one).
    #: () -> String
    def self.status_json
      out = status_head
      name = sig(out)
      out << ",\"sig\":" << JSON.quote(name) << "}"
      out
    end

    # The status without its name.
    #: () -> String
    def self.status_head
      out = +"{\"boot\":" + JSON.quote(BOOT) + ",\"state\":" + JSON.quote(state) + ",\"change\":" + JSON.quote(change) + ",\"files\":["
      first = true
      read("changed.txt").each_line do |l|
        next if l.strip.empty?
        out << "," unless first
        first = false
        out << JSON.quote(l.strip)
      end
      out << "],\"problems\":["
      first = true
      read("check.txt").each_line do |l|
        m = l.chomp.match(/\A(.+?):(\d+):\d+: (.*) \[[^\]]+\]\z/)
        next if m.nil?
        out << "," unless first
        first = false
        out << "{\"file\":" << JSON.quote(m[1].to_s) << ",\"line\":" << m[2].to_s.to_i.to_s << ",\"message\":" << JSON.quote(m[3].to_s) << "}"
      end
      out << "]"
      out
    end

    # A short name for a status (FNV-1a, 32 bits, in hex).
    #: (String) -> String
    def self.sig(text)
      h = 2_166_136_261
      text.each_byte { |b| h = ((h ^ b) * 16_777_619) & 0xffffffff }
      h.to_s(16)
    end

    # The current status's name, without the rest of it.
    #: () -> String
    def self.current_sig
      sig(status_head)
    end

    # POST /rusp/dev/notify (`rusp server`, after a change to tmp/rusp_dev/):
    # this worker loads what changed, then the status goes to every page's
    # socket and the re-render to every live view, on every worker.
    #: () -> void
    def self.notify
      s = status_json
      Rusp.broadcast(STREAM, s)
      kind = change.split(" ")[1].to_s
      Rusp.broadcast(LIVE_STREAM, { "rusp_info" => { "rusp_dev" => change } }) if kind == "view" || kind == "code"
    end

    # The checks' suggestion for file:line ("" when they found nothing there).
    #: (String, Integer) -> String
    def self.problem_at(file, line)
      pre = "#{file}:#{line}:"
      read("check.txt").each_line { |l| return l.chomp.sub(/\A[^:]+:\d+:\d+: /, "").sub(/ \[[^\]]+\]\z/, "") if l.start_with?(pre) }
      ""
    end

    #: (Rusp::Request) -> bool
    def self.html_request?(request)
      request["accept"].to_s.include?("text/html")
    end

    # ---- the page --------------------------------------------------------------------

    # An app file named in a backtrace line, relative to the app ("" when
    # the line names Rusp's or a gem's file). The build's copies (tmp/rusp/x)
    # keep the app's lines: they name app/x.
    #: (String) -> Array[String]
    def self.app_frame(line)
      out = [""]
      out.pop
      m = line.strip.delete_prefix("from ").delete_prefix("rusp: ").match(/\A([^\s:]+):(\d+)(?::|\z)/)
      return out if m.nil?
      path = m[1].to_s
      root = Dir.pwd + "/"
      rel = path.start_with?(root) ? path.delete_prefix(root) : path
      rel = "app/" + rel.delete_prefix("tmp/rusp/") if rel.start_with?("tmp/rusp/controllers/", "tmp/rusp/models/", "tmp/rusp/helpers/", "tmp/rusp/jobs/", "tmp/rusp/mailers/")
      return out if rel.start_with?("/") || rel.start_with?("tmp/rusp/") || !File.file?(rel)
      out << rel << m[2].to_s
      out
    end

    # The lines around line n of file, numbered, the line itself marked.
    #: (String, Integer) -> String
    def self.excerpt(file, n)
      lines = File.read(file).split("\n", -1)
      from = n - 4
      from = 0 if from < 0
      to = n + 2
      to = lines.size - 1 if to > lines.size - 1
      out = +""
      i = from
      while i <= to
        mark = i == n - 1
        out << "<span class=\"l#{mark ? " here" : ""}\"><b>#{(i + 1).to_s.rjust(4)}</b>  #{Escape.html_copy(lines[i].to_s)}</span>"
        i += 1
      end
      out
    end

    # The development error page: title, message, the app's file and line
    # with its code, the suggestion, and the backtrace (or the raw output of
    # a failed build), as Rusp::DevErrors.debug_page draws development's
    # error pages; the live client (add_client) keeps it current.
    #: (String, String, Array[String], String, String) -> String
    def self.error_html(title, message, trace, suggestion, trace_label)
      where = ""
      code = ""
      trace.each do |t|
        f = app_frame(t)
        next if f.empty?
        where = "#{f[0]}:#{f[1]}"
        code = excerpt(f[0], f[1].to_i)
        suggestion = problem_at(f[0], f[1].to_i) if suggestion.empty?
        break
      end
      Rusp::DevErrors.debug_page(title, message, where, code, suggestion, trace.map { |t| t.gsub(Dir.pwd + "/", "") }, trace_label)
    end

    # The page for an exception's message as App#error_response gets it
    # ("Class: message\n\nbacktrace lines").
    #: (String) -> String
    def self.exception_page(msg)
      parts = msg.split("\n\n", 2)
      head = parts[0].to_s
      trace = parts[1].to_s.split("\n").map { |l| l.strip }.reject { |l| l.empty? }
      i = head.index(": ")
      title = i.nil? ? "Error" : head[0, i].to_s
      message = i.nil? ? head : head[i + 2, head.length - i - 2].to_s
      error_html(title, message, trace, "", "Backtrace")
    end

    # The page while the sources don't build or the new code doesn't boot.
    #: (String) -> String
    def self.blocking_page(kind)
      text = read(kind == "build" ? "build.txt" : "boot.txt")
      title = kind == "build" ? "The app's sources did not build" : "The new code does not boot"
      trace = [""]
      trace.pop
      first = ""
      text.each_line do |l|
        line = l.chomp.gsub(/\e\[[0-9;]*m/, "")
        next if line.strip.empty?
        trace << line
        first = line.strip if first.empty? && line.match?(/error|Error|rusp:/)
      end
      # "path:2:in '<class:X>': message (NameError)" -> "message (NameError)"; app paths relative
      first = first.sub(/\A\S+:\d+:in '[^']*': /, "").sub(/\Arusp: /, "").gsub(Dir.pwd + "/", "")
      first = "the previous version keeps serving; save a fix and this page reloads" if first.empty?
      error_html(title, first, trace, "", kind == "build" ? "Output" : "Backtrace")
    end

    # The page every request gets while the checks hold errors: each error
    # with its file, line, message (the "did you mean" suggestion in it)
    # and the lines around it.
    #: () -> String
    def self.check_page
      errs = check_errors
      n = errs.size
      code = +""
      errs.each do |e|
        code << "\n" unless code.empty?
        code << "<span class=\"l here\"><b>#{Escape.html_copy(e[0].to_s + ":" + e[1].to_s)}</b>  #{Escape.html_copy(e[2].to_s)}</span>\n"
        code << excerpt(e[0].to_s, e[1].to_s.to_i) if File.file?(e[0].to_s)
      end
      first = errs.empty? ? ["", "0", ""] : errs[0]
      title = n == 1 ? "The checks found an error" : "The checks found #{n} errors"
      Rusp::DevErrors.debug_page(title, first[2].to_s, "#{first[0]}:#{first[1]}", code,
                                 "Every request gets this page until the errors are fixed; save a fix and it reloads by itself.", [""].first(0), "")
    end

    # The same for a request that is not for a page (JSON, a script's fetch).
    #: () -> String
    def self.check_text
      out = +"The app has #{check_errors.size} check error(s); every request gets this answer until they are fixed:\n"
      check_errors.each { |e| out << "#{e[0]}:#{e[1]}: #{e[2]}\n" }
      out
    end

    # ---- the client ---------------------------------------------------------------------

    CLIENT_JS = <<~'JS'
      (function () {
        // One client per tab: a Turbo visit keeps this script's element
        // (data-turbo-permanent), and a page that runs it again (a visit
        // without Turbo's permanence) finds it running.
        if (window.RuspLive) return;
        var me = document.currentScript, d = me ? me.dataset : {};
        var live = window.RuspLive = { loops: 1, via: "", boot: d.boot || "", state: d.state || "", change: d.change || "" };
        var key = "rusp-live-scroll:" + location.pathname + location.search;
        try {
          var saved = sessionStorage.getItem(key);
          if (saved) {
            sessionStorage.removeItem(key);
            var xy = saved.split(",");
            var go = function () { window.scrollTo(+xy[0], +xy[1]); };
            go(); addEventListener("load", go);
          }
        } catch (e) {}
        function reload() {
          try { sessionStorage.setItem(key, window.scrollX + "," + window.scrollY); } catch (e) {}
          location.reload();
        }
        function box(id, css) {
          var el = document.getElementById(id);
          if (!el) { el = document.createElement("div"); el.id = id; el.style.cssText = css; document.body.appendChild(el); }
          return el;
        }
        function badge(text) {
          var el = document.getElementById("rusp-live-badge");
          if (!text) { if (el) el.remove(); return; }
          box("rusp-live-badge", "position:fixed;right:12px;bottom:12px;z-index:2147483647;background:#1f2328;color:#fff;font:13px system-ui,sans-serif;padding:6px 10px;border-radius:6px;opacity:.9").textContent = text;
        }
        var dismissed = "";
        function problems(list) {
          var el = document.getElementById("rusp-live-problems");
          var sig = JSON.stringify(list);
          if (!list.length || sig === dismissed) { if (el) el.remove(); return; }
          if (el && el.getAttribute("data-sig") === sig) return;
          el = box("rusp-live-problems", "position:fixed;left:12px;right:12px;bottom:12px;z-index:2147483646;max-height:40vh;overflow:auto;background:#fff;color:#1f2328;border:2px solid #b42318;border-radius:8px;box-shadow:0 6px 24px rgba(0,0,0,.25);font:13px/1.45 ui-monospace,monospace;padding:10px 14px");
          el.setAttribute("data-sig", sig);
          el.textContent = "";
          var head = document.createElement("div");
          head.style.cssText = "font:600 14px system-ui,sans-serif;color:#b42318;margin-bottom:6px";
          head.textContent = list.length + (list.length === 1 ? " problem" : " problems") + " in the app (rusp server's checks)";
          var x = document.createElement("button");
          x.textContent = "×"; x.title = "Hide";
          x.style.cssText = "float:right;border:0;background:none;font-size:18px;cursor:pointer";
          x.onclick = function () { dismissed = sig; el.remove(); };
          head.appendChild(x); el.appendChild(head);
          list.forEach(function (p) {
            var row = document.createElement("div");
            row.textContent = p.file + ":" + p.line + "  " + p.message;
            el.appendChild(row);
          });
        }

        // ---- what a change does to the page ------------------------------------------------

        // A stylesheet: each same-origin stylesheet again, cache-busted (served
        // from disk: no rebuild), beside the page's own <link>, whose sheet is
        // switched off once the new one loaded: the <link> elements Turbo
        // tracks (data-turbo-track) stay as they are, so a later refresh still
        // morphs instead of reloading.
        function bumpStyles() {
          document.querySelectorAll('link[rel="stylesheet"]:not([data-rusp-live])').forEach(function (l) {
            var u = new URL(l.href, location.href);
            if (u.origin !== location.origin) return;
            u.searchParams.set("rusp_live", Date.now());
            var n = document.createElement("link");
            n.rel = "stylesheet"; n.href = u.toString(); n.setAttribute("data-rusp-live", "");
            if (l.media) n.media = l.media;
            var before = [];
            for (var c = l.nextElementSibling; c && c.hasAttribute("data-rusp-live"); c = c.nextElementSibling) before.push(c);
            n.onload = n.onerror = function () {
              if (l.sheet) l.sheet.disabled = true;
              before.forEach(function (c) { c.remove(); });
            };
            (before.length ? before[before.length - 1] : l).after(n);
          });
        }
        // An image, font, icon or other file the page loads (served from disk):
        // every element that points at it fetches it again, cache-busted (its
        // fingerprinted name too: the server strips the fingerprint), and the
        // stylesheets load again for their url()s and @font-face. A script
        // reloads the page.
        function assetUrls(files) {
          var out = [];
          files.forEach(function (f) {
            var m = f.match(/^app\/assets\/[^\/]+\/(.+)$/);
            if (m) out.push("/assets/" + m[1]);
            else if (f.indexOf("public/") === 0) out.push(f.slice(6));
          });
          return out;
        }
        function bumpAssets(files) {
          var urls = assetUrls(files), t = Date.now();
          if (!urls.length) return reload();
          urls.forEach(function (u) { try { fetch(u, { cache: "reload", credentials: "same-origin" }).catch(function () {}); } catch (e) {} });
          function fresh(v) {
            var x;
            try { x = new URL(v, location.href); } catch (e) { return null; }
            if (x.origin !== location.origin) return null;
            if (urls.indexOf(x.pathname.replace(/-[0-9a-f]{16}(\.[A-Za-z0-9]+)$/, "$1")) < 0) return null;
            x.searchParams.set("rusp_live", t);
            return x.pathname + x.search + x.hash;
          }
          function attr(el, name) {
            var v = el.getAttribute(name), n = v && fresh(v);
            if (n) el.setAttribute(name, n);
          }
          function srcset(el) {
            var v = el.getAttribute("srcset");
            if (!v) return;
            var hit = false, out = v.split(",").map(function (part) {
              var bits = part.trim().split(/\s+/), n = bits[0] && fresh(bits[0]);
              if (n) { hit = true; bits[0] = n; }
              return bits.join(" ");
            });
            if (hit) el.setAttribute("srcset", out.join(", "));
          }
          document.querySelectorAll("img, source, video, audio, input[type=image]").forEach(function (el) { attr(el, "src"); attr(el, "poster"); srcset(el); });
          document.querySelectorAll("link[href]:not([rel=stylesheet])").forEach(function (el) { attr(el, "href"); });
          document.querySelectorAll("image, use").forEach(function (el) { attr(el, "href"); attr(el, "xlink:href"); });
          document.querySelectorAll("[style*='url(']").forEach(function (el) {
            var st = el.getAttribute("style"), hit = false;
            st = st.replace(/url\((['"]?)([^'")]+)\1\)/g, function (all, q, u) { var n = fresh(u); if (!n) return all; hit = true; return "url(" + q + n + q + ")"; });
            if (hit) el.setAttribute("style", st);
          });
          bumpStyles();
        }
        function scriptChange(files) {
          for (var i = 0; i < files.length; i++) {
            if (/\.(m?js|jsx|ts|tsx)$/.test(files[i]) || files[i] === "config/importmap.rb" || files[i].indexOf("vendor/javascript/") === 0) return true;
          }
          return false;
        }
        // A template or Ruby: Turbo 8's page refresh with morphing, the scroll
        // position kept; a full reload on a page without Turbo.
        var morphing = 0;
        function meta(name, value) {
          var m = document.head.querySelector('meta[name="' + name + '"]');
          if (!m) { m = document.createElement("meta"); m.name = name; document.head.appendChild(m); }
          m.content = value;
        }
        function refresh() {
          var T = window.Turbo;
          if (!T || !T.session || typeof T.session.refresh !== "function" || T.session.enabled === false) return reload();
          meta("turbo-refresh-method", "morph");
          meta("turbo-refresh-scroll", "preserve");
          morphing = Date.now();
          T.session.refresh(document.baseURI);
        }
        // (the morph leaves what the user changed: an open <details>, the
        // text typed in a field, a box ticked)
        addEventListener("turbo:before-morph-attribute", function (e) {
          if (!morphing || Date.now() - morphing > 10000 || !e.detail) return;
          var el = e.target, a = e.detail.attributeName, tag = el.tagName;
          if ((a === "open" && tag === "DETAILS") ||
              (a === "value" && (tag === "INPUT" || tag === "TEXTAREA") && el.type !== "hidden" && el.value !== el.defaultValue) ||
              (a === "checked" && tag === "INPUT" && el.checked !== el.defaultChecked)) e.preventDefault();
        });
        addEventListener("turbo:load", function () { morphing = 0; });
        addEventListener("turbo:render", function () { setTimeout(function () { morphing = 0; }, 0); });
        // A Stimulus controller: its module imported again (cache-busted, through
        // the page's import map) and registered again under its identifier; a
        // full reload for any other script, or without Stimulus on window.
        function importmap() {
          var s = document.querySelector('script[type="importmap"]');
          try { return (s && JSON.parse(s.textContent).imports) || {}; } catch (e) { return {}; }
        }
        function scripts(files) {
          var app = window.Stimulus, map = importmap(), jobs = [];
          if (!app || typeof app.register !== "function" || !files.length) return reload();
          for (var i = 0; i < files.length; i++) {
            var m = files[i].match(/^app\/javascript\/(controllers\/(.+)_controller)\.js$/);
            if (!m || !map[m[1]]) return reload();
            jobs.push(swap(app, m[2].replace(/\//g, "--").replace(/_/g, "-"), map[m[1]]));
          }
          Promise.all(jobs).catch(reload);
        }
        function swap(app, id, path) {
          var u = new URL(path, location.href);
          u.searchParams.set("rusp_live", Date.now());
          return import(u.toString()).then(function (mod) {
            if (!mod.default) throw new Error("no default export");
            if (typeof app.unload === "function") app.unload(id);
            app.register(id, mod.default);
          });
        }
        // A live view renders again over its own socket, with its state (the
        // server pushes the parts that changed); a page with live views reloads
        // for anything else.
        function liveOnly(files) {
          if (!files.length) return false;
          for (var i = 0; i < files.length; i++) {
            if (!/^app\/(live|components|views\/live|views\/components)\//.test(files[i])) return false;
          }
          return true;
        }
        function liveViews() { return !!document.querySelector("[rusp-live]"); }

        // ---- the news ------------------------------------------------------------------

        var sig = "", awaiting = false;
        function handle(s) {
          if (typeof s === "string") s = JSON.parse(s);
          if (!s || typeof s.boot !== "string") return;
          sig = s.sig || "";
          down(false);
          if (s.state !== live.state) return reload(); // an error appeared, changed or went away
          var fresh = s.change !== live.change, kind = s.change.split(" ")[1] || "", files = s.files || [];
          problems(s.problems || []);
          if (s.boot !== live.boot) {
            // the app runs a new program: after an edit, the page refreshed;
            // after a restart without one, reloaded
            live.boot = s.boot;
            if (!fresh && !awaiting) return reload();
            live.change = s.change; awaiting = false; badge("");
            if (kind === "css") bumpStyles();
            return liveViews() || scriptChange(files) ? reload() : refresh(); // (new scripts or import map: the page loads them again)
          }
          if (!fresh) return;
          live.change = s.change;
          if (kind === "css") bumpStyles();
          else if (kind === "asset") bumpAssets(files);
          else if (kind === "js") scripts(files);
          else if (kind === "view" || kind === "code") { if (!liveViews()) refresh(); else if (!liveOnly(files)) reload(); }
          else if (kind === "full") { awaiting = true; badge("Rusp: reloading the app..."); }
        }
        var downAt = 0;
        function down(yes) {
          if (!yes) { if (downAt) { downAt = 0; badge(""); } return; }
          if (!downAt) downAt = Date.now();
          else if (Date.now() - downAt > 1500) badge("Rusp: waiting for the server...");
        }

        // ---- the transport: one WebSocket; else a request the server holds --------------

        var IDENT = JSON.stringify({ channel: "Rusp::DevLiveChannel" });
        var ws = null, opened = false, probed = false, leaving = false, tries = 0, timer = 0, hideTimer = 0, polling = false, shared = false;
        function connect() {
          clearTimeout(timer); timer = 0;
          if (ws || polling || shared || document.hidden) return;
          if (window.Rusp && typeof window.Rusp.subscribe === "function" && liveViews()) {
            // the live views' socket (rusp.js) carries this page's news too
            shared = true; live.via = "rusp.js";
            window.Rusp.subscribe(IDENT, handle, function () { down(false); }, function () { down(true); });
            return;
          }
          var s;
          try { s = new WebSocket((location.protocol === "https:" ? "wss://" : "ws://") + location.host + "/rusp/dev/socket", ["actioncable-v1-json"]); } catch (e) { return poll(); }
          ws = s; live.via = "websocket";
          s.onmessage = function (e) {
            var m; try { m = JSON.parse(e.data); } catch (x) { return; }
            if (m.type === "welcome") return s.send(JSON.stringify({ command: "subscribe", identifier: IDENT }));
            if (m.type === "confirm_subscription") { opened = true; tries = 0; return; }
            if (m.type || m.message == null) return; // ping, disconnect
            handle(m.message);
          };
          s.onclose = function () {
            if (ws !== s) return;
            ws = null;
            if (document.hidden || leaving) return; // (connects again when the tab shows)
            tries++;
            down(true);
            if (!opened && tries >= 3) {
              // Never connected: once the server answers HTTP, one more try;
              // when that fails too, no WebSocket gets through (a proxy) and the
              // held request takes over.
              if (probed) return poll();
              return fetch("/rusp/dev/live", { cache: "no-store", credentials: "same-origin", headers: { Accept: "application/json" } })
                .then(function (r) { if (!r.ok) throw r; return r.json(); })
                .then(function (st) { probed = true; handle(st); connect(); })
                .catch(function () { timer = setTimeout(connect, 2000); });
            }
            timer = setTimeout(connect, Math.min(5000, 25 * Math.pow(4, tries - 1))); // 25 ms, 100 ms, 400 ms... (a reload's new process is up already)
          };
        }
        function poll() {
          if (polling) return;
          polling = true; live.via = "long-poll";
          (function next() {
            if (document.hidden) { polling = false; return; }
            fetch("/rusp/dev/live?since=" + encodeURIComponent(sig), { cache: "no-store", credentials: "same-origin", headers: { Accept: "application/json" } })
              .then(function (r) { return r.json(); })
              .then(function (s) { handle(s); next(); })
              .catch(function () { down(true); setTimeout(next, 2000); });
          })();
        }
        // A hidden tab holds no connection; showing it again catches up.
        document.addEventListener("visibilitychange", function () {
          clearTimeout(hideTimer);
          if (document.hidden) {
            hideTimer = setTimeout(function () { if (ws && document.hidden) { var s = ws; ws = null; s.close(); } }, 2000);
          } else if (live.via === "long-poll") poll();
          else connect();
        });
        // Leaving the page: no new socket on the way out; back from the
        // back/forward cache: catches up.
        addEventListener("pagehide", function () { leaving = true; });
        addEventListener("pageshow", function (e) { if (e.persisted) { leaving = false; if (live.via === "long-poll") poll(); else connect(); } });
        // (after the deferred scripts: rusp.js, whose socket a page with live
        // views shares, runs before DOMContentLoaded)
        if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", connect);
        else connect();
      })();
    JS

    # The tag pages get (before </body>): the client, with this response's
    # CSP nonce when its policy uses one.
    #: (Rusp::Response) -> String
    def self.tag(r)
      nonce = ""
      csp = r.headers[$rusp_csp_header].to_s
      if (m = csp.match(/'nonce-([^']+)'/))
        nonce = m[1].to_s
      elsif !$rusp_csp_nonce_policy.empty?
        nonce = SecureRandom.base64(16)
        r.headers[$rusp_csp_header] = $rusp_csp_nonce_policy.gsub("{{nonce}}", "nonce-" + nonce)
      end
      "<script id=\"rusp-live\" data-turbo-permanent src=\"/rusp/dev/live.js\"#{nonce.empty? ? "" : " nonce=\"#{nonce}\""} data-boot=\"#{BOOT}\" " \
        "data-state=\"#{Escape.html_copy(state)}\" data-change=\"#{Escape.html_copy(change)}\"></script>"
    end

    # A full HTML page: the client added before </body> (or at the end).
    #: (Rusp::Response) -> void
    def self.add_client(r)
      return unless r.stream.nil? && r.content_type.start_with?("text/html") && r.status >= 200 && r.status != 204 && r.status != 304
      b = r.body
      return unless b.include?("<html") || b.include?("<body") || b.include?("<!doctype") || b.include?("<!DOCTYPE")
      return if b.include?("/rusp/dev/live.js")
      t = tag(r)
      i = b.rindex("</body>")
      r.body = i.nil? ? b + t : b[0, i].to_s + t + b[i, b.length - i].to_s
    end

    #: (Integer, String, String) -> Rusp::Response
    def self.response(status, type, body)
      r = Response.new
      r.status = status
      r.content_type = type
      r.body = body
      r.headers["Cache-Control"] = "no-store"
      r
    end
  end

  # The page's socket is a cable endpoint of its own.
  APP.router.cable(DevLoop::SOCKET) if DevLoop.live?

  # After a reload's boot check (lib/rusp/server/server.rb): its output
  # (RUSP_DEV_CHECK_LOG) to the terminal, and, when the new code doesn't
  # boot, to tmp/rusp_dev/boot.txt for the browser.
  #: (bool) -> void
  def self.dev_reload_checked(ok)
    log = ENV["RUSP_DEV_CHECK_LOG"].to_s
    return if log.empty?
    out = File.exist?(log) ? File.read(log) : ""
    $stderr.print(out) unless out.empty?
    boot = File.join(DevLoop::STATE, "boot.txt")
    if ok
      File.delete(boot) if File.exist?(boot)
    else
      Dir.mkdir("tmp") unless Dir.exist?("tmp")
      Dir.mkdir(DevLoop::STATE) unless Dir.exist?(DevLoop::STATE)
      File.write(boot, out.empty? ? "the new code does not boot (see the terminal)" : out)
    end
  end

  # ---- the push: the pages' socket, the live views, the held request -------------------

  # The page's socket: answered for this machine (and RUSP_DEV_NETWORKS)
  # only, never by the app's own connection class (its `connect` may want a
  # signed-in user), and kept per socket.
  class DevLiveConnection < CableConnection
    def connect
      reject_unauthorized_connection unless Rusp.dev_client?(request)
    end

    def rusp_stateless?
      false
    end
  end

  # The page's subscription: the current status at once, then every one the
  # stream carries (DevLoop.notify). On the app's own cable path too (a page
  # with live views shares their socket), for this machine only.
  class DevLiveChannel < Channel
    def subscribed
      return reject unless Rusp.dev_client?(connection.request)
      stream_from DevLoop::STREAM
      transmit(DevLoop.status_json)
    end
  end

  # GET /rusp/dev/live?since=<sig>: held until the status is another one
  # than <sig>, or DevLoop::HOLD_MS went by; then the status.
  class DevLiveWait < BodyStream
    # @rbs @since: String
    # @rbs @until: Integer

    #: (String) -> void
    def initialize(since)
      super()
      @since = since
      @until = Native.rusp_now_ms + DevLoop::HOLD_MS
    end

    def ready?(now)
      now >= @until || DevLoop.current_sig != @since
    end

    def pump(out)
      body = DevLoop.status_json
      if @raw
        out << body
      else
        out << body.bytesize.to_s(16) << "\r\n" << body << "\r\n0\r\n\r\n"
      end
      @done = true
    end
  end

  # (the page's socket upgrades with its own connection class: see above)
  $rusp_dev_socket = false

  def self.cable_connection_build
    return DevLiveConnection.new if $rusp_dev_socket
    f = $rusp_connection_factory
    return CableConnection.new if f.nil?
    f.call
  end

  def self.channel_build(name)
    return DevLiveChannel.new if name == "Rusp::DevLiveChannel"
    f = $rusp_channel_factory
    return nil if f.nil?
    f.call(name)
  end

  class EventLoop
    alias_method :rusp_upgrade_before_dev_loop, :upgrade

    # The page's socket: its own connection object, whatever object the
    # loop shares between the app's sockets.
    def upgrade(c, req, out)
      return rusp_upgrade_before_dev_loop(c, req, out) unless req.path == DevLoop::SOCKET
      kept = @cc_shared
      @cc_shared = nil
      $rusp_dev_socket = true
      begin
        rusp_upgrade_before_dev_loop(c, req, out)
      ensure
        $rusp_dev_socket = false
        @cc_shared = kept
      end
    end

    alias_method :rusp_ws_close_before_dev_loop, :ws_close

    # (the page's socket closes without a request log line)
    def ws_close(fd)
      cc = @cc_by_fd
      $rusp_dev_socket = fd < cc.size && cc[fd].is_a?(DevLiveConnection)
      begin
        rusp_ws_close_before_dev_loop(fd)
      ensure
        $rusp_dev_socket = false
      end
    end
  end

  module RequestLog
    # As in rusp/support/request_log, without the dev loop's own sockets,
    # subscriptions and streams (the pages' live-reload client writes no
    # request log lines).
    def self.cable(kind, what, channel)
      return nil unless $rusp_rlog
      return nil if $rusp_dev_socket || channel == "Rusp::DevLiveChannel" || what == DevLoop::STREAM || what == DevLoop::LIVE_STREAM
      lvl = kind == 7 ? Logging::DEBUG : Logging::INFO
      return nil unless Logging.enabled?(lvl)
      line = case kind
             when 1 then "Started GET \"#{what}\" [WebSocket] at #{RequestLog.stamp}\nSuccessfully upgraded to WebSocket"
             when 2 then "Finished \"#{what.empty? ? "/cable" : what}\" [WebSocket] at #{RequestLog.stamp}"
             when 3 then "#{channel} is transmitting the subscription confirmation"
             when 4 then "#{channel} unsubscribed"
             when 5 then "#{channel} is streaming from #{what}"
             when 6 then "#{channel} stopped streaming from #{what}"
             when 7 then "[ActionCable] Broadcasting to #{what}"
             when 8 then "#{channel} is transmitting the subscription rejection"
             else "#{channel}##{what}"
             end
      Logging.write(lvl, line)
      nil
    end
  end

  # Live views hear the dev loop's stream from their join on; after a
  # template or method edit each renders again with its state, and its
  # socket carries only what changed (statics included, as for a new
  # client). A view that no longer renders loads its page again.
  class LiveChannel
    alias_method :rusp_join_before_dev_loop, :rusp_join
    alias_method :rusp_heard_before_dev_loop, :rusp_heard
    alias_method :rusp_fail_before_dev_loop, :rusp_fail
    alias_method :rusp_nav_before_dev_loop, :nav

    def rusp_join(token, url, legacy)
      rusp_join_before_dev_loop(token, url, legacy)
      rusp_listen(DevLoop::LIVE_STREAM) if DevLoop.live? && !@live.nil?
    end

    # (a live navigation stops the streams the previous view heard)
    def nav(data)
      rusp_nav_before_dev_loop(data)
      rusp_listen(DevLoop::LIVE_STREAM) if DevLoop.live? && !@live.nil? && !connection.rusp_closed?
    end

    def rusp_heard(info)
      return rusp_heard_before_dev_loop(info) unless info.key?("rusp_dev")
      return if @live.nil? || connection.rusp_closed?
      Rusp.dev_hot_load
      @diff.clear
      $rusp_dev_rerender = 1
      $rusp_live_push = true
      rusp_reply(nil)
      $rusp_live_push = false
      failed = $rusp_dev_rerender == 2
      $rusp_dev_rerender = 0
      transmit("[{\"redirect\":" + JSON.generate(@url) + "}]") if failed # ("": this page again)
    end

    # (a render that fails while the view renders again after an edit: the
    # page loads again instead of showing the error over the old render)
    def rusp_fail(e, where)
      return rusp_fail_before_dev_loop(e, where) if $rusp_dev_rerender == 0
      $rusp_dev_rerender = 2
      Rusp.log_error(e, where)
    end
  end
  $rusp_dev_rerender = 0 # 1 while a live view renders again after an edit, 2 once that failed

  # Loads what `rusp server` changed in place (rusp/server/dev_reload
  # redefines it).
  #: () -> void
  def self.dev_hot_load
    nil
  end

  # Under `rusp server` (the interpreter): edited templates loaded and
  # stylesheets served from disk (rusp/server/dev_reload redefines it); a
  # compiled development build answers nothing here.
  #: (Rusp::Request) -> Rusp::Response?
  def self.dev_hot(request)
    nil
  end

  class App
    alias_method :rusp_call_before_dev_loop, :call_unwatched

    def call_unwatched(request)
      path = request.path
      if DevLoop.live?
        hot = Rusp.dev_hot(request)
        return hot unless hot.nil?
      end
      if path.start_with?("/rusp/dev/") && Rusp.dev_client?(request)
        RequestLog.quiet unless $rusp_rl.nil? # (the client's polls write no request log lines)
        if path == "/rusp/dev/live"
          since = request.query_params["since"]
          r = DevLoop.response(200, "application/json", since.nil? || since != DevLoop.current_sig ? DevLoop.status_json : "")
          r.stream = DevLiveWait.new(since.to_s) unless since.nil? || since != DevLoop.current_sig
          return r
        end
        if path == "/rusp/dev/notify" && request.request_method == "POST"
          DevLoop.notify
          return DevLoop.response(204, "text/plain", "")
        end
        return DevLoop.response(200, "text/javascript; charset=utf-8", DevLoop::CLIENT_JS) if path == "/rusp/dev/live.js"
      end
      kind = DevLoop.blocking_kind
      if kind == "check" && Rusp.dev_client?(request) && !DevLoop.passes_checks?(path)
        # (as a compile error stops the app: no action runs while the checks
        # hold an error; one line in the log instead of the request's)
        RequestLog.silence unless $rusp_rl.nil?
        n = DevLoop.check_errors.size
        $stderr.write("     blocked  #{request.request_method} #{path}: #{n} check error#{n == 1 ? "" : "s"}, see above\n")
        return DevLoop.response(500, "text/plain; charset=utf-8", DevLoop.check_text) unless DevLoop.html_request?(request)
        r = DevLoop.response(500, "text/html; charset=utf-8", DevLoop.check_page)
        DevLoop.add_client(r) if DevLoop.live?
        return r
      end
      if request.request_method == "GET" && DevLoop.html_request?(request) && !path.start_with?("/rusp/") && Rusp.dev_client?(request)
        unless kind.empty? || kind == "check" || (!ASSETS.empty? && ASSETS.key?(path))
          r = DevLoop.response(500, "text/html; charset=utf-8", DevLoop.blocking_page(kind))
          DevLoop.add_client(r) if DevLoop.live?
          return r
        end
      end
      r = rusp_call_before_dev_loop(request)
      DevLoop.add_client(r) if DevLoop.live? && !r.equal?(PARKED) && !path.start_with?("/rusp/") && Rusp.dev_client?(request)
      r
    end

    alias_method :rusp_error_response_before_dev_page, :error_response

    # An HTML request that raised: the development error page.
    def error_response(code, message, request)
      if code == 500 && @show_exceptions && DevLoop.html_request?(request) && !request.wants_json? && Rusp.dev_client?(request)
        return DevLoop.response(500, "text/html; charset=utf-8", DevLoop.exception_page(message))
      end
      rusp_error_response_before_dev_page(code, message, request)
    end
  end
end
