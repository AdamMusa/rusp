# Rusp::Redis and what uses it, against real redis-server processes this
# test starts on private ports (and stops, by PID), plus a fake server for
# hostile replies:
#
# - the client (client.rb here, compiled by Spinel): commands,
#   binary-safe values, pipelining, error replies, RESP3 (maps, sets,
#   doubles), AUTH with a password and an ACL user (and a wrong one),
#   SELECT, TLS (rediss://, a throwaway CA) when redis-server supports it,
#   reconnecting after the server restarts, pub/sub, and a server that
#   answers garbage (ProtocolError, never a crash);
# - redis/ here (an app), two app servers sharing one Redis: the cache store
#   across servers (expiry, counters, clear only within its namespace), the
#   Redis cable adapter (a server-sent event stream on server B gets a
#   broadcast made on server A, once), the Redis job queue (run, retried,
#   discarded, dead, scheduled, unique; both servers' runners claim from
#   one queue), and rate limits counted across both servers.
#
#   ruby lib/rusp/integrations/redis/test/redis_feature_test.rb
#
# Ports: RUSP_TEST_PORT (default 9620) .. +9. Without redis-server the
# test is skipped (the fake-server test still runs).
require "minitest/autorun"
require "net/http"
require "json"
require "socket"
require "timeout"
require "tmpdir"
require "openssl"
require "fileutils"

ROOT = File.expand_path("../../../../..", __dir__)
SPINEL = ENV["SPINEL"] || File.join(Dir.home, "spinel-src-dl/spinel/spinel")
BASE = (ENV["RUSP_TEST_PORT"] || 9620).to_i
DIR = Dir.mktmpdir("rusp-redis")
APP_DIR = File.join(__dir__, "redis") # (the binary is named after the directory: bin/redis)
APP_BIN = File.join(APP_DIR, "bin/redis")
CLIENT = File.join(ROOT, "build/redis_client")
REDIS = `command -v redis-server 2>/dev/null`.strip
HAVE_REDIS = !REDIS.empty?

PLAIN = BASE
AUTHED = BASE + 1
TLSP = BASE + 2
FAKE = BASE + 3
APP_A = BASE + 4
APP_B = BASE + 5
SPARE = BASE + 6 # the restarted server
APP_C = BASE + 7 # rate limits pointed at a Redis that is not there
DEAD = BASE + 8  # nothing listens here

PIDS = []

def wait_port(port, secs = 15)
  Timeout.timeout(secs) do
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED, Errno::ECONNRESET
      sleep 0.05
      retry
    end
  end
end

def start_redis(port, *extra, wait: true)
  log = File.join(DIR, "redis-#{port}.log")
  pid = Process.spawn(REDIS, "--port", port.to_s, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no",
                      "--dir", DIR, *extra, out: log, err: log)
  PIDS << pid
  wait_port(port == 0 ? extra[extra.index("--tls-port") + 1].to_i : port) if wait
  pid
end

def stop(pid)
  Process.kill("TERM", pid) rescue nil
  Process.wait(pid) rescue nil
  PIDS.delete(pid)
end

# When the setup below raises, Minitest never runs its hooks: stop what was
# started. (This runs before Minitest's own at_exit, so only on an error.)
at_exit { PIDS.dup.each { |p| stop(p) } if $! }
Minitest.after_run do
  PIDS.dup.each { |p| stop(p) }
  FileUtils.rm_rf(DIR)
end

# Raw RESP from CRuby (to look at what the app wrote).
def rcmd(port, *args)
  s = TCPSocket.new("127.0.0.1", port)
  s.write("*#{args.size}\r\n" + args.map { |a| a = a.to_s; "$#{a.bytesize}\r\n#{a}\r\n" }.join)
  r = read_resp(s)
  s.close
  r
end

def read_resp(s)
  line = s.gets("\r\n").chomp("\r\n")
  case line[0]
  when "+" then line[1..]
  when "-" then "ERR " + line[1..]
  when ":" then line[1..].to_i
  when "$"
    n = line[1..].to_i
    return nil if n < 0
    v = s.read(n + 2)
    v[0, n]
  when "*"
    n = line[1..].to_i
    n < 0 ? nil : Array.new(n) { read_resp(s) }
  end
end

# ---- the throwaway CA and TLS server certificate ---------------------------------------------

