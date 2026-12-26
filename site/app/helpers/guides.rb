# The guides: every page of the documentation, in sidebar order. A page
# is a whole Markdown file of the repository (docs/*.md or README.md,
# embedded by config/app.rb), or a few of their sections, picked by
# heading ("app-services.md#Presence"). Each page is rendered by
# Rusp::Markdown the first time it is asked for, then kept.
#
# Links between docs become site URLs: a file that is a whole page here
# links to that page (its #fragment kept); any other relative link points
# at the file in the GitHub repository.
class Guide
  attr_reader :slug #: String
  attr_reader :title #: String
  attr_reader :category #: String
  attr_reader :summary #: String
  attr_reader :sources #: Array[String]
  attr_reader :canonical #: String
  attr_reader :lead #: String

  # sources: "file.md" (the whole file) or "file.md#Heading" (that section)
  #: (String, String, String, String, Array[String], ?String) -> void
  def initialize(slug, title, category, summary, sources, lead = "")
    @slug = slug
    @title = title
    @category = category
    @summary = summary
    @sources = sources
    @lead = lead
    @canonical = sources.size == 1 && !sources[0].include?("#") ? sources[0] : ""
    @html = nil
    @toc = [Rusp::Markdown::Heading.new(0, "", "", "")]
    @toc.pop
  end

  def path
    "/guides/" + @slug
  end

  # The source files this page shows (for the "Source" links).
  #: () -> Array[String]
  def source_files
    out = [""]
    out.pop
    @sources.each do |s|
      f = s.split("#").first.to_s
      out << f unless out.include?(f)
    end
    out
  end

  #: () -> String
  def html
    h = @html
    return h if h
    h = Guides.render(self, @toc)
    @html = h
    h
  end

  # The level-2 and level-3 headings: the page's table of contents.
  #: () -> Array[Rusp::Markdown::Heading]
  def toc
    html
    @toc
  end
end

