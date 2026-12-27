# Rusp::Cable -- WebSockets (RFC 6455) speaking the actioncable-v1-json
# subprotocol, so any frontend can use a stock client of that subprotocol
# (or ~40 lines of plain JS), whatever it is built with.
#
#   Rusp.routes { cable "/cable" }
#
#   class ChatChannel < Rusp::Channel
#     def subscribed
#       reject unless params[:room]
#       stream_from "room:#{params[:room]}"
#     end
#
#     def speak(data)                    # public methods are client actions
#       Rusp.broadcast("room:#{params[:room]}", { body: data["body"] })
#     end
#   end
#
#   Rusp.broadcast("room:1", { body: "hi" })   # from anywhere: a controller,
#                                               # a job, another worker
#
# Nothing is looked up at run time. `rusp build` reads app/channels and
# writes plain Ruby (build/channels.rb): the registry of channel classes
# (`Rusp.channels { |name| case name when "ChatChannel" then ChatChannel.new ... }`),
# each channel's `rusp_perform_action` (a `case` over its public methods)
# and the connection factory. A program compiled without `rusp build`
# spells the same three things out:
#
#   Rusp.channels do |name|
#     case name
#     when "ChatChannel" then ChatChannel.new
#     end
#   end
#   Rusp.cable_connection { ApplicationConnection.new }   # optional
#
#   class ChatChannel < Rusp::Channel
#     def rusp_perform_action(action, data)
#       case action
#       when "speak" then speak(data)
#       else super
#       end
#     end
#   end
#
# Broadcasts reach subscribers in every worker process (see Rusp::Hub).
# Optional `class ApplicationConnection < Rusp::CableConnection` with a
# `connect` method authenticates connections (cookies, session, params).
require_relative "../crypto/digest"
require_relative "../crypto/base64"
require_relative "../security/origin"

