# `rusp server`'s development loop, black-box: a new app with a scaffold
# and a typo (`Blog.ne` for Blog.new) in an action.
#
# * The checks report the typo in the terminal at boot, before any request
#   (file:line and "did you mean 'new'?").
# * While the checks hold the error, every request gets their error page
#   (HTML: the error, the file and line with the code, the suggestion),
#   with the live-reload client; JSON and curl get text; the log has one
#   "blocked" line per request; assets and the client still load. The
#   checks cover every Ruby file of the app: a model, a mailer, a job, a
#   helper, a concern and an initializer each block the pages the same way.
# * /rusp/dev/live answers the client (boot, state, change, problems) and
#   writes no log line; pages carry /rusp/dev/live.js with their CSP nonce;
#   /rusp/dev/live?since=<sig> is held until the status changes.
# * In a browser (test/browser/live_push.mjs): no request to /rusp/dev/*
#   while idle (the news comes over one WebSocket, pushed), a stylesheet
#   edit swaps it without a page load, template and Ruby edits morph the
#   page, a Stimulus controller edit registers it again, and a live view
#   renders again over its own socket keeping its state and a typed value.
# * Fixing the file reloads the app (a new boot) and clears the problems;
#   a view that doesn't build makes every page the build error, and the
#   previous version keeps serving; a stylesheet-only change is a "css"
#   change; an image (new or edited) or a public file is an "asset" change
#   served from disk, no restart; a script is a "js" change.
#
#   ruby test/devloop_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require "net/http"
require "timeout"
require "socket"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-devloop")
PORT = (ENV["RUSP_TEST_PORT"] || (8700 + rand(80))).to_i
APP = File.join(WORK, "blogapp")
LOG = File.join(WORK, "server.log")

def sh(*args)
  out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, *args, chdir: APP)
  raise "#{args.join(" ")} failed:\n#{out}" unless st.success?
  out
end

unless ENV["RUSP_DEVLOOP_APP"]
  out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, RUSP, "new", "blogapp", chdir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
  sh(RUSP, "generate", "scaffold", "Blog", "title:string", "body:text")
  sh(RUSP, "generate", "stimulus", "hello")
  # a live page (Rusp::Live): a count the server keeps and a field
  FileUtils.mkdir_p(File.join(APP, "app/live"))
  File.write(File.join(APP, "app/live/counter_live.rb"), "class CounterLive < Rusp::Live\n  def mount(params)\n    @count = 0\n  end\n\n  def inc(params)\n    @count += 1\n  end\nend\n")
  File.write(File.join(APP, "app/live/counter_live.html.erb"), "<h1>Counter</h1>\n<p>Count: <output id=\"count\"><%= @count %></output></p>\n<button id=\"inc\" rusp-click=\"inc\">+1</button>\n<input id=\"note\" name=\"note\" type=\"text\">\n")
  routes = File.join(APP, "config/routes.rb")
  File.write(routes, File.read(routes).sub("Rusp.routes do\n", "Rusp.routes do\n  live \"/counter\", CounterLive\n  cable \"/cable\"\n"))
  layout = File.join(APP, "app/views/layouts/application.html.erb")
  File.write(layout, File.read(layout).sub("<%= javascript_importmap_tags %>\n", "<%= javascript_importmap_tags %>\n  <%= rusp_javascript_tag %>\n"))
  sh(RUSP, "db:migrate")
end
CONTROLLER = File.join(APP, "app/controllers/blogs_controller.rb")
GOOD = File.read(CONTROLLER)
File.write(CONTROLLER, GOOD.sub("@blog = Blog.new\n", "@blog = Blog.ne\n"))

SERVER = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "1", "RUSP_ENV" => nil, "RUSP_SKIP_SPINEL_CHECK" => "1" },
                       RUSP, "server", chdir: APP, out: LOG, err: [:child, :out], pgroup: true)
Minitest.after_run do
  begin
    Process.kill("TERM", -SERVER)
    Timeout.timeout(20) { Process.wait(SERVER) }
  rescue StandardError
    Process.kill("KILL", -SERVER) rescue nil
  end
  FileUtils.rm_rf(WORK) unless ENV["RUSP_DEVLOOP_KEEP"]
end