module PKI
  def self.cert(cn, key, issuer: nil, issuer_key: nil, ca: false)
    c = OpenSSL::X509::Certificate.new
    c.version = 2
    c.serial = rand(2**62)
    c.subject = OpenSSL::X509::Name.parse("/CN=#{cn}")
    c.issuer = issuer ? issuer.subject : c.subject
    c.public_key = key
    c.not_before = Time.now - 3600
    c.not_after = Time.now + 86_400
    ef = OpenSSL::X509::ExtensionFactory.new
    ef.subject_certificate = c
    ef.issuer_certificate = issuer || c
    if ca
      c.add_extension(ef.create_extension("basicConstraints", "CA:TRUE", true))
      c.add_extension(ef.create_extension("keyUsage", "keyCertSign,cRLSign", true))
    else
      c.add_extension(ef.create_extension("basicConstraints", "CA:FALSE", false))
      c.add_extension(ef.create_extension("keyUsage", "digitalSignature,keyEncipherment", true))
      c.add_extension(ef.create_extension("extendedKeyUsage", "serverAuth", false))
      c.add_extension(ef.create_extension("subjectAltName", "DNS:localhost,IP:127.0.0.1", false))
    end
    c.sign(issuer_key || key, OpenSSL::Digest.new("SHA256"))
    c
  end

  CA_KEY = OpenSSL::PKey::EC.generate("prime256v1")
  CA = cert("Rusp Redis Test CA", CA_KEY, ca: true)
  KEY = OpenSSL::PKey::EC.generate("prime256v1")
  LEAF = cert("localhost", KEY, issuer: CA, issuer_key: CA_KEY)
  CA_FILE = File.join(DIR, "ca.pem")
  File.write(CA_FILE, CA.to_pem)
  File.write(File.join(DIR, "server.pem"), LEAF.to_pem)
  File.write(File.join(DIR, "server.key"), KEY.to_pem)
end

# ---- a fake server that answers each GET with a hostile reply ----------------------------------

FAKE_REPLIES = [
  "$5\r\nhello\r\n",                     # fine
  "$999999999999\r\n",                   # bulk over the limit
  "*99999999\r\n",                       # aggregate over the limit
  "+" + "x" * 70_000,                    # a line that never ends
  ":12x\r\n",                            # a bad integer
  "?what\r\n"                            # an unknown type
].freeze
FAKE_SERVER = TCPServer.new("127.0.0.1", FAKE)
Thread.new do
  loop do
    c = FAKE_SERVER.accept rescue break
    Thread.new(c) do |s|
      begin
        loop do
          req = read_resp(s)
          break if req.nil?
          k = req[1].to_s
          i = k.sub("k", "").to_i
          s.write(FAKE_REPLIES[i] || "+OK\r\n")
          s.close if i >= 1 # the client must drop the connection after a protocol error anyway
          break if i >= 1
        end
      rescue StandardError
        nil
      ensure
        s.close rescue nil
      end
    end
  end
end

# ---- builds --------------------------------------------------------------------------------

def stale?(bin, srcs)
  return true unless File.exist?(bin)
  t = File.mtime(bin)
  srcs.any? { |f| File.file?(f) && File.mtime(f) > t }
end

lib_srcs = Dir.glob(File.join(ROOT, "lib/**/*.rb"))
if stale?(CLIENT, lib_srcs + [File.join(__dir__, "client.rb")])
  FileUtils.mkdir_p(File.dirname(CLIENT))
  log = File.join(DIR, "client-build.log")
  ok = system(SPINEL, File.join(__dir__, "client.rb"), "-o", CLIENT, out: log, err: log)
  abort "redis client build failed:\n#{File.read(log).lines.last(30).join}" unless ok
end

if HAVE_REDIS && stale?(APP_BIN, lib_srcs + Dir.glob(File.join(APP_DIR, "{app,config,db}/**/*")) + [File.join(ROOT, "bin/rusp")])
  rusp = File.join(ROOT, "bin/rusp")
  unless File.exist?(rusp)
    abort "could not build bin/rusp" unless system({ "SPINEL" => SPINEL }, File.join(ROOT, "cli/build.sh"))
  end
  abort "rusp build (examples/redis) failed" unless system(rusp, "build", chdir: APP_DIR, out: File::NULL)
end

