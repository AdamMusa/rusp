# Black-box tests for the view layer against examples/ui: templates
# (content_for, partial locals, collections, components, slots, partial
# layouts, fragment caching), helpers, form builder, i18n, asset
# fingerprints, Turbo Streams (HTTP and over the WebSocket), live
# components over the cable WebSocket, mail templates and previews.
#
#   ruby test/views_feature_test.rb [examples/ui/bin/ui]
# Without an argument the example is (re)built when its sources changed.
require "minitest/autorun"
require "net/http"
require "json"
require "socket"
require "securerandom"
require "base64"
require "digest"
require "tmpdir"
require "timeout"
require "uri"
require "open3"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/ui")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/ui"))

def stale?(bin)
  return true unless File.exist?(bin)
  t = File.mtime(bin)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*")) +
         [File.join(ROOT, "cli/rusp.rb")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > t }
end

if BIN == File.join(APP_DIR, "bin/ui") && stale?(BIN)
  rusp = File.join(ROOT, "bin/rusp")
  system(File.join(ROOT, "cli/build.sh")) || abort("cannot build bin/rusp") unless File.exist?(rusp)
  system(rusp, "build", chdir: APP_DIR) || abort("rusp build failed in examples/ui")
end

PORT = (ENV["RUSP_TEST_PORT"] || (8330 + rand(60))).to_i
DIR = Dir.mktmpdir("rusp-ui")
LOG = File.join(DIR, "server.log")
# (RUSP_ELASTIC=0, RUSP_SHARED_CONNECTIONS=0: the cache tests hold one
# keep-alive connection per worker and read that worker's own copy; a
# connection moved to another worker or served by one, as a loaded machine
# has them, would read the other copy)
MASTER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "2", "DATABASE_PATH" => File.join(DIR, "ui.sqlite3"),
                         "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "z" * 64, "RUSP_MAIL_DELIVERY" => "file",
                         "RUSP_MAIL_PREVIEWS" => "1", "RUSP_HOST" => "ui.example.com", "RUSP_ELASTIC" => "0",
                         "RUSP_SHARED_CONNECTIONS" => "0" },
                       [BIN, BIN], out: LOG, err: LOG, chdir: DIR)
Timeout.timeout(10) do
  begin
    TCPSocket.new("127.0.0.1", PORT).close
  rescue Errno::ECONNREFUSED
    sleep 0.05
    retry
  end
end
Minitest.after_run do
  Process.kill("TERM", MASTER) rescue nil
  Process.wait(MASTER) rescue nil
end

# A tiny browser: keeps cookies, follows nothing automatically.
class Browser
  attr_reader :last

  def initialize
    @cookies = {}
  end

  def get(path, headers = {})
    r = Net::HTTP::Get.new(path)
    headers.each { |k, v| r[k] = v }
    req(r)
  end

  def post(path, form, headers = {})
    r = Net::HTTP::Post.new(path)
    headers.each { |k, v| r[k] = v }
    r.set_form_data(form)
    req(r)
  end

  def req(r)
    r["Cookie"] = @cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless @cookies.empty?
    res = Net::HTTP.start("127.0.0.1", PORT) { |h| h.request(r) }
    res.body.force_encoding("UTF-8") if res.body
    (res.get_fields("set-cookie") || []).each do |c|
      k, v = c.split(";").first.split("=", 2)
      v.to_s.empty? ? @cookies.delete(k) : @cookies[k] = v
    end
    @last = res
  end

  def cookie_header
    @cookies.map { |k, v| "#{k}=#{v}" }.join("; ")
  end

  def token(path = "/")
    get(path).body[/name="csrf-token" content="([^"]+)"/, 1]
  end
end

def get(path)
  r = Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}#{path}"))
  r.body.force_encoding("UTF-8") if r.body
  r
end

# The text of the element with the given id (first match, tags kept).
def by_id(html, id)
  html.force_encoding("UTF-8")[/<(\w+) id="#{Regexp.escape(id)}"[^>]*>(.*?)<\/\1>/m, 2].to_s.strip
end

# A minimal RFC 6455 client speaking the actioncable-v1-json subprotocol.
class WSClient
  def initialize(path = "/cable", cookie: nil)
    @sock = TCPSocket.new("127.0.0.1", PORT)
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    extra = cookie ? "Cookie: #{cookie}\r\n" : ""
    @sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n#{extra}" \
                "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n")
    @status = @sock.gets("\r\n")
    nil while (l = @sock.gets("\r\n")) && l != "\r\n"
    @buf = +"".b
  end

  def status; @status.to_s.split(" ")[1].to_i; end

  def send_frame(text)
    payload = text.b
    mask = SecureRandom.random_bytes(4).bytes
    f = [0x81].pack("C")
    n = payload.bytesize
    f << (n < 126 ? [0x80 | n].pack("C") : (n < 65_536 ? [0x80 | 126, n].pack("Cn") : [0x80 | 127, n].pack("CQ>")))
    f << mask.pack("C*")
    f << payload.bytes.each_with_index.map { |b, i| b ^ mask[i % 4] }.pack("C*")
    @sock.write(f)
  end

  def json(obj) = send_frame(JSON.generate(obj))

  def read_frame(timeout = 3)
    Timeout.timeout(timeout) do
      need = lambda do |n|
        @buf << @sock.readpartial(65_536).b while @buf.bytesize < n
      end
      need.call(2)
      b0, b1 = @buf.byteslice(0, 2).bytes
      len = b1 & 0x7f
      hdr = 2
      if len == 126
        need.call(4)
        len = @buf.byteslice(2, 2).unpack1("n")
        hdr = 4
      elsif len == 127
        need.call(10)
        len = @buf.byteslice(2, 8).unpack1("Q>")
        hdr = 10
      end
      need.call(hdr + len)
      payload = @buf.byteslice(hdr, len)
      @last_frame_size = len
      @buf = @buf.byteslice(hdr + len, @buf.bytesize - hdr - len) || +"".b
      [b0 & 0x0f, payload.force_encoding("UTF-8")]
    end
  rescue Timeout::Error, EOFError, Errno::ECONNRESET
    nil
  end

  # Next cable message that is not a ping/welcome.
  def message(timeout = 10) # generous: suites run on loaded machines
    deadline = Time.now + timeout
    while Time.now < deadline
      f = read_frame(deadline - Time.now)
      return nil if f.nil?
      next unless f[0] == 1
      @last_raw = f[1]
      m = JSON.parse(f[1])
      # (a live view's reply in the short form its join asked for: [n, data])
      return { "identifier" => JSON.generate(channel: "Live", n: m[0]), "message" => m[1] } if m.is_a?(Array)
      next if m["type"] == "ping" || m["type"] == "welcome"
      return m
    end
    nil
  end

  def subscribe(identifier)
    id = JSON.generate(identifier)
    json(command: "subscribe", identifier: id)
    [id, message]
  end

  # A live component sends its first render from `subscribed`, so it may
  # arrive before the confirmation: answers [id, confirm, first render].
  def subscribe_live(identifier)
    id, a = subscribe(identifier)
    return [id, a, nil] if a.nil? || a["type"] == "reject_subscription"
    b = message
    a["type"] ? [id, a, b] : [id, b, a]
  end

  def perform(id, data)
    json(command: "message", identifier: id, data: JSON.generate(data))
  end

  attr_reader :last_frame_size, :last_raw

  # Joins a live view as rusp.js does: a short identifier, then the token
  # in a message. Answers [identifier, the first render].
  def live_join(token, url = "http://ui.example.com/live", flash: nil, short: false, held: nil)
    @live_n = (@live_n || 0) + 1
    id = JSON.generate(channel: "Live", n: @live_n)
    json(command: "subscribe", identifier: id)
    j = { action: "j", t: token, u: url }
    j[:f] = flash if flash
    j[:s] = 1 if short
    j[:h] = held if held
    json([@live_n, j])
    m = message
    m = message if m && m["type"] == "confirm_subscription"
    [id, m && m["message"]]
  end

  # One live message and its reply (every live message gets exactly one).
  # Joined as rusp.js joins: in the short form rusp.js sends, [n, data].
  def live(id, data)
    n = JSON.parse(id)["n"]
    n ? json([n, data]) : perform(id, data)
    m = message
    m && m["message"]
  end

  def close
    @sock.close
  rescue IOError
    nil
  end
