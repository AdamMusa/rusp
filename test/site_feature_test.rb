# The documentation site (site/, a Rusp app) as a black box: it builds
# with `rusp export` (which compiles bin/site with the exporter and writes
# the static site), then the binary serves the landing page, the guides,
# /search.json and a 404, every internal link of every page resolves
# (pages and #fragments), and the exported tree is complete, with working
# links, also when exported under a base path.
#
#   ruby test/site_feature_test.rb [site/bin/site]
# Without an argument the site is (re)built when its sources changed.
# Port: RUSP_TEST_PORT (default 10100..10149).
Encoding.default_external = Encoding::UTF_8
require "minitest/autorun"
require "net/http"
require "json"
require "socket"
require "tmpdir"
require "timeout"
require "uri"

ROOT = File.expand_path("..", __dir__)
SITE = File.join(ROOT, "site")
BIN = File.expand_path(ARGV.shift || File.join(SITE, "bin/site"))
OUT_DIR = Dir.mktmpdir("rusp-site")
EXPORT = File.join(OUT_DIR, "export")
EXPORT_BASED = File.join(OUT_DIR, "export-based")

def stale?(bin)
  return true unless File.exist?(bin)
  t = File.mtime(bin)
  srcs = Dir.glob(File.join(SITE, "{app,config,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*")) +
         Dir.glob(File.join(ROOT, "docs/*.md")) + [File.join(ROOT, "README.md"), File.join(ROOT, "cli/rusp.rb")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > t }
end

EXPORT_LOG = File.join(OUT_DIR, "export.log")
if BIN == File.join(SITE, "bin/site") && stale?(BIN)
  rusp = File.join(ROOT, "bin/rusp")
  system(File.join(ROOT, "cli/build.sh")) || abort("cannot build bin/rusp") unless File.exist?(rusp)
  # `rusp export` builds bin/site (with the exporter) and exports with it
  ok = system(rusp, "export", EXPORT, chdir: SITE, out: EXPORT_LOG, err: EXPORT_LOG)
  abort("rusp export failed in site/:\n" + File.read(EXPORT_LOG)) unless ok
else
  ok = system(BIN, "export", EXPORT, chdir: SITE, out: EXPORT_LOG, err: EXPORT_LOG)
  abort("site export failed:\n" + File.read(EXPORT_LOG)) unless ok
end
BASED_LOG = File.join(OUT_DIR, "export-based.log")
system(BIN, "export", EXPORT_BASED, "--base", "/rusp", chdir: SITE, out: BASED_LOG, err: BASED_LOG) ||
  abort("site export --base failed:\n" + File.read(BASED_LOG))

PORT = (ENV["RUSP_TEST_PORT"] || (10_100 + rand(50))).to_i
LOG = File.join(OUT_DIR, "server.log")
SERVER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "1", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64 },
                       [BIN, BIN], out: LOG, err: LOG, chdir: OUT_DIR)
Timeout.timeout(20) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", SERVER) rescue nil
  Process.wait(SERVER) rescue nil
end

def get(path)
  Net::HTTP.start("127.0.0.1", PORT) { |h| h.get(path) }
end

# Guide slugs, read from the site's catalog.
SLUGS = File.read(File.join(SITE, "app/helpers/guides.rb")).scan(/Guide\.new\("([\w-]+)"/).flatten
GROUPS = ["Getting started", "Basics", "Real time", "Data", "Security", "Operations", "Reference"].freeze

module Links
  # href/src/action values of a page
  def self.of(html)
    html.scan(/\s(?:href|src|action)=["']([^"']*)["']/).flatten.map { |u| u.gsub("&amp;", "&") }
  end

  def self.ids(html)
    html.scan(/\sid="([^"]+)"/).flatten
  end
end

# Every page reachable from / over internal links: path => body.
CRAWL = {}
BROKEN = []
FRAGMENTS = [] # [from, path, fragment]
queue = ["/"]
until queue.empty?
  path = queue.shift
  next if CRAWL.key?(path)
  res = get(path)
  CRAWL[path] = res.code == "200" ? res.body.to_s.force_encoding("UTF-8") : nil
  BROKEN << "#{path} (#{res.code})" unless res.code == "200"
  next unless res.code == "200" && res["Content-Type"].to_s.start_with?("text/html")
  Links.of(CRAWL[path]).each do |u|
    next unless u.start_with?("/") && !u.start_with?("//")
    target, frag = u.split("#", 2)
    target = target.split("?").first.to_s
    FRAGMENTS << [path, target.empty? ? path : target, frag] if frag && !frag.empty?
    queue << target unless target.empty? || CRAWL.key?(target)
  end
  Links.of(CRAWL[path]).each do |u|
    FRAGMENTS << [path, path, u[1..]] if u.start_with?("#") && u.size > 1
  end