def client(mode, url, env = {})
  out = IO.popen(env, [CLIENT, mode, url], err: [:child, :out], &:read)
  warn "client #{mode} #{url}: #{out[0, 600]}" if ENV["RUSP_TEST_DEBUG"]
  out.lines.each_with_object({}) do |l, h|
    k, v = l.chomp.split("=", 2)
    next if v.nil?
    h[k] = v.start_with?("ERR:") ? v : (JSON.parse(v)[0] rescue v)
  end
end

# ---- the servers ---------------------------------------------------------------------------

if HAVE_REDIS
  start_redis(PLAIN)
  acl = File.join(DIR, "users.acl")
  File.write(acl, "user default on >server-secret ~* &* +@all\nuser app on >app-secret ~rusp:* &* +@all -flushall\n")
  start_redis(AUTHED, "--aclfile", acl)
  TLS_OK = begin
    start_redis(0, "--tls-port", TLSP.to_s, "--tls-cert-file", File.join(DIR, "server.pem"),
                "--tls-key-file", File.join(DIR, "server.key"), "--tls-ca-cert-file", PKI::CA_FILE,
                "--tls-auth-clients", "no")
    true
  rescue Timeout::Error, StandardError
    false
  end

  APP_ENV = { "RUSP_WORKERS" => "2", "RUSP_ENV" => "production", "SECRET_KEY_BASE" => "s" * 64,
              "REDIS_URL" => "redis://127.0.0.1:#{PLAIN}/0", "RUSP_CACHE_NAMESPACE" => "rusp:test:cache:",
              "RUSP_JOBS_EAGER" => "1" }.freeze
  APPS = {}
  [[APP_A, "a", {}], [APP_B, "b", {}], [APP_C, "c", { "RUSP_RATE_LIMIT_REDIS_URL" => "redis://127.0.0.1:#{DEAD}" }]].each do |port, name, extra|
    d = File.join(DIR, "app-#{name}")
    FileUtils.mkdir_p(d)
    log = File.join(d, "server.log")
    pid = Process.spawn(APP_ENV.merge("PORT" => port.to_s, "DATABASE_PATH" => File.join(d, "app.sqlite3")).merge(extra),
                        [APP_BIN, APP_BIN], out: log, err: log, chdir: d)
    PIDS << pid
    APPS[name] = [port, pid, log]
  end
  wait_port(APP_A)
  wait_port(APP_B)
  wait_port(APP_C)
end

def http(port, verb, path, form = nil)
  Net::HTTP.start("127.0.0.1", port, read_timeout: 10) do |h|
    res = verb == :get ? h.get(path) : h.post(path, form ? URI.encode_www_form(form) : "",
                                                    "Content-Type" => "application/x-www-form-urlencoded")
    [res.code.to_i, (JSON.parse(res.body) rescue res.body)]
  end
end

def eventually(secs = 6)
  t = Time.now
  loop do
    v = yield
    return v if v
    raise "timed out after #{secs}s" if Time.now - t > secs
    sleep 0.1
  end
end