end

# config/importmap.rb: ES modules from app/javascript and vendor/javascript,
# fingerprinted, in an import map.
class ImportmapTest < Minitest::Test
  def test_import_map_preloads_and_entry_point
    html = get("/importmap").body
    map = html[%r{<script type="importmap" data-turbo-track="reload">(.*?)</script>}m, 1]
    refute_nil map, html[0, 600]
    imports = JSON.parse(map)["imports"]
    assert_match %r{\A/assets/application-\h{16}\.js\z}, imports["application"]
    assert_match %r{\A/turbo\.min-\h{16}\.js\z}, imports["@hotwired/turbo"]
    assert_match %r{\A/assets/controllers/hello-\h{16}\.js\z}, imports["controllers/hello"]
    assert_match %r{\A/assets/controllers/index-\h{16}\.js\z}, imports["controllers"], "index.js is the directory's name"
    assert_match %r{\A/assets/confetti-\h{16}\.js\z}, imports["confetti"]
    assert_includes html, %(<link rel="modulepreload" href="#{imports["application"]}">)
    refute_includes html, %(<link rel="modulepreload" href="#{imports["confetti"]}">), "preload: false"
    assert_includes html, %(<script type="module">import "application"</script>)
    js = get(imports["application"])
    assert_equal "200", js.code
    assert_match(/javascript/, js["content-type"])
    assert_match "immutable", js["cache-control"]
    assert_includes js.body, %(import { greet } from "controllers/hello")
    # relative and bare paths of the modules are served unfingerprinted too
    assert_includes get("/assets/controllers/hello.js").body, "export function greet"
  end
end

class TemplatesTest < Minitest::Test
  def page
    @page ||= get("/helpers").body
  end

  def test_content_for_and_yield_in_layout
    assert_includes page, "<title>Helpers · Rusp UI</title>"
    assert_includes get("/").body, "<title>Rusp UI · Rusp UI</title>"
  end

  def test_partials_with_arbitrary_and_strict_locals
    badges = by_id(page, "badges")
    assert_includes badges, '<span class="badge badge-success">New</span>'
    assert_includes badges, '<span class="badge badge-neutral">Plain</span>', "strict-locals default"
  end

  def test_collection_shorthand_infers_partial_and_counts
    list = by_id(page, "collection")
    assert_match(/<li id="product_\d+" class="odd">0\. Rails Atlas — \$1,234\.50 · 1\.18 MB<\/li>/, list)
    assert_match(/class="even">1\. Ruby Handbook — \$39\.50 · 2\.38 MB/, list)
    assert_match(/class="odd">2\. Spinel Quest — \$19\.99 · 123 Bytes/, list)
  end

  def test_collection_with_as_and_spacer
    assert_equal "<i>x#0</i>\n<b>|</b>\n<i>y#1</i>\n<b>|</b>\n<i>z#2</i>", by_id(page, "as-spacer")
  end

  def test_partial_component_with_block_and_slot
    assert_includes page, '<div class="panel"><h3>Panel</h3><div class="panel-body">Panel body</div><footer>Panel footer</footer></div>'
  end

  def test_class_component_with_slot
    card = page[/<div class="card card-warn">.*?<\/div>\s*<\/div>/m].to_s
    assert_includes card, "<h3>Card</h3>"
    assert_includes card, '<div class="card-body">Card body</div>'
    assert_includes card, '<div class="card-actions"><button>OK</button></div>'
  end

  def test_render_layout_block
    assert_includes page, '<div class="boxed"><em>Boxed</em> inside the box</div>'
  end

  def test_fragment_cache
    Net::HTTP.start("127.0.0.1", PORT) do |h| # one keep-alive connection: one worker, one cache
      a = by_id(h.get("/helpers?stamp=c1").body, "cached")
      sleep 0.01
      b = by_id(h.get("/helpers?stamp=c1").body, "cached")
      c = by_id(h.get("/helpers?stamp=c2").body, "cached")
      assert_match(/\A\d+\z/, a)
      assert_equal a, b, "second render served from the fragment cache"
      refute_equal a, c, "a different key renders again"
    end
  end

  # Cookies of one viewer, sent over a shared keep-alive connection (one
  # worker, so one memory store).
  class Jar
    def initialize
      @c = {}
    end

    def header
      @c.map { |k, v| "#{k}=#{v}" }.join("; ")
    end

    def take(res)
      (res.get_fields("set-cookie") || []).each do |c|
        k, v = c.split(";").first.split("=", 2)
        v.to_s.empty? ? @c.delete(k) : @c[k] = v
      end
    end
  end

  def on(h, path, jar, form = nil)
    r = form ? Net::HTTP::Post.new(path) : Net::HTTP::Get.new(path)
    r.set_form_data(form) if form
    r["Cookie"] = jar.header unless jar.header.empty?
    res = h.request(r)
    jar.take(res)
    (+res.body.to_s).force_encoding("UTF-8")
  end

  def p_at(body, id)
    body[/<p data-id="#{id}" data-at="(\d+)">/, 1]
  end

  def li_at(body, id)
    body[/<li data-id="#{id}" data-at="(\d+)">/, 1]
  end

  # Nested blocks: a product's edit touches its category (belongs_to
  # touch: true), so the outer block renders again while the other
  # product's inner block and list item come from the cache; two edits in
  # the same second both show (versions to the microsecond).
  def test_nested_fragments_and_cached_collection_follow_edits
    Net::HTTP.start("127.0.0.1", PORT) do |h|
      jar = Jar.new
      b1 = on(h, "/fragments", jar)
      ids = b1.scan(/<p data-id="(\d+)"/).flatten.uniq # (other tests may add products to the category)
      assert_operator ids.size, :>=, 2
      original = b1[/<p data-id="#{ids[1]}" data-at="\d+">([^<]*)</, 1]
      b2 = on(h, "/fragments", jar)
      outer = b2[/<h2 data-at="(\d+)"/, 1]
      assert_equal b1[/<h2 data-at="(\d+)"/, 1], outer, "the outer block is kept"
      assert_equal li_at(b1, ids[1]), li_at(b2, ids[1]), "the list item is kept"
      tok = b2[/name="viewer-token" content="([^"]+)"/, 1]
      begin
        2.times do |n|
          name = "Renamed #{n} #{SecureRandom.hex(2)}"
          on(h, "/fragments/rename", jar, "id" => ids[1], "name" => name, "authenticity_token" => tok)
          b3 = on(h, "/fragments", jar)
          refute_equal outer, b3[/<h2 data-at="(\d+)"/, 1], "the touch expired the outer block"
          outer = b3[/<h2 data-at="(\d+)"/, 1]
          assert_includes b3[/<section id="nested">.*?<\/section>/m], ">#{name}</p>", "edit #{n} shows in the nested block"
          assert_includes b3[/<ul id="coll">.*?<\/ul>/m], ">#{name}</li>", "edit #{n} shows in the cached collection"
          assert_equal p_at(b1, ids[0]), p_at(b3, ids[0]), "the other product's inner block is reused"
          assert_equal li_at(b1, ids[0]), li_at(b3, ids[0]), "the other list item is reused"
        end
      ensure
        on(h, "/fragments/rename", jar, "id" => ids[1], "name" => original, "authenticity_token" => tok)
      end
    end
  end

  # A cached block holding a form: the next viewer gets the block from the
  # cache with its own CSRF token, never the first viewer's.
  def test_cached_fragment_never_carries_another_sessions_token
    Net::HTTP.start("127.0.0.1", PORT) do |h|
      a = Jar.new
      b = Jar.new
      ba = on(h, "/fragments", a)
      bb = on(h, "/fragments", b)
      ta = ba[/name="viewer-token" content="([^"]+)"/, 1]
      tb = bb[/name="viewer-token" content="([^"]+)"/, 1]
      refute_equal ta, tb
      fa = ba[/<section id="form-block">.*?<\/section>/m]
      fb = bb[/<section id="form-block">.*?<\/section>/m]
      assert_equal fa[/data-at="(\d+)"/, 1], fb[/data-at="(\d+)"/, 1], "the second viewer's block came from the cache"
      assert_includes fa, %(value="#{ta}")
      assert_includes fb, %(value="#{tb}")
      refute_includes fb, ta
    end
  end

  def memo(h, q)
    JSON.parse(h.get("/memo?" + URI.encode_www_form(q)).body)
  end

  # The memory store is per worker, but an explicit write, delete or clear
  # in one worker makes every other worker miss the key.
  def test_memory_store_writes_and_deletes_reach_every_worker
    # a worker busy with a slow request cannot accept: the next connection
    # reaches the other one
    byp = {}
    conns = []
    6.times do
      h = Net::HTTP.start("127.0.0.1", PORT)
      conns << h
      byp[memo(h, {})["pid"]] ||= h
      break if byp.size >= 2
      busy = Thread.new { memo(h, op: "sleep", secs: "1") }
      sleep 0.3
      h2 = Net::HTTP.start("127.0.0.1", PORT)
      conns << h2
      byp[memo(h2, {})["pid"]] ||= h2
      busy.join
      break if byp.size >= 2
    end
    skip "one worker took every connection" if byp.size < 2
    h1, h2 = byp.values
    assert memo(h1, {})["shared"], "the generation table is mapped (the app caches)"
    k = "memo-#{SecureRandom.hex(3)}"
    memo(h1, op: "write", k: k, v: "a")
    assert_equal "b", memo(h2, op: "fetch", k: k, v: "b")["value"], "the other worker fills its own copy"
    assert_equal "a", memo(h1, op: "read", k: k)["value"], "a fill does not disturb the other workers"
    memo(h2, op: "write", k: k, v: "c")
    assert_nil memo(h1, op: "read", k: k)["value"], "an explicit write elsewhere makes this worker miss"
    assert_equal "c", memo(h2, op: "read", k: k)["value"]
    assert_equal "d", memo(h1, op: "fetch", k: k, v: "d")["value"]
    memo(h2, op: "delete", k: k)
    assert_nil memo(h1, op: "read", k: k)["value"], "a delete elsewhere reaches this worker"
    memo(h1, op: "write", k: k, v: "v1", version: "1")
    assert_nil memo(h1, op: "read", k: k, version: "2")["value"], "another version is a miss"
    assert_equal "v1", memo(h1, op: "read", k: k, version: "1")["value"]
    memo(h1, op: "fetch", k: k + "x", v: "kept")
    memo(h2, op: "clear")
    assert_nil memo(h1, op: "read", k: k + "x")["value"], "a clear elsewhere empties this worker too"
  ensure
    (conns || []).each { |c| c.finish rescue nil }
  end

  def test_turbo_frame_tags
    assert_includes page, '<turbo-frame id="frame-demo"><p>in a frame</p></turbo-frame>'
    assert_includes page, '<turbo-frame id="lazy-frame" src="/products" loading="lazy"></turbo-frame>'
  end
