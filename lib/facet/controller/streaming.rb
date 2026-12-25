# Streaming actions: ActionController::Live, server-sent events and
# send_stream, on the event loop.
#
#   class EventsController < ApplicationController
#     include ActionController::Live            # or Facet::Streaming
#
#     def ticker
#       sse = Facet::SSE.new(response.stream, event: "tick", retry: 2000)
#       10.times do |i|
#         sse.write({ n: i })                    # event: tick / data: {"n":0}
#         sleep 1                                # the loop serves others meanwhile
#       end
#     ensure
#       sse&.close
#     end
#
#     def feed                                   # broadcasts, as server-sent events
#       sse = Facet::SSE.new(response.stream)
#       sse.each_message("notifications:#{current_user.id}", heartbeat: 15) do |payload|
#         sse.write(payload, event: "notification")
#       end
#     end
#
#     def export                                 # Rails 7.1's send_stream
#       send_stream(filename: "notes.csv") do |stream|
#         stream.write "id,title\n"
#         Note.find_each { |n| stream.write "#{n.id},#{n.title}\n" }
#       end
#     end
#   end
#
# Rails runs a Live action on a thread of its own; Facet runs it on a fiber
# of the event loop that took the request. `response.stream.write` buffers;
# the first write (or wait) commits the head (status, headers, cookies:
# set them before), and from then on the loop writes the body as chunks.
# The fiber gives the loop back its turn when its buffer holds 64 KB that
# the socket has not taken yet (backpressure), when it sleeps, and when it
# waits for a broadcast; meanwhile the loop serves its other connections.
# When the client goes away, the action's pending write, sleep or receive
# raises Facet::ClientDisconnected (ensure blocks run), as Rails' does.
#
# Only apps whose code names Facet::Streaming, ActionController::Live,
# Facet::SSE or send_stream compile this file.
module Facet
  # ActionController::Live::ClientDisconnected
  class ClientDisconnected < Error; end

  LIVE_SUBS = {} # stream name -> the live streams subscribed to it (this process)

  class LiveStream < BodyStream
    HIGH_WATER = 64 * 1024
    MODE_RUN = 0
    MODE_SLEEP = 1
    MODE_RECEIVE = 2
    MAX_INBOX = 1000

    attr_accessor :fiber #: Fiber?
    attr_reader :finished #: bool
    attr_reader :committed #: bool
    attr_reader :error #: StandardError?

    #: (Facet::Controller) -> void
    def initialize(controller)
      super()
      @ctl = controller
      @buf = +""
      @fiber = nil
      @finished = false
      @committed = false
      @closed = false
      @gone = false
      @mode = MODE_RUN
      @wake = 0
      @error = nil
      @inbox = [""]
      @inbox.pop
      @subs = [""]
      @subs.pop
      @owner = nil
      @sse = false
      @db_state = [""]
      @db_state.pop
    end

    # ---- the action's side (runs in the fiber) -----------------------------------

    #: (untyped) -> void
    def write(s)
      raise ClientDisconnected, "client disconnected" if @gone
      raise IOError, "closed stream" if @closed
      commit unless @committed
      bytes = s.to_s
      return if bytes.empty?
      @buf << BodyStream.wire(bytes)
      park(MODE_RUN, 0) if @buf.bytesize >= HIGH_WATER
    end

    def <<(s)
      write(s)
      self
    end

    # No more writes; the body ends when the action returns.
    def close
      @closed = true
    end

    def closed?
      @closed
    end

    # Gives the loop back its turn for `seconds` (Facet::Streaming#sleep).
    def sleep(seconds)
      park(MODE_SLEEP, Native.facet_now_ms + (seconds.to_f * 1000).to_i)
      seconds
    end

    # Broadcasts to these streams (Facet.broadcast, Turbo stream
    # broadcasts, Action Cable's) are queued for `receive`.
    def subscribe(*names)
      names.each do |n|
        s = n.to_s
        next if @subs.include?(s)
        @subs << s
        Facet.synchronize do
          list = LIVE_SUBS[s]
          if list.nil?
            list = [self]
            LIVE_SUBS[s] = list
          else
            list << self
          end
        end
      end
      nil
    end

    def unsubscribe(*names)
      names.each do |n|
        s = n.to_s
        @subs.delete(s)
        Facet.synchronize do
          list = LIVE_SUBS[s]
          if list
            list.delete(self)
            LIVE_SUBS.delete(s) if list.empty?
          end
        end
      end
      nil
    end

    # The next broadcast payload (JSON text), waiting for one; nil when
    # `timeout` seconds pass first.
    #: (?timeout: untyped) -> String?
    def receive(timeout: nil)
      wake = timeout.nil? ? 0 : Native.facet_now_ms + (timeout.to_f * 1000).to_i
      while inbox_empty?
        park(MODE_RECEIVE, wake)
        break if wake > 0 && Native.facet_now_ms >= wake
      end
      Facet.synchronize { @inbox.empty? ? nil : @inbox.shift }
    end

    #: () -> bool
    def inbox_empty?
      Facet.synchronize { @inbox.empty? }
    end

    # The head goes out with what the response holds now: status, headers,
    # the session and flash cookies.
    def commit
      return if @committed
      @committed = true
      r = @ctl.response
      h = r.headers
      ct = h["Content-Type"]
      if ct # Rails' `response.headers["Content-Type"] = ...`
        r.content_type = ct
        h.delete("Content-Type")
      end
      r.content_type = "text/event-stream" if @sse
      h["Cache-Control"] = "no-cache" unless h.key?("Cache-Control")
      h["X-Accel-Buffering"] = "no" if @sse # nginx: pass events through at once
      h.delete("Content-Length")
      @ctl.facet_live_committed
    end

    # Facet::SSE.new: the head says text/event-stream.
    def sse!
      @sse = true
    end

    #: (Integer, Integer) -> void
    def park(mode, wake)
      commit unless @committed
      @mode = mode
      @wake = wake
      Fiber.yield(0)
      @mode = MODE_RUN
      raise ClientDisconnected, "client disconnected" if @gone
    end

    # ---- the loop's side -------------------------------------------------------------

    # Runs the action's fiber until it parks or ends, in its own database
    # routing: connected_to's role, shard and prevent_writes are per
    # process, and the loop serves other requests while the fiber is
    # parked -- without this a parked tenant's shard answered the next
    # tenant's request, and theirs ran the stream's queries.
    #: (Fiber) -> void
    def resume_fiber(f)
      outer = Facet.db_route_state
      Facet.db_route_restore(@db_state) unless @db_state.empty?
      begin
        f.resume
      ensure
        @db_state = Facet.db_route_state
        Facet.db_route_restore(outer)
      end
    end

    def adopt(owner)
      @owner = owner
    end

    #: (Integer) -> bool
    def ready?(now)
      return true if @finished
      if @mode == MODE_SLEEP
        now >= @wake
      elsif @mode == MODE_RECEIVE
        !inbox_empty? || (@wake > 0 && now >= @wake)
      else
        true
      end
    end

    #: (String) -> void
    def pump(out)
      f = @fiber
      # What is buffered goes first; the action runs on only once it has.
      resume_fiber(f) if f && !@finished && @buf.empty?
      unless @buf.empty?
        if @raw
          out << @buf
        else
          out << @buf.bytesize.to_s(16) << "\r\n" << @buf << "\r\n"
        end
        @buf = +""
      end
      return unless @finished
      @done = true
      out << "0\r\n\r\n" unless @raw || @failed
      release
    end

    def abort
      @gone = true
      f = @fiber
      if f && !@finished
        begin
          resume_fiber(f) # the action's pending wait raises ClientDisconnected
        rescue => e
          Facet.log_error(e, "streaming action after disconnect")
        end
      end
      @done = true
      release
    end

    # A broadcast to a stream this one subscribed to.
    #: (String) -> void
    def deliver(payload)
      Facet.synchronize do
        @inbox.shift if @inbox.size >= MAX_INBOX # a reader that fell far behind loses the oldest
        @inbox << payload
      end
      o = @owner
      c = @conn
      # Woken now when on the broadcasting loop; another loop's tick finds it.
      o.cork(c) if o && c && @mode == MODE_RECEIVE && o.equal?($facet_loop)
    end

    # The fiber's body ended (normally, or with an error the action did not
    # rescue).
    def finish
      @finished = true
      @mode = MODE_RUN
    end

    #: (StandardError) -> void
    def fail(e)
      if @committed
        # The head is out: the error cannot become a 500 any more. The
        # body is cut short (no last chunk), which clients see as an error.
        Facet.log_error(e, "streaming action")
        @failed = true
      else
        @error = e
      end
    end

    def release
      return if @subs.empty?
      unsubscribe(*@subs.dup)
    end
  end

  module Streaming
    # Runs the action on a fiber: it either finishes without streaming
    # (an ordinary response: a redirect, a render, a before_action that
    # halted) or commits the head and hands the rest to the event loop.
    #: (Facet::Request, Hash[String, String], Facet::Route) -> Facet::Response
    def facet_process(request, route_params, route)
      st = LiveStream.new(self)
      @facet_live = st
      me = self
      f = Fiber.new do
        begin
          me.facet_process_core(request, route_params, route)
        rescue ClientDisconnected
          nil
        rescue => e
          st.fail(e)
        end
        st.finish
        0
      end
      st.fiber = f
      st.resume_fiber(f)
      err = st.error
      raise err if err
      r = @response
      if st.finished && !st.committed
        r.stream = nil
        return r
      end
      st.commit # it waited before writing anything: the head goes now
      r.stream = st
      r
    end

    # `response.stream` is the live stream.
    def response
      r = @response
      r.stream = @facet_live if r.stream.nil? && !@facet_live.nil?
      r
    end

    # sleep in a live action waits on the event loop, not the thread.
    def sleep(seconds)
      st = @facet_live
      return st.sleep(seconds) if st
      Kernel.sleep(seconds)
    end

    # send_stream(filename: "report.csv") { |stream| stream.write ... }
    def send_stream(filename:, disposition: "attachment", type: nil)
      r = response
      fname = filename.to_s
      r.content_type = type.nil? ? Facet.mime_type(fname) : Facet.content_type_for(type.to_s)
      r.headers["Content-Disposition"] = Facet.content_disposition(disposition.to_s, fname)
      st = @facet_live
      if st
        yield st
        st.close
      end
      nil
    end
  end

  # Server-sent events over a live stream (ActionController::Live::SSE):
  #   sse = Facet::SSE.new(response.stream, event: "update", retry: 3000)
  #   sse.write({ id: 1 })                         # data: {"id":1}
  #   sse.write("plain text", event: "note", id: 7)
  class SSE
    def initialize(stream, **options)
      @stream = stream
      @event = SSE.field(options[:event])
      @id = SSE.field(options[:id])
      @retry = options[:retry].to_i
      stream.sse!
    end

    def write(object, **options)
      data = object.is_a?(String) ? object : JSON.generate(object)
      s = +""
      r = options[:retry].nil? ? @retry : options[:retry].to_i
      if r > 0
        s << "retry: " << r.to_s << "\n"
        @retry = 0 # said once is enough
      end
      ev = options[:event].nil? ? @event : SSE.field(options[:event])
      s << "event: " << ev << "\n" unless ev.empty?
      id = options[:id].nil? ? @id : SSE.field(options[:id])
      s << "id: " << id << "\n" unless id.empty?
      data.split("\n", -1).each { |line| s << "data: " << line.delete("\r") << "\n" }
      s << "data: \n" if data.empty?
      s << "\n"
      @stream.write(s)
    end

    # A comment line: ignored by EventSource, keeps proxies from timing out.
    def comment(text = "")
      @stream.write(": " + SSE.field(text) + "\n\n")
    end

    def close
      @stream.close
    end

    # Writes each broadcast to `names` (subscribing to them) until the
    # client leaves; a comment every `heartbeat` seconds of silence.
    def each_message(*names, heartbeat: 15)
      st = @stream
      st.subscribe(*names)
      while true
        m = st.receive(timeout: heartbeat)
        if m.nil?
          comment("heartbeat")
        else
          yield m
        end
      end
    end

    # A field value on one line (an event name or id with a newline in it
    # would start another field: injection).
    def self.field(v)
      v.nil? ? "" : v.to_s.delete("\r\n")
    end
  end

  # Broadcasts reach the streams subscribed to them (see EventLoop#cable_deliver).
  #: (String, String) -> void
  def self.live_deliver(stream, payload)
    list = Facet.synchronize { LIVE_SUBS[stream] }
    return if list.nil?
    list.dup.each { |st| st.deliver(payload) }
  end
  $facet_live = true

  class Controller
    # The head of a live response went out: no implicit render after the
    # action, and a render now is a double render.
    def facet_live_committed
      @performed = true
    end
  end
end

module ActionController
  Live = Facet::Streaming
end
