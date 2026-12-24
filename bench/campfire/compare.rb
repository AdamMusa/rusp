# macOS-native Campfire comparison: the verification repo's compare.rb without Docker.
#
#   bench/lock.sh run ruby bench/campfire/compare.rb --apps rails,go,facet
#   ruby bench/campfire/compare.rb --no-lock --apps rails-90b3300 --rounds 2 --duration 2 --concurrencies 16
#
# Reuses the verification repo's route contracts (contracts.rb), write audits (validate_acks.rb),
# helpers (comparison_support.rb) and load generator (loadgen). Apps are started natively by
# bench/campfire/apps/<app>.sh DATA_DIR PORT (see apps/README). Every sample must pass the same
# checks as compare.rb; an invalid response or failed audit fails the app-round, and nothing from a
# failed round is counted. See bench/campfire/README.md.
require "digest"
require "json"
require "fileutils"
require "open3"
require "optparse"
require "time"
require "etc"
require "socket"

# The verification scripts assume a UTF-8 locale (Docker's ruby images set LANG=C.UTF-8); without
# one, decoded bodies are US-ASCII and contracts.rb's regexps raise on the first non-ASCII byte.
ENV["LANG"] = "en_US.UTF-8" if ENV["LANG"].to_s.empty? && ENV["LC_ALL"].to_s.empty?
Encoding.default_external = Encoding::UTF_8

ORIGINAL_ARGV = ARGV.dup
HERE = __dir__
REPO = File.expand_path("../..", HERE)

def default_ports_dir
  return File.expand_path(ENV["CAMPFIRE_PORTS"]) if ENV["CAMPFIRE_PORTS"]
  candidates = [File.join(REPO, "bench/campfire-ports")]
  common, status = Open3.capture2("git", "-C", REPO, "rev-parse", "--path-format=absolute", "--git-common-dir")
  candidates << File.join(File.dirname(common.strip), "bench/campfire-ports") if status.success?
  candidates.find { |dir| File.directory?(File.join(dir, "verification")) } || candidates.first
end

ports = default_ports_dir
verification = File.join(ports, "verification")
options = {
  apps: "rails,django,laravel,express,elixir,go,rust,c,facet", rounds: 3, duration: 8, warmup: 2,
  concurrencies: "64,256,1024", port: 31530, seed: File.join(verification, "fixtures/default"),
  routes: "room_show,messages_page,sidebar,search,avatar,static_css,up,post_message",
  loadgen: ENV.fetch("LOADGEN", File.join(verification, "loadgen/target/release/loadgen")),
  output: File.join(verification, "tmp/bench", "native-#{Time.now.utc.strftime('%Y%m%d-%H%M%S')}"),
  cable_clients: 1000, cable_latency_msgs: 30, cable_secs: 8, cable_posters: 4,
  startup_timeout: 180, idle_wait: 3, mixed_write_rate: 0, rss_interval: 0.2, no_lock: false, keep_runtime: false, keep_going: false
}
OptionParser.new do |parser|
  parser.banner = "usage: bench/lock.sh run ruby bench/campfire/compare.rb [options]"
  parser.on("--apps LIST", "comma-separated apps/<app>.sh names (default #{options[:apps]})") { |v| options[:apps] = v }
  parser.on("--rounds N", Integer, "alternating rounds (default 3, at least 2)") { |v| options[:rounds] = v }
  parser.on("--duration SECS", Float, "timed sample length (default 8)") { |v| options[:duration] = v }
  parser.on("--warmup SECS", Float, "per-route warmup at 4 clients (default 2)") { |v| options[:warmup] = v }
  parser.on("--concurrencies LIST", "default 64,256,1024 (compare.rb uses 16)") { |v| options[:concurrencies] = v }
  parser.on("--routes LIST", "subset of #{options[:routes]}") { |v| options[:routes] = v }
  parser.on("--port N", Integer, "public port; the app may also use PORT+1..PORT+9 (default 31530)") { |v| options[:port] = v }
  parser.on("--seed DIR", "seed (default #{options[:seed]})") { |v| options[:seed] = File.expand_path(v) }
  parser.on("--loadgen PATH") { |v| options[:loadgen] = File.expand_path(v) }
  parser.on("--output DIR") { |v| options[:output] = File.expand_path(v) }
  parser.on("--cable-clients N", Integer, "WebSocket fan-out clients, 0 to skip (default 1000)") { |v| options[:cable_clients] = v }
  parser.on("--cable-latency-msgs N", Integer, "paced posts for delivery latency (default 30)") { |v| options[:cable_latency_msgs] = v }
  parser.on("--cable-secs SECS", Float, "closed-loop posting phase (default 8)") { |v| options[:cable_secs] = v }
  parser.on("--cable-posters N", Integer, "closed-loop posters (default 4)") { |v| options[:cable_posters] = v }
  parser.on("--startup-timeout SECS", Integer, "default 180") { |v| options[:startup_timeout] = v }
  parser.on("--keep-runtime", "keep each round's data dir") { options[:keep_runtime] = true }
  parser.on("--mixed-write-rate N", Integer, "the verification repo's mixed profile: read routes only, plus one writer posting at most N messages/s to HQ (1-100)") { |v| options[:mixed_write_rate] = v }
  parser.on("--keep-going", "record a failed app-round and continue (the round counts for nothing)") { options[:keep_going] = true }
  parser.on("--no-lock", "smoke tests only: skip the benchmark lock") { options[:no_lock] = true }
  parser.on("--help") { puts parser; exit }