def get(path, accept = "text/html")
  Net::HTTP.start("127.0.0.1", PORT, read_timeout: 60) { |h| h.get(path, { "Accept" => accept }) }
end

def live
  JSON.parse(get("/rusp/dev/live", "application/json").body)
end

def wait_for(what, timeout = 600)
  deadline = Time.now + timeout
  loop do
    v = begin
      yield
    rescue StandardError
      nil
    end
    return v if v
    raise "#{what} never happened; server log:\n#{File.read(LOG)[-4000..]}" if Time.now > deadline
    sleep 0.5
  end
end

wait_for("the server answering") { get("/up").code.to_i < 500 }

class DevLoopTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def test_a_the_checks_report_the_typo_at_boot
    line = wait_for("the boot check", 300) { File.read(LOG).lines.find { |l| l.include?("undefined method 'ne'") } }
    assert_match "app/controllers/blogs_controller.rb:12", line
    assert_match "did you mean 'new'?", line
    p = live["problems"]
    assert_equal [["app/controllers/blogs_controller.rb", 12]], p.map { |x| [x["file"], x["line"]] }
  end

  # While the checks hold an error, the app answers nothing else (as a
  # compile error stops it): every request gets the check's error page,
  # the action the typo is in and the others; assets and the live-reload
  # client still load; one "blocked" line per request in the log.
  def test_b_a_check_error_blocks_every_request
    r = get("/blogs/new")
    assert_equal "500", r.code
    assert_match "text/html", r["content-type"]
    b = r.body
    assert_match "undefined method &#39;ne&#39; for class Blog", b
    assert_match "app/controllers/blogs_controller.rb:12", b
    assert_match "@blog = Blog.ne", b # the code around the line
    assert_match "did you mean &#39;new&#39;?", b # the checks' suggestion
    assert_match "/rusp/dev/live.js", b
    other = get("/blogs") # an action the typo is not in
    assert_equal "500", other.code
    assert_match "undefined method &#39;ne&#39;", other.body
    t = get("/blogs", "*/*")
    assert_equal "500", t.code
    assert_match "text/plain", t["content-type"]
    assert_match "app/controllers/blogs_controller.rb:12: undefined method 'ne' for class Blog", t.body
    assert_equal "200", get("/rusp/dev/live.js", "*/*").code
    css = Dir.glob(File.join(APP, "app/assets/stylesheets/*.css")).first
    assert_equal "200", get("/assets/#{File.basename(css)}", "text/css").code if css
    assert_match(/blocked  GET \/blogs: 1 check error, see above/, File.read(LOG))
    refute_match(/Started GET "\/blogs" for/, File.read(LOG), "no request log for a blocked request")
  end

  def test_c_pages_carry_the_client_and_the_endpoint_is_quiet
    r = get("/blogs")
    assert_equal "500", r.code # (still the check's error page)
    assert_match(%r{<script id="rusp-live" data-turbo-permanent src="/rusp/dev/live.js"[^>]* data-boot="[^"]+"}, r.body)
    before = File.binread(LOG).scan("/rusp/dev/live").size
    s = live
    assert s["boot"].is_a?(String) && !s["boot"].empty?
    assert_match "check.txt", s["state"] # (pages reload when the checks' errors come or go)
    js = get("/rusp/dev/live.js", "*/*")
    assert_match "javascript", js["content-type"]
    assert_match "sessionStorage", js.body
    assert_match "/rusp/dev/socket", js.body # pushed over a WebSocket...
    refute_match(/setTimeout\(poll/, js.body) # ...never asked for on a timer
    sleep 0.5
    assert_equal before, File.binread(LOG).scan("/rusp/dev/live").size, "no request log lines for the client's polls"
  end

  # The fix of the typo is a method edit: patched into the running app.
  def test_d_a_fix_reloads_and_clears
    s = live
    File.write(CONTROLLER, GOOD)
    wait_for("the fix served") { get("/blogs/new").code == "200" }
    wait_for("the problems cleared", 120) { live["problems"].empty? }
    assert_equal "200", get("/blogs").code # (nothing blocked once the check is clean)
    assert_match(/\A\d+ code\z/, live["change"])
    assert_equal s["boot"], live["boot"], "no restart"
    # a change to the class's shape (a new callback line) reloads the whole app
    File.write(CONTROLLER, GOOD.sub("class BlogsController < ApplicationController\n", "class BlogsController < ApplicationController\n  # a comment line\n  before_action :noop_hook\n  def noop_hook\n  end\n"))
    wait_for("the full reload") { live["boot"] != s["boot"] }
    assert_match(/\A\d+ full\z/, live["change"])
    shaped = live["boot"]
    File.write(CONTROLLER, GOOD) # (the shape changes back: a whole reload too, done before the next test edits)
    wait_for("the reload back") { live["boot"] != shaped && get("/blogs/new").code == "200" }
  end

  def test_e_a_view_that_does_not_build
    view = File.join(APP, "app/views/blogs/index.html.erb")
    good = File.read(view)
    File.write(view, good + "\n<% if true %>\n<%= 1 \n")
    wait_for("the build error") { live["state"].include?("build.txt") }
    r = get("/blogs")
    assert_equal "500", r.code
    assert_match "did not build", r.body
    assert_match "/rusp/dev/live.js", r.body
    assert_operator get("/up", "*/*").code.to_i, :<, 500 # the server keeps running
    File.write(view, good)
    wait_for("the build error cleared") { live["state"].empty? }
    assert_equal "200", get("/blogs").code
  end

  # A stylesheet edit rebuilds nothing: the app serves it from disk at
  # its (old) digested URL; no restart.
  def test_f_a_stylesheet_edit_needs_no_restart
    css = Dir.glob(File.join(APP, "app/assets/stylesheets/*.css")).first
    skip "no stylesheet" if css.nil?
    s = wait_for("a settled app") { a = live; sleep 0.5; b = live; a == b ? b : nil }
    File.write(css, File.read(css) + "\n.rusp-devloop-test { color: red; }\n")
    wait_for("the css change") { live["change"].to_i > s["change"].to_i }
    assert_match(/\A\d+ css\z/, live["change"])
    assert_equal s["boot"], live["boot"], "no restart"
    href = get("/blogs").body[%r{href="(/assets/[^"]+\.css)"}, 1]
    assert_match ".rusp-devloop-test", get(href, "text/css").body
  end

  # A template edit: tmp/rusp/views.rb alone, loaded by the running app.
  def test_h_a_template_edit_needs_no_restart
    view = File.join(APP, "app/views/blogs/index.html.erb")
    good = File.read(view)
    sleep 1 # (the previous test's last change settles)
    s = wait_for("a settled app") { a = live; sleep 0.5; b = live; a == b ? b : nil }
    t = Time.now
    File.write(view, good + "\n<p id=\"hot\">hot view</p>\n")
    wait_for("the view change") { live["change"].to_i > s["change"].to_i }
    assert_match(/\A\d+ view\z/, live["change"])
    assert_equal s["boot"], live["boot"], "no restart"
    wait_for("the new view served", 30) { get("/blogs").body.include?("hot view") }
    puts "\n  template edit to new page: #{((Time.now - t) * 1000).round} ms"
    File.write(view, good)
  end

  # A nonce-based Content-Security-Policy: the client's tag carries the
  # nonce the response's policy names.
  def test_g_the_client_carries_the_csp_nonce
    init = File.join(APP, "config/initializers/csp.rb")
    FileUtils.mkdir_p(File.dirname(init))
    boot = live["boot"]
    File.write(init, "Rusp.content_security_policy do |p|\n  p.default_src :self\n  p.script_src :self, :nonce\nend\n")
    wait_for("the reload") { live["boot"] != boot }
    r = get("/blogs")
    csp = r["content-security-policy"].to_s
    nonce = csp[/'nonce-([^']+)'/, 1]
    assert nonce, csp
    assert_match(%r{<script id="rusp-live" data-turbo-permanent src="/rusp/dev/live.js" nonce="#{Regexp.escape(nonce)}"}, r.body)
  ensure
    if init && File.exist?(init)
      # (removing the initializer is a whole reload too: done before the next
      # test, whose edit must not land in it)
      before = live["boot"]
      File.delete(init)
      wait_for("the reload without the initializer") { live["boot"] != before }
    end
  end

  # A method body edit: the methods patched into the running app, no restart.
  def test_i_a_method_edit_needs_no_restart
    sleep 1
    s = wait_for("a settled app") { a = live; sleep 0.5; b = live; a == b ? b : nil }
    t = Time.now
    File.write(CONTROLLER, GOOD.sub("@blog = Blog.new\n", "@blog = Blog.new(title: \"patched in place\")\n"))
    wait_for("the method change") { live["change"].to_i > s["change"].to_i }
    assert_match(/\A\d+ code\z/, live["change"])
    assert_equal s["boot"], live["boot"], "no restart"
    wait_for("the patched method serving", 30) { get("/blogs/new").body.include?("patched in place") }
    puts "\n  method edit to new page: #{((Time.now - t) * 1000).round} ms"
    File.write(CONTROLLER, GOOD)
    wait_for("the method restored", 30) { !get("/blogs/new").body.include?("patched in place") }
  end

  # In a browser: a Turbo visit keeps one live-reload client (its script
  # is kept by the visit), and an edit of the template on screen after
  # the visit still reaches the page (test/browser/live_reload.mjs).
  def test_j_live_reload_after_a_turbo_visit
    node = `command -v node`.strip
    skip "no node" if node.empty?
    edit = File.join(APP, "app/views/blogs/new.html.erb")
    original = File.read(edit)
    out, st = Open3.capture2e(node, File.join(ROOT, "test/browser/live_reload.mjs"), "--url", "http://127.0.0.1:#{PORT}",
                              "--from", "/blogs", "--link", "a[href=\"/blogs/new\"]", "--to", "/blogs/new", "--edit", edit)
    out = out.force_encoding(Encoding::UTF_8).scrub
    skip out.strip if st.exitstatus == 2
    assert st.success?, out
    assert_match "PASS", out
  ensure
    File.write(edit, original) if edit && original
  end

  # Code that does not boot (a syntax error in a method), then its fix: the
  # fix is a whole reload, not a method patch of the process that predates
  # the failed reload, and the pages serve again with no error file left.
  def test_k_a_fix_after_code_that_does_not_boot
    sleep 1
    wait_for("a settled app") { a = live; sleep 0.5; b = live; a == b ? b : nil }
    File.write(CONTROLLER, GOOD.sub("@blog = Blog.new\n", "@blog = Blog.new\n    def qa_marker(\n")) # (in a method body: the file keeps its shape)
    wait_for("the boot error") { live["state"].include?("boot.txt") }
    r = get("/blogs")
    assert_equal "500", r.code
    assert_equal 2, r.body.scan("The new code does not boot").size, "the title once on the page (and in <title>)"
    File.write(CONTROLLER, GOOD)
    wait_for("the boot error cleared") { live["state"].empty? }
    r = get("/blogs")
    assert_equal "200", r.code
    assert_match "text/html", r["content-type"]
    refute File.exist?(File.join(APP, "tmp/rusp_dev/boot.txt"))
    refute File.exist?(File.join(APP, "tmp/rusp_dev/build.txt"))
  end

  # The held request (the client's fallback where no WebSocket connects):
  # answered at once for another status, held while nothing changes, and
  # answered when something does.
  def test_m_the_held_request
    sleep 1
    s = wait_for("a settled app") { a = live; sleep 0.5; b = live; a == b ? b : nil }
    assert_match(/\A\h+\z/, s["sig"])
    assert_equal s["boot"], JSON.parse(get("/rusp/dev/live?since=other", "application/json").body)["boot"]
    sock = TCPSocket.new("127.0.0.1", PORT)
    sock.write("GET /rusp/dev/live?since=#{s["sig"]} HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: application/json\r\nConnection: close\r\n\r\n")
    t = Time.now
    reply = +""
    reply << sock.readpartial(65_536) until reply.include?("\r\n\r\n") # (the head goes out at once, the body when there is news)
    assert_nil IO.select([sock], nil, nil, 2), "held while nothing changes"
    css = Dir.glob(File.join(APP, "app/assets/stylesheets/*.css")).first
    good = File.read(css)
    File.write(css, good + "\n.rusp-devloop-held { color: blue; }\n")
    refute_nil IO.select([sock], nil, nil, 20), "answered once something changed"
    while (chunk = (sock.readpartial(65_536) rescue nil))
      reply << chunk
    end
    took = Time.now - t
    assert_operator took, :>=, 2
    st = JSON.parse(reply[/\{"boot".*\}/m].to_s)
    assert_match(/\A\d+ css\z/, st["change"])
    refute_equal s["sig"], st["sig"]
  ensure
    sock&.close
    File.write(css, good) if css && good
  end

  # In a browser, measured as DevTools counts it: nothing to /rusp/dev/*
  # while idle, a stylesheet edit without a page load, template, Stimulus
  # and Ruby edits in place, errors shown and cleared, and a live view
  # rendered again over its socket with its state (test/browser/live_push.mjs).
  def test_n_pushed_changes_in_a_browser
    node = `command -v node`.strip
    skip "no node" if node.empty?
    sleep 1
    wait_for("a settled app") { a = live; sleep 0.5; b = live; a == b ? b : nil }
    out, st = Open3.capture2e(node, File.join(ROOT, "test/browser/live_push.mjs"), "--url", "http://127.0.0.1:#{PORT}",
                              "--app", APP, "--idle", (ENV["RUSP_DEVLOOP_IDLE"] || "10"), "--live", "/counter", "--assert")
    out = out.force_encoding(Encoding::UTF_8).scrub
    skip out.strip if st.exitstatus == 2
    puts "\n" + out.lines.grep(/\A(time|idle|live template)/).map { |l| "  " + l }.join
    assert st.success?, out
    assert_match "PASS", out
  end

  # The dashboard names the app by its folder (the interpreter runs
  # tmp/rusp/main.rb) and shows no binary size: there is no binary.
  def test_l_the_dashboard_names_the_app
    sh(RUSP, "admin:create", "dash@example.com", "--password", "dash-horse-9") # (the dashboard asks for an admin)
    cookies = {}
    call = lambda do |req|
      req["Cookie"] = cookies.map { |k, v| "#{k}=#{v}" }.join("; ") unless cookies.empty?
      res = Net::HTTP.start("127.0.0.1", PORT, read_timeout: 60) { |h| h.request(req) }
      Array(res.get_fields("set-cookie")).each { |c| k, v = c.split(";", 2)[0].split("=", 2); cookies[k] = v }
      res
    end
    login = call.call(Net::HTTP::Get.new("/admin/login"))
    post = Net::HTTP::Post.new("/admin/login")
    post.set_form_data("email" => "dash@example.com", "password" => "dash-horse-9",
                       "authenticity_token" => login.body[/name="authenticity_token" value="([^"]+)"/, 1].to_s)
    assert_equal "303", call.call(post).code
    r = call.call(Net::HTTP::Get.new("/dashboard"))
    assert_equal "200", r.code, r.body[0, 500]
    assert_includes r.body, "<h1>blogapp</h1>"
    refute_includes r.body, "main.rb"
    refute_includes r.body, ">Binary<"
  end

  # The checks look at every Ruby file of the app, not only controllers: a
  # bad call saved in each kind of file is reported in the terminal and
  # blocks the pages until the file is fixed.
  def test_o_the_checks_cover_every_ruby_file
    FileUtils.mkdir_p(File.join(APP, "app/helpers"))
    FileUtils.mkdir_p(File.join(APP, "app/jobs"))
    FileUtils.mkdir_p(File.join(APP, "config/initializers"))
    cases = [
      ["model", "app/models/blog.rb", "class Blog < ApplicationRecord\n", "  def devloop_model_probe\n    Blog.fnd_model(1)\n  end\n", "fnd_model"],
      ["model method", "app/models/blog.rb", "class Blog < ApplicationRecord\n", "  def devloop_model_probe\n    titel_upcase(1)\n  end\n", "titel_upcase"],
      ["mailer", "app/mailers/authentication_mailer.rb", nil, "  def devloop_mailer_probe\n    Blog.fnd_mailer(1)\n  end\n", "fnd_mailer"],
      ["concern", "app/controllers/concerns/authentication.rb", "module Authentication\n", "  def devloop_concern_probe\n    Blog.fnd_concern(1)\n  end\n", "fnd_concern"],
      ["helper", "app/helpers/devloop_probe_helper.rb", :new, "module DevloopProbeHelper\n  def devloop_helper_probe\n    Blog.fnd_helper(1)\n  end\nend\n", "fnd_helper"],
      ["job", "app/jobs/devloop_probe_job.rb", :new, "class DevloopProbeJob < Rusp::Job\n  def perform\n    Blog.fnd_job(1)\n  end\nend\n", "fnd_job"],
      ["initializer", "config/initializers/devloop_probe.rb", :new, "DEVLOOP_PROBE = 1\nBlog.fnd_init(1) if false\n", "fnd_init"]
    ]
    cases.each do |kind, rel, anchor, code, name|
      path = File.join(APP, rel)
      before = File.exist?(path) ? File.read(path) : nil
      if anchor == :new
        File.write(path, code)
      else
        head = anchor || before[/\Aclass [^\n]*\n/] || before.lines.find { |l| l.start_with?("class ") }
        File.write(path, before.sub(head, head + code))
      end
      line = wait_for("the #{kind} check error", 180) { File.read(LOG).lines.find { |l| l.include?("undefined method '#{name}'") && l.include?(rel) } }
      assert_match(/error  #{Regexp.escape(rel)}:\d+  undefined method '#{name}' for (class Blog|an instance of Blog)/, line, kind)
      r = wait_for("the #{kind} error page", 60) { x = get("/blogs"); x.code == "500" && x.body.include?("#{name}") ? x : nil }
      assert_match rel, r.body, kind
      if before.nil?
        File.delete(path)
      else
        File.write(path, before)
      end
      wait_for("the #{kind} fix serving", 180) { get("/blogs").code == "200" }
    end
  end

  # An image and a public file: served from disk as they are, an "asset"
  # change the page swaps in place (no restart); a new image is one too; a
  # script is a "js" change.
  def test_p_images_and_scripts_reload
    sleep 1
    s = wait_for("a settled app") { a = live; sleep 0.5; b = live; a == b ? b : nil }
    dir = File.join(APP, "app/assets/images")
    FileUtils.mkdir_p(dir)
    img = File.join(dir, "devloop-probe.png")
    File.binwrite(img, "\x89PNG\r\n\x1A\none".b)
    st = wait_for("the new image") { x = live; x["change"].to_i > s["change"].to_i ? x : nil }
    assert_match(/\A\d+ asset\z/, st["change"])
    assert_equal ["app/assets/images/devloop-probe.png"], st["files"]
    assert_equal s["boot"], st["boot"], "no restart"
    r = get("/assets/devloop-probe.png", "image/*")
    assert_equal "200", r.code
    assert_equal "image/png", r["content-type"]
    assert_equal "one", r.body.b[-3..]
    File.binwrite(img, "\x89PNG\r\n\x1A\ntwo".b)
    st2 = wait_for("the image edit") { x = live; x["change"].to_i > st["change"].to_i ? x : nil }
    assert_match(/\A\d+ asset\z/, st2["change"])
    assert_equal "two", get("/assets/devloop-probe.png", "image/*").body.b[-3..]
    assert_equal "two", get("/assets/devloop-probe-0123456789abcdef.png", "image/*").body.b[-3..], "a fingerprinted URL serves the file as it is"
    robots = File.join(APP, "public/robots.txt")
    old_robots = File.exist?(robots) ? File.read(robots) : nil
    File.write(robots, "# devloop probe\n")
    st3 = wait_for("the public file edit") { x = live; x["change"].to_i > st2["change"].to_i ? x : nil }
    assert_match(/\A\d+ asset\z/, st3["change"])
    assert_match "devloop probe", get("/robots.txt", "*/*").body
    js = Dir.glob(File.join(APP, "app/javascript/controllers/*_controller.js")).first || Dir.glob(File.join(APP, "app/javascript/**/*.js")).first
    good_js = File.read(js)
    File.write(js, good_js + "\n// devloop probe\n")
    st4 = wait_for("the script edit") { x = live; x["change"].to_i > st3["change"].to_i ? x : nil }
    assert_match(/\A\d+ js\z/, st4["change"])
    assert_equal s["boot"], st4["boot"], "no restart"
    js_client = get("/rusp/dev/live.js", "*/*").body
    assert_match "bumpAssets", js_client # (the page swaps images, icons and backgrounds by URL)
  ensure
    File.write(js, good_js) if js && good_js
    if robots
      old_robots.nil? ? FileUtils.rm_f(robots) : File.write(robots, old_robots)
    end
    if img && File.exist?(img)
      b = live["boot"]
      File.delete(img) # (a deleted image: the whole reload builds the assets again)
      wait_for("the reload without the image") { live["boot"] != b }
    end
  end
end