end

class HelpersTest < Minitest::Test
  def page
    @page ||= get("/helpers").body
  end

  def test_numbers
    assert_equal "$1,234,567.89", by_id(page, "currency")
    assert_equal "-5.50 €", by_id(page, "currency-custom")
    assert_equal "1.18 MB", by_id(page, "human-size")
    assert_equal "123 Bytes", by_id(page, "human-size-small")
    assert_equal "111.23", by_id(page, "precision")
    assert_equal "65.5%", by_id(page, "percent")
  end

  def test_dates
    assert_equal "about 3 hours", by_id(page, "distance")
    assert_equal "over 1 year", by_id(page, "distance-years")
    assert_equal "less than 20 seconds", by_id(page, "distance-seconds")
    assert_equal "December 22, 2026 10:05", by_id(page, "l-long")
    assert_equal "December 22, 2026", by_id(page, "l-date")
  end

  def test_records_and_urls
    assert_match(/\Aproduct_(\d+) new_product edit_product_\1 product\z/, by_id(page, "dom-id"))
    assert_match(%r{\A/products/(\d+) /products/\1/reviews /x\z}, by_id(page, "url-for"))
    assert_equal "true false", by_id(page, "current-page")
    assert_includes page, '<a href="/helpers" class="nav active">Helpers</a>', "current_page? + class_names in the nav"
  end

  def test_streamed_loops
    # hostile text in every streamed path: a cell written in place, a
    # slice, a value through an expression (upcase)
    b = Browser.new
    t = b.get("/products/new").body[/name="authenticity_token" value="([^"]+)"/, 1]
    r = b.post("/products", "authenticity_token" => t, "product[name]" => "zz<script>alert(1)</script>\"'&",
                            "product[price]" => "1", "product[category_id]" => "1", "product[released_on]" => "2026-01-02",
                            "product[description]" => "<img src=x onerror=alert(2)>")
    assert_equal "302", r.code
    streamed = Net::HTTP.get_response("127.0.0.1", "/catalog", PORT)
    plain = Net::HTTP.get_response("127.0.0.1", "/catalog?plain=1", PORT)
    assert_equal "200", streamed.code, streamed.body
    lists = ->(html) { html[/<ul id="rows">.*<\/ul>\n<ul id="items">.*?<\/ul>/m] }
    refute_nil lists.call(streamed.body)
    assert_equal lists.call(plain.body), lists.call(streamed.body), "a loop streamed off the query writes what the records would"
    assert_includes streamed.body, "Ruby Handbook 39.5 2500000 2025 A &lt;b&gt;big&lt;/b&gt; book 1</li>"
    body = streamed.body.dup.force_encoding("UTF-8")
    assert_match(/<li>\d+ · Games 2 SPINEL QUEST<\/li>/, body)
    refute_includes body, "<script>alert"
    refute_includes body, "<img src=x"
    assert_includes body, "zz&lt;script&gt;alert(1)&lt;/script&gt;&quot;&#39;&amp; 1.0"
    assert_includes body, "&lt;img src=x onerror=alert(2)&gt; 1</li>"
    assert_match(%r{<li>\d+ · Books 1 ZZ&lt;SCRIPT&gt;ALERT\(1\)&lt;/SCRIPT&gt;&quot;&#39;&amp;</li>}, body)
  end

  def test_text_helpers
    assert_equal '<span class="odd">a</span><span class="even">b</span><span class="odd">c</span>', by_id(page, "cycle")
    assert_equal "...rown fox jump...", by_id(page, "excerpt")
    assert_equal "Ruby on <mark>Rails</mark> and &lt;<mark>Rusp</mark>&gt;", by_id(page, "highlight")
    assert_equal "Hello world &amp; co", by_id(page, "strip")
    assert_equal "A very lo...", by_id(page, "truncate")
  end

  def test_sanitize_allowlist
    s = page[%r{<div id="sanitize">(.*?)</div>}m, 1]
    assert_equal '<p>Hi <a>bad</a> <a href="https://ok.io">ok</a><img src="x"></p>', s
  end

  def test_auto_link_and_mail_to
    assert_equal 'Visit <a href="https://example.com/a?b=1&amp;c=2">https://example.com/a?b=1&amp;c=2</a>. ' \
                 'Or mail <a href="mailto:ada@example.com">ada@example.com</a>', by_id(page, "autolink")
    assert_equal '<a href="mailto:ada@example.com?subject=Hello%20there">Ada</a>', by_id(page, "mailto")
  end

  def test_tag_builder_and_class_names
    assert_includes page, '<div class="box on" data-turbo-frame="_top" data-count="3">x&lt;y</div>'
    assert_includes page, "<br><br>"
    assert_includes page, '<section id="tagblock" class="wrap">inside</section>'
    assert_includes page, '<aside class="note">aside body</aside>'
    assert_includes page, '<a href="/helpers" class="blocklink"><strong>block link</strong></a>'
    assert_equal "btn btn-primary x|a b", by_id(page, "class-names")
  end

  # Turbo's attributes: data-turbo-method links (method: is the same),
  # data-turbo-confirm on a button_to's form, the button's own options.
  def test_turbo_link_and_button_attributes
    assert_equal '<a href="/products/1" data-turbo-method="delete" data-turbo-confirm="Sure?">Drop</a> ' \
                 '<a href="/products/1" data-turbo-method="delete" data-turbo-prefetch="false">Off</a> ' \
                 '<a href="/helpers" class="plain" target="_top">Out</a>', by_id(page, "turbo-links")
    form = by_id(page, "turbo-buttons")
    assert_match %r{\A<form class="button_to" method="post" action="/products/1" data-turbo-confirm="Remove it\?"><input type="hidden" name="_method" value="delete">}, form
    assert_includes form, '<button type="submit" class="danger">Remove</button></form>'
  end

  def test_paginate
    nav = page[%r{<nav class="pagination".*?</nav>}m]
    assert_includes nav, '<a href="/helpers?page=2" rel="prev">‹ Prev</a>'
    assert_includes nav, '<span class="current" aria-current="page">3</span>'
    assert_includes nav, '<span class="gap">…</span><a href="/helpers?page=9">9</a>'
    assert_includes nav, '<a href="/helpers?page=4" rel="next">Next ›</a>'
    nav2 = get("/helpers?page=1&stamp=q").body[%r{<nav class="pagination".*?</nav>}m]
    assert_includes nav2, '<span class="disabled">‹ Prev</span>'
    assert_includes nav2, 'href="/helpers?stamp=q&amp;page=2"', "other query parameters are kept"
  end

  def test_form_builder
    b = Browser.new
    html = b.get("/products/new").body
    assert_includes html, '<option value="">Please select</option><option value="1">Books</option><option value="2">Games</option>'
    assert_includes html, '<select id="product_kind" name="product[kind]"><option value=""></option><option value="physical">Physical</option>'
    assert_includes html, '<input type="radio" id="product_kind_digital" name="product[kind]" value="digital">'
    assert_includes html, '<input type="date" id="product_released_on" name="product[released_on]" value="">'
    assert_includes html, 'name="product[details][color]"', "fields_for nests names"
    assert_includes html, 'data-turbo="false"'
    assert_includes page, '<form method="post" action="/upload" enctype="multipart/form-data" id="upload-form">'
    assert_includes page, '<input type="file" id="attachment" name="attachment">'
    t = html[/name="authenticity_token" value="([^"]+)"/, 1]
    r = b.post("/products", "authenticity_token" => t, "product[name]" => "", "product[kind]" => "digital",
                            "product[category_id]" => "2")
    assert_equal "422", r.code
    assert_includes r.body, '<div class="field-error" id="product_name_error">Name can&#39;t be blank</div>'
    assert_includes r.body, 'aria-invalid="true"'
    assert_includes r.body, '<option value="2" selected>Games</option>', "collection_select keeps the choice"
    assert_includes r.body, '<input type="radio" id="product_kind_digital" name="product[kind]" value="digital" checked>'
    r = b.post("/products?locale=fr", "authenticity_token" => t, "product[name]" => "Écran", "product[price]" => "99.5", "product[category_id]" => "1",
                                      "product[released_on]" => "2026-02-03")
    assert_equal "302", r.code
    show = b.get(r["location"]).body
    assert_includes show, "Le produit Écran a été créé.", "flash from t() in the request's locale"
    assert_includes show, "$99.50 · February 3, 2026"
  end

  def test_asset_fingerprints
    html = get("/").body
    css = html[%r{href="(/app-[0-9a-f]{16}\.css)"}, 1]
    js = html[%r{src="(/rusp-[0-9a-f]{16}\.js)"}, 1]
    img = html[%r{src="(/logo-[0-9a-f]{16}\.svg)"}, 1]
    refute_nil css
    refute_nil js
    refute_nil img
    r = get(css)
    assert_equal "200", r.code
    assert_equal "public, max-age=31536000, immutable", r["cache-control"]
    assert_match "text/css", r["content-type"]
    plain = get("/app.css")
    assert_equal "200", plain.code, "plain names keep working"
    assert_equal "public, max-age=3600", plain["cache-control"]
    assert_equal plain.body, r.body
    assert_match "javascript", get(js)["content-type"]
    turbo = get("/messages").body[%r{<script type="module" src="(/turbo\.min-[0-9a-f]{16}\.js)">}, 1]
    refute_nil turbo, "vendored Turbo is embedded and fingerprinted"
    assert_includes get(turbo).body, "Turbo"
  end
end

class I18nTest < Minitest::Test
  def test_english
    h = get("/i18n").body
    assert_includes h, '<html lang="en">'
    assert_equal "Translations", by_id(h, "title"), "lazy lookup t('.title')"
    assert_includes h, "<title>Translations · Rusp UI</title>"
    assert_equal "Hello, Ada!", by_id(h, "greeting")
    assert_equal "No messages", by_id(h, "inbox-0")
    assert_equal "One message", by_id(h, "inbox-1")
    assert_equal "5 messages", by_id(h, "inbox-5")
    assert_equal '<span class="translation_missing" title="translation missing: en.does.not.exist">Exist</span>', by_id(h, "missing")
    assert_equal "Welcome <em>&lt;b&gt;x&lt;/b&gt;</em>", by_id(h, "html"), "_html keys are safe, values escaped"
    # count and a String default were interpolated raw into _html keys
    assert_equal "Seen <b>&lt;i&gt;9&lt;/i&gt;</b> times", by_id(h, "html-count")
    assert_equal "&lt;u&gt;d&lt;/u&gt;", by_id(h, "html-default")
    assert_equal "December 22, 2026 10:05", by_id(h, "date")
    assert_equal "Tuesday 22 December", by_id(h, "day")
    assert_equal "$1,234.50", by_id(h, "price")
    assert_equal "about 2 hours", by_id(h, "distance")
    assert_equal "Bonjour, Zoé !", by_id(h, "block"), "Rusp.with_locale"
  end

  def test_french_with_fallbacks
    h = get("/i18n?locale=fr").body
    assert_includes h, '<html lang="fr">'
    assert_equal "Traductions", by_id(h, "title")
    assert_equal "Bonjour, Ada !", by_id(h, "greeting")
    assert_equal "0 message", by_id(h, "inbox-0"), "French plural rule; no fallback to English's zero form"
    assert_equal "1 message", by_id(h, "inbox-1")
    assert_equal "5 messages", by_id(h, "inbox-5")
    assert_equal "Only in English", by_id(h, "fallback"), "falls back to the default locale"
    assert_includes by_id(h, "missing"), "translation missing: fr.does.not.exist"
    assert_equal "22 décembre 2026 10 h 05", by_id(h, "date")
    assert_equal "mardi 22 décembre", by_id(h, "day")
    assert_equal "1 234,50 €", by_id(h, "price")
    assert_equal "environ 2 heures", by_id(h, "distance")
    assert_includes h, '<a href="/products" class="nav">Produits</a>'
  end

  def test_locale_is_per_request
    Net::HTTP.start("127.0.0.1", PORT) do |h|
      assert_includes h.get("/i18n?locale=fr").body.force_encoding("UTF-8"), "Bonjour, Ada !"
      assert_includes h.get("/i18n").body.force_encoding("UTF-8"), "Hello, Ada!", "the next request on the same worker is back to English"
      assert_includes h.get("/i18n?locale=xx").body.force_encoding("UTF-8"), "Hello, Ada!", "unknown locales are ignored"
    end
  end
end

class TurboTest < Minitest::Test
  def stream_name(html)
    html[/signed-stream-name="([^"]+)"/, 1]
  end

  def test_turbo_stream_response_and_broadcasts
    b = Browser.new
    html = b.get("/messages").body
    assert_includes html, '<turbo-cable-stream-source channel="Turbo::StreamsChannel" signed-stream-name="'
    signed = stream_name(html)
    token = html[/name="csrf-token" content="([^"]+)"/, 1]
    ws = WSClient.new
    id, confirm = ws.subscribe(channel: "Turbo::StreamsChannel", signed_stream_name: signed)
    assert_equal "confirm_subscription", confirm["type"]

    body = "hello <turbo> #{SecureRandom.hex(3)}"
    r = b.post("/messages", { "authenticity_token" => token, "message[body]" => body },
               "Accept" => "text/vnd.turbo-stream.html, text/html")
    assert_equal "200", r.code
    assert_equal "text/vnd.turbo-stream.html; charset=utf-8", r["content-type"]
    assert_match(%r{\A<turbo-stream action="update" target="message_count"><template>\d+</template></turbo-stream>}, r.body)
    assert_includes r.body, '<turbo-stream action="replace" target="message_form"><template><form method="post" action="/messages" id="message_form"'

    m = ws.message
    assert_equal id, m["identifier"]
    html = m["message"]
    assert_kind_of String, html, "Turbo receives the stream HTML as the message"
    assert_match(%r{\A<turbo-stream action="append" target="messages"><template><div id="message_(\d+)" class="message">hello &lt;turbo&gt; }, html)
    mid = html[/message_(\d+)/, 1]

    r = b.post("/messages/#{mid}", { "_method" => "delete" },
               "Accept" => "text/vnd.turbo-stream.html", "X-CSRF-Token" => token)
    assert_equal "200", r.code
    assert_includes r.body, %(<turbo-stream action="remove" target="message_#{mid}"></turbo-stream>), "from destroy.turbo_stream.erb"
    assert_includes r.body, '<turbo-stream action="update" target="message_count">'
    gone = ws.message
    assert_equal %(<turbo-stream action="remove" target="message_#{mid}"></turbo-stream>), gone["message"]
    ws.close
  end

  def test_invalid_submission_and_forged_stream
    b = Browser.new
    token = b.token("/messages")
    r = b.post("/messages", { "authenticity_token" => token, "message[body]" => "" }, "Accept" => "text/vnd.turbo-stream.html")
    assert_equal "422", r.code
    assert_includes r.body, "Body can&#39;t be blank"
    ws = WSClient.new
    _, m = ws.subscribe(channel: "Turbo::StreamsChannel", signed_stream_name: Base64.urlsafe_encode64("messages", padding: false) + "--" + "0" * 64)
    assert_equal "reject_subscription", m["type"]
    ws.close
  end

  def test_plain_form_post_redirects
    b = Browser.new
    token = b.token("/messages")
    r = b.post("/messages", "authenticity_token" => token, "message[body]" => "plain")
    assert_equal "302", r.code
    assert_equal "/messages", r["location"]
    assert_includes b.get("/messages").body, "plain"
    # format.html after a DELETE: 303, so the browser follows with a GET
    mid = b.get("/messages").body.scan(/id="message_(\d+)"/).flatten.last
    r = b.post("/messages/#{mid}", "authenticity_token" => token, "_method" => "delete")
    assert_equal "303", r.code
    assert_equal "/messages", r["location"]
  end
