# Rusp's side of the concurrency and supervision micro-benchmarks
# (bench/sup_run.rb runs it beside the Go, Rust, Elixir and C programs,
# with the same command line and one JSON line out):
#   spawn N | pingpong M | ring N M | fanout N R | restart STRATEGY N R | storm MAXR WITHIN_MS [UNLIMITED]
# A unit is a Rusp::Task on a C coroutine; messages go through
# Rusp::Channel; supervision is Rusp::TaskSupervisor.
#   $SPINEL bench/conc-rusp/conc.rb -o build/conc-rusp
require_relative "../../lib/rusp/server/coroutine"

module BenchNative
  ffi_source <<~C
    #include <stdio.h>
    #include <unistd.h>
    #include <time.h>
    long bench_ns(void) { struct timespec t; clock_gettime(CLOCK_MONOTONIC, &t); return (long)t.tv_sec * 1000000000L + t.tv_nsec; }
    /* the current RSS (KB) as `ps -o rss=` reports it, like every program in the comparison */
    long bench_rss_kb(void) {
      char cmd[64]; snprintf(cmd, sizeof cmd, "/bin/ps -o rss= -p %ld", (long)getpid());
      FILE *f = popen(cmd, "r"); if (!f) return -1;
      long kb = -1; if (fscanf(f, "%ld", &kb) != 1) kb = -1;
      pclose(f); return kb;
    }
  C
  ffi_func :bench_ns, [], :long
  ffi_func :bench_rss_kb, [], :long
end

def now_ns
  BenchNative.bench_ns
end

def fmt(x)
  (x * 10).round / 10.0
end

def pct(sorted, p)
  return 0 if sorted.empty?
  i = (p * sorted.size).ceil - 1
  i = 0 if i < 0
  sorted[i]
end

Rusp::Co.on? || abort("coroutines unavailable")
mode = ARGV[0].to_s

case mode
when "spawn"
  n = ARGV[1].to_i
  # warm-up: the code paths and a first stack
  w = Rusp::Task.spawn { Rusp::Co.wait(-1) }
  Rusp::Co.run_ready
  Rusp::Co.rusp_co_wake(w.handle)
  w.join
  before = BenchNative.bench_rss_kb
  parked = 0
  tasks = [] #: Array[Rusp::Task]
  t0 = now_ns
  n.times do
    tasks << Rusp::Task.spawn do
      parked += 1
      Rusp::Co.wait(-1)
      nil
    end
  end
  Rusp::Co.run_ready # every unit starts and parks
  t1 = now_ns
  after = BenchNative.bench_rss_kb
  abort("only #{parked} of #{n} parked") if parked != n
  t2 = now_ns
  tasks.each { |t| Rusp::Co.rusp_co_wake(t.handle) }
  Rusp::Co.run_ready
  t3 = now_ns
  puts "{\"mode\":\"spawn\",\"n\":#{n},\"spawn_ns_per_unit\":#{fmt((t1 - t0).to_f / n)},\"bytes_per_unit\":#{fmt((after - before) * 1024.0 / n)}," \
       "\"rss_before_kb\":#{before},\"rss_after_kb\":#{after},\"wake_ns_per_unit\":#{fmt((t3 - t2).to_f / n)}}"
when "pingpong"
  m = ARGV[1].to_i
  a = Rusp::Channel.new
  b = Rusp::Channel.new
  pong = Rusp::Task.spawn do
    m.times { b.push(a.pop) }
    nil
  end
  t0 = now_ns
  ping = Rusp::Task.spawn do
    m.times { |i| a.push(i); b.pop }
    nil
  end
  ping.join
  pong.join
  t1 = now_ns
  puts "{\"mode\":\"pingpong\",\"m\":#{m},\"ns_per_roundtrip\":#{fmt((t1 - t0).to_f / m)},\"note\":\"two tasks, one Rusp::Channel per direction\"}"
when "ring"
  n = ARGV[1].to_i
  m = ARGV[2].to_i
  chans = [] #: Array[Rusp::Channel]
  n.times { chans << Rusp::Channel.new }
  hops = 0
  done = Rusp::Channel.new
  n.times do |i|
    inbox = chans[i]
    out = chans[(i + 1) % n]
    Rusp::Task.spawn do
      loop do
        tok = inbox.pop
        break if tok.nil? || tok < 0
        hops += 1
        if hops >= m
          done.push(1)
          break
        end
        out.push(tok + 1)
      end
      nil
    end
  end
  Rusp::Co.run_ready
  t0 = now_ns
  starter = Rusp::Task.spawn do
    chans[0].push(0)
    done.pop
    chans.each { |c| c.push(-1) }
    nil
  end
  starter.join
  t1 = now_ns
  puts "{\"mode\":\"ring\",\"n\":#{n},\"m\":#{m},\"ns_per_hop\":#{fmt((t1 - t0).to_f / m)}}"
