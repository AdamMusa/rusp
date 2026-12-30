# The C coroutine engine (lib/rusp/server/coroutine.rb) on its own,
# compiled by Spinel: each check prints "ok <name>" or "FAIL <name>: why".
# Built and run by test/coroutine_feature_test.rb. Its build is also the
# check that the trampoline's call to Rusp.co_entry still matches what
# Spinel generates.
require_relative "../../../lib/rusp/server/coroutine"

$fails = 0
def check(name, cond, detail = "")
  if cond
    puts "ok #{name}"
  else
    $fails += 1
    puts "FAIL #{name}: #{detail}"
  end
end

# An exception that is not a StandardError.
class Boom < Exception; end

# A job driven by hand, for the raw resume/park answers.
class RawJob
  attr_reader :log
  def initialize(kind)
    @kind = kind
    @log = [""]
    @log.pop
  end

  def co_run
    case @kind
    when "park2"
      @log << "a"
      Rusp::Co.rusp_co_park
      @log << "b"
      Rusp::Co.rusp_co_park
      @log << "c"
    when "deep"
      @log << "deep"
      RawJob.recurse(0)
    when "escape"
      raise Boom, "not a StandardError"
    end
    nil
  end

  def co_wait(ms)
    Rusp::Co.rusp_co_park_ms(ms)
  end

  def co_wake(h)
    Rusp::Co.rusp_co_wake(h)
    nil
  end

  def self.recurse(n)
    a = [n, n + 1, n + 2]
    RawJob.recurse(n + 1) + a[0]
  end
end

def raw(kind)
  j = RawJob.new(kind)
  slot = Rusp::Co.attach(j)
  h = Rusp::Co.spawn(slot)
  [j, h]
end

check("on", Rusp::Co.on?, "coroutines unavailable")

# 1. raw park/resume answers
j, h = raw("park2")
r1 = Rusp::Co.rusp_co_resume(h)
check("resume parks", r1 == 1 && j.log == ["a"], "#{r1} #{j.log.inspect}")
check("current off stack", Rusp::Co.current == -1)
r2 = Rusp::Co.rusp_co_resume(h)
r3 = Rusp::Co.rusp_co_resume(h)
check("resume to the end", r2 == 1 && r3 == 0 && j.log == %w[a b c], "#{r2} #{r3} #{j.log.inspect}")
check("finished cannot resume", Rusp::Co.rusp_co_resume(h) == -2)
check("park off a coroutine", Rusp::Co.rusp_co_park == 0)

# 2. SystemStackError inside a coroutine: its resume answers -1, the
#    program (the worker) carries on, and the next coroutines work
j, h = raw("deep")
r = Rusp::Co.rusp_co_resume(h)
err = Rusp::Co.rusp_co_error(h)
Rusp::Co.rusp_co_free(h)
check("stack overflow contained", r == -1 && err.include?("SystemStackError"), "#{r} #{err}")
j, h = raw("escape")
r = Rusp::Co.rusp_co_resume(h)
err = Rusp::Co.rusp_co_error(h)
Rusp::Co.rusp_co_free(h)
check("non-StandardError contained", r == -1 && err.include?("Boom"), "#{r} #{err}")
j, h = raw("park2")
check("works after overflow", Rusp::Co.rusp_co_resume(h) == 1 && Rusp::Co.rusp_co_resume(h) == 1 && Rusp::Co.rusp_co_resume(h) == 0)

# 3. tasks and channels: values, ordering
ch = Rusp::TaskChannel.new
got = [0]
got.pop
t1 = Rusp::Task.spawn do
  3.times { got << ch.pop }
  got.sum
end
t2 = Rusp::Task.spawn do
  ch.push(1)
  Rusp.sleep_ms(5)
  ch.push(2)
  ch.push(3)
  :sent
end
check("task values", t1.value == 6 && t2.value == :sent && got == [1, 2, 3], got.inspect)

# 4. an exception raised across a park reaches the task's caller, and a
#    rescue inside the coroutine catches one raised after a park
t = Rusp::Task.spawn do
  Rusp.sleep_ms(1)
  raise ArgumentError, "after park"
end
msg = ""
begin
  t.value
rescue ArgumentError => e
  msg = e.message
end
check("raise across park", msg == "after park", msg)
t = Rusp::Task.spawn do
  begin
    Rusp.sleep_ms(1)
    raise KeyError, "inner"
  rescue KeyError => e
    Rusp.sleep_ms(1) # parks again inside the rescue clause
    "rescued #{e.message}"
  end
end
check("rescue across park", t.value == "rescued inner")

# 5. ensure blocks run on cancellation, and the error is Cancelled
log = [""]
log.pop
t = Rusp::Task.spawn do
  begin
    log << "start"
    Rusp.sleep_ms(10_000)
    log << "not reached"
  ensure
    log << "ensure"
  end