end

# What rusp.js keeps of a live view: the statics and the rendered tree,
# the diffs merged in, rendered back to HTML.
class LiveDoc
  attr_reader :tree

  def initialize
    @tree = nil
    @statics = {}
    @comps = {}
  end

  def apply(m)
    @statics.merge!(m["t"]) if m["t"]
    (m["c"] || {}).each { |id, d| @comps[id] = merge(@comps[id], d) }
    d = m.select { |k, _| k == "s" || k.match?(/\A\d+\z/) }
    @tree = merge(@tree, d) unless d.empty?
    self
  end

  def merge(old, d)
    return d unless d.is_a?(Hash)
    return d if d.key?("s")
    return d unless old.is_a?(Hash)
    if d.key?("k") || d.key?("n")
      items = old["d"] || []
      k = d["k"] || {}
      n = d["n"] || items.size
      out = (0...n).map do |i|
        e = k[i.to_s]
        if e.nil? then items[i]
        elsif e.is_a?(Integer) then items[e]
        elsif e.is_a?(Array) then e
        else
          it = items[i].dup
          e.each { |x, v| it[x.to_i] = merge(it[x.to_i], v) }
          it
        end
      end
      return { "s" => old["s"], "d" => out }
    end
    t = old.dup
    d.each { |x, v| t[x] = merge(old[x], v) }
    t
  end

  def html(v = @tree)
    return "" if v.nil?
    return %(<div rusp-component="#{v[1..]}">#{html(@comps[v[1..]])}</div>) if v.is_a?(String) && v.start_with?("\u0001")
    return v.to_s unless v.is_a?(Hash)
    s = @statics[v["s"].to_s] or raise "statics #{v["s"]} missing"
    if v["d"]
      return v["d"].map { |item| s[0] + (1...s.size).map { |i| html(item[i - 1]) + s[i] }.join }.join
    end
    s[0] + (1...s.size).map { |i| html(v[(i - 1).to_s]) + s[i] }.join
  end

  # The stream loop of the last diff (the value with "st"), if any.
  def self.stream_of(m)
    return m if m.is_a?(Hash) && m.key?("st")
    return nil unless m.is_a?(Hash)
    m.each_value do |v|
      r = stream_of(v)
      return r if r
    end
    nil
  end
end

class LiveTest < Minitest::Test
  def tokens
    html = get("/live").body
    { "counter" => html[/id="counter" rusp-live="CounterLive" rusp-token="([^"]+)" rusp-every="1000:tick"/, 1],
      "search" => html[/id="search" rusp-live="SearchLive" rusp-token="([^"]+)"/, 1], "html" => html }
  end

  def test_first_render_is_plain_html
    t = tokens
    refute_nil t["counter"]
    refute_nil t["search"]
    assert_includes t["html"], '<output id="count">10</output>'
    assert_includes t["html"], "connected for 0 seconds"
  end

  def test_counter_sends_only_changed_slots
    ws = WSClient.new
    id, first = ws.live_join(tokens["counter"])
    refute_nil first, "a reply to the join"
    assert first["t"], "the statics travel with the first render"
    doc = LiveDoc.new.apply(first)
    assert_includes doc.html, '<output id="count">10</output>', "mounted again on connect"
    m = ws.live(id, action: "e", e: "inc", v: { by: "10" })
    assert_equal({ "0" => "20" }, m, "only the changed slot")
    assert_operator ws.last_frame_size, :<=, 70, "a counter update stays small on the wire"
    assert_includes doc.apply(m).html, '<output id="count">20</output>'
    assert_equal({ "0" => "19" }, ws.live(id, action: "e", e: "dec"))
    assert_equal({ "1" => "connected for 1 second" }, ws.live(id, action: "e", e: "tick"))
    assert_equal({ "0" => "0", "e" => [["reset", { "count" => 0 }]] }, ws.live(id, action: "e", e: "reset"), "handle_event, push_event")
    assert_equal({ "e" => [["reset", { "count" => 0 }]] }, ws.live(id, action: "e", e: "reset"), "unchanged slots are not resent")
    assert_equal({}, ws.live(id, action: "e", e: "nonsense"), "every message gets a reply")
    assert_equal({ "0" => "1" }, ws.live(id, action: "event", event: "inc", value: {}), "the first protocol's names")
    ws.perform(id, action: "e", e: "inc")
    assert_equal({ "0" => "2" }, ws.message["message"], "the cable envelope works too")
    ws.close
  end

  def test_token_in_the_identifier_still_mounts
    ws = WSClient.new
    id, confirm, first = ws.subscribe_live(channel: "Rusp::LiveChannel", token: tokens["counter"])
    assert_equal "confirm_subscription", confirm["type"]
    assert_includes LiveDoc.new.apply(first["message"]).html, '<output id="count">10</output>'
    assert_equal({ "0" => "11" }, ws.live(id, action: "event", event: "inc", value: {}))
    ws.close
  end

  def test_broadcast_reaches_handle_info
    ws = WSClient.new
    id, = ws.live_join(tokens["counter"])
    b = Browser.new
    token = b.token("/live")
    r = b.post("/live/bump", "authenticity_token" => token, "by" => "100")
    assert_equal "204", r.code
    m = ws.message
    assert_equal([{ "0" => "110" }], m["message"], "handle_info ran on the server (any worker); only the diff is pushed")
    assert_operator ws.last_frame_size, :<=, 72, "a pushed counter update stays small on the wire (the reply's size and the array)"
    assert_equal({ "0" => "111" }, ws.live(id, action: "i", info: { by: "1" }), "rusp.js of an earlier version hands the message back")
    b.post("/live/bump", "authenticity_token" => token, "by" => "0")
    assert_equal({ "0" => "112" }, ws.live(id, action: "e", e: "inc"), "a handle_info that changed nothing pushes nothing")
    ws.close
  end

  def test_send_info_from_a_spawned_block
    ws = WSClient.new
    id, = ws.live_join(tokens["counter"])
    assert_equal({}, ws.live(id, action: "e", e: "later", v: { by: "7" }), "the event's reply: nothing changed yet")
    assert_equal([{ "0" => "17" }], ws.message["message"], "the block's send_info ran handle_info; its diff is pushed")
    assert_equal({ "0" => "18" }, ws.live(id, action: "e", e: "inc"))
    ws.close
  end

  def test_live_search_diffs_the_loop
    ws = WSClient.new
    id, first = ws.live_join(tokens["search"])
    doc = LiveDoc.new.apply(first)
    m = ws.live(id, action: "e", e: "search", v: { q: "ru" })
    assert_includes doc.apply(m).html, "<li><mark>Ru</mark>by Handbook <small>$39.50</small></li>"
    assert_includes doc.html, "1 result"
    assert_equal "/live?q=ru", m["p"], "push_patch"
    refute m.key?("t"), "the loop's statics went with the first render"
    m = ws.live(id, action: "e", e: "search", v: { q: "a" })
    assert_match(/\d+ results/, doc.apply(m).html) # (other tests add products)
    assert_includes doc.html, "<li>R<mark>a</mark>ils <mark>A</mark>tl<mark>a</mark>s <small>$1,234.50</small></li>"
    m = ws.live(id, action: "e", e: "search", v: { q: "zzz" })
    assert_equal 0, m["2"]["n"], "the loop's new length"
    assert_includes doc.apply(m).html, "No results"
    ws.close
  end

  def test_forged_tokens_are_rejected
    ws = WSClient.new
    good = tokens["counter"]
    data = Base64.urlsafe_encode64(JSON.generate({ "c" => "CounterLive", "i" => "x", "p" => { "start" => "999" } }), padding: false)
    _, m = ws.subscribe(channel: "Rusp::LiveChannel", token: data + "--" + good.split("--").last)
    assert_equal "reject_subscription", m["type"]
    _, m = ws.subscribe(channel: "Rusp::LiveChannel", token: "garbage")
    assert_equal "reject_subscription", m["type"]
    id, m = ws.live_join(data + "--" + good.split("--").last)
    assert_equal({}, m, "a forged join mounts nothing")
    assert_equal({}, ws.live(id, action: "e", e: "inc"))
    ws.close
  end
