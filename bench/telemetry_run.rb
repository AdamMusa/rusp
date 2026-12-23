# Telemetry overhead on examples/hello: the same binary with telemetry off
# and on, and (optionally) a build without the telemetry code at all, run
# in interleaved rounds through the same load generator as bench/run.rb,
# recording requests/second and server CPU per request.
#
#   bin/facet build examples/hello/app.rb -o build/hello
#   BASE_BIN=/path/to/hello-without-telemetry \
#     bench/lock.sh run ruby bench/telemetry_run.rb
#
# ROUNDS (default 3), DUR (seconds per cell, default 5), CONNS (64),
# PIPES ("1,16"), PATHS ("/,/users/42"), FACET_WORKERS (default 4).
require "socket"
require "timeout"
require_relative "bench_lock"
Encoding.default_external = Encoding::UTF_8

ROOT = File.expand_path("..", __dir__)
LOADGEN = File.join(ROOT, "bench/bin/loadgen")
abort "build the load generator first: bench/build.sh loadgen" unless File.exist?(LOADGEN)
HELLO = ENV["HELLO_BIN"] || File.join(ROOT, "build/hello")
DUR = (ENV["DUR"] || "5").to_i
CONNS = (ENV["CONNS"] || "64").to_i
ROUNDS = (ENV["ROUNDS"] || "3").to_i
PIPES = (ENV["PIPES"] || "1,16").split(",").map(&:to_i)
PATHS = (ENV["PATHS"] || "/,/users/42").split(",")
WORKERS = ENV["FACET_WORKERS"] || "4"
PORT = (ENV["PORT"] || "8480").to_i

VARIANTS = []
VARIANTS << ["no telemetry code (BASE_BIN)", ENV["BASE_BIN"], {}] if ENV["BASE_BIN"]
VARIANTS << ["telemetry off", HELLO, { "FACET_TELEMETRY" => "0" }]
VARIANTS << ["telemetry on (10% sampled)", HELLO, { "FACET_TELEMETRY" => "1" }]
VARIANTS << ["telemetry on (100% sampled)", HELLO, { "FACET_TELEMETRY" => "1", "FACET_TELEMETRY_SAMPLE" => "1" }] if ENV["FULL"] == "1"

STARTED = []
at_exit { STARTED.each { |pid| Process.kill("KILL", pid) rescue nil } }

def tree(pid)
  kids = `pgrep -P #{pid}`.split.map(&:to_i)
  [pid] + kids.flat_map { |k| tree(k) }
end

def cpu_seconds(pids)
  out = `ps -o time= -p #{pids.join(",")} 2>/dev/null`
  out.split.sum do |t|
    parts = t.split(":").map(&:to_f)
    parts.reverse.each_with_index.sum { |v, i| v * (60**i) }
  end
end

def wait_port(port)
  Timeout.timeout(10) do
    begin
      TCPSocket.new("127.0.0.1", port).close
    rescue Errno::ECONNREFUSED
      sleep 0.05
      retry
    end
  end
end

results = Hash.new { |h, k| h[k] = [] }
ROUNDS.times do |round|
  VARIANTS.each do |name, bin, env|
    pid = Process.spawn({ "PORT" => PORT.to_s, "FACET_WORKERS" => WORKERS }.merge(env), [bin, bin], out: File::NULL, err: File::NULL)
    STARTED << pid
    wait_port(PORT)
    sleep 0.5
    PIPES.each do |p|
      PATHS.each do |path|
        c0 = cpu_seconds(tree(pid))
        out = IO.popen([LOADGEN, "-addr", "127.0.0.1:#{PORT}", "-path", path, "-c", CONNS.to_s, "-p", p.to_s,
                        "-d", "#{DUR}s", "-w", "1s"], &:read).force_encoding("UTF-8")
        c1 = cpu_seconds(tree(pid))
        m = out.match(/requests=(\d+) errors=(\d+) rps=(\d+)/)
        raise "loadgen failed: #{out}" unless m
        total = m[1].to_i * (DUR + 1.0) / DUR
        us = (c1 - c0) * 1e6 / total
        results[[name, p, path]] << [m[3].to_i, us]
        $stderr.puts format("round %d  %-30s p=%-2d %-10s %9d rps  %.2f µs CPU/req  errors=%s", round + 1, name, p, path, m[3].to_i, us, m[2])
      end
    end
    kids = tree(pid)
    Process.kill("TERM", pid)
    begin
      Timeout.timeout(5) { Process.wait(pid) }
    rescue Timeout::Error
      $stderr.puts "  (#{name}: still running 5 s after TERM; killed)"
      kids.each { |k| Process.kill("KILL", k) rescue nil }
      Process.wait(pid) rescue nil
    end
    STARTED.delete(pid)
    sleep 0.5
  end
end

def median(a)
  s = a.sort
  s[s.size / 2]
end

puts "| Variant | Pipelining | Path | req/s (median of #{ROUNDS}) | CPU µs/req (median) |"
puts "|---|--:|---|--:|--:|"
PIPES.each do |p|
  PATHS.each do |path|
    VARIANTS.each do |name, _, _|
      r = results[[name, p, path]]
      puts format("| %s | %d | `%s` | %d | %.2f |", name, p, path, median(r.map(&:first)), median(r.map(&:last)))
    end
  end
end
