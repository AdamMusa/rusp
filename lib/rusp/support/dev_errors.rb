# Development's error pages: what a browser on this machine sees for a
# 404, a 500 or another error status while the app shows errors
# (config.show_exceptions, on in development). The page is Rusp's error
# page (lib/rusp/support/error_pages.rb) with the details: for a 404 the
# request and the routes the app has, for a 500 the exception and its
# backtrace. `rusp build` loads this file only into development builds of
# the app (with the welcome page); release builds never carry it.
#
# Only a client that asks for HTML (a browser: Accept names text/html)
# gets the page; API clients keep the JSON error and other clients the
# plain text. A client on another machine gets what production shows
# (lib/rusp/server/peer.rb): public/500.html, without the details.
require_relative "error_pages"

module Rusp
  module DevErrors
    # Most routes the 404 page lists.
    MAX_ROUTES = 300

    # Rusp's tools at their usual paths: [path, what, mount line]. A 404
    # there names the line that mounts the tool (docs/modules.md).
    TOOLS = [["/admin", "admin panel", "mount Rusp::Admin => \"/admin\""],
             ["/dashboard", "dashboard", "mount Rusp::Dashboard => \"/dashboard\""],
             ["/jobs", "job monitor", "mount Rusp::Jobs => \"/jobs\""],
             ["/mail", "mail inbox", "mount Rusp::Mailbox => \"/mail\" if Rusp.env.development?"]]

    # The tool hint for a path ("" for other paths).
    #: (String) -> String
    def self.tool_hint(path)
      TOOLS.each do |t|
        next unless path == t[0] || path.start_with?(t[0].to_s + "/")
        return "<p class=\"hint\">Rusp's #{h(t[1].to_s)} answers here once <code>config/routes.rb</code> mounts it: " \
               "<code>#{h(t[2].to_s)}</code> (docs/modules.md).</p>\n"
      end
      ""
    end

    #: (Rusp::Request) -> bool
    def self.html?(request)
      return false if request.wants_json?
      request["accept"].to_s.include?("text/html")
    end

    #: (String) -> String
    def self.h(s)
      ErrorPages.esc(s)
    end

    # The 404's details: the request, then the routes the app has.
    #: (Rusp::Request) -> String
    def self.routes_detail(request)
      out = +"<section class=\"detail\" aria-labelledby=\"no-route\">\n<h2 id=\"no-route\">No route matches</h2>\n"
      out << "<p class=\"msg\">#{h(request.request_method.to_s)} #{h(request.path.to_s)}</p>\n"
      out << tool_hint(request.path.to_s)
      rows = +""
      n = 0
      APP.router.routes.each do |r|
        next if r.pattern.empty?
        n += 1
        next if n > MAX_ROUTES
        to = r.controller_path.empty? ? "" : "#{r.controller_path}##{r.action}"
        rows << "<tr><td>#{h(r.verb)}</td><td>#{h(r.pattern)}</td><td>#{h(to)}</td></tr>\n"
      end
      if n == 0
        out << "<p class=\"hint\">The app has no routes yet: draw them in <code>config/routes.rb</code>.</p>\n"
      else
        out << "<div class=\"scroll\"><table class=\"routes\">\n<thead><tr><th scope=\"col\">Verb</th><th scope=\"col\">Path</th>" \
               "<th scope=\"col\">Controller#Action</th></tr></thead>\n<tbody>\n#{rows}</tbody>\n</table></div>\n"
        more = n > MAX_ROUTES ? " (the first #{MAX_ROUTES} of #{n})" : ""
        out << "<p class=\"hint\">The app's routes#{more}, from <code>config/routes.rb</code>; <code>bin/rusp routes</code> lists them too. " \
               "This page shows only in development.</p>\n"
      end
      out << "</section>\n"
      out
    end

    # The 500's details: "Class: message", a blank line, the backtrace (the
    # message App#call builds while the app shows errors).
    #: (String, Rusp::Request) -> String
    def self.exception_detail(message, request)
      head = message
      trace = ""
      i = message.index("\n\n")
      unless i.nil?
        head = message[0, i].to_s
        trace = message[(i + 2)..].to_s
      end
      out = +"<section class=\"detail\" aria-labelledby=\"exception\">\n<h2 id=\"exception\">" \
             "#{h(request.request_method.to_s)} #{h(request.target.to_s)}</h2>\n<p class=\"msg\">#{h(head)}</p>\n"
      out << "<pre><code>#{trace_lines(trace)}</code></pre>\n" unless trace.strip.empty?
      out << "<p class=\"hint\">The full error is in the log. This page shows only in development, to this machine; " \
             "elsewhere the app answers with <code>public/500.html</code>.</p>\n</section>\n"
      out
    end

    # The backtrace, one frame a line: the app's own frames as paths from
    # its folder, Rusp's as rusp/..., dimmed.
    #: (String) -> String
    def self.trace_lines(trace)
      root = Dir.pwd + "/"
      out = +""
      trace.split("\n").each do |line|
        l = line.start_with?(root) ? line[root.length..].to_s : line
        i = l.index("/lib/rusp/")
        if i.nil? && !l.start_with?("tmp/rusp/")
          out << "<span class=\"app\">#{h(l)}</span>\n"
        else
          l = "rusp/" + l[(i.to_i + 10)..].to_s unless i.nil?
          out << "<span class=\"fw\">#{h(l)}</span>\n"
        end
      end
      out
    end

    # The development page for an error with its details, for any part of
    # development that has one (rusp server's error and blocking pages):
    # title (the exception's class, or what failed), message, where
    # ("app/models/post.rb:12", or ""), code_html (the lines around it,
    # already HTML: <span class="l">..</span>, the failing one also
    # "here"), a suggestion ("" for none), the backtrace or output lines
    # and their heading. A caller adds what it injects (a script) itself.
    #: (String, String, String, String, String, Array[String], String) -> String
    def self.debug_page(title, message, where, code_html, suggestion, trace, trace_label)
      # the title is the page heading already: the section says where, when known
      out = where.empty? ? +"<section class=\"detail\">\n" : +"<section class=\"detail\" aria-labelledby=\"what\">\n<h2 id=\"what\">#{h(where)}</h2>\n"
      out << "<p class=\"msg\">#{h(message)}</p>\n"
      out << "<p class=\"tip\">#{h(suggestion)}</p>\n" unless suggestion.empty?
      out << "<pre><code>#{code_html}</code></pre>\n" unless code_html.empty?
      unless trace.empty?
        out << "<h2>#{h(trace_label)}</h2>\n<pre><code>#{trace_lines(trace.join("\n"))}</code></pre>\n"
      end
      out << "<p class=\"hint\">This page shows only in development.</p>\n</section>\n"
      ErrorPages.document("500", title, "", out, "", "")
    end

    # The page for an error status, as development shows it.
    #: (Integer, String, Rusp::Request, bool) -> String
    def self.document(code, message, request, detailed)
      c = code.to_s
      p = ErrorPages.status_page(c)
      title = p[1].to_s
      text = p[2].to_s
      if title.empty?
        title = Rusp.reason_phrase(code)
        title = "Error" if title.empty?
        text = message
      end
      detail = ""
      if detailed && code == 404
        text = message == "Not Found" ? "Nothing in this app answers this address." : message
        detail = routes_detail(request)
      elsif detailed && code == 500
        text = "The action raised an exception."
        detail = exception_detail(message, request)
      elsif detailed && !p[1].to_s.empty? && !message.empty?
        text = message
      end
      ErrorPages.document(c, title, text, detail, "", "")
    end
  end

  class App
    # The error response, as an HTML page for a browser while the app shows
    # errors (development); otherwise unchanged.
    alias_method :rusp_error_response_plain, :error_response

    def error_response(code, message, request)
      r = rusp_error_response_plain(code, message, request)
      return r unless @show_exceptions && DevErrors.html?(request)
      return r unless r.content_type.start_with?("text/plain")
      detailed = code != 500 || Rusp.dev_client?(request)
      r.body = DevErrors.document(code, message, request, detailed)
      r.content_type = "text/html; charset=utf-8"
      r
    end
  end
end
