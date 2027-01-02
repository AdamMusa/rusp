# Black-box tests of telemetry, tracing, the dashboard and the job monitor,
# against examples/ops (a compiled app with config/telemetry.rb):
# events and handlers fire, metrics aggregate across worker processes,
# histogram percentiles, W3C trace propagation, request ids in logs,
# secrets filtered everywhere, dashboard pages render and update over
# WebSockets, access control in production (404 / basic auth / authorize
# rule), CSRF on actions, job retry / discard / retry-all / pause-resume,
# counters surviving a worker restart, and Prometheus output that parses.
#
#   ruby test/telemetry_feature_test.rb [examples/ops/bin/ops]
#
# Builds the example first when its binary is missing or older than its
# sources or the framework.
require "minitest/autorun"
require "net/http"
require "json"
require "tmpdir"
require "timeout"
require "socket"
require "securerandom"
require "base64"
require "digest"
require "uri"
require "cgi"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
APP_DIR = File.join(ROOT, "examples/ops")
BIN = File.expand_path(ARGV.shift || File.join(APP_DIR, "bin/ops"))

def ops_stale?
  return true unless File.exist?(BIN)
  built = File.mtime(BIN)
  srcs = Dir.glob(File.join(APP_DIR, "{app,config,db,public}/**/*")) + Dir.glob(File.join(ROOT, "lib/**/*.{rb,js,css}")) +
         [File.join(ROOT, "bin/rusp")]
  srcs.any? { |f| File.file?(f) && File.mtime(f) > built }
end

if ops_stale?
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    ok = system({ "SPINEL" => ENV["SPINEL"] || File.expand_path("~/spinel-src-dl/spinel/spinel") }, File.join(ROOT, "cli/build.sh"))
    abort "could not build bin/rusp" unless ok
  end
  abort "rusp build failed" unless system(rusp, "build", chdir: APP_DIR, out: File::NULL)
end

BASE_PORT = (ENV["RUSP_TEST_PORT"] || (8440 + rand(20))).to_i
PORT = BASE_PORT
DIR = Dir.mktmpdir("rusp-telemetry")
LOG = File.join(DIR, "server.log")
SECRET = "s" * 64
PASSWORD = "dash-pw-#{SecureRandom.hex(4)}"

def wait_port(port)
  Timeout.timeout(20) do
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
end

def start_server(port, env, log)
  # RUSP_ELASTIC=0: both workers accept and keep what they accept
  # (elastic workers would put this light load on one), so requests reach
  # both, as the cross-worker aggregation tests need.
  base = { "PORT" => port.to_s, "RUSP_WORKERS" => "2", "RUSP_ELASTIC" => "0",
           "DATABASE_PATH" => File.join(DIR, "ops-#{port}.sqlite3"),
           "RUSP_ENV" => "production", "SECRET_KEY_BASE" => SECRET, "RUSP_TELEMETRY_SLOW_MS" => "200",
           "RUSP_OTLP_ENDPOINT" => "" }
  pid = Process.spawn(base.merge(env), [BIN, BIN], out: log, err: log, chdir: DIR)
  wait_port(port)
  pid
end

# A stand-in OpenTelemetry collector: records every POST (path, JSON body).
COLLECTED = Queue.new
COLLECTOR = TCPServer.new("127.0.0.1", 0)
Thread.new do
  loop do
    s = COLLECTOR.accept
    Thread.new(s) do |c|
      line = c.gets("\r\n").to_s
      len = 0
      while (h = c.gets("\r\n")) && h != "\r\n"
        len = h.split(":", 2)[1].to_i if h.downcase.start_with?("content-length:")
      end
      body = len > 0 ? c.read(len) : ""
      COLLECTED << [line.split(" ")[1], body]
      c.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
      c.close
    rescue StandardError
      nil
    end
  end
end
OTLP_URL = "http://127.0.0.1:#{COLLECTOR.addr[1]}"

MASTER = start_server(PORT, { "RUSP_DASHBOARD_PASSWORD" => PASSWORD, "RUSP_OTLP_ENDPOINT" => OTLP_URL }, LOG)
EXTRA = []
Minitest.after_run do
  ([MASTER] + EXTRA).each do |pid|
    Process.kill("TERM", pid) rescue nil
    Process.wait(pid) rescue nil
  end
end