class RedisClientTest < Minitest::Test
  def setup
    skip "redis-server is not installed" unless HAVE_REDIS
  end

  def test_commands_binary_values_pipelining_and_errors
    r = client("basic", "redis://127.0.0.1:#{PLAIN}")
    assert_equal "PONG", r["ping"]
    assert_equal "OK", r["set"]
    assert_equal true, r["binary_same"]
    assert_equal "OK", r["set_px_nx"]
    assert_nil r["set_nx_again"]
    assert_equal 41, r["incrby"]
    assert_equal 42, r["incr"]
    assert_equal 100, r["pipeline_size"]
    assert_equal 100, r["pipeline_last"]
    mixed = r["pipeline_mixed"]
    assert_equal "OK", mixed[0]
    assert_kind_of String, mixed[1] # the error reply sits in its slot (as text in the driver's JSON)
    assert_equal ["x", 2, ["a", "1", "b", "2"], 0], [mixed[2], mixed[3], mixed[4], mixed[5]]
    assert_equal "ERR", r["unknown"]
    assert_equal "x", r["still_works"]
    assert_equal 2, r["protocol"]
    assert_equal 300_000, r["big_len"]
    assert_equal 300_000, r["big_get"]
    assert_equal true, r["shared_same"]
    assert_equal true, r["same_connection"]
  end

  def test_resp3
    r = client("resp3", "redis://127.0.0.1:#{PLAIN}")
    assert_equal 3, r["protocol"]
    assert_equal({ "a" => "1", "b" => "2" }, r["hgetall"])
    assert_equal ["q"], r["set_reply"]
    assert_nil r["null"]
    assert_kind_of Float, r["double"]
  end

  def test_auth_password_acl_user_and_wrong_password
    r = client("auth", "redis://:server-secret@127.0.0.1:#{AUTHED}")
    assert_equal "PONG", r["ping"]
    assert_equal "PONG", r["ping3"]
    assert_equal 3, r["protocol3"]
    r = client("auth", "redis://app:app-secret@127.0.0.1:#{AUTHED}")
    assert_equal "PONG", r["ping"]
    assert_equal "PONG", r["ping3"]
    r = client("auth", "redis://app:wrong@127.0.0.1:#{AUTHED}")
    assert_match(/WRONGPASS|invalid/, r["ping"])
    assert_match(/WRONGPASS|invalid/, r["ping3"])
    r = client("auth", "redis://127.0.0.1:#{AUTHED}")
    assert_match(/NOAUTH|error/, r["ping"])
  end

  def test_select_db
    r = client("db", "redis://127.0.0.1:#{PLAIN}/3")
    assert_equal 3, r["db"]
    assert_equal "in-db", r["get"]
    assert_nil rcmd(PLAIN, "GET", "rusp:t:dbkey") # db 0 does not have it
  end

  def test_tls
    skip "redis-server was built without TLS" unless TLS_OK
    r = client("basic", "rediss://127.0.0.1:#{TLSP}", "REDIS_CA_FILE" => PKI::CA_FILE)
    assert_equal "PONG", r["ping"]
    assert_equal true, r["binary_same"]
    assert_equal 300_000, r["big_get"]
    assert_equal true, r["same_connection"] # TLS 1.3 session tickets are not mistaken for a closed connection
    r = client("auth", "rediss://127.0.0.1:#{TLSP}") # the system store does not know the test CA
    assert_match(/certificate|TLS/, r["ping"])
  end

  def test_reconnect_after_restart
    pid = start_redis(SPARE)
    io = IO.popen([CLIENT, "reconnect", "redis://127.0.0.1:#{SPARE}"], "r+")
    assert_equal "before=[\"OK\"]", io.gets.chomp
    stop(pid)
    start_redis(SPARE)
    io.puts "go"
    rest = io.read
    io.close
    assert_includes rest, "after_get=[null]" # a fresh server: the idle connection was noticed and replaced
    assert_includes rest, "after_set=[\"OK\"]"
    assert_includes rest, "after_get2=[\"2\"]"
  end

  def test_pubsub
    r = client("pubsub", "redis://127.0.0.1:#{PLAIN}")
    assert_equal [["subscribe", "rusp:t:ch", 1], ["message", "rusp:t:ch", "hello"]], r["messages"]
  end
end

class RedisHostileTest < Minitest::Test
  def test_hostile_replies_raise_protocol_errors
    r = client("hostile", "redis://127.0.0.1:#{FAKE}")
    assert_equal "hello", r["reply0"]
    (1..5).each { |i| assert_equal "ProtocolError", r["reply#{i}"], "reply #{i}" }
  end
end