end
Rusp::Co.run_ready
t.cancel
cerr = nil
begin
  t.value
rescue Rusp::Cancelled => e
  cerr = e
end
check("cancel runs ensure", log == %w[start ensure] && !cerr.nil?, log.inspect)
# (a cancel raises the one Rusp::CANCEL, its message "cancelled", every time;
# object_id, as equal? on a rescued exception is false on Spinel 49eda357)
t2 = Rusp::Task.spawn { Rusp.sleep_ms(10_000) }
Rusp::Co.run_ready
t2.cancel
t2.join
check("cancel raises the sentinel", !cerr.nil? && cerr.object_id == Rusp::CANCEL.object_id && t2.error.object_id == Rusp::CANCEL.object_id && cerr.message == "cancelled",
      "#{cerr.inspect} #{t2.error.inspect}")

# 6. break / next / return from blocks across parks
def find_first_over(limit, ch)
  [1, 2, 3, 4, 5].each do |x|
    ch.pop
    return x if x > limit
  end
  -1
end
ch2 = Rusp::TaskChannel.new
t = Rusp::Task.spawn do
  out = [0]
  out.pop
  [1, 2, 3, 4].each do |x|
    Rusp.sleep_ms(1)
    next if x == 2
    break if x == 4
    out << x
  end
  r = find_first_over(2, ch2)
  out << r
  out
end
feeder = Rusp::Task.spawn do
  5.times { |i| ch2.push(i); Rusp.sleep_ms(1) }
end
check("break next return across parks", t.value == [1, 3, 3], t.value.inspect)
feeder.join

# 7. a timed-out wait raises Cancelled and leaves the channel usable
ch3 = Rusp::TaskChannel.new
t = Rusp::Task.spawn do
  begin
    ch3.pop(5)
    "no timeout"
  rescue Rusp::Cancelled => e
    "timeout"
  end
end
check("pop timeout", t.value == "timeout")

# 8. the GC while many coroutines are parked holding objects, and while
#    one runs: everything they hold survives
gate = Rusp::TaskChannel.new
holders = [] #: Array[Rusp::Task]
200.times do |i|
  holders << Rusp::Task.spawn do
    s = "held-#{i}-" * 20
    a = (0...50).map { |k| "v#{k}-#{i}" }
    gate.pop
    s == "held-#{i}-" * 20 && a[49] == "v49-#{i}" && a.size == 50
  end
end
Rusp::Co.run_ready
st = Rusp::Co.stats
puts "info parked #{st["parked"]}, stack bytes kept per parked coroutine #{st["saved_bytes"] / 200} (compact) or #{st["mapped"]} stacks mapped"
junk = 0
300_000.times { |k| junk += "x#{k}".size } # several collections, all of them parked
200.times { gate.push(1) }
oks = holders.count { |h| h.value == true }
check("gc keeps parked roots", oks == 200, "#{oks}/200")
big = Rusp::Task.spawn do
  total = 0
  20.times do
    arr = (0...20_000).map { |k| "s#{k}" }
    Rusp.sleep_ms(0)
    total += arr.size
  end
  total
end
check("gc while running", big.value == 400_000)

# 8b. fire and forget: Rusp.spawn runs the block on its own coroutine; one
#     that raises is logged and leaves nothing behind
seen = [0]
seen.pop
300.times { |i| Rusp.spawn { Rusp.sleep_ms(1); seen << i } }
50.times { Rusp.spawn { Rusp.sleep_ms(1); raise ArgumentError, "spawned failure" } }
Rusp::Co.run_all
st = Rusp::Co.stats
check("spawn runs and contains failures", seen.size == 300 && st["live"] == 0, "#{seen.size} #{st.inspect}")
check("spawn frees failed slots", Rusp::CO_SPAWN_FREE.size >= 350, Rusp::CO_SPAWN_FREE.size.to_s)

# 9. churn: many short coroutines leave nothing behind
stats0 = Rusp::Co.stats
n = 100_000
done = 0
batch = [] #: Array[Rusp::Task]
n.times do |i|
  batch << Rusp::Task.spawn { i + 1 }
  if batch.size == 1000
    batch.each { |b| done += 1 if b.value > 0 }
    batch.clear
  end
end
s = Rusp::Co.stats
check("churn completes", done == n, done.to_s)
check("churn leaks nothing", s["live"] == 0 && s["parked"] == 0, s.inspect)
# (stacks past the warm pool, RUSP_CO_POOL = 64 by default, are unmapped)
check("churn keeps only the pool mapped", s["mapped"] <= 64 + 1, s.inspect)
check("churn spawned them all", s["spawns"] - stats0["spawns"] >= n, s.inspect)

puts "stats #{Rusp::Co.stats.inspect}"
puts($fails == 0 ? "all ok" : "#{$fails} failed")
exit($fails == 0 ? 0 : 1)