end

# `live "/live/products", ProductsLive`: a live page; streams, live
# patch, form validation, live navigation, temporary assigns.
class LiveRouteTest < Minitest::Test
  URL = "http://ui.example.com/live/products"

  def page
    get("/live/products").body
  end

  def join(ws)
    html = page
    token = html[/rusp-live="ProductsLive" rusp-token="([^"]+)"/, 1]
    refute_nil token, html[0, 800]
    id, first = ws.live_join(token, URL)
    [id, LiveDoc.new.apply(first), first]
  end

  def test_page_has_layout_and_first_render
    html = page
    assert_includes html, '<nav class="top">', "the application layout"
    assert_match(/rusp-live="ProductsLive" rusp-token="[^"]+" rusp-main/, html)
    assert_match(%r{<li id="products-\d+">Ruby Handbook <button}, html)
    assert_includes html, "Sorted by name"
  end

  def test_stream_and_patch
    ws = WSClient.new
    id, doc, first = join(ws)
    st = LiveDoc.stream_of(first)
    refute_nil st, "the stream's items in the first render"
    assert_operator st["d"].size, :>=, 3
    m = ws.live(id, action: "p", u: URL + "?sort=price")
    st = LiveDoc.stream_of(m)
    assert_equal 1, st["st"][2], "handle_params reset the stream"
    names = st["d"].map { |item| item[1] }
    assert_operator names.index("Spinel Quest"), :<, names.index("Ruby Handbook"), "by price: #{names.inspect}"
    assert_includes doc.apply(m).html, "Sorted by price"
    assert_equal({}, ws.live(id, action: "p", u: URL + "?sort=price"), "same params, nothing changes")
    ws.close
  end

  def test_validation_save_and_delete
    ws = WSClient.new
    id, doc, = join(ws)
    m = ws.live(id, action: "e", e: "validate", v: { name: "" })
    assert_includes doc.apply(m).html, "Name can&#39;t be blank"
    assert_includes doc.html, 'rusp-feedback-for="name"'
    m = ws.live(id, action: "e", e: "validate", v: { name: "Gizmo" })
    refute_includes doc.apply(m).html, "can&#39;t be blank"
    name = "Live Widget #{rand(1_000_000)}"
    m = ws.live(id, action: "e", e: "save", v: { name: name })
    st = LiveDoc.stream_of(m)
    refute_nil st, m.inspect
    assert_equal [0], st["st"][0], "inserted at the top"
    assert_includes st["d"].first.to_s, name
    dom, _, pid = st["d"].first # the item's slots: DOM id, name, id
    assert_equal "products-#{pid}", dom
    m = ws.live(id, action: "e", e: "remove", v: { id: pid.to_s })
    assert_equal ["products-#{pid}"], LiveDoc.stream_of(m)["st"][1], "deleted by DOM id"
    ws.close
  end

  def test_upload_over_the_socket
    ws = WSClient.new
    id, doc, = join(ws)
    m = ws.live(id, action: "u", n: "notes", f: "big.exe", s: 10, t: "application/octet-stream")
    assert_match(/not an accepted type/, m["uerr"].to_s)
    text = "hello live upload\n" * 4
    m = ws.live(id, action: "u", n: "notes", f: "../hello.txt", s: text.bytesize, t: "text/plain")
    ref = m["u"]
    refute_nil ref, m.inspect
    assert_includes doc.apply(m).html, "hello.txt 0%"
    m = ws.live(id, action: "uc", r: ref, d: Base64.strict_encode64(text[0, 40]))
    assert_includes doc.apply(m).html, "hello.txt 55%", "progress in the render after each chunk"
    m = ws.live(id, action: "uc", r: ref, d: Base64.strict_encode64(text[40..]))
    assert_includes doc.apply(m).html, "hello.txt 100%"
    m = ws.live(id, action: "e", e: "attach")
    assert_includes doc.apply(m).html, "<li>hello.txt: #{text.bytesize} bytes</li>"
    refute_includes doc.html, "hello.txt 100%", "consumed"
    ws.close
  end

  def test_live_navigation_and_temporary_assigns
    ws = WSClient.new
    id, = join(ws)
    m = ws.live(id, action: "nav", u: "http://ui.example.com/live/clock")
    assert_equal "http://ui.example.com/live/clock", m["nav"]
    refute_nil m["tok"], "the new view's token"
    assert_equal "Clock", m["title"], "page_title"
    doc = LiveDoc.new.apply(m)
    assert_includes doc.html, "Ticks: 0"
    m = ws.live(id, action: "e", e: "tick")
    assert_includes doc.apply(m).html, "Ticks: 1"
    assert_includes doc.html, '<li id="log-1">tick 1</li>'
    m = ws.live(id, action: "e", e: "tick")
    assert_includes doc.apply(m).html, '<li id="log-2">tick 2</li>'
    refute_includes doc.html, "tick 1", "a temporary assign is not kept (the client appends)"
    cid = doc.html[/rusp-component="(\d+)"/, 1]
    refute_nil cid, "a live component in the view"
    assert_includes doc.html, '<span id="lap-count">0 laps</span>'
    m = ws.live(id, action: "e", e: "lap", c: cid.to_i)
    assert_equal [cid], m["c"].keys, "an event aimed at the component renders only it"
    refute m.keys.any? { |k| k.match?(/\A\d+\z/) }, m.inspect
    assert_includes doc.apply(m).html, '<span id="lap-count">1 laps</span> <i>2</i>'
    m = ws.live(id, action: "e", e: "tick")
    refute m.key?("c"), "the component's output did not change: #{m.inspect}"
    assert_equal({}, ws.live(id, action: "e", e: "boom"), "a handler that raises: logged, the view lives on")
    assert_includes doc.apply(ws.live(id, action: "e", e: "tick")).html, "Ticks: 4"
    m = ws.live(id, action: "nav", u: "http://ui.example.com/helpers")
    assert_equal "http://ui.example.com/helpers", m["redirect"], "not a live route: loaded"
    ws.close
  end