class RedisAppTest < Minitest::Test
  def setup
    skip "redis-server is not installed" unless HAVE_REDIS
  end

  def test_cache_is_shared_by_both_servers
    k = "k#{rand(1_000_000)}"
    assert_equal 200, http(APP_A, :post, "/cache/#{k}", "value" => "hello")[0]
    _, body = http(APP_B, :get, "/cache/#{k}")
    assert_equal({ "text" => "hello" }, body["value"])
    assert_equal true, body["exist"]
    assert_equal "redis", body["store"]
    # fetch computes once, on whichever server is first
    assert_equal "computed:hello", http(APP_B, :post, "/cache/#{k}", "value" => "other")[1]["fetched"]
    assert_equal "{\"text\":\"other\"}", rcmd(PLAIN, "GET", "rusp:test:cache:#{k}")
    # expiry
    http(APP_A, :post, "/cache/t#{k}", "value" => "brief", "ttl" => "1")
    assert_equal({ "text" => "brief" }, http(APP_B, :get, "/cache/t#{k}")[1]["value"])
    sleep 1.3
    assert_nil http(APP_B, :get, "/cache/t#{k}")[1]["value"]
  end

  def ops(port, q)
    http(port, :get, "/cache_ops?" + URI.encode_www_form(q))[1]
  end

  def test_cache_versions_multi_and_race_condition_ttl
    k = "v#{rand(1_000_000)}"
    ops(APP_A, op: "write", k: k, v: "one", version: "1")
    assert_equal "one", ops(APP_B, op: "read", k: k, version: "1")["value"]
    assert_nil ops(APP_B, op: "read", k: k, version: "2")["value"], "another version is a miss"
    assert_equal "two", ops(APP_B, op: "fetch", k: k, v: "two", version: "2")["value"]
    assert_nil ops(APP_A, op: "read", k: k, version: "1")["value"], "recycled under the new version"
    a = "ma#{k}"
    b = "mb#{k}"
    ops(APP_A, op: "write", k: a, v: "kept")
    assert_equal({ a => "kept", b => "made:#{b}" }, ops(APP_A, op: "multi", a: a, b: b)["value"])
    assert_equal "made:#{b}", ops(APP_B, op: "read", k: b)["value"], "fetch_multi kept the miss (one MGET, then a SET)"
    # race_condition_ttl: server A recomputes the expired entry slowly; B answers the old value meanwhile
    r = "r#{k}"
    assert_equal "old", ops(APP_A, op: "fetch", k: r, v: "old", ttl: "1", race: "10")["value"]
    sleep 1.3
    slow = Thread.new { ops(APP_A, op: "fetch", k: r, v: "new", ttl: "30", race: "10", slow: "2")["value"] }
    sleep 0.5
    t0 = Time.now
    assert_equal "old", ops(APP_B, op: "fetch", k: r, v: "other", ttl: "30", race: "10")["value"], "the old value while A computes"
    assert_operator Time.now - t0, :<, 1.5
    assert_equal "new", slow.value
    assert_equal "new", ops(APP_B, op: "read", k: r)["value"]
  end

  def test_counters_are_atomic_across_servers
    k = "c#{rand(1_000_000)}"
    threads = 8.times.map do |i|
      Thread.new { 10.times { http(i.even? ? APP_A : APP_B, :post, "/counter/#{k}") } }
    end
    threads.each(&:join)
    assert_equal 81, http(APP_A, :post, "/counter/#{k}")[1]["n"]
    assert_equal 79, http(APP_B, :post, "/counter/#{k}", "by" => "-2")[1]["n"]
    t = "e#{k}"
    assert_equal 1, http(APP_A, :post, "/counter/#{t}", "ttl" => "1")[1]["n"]
    assert_equal 2, http(APP_B, :post, "/counter/#{t}", "ttl" => "1")[1]["n"]
    assert_operator rcmd(PLAIN, "PTTL", "rusp:test:cache:#{t}"), :>, 0
    sleep 1.2
    assert_equal 1, http(APP_A, :post, "/counter/#{t}")[1]["n"]
  end

  def test_clear_deletes_only_the_namespace
    rcmd(PLAIN, "SET", "other:app:key", "keep me")
    http(APP_A, :post, "/cache/clearme", "value" => "x")
    assert_equal 200, http(APP_B, :post, "/cache_clear")[0]
    assert_nil http(APP_A, :get, "/cache/clearme")[1]["value"]
    assert_equal "keep me", rcmd(PLAIN, "GET", "other:app:key")
  end

  # A server-sent event stream on one server hears a broadcast made on the
  # other (and a stream on the broadcasting server hears it exactly once).
  def test_cable_broadcast_reaches_the_other_server
    stream = "news#{rand(1_000_000)}"
    socks = [APP_B, APP_A].map do |port|
      s = TCPSocket.new("127.0.0.1", port)
      s.write("GET /events?stream=#{stream} HTTP/1.1\r\nHost: x\r\nAccept: text/event-stream\r\n\r\n")
      buf = +""
      Timeout.timeout(5) { buf << s.readpartial(4096) until buf.include?("text/event-stream") } # the head is out
      [s, buf]
    end
    sleep 0.6 # the streams subscribed, and both workers' Redis subscribers are connected (first ticks)
    text = "hello #{rand(1000)}"
    assert_equal 200, http(APP_A, :post, "/broadcast", "stream" => stream, "text" => text)[0]
    socks.each_with_index do |(s, buf), i|
      Timeout.timeout(5) { buf << s.readpartial(4096) until buf.include?(text) }
      sleep 0.4
      buf << s.read_nonblock(65_536) rescue nil
      assert_equal 1, buf.scan(text).size, "server #{i == 0 ? "B" : "A"} got the broadcast #{buf.scan(text).size} times"
      s.close
    end
  end

  def test_jobs_run_retry_discard_die_and_wait
    k = "j#{rand(1_000_000)}"
    assert_operator http(APP_A, :post, "/jobs", "kind" => "record", "key" => k, "value" => "v1")[1]["id"], :>, 0
    v = eventually { http(APP_B, :get, "/cache/job:#{k}")[1]["value"] }
    assert_equal "v1", v["value"]

    http(APP_B, :post, "/jobs", "kind" => "flaky", "key" => k)
    assert_equal 3, eventually(10) { http(APP_A, :get, "/cache/flakydone:#{k}")[1]["value"] }

    http(APP_A, :post, "/jobs", "kind" => "discard", "key" => k)
    http(APP_A, :post, "/jobs", "kind" => "dead", "key" => k)
    eventually(10) { http(APP_A, :get, "/cache/dead:#{k}")[1]["value"] == 2 }
    sleep 0.5
    assert_equal 1, http(APP_A, :get, "/cache/discard:#{k}")[1]["value"]
    assert_equal 2, http(APP_A, :get, "/cache/dead:#{k}")[1]["value"]
    body = http(APP_B, :get, "/jobs/counts")[1]
    assert_operator body["counts"]["failed"], :>=, 1
    assert(body["dead"].any? { |d| d["class"] == "DeadRedisJob" && d["args"].include?(k) && d["attempts"] == 2 })

    t0 = Time.now
    http(APP_A, :post, "/jobs", "kind" => "later", "key" => "l#{k}")
    sleep 1
    assert_nil http(APP_B, :get, "/cache/job:l#{k}")[1]["value"]
    eventually(8) { http(APP_B, :get, "/cache/job:l#{k}")[1]["value"] }
    assert_operator Time.now - t0, :>=, 1.0 # wait: 2, due times in whole seconds (as the database queue)

    a = http(APP_A, :post, "/jobs", "kind" => "unique", "key" => k)[1]["id"]
    b = http(APP_B, :post, "/jobs", "kind" => "unique", "key" => k)[1]["id"]
    assert_operator a, :>, 0
    assert_equal 0, b
    eventually { http(APP_A, :get, "/cache/unique:#{k}")[1]["value"] == 1 }
  end

  def test_many_jobs_run_once_each_across_both_runners
    k = "m#{rand(1_000_000)}"
    40.times { |i| http(i.even? ? APP_A : APP_B, :post, "/jobs", "kind" => "flaky", "key" => "#{k}-#{i}") }
    eventually(20) { (0...40).all? { |i| http(APP_A, :get, "/cache/flakydone:#{k}-#{i}")[1]["value"] == 3 } }
    sleep 0.5
    (0...40).each { |i| assert_equal "3", rcmd(PLAIN, "GET", "rusp:test:cache:flaky:#{k}-#{i}") } # no job ran twice
    assert_equal 0, rcmd(PLAIN, "ZCARD", "rusp:jobs:running")
  end

  def test_rate_limit_and_throttle_hold_across_servers
    codes = 7.times.map { |i| http(i.even? ? APP_A : APP_B, :get, "/limited")[0] }
    assert_equal [200] * 5 + [429, 429], codes
    who = "w#{rand(1_000_000)}"
    t = 5.times.map { |i| http(i.even? ? APP_B : APP_A, :get, "/throttle?who=#{who}")[1]["throttled"] }
    assert_equal [false, false, false, true, true], t
  end

  # Redis unreachable: the limit is counted per server (neither open nor closed).
  def test_rate_limit_falls_back_to_the_server_when_redis_is_down
    codes = 7.times.map { http(APP_C, :get, "/limited")[0] }
    assert_equal [200] * 5 + [429, 429], codes
    assert_includes File.read(APPS["c"][2]), "rate limit: Redis unavailable"
  end
end
