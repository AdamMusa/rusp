# Rusp's built-in tools as live views: the admin panel, the job monitor
# and the development mail inbox are each one Rusp::Live view, Rusp::ToolLive.
#
# A tool's page is rendered by its own controller, guard and all, as
# before; its layout puts the whole body inside the live root
# (ToolLive.root_open / root_close), with a signed token naming the tool.
# Once rusp.js has joined, the view in the worker that holds the socket
# renders the tool's pages itself by running them through the app, in
# process: a GET of the page's URL (or the form's POST) with the socket's
# cookies, so the same routes, constraints, before_actions, CSRF checks
# and access rules decide what it may see and do. A refused request is
# answered as before: the browser loads the URL and gets the login page,
# the 403 or the 404.
#
# What the view sends is a diff: the body is cut into blocks at closing
# tags (a table row, a list item, a card...) and each block is an item of
# one loop, so an update sends the blocks that changed and how the others
# moved; links inside the tool are live patches (the URL changes, no page
# load), GET forms (search, filters) navigate as they are typed in, POST
# forms run in place and follow their redirect, and admin forms validate
# on each change. The tools broadcast their changes (Rusp::ToolLive.changed:
# records written, jobs moving, mail delivered) and each open view renders
# again, at most once per COALESCE_MS (a later one at the loop's next
# second), unless the user is in the middle of a form.
#
# `rusp build` compiles this file in only for an app that has one of these
# tools (cli/rusp.rb: tool_live_used?).
require_relative "live_blocks"
require_relative "tool_ui"

$rusp_tool_live_loaded = true # (the admin hears of writes only with the live tools loaded: not in a db: task)
$rusp_tool_quiet_writes = false
$rusp_tool_origin = "" # the view whose form is running (its own broadcasts do not refresh it)
$rusp_tool_pending = false # a view of this worker waits for the next tick (ToolLive.tick)