end

# `live "/live/parity", ParityLive`: the encoding of every JS command,
# change tracking (an event that changes @a does not evaluate a slot that
# reads only @b), exec_js, push_event and reply over the socket; then the
# commands and bindings in a real browser (test/browser/live_js.mjs).
class LiveParityTest < Minitest::Test
  URL = "http://ui.example.com/live/parity"
  ENCODED = [
    '[["show",{"to":"#x","transition":["a","b","c"],"time":100,"display":"flex"}]]',
    '[["hide",{"to":{"inner":".y"},"transition":["fade","",""],"blocking":false}]]',
    '[["toggle",{"to":{"closest":".z"},"in":["i","i0","i1"],"out":["o","",""],"display":"grid"}]]',
    '[["add_class",{"to":"#x","transition":["r","s","t"],"time":50,"names":"p q"}]]',
    '[["remove_class",{"names":"p q"}]]',
    '[["toggle_class",{"to":"#x","names":"on"}]]',
    '[["transition",{"to":"#x","transition":["shake","",""],"time":300}]]',
    '[["set_attr",{"attr":["aria-busy","true"]}]]',
    '[["remove_attr",{"to":"#x","attr":"disabled"}]]',
    '[["toggle_attr",{"attr":["open","true"]}]]',
    '[["ignore_attrs",{"to":"details","attrs":["open","data-*"]}]]',
    '[["focus",{"to":"#x"}],["focus_first",{"to":{"inner":"form"}}],["push_focus",{}],["pop_focus",{}]]',
    '[["dispatch",{"to":"#x","event":"click","bubbles":false,"blocking":true}]]',
    '[["push",{"event":"save","value":{"id":5},"target":"#form","loading":".spin","page_loading":true}]]',
    '[["exec",{"to":{"closest":".modal"},"attr":"data-confirm"}]]',
    '[["navigate",{"href":"/a","replace":true}],["patch",{"href":"/b"}]]',
    "[]",
  ].freeze

  def unescape(s)
    s.gsub("&quot;", "\"").gsub("&#39;", "'").gsub("&lt;", "<").gsub("&gt;", ">").gsub("&amp;", "&")
  end

  def join(ws)
    html = get("/live/parity").body
    token = html[/rusp-live="ParityLive" rusp-token="([^"]+)"/, 1]
    refute_nil token, html[0, 800]
    id, first = ws.live_join(token, URL)
    [id, LiveDoc.new.apply(first)]
  end

  def test_js_command_encodings
    got = get("/live/parity").body.scan(%r{<li data-js="([^"]*)"></li>}).map { |m| unescape(m[0]) }
    assert_equal ENCODED, got
    ENCODED.each { |e| JSON.parse(e) }
  end

  def test_change_tracking_skips_what_the_event_did_not_change
    ws = WSClient.new
    id, doc = join(ws)
    assert_includes doc.html, '<output id="b">b=0</output>'
    assert_includes doc.apply(ws.live(id, action: "e", e: "touch_b")).html, '<output id="b">b=1</output>'
    3.times do |i|
      m = ws.live(id, action: "e", e: "touch_a")
      assert_equal 1, m.keys.size, "only the slot reading @a: #{m.inspect}"
      assert_includes doc.apply(m).html, %(<output id="a">#{i + 1}</output>)
    end
    # the join and touch_b evaluated the slot reading @b (and @probe); the
    # three touch_a did not
    m = ws.live(id, action: "e", e: "report")
    assert_includes doc.apply(m).html, '<output id="report">2</output>'
    m = ws.live(id, action: "e", e: "patch_all")
    assert_includes doc.apply(m).html, 'data-tick="1"'
    refute_includes m.values.join, "b=", "a slot reading @b is not sent: #{m.inspect}"
    ws.close
  end

  # A loop whose items are slots alone keeps each item's values: an event
  # that changes one item sends that item, and an item changed in place
  # (the same String), dropped or moved still comes out right.
  def test_loop_items_kept_by_their_values
    ws = WSClient.new
    id, doc = join(ws)
    assert_includes doc.html, '<li id="it-3">item 3: 0</li>'
    loop_diff = lambda do |m|
      m.values.find { |v| v.is_a?(Hash) && v.key?("k") }
    end
    m = ws.live(id, action: "e", e: "bump_item", v: { i: "2" })
    assert_equal ["2"], loop_diff.call(m)["k"].keys, "only the changed item: #{m.inspect}"
    assert_includes doc.apply(m).html, '<li id="it-3">item 3: 1</li>'
    assert_includes doc.html, '<li id="it-2">item 2: 0</li>'
    m = ws.live(id, action: "e", e: "rename_item", v: { i: "1" })
    assert_equal ["1"], loop_diff.call(m)["k"].keys, "the String changed in place: #{m.inspect}"
    assert_includes doc.apply(m).html, '<li id="it-2">item 2!: 0</li>'
    m = ws.live(id, action: "e", e: "drop_first")
    html = doc.apply(m).html
    refute_includes html, 'id="it-1"'
    assert_includes html, '<li id="it-2">item 2!: 0</li><li id="it-3">item 3: 1</li><li id="it-4">item 4: 0</li><li id="it-5">item 5: 0</li></ul>'
    m = ws.live(id, action: "e", e: "bump_item", v: { i: "3" })
    assert_equal ["3"], loop_diff.call(m)["k"].keys, m.inspect
    assert_includes doc.apply(m).html, '<li id="it-5">item 5: 1</li>'
    ws.close
  end

  def test_exec_js_push_event_and_reply
    ws = WSClient.new
    id, = join(ws)
    m = ws.live(id, action: "e", e: "server_js")
    assert_equal [["\u0001#srv", [["add_class", { "names" => "from-server" }]]], ["hello", { "n" => 1 }]], m["e"]
    assert_equal({ "r" => '{"pong":"7"}' }, ws.live(id, action: "e", e: "ping", v: { n: "7" }))
    ws.close
  end

  # put_flash shows at once (only the flash's slot is sent), lv:clear-flash
  # takes it away, and a redirect hands it to the next page, whose
  # rusp-flash carries it into the connected view.
  def test_live_flash
    ws = WSClient.new
    id, doc = join(ws)
    assert_equal "", by_id(doc.html, "flash")
    m = ws.live(id, action: "e", e: "save")
    assert_equal 1, m.keys.size, "only the flash's slot: #{m.inspect}"
    assert_equal "Saved", by_id(doc.apply(m).html, "flash")
    m = ws.live(id, action: "e", e: "touch_a")
    refute_includes m.values.join, "Saved", "an event that leaves the flash alone does not send it: #{m.inspect}"
    assert_equal "", by_id(doc.apply(ws.live(id, action: "e", e: "lv:clear-flash", v: { key: "notice" })).html, "flash")
    m = ws.live(id, action: "e", e: "save_and_leave")
    assert_equal "/live/parity", m["redirect"]
    rf = m["rf"]
    refute_nil rf, m.inspect
    ws.close
    # the next page: the flash cookie rusp.js sets before it goes there
    uri = URI("http://127.0.0.1:#{PORT}/live/parity")
    res = Net::HTTP.start(uri.host, uri.port) { |h| h.get(uri.path, { "Cookie" => "_rusp_flash=#{rf}" }) }
    html = res.body.force_encoding("UTF-8")
    assert_equal "Saved, then left", by_id(html, "flash")
    assert_includes res.get_fields("set-cookie").to_a.join("\n"), "_rusp_flash=; Path=/; Max-Age=0"
    token = html[/rusp-live="ParityLive" rusp-token="([^"]+)"/, 1]
    pflash = html[/rusp-flash="([^"]+)"/, 1]
    refute_nil pflash, "the page hands its flash to the socket"
    ws = WSClient.new
    _, first = ws.live_join(token, URL, flash: pflash)
    assert_equal "Saved, then left", by_id(LiveDoc.new.apply(first).html, "flash"), "the connected view keeps the page's flash"
    ws.close
    ws = WSClient.new
    _, first = ws.live_join(token, URL, flash: "forged--00")
    assert_equal "", by_id(LiveDoc.new.apply(first).html, "flash"), "a flash that does not verify is dropped"
    ws.close
  end

  # A join with "s" (rusp.js's) gets its replies as [n, data], without the
  # cable's envelope; one without keeps the envelope.
  def test_short_replies
    html = get("/live/parity").body
    token = html[/rusp-live="ParityLive" rusp-token="([^"]+)"/, 1]
    ws = WSClient.new
    id, first = ws.live_join(token, URL, short: true)
    assert ws.last_raw.start_with?("[1,{"), ws.last_raw[0, 80]
    doc = LiveDoc.new.apply(first)
    m = ws.live(id, action: "e", e: "touch_a")
    assert_equal %([1,{"0":"1"}]), ws.last_raw.sub(/"\d+":"1"/, '"0":"1"'), "a counter's patch is its diff and the view's number"
    assert_includes doc.apply(m).html, '<output id="a">1</output>'
    ws.close
    ws = WSClient.new
    ws.live_join(token, URL)
    assert ws.last_raw.start_with?('{"identifier":'), "no s: the envelope"
    ws.close
    # a reconnect that kept the statics (h) gets none again, and renders the same
    ws = WSClient.new
    _, again = ws.live_join(token, URL, short: true, held: first["t"].keys.join(","))
    refute again.key?("t"), "statics the client kept are not sent again: #{again.keys.inspect}"
    redo_doc = LiveDoc.new
    redo_doc.apply({ "t" => first["t"] })
    assert_equal LiveDoc.new.apply(first).html, redo_doc.apply(again).html
    ws.close
  end

  # A hook in the template's <script type="rusp/hook"> goes to rusp.js,
  # under the view's name; the page keeps only the markup.
  def test_colocated_hooks
    html = get("/live/parity").body
    assert_includes html, 'rusp-hook="ParityLive.Colo"'
    refute_includes html, "rusp/hook"
    js = get(html[%r{<script src="(/rusp[^"]*\.js)"}, 1]).body
    assert_includes js, 'H["ParityLive.Colo"] = (function () {'
    assert_includes js, 'return { mounted() { this.el.textContent = "colocated" } }'
  end

  def test_in_a_browser
    node = `command -v node`.strip
    skip "no node on this machine" if node.empty?
    out, st = Open3.capture2e(node, File.join(ROOT, "test/browser/live_js.mjs"), "--url", "http://127.0.0.1:#{PORT}")
    skip out.lines.last.to_s if st.exitstatus == 2
    assert st.success?, out
    assert_includes out, "PASS"
  end
end

class MailTest < Minitest::Test
  def test_previews
    idx = get("/rusp/mailers").body
    assert_includes idx, '<a href="/rusp/mailers/user_mailer/welcome">user_mailer/welcome</a>'
    show = get("/rusp/mailers/user_mailer/welcome").body
    assert_includes show, "<dt>Subject</dt><dd>Welcome, Ada!</dd>"
    assert_includes show, "<dt>From</dt><dd>hello@rusp.test</dd>"
    assert_includes show, "<dt>Attachments</dt><dd>welcome.txt</dd>"
    html = get("/rusp/mailers/user_mailer/welcome?part=html").body
    assert_includes html, '<body class="mail">', "mailer layout"
    assert_includes html, "<h1>Hello Ada, welcome to Rusp UI</h1>"
    assert_includes html, '<a href="http://ui.example.com/">Visit the site</a>', "*_url helpers in mail views"
    text = get("/rusp/mailers/user_mailer/welcome?part=text")
    assert_equal "text/plain; charset=utf-8", text["content-type"]
    assert_equal "Hello Ada, welcome to Rusp UI\n\nVisit http://ui.example.com/ & say hi.\n\n-- \nRusp UI\n", text.body,
                 "text templates are not HTML-escaped"
    assert_equal "404", get("/rusp/mailers/user_mailer/nope").code
  end

  def test_delivery_is_multipart
    b = Browser.new
    token = b.token("/")
    r = b.post("/mail", "authenticity_token" => token, "name" => "Zoé", "email" => "zoe@example.com")
    assert_equal "302", r.code
    files = []
    Timeout.timeout(5) { sleep 0.05 while (files = Dir.glob(File.join(DIR, "tmp/mails/*.eml"))).empty? }
    eml = File.binread(files.first).force_encoding("UTF-8")
    assert_includes eml, "From: hello@rusp.test\r\n"
    assert_includes eml, "To: zoe@example.com\r\n"
    assert_includes eml, "Subject: =?UTF-8?B?#{Base64.strict_encode64("Welcome, Zoé!")}?="
    assert_includes eml, "Content-Type: multipart/mixed;"
    assert_includes eml, "Content-Type: multipart/alternative;"
    assert_includes eml, "Content-Type: text/plain; charset=utf-8"
    assert_includes eml, "<h1>Hello Zoé, welcome to Rusp UI</h1>"
    assert_includes eml, "Content-Disposition: attachment; filename=\"welcome.txt\""
    assert_includes eml, Base64.strict_encode64("Welcome aboard, Zoé!")
    assert_includes b.get("/").body, "Mail sent."
  end
end
