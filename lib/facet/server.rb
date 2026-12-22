module Facet
  class Config
    attr_accessor :host, :port, :workers, :threads, :backlog,
                  :keepalive_timeout_ms, :header_timeout_ms, :write_timeout_ms,
                  :max_header_bytes, :max_body_bytes, :max_connections,
                  :shutdown_grace_ms

    def initialize
      @host = ENV["HOST"] || "127.0.0.1"
      @port = (ENV["PORT"] || "3000").to_i
      # Default: one single-loop worker process per core. Each has its own
      # heap and GC, and a crash takes down one core's connections, not all.
      # FACET_WORKERS=1 FACET_THREADS=N keeps state in one shared process.
      @workers = env_i("FACET_WORKERS", -1)
      @threads = env_i("FACET_THREADS", 1)
      @backlog = 4096
      @keepalive_timeout_ms = env_i("FACET_KEEPALIVE_TIMEOUT_MS", 15_000)
      @header_timeout_ms = env_i("FACET_HEADER_TIMEOUT_MS", 10_000)
      @write_timeout_ms = env_i("FACET_WRITE_TIMEOUT_MS", 30_000)
      @max_header_bytes = env_i("FACET_MAX_HEADER_BYTES", 32 * 1024)
      @max_body_bytes = env_i("FACET_MAX_BODY_BYTES", 8 * 1024 * 1024)
      @max_connections = env_i("FACET_MAX_CONNECTIONS", 100_000)
      @shutdown_grace_ms = env_i("FACET_SHUTDOWN_GRACE_MS", 10_000)
    end

    #: (String, Integer) -> Integer
    def env_i(name, default)
      v = ENV[name]
      v.nil? || v.empty? ? default : v.to_i
    end
  end

  # One client connection's buffers and timers.
  class Connection
    attr_accessor :fd #: Integer
    attr_accessor :inbuf #: String
    attr_accessor :out #: String
    attr_accessor :out_off #: Integer
    attr_accessor :last_ms #: Integer
    attr_accessor :closing #: bool
    attr_accessor :write_wait #: bool
    attr_accessor :paused #: bool

    #: (Integer, Integer) -> void
    def initialize(fd, now)
      @fd = fd
      @inbuf = ""
      @out = +""
      @out_off = 0
      @last_ms = now
      @closing = false
      @write_wait = false
      @paused = false
    end
  end

  # One event loop per core. Each owns a kqueue/epoll instance and the
  # connections it accepted; nothing is shared between loops but the
  # listening socket and the (read-only) app, so loops never take locks.
  class EventLoop
    MAX_EVENTS = 1024
    READ_SIZE = 65536
    MAX_PENDING_OUT = 1024 * 1024

    def initialize(id, app, lfd, config)
      @id = id
      @app = app
      @lfd = lfd
      @cfg = config
      @conns = {}
      @events = IO::Buffer.new(MAX_EVENTS * 8)
      @rbuf = IO::Buffer.new(READ_SIZE)
      @parser = Parser.new(config.max_header_bytes, config.max_body_bytes)
      @pfd = -1
      @date = EventLoop.date_lines
      @date_sec = Time.now.to_i
      @next_tick = 0
      @next_sweep = 0
      @accepting = true
      @drain_deadline = 0
    end

    # Runs until shutdown. An unexpected error at loop level (outside any
    # one connection) closes this loop's connections and restarts the loop
    # in place; the process keeps serving.
    def run
      while true
        begin
          serve_forever
          break
        rescue => e
          Facet.log_error(e, "event loop #{@id} crashed; restarting it")
          close_all
          Native.facet_close(@pfd) if @pfd >= 0
          @pfd = -1
          @accepting = true
          break if Facet.stopping?
        end
      end
      close_all
    end

    #: () -> String
    def self.date_lines
      "Server: Facet\r\nDate: " + Time.now.httpdate + "\r\n"
    end

    private

    def serve_forever
      @pfd = Native.facet_poller
      raise Error, "could not create poller" if @pfd < 0
      Native.facet_watch(@pfd, @lfd, 3)
      while true
        n = Native.facet_wait(@pfd, @events, MAX_EVENTS, 100)
        now = Native.facet_now_ms
        tick(now) if now >= @next_tick
        i = 0
        while i < n
          fd = @events.get_value(:s32, i * 8)
          kind = @events.get_value(:s32, i * 8 + 4)
          if fd == @lfd
            accept_all(now) if @accepting
          else
            c = @conns[fd]
            if c
              begin
                flush(c) if (kind & 2) != 0 && c.write_wait
                readable(c, now) if (kind & 5) != 0 && @conns.key?(fd)
              rescue => e
                # Fault isolation: one connection's failure is its own.
                Facet.log_error(e, "connection #{fd}")
                close(c)
              end
            end
          end
          i += 1
        end
        return if !@accepting && (@conns.empty? || now >= @drain_deadline)
      end
    end

    def accept_all(now)
      while true
        fd = Native.facet_accept(@lfd)
        return if fd < 0
        if @conns.size >= @cfg.max_connections
          Native.facet_close(fd)
          next
        end
        @conns[fd] = Connection.new(fd, now)
        Native.facet_watch(@pfd, fd, 0)
      end
    end

    #: (Facet::Connection, Integer) -> void
    def readable(c, now)
      r = Native.facet_read(c.fd, @rbuf, READ_SIZE)
      return if r == -1
      if r <= 0
        close(c)
        return
      end
      c.last_ms = now
      chunk = @rbuf.get_string(0, r)
      data = c.inbuf.empty? ? chunk : c.inbuf + chunk
      if c.paused || c.closing
        # Output is backed up: hold the bytes (bounded) until it drains.
        if data.bytesize > @cfg.max_body_bytes + @cfg.max_header_bytes
          close(c)
        else
          c.inbuf = data
        end
        return
      end
      process(c, data)
    end

    # Parses and answers every complete request in `data` (pipelining),
    # writing all responses with a single write.
    #: (Facet::Connection, String) -> void
    def process(c, data)
      off = 0
      out = c.out
      len = data.bytesize
      draining = !@accepting
      while off < len
        req = @parser.parse(data, off)
        if req.nil?
          st = @parser.status
          break if st == 1
          error_to(out, st)
          c.closing = true
          off = len
          break
        end
        off = @parser.next_off
        response = @app.call(req)
        keep = req.keep_alive && !draining
        response.write_to(out, @date, keep, req.head?)
        unless keep
          c.closing = true
          off = len
          break
        end
        if out.bytesize >= MAX_PENDING_OUT
          c.paused = true
          break
        end
      end
      c.inbuf = off >= len ? "" : data.byteslice(off, len - off)
      flush(c)
    end

    #: (Facet::Connection) -> void
    def flush(c)
      out = c.out
      total = out.bytesize
      while c.out_off < total
        w = Native.facet_write(c.fd, out, c.out_off, total - c.out_off)
        if w == -1
          unless c.write_wait
            c.write_wait = true
            Native.facet_watch(@pfd, c.fd, 1)
          end
          return
        end
        if w < 0
          close(c)
          return
        end
        c.out_off += w
      end
      out.clear
      c.out_off = 0
      if c.write_wait
        c.write_wait = false
        Native.facet_watch(@pfd, c.fd, 2)
      end
      if c.closing
        close(c)
      elsif c.paused
        c.paused = false
        pending = c.inbuf
        process(c, pending) unless pending.empty?
      end
    end

    def error_to(out, code)
      r = Response.new
      r.status = code
      r.body = (REASONS[code] || "Error") + "\n"
      r.write_to(out, @date, false, false)
    end

    def close(c)
      return unless @conns.key?(c.fd)
      @conns.delete(c.fd)
      Native.facet_close(c.fd)
    end

    def close_all
      @conns.each_value { |c| Native.facet_close(c.fd) }
      @conns.clear
    end

    # Housekeeping, ten times a second: the Date header, idle and slow
    # clients (slowloris), stuck writers, and graceful shutdown.
    def tick(now)
      @next_tick = now + 100
      sec = Time.now.to_i
      if sec != @date_sec
        @date_sec = sec
        @date = EventLoop.date_lines
      end
      if @accepting && Facet.stopping?
        @accepting = false
        Native.facet_watch(@pfd, @lfd, 4)
        @drain_deadline = now + @cfg.shutdown_grace_ms
        doomed = []
        @conns.each_value { |c| doomed << c if c.inbuf.empty? && c.out.empty? }
        doomed.each { |c| close(c) }
      end
      return if now < @next_sweep
      @next_sweep = now + 1000
      doomed = []
      @conns.each_value do |c|
        idle = now - c.last_ms
        if c.write_wait
          doomed << c if idle > @cfg.write_timeout_ms
        elsif c.inbuf.empty?
          doomed << c if idle > @cfg.keepalive_timeout_ms || !@accepting
        else
          doomed << c if idle > @cfg.header_timeout_ms
        end
      end
      doomed.each { |c| close(c) }
    end
  end

  # A worker process: one event loop thread per core, watched by the main
  # thread, which restarts any loop thread that dies.
  class Server
    def initialize(app, lfd, config)
      @app = app
      @lfd = lfd
      @cfg = config
    end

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

    private

    def spawn_loop(i)
      app = @app
      lfd = @lfd
      cfg = @cfg
      t = Thread.new(i) { |id| EventLoop.new(id, app, lfd, cfg).run }
      t.report_on_exception = true
      t
    end
  end

  # The master process. It owns the listening socket, forks the workers
  # and restarts any that exit unexpectedly (a crash, an abort, an OOM
  # kill), with backoff so a worker that dies at boot cannot spin.
  class Supervisor
    JOBS_IDX = 1_000
    def initialize(app, lfd, config)
      @app = app
      @lfd = lfd
      @cfg = config
      @children = {}
      @starts = {}
      @signalled = false
    end

    def run
      @cfg.workers.times { |i| spawn(i) }
      spawn(JOBS_IDX) if Facet.jobs_enabled?
      backoff = {}
      until @children.empty?
        if Facet.stopping? && !@signalled
          @signalled = true
          @children.each_key { |pid| signal(pid) }
        end
        pid, status = Process.wait2(-1, Process::WNOHANG)
        if pid.nil?
          sleep 0.05
          next
        end
        idx = @children.delete(pid)
        next if idx.nil?
        next if Facet.stopping?
        lived = Native.facet_now_ms - @starts[idx]
        delay = lived < 1000 ? [(backoff[idx] || 50) * 2, 5000].min : 50
        backoff[idx] = delay
        Facet.log("worker #{idx} (pid #{pid}) exited (#{describe(status)}); restarting in #{delay}ms")
        sleep(delay / 1000.0)
        spawn(idx) unless Facet.stopping?
      end
      Facet.log("all workers stopped")
    end

    private

    def spawn(idx)
      app = @app
      lfd = @lfd
      cfg = @cfg
      pid = Process.fork do
        Facet.install_signal_handlers
        if idx == JOBS_IDX
          Native.facet_close(lfd) # the job runner serves no HTTP
          Facet.run_job_runner
        else
          Server.new(app, lfd, cfg).run
        end
        exit!(0)
      end
      @children[pid] = idx
      @starts[idx] = Native.facet_now_ms
      Facet.log(idx == JOBS_IDX ? "job runner booted (pid #{pid})" : "worker #{idx} booted (pid #{pid})")
    end

    def signal(pid)
      Process.kill("TERM", pid)
    rescue StandardError
      nil
    end

    def describe(status)
      if status.signaled?
        "signal #{status.termsig}"
      else
        "status #{status.exitstatus}"
      end
    end
  end
end
