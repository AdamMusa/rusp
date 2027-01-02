# Rusp::Actor's checks, compiled by Spinel and run by
# test/actor_feature_test.rb: prints "ok <name>" per check, "FAIL ..." for
# a failed one, "all ok" at the end.
require_relative "../../../lib/rusp/server/coroutine"

$fails = 0
def check(name, ok, detail = "")
  if ok
    puts "ok #{name}"
  else
    $fails += 1
    puts "FAIL #{name} #{detail}"
  end
end

def settle
  Rusp::Co.run_all
end

$log = [""]
$log.pop
BOOM = RuntimeError.new("boom")

class Recorder < Rusp::Actor
  attr_reader :got

  def initialize
    super()
    @got = [nil]
    @got.pop
  end

  def receive(message)
    @got << message
    message
  end
end

class Adder < Rusp::Actor
  def initialize(n)
    super()
    @n = n
  end

  def started
    $log << "adder started"
  end

  def receive(message)
    raise BOOM if message == :boom
    @n += message.to_i
    @n
  end
end

class Crasher < Rusp::Actor
  def receive(message)
    raise ArgumentError, "bad #{message}"
  end
end

class BadStart < Rusp::Actor
  def started
    raise BOOM
  end
end

class Watcher < Rusp::Actor
  attr_reader :downs, :exits

  def initialize
    super()
    @downs = [Rusp::Actor::Down.new(nil, nil, 0)]
    @downs.pop
    @exits = [Rusp::Actor::Exit.new(nil, nil)]
    @exits.pop
  end

  def receive(message)
    @downs << message if message.is_a?(Rusp::Actor::Down)
    @exits << message if message.is_a?(Rusp::Actor::Exit)
    nil
  end
end

class Sleeper < Rusp::Actor
  def receive(message)
    begin
      Rusp.sleep_ms(message.to_i)
      $log << "slept #{message}"
    ensure
      $log << "sleeper ensure"
    end
    message
  end
end

class Relay < Rusp::Actor
  def initialize(chan)
    super()
    @chan = chan
  end

  def receive(message)
    v = @chan.pop
    $log << "relay #{v}"
    v
  end
end

class Deep < Rusp::Actor
  # (an Array per frame: no compiler turns it into a loop)
  def descend(n)
    a = [n, n + 1, n + 2]
    descend(n + 1) + a[0]
  end

  def receive(message)
    descend(0)
  end
end

class Stopper < Rusp::Actor
  def receive(message)
    stop(:done) if message == :quit
    $log << "after stop #{message}"
    nil
  end
end

class Asker < Rusp::Actor
  def initialize(target)
    super()
    @target = target
  end

  def receive(message)
    @target.ask(message)
  end
end

class Worker < Rusp::Actor
  def initialize(name)
    super()
    @name = name
  end

  def started
    $log << "start #{@name}"
  end

  def receive(message)
    raise BOOM if message == :crash
    stop if message == :quit
    @name
  end
end

def names_started
  $log.select { |l| l.start_with?("start ") }.map { |l| l.sub("start ", "") }
end

Rusp::Co.on? || abort("coroutines unavailable")

# ---- messages ----
r = Recorder.spawn
r << 1
r << :two
r << "three"
r << nil
r << [4]
settle
check "mailbox order", r.got == [1, :two, "three", nil, [4]], r.got.inspect
a = Adder.spawn(10)
check "ask answers", a.ask(5) == 15 && a.ask(1) == 16
check "started first", $log.include?("adder started")
t = Rusp::Task.spawn { a.ask(4) }
check "ask from a task", t.value == 20

# ---- let it crash ----
c = Crasher.spawn
ok_after = Adder.spawn(0)
c << :x
settle
check "a crash ends only its actor", !c.alive? && ok_after.alive? && ok_after.ask(2) == 2
b = BadStart.spawn
settle
check "a crash in started ends it", !b.alive?
raised = ""
begin
  a.ask(:boom)
rescue RuntimeError => e
  raised = e.message
end
check "ask raises the handler's exception", raised == "boom" && !a.alive?
dd = Deep.spawn
other = Adder.spawn(1)
dd << 1
settle
check "stack overflow ends only its actor", !dd.alive? && other.ask(1) == 2