module Guides
  REPO = "https://github.com/AdamMusa/rusp"
  SOURCE_BASE = REPO + "/blob/main/"
  GROUPS = ["Getting started", "Basics", "Real time", "Data", "Security", "Operations", "Reference"]

  ALL = [
    Guide.new("rails-guides", "Rusp and the Rails Guides", "Getting started",
              "Learn Rusp from the Rails Guides: what differs, guide by guide, and what Rusp adds.",
              ["rails-guides.md"]),
    Guide.new("getting-started", "Installation", "Getting started",
              "Install the rusp command, set up Spinel with rusp check --fix, create an app, build it.",
              ["installation.md"]),
    Guide.new("migrating", "Moving an app to Rusp", "Getting started",
              "Bringing an existing app over: commands, files Rusp does not use, what to edit, tasks.",
              ["migrating.md"]),
    Guide.new("tooling", "Tests and the CLI", "Getting started",
              "rusp test, generators, builds, the console, credentials and logging.",
              ["tooling.md"]),
    Guide.new("views-and-frontend", "Views and frontend", "Basics",
              "Components, live components, Markdown, highlighting, Turbo, mail and assets: what differs and what is added.",
              ["views-and-frontend.md"]),
    Guide.new("http-and-files", "Routing, HTTP and files", "Basics",
              "Routing internals, uploads, storage services, middleware, streaming, signed URLs, outbound HTTP.",
              ["http-and-files.md"]),
    Guide.new("api", "APIs", "Basics",
              "API mode: CORS, tokens, versioning, rate limits, OpenAPI.",
              ["api.md"]),
    Guide.new("app-services", "Jobs, mail and services", "Basics",
              "Jobs, the scheduler, events, notifications, webhooks, feature flags, caching.",
              ["app-services.md"]),
    Guide.new("channels-and-presence", "Channels and presence", "Real time",
              "WebSocket channels on the Action Cable protocol, broadcasts across workers and servers, presence.",
              ["views-and-frontend.md#WebSocket channels",
               "app-services.md#Broadcasts across servers (database adapter)",
               "app-services.md#Presence", "api.md#WebSockets and the SPA"],
              "Rails-style channels (subscribed, stream_from, transmit, broadcast) over the Action Cable wire " \
              "protocol, so Action Cable clients connect unchanged, served by an event-loop WebSocket server that " \
              "shares broadcast frames and corks writes."),
    Guide.new("live-components", "Live components and Turbo Streams", "Real time",
              "Server-rendered components that update in place, Turbo Streams and Frames.",
              ["views-and-frontend.md#Turbo Streams and Frames", "views-and-frontend.md#Live components (Rusp::Live)"]),
    Guide.new("streaming", "Streaming and server-sent events", "Real time",
              "Streamed responses and server-sent events from a controller.",
              ["http-and-files.md#Streaming responses"]),
    Guide.new("data-layer", "Models and databases", "Data",
              "How models compile, the database engines, multiple databases, query additions, search, differences.",
              ["data-layer.md"]),
    Guide.new("caching", "Caching", "Data",
              "Fragment and page caching, Rusp.cache and its stores, HTTP caching.",
              ["caching.md"]),
    Guide.new("security", "Security", "Security",
              "The threat model, secure defaults and how each class of attack is handled.",
              ["security.md"]),
    Guide.new("accounts", "Authentication and authorization", "Security",
              "The authentication generator, OAuth, TOTP and authorization policies.",
              ["app-services.md#Authentication generator", "app-services.md#Authorization"]),
    Guide.new("deploy", "Deployment", "Operations",
              "Production settings, systemd, zero-downtime deploys, Docker, static export.",
              ["deploy.md"]),
    Guide.new("fault-tolerance", "Fault tolerance", "Operations",
              "The supervision tree: workers, the job runner, your own supervised children.",
              ["fault-tolerance.md"]),
    Guide.new("settings", "Settings", "Operations",
              "Every environment variable Rusp reads, with its default.",
              ["settings.md"]),
    Guide.new("admin", "Admin panel", "Operations",
              "Resources, pages, access rules and the audit log.",
              ["admin.md"]),
    Guide.new("telemetry-and-dashboard", "Telemetry and dashboard", "Operations",
              "Events, metrics, tracing, exporters and the operations dashboard.",
              ["telemetry-and-dashboard.md"]),
    Guide.new("integrations", "Integrations", "Operations",
              "Storage services, mail providers, Redis and how integrations are built.",
              ["integrations.md"]),
    Guide.new("contributing", "Contributing", "Reference",
              "Working on Rusp itself, reporting vulnerabilities, the license.",
              ["README.md#Contributing", "README.md#Security Vulnerabilities", "README.md#License"])
  ]

  #: () -> Array[Guide]
  def self.all
    ALL
  end

  #: (String) -> Guide?
  def self.find(slug)
    ALL.each { |g| return g if g.slug == slug }
    nil
  end

  #: (String) -> Array[Guide]
  def self.in_group(group)
    ALL.select { |g| g.category == group }
  end

  #: (Guide) -> Guide?
  def self.previous(guide)
    i = ALL.index(guide)
    i.nil? || i == 0 ? nil : ALL[i - 1]
  end

  #: (Guide) -> Guide?
  def self.following(guide)
    i = ALL.index(guide)
    i.nil? || i + 1 >= ALL.size ? nil : ALL[i + 1]
  end

  # Relative link target -> site URL, for every file that is a whole page
  # (also under docs/, as README.md links them).
  #: () -> Hash[String, String]
  def self.links
    h = Rusp::Markdown.string_table
    ALL.each do |g|
      next if g.canonical.empty?
      h[g.canonical] = g.path
      h["docs/" + g.canonical] = g.path
    end
    h
  end

  #: (String) -> String
  def self.source(file)
    Rusp.embedded_file("docs/" + file).to_s
  end

  # The level of a Markdown heading line (outside code), else 0.
  #: (String) -> Integer
  def self.heading_level(line)
    k = 0
    k += 1 while k < line.length && line[k] == "#"
    return 0 if k == 0 || k > 6
    k == line.length || line[k] == " " ? k : 0
  end

  # The section of a document under the heading with this text: its lines
  # up to the next heading of the same or a higher level, with heading
  # levels moved so that it starts at level 2.
  #: (String, String) -> String
  def self.section(src, heading)
    out = +""
    level = 0
    shift = 0
    fence = false
    src.split("\n").each do |line|
      fence = !fence if line.lstrip.start_with?("```") || line.lstrip.start_with?("~~~")
      hl = fence || line.lstrip.start_with?("```") ? 0 : heading_level(line)
      if level == 0
        if hl > 0 && line[hl, line.length - hl].to_s.strip == heading
          level = hl
          shift = 2 - hl
          out << ("#" * 2) << line[hl, line.length - hl].to_s << "\n"
        end
        next
      end
      break if hl > 0 && hl <= level
      if hl > 0
        out << ("#" * (hl + shift)) << line[hl, line.length - hl].to_s << "\n"
      else
        out << line << "\n"
      end
    end
    out
  end

  # The code of each fenced block in a section of a file.
  #: (String, String) -> Array[String]
  def self.code_blocks(file, heading)
    out = [""]
    out.pop
    cur = +""
    inside = false
    indent = 0 # a fence inside a list item is indented; so is its code
    section(source(file), heading).split("\n").each do |line|
      if line.lstrip.start_with?("```")
        out << cur if inside
        cur = +""
        inside = !inside
        indent = line.length - line.lstrip.length
      elsif inside
        k = 0
        k += 1 while k < indent && k < line.length && line[k] == " "
        cur << line[k, line.length - k].to_s << "\n"
      end
    end
    out
  end

  # The page's HTML; fills toc with its level-2 and level-3 headings.
  #: (Guide, Array[Rusp::Markdown::Heading]) -> String
  def self.render(guide, toc)
    links = Guides.links
    out = +""
    whole = !guide.canonical.empty?
    unless whole
      out << "<h1 id=\"top\">" << Rusp.escape_html(guide.title) << "</h1>\n"
      out << "<p class=\"page-lead\">" << Rusp.escape_html(guide.lead) << "</p>\n" unless guide.lead.empty?
    end
    guide.sources.each do |spec|
      hash = spec.index("#")
      file = hash.nil? ? spec : spec[0, hash].to_s
      src = source(file)
      src = section(src, spec[hash + 1, spec.length - hash - 1].to_s) unless hash.nil?
      base = file == "README.md" ? SOURCE_BASE : SOURCE_BASE + "docs/"
      doc = Rusp::Markdown::Document.new(src, links: links, base_url: base, anchors: true)
      html = doc.html
      unless whole
        # a fragment link of a section points at its id on the page that
        # has the whole file (or the file on GitHub)
        page = links[file]
        target = page.nil? ? base + file : page
        html = html.gsub("<a href=\"#", "<a href=\"" + target + "#")
      end
      if whole && !guide.lead.empty?
        # the page's lead, under the document's own title
        h1 = html.index("</h1>\n")
        lead = "<p class=\"page-lead\">" + Rusp.escape_html(guide.lead) + "</p>\n"
        html = h1.nil? ? lead + html : html[0, h1 + 6].to_s + lead + html[h1 + 6, html.length - h1 - 6].to_s
      end
      out << html
      doc.headings.each { |h| toc << h if h.level == 2 || h.level == 3 }
    end
    out
  end

  # JSON string literal (with < > & escaped, safe in any page).
  #: (String) -> String
  def self.json(s)
    out = +"\""
    s.each_char do |ch|
      case ch
      when "\"" then out << "\\\""
      when "\\" then out << "\\\\"
      when "\n" then out << "\\n"
      when "\t" then out << "\\t"
      when "<" then out << "\\u003c"
      when ">" then out << "\\u003e"
      when "&" then out << "\\u0026"
      else
        if ch.ord < 32
          out << "\\u" << ch.ord.to_s(16).rjust(4, "0")
        else
          out << ch
        end
      end
    end
    out << "\""
    out
  end

  # The search index: every page's title, group, summary and URL, with its
  # headings (text and id).
  #: () -> String
  def self.search_index
    out = +"{\"pages\":["
    ALL.each_with_index do |g, i|
      out << "," if i > 0
      out << "{\"title\":" << json(g.title) << ",\"group\":" << json(g.category) << ",\"summary\":" << json(g.summary)
      out << ",\"url\":" << json(g.path) << ",\"headings\":["
      g.toc.each_with_index do |h, k|
        out << "," if k > 0
        out << "[" << json(h.text) << "," << json(h.anchor) << "]"
      end
      out << "]}"
    end
    out << "]}"
    out
  end
end

module SearchIndex
  CACHE = [""]
  CACHE.pop

  #: () -> String
  def self.json
    CACHE << Guides.search_index if CACHE.empty?
    CACHE[0]
  end
end
