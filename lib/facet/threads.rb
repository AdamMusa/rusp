# Opt-in: several event loops per worker process, on Spinel's M:N threads
# (true parallelism, no GVL). Use it when workers must share in-process
# state; otherwise the default, one single-threaded process per core, is
# faster (no thread-local bookkeeping, a private GC per core).
#
#   require "facet/threads"   # then FACET_WORKERS=1 FACET_THREADS=8
require "monitor"

module Facet
  LOCK = Monitor.new

  def self.synchronize(&block)
    LOCK.synchronize(&block)
  end

  def self.threaded?
    true
  end

  class Server
    def run
      n = @cfg.threads
      n = Native.facet_ncpu if n <= 0
      threads = []
      n.times { |i| threads << spawn_loop(i) }
      until Facet.stopping?
        sleep 0.25
        threads.each_with_index do |t, i|
          next if t.alive?
          Facet.log("event loop #{i} died; starting a new one")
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