end

class SiteTest < Minitest::Test
  def test_landing_page
    r = get("/")
    assert_equal "200", r.code
    body = r.body.force_encoding("UTF-8")
    assert_includes body, "Rusp is a Ruby full-stack web framework built on top of Spinel."
    ["Concurrent from the ground up", "Fault tolerant", "Real time", "Everything built in", "One native binary"].each do |point|
      assert_includes body, point
    end
    assert_includes body, "Rails you already know"
    assert_includes body, "Know Rails? Read the differences"
    assert_includes body, "Learn Rusp from the Rails Guides"
    assert_includes body, "href=\"https://guides.rubyonrails.org/\""
    ["app/models/post.rb", "app/controllers/posts_controller.rb", "app/views/posts/index.html.erb", "config/routes.rb",
     "db/migrate/20261225090000_create_posts.rb"].each { |f| assert_includes body, f }
    assert_includes body, "<span class=\"tok-fn\">gem</span> install rusp" # the install steps, from docs/installation.md, highlighted
    assert_includes body, "<span class=\"tok-kw\">class</span> <span class=\"tok-const\">Post</span>" # the sample, highlighted
    assert_includes body, File.read(File.join(ROOT, "SPINEL_VERSION")).strip[0, 12] # the pinned Spinel
    assert_includes body, "href=\"/guides\""
    assert_includes body, "href=\"https://github.com/AdamMusa/rusp\""
    assert_match(/<svg class="mark"/, body)                     # the wordmark
    assert_includes body, "class=\"theme-toggle\""
    assert_includes body, "Content-Security-Policy"
  end

  def test_guide_page
    r = get("/guides/rails-guides")
    assert_equal "200", r.code
    body = r.body.force_encoding("UTF-8")
    assert_match(%r{<h1 id="rusp-and-the-rails-guides">Rusp and the Rails Guides <a class="heading-anchor" href="#rusp-and-the-rails-guides"}, body)
    GROUPS.each { |g| assert_includes body, "<h2>#{g}</h2>" }   # the sidebar
    assert_includes body, "aria-current=\"page\">Rusp and the Rails Guides</a>"
    assert_includes body, "On this page"
    assert_includes body, "<a href=\"#active-record-basics\">Active Record Basics</a>"
    assert_includes body, "<a href=\"https://guides.rubyonrails.org/active_record_basics.html\">" # links the upstream guide
    refute_includes body, "rel=\"prev\""                              # the first guide
    assert_includes body, "rel=\"next\""
    assert_includes body, "<a href=\"/guides/getting-started\">installation.md</a>" # a link between docs, rewritten
    assert_includes body, "<a href=\"/guides/data-layer#differences-from-the-rails-guides\">"
    assert_equal "200", get("/guides/rails-guides/").code
    code = get("/guides/data-layer").body.force_encoding("UTF-8")
    assert_includes code, "<div class=\"code-block\" data-lang=\"ruby\">"
    assert_match(/<code class="language-ruby"><span class="tok-/, code) # the guide's code, highlighted
  end

  def test_every_guide_renders
    SLUGS.each do |slug|
      r = get("/guides/#{slug}")
      assert_equal "200", r.code, slug
      assert_match(/<article class="prose">\s*<h1 id=/, r.body, slug)
    end
    assert_equal 22, SLUGS.size
    assert_equal %w[rails-guides getting-started migrating], SLUGS.first(3)
    refute_includes SLUGS, "routing"
    refute_includes SLUGS, "introduction"
  end

  def test_excerpt_pages_link_fragments_to_the_whole_file
    body = get("/guides/channels-and-presence").body.force_encoding("UTF-8")
    assert_includes body, "<h1 id=\"top\">Channels and presence</h1>"
    assert_includes body, "<h2 id=\"presence\">Presence"
    article = body[/<article.*<\/article>/m].to_s
    refute_includes article, "<a href=\"#" # a section's own fragment links point at the page with the whole file
  end

  def test_search_index
    r = get("/search.json")
    assert_equal "200", r.code
    assert_match %r{\Aapplication/json}, r["Content-Type"]
    data = JSON.parse(r.body)
    pages = data["pages"]
    assert_equal SLUGS.size, pages.size
    assert_equal SLUGS.map { |s| "/guides/#{s}" }, pages.map { |p| p["url"] }
    http = pages.find { |p| p["url"] == "/guides/http-and-files" }
    assert_equal "Routing, HTTP and files", http["title"]
    assert_equal "Basics", http["group"]
    assert_includes http["headings"], ["Routing", "routing"]
    pages.each do |p|
      body = CRAWL[p["url"]]
      refute_nil body, p["url"]
      p["headings"].each { |_t, id| assert_includes Links.ids(body), id, "#{p["url"]}##{id}" }
    end
  end

  # The Benchmarks page is not on the site (docs/benchmarks.md stays in
  # the repository): no page, no link to one, nothing in the search index.
  def test_no_benchmarks_page
    assert_equal "404", get("/guides/benchmarks").code
    refute_includes SLUGS, "benchmarks"
    CRAWL.each { |path, body| refute_includes body.to_s, "/guides/benchmarks", path }
    refute_includes get("/search.json").body, "Benchmarks"
  end

  def test_not_found
    r = get("/no/such/page")
    assert_equal "404", r.code
    assert_match %r{\Atext/html}, r["Content-Type"]
    assert_includes r.body, "Page not found"
    assert_equal "404", get("/guides/no-such-guide").code
  end

  def test_no_broken_links
    assert_empty BROKEN, "internal links that do not answer 200"
    assert_operator CRAWL.size, :>=, SLUGS.size + 5
    missing = FRAGMENTS.reject { |_from, path, frag| (b = CRAWL[path]) && Links.ids(b).include?(URI.decode_www_form_component(frag)) }
    assert_empty missing.map { |f, p, fr| "#{f} -> #{p}##{fr}" }, "links to a #fragment that the page does not have"
  end

  def test_only_self_hosted_assets
    CRAWL.each do |path, body|
      next if body.nil? || !path.end_with?("/") && path.include?(".")
      body.scan(/<(?:script|link|img)\b[^>]*>/).each do |tag|
        url = tag[/\s(?:src|href)="([^"]*)"/, 1].to_s
        assert(url.start_with?("/") && !url.start_with?("//"), "#{path}: #{tag} loads something from another host")
      end
    end
    css = CRAWL.find { |p, _| p.end_with?(".css") }
    refute_nil css
    refute_match(/@import|url\(\s*["']?https?:/, css[1])
  end

  def test_export_tree
    log = File.read(EXPORT_LOG)
    assert_match(/exported \d+ files \(\d+ pages, 0 redirects\) to /, log)
    %w[index.html guides/index.html search.json 404.html .nojekyll icon.svg assets/application.css assets/site.js assets/theme.js robots.txt].each do |f|
      assert File.file?(File.join(EXPORT, f)), "missing #{f}"
    end
    SLUGS.each { |s| assert File.file?(File.join(EXPORT, "guides", s, "index.html")), "missing guides/#{s}/index.html" }
    assert_equal 1, Dir.glob(File.join(EXPORT, "assets/application-*.css")).size
    assert_equal get("/search.json").body.b, File.binread(File.join(EXPORT, "search.json"))
    assert_includes File.read(File.join(EXPORT, "404.html")), "Page not found"
    assert_equal get("/guides/rails-guides").body.b, File.binread(File.join(EXPORT, "guides/rails-guides/index.html"))
    files = Dir.glob("**/*", File::FNM_DOTMATCH, base: EXPORT).select { |f| File.file?(File.join(EXPORT, f)) }
    assert files.none? { |f| f.include?("rusp-static-export") || f.start_with?("up/") }, files.inspect
  end

  # Every local link of every exported page names a file of the export
  # (and its #fragment an id there), with and without a base path.
  def test_exported_links_resolve
    [[EXPORT, ""], [EXPORT_BASED, "/rusp"]].each do |dir, base|
      bad = []
      Dir.glob(File.join(dir, "**/*.html")).each do |file|
        html = File.read(file, encoding: "UTF-8")
        Links.of(html).each do |u|
          next unless u.start_with?("/") && !u.start_with?("//")
          unless base.empty?
            bad << "#{file}: #{u} (no base)" unless u.start_with?(base + "/")
            u = u.delete_prefix(base)
          end
          path, frag = u.split("#", 2)
          rel = path.delete_prefix("/")
          rel = rel.empty? || rel.end_with?("/") ? rel + "index.html" : (File.basename(rel).include?(".") ? rel : rel + "/index.html")
          target = File.join(dir, rel)
          if !File.file?(target)
            bad << "#{file}: #{u}"
          elsif frag && !frag.empty? && !Links.ids(File.read(target, encoding: "UTF-8")).include?(frag)
            bad << "#{file}: #{u} (no such id)"
          end
        end
      end
      assert_empty bad, "broken links in the export#{base.empty? ? "" : " under #{base}"}"
    end
    based = File.read(File.join(EXPORT_BASED, "index.html"))
    assert_match(%r{<link rel="stylesheet" href="/rusp/assets/application-[0-9a-f]{16}\.css">}, based)
    assert_match(%r{<script src="/rusp/assets/site-[0-9a-f]{16}\.js" defer>}, based)
  end
end
