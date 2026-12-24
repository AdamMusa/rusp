module Facet
  # A response body produced while the response is being written, instead
  # of a String made beforehand: a large file read from disk piece by piece
  # (FileStream, below), or the output of a streaming action
  # (Facet::Streaming, lib/facet/controller/streaming.rb: ActionController::Live,
  # server-sent events, send_stream).
  #
  # The event loop owns the connection. It writes the head, then asks the
  # stream for more (`pump`) whenever the socket has taken everything so
  # far and the stream is `ready?`, so a slow client holds back the
  # producer (backpressure) and a stream that waits (a sleep, a broadcast)
  # holds no CPU: the loop serves its other connections meanwhile. A
  # response without a stream never meets any of this (Response#stream is
  # nil; the loop tests it once).
  class BodyStream
    # Bytes in the body, or -1 when unknown: then the body goes out with
    # Transfer-Encoding: chunked (or, to an HTTP/1.0 client, delimited by
    # closing the connection).
    attr_accessor :length #: Integer
    attr_accessor :keep #: bool
    attr_accessor :done #: bool
    attr_accessor :failed #: bool
    # HTTP/1.0 or HEAD: no chunk framing.
    attr_accessor :raw #: bool
    # The event loop is in the middle of pumping it (no re-entry).
    attr_accessor :busy #: bool
    attr_accessor :conn #: Facet::Connection?

    def initialize
      @length = -1
      @keep = true
      @done = false
      @failed = false
      @raw = false
      @busy = false
      @conn = nil
    end

    # Can it make progress now (ms clock)? A stream that waits for a time
    # or a message answers false; the loop's tick asks again.
    #: (Integer) -> bool
    def ready?(now)
      true
    end

    # Appends the next bytes, in wire form, to `out`; sets `done` (and
    # writes the last-chunk marker of a chunked body) when there are no more.
    #: (String) -> void
    def pump(out)
      @done = true
    end

    # The client went away, or the request was a HEAD: stop producing and
    # let go of what the stream holds.
    def abort
      @done = true
    end

    # Registered with the event loop (a Facet::EventLoop) that writes it.
    def adopt(owner)
      nil
    end

    # The action's side of a live stream (Facet::LiveStream, in
    # facet/controller/streaming, answers these): `response.stream.write` and friends.
    def write(s)
      raise Error, "not a live stream (include ActionController::Live)"
    end

    def <<(s)
      write(s)
      self
    end

    def close
      nil
    end

    def closed?
      @done
    end

    def sleep(seconds)
      write("")
    end

    def subscribe(*names)
      write("")
    end

    def unsubscribe(*names)
      nil
    end

    #: (?timeout: untyped) -> String?
    def receive(timeout: nil)
      write("")
      nil
    end

    def sse!
      nil
    end

    # A binary String joins the (UTF-8) output buffer as UTF-8-tagged
    # bytes, as response bodies do.
    #: (String) -> String
    def self.wire(bytes)
      return bytes if bytes.encoding == Encoding::UTF_8 || bytes.ascii_only?
      bytes.dup.force_encoding(Encoding::UTF_8)
    end
  end

  # send_file / Active Storage downloads larger than FileStream::INLINE
  # bytes: the (range of the) file is read CHUNK bytes at a time as the
  # socket drains, instead of into memory whole.
  class FileStream < BodyStream
    CHUNK = 256 * 1024
    INLINE = 512 * 1024

    #: (String, Integer, Integer) -> void
    def initialize(path, offset, len)
      super()
      @path = path
      @off = offset
      @left = len
      @length = len
    end

    #: (String) -> void
    def pump(out)
      n = @left < CHUNK ? @left : CHUNK
      if n > 0
        bytes = IO.binread(@path, n, @off).to_s
        if bytes.empty?
          # The file shrank under us: the promised length cannot be met,
          # so the connection is closed (the client sees a short body).
          @failed = true
          @done = true
          return
        end
        out << BodyStream.wire(bytes)
        @off += bytes.bytesize
        @left -= bytes.bytesize
      end
      @done = true if @left <= 0
    end
  end

  # Broadcasts reach streaming actions through this hook (facet/controller/streaming
  # redefines it and sets $facet_live); without streaming code, a broadcast
  # pays one global test.
  $facet_live = false

  #: (String, String) -> void
  def self.live_deliver(stream, payload)
    nil
  end
end
