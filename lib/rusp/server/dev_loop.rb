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
#   a small script (/rusp/dev/live.js, with the response's CSP nonce) that
#   asks /rusp/dev/live several times a second and reloads the page,
#   keeping its scroll position, when the app reloaded after a change, or
#   when an error appeared or went away; a template edit puts the page
#   rendered again in place and a stylesheet edit swaps the stylesheets,
#   both without a reload or a restart (rusp/server/dev_reload); what the
#   checks found (`Blog.ne`) shows in a small panel. Neither path writes a
#   request log line.
#
# The state comes from tmp/rusp_dev/, written by `rusp server`
# (cli/devloop.rb) and by the reload's boot check (Rusp.dev_reload_checked).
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
    # reload's boot error; "" when neither.
    #: () -> String
    def self.blocking_kind
      return "build" if File.exist?(File.join(STATE, "build.txt"))
      return "boot" if File.exist?(File.join(STATE, "boot.txt"))
      ""
    end

    # Changes whenever an error appears, changes or goes away.
    #: () -> String
    def self.state
      s = +""
      %w[build.txt boot.txt].each do |f|
        p = File.join(STATE, f)
        s << f << ":" << File.size(p).to_s << ":" << File.mtime(p).to_f.to_s << ";" if File.exist?(p)
      end
      s
    end

    #: () -> String
    def self.change
      read("change.txt").strip
    end

    # GET /rusp/dev/live: {"boot", "state", "change", "problems": [{file, line, message}]}.
    #: () -> String
    def self.status_json
      out = +"{\"boot\":" + JSON.quote(BOOT) + ",\"state\":" + JSON.quote(state) + ",\"change\":" + JSON.quote(change) + ",\"problems\":["
      first = true
      read("check.txt").each_line do |l|
        m = l.chomp.match(/\A(.+?):(\d+):\d+: (.*) \[[^\]]+\]\z/)
        next if m.nil?
        out << "," unless first
        first = false
        out << "{\"file\":" << JSON.quote(m[1].to_s) << ",\"line\":" << m[2].to_s.to_i.to_s << ",\"message\":" << JSON.quote(m[3].to_s) << "}"
      end
      out << "]}"
      out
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
    # the line names Rusp's or a gem's file). The build's copies (build/x)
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
      rel = "app/" + rel.delete_prefix("build/") if rel.start_with?("build/controllers/", "build/models/", "build/helpers/", "build/jobs/", "build/mailers/")
      return out if rel.start_with?("/") || rel.start_with?("build/") || !File.file?(rel)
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
    # a failed build). Its look is plain on purpose; the live client keeps
    # it current.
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
      s = +"<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>#{Escape.html_copy(title)}</title>\n<style>"
      s << "body{font:15px/1.45 system-ui,sans-serif;margin:0;color:#1f2328;background:#fff}header{background:#b42318;color:#fff;padding:18px 28px}"
      s << "h1{font-size:20px;margin:0 0 6px}header p{margin:0;font-family:ui-monospace,monospace;white-space:pre-wrap}main{padding:18px 28px}"
      s << "pre{background:#f6f8fa;border:1px solid #d0d7de;border-radius:6px;padding:10px 0;overflow:auto;font:13px/1.5 ui-monospace,monospace}"
      s << ".l{display:block;padding:0 14px}.l b{color:#8c959f;font-weight:normal}.here{background:#ffebe9}.tip{background:#ddf4ff;border:1px solid #54aeff;"
      s << "border-radius:6px;padding:10px 14px;margin:0 0 14px}.f{color:#57606a}.app{color:#1f2328;font-weight:600}h2{font-size:15px;margin:18px 0 6px}</style></head>\n<body>\n"
      s << "<header><h1>#{Escape.html_copy(title)}</h1><p>#{Escape.html_copy(message)}</p></header>\n<main>\n"
      s << "<p class=\"tip\">#{Escape.html_copy(suggestion)}</p>\n" unless suggestion.empty?
      unless where.empty?
        s << "<h2>#{Escape.html_copy(where)}</h2>\n<pre>#{code}</pre>\n"
      end
      unless trace.empty?
        s << "<h2>#{trace_label}</h2>\n<pre>"
        trace.each do |t|
          app = !app_frame(t).empty?
          s << "<span class=\"l #{app ? "app" : "f"}\">#{Escape.html_copy(t.gsub(Dir.pwd + "/", ""))}</span>"
        end
        s << "</pre>\n"
      end
      s << "</main>\n</body></html>\n"
      s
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

    # ---- the client ---------------------------------------------------------------------

    CLIENT_JS = <<~JS
      (function () {
        var me = document.currentScript, d = me ? me.dataset : {};
        var boot = d.boot || "", state = d.state || "", change = d.change || "";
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
          x.textContent = "\\u00d7"; x.title = "Hide";
          x.style.cssText = "float:right;border:0;background:none;font-size:18px;cursor:pointer";
          x.onclick = function () { dismissed = sig; el.remove(); };
          head.appendChild(x); el.appendChild(head);
          list.forEach(function (p) {
            var row = document.createElement("div");
            row.textContent = p.file + ":" + p.line + "  " + p.message;
            el.appendChild(row);
          });
        }
        // a stylesheet edit: the same stylesheets again (served from disk), no reload
        function bumpStyles() {
          document.querySelectorAll('link[rel="stylesheet"]').forEach(function (l) {
            var u = new URL(l.href, location.href);
            if (u.origin !== location.origin) return;
            u.searchParams.set("rusp_live", Date.now());
            var n = l.cloneNode(); n.href = u.toString();
            n.onload = function () { l.remove(); };
            l.parentNode.insertBefore(n, l.nextSibling);
          });
        }
        // a template edit: the page rendered again and its body put in place
        function morph() {
          var x = window.scrollX, y = window.scrollY;
          fetch(location.href, { cache: "no-store", credentials: "same-origin", headers: { Accept: "text/html" } })
            .then(function (r) { if (!r.ok) throw r; return r.text(); })
            .then(function (html) {
              var doc = new DOMParser().parseFromString(html, "text/html");
              if (doc.title) document.title = doc.title;
              document.body.replaceWith(document.adoptNode(doc.body));
              window.scrollTo(x, y);
            }).catch(reload);
        }
        var down = false;
        function poll() {
          fetch("/rusp/dev/live", { cache: "no-store", credentials: "same-origin", headers: { Accept: "application/json" } })
            .then(function (r) { return r.json(); })
            .then(function (s) {
              if (down) { down = false; badge(""); }
              if (s.state !== state) return reload();
              var fresh = s.change !== change, kind = s.change.split(" ")[1] || "";
              if (s.boot !== boot && !(fresh && (kind === "css" || kind === "view" || kind === "code"))) return reload();
              boot = s.boot; change = s.change;
              if (fresh && kind === "css") bumpStyles();
              if (fresh && (kind === "view" || kind === "code")) morph();
              problems(s.problems || []);
              setTimeout(poll, document.hidden ? 2000 : 150);
            })
            .catch(function () {
              down = true; badge("Rusp: waiting for the server...");
              setTimeout(poll, 1000);
            });
        }
        setTimeout(poll, 300);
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
      "<script src=\"/rusp/dev/live.js\"#{nonce.empty? ? "" : " nonce=\"#{nonce}\""} data-boot=\"#{BOOT}\" " \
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
        return DevLoop.response(200, "application/json", DevLoop.status_json) if path == "/rusp/dev/live"
        return DevLoop.response(200, "text/javascript; charset=utf-8", DevLoop::CLIENT_JS) if path == "/rusp/dev/live.js"
      end
      if request.request_method == "GET" && DevLoop.html_request?(request) && !path.start_with?("/rusp/") && Rusp.dev_client?(request)
        kind = DevLoop.blocking_kind
        unless kind.empty? || (!ASSETS.empty? && ASSETS.key?(path))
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
