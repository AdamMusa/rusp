# Static export: the app's pages and files written out as a static site
# (GitHub Pages, any file server).
#
#   rusp export DIR [--base /PATH]        # builds the app, then runs the next line
#   bin/<app> export DIR [--base /PATH]
#
#   # config/routes.rb (or config/app.rb): the pages behind dynamic routes
#   Rusp.export_paths { Article.all.map { |a| "/articles/#{a.slug}" } }
#
# The exporter boots the app and requests, in process (no socket, the way
# integration tests do), every GET route without a :param or *glob segment,
# every path the export_paths blocks return, and every file of public/
# (under its plain and its fingerprinted name). Each HTML page and
# stylesheet it gets is scanned for links (href, src, url(...)) to paths
# of the same site, which are requested in turn, so pages only reachable by
# a link are exported too. Then:
#
#   /                  -> DIR/index.html
#   /guides            -> DIR/guides/index.html     (served at /guides/)
#   /search.json       -> DIR/search.json            (a name with an extension is kept)
#   a 404 page         -> DIR/404.html               (what the app answers for an unknown path, if HTML)
#   a redirect         -> a small HTML page that forwards to the target
#   DIR/.nojekyll      (GitHub Pages then serves every file as it is)
#
# --base /PATH is for a site served under a path (https://user.github.io/repo/):
# root-relative URLs in the HTML (href, src, action) and the CSS (url(...))
# are prefixed with it. JavaScript and JSON are written as they are.
#
# A link to a path of the site that answers 404 or an error is a broken
# link: the exporter lists each with the page that links it and exits with
# status 1, so an export doubles as a link check. Routes of Rusp itself
# (the health check, rusp/* controllers) and other verbs are not exported.
module Rusp
  $rusp_export_paths = nil

  # Rusp.export_paths { [...] }: paths the exporter requests besides the
  # static routes (the pages behind dynamic routes). One block: a later
  # call replaces it.
  def self.export_paths(&block)
    $rusp_export_paths = block
    nil
  end

  module StaticExport
    # bin/<app> export DIR [--base /PATH]
    def self.dispatch(argv)
      return unless argv[0].to_s == "export"
      dir = argv[1].to_s
      if dir.empty? || dir.start_with?("-")
        $stderr.puts "usage: #{$0} export DIR [--base /PATH]"
        exit(2)
      end
      base = ""
      i = 2
      while i < argv.size
        a = argv[i].to_s
        if a == "--base"
          base = argv[i + 1].to_s
          i += 1
        elsif a.start_with?("--base=")
          base = a.delete_prefix("--base=")
        end
        i += 1
      end
      base = "/" + base unless base.empty? || base.start_with?("/")
      base = base.delete_suffix("/")
      exit(Exporter.new(dir, base).run)
    end

    # A root-relative path of this site, without its query or fragment;
    # "" for anything else (another host, a scheme, a fragment alone).
    #: (String) -> String
    def self.local_path(url)
      u = url.strip.gsub("&amp;", "&")
      return "" unless u.start_with?("/")
      return "" if u.start_with?("//")
      h = u.index("#")
      u = u[0, h].to_s if h
      q = u.index("?")
      u = u[0, q].to_s if q
      return "" if u.empty?
      u
    end

    # The file a path is written to, relative to the output directory; ""
    # when the path cannot name a file safely ("..", NUL).
    #: (String) -> String
    def self.file_for(path)
      p = percent_decode(path)
      return "" if p.include?("\0") || p.include?("\\")
      segs = p.split("/")
      segs.each { |s| return "" if s == ".." || s == "." }
      rel = p.delete_prefix("/")
      return "index.html" if rel.empty?
      return rel + "index.html" if rel.end_with?("/")
      last = segs.last.to_s
      last.include?(".") ? rel : rel + "/index.html"
    end

    #: (String) -> String
    def self.percent_decode(s)
      return s unless s.include?("%")
      out = +"".b
      i = 0
      n = s.bytesize
      while i < n
        b = s.getbyte(i)
        if b == 37 && i + 2 < n
          h = s.byteslice(i + 1, 2).to_s
          if h.match?(/\A[0-9A-Fa-f]{2}\z/)
            out << h.to_i(16).chr
            i += 3
            next
          end
        end
        out << b.chr
        i += 1
      end
      out.force_encoding(Encoding::UTF_8)
    end

    # The values of every href="", src="" and action="" attribute of a page.
    #: (String) -> Array[String]
    def self.html_links(html)
      out = [""]
      out.pop
      ["href=", "src=", "action="].each do |attr|
        pos = 0
        while true
          k = html.index(attr, pos)
          break if k.nil?
          pos = k + attr.length
          prev = k > 0 ? html[k - 1].to_s : " "
          next unless prev == " " || prev == "\n" || prev == "\t"
          q = html[pos].to_s
          next unless q == "\"" || q == "'"
          e = html.index(q, pos + 1)
          next if e.nil?
          out << html[pos + 1, e - pos - 1].to_s
          pos = e + 1
        end
      end
      out
    end

    # The url(...) targets of a stylesheet.
    #: (String) -> Array[String]
    def self.css_links(css)
      out = [""]
      out.pop
      pos = 0
      while true
        k = css.index("url(", pos)
        break if k.nil?
        e = css.index(")", k)
        break if e.nil?
        out << css[k + 4, e - k - 4].to_s.strip.delete_prefix("\"").delete_suffix("\"").delete_prefix("'").delete_suffix("'")
        pos = e + 1
      end
      out
    end

    # Root-relative URLs prefixed with base: in attributes of HTML
    # (kind "html") or in url(...) of CSS (kind "css").
    #: (String, String, String) -> String
    def self.rebase(text, base, kind)
      return text if base.empty?
      if kind == "css"
        return text.gsub("url(/", "url(" + base + "/").gsub("url(\"/", "url(\"" + base + "/").gsub("url('/", "url('" + base + "/")
                   .gsub("url(" + base + "//", "url(//").gsub("url(\"" + base + "//", "url(\"//").gsub("url('" + base + "//", "url('//")
      end
      out = text
      [" href=", " src=", " action=", "\nhref=", "\nsrc="].each do |attr|
        ["\"", "'"].each do |q|
          out = out.gsub(attr + q + "/", attr + q + base + "/").gsub(attr + q + base + "//", attr + q + "//")
        end
      end
      out
    end

    class Page
      attr_reader :status #: Integer
      attr_reader :content_type #: String
      attr_reader :body #: String
      attr_reader :location #: String

      #: (Integer, String, String, String) -> void
      def initialize(status, content_type, body, location)
        @status = status
        @content_type = content_type
        @body = body
        @location = location
      end
    end

    class Exporter
      #: (String, String) -> void
      def initialize(dir, base)
        @dir = dir.delete_suffix("/")
        @base = base
        @queue = [""]
        @queue.pop
        @seen = { "" => true }
        @seen.delete("")
        @linked_from = { "" => "" }
        @linked_from.delete("")
        @broken = [""]
        @broken.pop
        @files = 0
        @pages = 0
        @redirects = 0
      end

      #: () -> Integer
      def run
        Rusp::APP.boot!
        Rusp.boot_database(ENV["RUSP_MIGRATE"] != "0") if Rusp.database?
        enqueue("/", "")
        Rusp::APP.router.routes.each do |r|
          next unless r.verb == "GET"
          next if r.controller_path.start_with?("rusp/")
          pat = r.pattern
          next if pat.include?(":") || pat.include?("*")
          enqueue(pat, "")
        end
        blk = $rusp_export_paths
        blk.call.each { |p| enqueue(p.to_s, "") } unless blk.nil?
        ASSETS.each_key { |k| enqueue(k.to_s, "") }
        i = 0
        while i < @queue.size
          export(@queue[i])
          i += 1
        end
        not_found_page
        write(".nojekyll", "")
        puts "exported #{@files} files (#{@pages} pages, #{@redirects} redirects) to #{@dir}#{@base.empty? ? "" : " for #{@base}/"}"
        return 0 if @broken.empty?
        $stderr.puts "#{@broken.size} broken link(s):"
        @broken.each { |b| $stderr.puts "  " + b }
        1
      end

      private

      #: (String, String) -> void
      def enqueue(path, from)
        p = path
        return if p.empty?
        key = p.length > 1 ? p.delete_suffix("/") : p
        return if @seen.key?(key)
        @seen[key] = true
        @linked_from[key] = from
        @queue << p
      end

      #: (String) -> Rusp::StaticExport::Page
      def get(path)
        raw = "GET #{path} HTTP/1.1\r\nHost: localhost\r\nAccept: text/html,*/*\r\n\r\n"
        parser = Parser.new(1 << 30, 1 << 30)
        req = parser.parse(raw.b, 0)
        return Page.new(400, "", "", "") if req.nil?
        res = Rusp::APP.call(req)
        res.materialize_stream unless res.stream.nil?
        Page.new(res.status, res.content_type.to_s, res.body.to_s, res.headers["Location"].to_s)
      end

      #: (String) -> void
      def export(path)
        file = StaticExport.file_for(path)
        key = path.length > 1 ? path.delete_suffix("/") : path
        from = @linked_from[key].to_s
        if file.empty?
          @broken << "#{path} (not a file name) linked from #{from}" unless from.empty?
          return
        end
        pg = get(path)
        st = pg.status
        if st >= 300 && st < 400
          @redirects += 1
          target = pg.location
          loc = StaticExport.local_path(target)
          enqueue(loc, path) unless loc.empty?
          href = loc.empty? ? target : @base + target
          write(file, "<!doctype html>\n<meta charset=\"utf-8\">\n<title>Redirecting</title>\n" \
                      "<meta http-equiv=\"refresh\" content=\"0; url=#{Rusp.escape_html(href)}\">\n" \
                      "<link rel=\"canonical\" href=\"#{Rusp.escape_html(href)}\">\n" \
                      "<p><a href=\"#{Rusp.escape_html(href)}\">#{Rusp.escape_html(href)}</a></p>\n")
          return
        end
        if st != 200
          if from.empty?
            $stderr.puts "skipped #{path} (status #{st})" unless st == 404 && path == "/"
          else
            @broken << "#{path} (status #{st}) linked from #{from}"
          end
          return
        end
        body = pg.body
        ct = pg.content_type
        if ct.start_with?("text/html")
          @pages += 1
          StaticExport.html_links(body).each do |u|
            l = StaticExport.local_path(u)
            enqueue(l, path) unless l.empty?
          end
          body = StaticExport.rebase(body, @base, "html")
        elsif ct.start_with?("text/css")
          StaticExport.css_links(body).each do |u|
            l = StaticExport.local_path(u)
            enqueue(l, path) unless l.empty?
          end
          body = StaticExport.rebase(body, @base, "css")
        end
        write(file, body)
      end

      # The app's answer to an unknown path, as 404.html (static hosts
      # serve it for every missing file), when it is an HTML page.
      #: () -> void
      def not_found_page
        return if @seen.key?("/404.html")
        pg = get("/rusp-static-export-missing-page")
        return unless pg.status == 404 && pg.content_type.start_with?("text/html")
        StaticExport.html_links(pg.body).each do |u|
          l = StaticExport.local_path(u)
          next if l.empty? || @seen.key?(l.length > 1 ? l.delete_suffix("/") : l)
          enqueue(l, "/404.html")
          export(l)
        end
        write("404.html", StaticExport.rebase(pg.body, @base, "html"))
      end

      #: (String, String) -> void
      def write(rel, body)
        path = @dir + "/" + rel
        mkdir_p(File.dirname(path))
        File.binwrite(path, body)
        @files += 1
      end

      #: (String) -> void
      def mkdir_p(dir)
        return if dir.empty? || Dir.exist?(dir)
        parent = File.dirname(dir)
        mkdir_p(parent) unless parent == dir
        Dir.mkdir(dir) unless Dir.exist?(dir)
      end
    end
  end
end