# ---- monitors ----
w = Watcher.spawn
c2 = Crasher.spawn
ref = w.monitor(c2)
c2 << :y
settle
d = w.downs.first
check "monitor: Down with the exception", w.downs.size == 1 && d.actor.equal?(c2) && d.ref == ref && d.reason.is_a?(ArgumentError) && d.reason.message == "bad y"
q = Adder.spawn(0)
ref2 = w.monitor(q)
q.stop
settle
check "monitor: Down on a normal stop", w.downs.size == 2 && w.downs[1].reason == :normal && w.downs[1].ref == ref2
q2 = Adder.spawn(0)
ref3 = w.monitor(q2)
w.demonitor(ref3)
q2.stop
settle
check "demonitor: no Down", w.downs.size == 2
w.monitor(q2)
settle
check "monitor an ended actor: Down :noproc", w.downs.size == 3 && w.downs[2].reason == :noproc
check "the watcher lives on", w.alive?

# ---- links ----
l1 = Crasher.spawn
l2 = Adder.spawn(0)
l2.link(l1)
l1 << :z
settle
check "link: a crash takes the linked actor down", !l1.alive? && !l2.alive?
tw = Watcher.spawn
tw.trap_exit = true
l3 = Crasher.spawn
tw.link(l3)
l3 << :q
settle
check "trap_exit: an Exit message instead", tw.alive? && tw.exits.size == 1 && tw.exits[0].actor.equal?(l3) && tw.exits[0].reason.is_a?(ArgumentError)
l4 = Adder.spawn(0)
l5 = Adder.spawn(0)
l4.link(l5)
l5.stop
settle
check "link: a normal end takes no one down", l4.alive? && !l5.alive?
l6 = Adder.spawn(0)
tw.link(l6)
l6.stop(:shutdown)
settle
check "trap_exit: Exit for :shutdown too", tw.exits.size == 2 && tw.exits[1].reason == :shutdown
tw2 = Watcher.spawn
tw2.trap_exit = true
tw2.stop(:please)
settle
check "stop on a trapping actor: an Exit message", tw2.alive? && tw2.exits.size == 1 && tw2.exits[0].reason == :please
tw2.kill
settle
check "kill: untrappable", !tw2.alive?
u1 = Crasher.spawn
u2 = Adder.spawn(0)
u1.link(u2)
u1.unlink(u2)
u1 << :w
settle
check "unlink", !u1.alive? && u2.alive?
chain = [Adder.spawn(0)]
9_999.times { |i| chain << Adder.spawn(i).link(chain[-1]) }
chain[5000].kill
settle
check "a chain of 10,000 links ends, no recursion", chain.none?(&:alive?)

# ---- stop ----
st = Stopper.spawn
st << :quit
st << :late
settle
check "stop on itself: after the current message", !st.alive? && $log.include?("after stop quit") && !$log.include?("after stop late")
sw = Watcher.spawn
st2 = Stopper.spawn
sw.monitor(st2)
st2 << :quit
settle
check "stop's reason reaches watchers", sw.downs.size == 1 && sw.downs[0].reason == :done

# ---- handlers that wait ----
s1 = Sleeper.spawn
fast = Adder.spawn(0)
s1 << 300
t0 = Rusp::Co.rusp_co_clock_ms
fast << 1
v = fast.ask(1)
early = Rusp::Co.rusp_co_clock_ms - t0
check "a waiting handler holds up no one", v == 2 && early < 250 && !$log.include?("slept 300"), "early=#{early}"
settle
check "the waiting handler finishes", $log.include?("slept 300") && s1.alive?
ch = Rusp::TaskChannel.new
rl = Relay.spawn(ch)
rl << :go
settle
Rusp.spawn { ch.push(42) }
settle
check "a handler waits on a channel", $log.include?("relay 42")
s2 = Sleeper.spawn
s2 << 60_000
settle_start = Rusp::Co.rusp_co_clock_ms
Rusp::Co.run_ready
s2.kill
settle
check "kill while its handler waits: ensure runs", !s2.alive? && $log.include?("sleeper ensure") && Rusp::Co.rusp_co_clock_ms - settle_start < 1000
tgt = Adder.spawn(100)
ak = Asker.spawn(tgt)
check "an actor asks another", ak.ask(5) == 105
self_ask = ""
begin
  tgt.ask(:boom)
rescue RuntimeError => e
  self_ask = e.message
end
check "ask to a crashing actor raises there", self_ask == "boom"
late = ""
begin
  tgt.ask(1)
rescue Rusp::ActorError => e
  late = e.message
end
check "ask to an ended actor raises", !late.empty?
slow = Sleeper.spawn
timed = false
begin
  slow.ask(200, 20)
rescue Rusp::Cancelled
  timed = true
end
check "ask with a timeout", timed
settle

