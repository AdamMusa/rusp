# Request logs (lib/rusp/support/request_log.rb), on
# test/fixtures/request_log_app built once for development: Started,
# Processing, filtered Parameters, SQL lines with their source and the
# query cache's CACHE lines, partials, collections, the template within
# its layout, Redirected to, Completed with the view, database and GC
# times, an error after its Completed line, job lines, colors only when
# asked for (and never with NO_COLOR); production's info lines only when
# requests are logged; JSON logs as before; the instrumentation events.
#
#   RUSP_TEST_PORT=9600 ruby test/request_log_feature_test.rb
require "minitest/autorun"
require_relative "support/engine"
Encoding.default_external = Encoding::UTF_8
require "net/http"
require "tmpdir"
require "fileutils"
require "open3"
require "json"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
PORT = (ENV["RUSP_TEST_PORT"] || "9600").to_i + 11
WORK = Dir.mktmpdir("rusp-rlog")
# REQUEST_LOG_APP=dir: a copy of the fixture already built with `rusp build --dev` (reruns skip the build)
APP = ENV["REQUEST_LOG_APP"] || File.join(WORK, "rlapp")
Minitest.after_run { FileUtils.rm_rf(WORK) }

SKIP_REASON = File.executable?(RUSP) ? nil : "bin/rusp is not built (cli/build.sh)"
BIN = File.join(APP, "tmp/rusp/#{File.basename(APP)}-dev")

if SKIP_REASON.nil? && ENV["REQUEST_LOG_APP"].nil?
  FileUtils.cp_r(File.join(ROOT, "test/fixtures/request_log_app"), APP)
end
if SKIP_REASON.nil? && ENV["REQUEST_LOG_APP"].nil? && RuspTestEngine.compile?
  out, st = Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1", "RUSP_BUILD_JOBS" => ENV["RUSP_BUILD_JOBS"] || "2" },
                            RUSP, "build", "--dev", chdir: APP)
  raise "rusp build --dev failed:\n#{out}" unless st.success? && File.executable?(BIN)
end

class RequestLogTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip SKIP_REASON if SKIP_REASON
  end

  # Runs the app with env, yields, and answers what it logged.
  def serve(env)
    log = File.join(WORK, "server.log")
    File.write(log, "")
    pid = Process.spawn({ "PORT" => PORT.to_s, "RUSP_WORKERS" => "0", "SECRET_KEY_BASE" => "r" * 64,
                          "DATABASE_PATH" => File.join(WORK, "db.sqlite3"), "NO_COLOR" => nil, "RUSP_LOG_COLOR" => nil }.merge(env),
                        *RuspTestEngine.argv(APP, BIN, dev: true), chdir: APP, out: log, err: [:child, :out])
    up = false
    80.times do
      up = (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")) rescue nil)
      break if up
      sleep 0.25
    end
    assert up, "the server did not start:\n#{File.read(log)}"
    yield
    sleep 0.3
    File.read(log)
  ensure
    if pid
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end

  def get(path)
    Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}#{path}"))
  end

  def post_form(path, form)
    Net::HTTP.post_form(URI("http://127.0.0.1:#{PORT}#{path}"), form)
  end

  # The block of lines one request logged, from its Started line.
  def block(log, started)
    i = log.index(started)
    assert i, "no #{started.inspect} in:\n#{log}"
    rest = log[i..]
    j = rest.index("\nStarted ", 1)
    j.nil? ? rest : rest[0, j]
  end

  def assert_in_order(text, *parts)
    at = 0
    parts.each do |p|
      i = p.is_a?(Regexp) ? (text.index(p, at)) : text.index(p, at)
      assert i, "#{p.inspect} (in order) not found in:\n#{text}"
      at = i + 1
    end
  end

  def test_a_development
    log = serve("RUSP_ENV" => "development") do
      r = post_form("/posts", "post[title]" => "Hello", "post[body]" => "World", "password" => "hunter2")
      assert_equal "302", r.code
      assert_equal "200", get("/posts/1").code
      assert_equal "200", get("/posts").code
      assert_equal "500", get("/boom").code
      assert_equal "200", get("/notify").code
    end
    refute_includes log, "hunter2", "a filtered parameter never reaches the log"
    refute_includes log, "\e[", "no colors when the log is not a terminal"

    created = block(log, "Started POST \"/posts\" for 127.0.0.1 at ")
    assert_in_order(created,
                    /Started POST "\/posts" for 127\.0\.0\.1 at \d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}\n/,
                    "Processing by PostsController#create as HTML\n",
                    "  Parameters: {\"post\" => {\"title\" => \"Hello\", \"body\" => \"World\"}, \"password\" => \"[FILTERED]\"}\n",
                    # (SQLite's statements with their values written in; a filtered column's is '[FILTERED]')
                    /  Post Create \(\d+\.\dms\)  INSERT INTO "posts" \("title", "body", "password_digest", .*VALUES \('Hello', 'World', '\[FILTERED\]'/,
                    "  ↳ app/controllers/posts_controller.rb:in 'PostsController#create'\n",
                    "Redirected to http://127.0.0.1:#{PORT}/posts/1\n",
                    /Completed 302 Found in \d+ms \(ActiveRecord: \d+\.\dms \(\d+ quer(y|ies), 0 cached\) \| GC: \d+\.\dms\)\n/)

    shown = block(log, "Started GET \"/posts/1\"")
    assert_in_order(shown,
                    "Processing by PostsController#show as HTML\n",
                    "  Parameters: {\"id\" => \"1\"}\n",
                    /  Post Load \(\d+\.\dms\)  SELECT .*FROM "posts" WHERE "posts"\."id" = 1 LIMIT 1/,
                    "  ↳ app/controllers/posts_controller.rb:in 'PostsController#show'\n",
                    /  CACHE Post Load \(0\.0ms\)  SELECT /,
                    "showing post 1\n",
                    /  Post Count \(\d+\.\dms\)  SELECT COUNT/,
                    "  ↳ app/views/posts/_meta.html.erb\n",
                    /  Rendered posts\/_meta\.html\.erb \(Duration: \d+\.\dms \| GC: \d+\.\dms\)\n/,
                    /  Rendered posts\/show\.html\.erb within layouts\/application \(Duration: \d+\.\dms \| GC: \d+\.\dms\)\n/,
                    /  Rendered layout layouts\/application\.html\.erb \(Duration: \d+\.\dms \| GC: \d+\.\dms\)\n/,
                    /Completed 200 OK in \d+ms \(Views: \d+\.\dms \| ActiveRecord: \d+\.\dms \(3 queries, 1 cached\) \| GC: \d+\.\dms\)\n/)

    listed = block(log, "Started GET \"/posts\" for")
    assert_match(/  Rendered collection of posts\/_post\.html\.erb \[1 time\] \(Duration: \d+\.\dms \| GC: \d+\.\dms\)\n/, listed)

    boom = block(log, "Started GET \"/boom\"")
    assert_in_order(boom, "Processing by PostsController#boom as HTML\n",
                    /Completed 500 Internal Server Error in \d+ms/, "ArgumentError (kaboom):\n")

    notified = block(log, "Started GET \"/notify\"")
    assert_in_order(notified,
                    /Enqueued GreetJob \(Job ID: \d+\) to Rusp\(default\) with arguments: \{"name":"ann"\}\n/,
                    "[GreetJob] [0] Performing GreetJob (Job ID: 0) from Rusp(default) with arguments: {\"name\":\"bob\"}\n",
                    "greeting bob\n",
                    /\[GreetJob\] \[0\] Performed GreetJob \(Job ID: 0\) from Rusp\(default\) in \d+\.\d\dms\n/,
                    /Completed 200 OK in \d+ms/)
    refute_match(/rusp_jobs/, notified, "the framework's own tables are not logged")
  end

  def test_b_colors_on_request_never_with_no_color
    log = serve("RUSP_ENV" => "development", "RUSP_LOG_COLOR" => "1") { get("/posts/1") }
    assert_includes log, "\e[1m\e[36mPost Load ("
    assert_includes log, "\e[1m\e[34mSELECT "
    log = serve("RUSP_ENV" => "development", "RUSP_LOG_COLOR" => "1", "NO_COLOR" => "1") { get("/posts/1") }
    refute_includes log, "\e["
    assert_includes log, "Post Load ("
  end

  def test_c_production
    log = serve("RUSP_ENV" => "production") { get("/posts/1") }
    refute_includes log, "Started GET", "production logs no request unless asked (RUSP_LOG=1)"
    log = serve("RUSP_ENV" => "production", "RUSP_LOG" => "1") do
      Net::HTTP.start("127.0.0.1", PORT) do |h|
        r = Net::HTTP::Get.new("/posts/1")
        r["X-Request-Id"] = "rid-42"
        h.request(r)
      end
    end
    assert_match(/^\d\d:\d\d:\d\d \[rusp \d+\] \[rid-42\] Started GET "\/posts\/1" for 127\.0\.0\.1 at /, log)
    assert_match(/^\d\d:\d\d:\d\d \[rusp \d+\] \[rid-42\] Processing by PostsController#show as HTML$/, log)
    assert_match(/^\d\d:\d\d:\d\d \[rusp \d+\] \[rid-42\]   Parameters: \{"id" => "1"\}$/, log)
    assert_match(/^\d\d:\d\d:\d\d \[rusp \d+\] \[rid-42\] showing post 1$/, log)
    assert_match(/^\d\d:\d\d:\d\d \[rusp \d+\] \[rid-42\] Completed 200 OK in \d+ms \(Views: .* \(3 queries, 1 cached\) \| GC: /, log)
    refute_includes log, "Post Load", "no SQL at the info level"
    refute_includes log, "Rendered", "no template lines at the info level"
    log = serve("RUSP_ENV" => "production", "RUSP_LOG" => "1", "RUSP_LOG_LEVEL" => "debug", "RUSP_LOG_SQL" => "1") { get("/posts/1") }
    assert_match(/\[rusp \d+\] \[[^\]]+\]   Post Load \(/, log)
    assert_match(/\[rusp \d+\] \[[^\]]+\] DEBUG   Rendered posts\/show\.html\.erb within layouts\/application/, log)
  end

  def test_d_json_logs_as_before
    log = serve("RUSP_ENV" => "production", "RUSP_LOG" => "1", "RUSP_LOG_FORMAT" => "json") { get("/posts/1") }
    line = log.lines.find { |l| l.include?("\"path\":\"/posts/1\"") }
    assert line, log
    h = JSON.parse(line)
    assert_equal 200, h["status"]
    refute_includes log, "Started GET"
  end

  def test_e_events
    log = serve("RUSP_ENV" => "production", "RL_EVENTS" => "1") { get("/posts/1") }
    assert_match(/^.*event process_action\.action_controller PostsController#show 200 queries=3 cached=1 view=y db=\d+\.\d+$/, log)
    assert_match(/event sql\.active_record Post Load cached=false/, log)
    assert_match(/event sql\.active_record Post Load cached=true/, log)
    assert_match(%r{event render_template\.action_view app/views/posts/show\.html\.erb layouts/application}, log)
    refute_includes log, "Started GET", "events without request logs"
  end
end