end.parse!

# The verification repo's helpers, contracts and audits, unchanged.
require File.join(verification, "bench/comparison_support")
require File.join(verification, "bench/http_client")
require File.join(verification, "bench/validate_acks")
require File.join(verification, "bench/contracts")
include BenchmarkSupport

if options[:no_lock]
  $stderr.puts "compare.rb: --no-lock, running without the benchmark lock (smoke test)"
else
  abort "compare.rb: FACET_BENCH_LOCK is not set; run through bench/lock.sh run ruby bench/campfire/compare.rb ..." if ENV["FACET_BENCH_LOCK"].to_s.empty?
  ARGV.replace(ORIGINAL_ARGV) # bench_lock.rb prints the command to rerun under the lock
  require File.join(REPO, "bench/bench_lock")
end

# Homebrew's sqlite3 (FTS5, JSON, readfile) and ffprobe; the contracts shell out to both.
ENV["PATH"] = ["/opt/homebrew/opt/sqlite/bin", "/opt/homebrew/bin", ENV["PATH"]].join(":")
# 1000 WebSocket clients need more than the default 256 descriptors (inherited by the apps too).
soft, hard = Process.getrlimit(:NOFILE)
want = 65_536
want = [want, hard].min unless hard == Process::RLIM_INFINITY
Process.setrlimit(:NOFILE, [want, soft].max, hard) rescue nil