def http(verb, path, body: nil, headers: {}, port: PORT, auth: true, form: nil)
  r = Net::HTTP.const_get(verb.capitalize).new(path) # rusp:disable spinel/const-get (a test helper under Ruby, not compiled)
  r.basic_auth("admin", PASSWORD) if auth
  headers.each { |k, v| r[k] = v }
  r.set_form_data(form) if form
  r.body = body if body
  Net::HTTP.start("127.0.0.1", port) { |h| h.request(r) }
end

def get(path, **kw)
  http("Get", path, **kw)
end

# A fresh connection per request, so the kernel spreads them over workers.
def hit(path, headers = {})
  get(path, headers: headers, auth: false)
end

# Prometheus text -> { "name{labels}" => value }, checking the format.
def prometheus
  body = get("/rusp/metrics", auth: false).body
  types = {}
  samples = {}
  body.each_line do |l|
    l = l.chomp
    next if l.empty?
    if l.start_with?("# HELP ")
      assert_match(/\A# HELP [a-zA-Z_:][a-zA-Z0-9_:]* .+\z/, l)
    elsif l.start_with?("# TYPE ")
      m = l.match(/\A# TYPE ([a-zA-Z_:][a-zA-Z0-9_:]*) (counter|gauge|summary|histogram|untyped)\z/)
      assert m, "bad TYPE line: #{l}"
      types[m[1]] = m[2]
    else
      m = l.match(/\A([a-zA-Z_:][a-zA-Z0-9_:]*)(\{((?:[a-zA-Z_][a-zA-Z0-9_]*="(?:[^"\\]|\\.)*",?)*)\})? (-?[0-9.e+-]+|\+Inf|NaN)\z/)
      assert m, "bad sample line: #{l.inspect}"
      base = m[1].sub(/_(bucket|sum|count)\z/, "")
      assert types.key?(m[1]) || types.key?(base), "sample #{m[1]} has no TYPE"
      samples[m[1] + (m[2] || "")] = m[4] == "+Inf" ? Float::INFINITY : m[4].to_f
    end
  end
  [samples, types]
end

def metric(samples, name)
  samples[name] or flunk("no #{name} in /rusp/metrics; have: #{samples.keys.grep(/#{name[/\A\w+/]}/).first(10)}")
end

def wait_for(what, timeout = 10)
  v = nil
  Timeout.timeout(timeout, Minitest::Assertion, "timed out waiting for #{what}") do
    until (v = yield)
      sleep 0.1
    end
  end
  v
end

def text(html)
  CGI.unescapeHTML(html.gsub(/<(script|style)[^>]*>.*?<\/\1>/m, "").gsub(/<[^>]+>/, " ")).gsub(/\s+/, " ")
end

# The HTML a live diff carries (its strings, in order): the dashboard's
# diff is a list of blocks (Rusp::LiveBlocks), not one slot.
def diff_html(d)
  case d
  when String then d
  when Array then d.map { |x| diff_html(x) }.join
  when Hash then d.values.map { |x| diff_html(x) }.join
  else ""
  end
end

# A browser session on the dashboard: basic auth, the session cookie, the
# CSRF token of the last page.
class Dash
  attr_reader :csrf, :last

  def initialize(port = PORT)
    @port = port
    @cookie = nil
  end

  def get(path)
    r = Net::HTTP::Get.new(path)
    req(r)
    m = @last.body.to_s.match(/<meta name="csrf-token" content="([^"]*)"/)
    @csrf = CGI.unescapeHTML(m[1]) if m
    @last
  end

  def post(path, form)
    r = Net::HTTP::Post.new(path)
    r.set_form_data(form)
    req(r)
  end

  def req(r)
    r.basic_auth("admin", PASSWORD)
    r["Cookie"] = @cookie if @cookie
    @last = Net::HTTP.start("127.0.0.1", @port) { |h| h.request(r) }
    sc = @last.get_fields("set-cookie")
    @cookie = sc.map { |c| c.split(";").first }.join("; ") if sc && !sc.empty?
    @last
  end
end

class WSClient
  def initialize(path, port = PORT)
    @sock = TCPSocket.new("127.0.0.1", port)
    key = Base64.strict_encode64(SecureRandom.random_bytes(16))
    @sock.write("GET #{path} HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                "Sec-WebSocket-Key: #{key}\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Protocol: actioncable-v1-json\r\n\r\n")
    @status = @sock.gets("\r\n").to_s
    while (l = @sock.gets("\r\n")) && l != "\r\n"; end
    @buf = +"".b
  end

  def status
    @status.split(" ")[1].to_i
  end

  def json(obj)
    payload = JSON.generate(obj).b
    mask = SecureRandom.random_bytes(4).bytes
    n = payload.bytesize
    f = [0x81].pack("C")
    f << (n < 126 ? [0x80 | n].pack("C") : [0x80 | 126, n].pack("Cn"))
    f << mask.pack("C*") << payload.bytes.each_with_index.map { |b, i| b ^ mask[i % 4] }.pack("C*")
    @sock.write(f)
  end

  def message(timeout = 5)
    deadline = Time.now + timeout
    while Time.now < deadline
      Timeout.timeout(deadline - Time.now) do
        while @buf.bytesize < 2 || @buf.bytesize < frame_len
          @buf << @sock.readpartial(65_536).b
        end
      end
      len = frame_len
      hdr = len - payload_len
      payload = @buf.byteslice(hdr, payload_len)
      op = @buf.getbyte(0) & 0x0f
      @buf = @buf.byteslice(len, @buf.bytesize - len) || +"".b
      next unless op == 1
      m = JSON.parse(payload)
      next if m["type"] == "ping"
      return m
    end
    nil
  rescue Timeout::Error, EOFError
    nil
  end

  def payload_len
    l = @buf.getbyte(1) & 0x7f
    return l if l < 126
    return 0 if @buf.bytesize < (l == 126 ? 4 : 10)
    l == 126 ? @buf.byteslice(2, 2).unpack1("n") : @buf.byteslice(2, 8).unpack1("Q>")
  end

  def frame_len
    l = @buf.getbyte(1) & 0x7f
    hdr = l < 126 ? 2 : l == 126 ? 4 : 10
    hdr + payload_len
  end

  def close
    @sock.close
  end
end

class TelemetryTest < Minitest::Test
  def test_a_metrics_aggregate_across_workers
    before = prometheus[0]
    pid_route = 'rusp_http_requests_total{method="GET",route="/ops/pid",action="ops#pid"}'
    start_n = before[pid_route] || 0
    pids = Hash.new(0)
    sent = 0
    # Concurrent connections until two different workers have answered.
    10.times do
      threads = 8.times.map { Thread.new { hit("/ops/pid").body } }
      threads.each { |t| pids[t.value] += 1 }
      sent += 8
      break if pids.size >= 2
    end
    assert_operator pids.size, :>=, 2, "requests should reach two workers: #{pids}"
    samples = prometheus[0]
    assert_equal start_n + sent, samples[pid_route], "every worker's requests are counted"
    per_worker = samples.select { |k, _| k.start_with?("rusp_process_requests_total{process=\"worker") }
    assert_operator per_worker.count { |_, v| v > 0 }, :>=, 2, "several workers have served requests: #{per_worker}"
    assert_equal per_worker.values.sum, samples.select { |k, _| k.start_with?("rusp_process_requests_total") }.values.sum
    # App events and metrics (config/telemetry.rb), from every worker.
    orders = [["pro", 10.0, 2], ["pro", 5.5, 1], ["free", 1.25, 1], ["pro", 2.0, 4], ["free", 3.0, 2], ["team", 7.0, 3]]
    threads = orders.map { |o| Thread.new { hit("/ops/order?plan=#{o[0]}&total=#{o[1]}&items=#{o[2]}&latency=5").body } }
    assert_equal ["ok"] * orders.size, threads.map(&:value)
    samples = prometheus[0]
    assert_equal 3 + (before['ops_orders_count{plan="pro"}'] || 0), samples['ops_orders_count{plan="pro"}']
    assert_equal 2 + (before['ops_orders_count{plan="free"}'] || 0), samples['ops_orders_count{plan="free"}']
    assert_in_delta 28.75 + (before["ops_orders_total"] || 0), samples["ops_orders_total"], 1e-9
    # Built-in events feed app metrics too.
    assert_operator samples['ops_requests_by_status{status_class="2xx"}'], :>=, sent
  end

  def test_b_histogram_percentiles
    plan = "pct#{rand(1000)}"
    (1..100).each_slice(10) do |slice|
      slice.map { |i| Thread.new { hit("/ops/order?plan=#{plan}&total=1&items=#{i}&latency=#{i}") } }.each(&:join)
    end
    samples, types = prometheus
    assert_equal "summary", types["ops_orders_size"]
    p50 = metric(samples, "ops_orders_size{plan=\"#{plan}\",quantile=\"0.5\"}")
    p95 = metric(samples, "ops_orders_size{plan=\"#{plan}\",quantile=\"0.95\"}")
    p99 = metric(samples, "ops_orders_size{plan=\"#{plan}\",quantile=\"0.99\"}")
    assert_in_delta 50.0, p50, 4.0
    assert_in_delta 95.0, p95, 4.0
    assert_in_delta 99.0, p99, 2.0
    assert_equal 100, metric(samples, "ops_orders_size_count{plan=\"#{plan}\"}")
    assert_in_delta 5050.0, metric(samples, "ops_orders_size_sum{plan=\"#{plan}\"}"), 1e-6
    # The distribution is a Prometheus histogram: cumulative, ending at the count.
    assert_equal "histogram", types["ops_orders_latency"]
    buckets = samples.select { |k, _| k.start_with?("ops_orders_latency_bucket") }
    counts = buckets.values
    assert_equal counts.sort, counts, "buckets are cumulative"
    assert_equal samples["ops_orders_latency_count"], buckets['ops_orders_latency_bucket{le="+Inf"}']
    # Route latency histograms (seconds) too.
    rb = samples.select { |k, _| k.start_with?('rusp_http_request_duration_seconds_bucket{method="GET",route="/ops/order"') }
    assert_equal rb.values.sort, rb.values
    assert_equal samples['rusp_http_request_duration_seconds_count{method="GET",route="/ops/order",action="ops#order"}'],
                 rb['rusp_http_request_duration_seconds_bucket{method="GET",route="/ops/order",action="ops#order",le="+Inf"}']
  end

  def test_c_trace_propagation_and_waterfall
    tid = SecureRandom.hex(16)
    parent = SecureRandom.hex(8)
    r = hit("/ops/work?k=#{tid[0, 6]}", "traceparent" => "00-#{tid}-#{parent}-01", "X-Request-Id" => "req-#{tid[0, 8]}")
    out = r.body.split("-")
    assert_equal "00", out[0]
    assert_equal tid, out[1], "the incoming trace id is kept (and offered to outgoing calls)"
    refute_equal parent, out[2], "with a span id of its own"
    page = wait_for("the trace") do
      p = get("/rusp/dashboard/traces/#{tid}")
      p.code == "200" && p.body.include?("Waterfall") ? p : nil
    end
    t = text(page.body)
    assert_includes t, "ops#work"
    assert_includes t, parent, "parent span recorded"
    assert_includes t, "req-#{tid[0, 8]}", "the client's X-Request-Id is the request id"
    assert_match(/db SELECT COUNT\(\*\) AS n FROM "notes" WHERE "notes"."title" = \?/, t, "SQL span, fingerprinted")
    assert_includes t, "span crunch numbers"
    assert_includes t, "cache miss ops:#{tid[0, 6]}"
    assert_includes t, "cache hit ops:#{tid[0, 6]}"
    assert_includes page.body, "class=\"wf\""
    # The trace list filters by route and minimum duration.
    list = text(get("/rusp/dashboard/traces?q=ops%2Fwork").body)
    assert_includes list, tid[0, 12]
    refute_includes text(get("/rusp/dashboard/traces?q=ops%2Fwork&min_ms=100000").body), tid[0, 12]
    # A slow request and an error are always kept, whatever the sampling.
    hit("/ops/slow?ms=250")
    hit("/ops/boom")
    slow = text(get("/rusp/dashboard/requests").body)
    assert_match(%r{GET /ops/slow\?ms=250 slow}, slow)
    errs = text(get("/rusp/dashboard/traces?status=errors").body)
    assert_includes errs, "/ops/boom"
    # Job traces.
    id = http("Post", "/ops/enqueue?mode=ok", auth: false).body.to_i
    wait_for("job trace") { text(get("/rusp/dashboard/traces?kind=job").body).include?("CrunchJob ##{id} ") }
  end

  def test_d_request_ids_in_logs
    rid = "rid-#{SecureRandom.hex(6)}"
    hit("/ops/secret?user=ann&password=x", "X-Request-Id" => rid)
    wait_for("log line with request id") { File.read(LOG).include?("[#{rid}] login attempt") }
    logs = text(get("/rusp/dashboard/logs?q=#{rid}").body)
    assert_includes logs, rid[0, 16]
    assert_includes logs, "login attempt"
  end

  def test_e_secrets_never_shown
    pw = "hunter-#{SecureRandom.hex(4)}"
    tok = "tok-#{SecureRandom.hex(4)}"
    bearer = "bearer-#{SecureRandom.hex(4)}"
    cookie = "cookie-#{SecureRandom.hex(4)}"
    hit("/ops/secret?password=#{pw}&token=#{tok}&user=bob", "Authorization" => "Bearer #{bearer}", "Cookie" => "sid=#{cookie}")
    hit("/ops/work?api_key=#{tok}", "Authorization" => "Bearer #{bearer}", "Cookie" => "sid=#{cookie}")
    hit("/ops/boom")
    id = http("Post", "/ops/enqueue?mode=fail", auth: false).body.to_i
    wait_for("failed job") { text(get("/rusp/dashboard/jobs?state=failed").body).include?("crunch failed on purpose") }
    wait_for("log line") { File.read(LOG).include?("login attempt") && File.read(LOG).include?("user=bob") }
    pages = %w[home requests traces logs errors jobs metrics].map { |p| get("/rusp/dashboard/#{p}").body }
    pages << get("/rusp/dashboard/jobs/#{id}").body
    pages << get("/rusp/metrics", auth: false).body
    traces = get("/rusp/dashboard/traces").body.scan(%r{/rusp/dashboard/traces/([0-9a-f]{32})}).flatten.uniq.first(20)
    traces.each { |t| pages << get("/rusp/dashboard/traces/#{t}").body }
    [pw, tok, bearer, cookie, "tok-secret-1", "hunter2"].each do |s|
      pages.each_with_index { |p, i| refute_includes p, s, "#{s} leaked into dashboard page #{i}" }
      refute_includes File.read(LOG), s, "#{s} leaked into the log"
    end
    assert_includes text(pages[3]), "password=[FILTERED] token: [FILTERED] user=bob"
    assert_includes text(pages[7]), "\"api_token\":\"[FILTERED]\""
    assert_includes text(pages[4]), "kaboom password=[FILTERED]"
  end

  def test_f_dashboard_pages_render
    r = get("/rusp/dashboard", auth: false)
    assert_equal "401", r.code, "production needs the configured credentials"
    assert_equal "401", get("/rusp/dashboard/metrics", auth: false).code
    { "" => "Processes", "/metrics" => "Routes", "/requests" => "Recent requests", "/traces" => "Traces",
      "/database" => "Statements by fingerprint", "/websockets" => "Per worker", "/cache" => "Hit ratio",
      "/logs" => "Logs", "/errors" => "Errors", "/jobs" => "Queues" }.each do |path, needle|
      page = get("/rusp/dashboard#{path}")
      assert_equal "200", page.code, path
      assert_includes text(page.body), needle, path
      assert_includes page.body, 'rusp-live="Rusp::DashboardLive"'
      assert_includes page.body, 'content="/rusp/dashboard/cable"'
      assert_equal "no-store", page["cache-control"]
    end
    home = text(get("/rusp/dashboard").body)
    %w[Rusp Spinel Uptime Binary Load].each { |w| assert_includes home, w }
    assert_match(/worker 0 \d+ running/, home)
    assert_match(/worker 1 \d+ running/, home)
    assert_match(/job runner \d+ running/, home)
    db = text(get("/rusp/dashboard/database").body)
    assert_match(/create notes up/, db)
    assert_includes db, "notes"
    assert_equal "404", get("/rusp/dashboard/nope").code
    # Assets are embedded, fingerprinted, no CDN (the tools' one stylesheet).
    page = get("/rusp/dashboard").body
    css = page[/href="(\/rusp-tools-[0-9a-f]{16}\.css)"/, 1]
    assert css
    assert_equal "200", get(css, auth: false).code
    refute_match(%r{https?://}, page.gsub(%r{http://www\.w3\.org/2000/svg}, ""))
    # /rusp/jobs (the monitor's JSON side) is mounted with the dashboard, behind the same rules.
    assert_equal "401", get("/rusp/jobs", auth: false).code
    jobs = JSON.parse(get("/rusp/jobs").body)
    assert jobs.key?("counts") && jobs.key?("paused")
    # The fragment endpoint (fallback polling) answers the page body only.
    frag = get("/rusp/dashboard/metrics?fragment=1")
    assert_equal "200", frag.code
    refute_includes frag.body, "<html"
    assert_includes frag.body, "Routes"
  end

  def test_g_live_updates_over_websocket
    page = get("/rusp/dashboard/metrics").body
    token = CGI.unescapeHTML(page[/rusp-token="([^"]+)"/, 1])
    ws = WSClient.new("/rusp/dashboard/cable")
    assert_equal 101, ws.status
    assert_equal "welcome", ws.message["type"]
    ident = JSON.generate({ "channel" => "Rusp::LiveChannel", "token" => token })
    ws.json({ "command" => "subscribe", "identifier" => ident })
    first = nil
    confirmed = false
    3.times do
      m = ws.message
      confirmed ||= m && m["type"] == "confirm_subscription"
      first ||= m["message"] if m && m["message"].is_a?(Hash) && m["message"]["0"]
    end
    assert confirmed
    assert first, "the component renders on subscribe"
    # (the page's HTML as blocks: slot "0" holds the list, Rusp::LiveBlocks)
    assert_includes diff_html(first["0"]), "Routes"
    # Pushed by the server once a second, unasked (the browser sends no
    # tick), and only the blocks that changed.
    hit("/ops/pid")
    push = nil
    5.times do
      m = ws.message(3)
      next unless m && m["message"]
      d = m["message"].is_a?(Array) ? m["message"].first : m["message"]
      push = d if d.is_a?(Hash) && d["0"]
      break if push
    end
    assert push, "the server pushes the page's changes"
    refute_empty diff_html(push["0"])
    assert_operator JSON.generate(push).bytesize, :<, JSON.generate(first).bytesize, "a diff of the blocks that changed, not the page"
    ws.close
    # A forged token gets nothing.
    bad = WSClient.new("/rusp/dashboard/cable")
    bad.message
    bad.json({ "command" => "subscribe", "identifier" => JSON.generate({ "channel" => "Rusp::LiveChannel", "token" => token.sub(/.\z/, "x") }) })
    assert_equal "reject_subscription", bad.message["type"]
    bad.close
  end

  def test_h_job_actions
    d = Dash.new
    id = http("Post", "/ops/enqueue?mode=fail", auth: false).body.to_i
    wait_for("job #{id} failed") { text(d.get("/rusp/dashboard/jobs?state=failed").body).include?("#{id} CrunchJob") }
    detail = text(d.get("/rusp/dashboard/jobs/#{id}").body)
    assert_includes detail, "crunch failed on purpose"
    assert_includes detail, "crunch_job.rb" # backtrace
    assert_includes d.last.body, "data-confirm=", "mutating actions ask first"
    # Without the CSRF token: refused.
    assert_equal "422", d.post("/rusp/dashboard/jobs/#{id}/retry", {}).code
    assert_includes text(d.get("/rusp/dashboard/jobs/#{id}").body), "failed"
    # Retry: back to ready, then (retry_on attempts: 1) failed again.
    r = d.post("/rusp/dashboard/jobs/#{id}/retry", { "authenticity_token" => d.csrf })
    assert_equal "302", r.code
    wait_for("retried job ran") { text(d.get("/rusp/dashboard/jobs/#{id}").body).match?(/failed.*Attempts 1/) }
    # Discard.
    d.get("/rusp/dashboard/jobs?state=failed")
    assert_equal "302", d.post("/rusp/dashboard/jobs/#{id}/discard", { "authenticity_token" => d.csrf, "state" => "failed" }).code
    assert_includes text(d.get("/rusp/dashboard/jobs/#{id}").body), "not found"
    # Pause a queue: its jobs wait; resume: they run.
    d.get("/rusp/dashboard/jobs")
    assert_equal "302", d.post("/rusp/dashboard/queues/slowq/pause", { "authenticity_token" => d.csrf }).code
    jid = http("Post", "/ops/enqueue?mode=ok&queue=slowq", auth: false).body.to_i
    sleep 1.5
    assert_includes text(d.get("/rusp/dashboard/jobs?state=ready&queue=slowq").body), "#{jid} CrunchJob"
    assert_includes text(d.last.body), "paused"
    assert_equal "302", d.post("/rusp/dashboard/queues/slowq/resume", { "authenticity_token" => d.csrf }).code
    wait_for("job ran after resume") { text(d.get("/rusp/dashboard/jobs?state=done&queue=slowq").body).include?("#{jid} CrunchJob") }
    done = text(d.get("/rusp/dashboard/jobs/#{jid}").body)
    assert_match(/done.*Finished.*Waited.*Ran for/, done)
    # Retry all failed (two of them).
    a = http("Post", "/ops/enqueue?mode=fail&queue=bulk", auth: false).body.to_i
    b = http("Post", "/ops/enqueue?mode=fail&queue=bulk", auth: false).body.to_i
    wait_for("two failed") { (t = text(d.get("/rusp/dashboard/jobs?state=failed&queue=bulk").body)).include?("#{a} CrunchJob") && t.include?("#{b} CrunchJob") }
    r = d.post("/rusp/dashboard/jobs/retry_all", { "authenticity_token" => d.csrf, "queue" => "bulk" })
    assert_equal "302", r.code
    d.get(r["location"].sub(%r{\Ahttps?://[^/]+}, ""))
    assert_match(/2 failed job\(s\) queued again/, text(d.last.body))
    wait_for("failed again") { (t = text(d.get("/rusp/dashboard/jobs?state=failed&queue=bulk").body)).include?("#{a} CrunchJob") && t.include?("#{b} CrunchJob") }
    assert_equal "302", d.post("/rusp/dashboard/jobs/discard_all", { "authenticity_token" => d.csrf, "queue" => "bulk" }).code
    assert_includes text(d.get("/rusp/dashboard/jobs?state=failed&queue=bulk").body), "No failed jobs"
    # The runner's heartbeat.
    assert_match(/Heartbeat \d+s ago/, text(d.get("/rusp/dashboard/jobs").body))
  end

  def test_i_errors_grouped
    3.times { hit("/ops/boom") }
    t = text(get("/rusp/dashboard/errors").body)
    assert_match(/ArgumentError kaboom password=\[FILTERED\]/, t)
    assert_includes t, "GET /ops/boom"
    assert_includes t, "ops_controller.rb"
    assert_match(/ArgumentError.*GET \/ops\/boom (\d+)/, t)
    n = t[/GET \/ops\/boom (\d+)/, 1].to_i
    assert_operator n, :>=, 3, "one group, counted across workers"
  end

  def test_j_counters_survive_a_worker_restart
    samples = prometheus[0]
    workers = samples.select { |k, _| k.start_with?("rusp_process_requests_total{process=\"worker 0\"") }
    key = workers.keys.first
    pid = key[/pid="(\d+)"/, 1].to_i
    served = workers.values.first
    restarts = samples["rusp_process_restarts_total{process=\"worker 0\",pid=\"#{pid}\"}"]
    Process.kill("KILL", pid)
    after = wait_for("worker 0 back") do
      s = prometheus[0]
      k = s.keys.find { |x| x.start_with?("rusp_process_requests_total{process=\"worker 0\"") && !x.include?("pid=\"#{pid}\"") }
      k ? [s, k] : nil
    end
    s, k = after
    newpid = k[/pid="(\d+)"/, 1]
    assert_operator s[k], :>=, served, "the new worker keeps counting from the old one's total"
    assert_equal restarts + 1, s["rusp_process_restarts_total{process=\"worker 0\",pid=\"#{newpid}\"}"]
  end

  def test_k_access_off_in_production_unless_configured
    port = BASE_PORT + 1
    log = File.join(DIR, "noauth.log")
    pid = start_server(port, {}, log)
    EXTRA << pid
    assert_equal "404", get("/rusp/dashboard", port: port).code
    assert_equal "404", get("/rusp/dashboard/jobs", port: port).code
    ws = WSClient.new("/rusp/dashboard/cable", port)
    refute_equal 101, ws.status, "no dashboard socket either"
    ws.close
    assert_equal "200", get("/ops/pid", port: port, auth: false).code
    # An authorize rule (config/app.rb): 403 without, 200 with.
    port2 = BASE_PORT + 2
    pid2 = start_server(port2, { "OPS_ADMIN_TOKEN" => "let-me-in" }, File.join(DIR, "rule.log"))
    EXTRA << pid2
    assert_equal "403", get("/rusp/dashboard", port: port2, auth: false).code
    assert_equal "403", get("/rusp/dashboard", port: port2, auth: false, headers: { "X-Ops-Admin" => "wrong" }).code
    assert_equal "200", get("/rusp/dashboard", port: port2, auth: false, headers: { "X-Ops-Admin" => "let-me-in" }).code
    assert_equal "200", get("/rusp/dashboard/jobs", port: port2, auth: false, headers: { "X-Ops-Admin" => "let-me-in" }).code
    # Another mount path (RUSP_DASHBOARD_PATH, or Rusp.dashboard path:): the
    # pages, their links and the live socket move with it.
    port3 = BASE_PORT + 4 # (BASE_PORT + 3 is test_p_console_reporter's server)
    pid3 = start_server(port3, { "OPS_ADMIN_TOKEN" => "let-me-in", "RUSP_DASHBOARD_PATH" => "/ops-dashboard/" }, File.join(DIR, "path.log"))
    EXTRA << pid3
    admin = { "X-Ops-Admin" => "let-me-in" }
    page = get("/ops-dashboard", port: port3, auth: false, headers: admin)
    assert_equal "200", page.code
    assert_includes page.body, "href=\"/ops-dashboard/metrics\""
    assert_includes page.body, "content=\"/ops-dashboard/cable\""
    assert_equal "200", get("/ops-dashboard/jobs", port: port3, auth: false, headers: admin).code
    assert_equal "404", get("/rusp/dashboard", port: port3, auth: false, headers: admin).code
  end

  def test_l_handlers_and_console
    hit("/ops/order?plan=slowpoke&total=1&items=1&latency=950")
    wait_for("handler ran") { File.read(LOG).include?("slow order (slowpoke): 950.0 ms") }
  end

  def test_o_otlp_export_from_the_job_runner
    tid = SecureRandom.hex(16)
    hit("/ops/order?plan=otlp&total=1&items=1&latency=1")
    hit("/ops/work?k=otlp", "traceparent" => "00-#{tid}-#{SecureRandom.hex(8)}-01")
    traces = nil
    metrics = nil
    wait_for("OTLP traces and metrics", 15) do
      until COLLECTED.empty?
        path, body = COLLECTED.pop
        j = JSON.parse(body)
        if path == "/v1/traces"
          spans = j["resourceSpans"][0]["scopeSpans"][0]["spans"]
          traces = spans if spans.any? { |s| s["traceId"] == tid }
        elsif path == "/v1/metrics"
          metrics = j
        end
      end
      traces && metrics
    end
    mine = traces.select { |s| s["traceId"] == tid }
    root = mine.find { |s| s["kind"] == 2 }
    assert_equal "GET /ops/work", root["name"]
    assert root["parentSpanId"], "the caller's span is the parent"
    assert_operator mine.size, :>=, 5
    children = mine - [root]
    assert children.all? { |s| s["parentSpanId"].match?(/\A\h{16}\z/) && s["spanId"].match?(/\A\h{16}\z/) }
    db = children.find { |s| s["name"] == "SQL" }
    assert_equal "db.query.text", db["attributes"][1]["key"]
    assert_operator root["endTimeUnixNano"].to_i, :>, root["startTimeUnixNano"].to_i
    res = metrics["resourceMetrics"][0]
    assert_equal({ "key" => "service.name", "value" => { "stringValue" => "ops" } }, res["resource"]["attributes"][0])
    names = res["scopeMetrics"][0]["metrics"].map { |m| m["name"] }
    %w[http.server.requests http.server.request.duration process.memory.usage ops.orders.count].each { |n| assert_includes names, n }
    hist = res["scopeMetrics"][0]["metrics"].find { |m| m["name"] == "http.server.request.duration" }["histogram"]["dataPoints"][0]
    assert_equal hist["explicitBounds"].size + 1, hist["bucketCounts"].size
    assert_equal hist["count"].to_i, hist["bucketCounts"].sum(&:to_i)
  end

  def test_p_console_reporter
    port = BASE_PORT + 3
    log = File.join(DIR, "console.log")
    EXTRA << start_server(port, { "RUSP_TELEMETRY_CONSOLE" => "1" }, log)
    3.times { get("/ops/pid", port: port, auth: false) }
    wait_for("console line", 8) { File.read(log).match?(/telemetry: [\d.]+ req\/s, p50<=[\d.]+ms p95<=[\d.]+ms p99<=[\d.]+ms/) }
  end

  def test_m_doctor_reports_telemetry
    out = IO.popen([File.join(ROOT, "bin/rusp"), "doctor"], chdir: APP_DIR, err: [:child, :out], &:read)
    assert_match(/telemetry: on .*1 app event\(s\), 7 metric\(s\)/, out)
    assert_match(/dashboard: .*production access configured/, out)
    assert_match(%r{prometheus: GET /rusp/metrics}, out)
  end

  def test_n_build_rejects_bad_config
    Dir.mktmpdir("rusp-tm-cli") do |d|
      FileUtils.mkdir_p(File.join(d, "config"))
      File.write(File.join(d, "config/routes.rb"), "Rusp.routes do\nend\n")
      # (the older place, config/telemetry.rb: still read, with a warning naming the new one)
      File.write(File.join(d, "config/telemetry.rb"), "Rusp.telemetry do\n  counter \"x.count\", event: \"no.such\"\nend\n")
      out = IO.popen({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, [File.join(ROOT, "bin/rusp"), "build"], chdir: d, err: [:child, :out], &:read)
      refute $?.success?
      assert_match(/config\/telemetry.rb:2: unknown event "no.such"/, out)
    end
  end
end
