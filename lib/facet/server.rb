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
    attr_accessor :kind #: Integer
    attr_accessor :cable
    attr_accessor :corked #: bool

    KIND_HTTP = 0
    KIND_WEBSOCKET = 1
    KIND_HUB = 2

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
      @kind = 0
      @cable = nil
      @corked = false
    end
  end

  # One event loop per core. Each owns a kqueue/epoll instance and the
  # connections it accepted; nothing is shared between loops but the
  # listening socket and the (read-only) app, so loops never take locks.
  class EventLoop
    MAX_EVENTS = 1024
    READ_SIZE = 65536
    MAX_PENDING_OUT = 1024 * 1024

    # @rbs @conns: Hash[Integer, Facet::Connection]

    #: (Integer, Facet::App, Integer, Facet::Config) -> void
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
      @streams = {}
      @idents = {}
      @corked = [] # sockets with frames queued this pass (flushed once each)
      @hub = nil
      @next_ping = 0
      # The hot path finds a connection by its fd in a plain array (fds are
      # small integers); @conns, keyed the same, is for iteration and size.
      @by_fd = [Connection.new(-1, 0)]
      @by_fd.pop
      # Sharing one listener with other loops or processes, accept one
      # connection per wake-up, so they spread over the loops as they
      # arrive (the kernel wakes every loop); alone, take the whole burst.
      @accept_batch = config.workers > 1 || config.threads > 1 ? 1 : 64
      $facet_loop = self if id == 0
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
          close_all(true) # the hub socket pair survives: it cannot be reopened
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
      hub_fd = $facet_hub_fd
      if @id == 0 && hub_fd && hub_fd >= 0
        h = @hub
        if h.nil?
          h = Connection.new(hub_fd, Native.facet_now_ms)
          h.kind = Connection::KIND_HUB
          track(h)
          @hub = h
        end
        h.write_wait = false # a restarted loop has a new poller
        Native.facet_watch(@pfd, hub_fd, 0)
      end
      while true
        n = Native.facet_wait(@pfd, @events, MAX_EVENTS, 100)
        now = Native.facet_now_ms
        tick(now) if now >= @next_tick
        i = 0
        ev = @events
        bf = @by_fd
        while i < n
          # One rescue frame per wake-up, not per event: an error closes the
          # connection whose event raised it, and the pass goes on.
          c = nil
          fd = -1
          begin
            while i < n
              fd = ev.get_value(:s32, i * 8)
              kind = ev.get_value(:s32, i * 8 + 4)
              c = nil
              if fd == @lfd
                accept_all(now) if @accepting
              elsif fd >= 0 && fd < bf.size
                c = bf[fd]
                if c
                  flush(c) if (kind & 2) != 0 && c.write_wait
                  readable(c, now) if (kind & 5) != 0 && bf[fd].equal?(c)
                end
              end
              i += 1
            end
          rescue => e
            # Fault isolation: one connection's failure is its own.
            Facet.log_error(e, "connection #{fd}")
            close(c) if c
            i += 1
          end
        end
        uncork unless @corked.empty?
        return if !@accepting && (@conns.size <= (@hub ? 1 : 0) || now >= @drain_deadline)
      end
    end

    #: (Integer) -> void
    def accept_all(now)
      left = @accept_batch
      while left > 0
        fd = Native.facet_accept(@lfd)
        return if fd < 0
        left -= 1
        if @conns.size >= @cfg.max_connections
          Native.facet_close(fd)
          next
        end
        track(Connection.new(fd, now))
        Native.facet_watch(@pfd, fd, 0)
      end
    end

    #: (Facet::Connection) -> void
    def track(c)
      fd = c.fd
      bf = @by_fd
      bf << nil while bf.size <= fd
      bf[fd] = c
      @conns[fd] = c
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
      if c.kind == Connection::KIND_WEBSOCKET
        ws_process(c, data)
        return
      elsif c.kind == Connection::KIND_HUB
        hub_process(c, data)
        return
      end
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
        req.fd = c.fd
        if @app.cable_enabled && @app.cable_path?(req.path)
          if upgrade(c, req, out)
            rest = off < len ? data.byteslice(off, len - off) : ""
            c.inbuf = ""
            flush(c)
            ws_process(c, rest) if !rest.empty? && live?(c)
            return
          end
          error_to(out, 400)
          c.closing = true
          off = len
          break
        end
        response = @app.call(req)
        keep = req.keep_alive && !draining
        # The output buffer is UTF-8 text; pipelined responses share it. A
        # binary body (a file) is appended as UTF-8-tagged bytes, so it
        # never meets another response's non-ASCII text with a different
        # encoding. (`encoding == BINARY` is a flag test; comparing two
        # Encoding objects went through boxed equality.)
        body = response.body
        if body.encoding == Encoding::BINARY && !body.ascii_only?
          response.body = body.dup.force_encoding(Encoding::UTF_8)
        end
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
      fd = c.fd
      while c.out_off < total
        # Every argument a plain local: then Spinel hands C the String's
        # own bytes. With an expression among them it passed a copy of the
        # whole output buffer, made for every write.
        off = c.out_off
        len = total - off
        w = Native.facet_write(fd, out, off, len)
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
      if total > 65_536
        c.out = +"" # let a burst-sized buffer go back to the heap
      else
        out.clear
      end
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

    # Is `c` still one of this loop's open connections? (Its fd may have
    # been closed and reused by a newer connection.)
    #: (Facet::Connection) -> bool
    def live?(c)
      fd = c.fd
      fd >= 0 && fd < @by_fd.size && @by_fd[fd].equal?(c)
    end

    def close(c)
      return unless live?(c)
      @conns.delete(c.fd)
      @by_fd[c.fd] = nil
      Native.facet_close(c.fd)
      cable_disconnected(c) if c.kind == Connection::KIND_WEBSOCKET
      @hub = nil if c.kind == Connection::KIND_HUB
    end

    def close_all(keep_hub = false)
      hub = @hub
      @conns.each_value { |c| Native.facet_close(c.fd) unless keep_hub && c.kind == Connection::KIND_HUB }
      @conns.clear
      @by_fd.clear
      if keep_hub && hub
        track(hub)
      else
        @hub = nil
      end
    end

    # Housekeeping, ten times a second: the Date header, idle and slow
    # clients (slowloris), stuck writers, and graceful shutdown.
    def tick(now)
      @next_tick = now + 100
      Telemetry.tick(now) if $facet_telemetry # telemetry hook: process stats, heartbeat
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
        @conns.each_value do |c|
          if c.kind == Connection::KIND_WEBSOCKET
            # Tell Action Cable clients to reconnect (to the next process).
            c.out << WS.frame(1, "{\"type\":\"disconnect\",\"reason\":\"server_restart\",\"reconnect\":true}")
            c.out << WS.frame(8, "\x03\xE9")
            c.closing = true
            flush(c)
          elsif c.kind == Connection::KIND_HTTP && c.inbuf.empty? && c.out.empty?
            doomed << c
          end
        end
        doomed.each { |c| close(c) }
      end
      if now >= @next_ping
        # Action Cable's heartbeat: lets clients notice dead connections.
        @next_ping = now + 3000
        ping = WS.frame(1, "{\"type\":\"ping\",\"message\":#{Time.now.to_i}}")
        socks = []
        @conns.each_value { |c| socks << c if c.kind == Connection::KIND_WEBSOCKET }
        socks.each do |c|
          c.out << ping
          flush(c)
        end
      end
      return if now < @next_sweep
      @next_sweep = now + 1000
      doomed = []
      @conns.each_value do |c|
        idle = now - c.last_ms
        next if c.kind == Connection::KIND_HUB
        if c.kind == Connection::KIND_WEBSOCKET
          # Slow consumers: a socket that has not drained for the write
          # timeout, or whose queue passed 8 MB, is cut loose.
          doomed << c if (c.write_wait && idle > @cfg.write_timeout_ms) || c.out.bytesize > 8 * 1024 * 1024
          next
        end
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

    # ---- WebSockets ----------------------------------------------------------------

    public

    def cable_subscribe(stream, channel)
      list = @streams[stream]
      if list.nil?
        list = []
        @streams[stream] = list
      end
      list << channel
      Telemetry.cable(5, stream) if $facet_telemetry # telemetry hook: subscribers per stream
    end

    def cable_unsubscribe(stream, channel)
      list = @streams[stream]
      return if list.nil?
      Telemetry.cable(6, stream) if $facet_telemetry # telemetry hook
      list.delete(channel)
      @streams.delete(stream) if list.empty?
    end

    def cable_transmit(conn, ident_json, payload)
      c = @conns[conn.fd]
      return if c.nil?
      cork(c)
      c.out << WS.message_frame(ident_json, payload)
    end

    # Corking, as uWebSockets does: frames for a socket accumulate during
    # one pass of the event loop and leave in one write at its end, so a
    # burst of broadcasts costs one syscall per socket, not one per message.
    def cork(c)
      return if c.corked
      c.corked = true
      @corked << c
    end

    def uncork
      list = @corked
      @corked = []
      list.each do |c|
        c.corked = false
        flush(c) if @conns.key?(c.fd) && !c.write_wait
      end
    end

    # Fans one broadcast out to this loop's subscribers: the frame is built
    # once per distinct subscription identifier, and each socket gets one
    # write for the whole batch.
    def cable_deliver(stream, payload)
      list = @streams[stream]
      return if list.nil?
      frames = {}
      last_ident = nil
      last_frame = ""
      list.each do |ch|
        c = @conns[ch.connection.fd]
        next if c.nil? || c.kind != Connection::KIND_WEBSOCKET
        id = ch.identifier
        # Identifiers are interned at subscribe time, so subscribers that
        # share one compare by identity: no hashing on the common path.
        if id.equal?(last_ident)
          f = last_frame
        else
          f = frames[id]
          if f.nil?
            f = WS.message_frame(ch.ident_json, payload)
            frames[id] = f
          end
          last_ident = id
          last_frame = f
        end
        cork(c)
        c.out << f
      end
    end

    def hub_publish(stream, payload)
      h = @hub
      return if h.nil?
      cork(h)
      h.out << Hub.record(stream, payload)
    end

    private

    def hub_process(c, data)
      used = Hub.each_record(data) { |stream, payload, _raw| cable_deliver(stream, payload) }
      c.inbuf = used >= data.bytesize ? "" : data.byteslice(used, data.bytesize - used)
    end

    # The HTTP/1.1 -> WebSocket handshake (RFC 6455 4.2), then the
    # connection's own `connect` (authentication) runs.
    def upgrade(c, req, out)
      h = req.headers
      key = h["sec-websocket-key"]
      return false unless req.get? && key && h["upgrade"].to_s.downcase == "websocket" &&
                          h["connection"].to_s.downcase.include?("upgrade") && h["sec-websocket-version"] == "13"
      proto = h["sec-websocket-protocol"].to_s.include?("actioncable-v1-json") ? "Sec-WebSocket-Protocol: actioncable-v1-json\r\n" : ""
      # From here the buffer carries binary frames; responses pipelined
      # before the upgrade may hold UTF-8 text, so make it plain bytes.
      out.force_encoding(Encoding::BINARY)
      out << "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: " <<
             WS.accept_key(key) << "\r\n" << proto << "\r\n"
      conn = @app.build_cable_connection
      conn.facet_setup(c.fd, req)
      c.kind = Connection::KIND_WEBSOCKET
      c.cable = conn
      Telemetry.cable(1, req.path) if $facet_telemetry # telemetry hook
      begin
        conn.connect
        out << WS.frame(1, "{\"type\":\"welcome\"}")
      rescue UnauthorizedConnection
        out << WS.frame(1, "{\"type\":\"disconnect\",\"reason\":\"unauthorized\",\"reconnect\":false}")
        out << WS.frame(8, "\x03\xE8")
        c.closing = true
      end
      true
    end

    # Client frames (always masked). Handles fragmentation, ping/pong,
    # close, and the 1 MiB message cap; text messages go to the channels.
    def ws_process(c, data)
      conn = c.cable
      off = 0
      len = data.bytesize
      while len - off >= 2 && !c.closing
        b0 = data.getbyte(off)
        b1 = data.getbyte(off + 1)
        fin = (b0 & 0x80) != 0
        op = b0 & 0x0f
        if (b1 & 0x80) == 0
          ws_fail(c, 1002) # clients must mask
          return
        end
        plen = b1 & 0x7f
        hdr = 2
        if plen == 126
          break if len - off < 4
          plen = (data.getbyte(off + 2) << 8) | data.getbyte(off + 3)
          hdr = 4
        elsif plen == 127
          break if len - off < 10
          plen = 0
          k = 2
          while k < 10
            plen = (plen << 8) | data.getbyte(off + k)
            break if plen > WS_MAX_MESSAGE # too big anyway; shifting on would overflow
            k += 1
          end
          hdr = 10
        end
        if plen > WS_MAX_MESSAGE
          ws_fail(c, 1009)
          return
        end
        need = hdr + 4 + plen
        break if len - off < need
        m = off + hdr
        payload = data.byteslice(m + 4, plen)
        i = 0
        while i < plen
          payload.setbyte(i, payload.getbyte(i) ^ data.getbyte(m + (i & 3)))
          i += 1
        end
        off += need
        if op == 0x8
          c.out << WS.frame(8, payload.bytesize >= 2 ? payload.byteslice(0, 2) : "")
          c.closing = true
        elsif op == 0x9
          c.out << WS.frame(0xA, payload)
        elsif op == 0xA
          nil
        elsif op == 0x1 || op == 0x2
          if fin
            cable_message(c, payload)
          else
            conn.frag = payload
            conn.frag_op = op
          end
        elsif op == 0x0
          conn.frag << payload
          if conn.frag.bytesize > WS_MAX_MESSAGE
            ws_fail(c, 1009)
            return
          end
          if fin
            whole = conn.frag
            conn.frag = +""
            cable_message(c, whole)
          end
        else
          ws_fail(c, 1002)
          return
        end
      end
      c.inbuf = off >= len ? "" : data.byteslice(off, len - off)
      flush(c) if @conns.key?(c.fd)
    end

    def ws_fail(c, code)
      c.out << WS.frame(8, ((code >> 8) & 255).chr + (code & 255).chr)
      c.closing = true
      flush(c)
    end

    # The Action Cable command protocol: subscribe / unsubscribe / message.
    def cable_message(c, text)
      text.force_encoding(Encoding::UTF_8)
      unless text.valid_encoding?
        ws_fail(c, 1007) # RFC 6455 8.1: text must be UTF-8
        return
      end
      conn = c.cable
      msg = begin
        JSON.parse(text)
      rescue JSON::ParserError
        nil
      end
      return unless msg.is_a?(Hash)
      cmd = msg["command"].to_s
      ident = msg["identifier"].to_s
      if cmd == "subscribe"
        return if conn.subscriptions.key?(ident)
        idh = begin
          JSON.parse(ident)
        rescue JSON::ParserError
          nil
        end
        klass = idh.is_a?(Hash) ? Facet.channel_class(idh["channel"].to_s) : nil
        if klass.nil?
          c.out << WS.frame(1, "{\"identifier\":" + JSON.generate(ident) + ",\"type\":\"reject_subscription\"}")
          return
        end
        table = Params.table
        idh.each { |k, v| table[k.to_s] = v.is_a?(String) ? v : v.to_s }
        canon = @idents[ident]
        if canon.nil?
          @idents.clear if @idents.size >= 100_000 # bounded: only an optimization
          canon = ident
          @idents[ident] = ident
        end
        ch = klass.facet_build
        ch.facet_setup(conn, canon, Params.wrap(table), self)
        begin
          ch.subscribed
        rescue => e
          Facet.log_error(e, "#{klass.name}#subscribed")
          ch.reject
        end
        if ch.rejected?
          ch.stop_all_streams
          c.out << WS.frame(1, "{\"identifier\":" + JSON.generate(ident) + ",\"type\":\"reject_subscription\"}")
        else
          conn.subscriptions[ident] = ch
          Telemetry.cable(3, klass.name.to_s) if $facet_telemetry # telemetry hook
          c.out << WS.frame(1, "{\"identifier\":" + JSON.generate(ident) + ",\"type\":\"confirm_subscription\"}")
        end
      elsif cmd == "unsubscribe"
        ch = conn.subscriptions.delete(ident)
        if ch
          Telemetry.cable(4, ch.class.name.to_s) if $facet_telemetry # telemetry hook
          ch.stop_all_streams
          begin
            ch.unsubscribed
          rescue => e
            Facet.log_error(e, "#{ch.class.name}#unsubscribed")
          end
        end
      elsif cmd == "message"
        ch = conn.subscriptions[ident]
        return if ch.nil?
        data = begin
          JSON.parse(msg["data"].to_s)
        rescue JSON::ParserError
          nil
        end
        return unless data.is_a?(Hash)
        Telemetry.message_start(ch, data) if $facet_telemetry # telemetry hook: message trace
        begin
          ch.facet_perform(data)
        rescue => e
          Facet.log_error(e, "#{ch.class.name}##{data["action"]}")
        end
        Telemetry.message_stop(ch, data) if $facet_telemetry # telemetry hook
      end
    end

    def cable_disconnected(c)
      conn = c.cable
      return if conn.nil?
      Telemetry.cable(2, "") if $facet_telemetry # telemetry hook
      conn.subscriptions.each_value do |ch|
        Telemetry.cable(4, ch.class.name.to_s) if $facet_telemetry # telemetry hook
        ch.stop_all_streams
        begin
          ch.unsubscribed
        rescue => e
          Facet.log_error(e, "#{ch.class.name}#unsubscribed")
        end
      end
      conn.subscriptions.clear
      begin
        conn.disconnect
      rescue => e
        Facet.log_error(e, "cable disconnect")
      end
    end
  end

  # A worker process: one event loop thread per core, watched by the main
  # thread, which restarts any loop thread that dies.
  class Server
    #: (Facet::App, Integer, Facet::Config) -> void
    def initialize(app, lfd, config)
      @app = app
      @lfd = lfd
      @cfg = config
    end

    # One event loop, on this process's only thread. Programs that never
    # touch Thread link Spinel's single-threaded runtime, which skips the
    # thread-local bookkeeping the threaded one does on every call frame.
    # `require "facet/threads"` swaps in a multi-loop version of this method.
    def run
      if @cfg.threads > 1
        Facet.log("FACET_THREADS=#{@cfg.threads} needs `require \"facet/threads\"`; running one loop per worker")
      end
      EventLoop.new(0, @app, @lfd, @cfg).run
    end
  end

  # The master process. It owns the listening socket, forks the workers
  # and restarts any that exit unexpectedly (a crash, an abort, an OOM
  # kill), with backoff so a worker that dies at boot cannot spin.
  #
  # It is also the broadcast hub: every child is connected to it by a
  # socket pair, and a broadcast record from one child is relayed to all
  # the others, so WebSocket subscribers on any worker receive it.
  class Supervisor
    JOBS_IDX = 1_000
    HUB_MAX_BACKLOG = 64 * 1024 * 1024

    def initialize(app, lfd, config)
      @app = app
      @lfd = lfd
      @cfg = config
      @children = {}
      @starts = {}
      @signalled = false
      @hub_by_idx = {}
      @hub_conns = {}
      @pfd = -1
      @events = IO::Buffer.new(64 * 8)
      @rbuf = IO::Buffer.new(65536)
      @pair = IO::Buffer.new(8)
    end

    def run
      @pfd = Native.facet_poller
      @cfg.workers.times { |i| spawn(i) }
      spawn(JOBS_IDX) if Facet.jobs_enabled?
      retire_previous_generation
      backoff = {}
      until @children.empty?
        reexec if Facet.reload_requested? && !Facet.stopping?
        if Facet.stopping? && !@signalled
          @signalled = true
          @children.each_key { |pid| signal(pid) }
        end
        relay(Native.facet_wait(@pfd, @events, 64, 50))
        while true
          pid, status = begin
            Process.wait2(-1, Process::WNOHANG)
          rescue Errno::ECHILD
            @children.clear # nothing left to reap
            [nil, nil]
          end
          break if pid.nil?
          idx = @children.delete(pid)
          next if idx.nil?
          drop_hub(idx)
          next if Facet.stopping?
          lived = Native.facet_now_ms - @starts[idx]
          delay = lived < 1000 ? [(backoff[idx] || 50) * 2, 5000].min : 50
          backoff[idx] = delay
          what = idx == JOBS_IDX ? "job runner" : "worker #{idx}"
          Facet.log("#{what} (pid #{pid}) exited (#{describe(status)}); restarting in #{delay}ms")
          sleep(delay / 1000.0)
          spawn(idx) unless Facet.stopping?
        end
      end
      Facet.log("all workers stopped")
    end

    private

    # Zero-downtime reload (SIGHUP): replace this process's program with
    # the binary now at $0 (deploy by moving the new build into place
    # first), keeping the PID and the listening socket. The new program
    # boots, forks fresh workers on the inherited socket, then asks the
    # old generation to drain (SIGTERM: finish in-flight requests, exit).
    # Connections keep being accepted throughout. A binary that does not
    # boot (`--check`) is not exec'd; the old one keeps serving.
    def reexec
      Facet.reload_done
      bin = $0
      unless system(bin, "--check")
        Facet.log("SIGHUP: #{bin} --check failed; not reloading (still serving the running version)")
        return
      end
      pids = @children.keys.map(&:to_s).join(",")
      ENV["FACET_LISTEN_FD"] = @lfd.to_s
      ENV["FACET_OLD_PIDS"] = pids
      Facet.log("SIGHUP: reloading #{bin}; the current processes (#{pids}) drain once the new ones run")
      $stderr.flush
      begin
        exec([bin, bin], *ARGV)
      rescue SystemCallError => e
        ENV.delete("FACET_LISTEN_FD")
        ENV.delete("FACET_OLD_PIDS")
        Facet.log("SIGHUP: exec failed (#{e.message}); still serving")
      end
    end

    # After a reload: the processes the previous program started are our
    # children still (same PID); they drain and are reaped like any other.
    def retire_previous_generation
      old = ENV["FACET_OLD_PIDS"].to_s
      return if old.empty?
      ENV.delete("FACET_OLD_PIDS")
      sleep 0.2 # the new workers are polling the socket by now
      old.split(",").each do |p|
        pid = p.to_i
        signal(pid) if pid > 0
      end
      Facet.log("reloaded; asked #{old.split(",").size} previous process(es) to drain")
    end

    def spawn(idx)
      app = @app
      lfd = @lfd
      cfg = @cfg
      Facet.before_fork
      Native.facet_socketpair(@pair)
      mine = @pair.get_value(:s32, 0)
      theirs = @pair.get_value(:s32, 4)
      others = @hub_conns.keys
      pid = Process.fork do
        Native.facet_close(mine)
        others.each { |fd| Native.facet_close(fd) }
        $facet_hub_fd = theirs
        Telemetry.forked(idx) if $facet_telemetry # telemetry hook: this child's shared-memory slot
        Facet.install_signal_handlers
        if idx == JOBS_IDX
          Native.facet_close(lfd) # the job runner serves no HTTP
          Facet.run_job_runner
        else
          Server.new(app, lfd, cfg).run
        end
        exit!(0)
      end
      Native.facet_close(theirs)
      hc = Connection.new(mine, Native.facet_now_ms)
      hc.kind = Connection::KIND_HUB
      @hub_conns[mine] = hc
      @hub_by_idx[idx] = mine
      Native.facet_watch(@pfd, mine, 0)
      @children[pid] = idx
      @starts[idx] = Native.facet_now_ms
      Facet.log(idx == JOBS_IDX ? "job runner booted (pid #{pid})" : "worker #{idx} booted (pid #{pid})")
    end

    def drop_hub(idx)
      fd = @hub_by_idx.delete(idx)
      return if fd.nil?
      @hub_conns.delete(fd)
      Native.facet_close(fd)
    end

    def relay(n)
      i = 0
      while i < n
        fd = @events.get_value(:s32, i * 8)
        kind = @events.get_value(:s32, i * 8 + 4)
        c = @hub_conns[fd]
        if c
          hub_flush(c) if (kind & 2) != 0
          hub_read(c) if (kind & 5) != 0
        end
        i += 1
      end
    end

    def hub_read(c)
      r = Native.facet_read(c.fd, @rbuf, 65536)
      return if r == -1 || r <= 0 # a closed pair is cleaned up when its child is reaped
      chunk = @rbuf.get_string(0, r)
      data = c.inbuf.empty? ? chunk : c.inbuf + chunk
      used = Hub.each_record(data) do |_stream, _payload, raw|
        @hub_conns.each_value do |other|
          next if other.fd == c.fd
          if other.out.bytesize - other.out_off > HUB_MAX_BACKLOG
            Facet.log("broadcast hub: dropping a message for a stalled child")
            next
          end
          other.out << raw
        end
      end
      c.inbuf = used >= data.bytesize ? "" : data.byteslice(used, data.bytesize - used)
      @hub_conns.each_value { |other| hub_flush(other) unless other.out.empty? }
    end

    def hub_flush(c)
      out = c.out
      total = out.bytesize
      while c.out_off < total
        w = Native.facet_write(c.fd, out, c.out_off, total - c.out_off)
        if w < 0
          if w == -1 && !c.write_wait
            c.write_wait = true
            Native.facet_watch(@pfd, c.fd, 1)
          end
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
