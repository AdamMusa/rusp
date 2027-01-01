# bench/fresh: every server of bench/fresh/SPEC.md through the same load
# generator (bench/fresh/bin/fload), one server at a time, under the shared
# build lock so no build or test suite runs meanwhile:
#
#   lockf -k $LOCK ruby bench/fresh/run.rb                 # one round of every server
#   ROUNDS=3 ONLY=Rusp,C lockf -k $LOCK ruby bench/fresh/run.rb
#   CELLS=json64,echo1k ... (a subset of the cells)
#
# Each round appends one JSON line per measurement to bench/fresh/results.jsonl
# (RESULTS_JSONL=path to write elsewhere), tagged with the round's id, the
# commit measured and the load average before and after;
# bench/fresh/report.rb turns the lines into RESULTS.md (medians).
#
# Servers: the Rusp app (bench/fresh/app, built with `rusp build`: bin/app)
# and every bench/fresh/rivals/*/server.json ({"name","cmd","env","size"},
# paths relative to its folder). Rivals are not in git (SPEC.md).
require "json"
require "socket"
require "timeout"
require "fileutils"
require_relative "../mem"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("../..", __dir__)
FRESH = __dir__
WORK = File.join(FRESH, "work")
FLOAD = File.join(FRESH, "bin/fload")
TEMPLATE = File.join(WORK, "template.sqlite3")
DUR = (ENV["DUR"] || "5").to_f
WARM = (ENV["WARM"] || "1").to_f
THREADS = (ENV["LOAD_THREADS"] || "4").to_i
ROUNDS = (ENV["ROUNDS"] || "1").to_i
ONLY = (ENV["ONLY"] || "").split(",").map(&:strip).reject(&:empty?)
OUT = ENV["RESULTS_JSONL"] || File.join(FRESH, "results.jsonl")
RUSP_BIN = ENV["RUSP_BIN"] || File.join(FRESH, "app/bin/app")
STARTED = []
at_exit { STARTED.each { |pid| Process.kill("-KILL", pid) rescue nil } }
begin
  Process.setrlimit(:NOFILE, [65_536, Process.getrlimit(:NOFILE)[1]].min)
rescue StandardError
  nil
end

FileUtils.mkdir_p(WORK)
abort "build the load generator: cc -O2 -pthread -o #{FLOAD} bench/fresh/loadgen/fload.c" unless File.executable?(FLOAD)

POST_HDR = ["-H", "Sec-Fetch-Site: same-origin"].freeze
CELLS = {
  "json64" => { kind: "http", c: 64, args: ["-path", "/items/{id}.json"] },
  "json1024" => { kind: "http", c: 1024, args: ["-path", "/items/{id}.json"] },
  "html64" => { kind: "http", c: 64, args: ["-path", "/items/{id}"] },
  "write_json64" => { kind: "http", c: 64, args: ["-method", "POST", "-path", "/items.json", "-ctype", "application/json",
                                                  "-body", '{"item":{"name":"n{n}","qty":{id}}}', *POST_HDR] },
  "write_form64" => { kind: "http", c: 64, args: ["-method", "POST", "-path", "/items", "-ctype", "application/x-www-form-urlencoded",
                                                  "-body", "item%5Bname%5D=n{n}&item%5Bqty%5D={id}", *POST_HDR] },
  "echo1k" => { kind: "echo", c: 1000, args: [] },
  "echo10k" => { kind: "echo", c: 10_000, args: [] },
  "fanout1k" => { kind: "fanout", c: 1000, args: ["-inflight", "8"] },
  "fanout10k" => { kind: "fanout", c: 10_000, args: ["-inflight", "8"] },
}.freeze
PICK = (ENV["CELLS"] || CELLS.keys.join(",")).split(",").map(&:strip)

def servers
  list = [{ name: "Rusp", dir: File.dirname(RUSP_BIN), cmd: [RUSP_BIN], env: { "SECRET_KEY_BASE_DUMMY" => "1" },
            size: [RUSP_BIN], port: 7400, settle: 5 }]
  Dir[File.join(FRESH, "rivals/*/server.json")].sort.each_with_index do |f, i|
    j = JSON.parse(File.read(f))
    dir = File.dirname(f)
    abs = ->(p) { p.start_with?("/") ? p : File.join(dir, p) }
    cmd = j["cmd"].each_with_index.map { |p, k| k.zero? || File.exist?(abs.(p)) ? abs.(p) : p }
    list << { name: j["name"], dir: dir, cmd: cmd, env: j["env"] || {}, size: (j["size"] || []).map(&abs),
              port: 7401 + i, settle: j["name"] == "Phoenix" ? 15 : 5 }
  end
  list.select! { |s| ONLY.any? { |o| s[:name].downcase == o.downcase } } unless ONLY.empty?
  list.reject do |s|
    missing = !File.executable?(s[:cmd][0])
    $stderr.puts "#{s[:name]}: not built (#{s[:cmd][0]}), skipped" if missing
    missing
  end
end

def load_avg = `sysctl -n vm.loadavg`.strip.delete("{}").split.map(&:to_f)

def sh_size(paths)
  paths.sum do |p|
    rp = File.realpath(p) rescue p
    next 0 unless File.exist?(rp)
    File.directory?(rp) ? IO.popen(["du", "-sk", rp], &:read).to_i * 1024 : File.size(rp)
  end
end

def port_free?(port)
  TCPSocket.new("127.0.0.1", port).close
  false
