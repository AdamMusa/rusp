# Opt-in: several event loops per worker process, on Spinel's M:N threads
# (true parallelism, no GVL). Use it when workers must share in-process
# state; otherwise the default, one single-threaded process per core, is
# faster (no thread-local bookkeeping, a private GC per core).
#
#   require "rusp/server/threads"   # then RUSP_WORKERS=1 RUSP_THREADS=8
#
# The shared-state lock is Ruby's core Mutex made reentrant with
# Mutex#owned? (no `monitor` package). It stays the runtime's Mutex rather
# than a pthread mutex through FFI on purpose: Spinel runs Threads as green
# threads over a few OS workers, and only a lock the scheduler knows about
# parks a waiting green thread and lets the others on its worker run; a
# pthread_mutex_lock would block the whole OS worker, and with it the
# thread holding the lock if it shares that worker (a deadlock).
module Rusp
  LOCK = Mutex.new

  def self.synchronize
    if LOCK.owned?
      yield
    else
      LOCK.synchronize { yield }
    end
  end

  def self.threaded?
    true
  end

  class Server
    def run
      n = @cfg.threads
      n = Native.rusp_ncpu if n <= 0
      threads = []
      n.times { |i| threads << spawn_loop(i) }
      until Rusp.stopping? || $rusp_recycled # (a lone loop that recycled its worker: Config#recycle_mb)
        sleep 0.25
        threads.each_with_index do |t, i|
          # (a loop that returned because the server is stopping is not restarted)
          next if t.alive? || $rusp_recycled || Rusp.stopping?
          Rusp.log("event loop #{i} died; starting a new one")
          threads[i] = spawn_loop(i)
        end
      end
      threads.each(&:join)
    end

    def spawn_loop(i)
      app = @app
      lfd = @lfd
      cfg = @cfg
      t = Thread.new(i) { |id| EventLoop.new(id, app, lfd, cfg).run }
      t.report_on_exception = true
      t
    end
  end
end