module Rusp
  class Response
    # Its Set-Cookie lines (the tool view keeps them for its next request).
    #: () -> Array[String]
    def rusp_cookie_lines
      sc = @set_cookies
      return sc unless sc.nil?
      none = [""]
      none.clear
      none
    end
  end

  class App
    # Once a second: maintenance mode, then the tool views a broadcast
    # marked (ToolLive.tick).
    def tick(sec)
      @maintenance = Maintenance.read
      ToolLive.tick
    end
  end

  class ToolLive < Live
    # @rbs @tl_kind: String
    # @rbs @tl_base: String
    # @rbs @tl_url: String
    # @rbs @tl_html: String
    # @rbs @tl_title: String
    # @rbs @tl_jar: Hash[String, String]
    # @rbs @tl_head: String
    # @rbs @tl_fd: Integer
    # @rbs @tl_hold: bool
    # @rbs @tl_pending: bool
    # @rbs @tl_last: Integer
    # @rbs @tl_id: String

    MARK_OPEN = "<!--rusp-tool-->"
    MARK_CLOSE = "<!--/rusp-tool-->"
    COALESCE_MS = 250
    KINDS = %w[admin jobs mail]
    # Headers the in-process requests keep from the socket's upgrade request.
    KEEP_HEADERS = %w[host user-agent accept-language x-forwarded-for x-forwarded-proto x-forwarded-host x-real-ip origin]

    # The live root around a tool's body: `kind` is "admin", "jobs" or
    # "mail", `base` the path the tool is mounted at.
    #: (String, String) -> String
    def self.root_open(kind, base)
      t = Params.table
      t["k"] = kind
      t["b"] = base
      id = "rusp-tool"
      "<div id=\"#{id}\" rusp-live=\"Rusp::ToolLive\" rusp-token=\"#{LiveView.sign("Rusp::ToolLive", t, id)}\" rusp-main rusp-tool>#{MARK_OPEN}"
    end

    #: () -> String
    def self.root_close
      "#{MARK_CLOSE}</div>"
    end

    # The tool's <head> additions: its cable endpoint and rusp.js.
    #: (String) -> String
    def self.head_tags(base)
      "<meta name=\"action-cable-url\" content=\"#{Rusp.escape_html(base + "/cable")}\">" \
        "<script src=\"#{Rusp.escape_html(Rusp.asset_path("/rusp.js"))}\" defer></script>"
    end

    #: (String) -> String
    def self.topic(kind)
      "rusp_tool:" + kind
    end

    # Does any worker have a view of `kind` open? (Cheap: a hash lookup
    # and the hub's subscription bits.)
    #: (String) -> bool
    def self.heard?(kind)
      s = "rusp_live:" + ToolLive.topic(kind)
      l = $rusp_loop
      return l.listened?(s) if l
      base = $rusp_hub_base
      return false if base == 0
      CableNative.rusp_hub_targets(base, $rusp_hub_slot, Hub.bit(s)) != 0
    end

    # Something a tool shows changed: its open views render again (from
    # any process: a worker, the job runner). Nothing is sent when no view
    # is open.
    #: (String, String) -> void
    def self.changed(kind, what)
      return nil unless ToolLive.heard?(kind)
      Live.broadcast(ToolLive.topic(kind), { "w" => what, "o" => $rusp_tool_origin })
      nil
    end

    # ---- the view ---------------------------------------------------------------

    def mount(params)
      @tl_kind = "#{params[:k]}"
      @tl_base = "#{params[:b]}"
      @tl_url = ""
      @tl_html = ""
      @tl_title = ""
      @tl_hold = false
      @tl_pending = false
      @tl_last = 0
      @tl_id = "#{Native.rusp_getpid}-#{SecureRandom.hex(6)}"
      jar = Params.table
      r = request
      ToolLive.parse_cookies(r.header("cookie").to_s, jar)
      @tl_jar = jar
      head = +""
      KEEP_HEADERS.each do |name|
        v = r.header(name)
        head << name << ": " << v.to_s << "\r\n" unless v.nil? || v.empty?
      end
      @tl_head = head
      @tl_fd = r.fd
      @request = LIVE_REQUEST # (the upgrade request is not kept: the view keeps what it needs)
      subscribe(ToolLive.topic(@tl_kind)) if connected?
    end

    def rusp_handles_params?
      true
    end

    def rusp_dispatch(name, params)
      case name
      when "tl_get" then tl_get(params)
      when "tl_post" then tl_post(params, false)
      when "tl_validate" then tl_post(params, true)
      else nil
      end
    end

    # The URL the browser shows (after the join, a live patch, the back
    # button).
    def handle_params(params, uri)
      url = ToolLive.local(uri.to_s)
      unless tl_inside?(url)
        redirect(to: url)
        return nil
      end
      return nil if url == @tl_url && !@tl_html.empty?
      tl_show(url, false)
    end

    # A broadcast of the tool: render again, at most once per COALESCE_MS;
    # one that comes sooner marks the view and the loop's next second
    # renders it (ToolLive.tick), and not while the page holds a form's
    # answer (validation errors, what was typed).
    def handle_info(message)
      return nil if "#{message[:o]}" == @tl_id # (what this view's own form did: it shows the answer)
      if "#{message[:tick]}" == "1"
        return nil unless @tl_pending
        @tl_pending = false
      end
      return nil if @tl_hold || @tl_url.empty?
      if Native.rusp_now_ms - @tl_last < COALESCE_MS
        unless @tl_pending
          @tl_pending = true
          $rusp_tool_pending = true
        end
        return nil
      end
      $rusp_tm_quiet = true # (a refresh is not a request of the app's users)
      tl_show(@tl_url, true)
      $rusp_tm_quiet = false
      nil
    end

    # Once a second (the loop's tick, App#tick): the views of this worker
    # that a broadcast marked render again.
    def self.tick
      return nil unless $rusp_tool_pending
      $rusp_tool_pending = false
      l = $rusp_loop
      ToolLive::KINDS.each { |k| l.cable_deliver("rusp_live:" + ToolLive.topic(k), "{\"rusp_info\":{\"tick\":\"1\"}}") } unless l.nil?
      nil
    end

    # A GET form (search, filters): its URL, shown and put in the address
    # bar (replacing the entry while it is typed in).
    def tl_get(params)
      to = "#{params[:_rl_to]}"
      return nil unless tl_inside?(to)
      q = +""
      params.to_unsafe_h.each do |k, v|
        next if k.start_with?("_rl_") || k == "_target" || k == "authenticity_token"
        q << (q.empty? ? "?" : "&") << Params.escape(k) << "=" << Params.escape(v)
      end
      url = ToolLive.local(to) + q
      typed = !"#{params[:_target]}".empty?
      tl_show(url, false)
      push_patch(to: @tl_url, replace: typed) if @tl_url == url
      nil
    end

    # A POST form, run in place: a redirect inside the tool is followed
    # (and becomes the URL), one elsewhere loads; a page (validation
    # errors) is shown and held. `check`: the admin's validation on
    # change (`_rusp_validate=1`: nothing is saved).
    def tl_post(params, check)
      to = "#{params[:_rl_to]}"
      return nil unless tl_inside?(to)
      body = +""
      params.to_unsafe_h.each do |k, v|
        next if k.start_with?("_rl_") || k == "_target"
        body << "&" unless body.empty?
        body << Params.escape(k) << "=" << Params.escape(v)
      end
      body << "&_rusp_validate=1" if check
      $rusp_tool_origin = @tl_id
      res = tl_request("POST", ToolLive.local(to), body)
      $rusp_tool_origin = ""
      return nil if res.nil?
      st = res.status
      if st >= 300 && st < 400
        loc = ToolLive.local(res.headers["Location"].to_s)
        unless tl_inside?(loc)
          redirect(to: loc)
          return nil
        end
        @tl_hold = false
        tl_show(loc, false)
        push_patch(to: loc) if @tl_url == loc
        return nil
      end
      tl_take(res, @tl_url)
      @tl_hold = true if res.status < 500
      nil
    end

    # GET url through the app; shows the page, or loads the URL when the
    # answer is not a page of the tool (a refusal, a download, another
    # page). `quiet`: a refresh, which leaves a refused page alone until
    # the next action.
    #: (String, bool) -> void
    def tl_show(url, quiet)
      @tl_last = Native.rusp_now_ms
      $rusp_tool_quiet_writes = true # (what loading a page writes, a session touched, is not news)
      res = tl_show_get(url, quiet)
      $rusp_tool_quiet_writes = false
      res
    end

    #: (String, bool) -> void
    def tl_show_get(url, quiet)
      res = tl_request("GET", url, "")
      return nil if res.nil?
      st = res.status
      if st >= 300 && st < 400
        loc = ToolLive.local(res.headers["Location"].to_s)
        if tl_inside?(loc) && loc != url
          res = tl_request("GET", loc, "")
          return nil if res.nil?
          url = loc
          push_patch(to: loc, replace: true)
        else
          redirect(to: url) unless quiet
          return nil
        end
      end
      @tl_hold = false unless quiet
      unless tl_take(res, url)
        redirect(to: url) unless quiet
      end
      nil
    end

    # The page's body from a response: false when it is not one of the
    # tool's pages.
    #: (Rusp::Response, String) -> bool
    def tl_take(res, url)
      return false unless res.content_type.start_with?("text/html")
      b = res.body
      a = b.index(MARK_OPEN)
      return false if a.nil?
      a += MARK_OPEN.bytesize
      e = b.rindex(MARK_CLOSE)
      return false if e.nil? || e < a
      @tl_html = ToolLive.livened(b[a, e - a].to_s, @tl_base)
      @tl_url = url
      t1 = b.index("<title>")
      t2 = b.index("</title>")
      if !t1.nil? && !t2.nil? && t2 > t1
        title = ToolLive.unescape(b[t1 + 7, t2 - t1 - 7].to_s)
        if title != @tl_title
          @tl_title = title
          self.page_title = title
        end
      end
      true
    end

    # One request through the app, as the browser would send it: the
    # socket's headers and cookies (with what earlier answers set).
    #: (String, String, String) -> Rusp::Response?
    def tl_request(verb, url, body)
      raw = +""
      raw << @tl_head
      unless @tl_jar.empty?
        raw << "cookie: "
        first = true
        @tl_jar.each do |k, v|
          raw << "; " unless first
          raw << k << "=" << v
          first = false
        end
        raw << "\r\n"
      end
      raw << "accept: text/html\r\n"
      raw << "x-rusp-tool: 1\r\n"
      unless body.empty?
        raw << "content-type: application/x-www-form-urlencoded\r\ncontent-length: " << body.bytesize.to_s << "\r\n"
      end
      req = Request.new(verb, url, "HTTP/1.1", raw, 0, raw.bytesize, body, false)
      req.fd = @tl_fd
      res = APP.call(req)
      if res.equal?(App::PARKED) # (the database was busy: once more)
        res = APP.call(req)
        return nil if res.equal?(App::PARKED)
      end
      res.rusp_cookie_lines.each { |line| ToolLive.set_cookie(line, @tl_jar) }
      res
    end

    # Is `url` a page of this tool?
    #: (String) -> bool
    def tl_inside?(url)
      ToolLive.inside?(url, @tl_base)
    end

    def rusp_render
      @tl_html
    end

    # The body as blocks (Rusp::LiveBlocks): one loop, one slot per block.
    #: (Rusp::LiveWriter) -> void
    def rusp_diff_template(w)
      LiveBlocks.write(w, @tl_html)
    end

    # ---- text ---------------------------------------------------------------------

    # "http://host/admin/x?y" -> "/admin/x?y" (no fragment).
    #: (String) -> String
    def self.local(url)
      u = url
      sch = u.index("://")
      if sch
        slash = u.index("/", sch + 3)
        u = slash.nil? ? "/" : u[slash..].to_s
      end
      h = u.index("#")
      u = u[0, h].to_s unless h.nil?
      u
    end

    #: (String, String) -> bool
    def self.inside?(url, base)
      u = ToolLive.local(url)
      return false unless u.start_with?("/") && !u.start_with?("//")
      p = u
      q = p.index("?")
      p = p[0, q].to_s unless q.nil?
      p == base || p.start_with?(base + "/")
    end

    # Pages of the tool that are not views: downloads, the frame of a
    # mail's HTML part, sign-in and sign-out (their cookies are the
    # browser's), the admin's lookups and exports.
    #: (String) -> bool
    def self.plain?(path)
      p = path
      q = p.index("?")
      p = p[0, q].to_s unless q.nil?
      p.end_with?("/export") || p.end_with?("/lookup") || p.end_with?("/login") || p.end_with?("/logout") ||
        p.end_with?("/raw") || p.end_with?("/html") || p.include?("/attachments/") || p.end_with?("/cable") ||
        path.include?("download=1")
    end

    # The body with its links and forms made live (see the top). Links
    # that open elsewhere, downloads and multipart forms stay as they were.
    #: (String, String) -> String
    def self.livened(html, base)
      out = +""
      n = html.bytesize
      i = 0
      while i < n
        j = html.byteindex("<", i)
        if j.nil?
          out << html.byteslice(i, n - i).to_s
          break
        end
        out << html.byteslice(i, j - i).to_s
        c = html.getbyte(j + 1).to_i
        e = html.byteindex(">", j)
        if e.nil?
          out << html.byteslice(j, n - j).to_s
          break
        end
        tag = html.byteslice(j, e - j + 1).to_s
        if c == 97 && (tag.start_with?("<a ") || tag.start_with?("<a\n"))
          href = ToolLive.attr(tag, "href")
          if ToolLive.inside?(href, base) && !ToolLive.plain?(ToolLive.local(href)) && !tag.include?(" target=") &&
             !tag.include?(" download") && !tag.include?(" rusp-")
            tag = "<a rusp-patch" + tag[2..].to_s
          end
        elsif c == 102 && tag.start_with?("<form")
          tag = ToolLive.live_form(tag, base)
        end
        out << tag
        i = e + 1
      end
      out
    end

    #: (String, String) -> String
    def self.live_form(tag, base)
      return tag if tag.include?(" rusp-") || tag.include?("data-rusp-stream")
      action = ToolLive.attr(tag, "action")
      return tag if !ToolLive.inside?(action, base) || ToolLive.plain?(ToolLive.local(action))
      m = ToolLive.attr(tag, "method").downcase
      to = Rusp.escape_html(ToolLive.local(action))
      rest = tag[5..].to_s
      if tag.include?("multipart/form-data") # (files go with the page's own submit; the fields are still checked as typed)
        return tag unless tag.include?(" data-rusp-validate")
        return "<form rusp-change=\"tl_validate\" rusp-value-_rl_to=\"#{to}\"" + rest
      end
      if m == "get" || m.empty?
        return "<form rusp-submit=\"tl_get\" rusp-change=\"tl_get\" rusp-value-_rl_to=\"#{to}\"" + rest
      end
      check = tag.include?(" data-rusp-validate") ? " rusp-change=\"tl_validate\"" : ""
      "<form rusp-submit=\"tl_post\"#{check} rusp-value-_rl_to=\"#{to}\"" + rest
    end

    # An attribute's value in a tag ("" when absent), unescaped.
    #: (String, String) -> String
    def self.attr(tag, name)
      k = tag.index(" " + name + "=\"")
      return "" if k.nil?
      a = k + name.length + 3
      e = tag.index("\"", a)
      return "" if e.nil?
      ToolLive.unescape(tag[a, e - a].to_s)
    end

    # What Rusp.escape_html wrote, back.
    #: (String) -> String
    def self.unescape(s)
      return s unless s.include?("&")
      s.gsub("&quot;", "\"").gsub("&#39;", "'").gsub("&#x27;", "'").gsub("&lt;", "<").gsub("&gt;", ">").gsub("&amp;", "&")
    end

    # "a=1; b=2" into the jar.
    #: (String, Hash[String, String]) -> void
    def self.parse_cookies(header, jar)
      header.split(";").each do |pair|
        eq = pair.index("=")
        next if eq.nil?
        k = pair[0, eq].to_s.strip
        jar[k] = pair[(eq + 1)..].to_s.strip unless k.empty?
      end
      nil
    end

    # A Set-Cookie line into the jar (an expired one leaves it).
    #: (String, Hash[String, String]) -> void
    def self.set_cookie(line, jar)
      first = line.split(";").first.to_s
      eq = first.index("=")
      return nil if eq.nil?
      k = first[0, eq].to_s.strip
      return nil if k.empty?
      low = line.downcase
      if low.include?("max-age=0") || low.include?("expires=thu, 01 jan 1970")
        jar.delete(k)
      else
        jar[k] = first[(eq + 1)..].to_s.strip
      end
      nil
    end
  end
end