ALL_ROUTES = %w[room_show messages_page sidebar search avatar static_css up post_message].freeze
apps = options[:apps].split(",")
raise "use at least two rounds" unless options[:rounds] >= 2
raise "apps must be nonempty and unique" unless !apps.empty? && apps.uniq == apps
apps.each { |app| raise "no start script #{File.join(HERE, 'apps', "#{app}.sh")}" unless File.executable?(File.join(HERE, "apps", "#{app}.sh")) }
selected_routes = options[:routes].split(",")
if options[:mixed_write_rate].positive?
  raise "mixed write rate must be between 1 and 100" unless options[:mixed_write_rate] <= 100
  selected_routes &= %w[room_show messages_page sidebar search]
  raise "the mixed profile needs a read route" if selected_routes.empty?
end
raise "unknown or empty route selection" unless !selected_routes.empty? && (selected_routes - ALL_ROUTES).empty?
concurrencies = options[:concurrencies].split(",").map { |value| Integer(value) }
raise "duration and concurrencies must be positive" unless options[:duration].positive? && !concurrencies.empty? && concurrencies.all?(&:positive?)
raise "loadgen not built: #{options[:loadgen]} (cargo build --release --locked --manifest-path #{verification}/loadgen/Cargo.toml)" unless File.executable?(options[:loadgen])
raise "output already exists: #{options[:output]}" if File.exist?(options[:output])
seed_db = File.join(options[:seed], "db/production.sqlite3")
raise "no seed at #{options[:seed]} (bench/campfire/seed.sh)" unless File.file?(seed_db)

labels = JSON.parse(File.read(File.join(options[:seed], "labels.json")))
original_seed_sha = Digest::SHA256.file(seed_db).hexdigest
room = Integer(labels.fetch("rooms.watercooler"))
write_room = Integer(labels.fetch("rooms.hq"))
base = "http://127.0.0.1:#{options[:port]}"
env_file = File.join(options[:seed], "reference.env")
fixture_env = File.readlines(env_file, chomp: true).reject { |line| line.empty? || line.start_with?("#") }.to_h { |line| line.split("=", 2) }
work = File.join(options[:output], "runtime")
FileUtils.mkdir_p(File.join(options[:output], "raw"))
FileUtils.mkdir_p(File.join(options[:output], "logs"))

# -- Host measurements ------------------------------------------------------------------------

def loadavg = run("sysctl", "-n", "vm.loadavg").strip.delete("{}").split.map(&:to_f)

# CPU seconds ("time" = user+system, centisecond resolution) and RSS (KiB) summed over every live
# process in the group. CPU of processes that exited during a sample is lost; RSS double-counts
# pages shared between forked workers.
def ps_seconds(text)
  days, rest = text.include?("-") ? text.split("-", 2) : ["0", text]
  rest.split(":").map(&:to_f).reverse.each_with_index.sum { |value, index| value * (60**index) } + days.to_i * 86_400
end

def group_stats(pgid)
  output, status = Open3.capture2("ps", "-A", "-o", "pgid=,pid=,time=,rss=")
  raise "ps failed" unless status.success?
  cpu = 0.0
  rss = 0
  pids = 0
  output.each_line do |line|
    group, _pid, time, kib = line.split
    next unless group.to_i == pgid
    cpu += ps_seconds(time)
    rss += kib.to_i
    pids += 1
  end
  { cpu: cpu, rss_kib: rss, processes: pids }
end

# Samples the group's RSS every interval while the block runs; returns [block value, peak KiB].
def with_rss_peak(pgid, interval)
  peak = 0
  done = false
  sampler = Thread.new do
    until done
      peak = [peak, group_stats(pgid)[:rss_kib]].max
      sleep interval
    end
  end
  value = yield
  done = true
  sampler.join
  peak = [peak, group_stats(pgid)[:rss_kib]].max
  [value, peak]
end

def port_open?(port)
  TCPSocket.new("127.0.0.1", port).close
  true
rescue SystemCallError
  false
end

# -- App lifecycle ----------------------------------------------------------------------------

class AppProcess
  attr_reader :pid, :startup_secs, :log

  def initialize(script, data, port, env, log)
    @script, @data, @port, @env, @log = script, data, port, env, log
  end

  def start(timeout)
    raise "port #{@port} is already in use" if port_open?(@port)
    started = clock
    # Inherited Ruby/Bundler settings would leak into Ruby apps; each script sets its own.
    scrub = %w[RUBYOPT RUBYLIB GEM_HOME GEM_PATH BUNDLE_GEMFILE BUNDLE_BIN_PATH BUNDLE_PATH BUNDLER_SETUP RBENV_VERSION RBENV_DIR].to_h { |name| [name, nil] }
    @pid = Process.spawn(scrub.merge(@env), @script, @data, @port.to_s, pgroup: true, in: File::NULL, out: [@log, "a"], err: [:child, :out])
    client = BenchmarkHTTPClient.new("http://127.0.0.1:#{@port}")
    until client.ready?
      raise "#{File.basename(@script)} exited during startup (status #{$?.exitstatus}); see #{@log}" if Process.wait(@pid, Process::WNOHANG)
      raise "#{File.basename(@script)} did not answer /up within #{timeout}s; see #{@log}" if clock - started > timeout
      sleep 0.05
    end
    @startup_secs = (clock - started).round(3)
    self
  end

  def stats = group_stats(@pid)

  def stop
    return unless @pid
    signal_group("TERM")
    deadline = clock + 15
    sleep 0.1 while group_alive? && clock < deadline
    signal_group("KILL") if group_alive?
    Process.wait(@pid) rescue nil
    sleep 0.1 while group_alive? && clock < deadline + 5
    @pid = nil
  end

  private

  def signal_group(signal)
    Process.kill(signal, -@pid)
  rescue Errno::ESRCH, Errno::EPERM
    nil
  end

  def group_alive?
    Process.kill(0, -@pid)
    true
  rescue Errno::ESRCH
    false
  rescue Errno::EPERM
    true
  end
end

# -- Load generator ---------------------------------------------------------------------------

sample_number = 0
lg = ->(*args) do
  output, errors, status = Open3.capture3(options[:loadgen], *args)
  raise "loadgen #{args.first} failed: #{errors.lines.last(5).join}" unless status.success?
  JSON.parse(output)
end
sql = ->(db, query) do
  readonly = query.match?(/\ASELECT/i)
  output = run("sqlite3", "-cmd", ".timeout 10000", *(readonly ? ["-readonly"] : []), "-json", db, query)
  output.strip.empty? ? [] : JSON.parse(output)
end
check_sample = ->(name, value) do
  raise "#{name}: unsuccessful requests #{value.reject { |k, _| k == 'latency' }}" unless value.fetch("errors").zero? && value.fetch("invalid_responses").zero? && value.fetch("validation") == "route-contract-v1" && value.fetch("ok") > 0 && value.fetch("statuses") == { "200" => value.fetch("ok") }
end
# bench/check_sample.rb's Cable criteria.
check_cable = ->(value) do
  raise "Incomplete Cable subscriptions: #{value.slice('clients', 'ready', 'failed')}" unless value.fetch("ready") == value.fetch("clients") && value.fetch("failed").zero?
  { "latency" => "messages", "throughput" => "posted" }.each do |phase, count|
    sample = value.fetch(phase)
    posted = sample.fetch(count)
    raise "Unsuccessful Cable messages: #{sample}" unless posted.positive? && sample.fetch("post_attempts") == posted && sample.fetch("post_errors").zero? && sample.fetch("complete") == posted
  end
end

app_env = ->(app) do
  fixture_env.merge("HTTP_PORT" => options[:port].to_s, "PORT" => options[:port].to_s, "CAMPFIRE_PORTS" => ports,
    "BENCH_DATA_SOURCE" => options[:seed]).merge(JSON.parse(ENV.fetch("#{app.upcase.tr('-', '_')}_BENCH_ENV", "{}")))
end

prepare = ->(app, tag) do
  data = File.join(work, "#{app}-#{tag}")
  prepare_storage(options[:seed], data)
  FileUtils.mkdir_p(File.join(data, "logs"))
  db = File.join(data, "db/production.sqlite3")
  sql.call(db, "PRAGMA user_version=1;") if app == "c"
  sql.call(db, "UPDATE push_subscriptions SET endpoint = 'https://127.0.0.1:9/push/' || id; UPDATE webhooks SET url = 'http://127.0.0.1:9/hook/' || id;")
  raise "invalid seed" unless sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE room_id=#{room}").first.fetch("n") > 50
  [data, db]
end

boot = ->(app, data, tag) do
  log = File.join(options[:output], "logs", "#{app}-#{tag}.log")
  process = AppProcess.new(File.join(HERE, "apps", "#{app}.sh"), data, options[:port], app_env.(app), log)
  begin
    process.start(options[:startup_timeout])
  rescue
    process.stop
    raise
  end
  sleep options[:idle_wait]
  idle = process.stats
  [process, { startup_secs: process.startup_secs, idle_rss_kib: idle[:rss_kib], idle_processes: idle[:processes], idle_cpu_s: idle[:cpu].round(2) }]
end

metadata = {
  host: { os: run("sw_vers", "-productVersion").strip, cpu: run("sysctl", "-n", "machdep.cpu.brand_string").strip, ncpu: Etc.nprocessors },
  response_validation: "route-contract-v1", started_at: Time.now.utc.iso8601, seed: options[:seed], seed_sha256: original_seed_sha,
  network: "loopback", gzip: true, duration: options[:duration], warmup: options[:warmup], concurrencies: concurrencies, rounds: options[:rounds],
  loadgen_sha256: Digest::SHA256.file(options[:loadgen]).hexdigest, routes: selected_routes, profile: "read-and-post-v1",
  cable: options[:cable_clients].positive? ? options.slice(:cable_clients, :cable_latency_msgs, :cable_secs, :cable_posters) : nil,
  start_scripts: apps.to_h { |app| [app, Digest::SHA256.file(File.join(HERE, "apps", "#{app}.sh")).hexdigest] },
  lock: options[:no_lock] ? "none (--no-lock)" : "bench/lock.sh", load_start: loadavg, source_revisions: {}
}
# Like compare.rb: an app's source must not change between rounds (checked where it is a git checkout:
# CAMPFIRE_PORTS/<app>, or this repository for facet; the verification checkout too).
source_identity = ->(dir) do
  # Only a checkout of its own: the clones sit inside this repository's ignored bench/ directory.
  marker = File.join(dir, ".verification-revision")
  next { head: File.read(marker).strip, dirty: nil } if File.file?(marker)
  next nil unless File.exist?(File.join(dir, ".git"))
  head, status = Open3.capture2("git", "-C", dir, "rev-parse", "HEAD", err: File::NULL)
  next nil unless status.success?
  dirty, = Open3.capture2("git", "-C", dir, "status", "--porcelain", "--untracked-files=no", err: File::NULL)
  { head: head.strip, dirty: !dirty.strip.empty? }
end
metadata[:verification_revision] = source_identity.(verification)
check_source = ->(app) do
  identity = source_identity.(app == "facet" ? REPO : File.join(ports, app))
  raise "#{app}: source changed between rounds" if metadata[:source_revisions].key?(app) && metadata[:source_revisions][app] != identity
  metadata[:source_revisions][app] = identity
end
write_json(File.join(options[:output], "metadata.json"), metadata)
results = []
failures = []
current = nil

run_http = ->(app, iteration) do
  tag = "r#{iteration + 1}"
  check_source.(app)
  data, db = prepare.(app, tag)
  initial_max_id = sql.call(db, "SELECT MAX(id) AS id FROM messages").first.fetch("id")
  initial_messages = sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE room_id=#{write_room}").first.fetch("n")
  current, boot_info = boot.(app, data, tag)
  pgid = current.pid
  cookie = lg.call("login", "--base", base, "--email", labels.fetch("emails.david"), "--password", labels.fetch("passwords.all")).fetch("cookie")
  scrape = lg.call("scrape", "--base", base, "--cookie", cookie, "--room", room.to_s)
  csrf = scrape.fetch("csrf").to_s
  routes = { "room_show" => "/rooms/#{room}", "messages_page" => "/rooms/#{room}/messages?before=#{labels.fetch('messages.busy_060')}",
    "sidebar" => "/users/me/sidebar", "search" => "/searches?q=coffee", "avatar" => "/users/#{labels.fetch('avatar_tokens.jason')}/avatar",
    "static_css" => scrape.fetch("css"), "up" => "/up", "post_message" => nil }
  prepared = BenchmarkContracts.prepare(base, cookie, db, labels, scrape.fetch("css"), File.join(data, "contracts"))
  contracts = prepared.fetch(:contracts)
  row = { app: app, round: iteration + 1, **boot_info, preflight: prepared.fetch(:preflight), http: [], load_start: loadavg }
  acknowledged_writes = 0
  write_audits = []
  routes.each do |name, path|
    next unless selected_routes.include?(name)
    args = (path ? ["--path", path] : ["--post-room", write_room.to_s, "--csrf", csrf]) + ["--validate", contracts.fetch(name)]
    # The mixed profile (compare.rb --mixed-write-rate): a paced, audited writer beside the readers.
    mixed_args = ->(phase) do
      next [] unless options[:mixed_write_rate].positive?
      audit = File.join(data, "mixed-#{name}-#{phase}.jsonl")
      write_audits << audit
      ["--mixed-write-rate", options[:mixed_write_rate].to_s, "--mixed-write-room", write_room.to_s,
        "--mixed-write-validate", contracts.fetch("post_message"), "--mixed-write-audit", audit, "--csrf", csrf]
    end
    warm_audit = []
    unless path
      audit = File.join(data, "post-warmup-#{name}.jsonl")
      write_audits << audit
      warm_audit = ["--audit-writes", audit]
    end
    if options[:warmup].positive?
      warmup = lg.call("http", "--base", base, "--cookie", cookie, *args, *warm_audit, *mixed_args.("warmup"), "--conc", "4", "--duration", options[:warmup].to_s)
      check_sample.call("#{name} warmup", warmup)
      acknowledged_writes += warmup.fetch("ok") unless path
      if options[:mixed_write_rate].positive?
        check_sample.call("#{name} warmup writer", warmup.fetch("writer"))
        acknowledged_writes += warmup.fetch("writer").fetch("ok")
      end
    end
    concurrencies.each do |concurrency|
      timed_audit = []
      unless path
        audit = File.join(data, "post-#{concurrency}.jsonl")
        write_audits << audit
        timed_audit = ["--audit-writes", audit]
      end
      load_before = loadavg
      before = group_stats(pgid)
      started = clock
      children = Process.times
      value, peak = with_rss_peak(pgid, options[:rss_interval]) do
        lg.call("http", "--base", base, "--cookie", cookie, *args, *timed_audit, *mixed_args.(concurrency), "--conc", concurrency.to_s, "--duration", options[:duration].to_s)
      end
      elapsed = clock - started
      after = group_stats(pgid)
      children_after = Process.times
      check_sample.call("#{name} #{concurrency}", value)
      acknowledged_writes += value.fetch("ok") unless path
      if options[:mixed_write_rate].positive?
        check_sample.call("#{name} #{concurrency} writer", value.fetch("writer"))
        acknowledged_writes += value.fetch("writer").fetch("ok")
      end
      server_cpu = after[:cpu] - before[:cpu]
      value.merge!("route" => name, "server_cpu_s" => server_cpu.round(3), "server_cpu_ms_per_req" => (1000.0 * server_cpu / value.fetch("ok")).round(4),
        "server_cpu_cores" => (server_cpu / elapsed).round(3), "peak_rss_kib" => peak, "rss_after_kib" => after[:rss_kib], "processes" => after[:processes],
        "generator_cpu_percent" => (100.0 * (children_after.cutime + children_after.cstime - children.cutime - children.cstime) / elapsed).round(1),
        "load_start" => load_before, "load_end" => loadavg)
      sample_number += 1
      write_json(File.join(options[:output], "raw", format("%04d-%s-r%d-%s-c%d.json", sample_number, app, iteration + 1, name, concurrency)), value)
      row[:http] << value
      puts format("%s round %d: %-13s c=%-5d %9.1f req/s  p50 %7.2f ms  p99 %8.2f ms  cpu %.3f ms/req  peak %d MiB",
        app, iteration + 1, name, concurrency, value.fetch("rps"), value.dig("latency", "p50_ms") || 0, value.dig("latency", "p99_ms") || 0,
        value["server_cpu_ms_per_req"], peak / 1024)
      $stdout.flush
    end
  end
  # compare.rb's write audits and integrity checks, unchanged.
  actual_messages = sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE room_id=#{write_room}").first.fetch("n")
  raise "acknowledged HTTP write count mismatch (#{actual_messages - initial_messages} persisted, #{acknowledged_writes} acknowledged)" unless actual_messages - initial_messages == acknowledged_writes
  raise "FTS entry missing" unless sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE id NOT IN (SELECT rowid FROM message_search_index)").first.fetch("n").zero?
  raise "rich text entry missing" unless sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE room_id=#{write_room} AND id>#{initial_max_id} AND id NOT IN (SELECT record_id FROM active_storage_attachments WHERE record_type='Message') AND id NOT IN (SELECT record_id FROM action_text_rich_texts WHERE record_type='Message' AND name='body')").first.fetch("n").zero?
  raise "fixture corrupt" unless sql.call(db, "PRAGMA integrity_check;").first.values == ["ok"]
  richtext_posts = sql.call(db, "SELECT COUNT(*) AS n FROM messages m JOIN action_text_rich_texts rt ON rt.record_type='Message' AND rt.record_id=m.id AND rt.name='body' WHERE m.room_id=#{write_room} AND m.id>#{initial_max_id} AND rt.body LIKE '%bench write %'").first.fetch("n")
  raise "acknowledged message body missing" if richtext_posts != acknowledged_writes
  row[:post_write_audit] = AcknowledgedWrites.verify(db, write_room, write_audits, acknowledged_writes)
  row[:richtext_http_posts] = richtext_posts
  row[:persisted_writes] = actual_messages - initial_messages
  row[:load_end] = loadavg
  row[:valid] = true
  current.stop
  current = nil
  FileUtils.rm_rf(data) unless options[:keep_runtime]
  row
end

# WebSocket fan-out on its own fresh data copy and app start, after the HTTP round's audit: clients
# subscribe like the room page (presence, unread rooms, heartbeat, the page's turbo stream sources)
# and the poster writes into the room they listen to. Every acknowledged post is audited.
run_cable = ->(app, iteration) do
  tag = "r#{iteration + 1}-cable"
  data, db = prepare.(app, tag)
  initial_max_id = sql.call(db, "SELECT MAX(id) AS id FROM messages").first.fetch("id")
  initial_messages = sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE room_id=#{room}").first.fetch("n")
  current, boot_info = boot.(app, data, tag)
  pgid = current.pid
  cookie = lg.call("login", "--base", base, "--email", labels.fetch("emails.david"), "--password", labels.fetch("passwords.all")).fetch("cookie")
  scrape = lg.call("scrape", "--base", base, "--cookie", cookie, "--room", room.to_s)
  streams = scrape.fetch("streams")
  raise "no turbo-cable-stream-source on the room page" if streams.empty?
  args = ["cable", "--base", base, "--cookie", cookie, "--room", room.to_s, "--csrf", scrape.fetch("csrf").to_s, "--streams", streams.join(","),
    "--clients", options[:cable_clients].to_s, "--latency-msgs", options[:cable_latency_msgs].to_s, "--interval-ms", "200",
    "--tput-secs", options[:cable_secs].to_s, "--posters", options[:cable_posters].to_s]
  phases = {}
  load_before = loadavg
  start_stats = group_stats(pgid)
  started = clock
  value, peak = with_rss_peak(pgid, options[:rss_interval]) do
    Open3.popen3(options[:loadgen], *args) do |stdin, stdout, stderr, wait|
      stdin.close
      out = Thread.new { stdout.read }
      tail = []
      stderr.each_line do |line|
        if (match = line.match(/\APHASE (\w+) \d+/))
          stats = group_stats(pgid)
          phases[match[1]] = { at_s: (clock - started).round(3), cpu_s: (stats[:cpu] - start_stats[:cpu]).round(3), rss_kib: stats[:rss_kib] }
        else
          tail = (tail << line).last(5)
        end
      end
      raise "loadgen cable failed: #{tail.join}" unless wait.value.success?
      JSON.parse(out.value)
    end
  end
  end_stats = group_stats(pgid)
  check_cable.call(value)
  # Audit: every acknowledged fan-out post persisted once, in the listened room, with its body and search entry.
  acknowledged = value.dig("latency", "post_successes") + value.dig("throughput", "posted")
  persisted = sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE room_id=#{room}").first.fetch("n") - initial_messages
  raise "acknowledged Cable write count mismatch (#{persisted} persisted, #{acknowledged} acknowledged)" unless persisted == acknowledged
  audited = sql.call(db, "SELECT COUNT(*) AS n FROM messages m WHERE m.room_id=#{room} AND m.id>#{initial_max_id} AND EXISTS(SELECT 1 FROM action_text_rich_texts rt WHERE rt.record_type='Message' AND rt.name='body' AND rt.record_id=m.id AND rt.body LIKE '%fanout bmk%z%') AND EXISTS(SELECT 1 FROM message_search_index idx WHERE idx.rowid=m.id AND idx.body LIKE '%fanout bmk%z%')").first.fetch("n")
  raise "#{acknowledged - audited} acknowledged Cable posts lack their body or search entry" unless audited == acknowledged
  raise "FTS entry missing" unless sql.call(db, "SELECT COUNT(*) AS n FROM messages WHERE id NOT IN (SELECT rowid FROM message_search_index)").first.fetch("n").zero?
  raise "fixture corrupt" unless sql.call(db, "PRAGMA integrity_check;").first.values == ["ok"]
  cpu = end_stats[:cpu] - start_stats[:cpu]
  deliveries = value.dig("throughput", "complete") * value.fetch("ready")
  saturated_cpu = phases.dig("saturated_drained", :cpu_s) && phases.dig("saturated", :cpu_s) ? phases["saturated_drained"][:cpu_s] - phases["saturated"][:cpu_s] : nil
  row = { app: app, round: iteration + 1, **boot_info, cable: value, server_cpu_s: cpu.round(3), peak_rss_kib: peak,
    connected_rss_kib: phases.dig("connected", :rss_kib), phases: phases,
    saturated_cpu_us_per_delivery: saturated_cpu && deliveries.positive? ? (1e6 * saturated_cpu / deliveries).round(2) : nil,
    persisted_writes: persisted, write_audit: { verified: true, acknowledged: acknowledged }, load_start: load_before, load_end: loadavg, valid: true }
  sample_number += 1
  write_json(File.join(options[:output], "raw", format("%04d-%s-r%d-cable.json", sample_number, app, iteration + 1)), row)
  puts format("%s round %d: cable %d clients  p50 %.1f ms  p99 %.1f ms (paced)  %.1f delivered msgs/s  connected RSS %d MiB  peak %d MiB",
    app, iteration + 1, value.fetch("clients"), value.dig("latency", "all_clients", "p50_ms") || 0, value.dig("latency", "all_clients", "p99_ms") || 0,
    value.dig("throughput", "delivered_msgs_per_sec"), (row[:connected_rss_kib] || 0) / 1024, peak / 1024)
  $stdout.flush
  current.stop
  current = nil
  FileUtils.rm_rf(data) unless options[:keep_runtime]
  row
end

begin
  options[:rounds].times do |iteration|
    order = iteration.even? ? apps : apps.reverse
    order.each do |app|
      # HTTP and Cable are separate app starts on separate data copies; each fails on its own.
      [:http, :cable].each do |scenario|
        next if scenario == :cable && !options[:cable_clients].positive?
        begin
          if scenario == :http
            results << run_http.(app, iteration)
          else
            row = results.find { |r| r[:app] == app && r[:round] == iteration + 1 }
            cable = run_cable.(app, iteration)
            row ? row[:cable] = cable : results << { app: app, round: iteration + 1, http: [], http_failed: true, cable: cable }
          end
        rescue => error
          current&.stop
          current = nil
          failures << { app: app, round: iteration + 1, scenario: scenario, error: "#{error.class}: #{error.message}" }
          write_json(File.join(options[:output], "#{app}-#{iteration + 1}-#{scenario}-FAILED.json"), failures.last)
          raise unless options[:keep_going]
          warn "#{app} round #{iteration + 1} #{scenario} FAILED (not counted): #{error.message}"
        end
      end
      row = results.find { |r| r[:app] == app && r[:round] == iteration + 1 }
      write_json(File.join(options[:output], "#{app}-#{iteration + 1}.json"), row) if row
      raise "original seed changed" unless Digest::SHA256.file(seed_db).hexdigest == original_seed_sha
    end
  end
ensure
  current&.stop
end

# -- Summary ----------------------------------------------------------------------------------

med = ->(values) { values = values.compact; values.empty? ? nil : median(values) }
summary = apps.to_h do |app|
  rows = results.select { |row| row[:app] == app }
  routes = selected_routes.to_h do |name|
    per_conc = concurrencies.to_h do |concurrency|
      samples = rows.filter_map { |row| row[:http].find { |item| item.fetch("route") == name && item.fetch("conc") == concurrency } }
      [concurrency, samples.empty? ? nil : {
        median_rps: med.(samples.map { |s| s["rps"] }), runs_rps: samples.map { |s| s["rps"] },
        median_p50_ms: med.(samples.map { |s| s.dig("latency", "p50_ms") }), median_p99_ms: med.(samples.map { |s| s.dig("latency", "p99_ms") }),
        median_cpu_ms_per_req: med.(samples.map { |s| s["server_cpu_ms_per_req"] }), max_peak_rss_kib: samples.map { |s| s["peak_rss_kib"] }.max
      }]
    end
    [name, per_conc]
  end
  cables = rows.filter_map { |row| row[:cable] }
  cable = cables.empty? ? nil : {
    clients: options[:cable_clients], runs: cables.size,
    median_paced_p50_ms: med.(cables.map { |c| c[:cable].dig("latency", "all_clients", "p50_ms") }),
    median_paced_p99_ms: med.(cables.map { |c| c[:cable].dig("latency", "all_clients", "p99_ms") }),
    median_delivered_msgs_per_sec: med.(cables.map { |c| c[:cable].dig("throughput", "delivered_msgs_per_sec") }),
    median_frames_per_sec: med.(cables.map { |c| c[:cable].dig("throughput", "frames_per_sec") }),
    median_connect_secs: med.(cables.map { |c| c[:cable]["connect_secs"] }),
    median_cpu_us_per_delivery: med.(cables.map { |c| c[:saturated_cpu_us_per_delivery] }),
    median_connected_rss_kib: med.(cables.map { |c| c[:connected_rss_kib] }), max_peak_rss_kib: cables.map { |c| c[:peak_rss_kib] }.max
  }
  [app, { valid_rounds: rows.count { |r| !r[:http_failed] }, failed_rounds: failures.count { |f| f[:app] == app },
    # Every boot counts (the HTTP and the Cable start of each round).
    median_startup_secs: med.(rows.flat_map { |r| [r[:startup_secs], r.dig(:cable, :startup_secs)] }),
    median_idle_rss_kib: med.(rows.flat_map { |r| [r[:idle_rss_kib], r.dig(:cable, :idle_rss_kib)] }),
    routes: routes, cable: cable }]
end
seed_unchanged = Digest::SHA256.file(seed_db).hexdigest == original_seed_sha
metadata.merge!(complete: failures.empty? && seed_unchanged, failures: failures, seed_unchanged: seed_unchanged, finished_at: Time.now.utc.iso8601, load_end: loadavg)
write_json(File.join(options[:output], "summary.json"), metadata: metadata, results: summary)

mib = ->(kib) { kib ? format("%.0f", kib / 1024.0) : "-" }
num = ->(value, fmt = "%.1f") { value ? format(fmt, value) : "-" }
md = []
md << "# Campfire native comparison"
md << ""
md << "#{metadata[:started_at]} - #{metadata[:finished_at]}; #{metadata[:host][:cpu]}, macOS #{metadata[:host][:os]}; " \
  "#{options[:rounds]} alternating rounds, #{options[:duration]}s samples after #{options[:warmup]}s warmup; load #{metadata[:load_start].first} -> #{metadata[:load_end].first}" \
  "#{options[:no_lock] ? '; **no benchmark lock (smoke test)**' : ''}."
md << "Medians over valid rounds. Every response validated against the route contracts; every acknowledged write audited. CPU = server process group user+sys per request; RSS summed over the group (shared pages counted per process)."
md << ""
md << "| app | valid HTTP rounds | startup s | idle RSS MiB |"
md << "|---|---:|---:|---:|"
apps.each { |app| s = summary[app]; md << "| #{app} | #{s[:valid_rounds]}#{s[:failed_rounds].positive? ? " (#{s[:failed_rounds]} failed)" : ''} | #{num.(s[:median_startup_secs], '%.2f')} | #{mib.(s[:median_idle_rss_kib])} |" }
md << ""
md << "| app | route | conc | req/s | p50 ms | p99 ms | CPU ms/req | peak RSS MiB |"
md << "|---|---|---:|---:|---:|---:|---:|---:|"
selected_routes.each do |name|
  concurrencies.each do |concurrency|
    apps.each do |app|
      s = summary.dig(app, :routes, name, concurrency)
      md << "| #{app} | #{name} | #{concurrency} | #{num.(s&.dig(:median_rps))} | #{num.(s&.dig(:median_p50_ms), '%.2f')} | #{num.(s&.dig(:median_p99_ms), '%.2f')} | #{num.(s&.dig(:median_cpu_ms_per_req), '%.3f')} | #{mib.(s&.dig(:max_peak_rss_kib))} |"
    end
  end
end
if options[:cable_clients].positive?
  md << ""
  md << "WebSocket fan-out (`loadgen cable`, #{options[:cable_clients]} clients in the watercooler room, #{options[:cable_latency_msgs]} paced posts then #{options[:cable_posters]} posters for #{options[:cable_secs]}s):"
  md << ""
  md << "| app | connect s | paced p50 ms | paced p99 ms | delivered msgs/s | frames/s | CPU us/delivery | connected RSS MiB | peak RSS MiB |"
  md << "|---|---:|---:|---:|---:|---:|---:|---:|---:|"
  apps.each do |app|
    c = summary.dig(app, :cable)
    md << "| #{app} | #{num.(c&.dig(:median_connect_secs), '%.2f')} | #{num.(c&.dig(:median_paced_p50_ms), '%.2f')} | #{num.(c&.dig(:median_paced_p99_ms), '%.2f')} | #{num.(c&.dig(:median_delivered_msgs_per_sec))} | #{num.(c&.dig(:median_frames_per_sec), '%.0f')} | #{num.(c&.dig(:median_cpu_us_per_delivery), '%.2f')} | #{mib.(c&.dig(:median_connected_rss_kib))} | #{mib.(c&.dig(:max_peak_rss_kib))} |"
  end
end
unless failures.empty?
  md << ""
  md << "Failed rounds (not counted):"
  failures.each { |f| md << "- #{f[:app]} round #{f[:round]} #{f[:scenario]}: #{f[:error]}" }
end
File.write(File.join(options[:output], "summary.md"), md.join("\n") + "\n")
FileUtils.rm_rf(work) unless options[:keep_runtime]
puts md.join("\n")
puts "\n#{options[:output]}"
raise "original seed changed" unless seed_unchanged
exit(failures.empty? ? 0 : 1)