# ---- supervisors ----
$log.clear
sup = Rusp::Supervisor.new(strategy: :one_for_one, max_restarts: 5, within_ms: 10_000)
sup.child(:a) { Worker.spawn("a") }
sup.child(:b) { Worker.spawn("b") }
sup.child(:c) { Worker.spawn("c") }
sup.start
settle
first_b = sup[:b]
sup[:b] << :crash
settle
check "one_for_one restarts that child", names_started == %w[a b c b] && !first_b.alive? && sup[:b].alive? && !sup[:b].equal?(first_b) && sup[:a].alive?
check "one_for_one: the reason is kept", sup.last_reason.equal?(BOOM) && sup.restarts == 1

$log.clear
sup2 = Rusp::Supervisor.new(strategy: :one_for_all, max_restarts: 5, within_ms: 10_000)
sup2.child(:a) { Worker.spawn("a") }
sup2.child(:b) { Worker.spawn("b") }
sup2.child(:c) { Worker.spawn("c") }
sup2.start
settle
old_a = sup2[:a]
sup2[:b] << :crash
settle
check "one_for_all restarts every child in order", names_started == %w[a b c a b c] && !old_a.alive? && sup2[:a].alive? && sup2[:c].alive?

$log.clear
sup3 = Rusp::Supervisor.new(strategy: :rest_for_one, max_restarts: 5, within_ms: 10_000)
sup3.child(:a) { Worker.spawn("a") }
sup3.child(:b) { Worker.spawn("b") }
sup3.child(:c) { Worker.spawn("c") }
sup3.start
settle
keep_a = sup3[:a]
sup3[:b] << :crash
settle
check "rest_for_one restarts it and the ones after", names_started == %w[a b c b c] && sup3[:a].equal?(keep_a)

$log.clear
sup4 = Rusp::Supervisor.new(max_restarts: 2, within_ms: 10_000)
sup4.child(:a) { Worker.spawn("a") }
sup4.child(:t, restart: :temporary) { Worker.spawn("t") }
sup4.child(:r, restart: :transient) { Worker.spawn("r") }
sup4.start
settle
sup4[:t] << :crash
sup4[:r] << :quit
settle
check "temporary and transient (normal end): not restarted", names_started == %w[a t r] && sup4[:t].nil? && sup4[:r].nil?
sw2 = Watcher.spawn
sw2.monitor(sup4)
3.times do
  k = sup4[:a]
  k << :crash unless k.nil?
  settle
end
check "past the intensity the supervisor gives up", sup4.failed? && !sup4.alive? && sw2.downs.size == 1 && sw2.downs[0].reason == :shutdown

$log.clear
top = Rusp::Supervisor.new(strategy: :one_for_one, max_restarts: 5, within_ms: 10_000)
top.child(:inner) do
  inner = Rusp::Supervisor.new(max_restarts: 0, within_ms: 10_000)
  inner.child(:w) { Worker.spawn("w") }
  inner.start
end
top.start
settle
inner1 = top[:inner]
w1 = inner1[:w]
w1 << :crash
settle
inner2 = top[:inner]
check "a tree: the failed supervisor is restarted by its parent", !inner1.alive? && !inner2.nil? && !inner2.equal?(inner1) && inner2[:w].alive? && names_started == %w[w w]
top.stop(:shutdown)
settle
check "stopping a tree stops every actor in it", !top.alive? && !inner2.alive?

# ---- churn and the collector ----
live0 = Rusp::Co.rusp_ac_stat(1)
ids0 = Rusp::Co.rusp_ac_stat(2)
3.times do
  ws = [Adder.new(0)].first(0)
  20_000.times { ws << Adder.spawn(0) }
  settle
  ws.each { |x| x << 1 }
  ws.each(&:stop)
  settle
end
check "churn: ended actors leave nothing live", Rusp::Co.rusp_ac_stat(1) == live0, "live #{Rusp::Co.rusp_ac_stat(1)} vs #{live0}"
check "churn: ids are reused", Rusp::Co.rusp_ac_stat(2) - ids0 <= 20_001 + 64, "ids #{Rusp::Co.rusp_ac_stat(2) - ids0}"
keep = [Recorder.new].first(0)
200.times { keep << Recorder.spawn }
settle
keep.each_with_index { |x, i| x << "m#{i}" * 3 }
keep.each_with_index { |x, i| x << [i, "n#{i}"] }
GC.start
200.times { |i| ("x" * 100) + i.to_s }
GC.start
settle
check "the collector keeps what mailboxes hold", keep.each_with_index.all? { |x, i| x.got == ["m#{i}" * 3, [i, "n#{i}"]] }

puts "stats actors live=#{Rusp::Co.rusp_ac_stat(1)} ids=#{Rusp::Co.rusp_ac_stat(2)} runners=#{Rusp::Co.rusp_ac_stat(3)}"
puts($fails == 0 ? "all ok" : "#{$fails} failed")
exit($fails == 0 ? 0 : 1)
