# `rusp server`'s development loop, black-box: a new app with a scaffold
# and a typo (`Blog.ne` for Blog.new) in an action.
#
# * The checks report the typo in the terminal at boot, before any request
#   (file:line and "did you mean 'new'?").
# * The request that reaches it gets the development error page (HTML: the
#   exception, the file and line with the code, the suggestion, the
#   backtrace), with the live-reload client; JSON and curl get text.
# * /rusp/dev/live answers the client (boot, state, change, problems) and
#   writes no log line; pages carry /rusp/dev/live.js with their CSP nonce.
# * Fixing the file reloads the app (a new boot) and clears the problems;
#   a view that doesn't build makes every page the build error, and the
#   previous version keeps serving; a stylesheet-only change is a "css"
#   change.
#
#   ruby test/devloop_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"
require "json"
require "net/http"
require "timeout"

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

  def test_b_the_error_page
    r = get("/blogs/new")
    assert_equal "500", r.code
    assert_match "text/html", r["content-type"]
    b = r.body
    assert_match "NoMethodError", b
    assert_match "undefined method &#39;ne&#39; for class Blog", b
    assert_match "app/controllers/blogs_controller.rb:12", b
    assert_match "@blog = Blog.ne", b # the code around the line
    assert_match "did you mean &#39;new&#39;?", b # the checks' suggestion
    assert_match "Backtrace", b
    assert_match "/rusp/dev/live.js", b
    t = get("/blogs/new", "*/*")
    assert_match "text/plain", t["content-type"]
    assert_match "NoMethodError: undefined method 'ne'", t.body
  end

  def test_c_pages_carry_the_client_and_the_endpoint_is_quiet
    r = get("/blogs")
    assert_equal "200", r.code
    assert_match(%r{<script src="/rusp/dev/live.js"[^>]* data-boot="[^"]+"}, r.body)
    before = File.read(LOG).scan("/rusp/dev/live").size
    s = live
    assert s["boot"].is_a?(String) && !s["boot"].empty?
    assert_equal "", s["state"]
    js = get("/rusp/dev/live.js", "*/*")
    assert_match "javascript", js["content-type"]
    assert_match "sessionStorage", js.body
    sleep 0.5
    assert_equal before, File.read(LOG).scan("/rusp/dev/live").size, "no request log lines for the client's polls"
  end

  def test_d_a_fix_reloads_and_clears
    boot = live["boot"]
    File.write(CONTROLLER, GOOD)
    wait_for("the reload") { live["boot"] != boot }
    wait_for("the problems cleared", 120) { live["problems"].empty? }
    assert_equal "200", get("/blogs/new").code
    assert_match(/\A\d+ full\z/, live["change"])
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

  def test_f_a_stylesheet_change_is_a_css_change
    css = Dir.glob(File.join(APP, "app/assets/stylesheets/*.css")).first
    skip "no stylesheet" if css.nil?
    n = live["change"].to_i
    File.write(css, File.read(css) + "\n.rusp-devloop-test { color: red; }\n")
    wait_for("the css change") { live["change"].to_i > n }
    assert_match(/\A\d+ css\z/, live["change"])
  end
end