module Rusp
  WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  WS_MAX_MESSAGE = 1024 * 1024

  class UnauthorizedConnection < Error; end

  $rusp_channel_factory = nil
  $rusp_connection_factory = nil

  # The channel registry: a block answering a new channel for a class
  # name (or nil). `rusp build` writes this call; hand-written programs
  # write it themselves.
  def self.channels(&block)
    $rusp_channel_factory = block
    nil
  end

  # The connection factory (default: a plain Rusp::CableConnection).
  def self.cable_connection(&block)
    $rusp_connection_factory = block
    nil
  end

  def self.channel_build(name)
    f = $rusp_channel_factory
    return nil if f.nil?
    f.call(name)
  end

  def self.cable_connection_build
    f = $rusp_connection_factory
    return CableConnection.new if f.nil?
    f.call
  end

  # A subscription identifier, interned per event loop: subscribers that
  # share one share these strings, and a broadcast builds its frame once
  # per identifier.
  class CableIdent
    attr_reader :name    #: String
    attr_reader :quoted  #: String
    attr_reader :raw     #: String
    attr_reader :prefix  #: String
    attr_accessor :refs  #: Integer
    attr_accessor :channel #: String
    # @rbs @confirm: String

    #: (String) -> void
    def initialize(name)
      @name = name
      q = JSON.generate(name)
      @quoted = q
      # The identifier as it appears between the quotes of a client's
      # envelope (when the client escapes it the usual way).
      @raw = q.byteslice(1, q.bytesize - 2).to_s.b
      @prefix = ("{\"identifier\":" + q + ",\"message\":").b
      @refs = 0
      @channel = "" # the identifier's "channel", once a subscription parsed it
      @confirm = "".b.freeze
    end

    # The confirm_subscription frame, built once and shared by every socket
    # that subscribes with this identifier (sent with EventLoop#ws_share).
    #: () -> String
    def confirm_frame
      f = @confirm
      if f.empty?
        f = WS.frame(1, "{\"identifier\":" + @quoted + ",\"type\":\"confirm_subscription\"}").freeze
        @confirm = f
      end
      f
    end

    #: () -> Hash[String, Rusp::CableIdent]
    def self.table
      t = { "" => CableIdent.new("") }
      t.delete("")
      t
    end
  end

  # A stream's subscribers on one event loop.
  # Parallel lists: the channels (to find one when it leaves) and, for the
  # delivery loop, each one's socket and identifier -- plain objects of
  # one class each, so fanning out makes no dynamic dispatch.
  class CableStream
    attr_reader :name   #: String
    attr_reader :subs

    #: (String) -> void
    def initialize(name)
      @name = name
      @subs = [Channel.new]
      @subs.pop
      @socks = [Connection.new(-1, 0)]
      @socks.pop
      @idents = [CableIdent.new("")]
      @idents.pop
    end

    #: () -> Integer
    def size
      @socks.size
    end

    #: (Integer) -> Rusp::Connection
    def sock_at(i)
      @socks[i]
    end

    #: (Integer) -> Rusp::CableIdent
    def ident_at(i)
      @idents[i]
    end

    # A channel's first stream is about to be this one (Channel#stream_from
    # assigns it after this returns): it remembers its slot, so leaving
    # is O(1) instead of a search and three shifts of the whole list (with
    # 60,000 subscribers on one stream, everyone disconnecting at once took
    # seconds of CPU).
    #: (Rusp::Channel) -> void
    def add(ch)
      ch.rusp_pos = @subs.size if ch.rusp_first_stream.nil?
      @subs << ch
      @socks << ch.connection.rusp_sock
      @idents << ch.rusp_ident
    end

    # Swap-remove: the last subscriber takes the slot (delivery order
    # between sockets carries no meaning).
    #: (Rusp::Channel) -> void
    def remove(ch)
      subs = @subs
      i = -1
      if ch.rusp_first_stream.equal?(self)
        pos = ch.rusp_pos
        i = pos if pos >= 0 && pos < subs.size && subs[pos].equal?(ch)
      end
      if i < 0
        j = subs.index(ch) # a channel's second and later streams (rare)
        return if j.nil?
        i = j
      end
      last = subs.size - 1
      if i != last
        m = subs[last]
        subs[i] = m
        @socks[i] = @socks[last]
        @idents[i] = @idents[last]
        m.rusp_pos = i if m.rusp_first_stream.equal?(self)
      end
      subs.pop
      @socks.pop
      @idents.pop
    end

    #: () -> Hash[String, Rusp::CableStream]
    def self.table
      t = { "" => CableStream.new("") }
      t.delete("")
      t
    end
  end

  # What a CableConnection holds only some of the time: more than one
  # subscription, identifiers, a fragmented message, cookies and session.
  # Allocated on first use, so an idle socket with one subscription does
  # not carry six empty fields.
  class CableConnectionExtra
    attr_accessor :more_subs #: Array[Rusp::Channel]?
    attr_accessor :identifiers #: Hash[String, untyped]?
    attr_accessor :frag #: String?
    attr_accessor :frag_op #: Integer
    attr_accessor :cookies #: Rusp::Cookies?
    attr_accessor :session #: Rusp::Session?

    def initialize
      @more_subs = nil
      @identifiers = nil
      @frag = nil
      @frag_op = 0
      @cookies = nil
      @session = nil
    end

    # Nothing left in it (it can go). (Not `empty?`: an untyped call of
    # that name elsewhere could bind to it.)
    #: () -> bool
    def rusp_unused?
      @more_subs.nil? && @identifiers.nil? && @frag.nil? && @cookies.nil? && @session.nil?
    end
  end

  # One WebSocket client: its subscriptions and identifiers. Kept small:
  # the upgrade request is dropped once `connect` returns (a compact copy
  # of its target and headers rebuilds one if a channel asks), the first
  # subscription is held directly, and everything else lives in a
  # CableConnectionExtra allocated only when first used.
  class CableConnection
    # @rbs @sock: Rusp::Connection?
    # @rbs @loop: Rusp::EventLoop?
    # @rbs @request: Rusp::Request?
    # @rbs @head: String?
    # @rbs @sub: Rusp::Channel?
    # @rbs @x: Rusp::CableConnectionExtra?
    # @rbs @closed: bool

    # Every field is set here, in one order (words first, the flag last),
    # so the object is a plain struct (no per-field bookkeeping).
    def initialize
      @sock = nil
      @loop = nil
      @request = nil
      @head = nil
      @sub = nil
      @x = nil
      @closed = false
    end

    # The rarely used fields, allocated on first use.
    #: () -> Rusp::CableConnectionExtra
    def rusp_extra
      x = @x
      return x if x
      x = CableConnectionExtra.new
      @x = x
      x
    end

    #: (Rusp::Connection, Rusp::Request, Rusp::EventLoop) -> void
    def rusp_setup(sock, request, loop)
      @sock = sock
      @loop = loop
      @request = request
    end

    # After `connect`: keep the request target and the headers a channel
    # could want (cookies, host, ...), not the handshake or the read buffer.
    def rusp_connected
      r = @request
      return if r.nil?
      l = rusp_loop
      @head = l.cable_intern_head(r.rusp_ws_head(l.cable_head_buf) || CableConnection.compact_head(r))
      @request = nil
      x = @x
      return if x.nil?
      x.cookies = nil
      x.session = nil
      @x = nil if x.rusp_unused?
    end

    #: (Rusp::Request) -> String
    def self.compact_head(r)
      h = +""
      h << r.target << "\n"
      r.headers.each do |k, v|
        next if k.start_with?("sec-websocket-") || k == "upgrade" || k == "connection"
        h << k << ": " << v << "\r\n"
      end
      h
    end

    def fd
      rusp_sock.fd
    end

    #: () -> Rusp::Connection
    def rusp_sock
      s = @sock
      raise Error, "connection not set up" if s.nil?
      s
    end

    #: () -> Rusp::EventLoop
    def rusp_loop
      l = @loop
      raise Error, "connection not set up" if l.nil?
      l
    end

    #: () -> bool
    def rusp_closed?
      @closed
    end

    def rusp_close
      @closed = true
    end

    # The upgrade request (during `connect`), or one rebuilt from its
    # target and headers.
    #: () -> Rusp::Request
    def request
      r = @request
      return r if r
      head = @head.to_s
      nl = head.index("\n") || head.bytesize
      target = head[0, nl].to_s
      raw = head.byteslice(nl + 1, head.bytesize - nl - 1).to_s
      r = Request.new("GET", target, "HTTP/1.1", raw, 0, raw.bytesize, "", false)
      r.fd = rusp_sock.fd
      r
    end

    # Subscriptions: the first held directly, more (rare) in an Array.
    #: () -> Rusp::Channel?
    def rusp_first_sub
      @sub
    end

    #: () -> Array[Rusp::Channel]?
    def rusp_more_subs
      x = @x
      x.nil? ? nil : x.more_subs
    end

    #: (Rusp::Channel) -> void
    def rusp_add_sub(ch)
      if @sub.nil?
        @sub = ch
        return
      end
      x = rusp_extra
      more = x.more_subs
      if more.nil?
        x.more_subs = [ch]
      else
        more << ch
      end
    end

    #: (Rusp::Channel) -> void
    def rusp_remove_sub(ch)
      more = rusp_more_subs
      if @sub.equal?(ch)
        @sub = more.nil? || more.empty? ? nil : more.shift
      elsif more
        more.delete(ch)
      end
      rusp_extra.more_subs = nil if more && more.empty?
    end

    # Every subscription, emptied out (the socket closed).
    #: () -> Array[Rusp::Channel]
    def rusp_take_subs
      first = @sub
      list = [first]
      list.pop
      list << first if first
      more = rusp_more_subs
      more.each { |ch| list << ch } if more
      @sub = nil
      rusp_extra.more_subs = nil if more
      list
    end

    # The subscription for an identifier name, or nil.
    #: (String) -> Rusp::Channel?
    def rusp_sub(name)
      first = @sub
      return nil if first.nil?
      return first if first.identifier == name
      more = rusp_more_subs
      return nil if more.nil?
      i = 0
      while i < more.size
        ch = more[i]
        return ch if ch.identifier == name
        i += 1
      end
      nil
    end

    #: () -> Integer
    def rusp_sub_count
      return 0 if @sub.nil?
      more = rusp_more_subs
      more.nil? ? 1 : 1 + more.size
    end

    #: () -> String?
    def frag
      x = @x
      x.nil? ? nil : x.frag
    end

    #: (String?) -> void
    def frag=(v)
      rusp_extra.frag = v
    end

    #: () -> Integer
    def frag_op
      x = @x
      x.nil? ? 0 : x.frag_op
    end

    #: (Integer) -> void
    def frag_op=(v)
      rusp_extra.frag_op = v
    end

    # Override in ApplicationConnection: authenticate, then set identifiers
    # (`self[:user_id] = user.id`) or call reject_unauthorized_connection.
    def connect
    end

    def disconnect
    end

    def reject_unauthorized_connection
      raise UnauthorizedConnection, "unauthorized"
    end

    def [](k)
      x = @x
      return nil if x.nil?
      t = x.identifiers
      return nil if t.nil?
      t[k.to_s]
    end

    def []=(k, v)
      x = rusp_extra
      t = x.identifiers
      if t.nil?
        t = CableScanner.table
        x.identifiers = t
      end
      t[k.to_s] = v
    end

    def params
      Params.wrap(request.query_params)
    end

    def cookies
      x = rusp_extra
      c = x.cookies
      return c if c
      c = Cookies.new(request, Response.new)
      x.cookies = c
      c
    end

    def session
      x = rusp_extra
      s = x.session
      return s if s
      s = Session.new(cookies)
      x.session = s
      s
    end
  end

  class Channel
    # @rbs @connection: Rusp::CableConnection?
    # @rbs @ident: Rusp::CableIdent?
    # @rbs @params: Rusp::Params?
    # @rbs @rejected: bool
    # @rbs @stream: Rusp::CableStream?
    # @rbs @more_streams: Array[Rusp::CableStream]?
    # @rbs @rusp_pos: Integer
    # @rbs @rusp_presence_refs: Array[String]?

    # Every field is set here, in one order: a plain struct.
    def initialize
      @connection = nil
      @ident = nil
      @params = nil
      @rejected = false
      @stream = nil
      @more_streams = nil
      @rusp_pos = -1 # slot in the first stream's subscriber list (CableStream#remove)
      @rusp_presence_refs = nil # Rusp::Presence entries of this subscription
    end

    #: () -> Rusp::CableStream?
    def rusp_first_stream
      @stream
    end

    #: () -> Integer
    def rusp_pos
      @rusp_pos
    end

    #: (Integer) -> void
    def rusp_pos=(i)
      @rusp_pos = i
    end

    #: () -> Rusp::CableConnection
    def connection
      c = @connection
      raise Error, "channel not set up" if c.nil?
      c
    end

    #: (Rusp::CableConnection, Rusp::CableIdent) -> void
    def rusp_setup(connection, ident)
      @connection = connection
      @ident = ident
    end

    #: () -> Rusp::CableIdent
    def rusp_ident
      i = @ident
      raise Error, "channel not set up" if i.nil?
      i
    end

    #: () -> String
    def identifier
      rusp_ident.name
    end

    # The identifier's keys ("channel" included), as strings. Parsed on
    # first use.
    #: () -> Rusp::Params
    def params
      p = @params
      return p if p
      table = Params.table
      idh = begin
        JSON.parse_untrusted(rusp_ident.name)
      rescue JSON::ParserError
        nil
      end
      idh.each { |k, v| table[k.to_s] = v.is_a?(String) ? v : v.to_s } if idh.is_a?(Hash)
      p = Params.wrap(table)
      @params = p
      p
    end

    def subscribed;   end
    def unsubscribed; end

    def reject
      @rejected = true
    end

    #: () -> bool
    def rejected?; @rejected; end

    #: () -> Array[String]
    def streams
      list = [""]
      list.pop
      s = @stream
      list << s.name if s
      more = @more_streams
      more.each { |x| list << x.name } if more
      list
    end

    # The first stream is held directly; more (rare) in an Array.
    def stream_from(stream)
      s = stream.to_s
      first = @stream
      if first.nil?
        @stream = connection.rusp_loop.cable_subscribe(s, self)
        return
      end
      return if first.name == s
      more = @more_streams
      if more.nil?
        more = [first]
        more.pop
        @more_streams = more
      else
        i = 0
        while i < more.size
          return if more[i].name == s
          i += 1
        end
      end
      more << connection.rusp_loop.cable_subscribe(s, self)
    end

    # stream_for @room -> "Room:5"
    def stream_for(record)
      stream_from("#{record.class.name}:#{record.to_param}")
    end

    def stop_all_streams
      l = connection.rusp_loop
      s = @stream
      l.cable_unsubscribe(s, self) if s
      @stream = nil
      more = @more_streams
      more.each { |x| l.cable_unsubscribe(x, self) } if more
      @more_streams = nil
    end

    # Sends to this subscriber only (a String is sent as JSON text).
    def transmit(data)
      c = connection
      l = c.rusp_loop
      if data.is_a?(String)
        l.cable_send(c, rusp_ident, data.ascii_only? ? data : data.b)
        return
      end
      # Serialized into the loop's scratch buffer, which cable_send copies
      # into the socket's output: no String per message.
      sc = l.cable_scratch
      sc.clear
      sc.force_encoding(Encoding::UTF_8)
      rusp_json_into(sc, data)
      sc.force_encoding(Encoding::BINARY)
      l.cable_send(c, rusp_ident, sc)
    end

    # As Controller#rusp_json_body: a Hash's entries walked here, where
    # Spinel knows which Hash types channels transmit.
    # (No signature: `v` is typed by what the callers pass, so Spinel walks
    # that Hash type directly instead of a snapshot of a boxed one.)
    def rusp_json_into(out, v)
      unless v.is_a?(Hash)
        out << JSON.generate(v)
        return
      end
      out << "{"
      first = true
      v.each_pair do |k, x|
        out << "," unless first
        first = false
        JSON.string_into(out, JSON.key_text(k))
        out << ":"
        JSON.value_into(out, x, 1)
      end
      out << "}"
      nil
    end

    # An action from the client: the server parsed the envelope and the
    # data; this runs the channel's own method.
    #: (String, Hash[String, untyped]) -> void
    def rusp_perform(action, data)
      rusp_perform_action(action, data)
    end

    # `rusp build` generates the override: a `case` over the channel's
    # public methods (build/channels.rb). Unknown actions land in receive.
    def rusp_perform_action(action, data)
      receive(data)
    end

    # Messages without a matching action land here.
    def receive(data)
      Rusp.log("#{self.class.name}: no action #{data["action"].inspect}")
    end
  end

  module WS
    # Server -> client frame (never masked).
    #: (Integer, String) -> String
    def self.frame(opcode, payload)
      out = "".b
      Escape.rusp_reserve(out, payload.bytesize + 10) unless Native::INTERPRETED # its size, not twice it
      header_into(out, opcode, payload.bytesize)
      out << (payload.frozen? ? payload.b : payload.force_encoding(Encoding::BINARY))
      out
    end

    # A frame header for an n-byte payload, appended to `out` (binary).
    #: (String, Integer, Integer) -> void
    def self.header_into(out, opcode, n)
      out << (0x80 | opcode)
      if n < 126
        out << n
      elsif n < 65_536
        out << 126
        out << ((n >> 8) & 255)
        out << (n & 255)
      else
        out << 127
        sh = 56
        while sh >= 0
          out << ((n >> sh) & 255)
          sh -= 8
        end
      end
    end

    #: (String) -> String
    def self.accept_key(key)
      return Base64.strict_encode64(Digest::SHA1.digest(key + WS_GUID)) if key.bytesize > 256
      Digest.rusp_ws_accept_bin(key, key.bytesize)
    end

    # The JSON envelope cable clients expect for a broadcast.
    # `ident_json` is the identifier already JSON-escaped (cached per
    # subscription).
    def self.message_frame(ident_json, payload_json)
      frame(1, "{\"identifier\":" + ident_json + ",\"message\":" + payload_json + "}")
    end

    # A message frame from a cached prefix (`{"identifier":...,"message":`).
    #: (String, String) -> String
    def self.prefixed_frame(prefix, payload)
      out = "".b
      n = prefix.bytesize + payload.bytesize + 1
      # (sockets share the frame and may queue it for a while: its size,
      # not the twice-its-size an append would grow it to)
      Escape.rusp_reserve(out, n + 10) unless Native::INTERPRETED
      header_into(out, 1, n)
      out << prefix
      out << (payload.frozen? ? payload.b : payload.force_encoding(Encoding::BINARY))
      out << 125 # }
      out
    end

    # Unmasks payload bytes [p, p + n) of `b` in place; the 4-byte key is
    # at m. Four bytes at a time.
    #: (IO::Buffer, Integer, Integer, Integer) -> void
    def self.unmask(b, m, p, n)
      unless Native::INTERPRETED
        CableNative.rusp_ws_unmask(b, m, p, n)
        return
      end
      key = b.get_value(:u32, m)
      i = 0
      n4 = n - 3
      while i < n4
        b.set_value(:u32, p + i, b.get_value(:u32, p + i) ^ key)
        i += 4
      end
      while i < n
        b.set_value(:U8, p + i, b.get_value(:U8, p + i) ^ b.get_value(:U8, m + (i & 3)))
        i += 1
      end
    end
  end

  # From anywhere: delivers to local subscribers and, through the hub, to
  # every other worker's.
  def self.broadcast(stream, message)
    s = stream.to_s
    # Streams starting with NUL are the framework's own hub records
    # (presence): one named by request data must not reach Rusp.hub_control.
    return nil if s.getbyte(0) == 0
    Telemetry.cable(7, s) if $rusp_telemetry # telemetry hook
    l = $rusp_loop
    # No subscriber on any worker (and no streaming action or other server
    # to tell): nothing to encode or deliver.
    return nil if l && !$rusp_live && !$rusp_cable_db && !l.listened?(s)
    payload = JSON.generate(message)
    if l
      # Broadcast while an HTTP request is being handled: held until its
      # response is on the wire (Rusp.deliver_deferred_broadcasts), so the
      # client that caused it hears its own answer first.
      if $rusp_defer_broadcasts
        $rusp_deferred_streams << s
        $rusp_deferred_payloads << payload
        return nil
      end
      # Other workers first, so they deliver while this one does.
      l.hub_publish(s, payload)
      l.cable_deliver(s, payload)
    else
      Hub.publish_blocking(s, payload)
    end
    Rusp.cable_db_publish(s, payload) if $rusp_cable_db # other servers (rusp/cable/database_adapter)
    nil
  end

  # Rusp.cable_adapter :database (rusp/cable/database_adapter) replaces
  # these and sets $rusp_cable_db.
  $rusp_cable_db = false

  #: (String, String) -> void
  def self.cable_db_publish(stream, payload)
    nil
  end

  def self.cable_db_poll(loop_, now)
    nil
  end

  $rusp_defer_broadcasts = false
  $rusp_deferred_streams = [""]
  $rusp_deferred_streams.clear
  $rusp_deferred_payloads = [""]
  $rusp_deferred_payloads.clear

  # The broadcasts a request made, after its response was written.
  #: () -> void
  def self.deliver_deferred_broadcasts
    l = $rusp_loop
    return if l.nil? || $rusp_deferred_streams.empty?
    i = 0
    n = $rusp_deferred_streams.size
    while i < n
      l.hub_publish($rusp_deferred_streams[i], $rusp_deferred_payloads[i])
      l.cable_deliver($rusp_deferred_streams[i], $rusp_deferred_payloads[i])
      i += 1
    end
    $rusp_deferred_streams.clear
    $rusp_deferred_payloads.clear
  end

  # A record for every other worker: from an event loop at the end of this
  # pass, elsewhere at once.
  #: (String, String) -> void
  def self.hub_send(stream, payload)
    l = $rusp_loop
    if l
      l.hub_publish(stream, payload)
    else
      Hub.publish_blocking(stream, payload)
    end
  end

  # Hub records whose stream starts with a NUL byte are the framework's
  # own (presence replicas); rusp/presence redefines these.
  def self.hub_control(stream, payload)
    nil
  end

  # A worker's event loop joined the hub (rusp/presence asks the others
  # for their state).
  def self.hub_joined
    nil
  end

  $rusp_hub_base = 0    # the shared mapping (0: no hub: one process)
  $rusp_hub_slot = -1   # this process's producer slot
  $rusp_hub_pid = 0     # the process that last resynced it (Hub.publish_blocking)
  $rusp_hub_workers = 0 # consumer slots (one per worker)
  $rusp_hub_rfds = [-1] # each worker's wake pipe (read end), by slot
  $rusp_hub_rfds.pop

  # The broadcast hub: worker processes exchange broadcasts directly,
  # through memory the master maps before it forks them -- one ring per
  # (sender, receiver) pair and a wake pipe per worker, so a broadcast
  # costs a copy into each ring and at most one pipe write per receiver
  # that is not already awake; the master is not on the path. Records:
  #   "<stream bytes>:<payload bytes>\n<stream><payload>"
  module Hub
    RING = 256 * 1024 # bytes per (sender, receiver) ring; a power of two
    MAX_BACKLOG = 64 * 1024 * 1024 # queued for one stalled receiver, then dropped

    # In the master, before any fork: slots 0..workers-1 are the workers,
    # `workers` the job runner, `workers + 1` the master itself, and one
    # producer slot per app child (Rusp.supervise) after those.
    #: (Integer, Integer) -> void
    def self.setup(workers, children)
      return if workers <= 0
      base = CableNative.rusp_hub_create(workers + 2 + children, workers, RING)
      return if base == 0
      rfds = [-1]
      rfds.pop
      i = 0
      while i < workers
        fds = CableNative.rusp_pipe2
        return if fds < 0
        rfds << (fds & 0xffffffff)
        CableNative.rusp_hub_set_wake(base, i, fds >> 32)
        i += 1
      end
      $rusp_hub_base = base
      $rusp_hub_workers = workers
      $rusp_hub_rfds = rfds
      $rusp_hub_slot = workers + 1
      Elastic.setup(workers) # the elastic workers' board, mapped before the fork too
    end

    #: () -> bool
    def self.enabled?
      $rusp_hub_base != 0
    end

    # The stream's bit in the workers' subscription filters; -1 for the
    # framework's own records (streams starting with a NUL byte), which
    # every worker takes.
    #: (String) -> Integer
    def self.bit(stream)
      return -1 if stream.empty? || stream.getbyte(0) == 0
      CableNative.rusp_hub_bit(stream)
    end

    #: (String, String) -> String
    def self.record(stream, payload)
      head = "#{stream.bytesize}:#{payload.bytesize}\n"
      out = +""
      Escape.rusp_reserve(out, head.bytesize + stream.bytesize + payload.bytesize) unless Native::INTERPRETED
      out << head << stream << payload # one copy of the payload, at its size
    end

    # For processes without an event loop (the job runner, the master):
    # waits (briefly) for room in each worker's ring.
    #: (String, String) -> void
    def self.publish_blocking(stream, payload)
      base = $rusp_hub_base
      return if base == 0
      me = $rusp_hub_slot
      pid = Native.rusp_getpid
      if $rusp_hub_pid != pid
        # A new process in this slot (a restarted job runner or child):
        # whatever its predecessor left half written is skipped.
        $rusp_hub_pid = pid
        CableNative.rusp_hub_resync(base, me, -1)
      end
      mask = CableNative.rusp_hub_targets(base, me, Hub.bit(stream))
      return if mask == 0
      rec = record(stream, payload)
      len = rec.bytesize
      j = 0
      while j < $rusp_hub_workers
        if j < 62 && (mask >> j) & 1 == 1
          off = 0
          tries = 0
          while off < len && tries <= 2000
            left = len - off
            off += CableNative.rusp_hub_put(base, me, j, rec, off, left)
            if off < len
              tries += 1
              sleep 0.001
            end
          end
          # Given up halfway through the record: the receiver skips it
          # rather than read the next record as the rest of this one.
          CableNative.rusp_hub_resync(base, me, j) if off > 0 && off < len
        end
        j += 1
      end
    end

    # Splits complete records off the front of `buf`; answers the offset
    # consumed and yields (stream, payload). The head is read in C
    # (CableNative.rusp_hub_head): two Strings per record, not six.
    def self.each_record(buf)
      off = 0
      len = buf.bytesize
      while off < len
        h = Native::INTERPRETED ? Hub.head_rb(buf, off, len) : CableNative.rusp_hub_head(buf, off, len)
        break if h < 0 # (incomplete; malformed records come only from a broken sender: stop there)
        start = off + (h >> 56)
        sl = (h >> 32) & 0xffffff
        pl = h & 0xffffffff
        total = start + sl + pl
        break if total > len
        yield buf.byteslice(start, sl).force_encoding(Encoding::UTF_8),
              buf.byteslice(start + sl, pl).force_encoding(Encoding::UTF_8)
        off = total
      end
      off
    end

    # rusp_hub_head for an interpreter.
    #: (String, Integer, Integer) -> Integer
    def self.head_rb(buf, off, len)
      nl = buf.byteindex("\n", off)
      return -1 if nl.nil?
      head = buf.byteslice(off, nl - off).to_s
      colon = head.index(":")
      return -2 if colon.nil?
      ((nl + 1 - off) << 56) | (head[0, colon].to_s.to_i << 32) | head[(colon + 1)..].to_s.to_i
    end
  end

  module CableNative
    ffi_source <<~C
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <sys/mman.h>
      #include <unistd.h>
      #include <fcntl.h>
      #include <errno.h>
      #include <string.h>
      #include <stdint.h>

      /* The broadcast hub's shared memory, mapped by the master before it
         forks anything, so every worker (and every restarted one) sees the
         same pages. One single-producer/single-consumer byte ring per
         (producer slot, consumer slot); each consumer has a wake pipe and a
         "wake pending" flag, so a producer writes to the pipe only when the
         consumer is not already due to look. Rings carry Hub records, which
         have no sync marker: a record left half written (its producer died,
         or gave up waiting for room) would run into the next one written
         after it -- one stream's payload delivered to another stream's
         subscribers. So a producer that starts afresh (a new process in the
         slot, or one that abandons a record) bumps the ring's epoch with
         `sync` at its head (rusp_hub_resync); the consumer reads nothing
         past an epoch it has not seen, then skips to `sync` and drops its
         partial record (rusp_hub_restarted). */
      typedef struct { uint64_t magic, nprod, ncons, ring; } rusp_hub_hdr;
      /* bloom: the streams the consumer has subscribers for (one bit per
         stream name hash, see rusp_hub_bit); a producer skips a consumer
         whose bit for the stream is clear, so workers without subscribers
         are neither written to nor woken. Only the consumer writes it: a
         bit is set before the subscription is confirmed, and cleared (by
         a rebuild) only after the last subscriber of its streams left. */
      typedef struct { uint32_t pending, alive; int32_t wake_fd; uint32_t pad0; uint64_t bloom[4]; uint32_t pad[4]; } rusp_hub_cons;
      /* head, blocked, epoch, sync: the producer's cache line; tail, seen: the consumer's. */
      typedef struct { uint64_t head; uint32_t blocked; uint32_t epoch; uint64_t sync; uint32_t pad1[10];
                       uint64_t tail; uint32_t seen; uint32_t pad3; uint64_t pad2[6]; } rusp_hub_ring;

      static rusp_hub_hdr *rusp_hub_h(long base) { return (rusp_hub_hdr *)(intptr_t)base; }
      static rusp_hub_cons *rusp_hub_c(long base, long cons) {
        return (rusp_hub_cons *)((char *)(intptr_t)base + 64) + cons;
      }
      static rusp_hub_ring *rusp_hub_r(long base, long prod, long cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        return (rusp_hub_ring *)((char *)(intptr_t)base + 64 + 64 * h->ncons) + prod * h->ncons + cons;
      }
      static char *rusp_hub_d(long base, long prod, long cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        char *rings = (char *)(intptr_t)base + 64 + 64 * h->ncons + sizeof(rusp_hub_ring) * h->nprod * h->ncons;
        size_t off = (size_t)(prod * h->ncons + cons) * h->ring;
        return rings + ((size_t)(((uintptr_t)rings + 16383) & ~(uintptr_t)16383) - (size_t)(uintptr_t)rings) + off;
      }

      long rusp_hub_create(long nprod, long ncons, long ring) {
        size_t meta = 64 + 64 * (size_t)ncons + sizeof(rusp_hub_ring) * (size_t)(nprod * ncons) + 16384;
        size_t total = meta + (size_t)(nprod * ncons) * (size_t)ring;
        void *p = mmap(NULL, total, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) return 0;
        rusp_hub_hdr *h = p;
        h->magic = 0x46616365744875ULL; h->nprod = (uint64_t)nprod; h->ncons = (uint64_t)ncons; h->ring = (uint64_t)ring;
        for (long i = 0; i < ncons; i++) rusp_hub_c((long)(intptr_t)p, i)->wake_fd = -1;
        return (long)(intptr_t)p;
      }

      long rusp_hub_set_wake(long base, long cons, long fd) { rusp_hub_c(base, cons)->wake_fd = (int32_t)fd; return 0; }
      long rusp_hub_set_alive(long base, long cons, long v) {
        __atomic_store_n(&rusp_hub_c(base, cons)->alive, (uint32_t)v, __ATOMIC_SEQ_CST); return 0;
      }
      long rusp_hub_alive(long base, long cons) { return __atomic_load_n(&rusp_hub_c(base, cons)->alive, __ATOMIC_ACQUIRE); }

      /* A stream name's bit in the consumers' filters (FNV-1a). */
      long rusp_hub_bit(const char *s) {
        uint64_t h = 1469598103934665603ULL;
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) { h ^= *p; h *= 1099511628211ULL; }
        return (long)((h ^ (h >> 32)) & 255);
      }

      /* This consumer has subscribers for the stream whose bit is `bit`. */
      long rusp_hub_sub_add(long base, long cons, long bit) {
        rusp_hub_cons *c = rusp_hub_c(base, cons);
        __atomic_fetch_or(&c->bloom[(bit >> 6) & 3], 1ULL << (bit & 63), __ATOMIC_SEQ_CST);
        return 0;
      }

      /* Rebuilding a filter: rusp_hub_sub_stage(bit) for every stream still
         subscribed, between begin and commit (one consumer: its own loop). */
      static uint64_t rusp_hub_stage[4];
      long rusp_hub_sub_begin(void) { memset(rusp_hub_stage, 0, sizeof rusp_hub_stage); return 0; }
      long rusp_hub_sub_stage(long bit) { rusp_hub_stage[(bit >> 6) & 3] |= 1ULL << (bit & 63); return 0; }
      long rusp_hub_sub_commit(long base, long cons) {
        rusp_hub_cons *c = rusp_hub_c(base, cons);
        for (int i = 0; i < 4; i++) __atomic_store_n(&c->bloom[i], rusp_hub_stage[i], __ATOMIC_SEQ_CST);
        return 0;
      }

      /* The live consumers other than `me` that want a record of a stream
         with bit `bit` (bit < 0: a framework record, for every live one),
         as a bit mask over the consumer slots (at most 62). */
      long rusp_hub_targets(long base, long me, long bit) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        long n = (long)h->ncons, m = 0;
        if (n > 62) n = 62;
        for (long j = 0; j < n; j++) {
          if (j == me) continue;
          rusp_hub_cons *c = rusp_hub_c(base, j);
          if (!__atomic_load_n(&c->alive, __ATOMIC_ACQUIRE)) continue;
          if (bit >= 0 && !(__atomic_load_n(&c->bloom[(bit >> 6) & 3], __ATOMIC_SEQ_CST) & (1ULL << (bit & 63)))) continue;
          m |= 1L << j;
        }
        return m;
      }

      /* Backpressure (EventLoop#bp_update): pad[0] of a consumer is 1 while
         its WebSockets have more queued than they are draining; producers
         hold the answers of requests that broadcast to it until it clears. */
      long rusp_hub_set_backlog(long base, long cons, long v) {
        __atomic_store_n(&rusp_hub_c(base, cons)->pad[0], (uint32_t)v, __ATOMIC_SEQ_CST);
        return 0;
      }

      /* 1 if a live consumer (other than `me`) that wants records of the
         stream with bit `bit` is backlogged. */
      long rusp_hub_backlogged(long base, long me, long bit) {
        long m = rusp_hub_targets(base, me, bit);
        if (m == 0) return 0;
        for (long j = 0; j < 62; j++)
          if (((m >> j) & 1) && __atomic_load_n(&rusp_hub_c(base, j)->pad[0], __ATOMIC_ACQUIRE)) return 1;
        return 0;
      }

      /* Makes sure consumer `cons` looks at its rings soon. */
      long rusp_hub_wake(long base, long cons) {
        rusp_hub_cons *c = rusp_hub_c(base, cons);
        if (__atomic_exchange_n(&c->pending, 1, __ATOMIC_SEQ_CST)) return 0;
        if (c->wake_fd < 0) return 0;
        char x = 1;
        ssize_t w = write(c->wake_fd, &x, 1);
        (void)w;
        return 1;
      }

      /* The consumer is about to look: producers that publish from now on wake it again. */
      long rusp_hub_awake(long base, long cons) {
        __atomic_store_n(&rusp_hub_c(base, cons)->pending, 0, __ATOMIC_SEQ_CST);
        return 0;
      }

      /* Copies as much of s[off, len) as fits; answers the bytes taken. Wakes
         the consumer when anything was written; when not everything fit the
         ring is marked blocked, and the consumer wakes the producer once it
         has made room. */
      long rusp_hub_put(long base, long prod, long cons, const char *s, long off, long len) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        rusp_hub_ring *r = rusp_hub_r(base, prod, cons);
        uint64_t size = h->ring;
        uint64_t head = r->head;
        uint64_t tail = __atomic_load_n(&r->tail, __ATOMIC_ACQUIRE);
        uint64_t room = size - (head - tail);
        uint64_t n = (uint64_t)len < room ? (uint64_t)len : room;
        if (n < (uint64_t)len) __atomic_store_n(&r->blocked, 1, __ATOMIC_SEQ_CST);
        if (n == 0) return 0;
        char *d = rusp_hub_d(base, prod, cons);
        uint64_t at = head & (size - 1);
        uint64_t first = size - at < n ? size - at : n;
        memcpy(d + at, s + off, first);
        if (n > first) memcpy(d, s + off + first, n - first);
        __atomic_store_n(&r->head, head + n, __ATOMIC_SEQ_CST);
        rusp_hub_wake(base, cons);
        return (long)n;
      }

      /* Copies up to cap waiting bytes of ring (prod -> cons) into buf. */
      long rusp_hub_get(long base, long cons, long prod, void *buf, long cap) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        rusp_hub_ring *r = rusp_hub_r(base, prod, cons);
        uint64_t size = h->ring;
        uint64_t tail = r->tail;
        uint64_t head = __atomic_load_n(&r->head, __ATOMIC_SEQ_CST);
        /* (after head: a restarted producer's bytes come with its new epoch) */
        if (__atomic_load_n(&r->epoch, __ATOMIC_SEQ_CST) != r->seen) return 0;
        uint64_t n = head - tail;
        if (n == 0) return 0;
        if (n > (uint64_t)cap) n = (uint64_t)cap;
        char *d = rusp_hub_d(base, prod, cons);
        uint64_t at = tail & (size - 1);
        uint64_t first = size - at < n ? size - at : n;
        memcpy(buf, d + at, first);
        if (n > first) memcpy((char *)buf + first, d, n - first);
        __atomic_store_n(&r->tail, tail + n, __ATOMIC_SEQ_CST);
        if (__atomic_load_n(&r->blocked, __ATOMIC_SEQ_CST) && __atomic_exchange_n(&r->blocked, 0, __ATOMIC_SEQ_CST) &&
            prod < (long)h->ncons)
          rusp_hub_wake(base, prod);
        return (long)n;
      }

      /* Producer `prod` starts afresh towards consumer `cons` (every
         consumer when cons < 0): what its ring holds up to the current head
         may end in half a record that will never be finished. */
      long rusp_hub_resync(long base, long prod, long cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        long from = cons < 0 ? 0 : cons, to = cons < 0 ? (long)h->ncons : cons + 1;
        for (long j = from; j < to; j++) {
          rusp_hub_ring *r = rusp_hub_r(base, prod, j);
          __atomic_store_n(&r->sync, r->head, __ATOMIC_SEQ_CST);
          __atomic_fetch_add(&r->epoch, 1, __ATOMIC_SEQ_CST);
          rusp_hub_wake(base, j);
        }
        return 0;
      }

      /* Did producer `prod` start afresh since consumer `cons` last looked?
         Then the bytes before its `sync` are skipped (they may end in half a
         record), and the consumer must drop the partial record it holds: 1. */
      long rusp_hub_restarted(long base, long cons, long prod) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        rusp_hub_ring *r = rusp_hub_r(base, prod, cons);
        uint32_t e = __atomic_load_n(&r->epoch, __ATOMIC_SEQ_CST);
        if (e == r->seen) return 0;
        uint64_t sync = __atomic_load_n(&r->sync, __ATOMIC_SEQ_CST);
        if ((int64_t)(sync - r->tail) > 0) __atomic_store_n(&r->tail, sync, __ATOMIC_SEQ_CST);
        r->seen = e;
        if (__atomic_load_n(&r->blocked, __ATOMIC_SEQ_CST) && __atomic_exchange_n(&r->blocked, 0, __ATOMIC_SEQ_CST) &&
            prod < (long)h->ncons)
          rusp_hub_wake(base, prod);
        return 1;
      }

      /* Producer slots (workers, the job runner, the master, app children). */
      long rusp_hub_nprod(long base) { return (long)rusp_hub_h(base)->nprod; }

      /* A (re)started consumer: whatever its predecessor left unread is stale. */
      long rusp_hub_reset(long base, long cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        for (long p = 0; p < (long)h->nprod; p++) {
          rusp_hub_ring *r = rusp_hub_r(base, p, cons);
          __atomic_store_n(&r->tail, __atomic_load_n(&r->head, __ATOMIC_SEQ_CST), __ATOMIC_SEQ_CST);
          r->seen = __atomic_load_n(&r->epoch, __ATOMIC_SEQ_CST);
        }
        __atomic_store_n(&rusp_hub_c(base, cons)->pending, 0, __ATOMIC_SEQ_CST);
        __atomic_store_n(&rusp_hub_c(base, cons)->pad[0], 0, __ATOMIC_SEQ_CST);
        for (int i = 0; i < 4; i++) __atomic_store_n(&rusp_hub_c(base, cons)->bloom[i], 0, __ATOMIC_SEQ_CST);
        return 0;
      }

      /* A non-blocking, close-on-exec pipe: [read fd, write fd] into out. */
      /* rusp_hub_get for an interpreter: the bytes come back as :binstr. */
      static char rusp_hub_rd[65536];
      const char *rusp_hub_get_bin(long base, long cons, long prod, long cap) {
        if (cap > (long)sizeof rusp_hub_rd) cap = (long)sizeof rusp_hub_rd;
        long n = rusp_hub_get(base, cons, prod, rusp_hub_rd, cap);
        sp_ffi_bin_len = n > 0 ? (int)n : 0;
        return rusp_hub_rd;
      }

      /* ---- the cable message scanner, in C (Rusp::CableScanner#message) ----
         The same grammar as CableScanner#message_rb, decision for decision;
         see there. Results go into `tok` (int64 slots): [0] identifier
         offset, [1] its length, [2] data fields, then 6 slots per field at
         8 + 6j: key index (-1: not interned), key offset, key length, value
         type (0 string, 1 integer, 2 true, 3 false, 4 null), value (the
         integer, or the string's offset), string length. Keys are interned
         in `kt` (one table per scanner, mirrored by its @keys): an entry is
         a length byte and up to 39 bytes; new entries count only once the
         message is accepted. */
      #define RUSP_CS_KMAX 64
      #define RUSP_CS_KLEN 39
      typedef struct { int64_t count, prov; unsigned char k[RUSP_CS_KMAX][40]; } rusp_cs_keys;
      static inline long rusp_cs_ws(const unsigned char *b, long i, long e) {
        while (i < e) { unsigned char c = b[i]; if (!(c == 32 || c == 9 || c == 10 || c == 13)) break; i++; }
        return i;
      }
      static inline long rusp_cs_sp(const unsigned char *b, long i, long e) { while (i < e && b[i] == 32) i++; return i; }
      static inline int rusp_cs_same(const unsigned char *b, long p, long n, const char *s, long sn) {
        return n == sn && memcmp(b + p, s, (size_t)n) == 0;
      }
      static long rusp_cs_escape_end(const unsigned char *b, long i, long e) {
        if (i >= e) return -1;
        unsigned char c = b[i];
        if (c == 117) {
          if (!(i + 4 < e)) return -1;
          for (int k = 1; k <= 4; k++) {
            unsigned char h = b[i + k];
            if (!((h >= 48 && h <= 57) || (h >= 97 && h <= 102) || (h >= 65 && h <= 70))) return -1;
          }
          return i + 5;
        }
        if (c == 34 || c == 92 || c == 47 || c == 98 || c == 102 || c == 110 || c == 114 || c == 116) return i + 1;
        return -1;
      }
      static long rusp_cs_inner_end(const unsigned char *b, long i, long e) {
        while (i < e) {
          unsigned char c = b[i];
          if (c == 92) return (i + 1 < e && b[i + 1] == 34) ? i : -1;
          if (c >= 128 || c < 32 || c == 34) return -1;
          i++;
        }
        return -1;
      }
      static long rusp_cs_key(rusp_cs_keys *kt, const unsigned char *b, long p, long n) {
        if (n > RUSP_CS_KLEN) return -1;
        for (long j = 0; j < kt->prov; j++)
          if (kt->k[j][0] == n && memcmp(kt->k[j] + 1, b + p, (size_t)n) == 0) return j;
        if (kt->prov >= RUSP_CS_KMAX) return -1;
        long j = kt->prov++;
        kt->k[j][0] = (unsigned char)n;
        memcpy(kt->k[j] + 1, b + p, (size_t)n);
        return j;
      }
      static long rusp_cs_data(const unsigned char *b, long p, long e, int64_t *tok, rusp_cs_keys *kt) {
        long i = p, nf = 0;
        kt->prov = kt->count; /* a second "data": its keys start afresh */
        tok[2] = 0;
        if (i < e && b[i] == 32) i = rusp_cs_sp(b, i, e);
        if (!(i < e && b[i] == 123)) return -1;
        i++;
        if (i < e && b[i] == 32) i = rusp_cs_sp(b, i, e);
        if (i < e && b[i] == 125) {
          i++;
        } else {
          for (;;) {
            if (!(i + 1 < e && b[i] == 92 && b[i + 1] == 34)) return -1;
            long ks = i + 2;
            i = rusp_cs_inner_end(b, ks, e);
            if (i < 0) return -1;
            if (nf >= 64) return -1; /* many keys: the generic path, which limits them */
            int64_t *f = tok + 8 + 6 * nf;
            f[0] = rusp_cs_key(kt, b, ks, i - ks); f[1] = ks; f[2] = i - ks;
            i += 2;
            if (i < e && b[i] == 32) i = rusp_cs_sp(b, i, e);
            if (!(i < e && b[i] == 58)) return -1;
            i++;
            if (i < e && b[i] == 32) i = rusp_cs_sp(b, i, e);
            if (!(i < e)) return -1;
            unsigned char c = b[i];
            if (c == 92) {
              if (!(i + 1 < e && b[i + 1] == 34)) return -1;
              long vs = i + 2;
              i = rusp_cs_inner_end(b, vs, e);
              if (i < 0) return -1;
              f[3] = 0; f[4] = vs; f[5] = i - vs;
              i += 2;
            } else if (c == 45 || (c >= 48 && c <= 57)) {
              int neg = c == 45;
              if (neg) i++;
              long ds = i;
              while (i < e && b[i] >= 48 && b[i] <= 57) i++;
              long nd = i - ds;
              if (nd == 0 || nd > 19 || (nd > 1 && b[ds] == 48)) return -1;
              if (nd == 19 && memcmp(b + ds, "9223372036854775807", 19) > 0) return -1;
              if (i < e) { unsigned char d = b[i]; if (d == 46 || d == 101 || d == 69) return -1; }
              uint64_t v = 0;
              for (long k = ds; k < i; k++) v = v * 10 + (uint64_t)(b[k] - 48);
              f[3] = 1; f[4] = neg ? -(int64_t)v : (int64_t)v; f[5] = 0;
            } else if (c == 116 && i + 3 < e && memcmp(b + i, "true", 4) == 0) {
              f[3] = 2; f[4] = 0; f[5] = 0; i += 4;
            } else if (c == 102 && i + 4 < e && memcmp(b + i, "false", 5) == 0) {
              f[3] = 3; f[4] = 0; f[5] = 0; i += 5;
            } else if (c == 110 && i + 3 < e && memcmp(b + i, "null", 4) == 0) {
              f[3] = 4; f[4] = 0; f[5] = 0; i += 4;
            } else {
              return -1;
            }
            nf++;
            if (i < e && b[i] == 32) i = rusp_cs_sp(b, i, e);
            if (!(i < e)) return -1;
            c = b[i];
            i++;
            if (c == 44) {
              if (i < e && b[i] == 32) i = rusp_cs_sp(b, i, e);
              continue;
            }
            if (c != 125) return -1;
            break;
          }
        }
        if (i < e && b[i] == 32) i = rusp_cs_sp(b, i, e);
        if (!(i < e && b[i] == 34)) return -1;
        tok[2] = nf;
        return i + 1;
      }
      long rusp_cable_scan(const void *buf, long p, long e, void *tokp, void *ktp) {
        const unsigned char *b = buf;
        int64_t *tok = tokp;
        rusp_cs_keys *kt = ktp;
        long i = p;
        int cmd = 0, data = 0;
        kt->prov = kt->count;
        tok[0] = -1;
        if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
        if (!(i < e && b[i] == 123)) return 0;
        i++;
        for (;;) {
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          long ks = ++i;
          while (i < e) {
            unsigned char c = b[i];
            if (c == 34) break;
            if (c == 92 || c >= 128 || c < 32) return 0;
            i++;
          }
          if (!(i < e)) return 0;
          long kn = i - ks;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 58)) return 0;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          long vs = i + 1;
          if (rusp_cs_same(b, ks, kn, "data", 4)) {
            i = rusp_cs_data(b, vs, e, tok, kt);
            if (i < 0) return 0;
            data = 1;
          } else {
            i = vs;
            while (i < e) {
              unsigned char c = b[i];
              if (c == 34) break;
              if (c >= 128 || c < 32) return 0;
              if (c == 92) { i = rusp_cs_escape_end(b, i + 1, e); if (i < 0) return 0; }
              else i++;
            }
            if (!(i < e)) return 0;
            long vn = i - vs;
            i++;
            if (rusp_cs_same(b, ks, kn, "command", 7)) {
              if (!rusp_cs_same(b, vs, vn, "message", 7)) return 0;
              cmd = 1;
            } else if (rusp_cs_same(b, ks, kn, "identifier", 10)) {
              tok[0] = vs; tok[1] = vn;
            } else {
              return 0;
            }
          }
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e)) return 0;
          unsigned char c = b[i];
          i++;
          if (c == 44) continue;
          if (c != 125) return 0;
          break;
        }
        if (!(rusp_cs_ws(b, i, e) == e && cmd && data && tok[0] >= 0)) return 0;
        kt->count = kt->prov;
        return 1;
      }

      /* A subscribe command, {"command":"subscribe","identifier":"..."}
         (the two keys in either order, nothing else; ASCII): 1 with the
         identifier's offset and length, still JSON-escaped, in tok[0..1]. */
      long rusp_cable_scan_sub(const void *buf, long p, long e, void *tokp) {
        const unsigned char *b = buf;
        int64_t *tok = tokp;
        long i = p;
        int cmd = 0;
        tok[0] = -1;
        if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
        if (!(i < e && b[i] == 123)) return 0;
        i++;
        for (;;) {
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          long ks = ++i;
          while (i < e && b[i] != 34) { if (b[i] == 92 || b[i] >= 128 || b[i] < 32) return 0; i++; }
          if (!(i < e)) return 0;
          long kn = i - ks;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 58)) return 0;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          long vs = ++i;
          while (i < e) {
            unsigned char c = b[i];
            if (c == 34) break;
            if (c >= 128 || c < 32) return 0;
            if (c == 92) { i = rusp_cs_escape_end(b, i + 1, e); if (i < 0) return 0; }
            else i++;
          }
          if (!(i < e)) return 0;
          long vn = i - vs;
          i++;
          if (rusp_cs_same(b, ks, kn, "command", 7)) {
            if (cmd || !rusp_cs_same(b, vs, vn, "subscribe", 9)) return 0;
            cmd = 1;
          } else if (rusp_cs_same(b, ks, kn, "identifier", 10)) {
            if (tok[0] >= 0) return 0;
            tok[0] = vs; tok[1] = vn;
          } else {
            return 0;
          }
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e)) return 0;
          unsigned char c = b[i];
          i++;
          if (c == 44) continue;
          if (c != 125) return 0;
          break;
        }
        return rusp_cs_ws(b, i, e) == e && cmd && tok[0] >= 0;
      }

      /* Do bytes [off, off + n) of buf equal s? */
      /* A hub record's head "<stream bytes>:<payload bytes>" and a newline at s[off, len):
         -1 when it is not all there yet, -2 when it is malformed, else
         (head length << 56) | (stream bytes << 32) | payload bytes. */
      long rusp_hub_head(const char *s, long off, long len) {
        long i = off, a = 0, b = 0, na = 0, nb = 0;
        while (i < len && s[i] >= '0' && s[i] <= '9' && na < 9) { a = a * 10 + (s[i] - '0'); i++; na++; }
        if (i >= len) return -1;
        if (s[i] != ':' || na == 0) return -2;
        i++;
        while (i < len && s[i] >= '0' && s[i] <= '9' && nb < 10) { b = b * 10 + (s[i] - '0'); i++; nb++; }
        if (i >= len) return -1;
        if (s[i] != 10 || nb == 0 || a >= (1L << 24) || b >= (1L << 32)) return -2;
        i++;
        return ((i - off) << 56) | (a << 32) | b;
      }

      long rusp_buf_eq(const void *buf, long off, const char *s, long n) {
        return memcmp((const char *)buf + off, s, (size_t)n) == 0;
      }

      /* WebSocket unmasking in place (WS.unmask): payload [p, p + n), key at m. */
      long rusp_ws_unmask(void *buf, long m, long p, long n) {
        unsigned char *b = buf;
        unsigned char key[4] = { b[m], b[m + 1], b[m + 2], b[m + 3] };
        uint32_t k32; memcpy(&k32, key, 4);
        uint64_t k64 = ((uint64_t)k32 << 32) | k32;
        long i = 0;
        for (; i + 8 <= n; i += 8) { uint64_t x; memcpy(&x, b + p + i, 8); x ^= k64; memcpy(b + p + i, &x, 8); }
        for (; i < n; i++) b[p + i] ^= key[i & 3];
        return 0;
      }

      /* A non-blocking, close-on-exec pipe: read end in the low 32 bits,
         write end above; -1 on failure. */
      long rusp_pipe2(void) {
        int fds[2];
        if (pipe(fds) < 0) return -1;
        for (int i = 0; i < 2; i++) { fcntl(fds[i], F_SETFL, O_NONBLOCK); fcntl(fds[i], F_SETFD, FD_CLOEXEC); }
        return (long)(((uint64_t)(uint32_t)fds[1] << 32) | (uint32_t)fds[0]);
      }

      long rusp_pipe(void *out) {
        int fds[2];
        if (pipe(fds) < 0) return -1;
        for (int i = 0; i < 2; i++) { fcntl(fds[i], F_SETFL, O_NONBLOCK); fcntl(fds[i], F_SETFD, FD_CLOEXEC); }
        ((int32_t *)out)[0] = fds[0]; ((int32_t *)out)[1] = fds[1];
        return 0;
      }
    C

    ffi_func :rusp_hub_create, [:long, :long, :long], :long
    ffi_func :rusp_hub_set_wake, [:long, :long, :long], :long
    ffi_func :rusp_hub_set_alive, [:long, :long, :long], :long
    ffi_func :rusp_hub_alive, [:long, :long], :long
    ffi_func :rusp_hub_wake, [:long, :long], :long
    ffi_func :rusp_hub_awake, [:long, :long], :long
    ffi_func :rusp_hub_put, [:long, :long, :long, :str, :long, :long], :long
    ffi_func :rusp_hub_get, [:long, :long, :long, :ptr, :long], :long
    ffi_func :rusp_hub_reset, [:long, :long], :long
    ffi_func :rusp_hub_resync, [:long, :long, :long], :long
    ffi_func :rusp_hub_restarted, [:long, :long, :long], :long
    ffi_func :rusp_hub_nprod, [:long], :long
    ffi_func :rusp_hub_bit, [:str], :long
    ffi_func :rusp_hub_sub_add, [:long, :long, :long], :long
    ffi_func :rusp_hub_sub_begin, [], :long
    ffi_func :rusp_hub_sub_stage, [:long], :long
    ffi_func :rusp_hub_sub_commit, [:long, :long], :long
    ffi_func :rusp_hub_targets, [:long, :long, :long], :long
    ffi_func :rusp_hub_set_backlog, [:long, :long, :long], :long
    ffi_func :rusp_hub_backlogged, [:long, :long, :long], :long
    ffi_func :rusp_pipe, [:ptr], :long
    ffi_func :rusp_pipe2, [], :long
    ffi_func :rusp_hub_get_bin, [:long, :long, :long, :long], :binstr
    ffi_func :rusp_cable_scan, [:ptr, :long, :long, :ptr, :ptr], :long
    ffi_func :rusp_cable_scan_sub, [:ptr, :long, :long, :ptr], :long
    ffi_func :rusp_buf_eq, [:ptr, :long, :str, :long], :long
    ffi_func :rusp_hub_head, [:str, :long, :long], :long
    ffi_func :rusp_ws_unmask, [:ptr, :long, :long, :long], :long
  end

  # The cable fast path: a small scanner over the unmasked frame in
  # the read buffer that recognizes the common message shape
  #   {"command":"message","identifier":"...","data":"{\"action\":\"x\",...}"}
  # (keys in any order) without building the envelope: it finds the
  # identifier's bytes and parses the data object (string, integer,
  # true/false/null values) straight from its escaped form into the Hash
  # the action receives. Anything else -- other commands, nested data,
  # escapes inside strings, floats, non-ASCII bytes (which need UTF-8
  # validation) -- answers false, and the caller takes the generic path
  # (JSON.parse), so behaviour never depends on which path ran.
  class CableScanner
    attr_reader :id_off  #: Integer
    attr_reader :id_len  #: Integer
    attr_reader :action  #: String
    attr_reader :data    #: Hash[String, untyped]

    KEYS_MAX = 64

    def initialize
      @id_off = 0
      @id_len = 0
      @action = ""
      @data = CableScanner.table
      @keys = [""]
      @keys.pop
      @tok = IO::Buffer.new((8 + 6 * 64) * 8) # CableNative.rusp_cable_scan's results
      @ktab = IO::Buffer.new(16 + 64 * 40) # its interned keys (mirrored by @keys)
    end

    # The envelope [p, e): true when it is a "message" command this
    # scanner can take whole (then id_off/id_len, action and data are set).
    # Compiled, the bytes are scanned in C (CableNative.rusp_cable_scan,
    # the grammar of message_rb) and only the data Hash is built here.
    #: (IO::Buffer, Integer, Integer) -> bool
    def message(b, p, e)
      return message_rb(b, p, e) if Native::INTERPRETED
      t = @tok
      return false if CableNative.rusp_cable_scan(b, p, e, t, @ktab) != 1
      @id_off = t.get_value(:s64, 0)
      @id_len = t.get_value(:s64, 8)
      n = t.get_value(:s64, 16)
      h = CableScanner.table
      keys = @keys
      j = 0
      while j < n
        o = 64 + j * 48
        ki = t.get_value(:s64, o)
        if ki >= 0 && ki < keys.size
          k = keys[ki]
        else
          k = b.get_string(t.get_value(:s64, o + 8), t.get_value(:s64, o + 16)).force_encoding(Encoding::UTF_8).freeze
          keys << k if ki >= 0 # a key the C table took just now: same index here
        end
        vt = t.get_value(:s64, o + 24)
        if vt == 0
          h[k] = b.get_string(t.get_value(:s64, o + 32), t.get_value(:s64, o + 40)).force_encoding(Encoding::UTF_8)
        elsif vt == 1
          h[k] = t.get_value(:s64, o + 32)
        elsif vt == 2
          h[k] = true
        elsif vt == 3
          h[k] = false
        else
          h[k] = nil
        end
        j += 1
      end
      a = h["action"]
      if a.nil?
        @action = ""
      elsif a.is_a?(String)
        @action = a
      else
        return false # data["action"].to_s: the generic path
      end
      @data = h
      true
    end

    # The envelope [p, e): a subscribe command (then id_off/id_len give
    # its identifier as it appears in the envelope, still escaped)?
    #: (IO::Buffer, Integer, Integer) -> bool
    def subscribe?(b, p, e)
      return false if Native::INTERPRETED
      t = @tok
      return false if CableNative.rusp_cable_scan_sub(b, p, e, t) != 1
      @id_off = t.get_value(:s64, 0)
      @id_len = t.get_value(:s64, 8)
      true
    end

    # The identifier just scanned equals s?
    #: (IO::Buffer, String) -> bool
    def ident_is?(b, s)
      n = @id_len
      return false unless s.bytesize == n
      return same?(b, @id_off, n, s) if Native::INTERPRETED
      CableNative.rusp_buf_eq(b, @id_off, s, n) == 1
    end

    # A fresh Hash of the type JSON.parse gives an object.
    #: () -> Hash[String, untyped]
    def self.table
      {}
    end

    #: (IO::Buffer, Integer, Integer) -> Integer
    def ws(b, i, e)
      while i < e
        c = b.get_value(:U8, i)
        break unless c == 32 || c == 9 || c == 10 || c == 13
        i += 1
      end
      i
    end

    # Bytes [p, p + n) of b equal the string s?
    #: (IO::Buffer, Integer, Integer, String) -> bool
    def same?(b, p, n, s)
      return false unless s.bytesize == n
      i = 0
      while i < n
        return false unless b.get_value(:U8, p + i) == s.getbyte(i)
        i += 1
      end
      true
    end

    # An interned (frozen) key: data objects repeat the same few keys.
    #: (IO::Buffer, Integer, Integer) -> String
    def key(b, p, n)
      keys = @keys
      i = 0
      first = n > 0 ? b.get_value(:U8, p) : -1
      while i < keys.size
        k = keys[i]
        return k if k.bytesize == n && (n == 0 || k.getbyte(0) == first) && same?(b, p, n, k)
        i += 1
      end
      k = b.get_string(p, n).force_encoding(Encoding::UTF_8).freeze
      @keys << k if @keys.size < KEYS_MAX
      k
    end

    # The scanner in Ruby: the grammar CableNative.rusp_cable_scan
    # implements, and what runs under an interpreter.
    #: (IO::Buffer, Integer, Integer) -> bool
    def message_rb(b, p, e)
      i = p
      i = ws(b, i, e) if i < e && b.get_value(:U8, i) <= 32
      return false unless i < e && b.get_value(:U8, i) == 123 # {
      i += 1
      cmd = false
      data = false
      @id_off = -1
      while true
        i = ws(b, i, e) if i < e && b.get_value(:U8, i) <= 32
        return false unless i < e && b.get_value(:U8, i) == 34 # "
        ks = i + 1
        i = ks
        while i < e
          c = b.get_value(:U8, i)
          break if c == 34
          return false if c == 92 || c >= 128 || c < 32
          i += 1
        end
        return false unless i < e
        kn = i - ks
        i += 1
        i = ws(b, i, e) if i < e && b.get_value(:U8, i) <= 32
        return false unless i < e && b.get_value(:U8, i) == 58 # :
        i += 1
        i = ws(b, i, e) if i < e && b.get_value(:U8, i) <= 32
        return false unless i < e && b.get_value(:U8, i) == 34 # string values only
        vs = i + 1
        if kn == 4 && same?(b, ks, 4, "data")
          # Parsed in place: the data object's own scan finds the end.
          i = data_object(b, vs, e)
          return false if i < 0
          data = true
        else
          i = vs
          while i < e
            c = b.get_value(:U8, i)
            break if c == 34
            return false if c >= 128 || c < 32
            if c == 92 # an escape: a valid one, skipped
              i = escape_end(b, i + 1, e)
              return false if i < 0
            else
              i += 1
            end
          end
          return false unless i < e
          vn = i - vs
          i += 1
          if kn == 7 && same?(b, ks, 7, "command")
            return false unless same?(b, vs, vn, "message")
            cmd = true
          elsif kn == 10 && same?(b, ks, 10, "identifier")
            @id_off = vs
            @id_len = vn
          else
            return false
          end
        end
        i = ws(b, i, e) if i < e && b.get_value(:U8, i) <= 32
        return false unless i < e
        c = b.get_value(:U8, i)
        i += 1
        next if c == 44 # ,
        return false unless c == 125 # }
        break
      end
      ws(b, i, e) == e && cmd && data && @id_off >= 0
    end

    # The escape whose letter is at i: answers the offset after it, or -1.
    #: (IO::Buffer, Integer, Integer) -> Integer
    def escape_end(b, i, e)
      return -1 unless i < e
      c = b.get_value(:U8, i)
      if c == 117 # \uXXXX
        return -1 unless i + 4 < e
        k = 1
        while k <= 4
          h = b.get_value(:U8, i + k)
          return -1 unless (h >= 48 && h <= 57) || (h >= 97 && h <= 102) || (h >= 65 && h <= 70)
          k += 1
        end
        return i + 5
      end
      return i + 1 if c == 34 || c == 92 || c == 47 || c == 98 || c == 102 || c == 110 || c == 114 || c == 116
      -1
    end

    # Spaces inside the data string (other whitespace would be escaped).
    #: (IO::Buffer, Integer, Integer) -> Integer
    def sp(b, i, e)
      i += 1 while i < e && b.get_value(:U8, i) == 32
      i
    end

    # A \"-quoted name or value with no other escapes and plain ASCII:
    # answers the offset of its closing backslash, or -1.
    #: (IO::Buffer, Integer, Integer) -> Integer
    def inner_string_end(b, i, e)
      while i < e
        c = b.get_value(:U8, i)
        if c == 92
          return i + 1 < e && b.get_value(:U8, i + 1) == 34 ? i : -1
        end
        return -1 if c >= 128 || c < 32 || c == 34 # a bare quote ends the data string
        i += 1
      end
      -1
    end

    # The data string from just after its opening quote, still escaped: a
    # flat object whose quotes appear as \". Fills @data and @action and
    # answers the offset just past the string's closing quote (-1: not a
    # shape this scanner takes).
    #: (IO::Buffer, Integer, Integer) -> Integer
    def data_object(b, p, e)
      i = p
      i = sp(b, i, e) if i < e && b.get_value(:U8, i) == 32
      return -1 unless i < e && b.get_value(:U8, i) == 123
      h = CableScanner.table
      i += 1
      i = sp(b, i, e) if i < e && b.get_value(:U8, i) == 32
      if i < e && b.get_value(:U8, i) == 125
        i += 1
      else
        while true
          # key: \"name\"
          return -1 unless i + 1 < e && b.get_value(:U8, i) == 92 && b.get_value(:U8, i + 1) == 34
          ks = i + 2
          i = inner_string_end(b, ks, e)
          return -1 if i < 0
          k = key(b, ks, i - ks)
          return -1 if h.size >= 64 # many keys: the generic path, which limits them
          i += 2
          i = sp(b, i, e) if i < e && b.get_value(:U8, i) == 32
          return -1 unless i < e && b.get_value(:U8, i) == 58
          i += 1
          i = sp(b, i, e) if i < e && b.get_value(:U8, i) == 32
          return -1 unless i < e
          c = b.get_value(:U8, i)
          if c == 92 # a string
            return -1 unless i + 1 < e && b.get_value(:U8, i + 1) == 34
            vs = i + 2
            i = inner_string_end(b, vs, e)
            return -1 if i < 0
            h[k] = b.get_string(vs, i - vs).force_encoding(Encoding::UTF_8)
            i += 2
          elsif c == 45 || (c >= 48 && c <= 57) # an integer
            neg = c == 45
            i += 1 if neg
            ds = i
            while i < e
              d = b.get_value(:U8, i)
              break unless d >= 48 && d <= 57
              i += 1
            end
            nd = i - ds
            return -1 if nd == 0 || nd > 19 || (nd > 1 && b.get_value(:U8, ds) == 48)
            # (String#to_i, not a digit loop: Spinel types a value grown
            # n * 10 + d in a loop as a Bignum.) 19 digits fit only up to
            # 2**63 - 1; same-length digit strings compare as numbers.
            digits = b.get_string(ds, nd)
            return -1 if nd == 19 && digits > "9223372036854775807"
            n = digits.to_i
            if i < e
              d = b.get_value(:U8, i)
              return -1 if d == 46 || d == 101 || d == 69 # a float: the generic path
            end
            h[k] = neg ? -n : n
          elsif c == 116 && i + 3 < e && same?(b, i, 4, "true")
            h[k] = true
            i += 4
          elsif c == 102 && i + 4 < e && same?(b, i, 5, "false")
            h[k] = false
            i += 5
          elsif c == 110 && i + 3 < e && same?(b, i, 4, "null")
            h[k] = nil
            i += 4
          else
            return -1
          end
          i = sp(b, i, e) if i < e && b.get_value(:U8, i) == 32
          return -1 unless i < e
          c = b.get_value(:U8, i)
          i += 1
          if c == 44
            i = sp(b, i, e) if i < e && b.get_value(:U8, i) == 32
            next
          end
          return -1 unless c == 125
          break
        end
      end
      i = sp(b, i, e) if i < e && b.get_value(:U8, i) == 32
      return -1 unless i < e && b.get_value(:U8, i) == 34 # the data string's closing quote
      a = h["action"]
      if a.nil?
        @action = ""
      elsif a.is_a?(String)
        @action = a
      else
        return -1 # data["action"].to_s: the generic path
      end
      @data = h
      i + 1
    end
  end
end