when "fanout"
  n = ARGV[1].to_i
  r = ARGV[2].to_i
  probe = [] #: Array[Rusp::Task]
  n.times { probe << Rusp::Task.spawn { (1..1000).sum } }
  probe.each(&:join)
  base = BenchNative.bench_rss_kb
  peak = base
  rounds = [] #: Array[Float]
  lats = [] #: Array[Integer]
  r.times do
    t0 = now_ns
    tasks = [] #: Array[Rusp::Task]
    starts = [] #: Array[Integer]
    ends = [] #: Array[Integer]
    n.times do |i|
      starts << now_ns
      ends << 0
      tasks << Rusp::Task.spawn do
        s = (1..1000).sum
        ends[i] = now_ns
        s
      end
    end
    kb = BenchNative.bench_rss_kb if rounds.empty?
    peak = kb if rounds.empty? && kb > peak
    total = 0
    tasks.each { |t| total += t.value }
    abort("bad total") if total != 500_500 * n
    rounds << (now_ns - t0) / 1000.0
    n.times { |i| lats << ends[i] - starts[i] }
  end
  after = BenchNative.bench_rss_kb
  peak = after if after > peak
  rounds.sort!
  lats.sort!
  puts "{\"mode\":\"fanout\",\"n\":#{n},\"rounds\":#{r},\"median_round_us\":#{fmt(rounds[rounds.size / 2])}," \
       "\"p99_task_us\":#{fmt(pct(lats, 0.99) / 1000.0)},\"peak_rss_delta_kb\":#{peak - base}}"
when "restart"
  strategy = ARGV[1].to_s
  n = ARGV[2].to_i
  r = ARGV[3].to_i
  ready = 0
  crash_ix = -1
  sup = Rusp::TaskSupervisor.new(strategy: strategy, max_restarts: 1_000_000_000, within_ms: 1000)
  n.times do |i|
    sup.child("c#{i}") do
      ready += 1
      loop do
        Rusp::Co.wait(-1)
        raise "crash" if crash_ix == i
      end
    end
  end
  sup.start
  Rusp::Co.run_ready
  abort("not all ready") if ready != n
  expect = strategy == "one_for_one" ? 1 : (strategy == "one_for_all" ? n : n - n / 2)
  times = [] #: Array[Float]
  r.times do
    ready = 0
    crash_ix = n / 2
    t0 = now_ns
    Rusp::Co.rusp_co_wake(sup["c#{n / 2}"].handle)
    Rusp::Co.run_ready while ready < expect
    times << (now_ns - t0) / 1000.0
    crash_ix = -1
  end
  sup.stop
  Rusp::Co.run_ready
  times.sort!
  puts "{\"mode\":\"restart\",\"strategy\":\"#{strategy}\",\"n\":#{n},\"rounds\":#{r},\"median_us\":#{fmt(times[times.size / 2])}," \
       "\"p99_us\":#{fmt(pct(times, 0.99))},\"restarted_per_round\":#{expect}}"
when "storm"
  maxr = ARGV[1].to_i
  within = ARGV[2].to_i
  unlimited = ARGV.size > 3 ? ARGV[3].to_i : 100_000
  starts = 0
  sup = Rusp::TaskSupervisor.new(max_restarts: maxr, within_ms: within)
  sup.child("crasher") do
    starts += 1
    raise "crash at start"
  end
  t0 = now_ns
  sup.start
  Rusp::Co.run_ready until sup.failed? || Rusp::Co.rusp_co_next_ms < 0
  giveup_us = (now_ns - t0) / 1000.0
  restarts = sup.restarts - 1 # (the one past the intensity is refused, not performed)
  sup2 = Rusp::TaskSupervisor.new(max_restarts: 2_000_000_000, within_ms: 1000)
  sup2.child("crasher") do
    raise "crash at start" if sup2.restarts < unlimited
    nil
  end
  t1 = now_ns
  sup2.start
  Rusp::Co.run_ready while sup2.restarts < unlimited || Rusp::Co.rusp_co_next_ms == 0
  rate = unlimited / ((now_ns - t1) / 1.0e9)
  puts "{\"mode\":\"storm\",\"maxr\":#{maxr},\"within_ms\":#{within},\"restarts_before_giveup\":#{restarts},\"giveup_us\":#{fmt(giveup_us)}," \
       "\"unlimited_restarts\":#{unlimited},\"unlimited_restarts_per_s\":#{fmt(rate)}}"
else
  abort("usage: conc spawn N | pingpong M | ring N M | fanout N R | restart STRATEGY N R | storm MAXR WITHIN_MS [UNLIMITED]")
end