rescue Errno::ECONNREFUSED
  true
end

def wait_quiet_ports(limit = 15_000)
  60.times do
    break if `sysctl -n net.inet.tcp.pcbcount 2>/dev/null`.to_i <= limit
    sleep 1
  end
end

# The database every server starts from: the Rusp app's migration on an
# empty file, then bench/fresh/seed.sh (1,000 items).
def make_template
  return if File.exist?(TEMPLATE) && ENV["NEW_TEMPLATE"] != "1"
  FileUtils.rm_f(Dir[TEMPLATE + "*"])
  abort "Rusp binary missing (#{RUSP_BIN}): cd bench/fresh/app && bin/rusp build" unless File.executable?(RUSP_BIN)
  env = { "PORT" => "7400", "DATABASE_PATH" => TEMPLATE, "SECRET_KEY_BASE_DUMMY" => "1" }
  pid, = Mem.start_server(env, [RUSP_BIN], 7400, { out: File::NULL, err: File::NULL, pgroup: true, chdir: File.dirname(RUSP_BIN) },
                          warm: false, path: "/up")
  Mem.stop_server(pid, true)
  system({ "DB" => TEMPLATE }, File.join(FRESH, "seed.sh"), exception: true)
  FileUtils.rm_f(Dir[TEMPLATE + "-*"])
end

def fresh_db(name)
  db = File.join(WORK, "#{name.downcase}.sqlite3")
  FileUtils.rm_f(Dir[db + "*"])
  FileUtils.cp(TEMPLATE, db)
  db
end

def parse_fload(out)
  h = {}
  out.scan(/(\w+)=(\S+)/) { |k, v| h[k] = v =~ /\A-?\d+(\.\d+)?\z/ ? v.to_f : v }
  h
end

def emit(rec)
  File.open(OUT, "a") { |f| f.puts(JSON.generate(rec)) }
end

commit = `git -C #{ROOT} rev-parse --short HEAD`.strip
dirty = !`git -C #{ROOT} status --porcelain -- lib cli gems bench/fresh/app`.strip.empty?
make_template
list = servers
ROUNDS.times do |r|
  round = "#{Time.now.utc.strftime("%Y%m%dT%H%M%S")}-#{r}"
  # Rotate the order each round, so no server always runs first (or last).
  order = list.rotate(r % list.size)
  order.each do |s|
    abort "port #{s[:port]} is busy" unless port_free?(s[:port])
    wait_quiet_ports
    la0 = load_avg
    db = fresh_db(s[:name])
    env = s[:env].merge("PORT" => s[:port].to_s, "DATABASE_PATH" => db)
    opts = { out: File::NULL, err: File::NULL, pgroup: true, chdir: s[:dir] }
    pid, start_ms = Mem.start_server(env, [[s[:cmd][0], s[:cmd][0]], *s[:cmd][1..]], s[:port], opts, path: "/items/1.json")
    STARTED << pid
    sleep s[:settle]
    tree = Mem.tree(pid)
    base = { round: round, commit: commit, dirty: dirty, server: s[:name] }
    emit(base.merge(metric: "start", start_ms: start_ms, idle_fp_mb: Mem.footprint_mb(tree).round(3),
                    idle_rss_mb: Mem.rss_mb(tree).round(3), procs: tree.size, size_mb: (sh_size(s[:size]) / 1048576.0).round(3)))
    $stderr.puts format("%-8s start %.1f ms  idle footprint %.2f MB (%d procs)", s[:name], start_ms, Mem.footprint_mb(tree), tree.size)
    PICK.each do |cell|
      c = CELLS.fetch(cell)
      wait_quiet_ports if c[:c] >= 1000
      stop = Mem.peak(pid, every: 0.25)
      c0 = Mem.cpu_total(pid)
      out = IO.popen([FLOAD, c[:kind], "-addr", "127.0.0.1:#{s[:port]}", "-c", c[:c].to_s, "-t", THREADS.to_s,
                      "-d", DUR.to_s, "-w", WARM.to_s, *c[:args]], err: %i[child out], &:read)
      c1 = Mem.cpu_total(pid)
      peak_rss, peak_fp = stop.call
      m = parse_fload(out)
      cpu_us = m["ok"].to_f > 0 ? ((c1[0] - c0[0]) * 1e6 / (m["ok"] * (DUR + WARM) / DUR)).round(2) : nil
      emit(base.merge(metric: cell, rate: m["rate"], ok: m["ok"], errors: m["errors"], p50: m["p50"], p99: m["p99"],
                      p999: m["p999"], max: m["max"], connect_failed: m["connect_failed"], peak_fp_mb: peak_fp.round(3),
                      peak_rss_mb: peak_rss.round(3), cpu_us_per_op: cpu_us, raw: out.strip))
      $stderr.puts format("%-8s %-13s %10.0f/s  p50 %8.3f  p99 %8.3f  p99.9 %8.3f ms  err %d  cfail %d  peak fp %.1f MB  cpu %s us/op",
                          s[:name], cell, m["rate"].to_f, m["p50"].to_f, m["p99"].to_f, m["p999"].to_f, m["errors"].to_i,
                          m["connect_failed"].to_i, peak_fp, cpu_us.inspect)
    end
    Mem.stop_server(pid, true)
    STARTED.delete(pid)
    emit(base.merge(metric: "load", load_before: la0, load_after: load_avg))
    sleep 1
  end
end
