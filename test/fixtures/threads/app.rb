# An app whose actions use Thread, Mutex and Queue: Spinel links its
# threaded runtime (libspinel_rt_mt) into the binary, and every request
# here spawns threads inside a worker's event loop
# (test/threads_feature_test.rb).
require_relative "../../../lib/rusp"

class ThreadsController < Rusp::Controller
  # One thread, its value read under a Mutex.
  def show
    t = Thread.new { 21 * 2 }
    m = Mutex.new
    v = m.synchronize { t.value }
    render plain: "threads=#{v}"
  end

  # Several threads adding to one counter under a Mutex, and a Queue.
  def many
    lock = Mutex.new
    q = Queue.new
    n = 0
    ts = Array.new(4) { |i| Thread.new(i) { |k| lock.synchronize { n += k + 1 }; q << k } }
    ts.each(&:join)
    got = 0
    4.times { got += q.pop }
    render plain: "sum=#{n} queued=#{got}"
  end

  # A thread that sleeps: the worker's other connections are served meanwhile.
  def sleepy
    t = Thread.new { sleep 0.2; 7 }
    render plain: "slept=#{t.value}"
  end
end

Rusp.routes do
  root "threads#show"
  get "/many", to: "threads#many"
  get "/sleepy", to: "threads#sleepy"
end

Rusp.run
