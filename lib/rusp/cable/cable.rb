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
# writes plain Ruby (tmp/rusp/channels.rb): the registry of channel classes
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
require_relative "sockets"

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

  # Whether the app's connection class has a `connect` of its own. Without
  # one there is nothing of the app's to run at an upgrade, and the C side
  # answers the handshake (EventLoop#ws_fast).
  #: () -> bool
  def self.cable_connects?
    f = $rusp_connection_factory
    return false if f.nil?
    f.call.rusp_connects?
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
    attr_accessor :cid   #: Integer
    # The channel object every subscription with this identifier shares
    # when its class holds no state of its own (Channel#rusp_stateless?).
    attr_accessor :shared #: Rusp::Channel?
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
      @cid = 0 # its id on the C side (Rusp::WsNative), set by EventLoop#cable_ident
      @shared = nil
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

  # What a CableConnection holds only some of the time: identifiers,
  # cookies and session. Allocated on first use.
  class CableConnectionExtra
    attr_accessor :identifiers #: Hash[String, untyped]?
    attr_accessor :cookies #: Rusp::Cookies?
    attr_accessor :session #: Rusp::Session?

    def initialize
      @identifiers = nil
      @cookies = nil
      @session = nil
    end

    # Nothing left in it (it can go). (Not `empty?`: an untyped call of
    # that name elsewhere could bind to it.)
    #: () -> bool
    def rusp_unused?
      @identifiers.nil? && @cookies.nil? && @session.nil?
    end
  end

  # One WebSocket client, as an app sees it. The socket itself -- its
  # buffers, subscriptions and streams -- lives on the C side
  # (Rusp::WsNative), found by descriptor; this object holds what the
  # app's connection code set (identifiers) and a compact copy of the
  # upgrade request's target and headers, from which a request is rebuilt
  # if a channel asks.
  class CableConnection
    # @rbs @fd: Integer
    # @rbs @loop: Rusp::EventLoop?
    # @rbs @request: Rusp::Request?
    # @rbs @head: String?
    # @rbs @x: Rusp::CableConnectionExtra?
    # @rbs @closed: bool

    # Every field is set here, in one order (words first, the flag last),
    # so the object is a plain struct (no per-field bookkeeping).
    def initialize
      @fd = -1
      @loop = nil
      @request = nil
      @head = nil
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

    #: (Integer, Rusp::Request, Rusp::EventLoop) -> void
    def rusp_setup(fd, request, loop)
      @fd = fd
      @loop = loop
      @request = request
      @head = nil
      @closed = false
    end

    # This object now stands for socket fd (a connection that holds nothing
    # of its own serves every such socket of a loop: EventLoop#ws_conn).
    # Its request head stays on the C side until something asks for it.
    #: (Integer, Rusp::EventLoop) -> void
    def rusp_bind(fd, loop)
      @fd = fd
      @loop = loop
      @request = nil
      @head = nil
      @closed = false
    end

    # The request target and headers kept for this socket: its own, or the
    # copy the C side keeps with the socket (Rusp::WsNative).
    #: () -> String?
    def rusp_head
      h = @head
      return h if h
      l = @loop
      return nil if l.nil? || @fd < 0
      h = l.cable_head(@fd)
      return nil if h.empty?
      @head = h
      h
    end

    # Its class has a `connect` of its own (`rusp build` generates `false`
    # for an app's connection class without one; the plain CableConnection
    # has none).
    #: () -> bool
    def rusp_connects?
      !instance_of?(CableConnection)
    end

    # Its class gives its objects no state of their own (`rusp build`
    # generates `true` for an app's connection class whose source writes
    # no instance variable); with no identifiers set either, one object
    # serves every socket. The plain CableConnection is such a class.
    #: () -> bool
    def rusp_stateless?
      instance_of?(CableConnection)
    end

    # Nothing set by `connect` (identifiers, cookies, session).
    #: () -> bool
    def rusp_pristine?
      @x.nil?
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

    #: () -> Integer
    def fd
      @fd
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
      head = rusp_head.to_s
      nl = head.index("\n") || head.bytesize
      target = head[0, nl].to_s
      raw = head.byteslice(nl + 1, head.bytesize - nl - 1).to_s
      r = Request.new("GET", target, "HTTP/1.1", raw, 0, raw.bytesize, "", false)
      r.fd = @fd
      r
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
    # @rbs @rusp_presence_refs: Array[String]?

    # Every field is set here, in one order: a plain struct. (Its streams
    # are kept on the C side, by socket and identifier: Rusp::WsNative.)
    def initialize
      @connection = nil
      @ident = nil
      @params = nil
      @rejected = false
      @rusp_presence_refs = nil # Rusp::Presence entries of this subscription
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

    # Once per subscription, at each step of its life (never per message):
    # SUB_SETUP just before `subscribed`, SUB_READY right after it, SUB_END
    # when the subscription ends (unsubscribed, rejected or its socket
    # closed: EventLoop#cable_drop), after its streams stopped and before
    # `unsubscribed`. Empty here; rusp/presence redefines it.
    #: (Integer) -> void
    def rusp_subscription(step)
    end

    SUB_SETUP = 0
    SUB_READY = 1
    SUB_END = 2

    # Its class gives its objects no state of their own: no instance
    # variable written by its code (`rusp build` generates `true` for such
    # an app channel class). One object then serves every subscription
    # with the same identifier on a loop, re-pointed at the socket before
    # each callback, and an idle subscription is no Ruby object at all.
    #: () -> bool
    def rusp_stateless?
      false
    end

    # State a shared object took for one subscription (presence entries):
    # it becomes that subscription's own (EventLoop#cable_settle).
    #: () -> bool
    def rusp_held?
      r = @rusp_presence_refs
      !r.nil? && !r.empty?
    end

    # A shared object, before it runs for a subscription.
    def rusp_reset
      @rejected = false
      @rusp_presence_refs = nil
    end

    def reject
      @rejected = true
    end

    #: () -> bool
    def rejected?; @rejected; end

    #: () -> Array[String]
    def streams
      connection.rusp_loop.cable_streams_of(self)
    end

    def stream_from(stream)
      connection.rusp_loop.cable_stream_from(self, stream.to_s)
    end

    # stream_for @room -> "Room:5"
    def stream_for(record)
      stream_from("#{record.class.name}:#{record.to_param}")
    end

    def stop_all_streams
      connection.rusp_loop.cable_stop_streams(self)
    end

    # Sends to this subscriber only (a String is sent as JSON text).
    def transmit(data)
      c = connection
      l = c.rusp_loop
      if data.is_a?(String)
        l.cable_send(c, rusp_ident, data)
        return
      end
      # A message's own data, untouched: framed on the C side straight from
      # the bytes the client sent (CableData).
      return if data.is_a?(CableData) && l.cable_send_view(c, rusp_ident, data)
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

    # The same with the message's data unparsed (a Rusp::CableData over its
    # bytes, valid while the action runs): `rusp build` generates the
    # override for the actions whose code reads `data` only by key or hands
    # it whole to transmit or Rusp.broadcast -- they run without a Hash.
    # False for any other action: the server then builds the Hash and calls
    # rusp_perform_action.
    #: (String, Rusp::CableData) -> bool
    def rusp_perform_view(action, data)
      false
    end

    # What the server calls for a message's view (rusp/presence wraps it,
    # as it wraps rusp_perform).
    #: (String, Rusp::CableData) -> bool
    def rusp_run_view(action, data)
      rusp_perform_view(action, data)
    end

    # `rusp build` generates the override: a `case` over the channel's
    # public methods (tmp/rusp/channels.rb). Unknown actions land in receive.
    def rusp_perform_action(action, data)
      receive(data)
    end

    # A broadcast this subscription hears in Ruby (EventLoop#cable_route),
    # as a String => String table, at the end of the event loop's pass
    # (rusp/view/live's channel runs the view's handle_info).
    #: (Hash[String, String]) -> void
    def rusp_heard(info)
    end

    # Messages without a matching action land here.
    def receive(data)
      Rusp.log("#{self.class.name}: no action #{data["action"].inspect}")
    end
  end

  # A message's data as a channel action reads it. In the common case a
  # view of the message's bytes, which CableScanner checked and located:
  # `data["key"]` decodes one value on the C side, and `transmit(data)` or
  # `Rusp.broadcast(stream, data)` frame the data straight from those bytes
  # (Rusp::WsNative), with no Hash and no String in between. A view lives
  # for the action that gets it; the event loop reuses it for the next
  # message, so only actions that cannot keep it get one
  # (Channel#rusp_perform_view). Otherwise it wraps the Hash a JSON parse
  # gave (CableData.wrap).
  class CableData
    # @rbs @buf: IO::Buffer?
    # @rbs @tok: IO::Buffer?
    # @rbs @ws: Integer
    # @rbs @table: Hash[String, untyped]?

    def initialize
      @buf = nil
      @tok = nil
      @ws = 0
      @table = nil
    end

    #: (Hash[String, untyped]) -> Rusp::CableData
    def self.wrap(table)
      d = CableData.new
      d.rusp_table = table
      d
    end

    #: (Hash[String, untyped]) -> void
    def rusp_table=(t)
      @table = t
    end

    # The message in b, as CableScanner#message left its tokens in tok.
    #: (IO::Buffer, IO::Buffer, Integer) -> void
    def rusp_view(b, tok, ws)
      @buf = b
      @tok = tok
      @ws = ws
      @table = nil
    end

    # The action returned: the bytes are the next message's from now on.
    def rusp_end
      @buf = nil
      @tok = nil
    end

    # A view (not a Hash)?
    #: () -> bool
    def rusp_view?
      !@buf.nil?
    end

    #: () -> IO::Buffer
    def rusp_buf
      b = @buf
      raise Error, "a message's data used after its action returned" if b.nil?
      b
    end

    #: () -> IO::Buffer
    def rusp_tok
      t = @tok
      raise Error, "a message's data used after its action returned" if t.nil?
      t
    end

    # The value of a key, as the Hash would answer it (Strings only: a
    # parsed object's keys are Strings).
    def [](key)
      return nil unless key.is_a?(String)
      t = @table
      return t[key] if t
      b = rusp_buf
      tok = rusp_tok
      o = WsNative.rusp_ws_dv_find(b, b.size, tok, key, key.bytesize)
      return nil if o < 0
      ty = tok.get_value(:s64, (o + 3) * 8)
      if ty == 0
        b.get_string(tok.get_value(:s64, (o + 4) * 8), tok.get_value(:s64, (o + 5) * 8)).force_encoding(Encoding::UTF_8)
      elsif ty == 1
        tok.get_value(:s64, (o + 4) * 8)
      elsif ty == 2
        true
      elsif ty == 3
        false
      end
    end

    #: (untyped) -> bool
    def key?(key)
      return false unless key.is_a?(String)
      t = @table
      return t.key?(key) if t
      b = rusp_buf
      WsNative.rusp_ws_dv_find(b, b.size, rusp_tok, key, key.bytesize) >= 0
    end

    # The Hash it stands for. (Not `to_h`: an untyped call of that name
    # elsewhere would bind to it.)
    #: () -> Hash[String, untyped]
    def rusp_hash
      t = @table
      return t if t
      h = CableScanner.table
      b = rusp_buf
      tok = rusp_tok
      n = tok.get_value(:s64, 16)
      j = 0
      while j < n
        o = 64 + j * 48
        k = b.get_string(tok.get_value(:s64, o + 8), tok.get_value(:s64, o + 16)).force_encoding(Encoding::UTF_8)
        vt = tok.get_value(:s64, o + 24)
        if vt == 0
          h[k] = b.get_string(tok.get_value(:s64, o + 32), tok.get_value(:s64, o + 40)).force_encoding(Encoding::UTF_8)
        elsif vt == 1
          h[k] = tok.get_value(:s64, o + 32)
        elsif vt == 2
          h[k] = true
        elsif vt == 3
          h[k] = false
        else
          h[k] = nil
        end
        j += 1
      end
      h
    end

    # As JSON.generate writes the Hash.
    #: () -> String
    def rusp_json
      t = @table
      return JSON.generate(t) if t
      b = rusp_buf
      WsNative.rusp_ws_view_json(@ws, b, b.size, rusp_tok, JSON.escape_html_entities? ? 1 : 0).force_encoding(Encoding::UTF_8)
    end

    #: () -> String
    def to_json
      rusp_json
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
    RequestLog.cable(7, s, "") if $rusp_rlog
    l = $rusp_loop
    # No subscriber on any worker (and no streaming action or other server
    # to tell): nothing to encode or deliver.
    return nil if l && !$rusp_live && !$rusp_cable_db && !l.listened?(s)
    if message.is_a?(CableData)
      # A message's own data, to this worker's subscribers alone: framed
      # once, on the C side, from the client's bytes.
      return nil if l && !$rusp_defer_broadcasts && !$rusp_live && !$rusp_cable_db && l.cable_deliver_view(s, message)
      payload = message.rusp_json
    else
      payload = JSON.generate(message)
    end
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
      bit = Hub.bit(stream)
      return if CableNative.rusp_hub_targets(base, me, bit) == 0
      rec = record(stream, payload)
      len = rec.bytesize
      j = 0
      while j < $rusp_hub_workers
        if CableNative.rusp_hub_wants(base, me, j, bit) == 1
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
    ffi_source <<-C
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

      static rusp_hub_hdr *rusp_hub_h(intptr_t base) { return (rusp_hub_hdr *)(intptr_t)base; }
      static rusp_hub_cons *rusp_hub_c(intptr_t base, intptr_t cons) {
        return (rusp_hub_cons *)((char *)(intptr_t)base + 64) + cons;
      }
      static rusp_hub_ring *rusp_hub_r(intptr_t base, intptr_t prod, intptr_t cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        return (rusp_hub_ring *)((char *)(intptr_t)base + 64 + 64 * h->ncons) + prod * h->ncons + cons;
      }
      static char *rusp_hub_d(intptr_t base, intptr_t prod, intptr_t cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        char *rings = (char *)(intptr_t)base + 64 + 64 * h->ncons + sizeof(rusp_hub_ring) * h->nprod * h->ncons;
        size_t off = (size_t)(prod * h->ncons + cons) * h->ring;
        return rings + ((size_t)(((uintptr_t)rings + 16383) & ~(uintptr_t)16383) - (size_t)(uintptr_t)rings) + off;
      }

      void *rusp_shared_map(const char *tag, size_t n, int *fresh); /* native.rb */
      intptr_t rusp_hub_create(intptr_t nprod, intptr_t ncons, intptr_t ring) {
        size_t meta = 64 + 64 * (size_t)ncons + sizeof(rusp_hub_ring) * (size_t)(nprod * ncons) + 16384;
        size_t total = meta + (size_t)(nprod * ncons) * (size_t)ring;
        int fresh = 1;
        void *p = rusp_shared_map("hub", total, &fresh);
        if (!p) return 0;
        if (!fresh) return (intptr_t)(intptr_t)p;
        rusp_hub_hdr *h = p;
        h->magic = 0x46616365744875ULL; h->nprod = (uint64_t)nprod; h->ncons = (uint64_t)ncons; h->ring = (uint64_t)ring;
        for (intptr_t i = 0; i < ncons; i++) rusp_hub_c((intptr_t)(intptr_t)p, i)->wake_fd = -1;
        return (intptr_t)(intptr_t)p;
      }

      intptr_t rusp_hub_set_wake(intptr_t base, intptr_t cons, intptr_t fd) { rusp_hub_c(base, cons)->wake_fd = (int32_t)fd; return 0; }
      intptr_t rusp_hub_set_alive(intptr_t base, intptr_t cons, intptr_t v) {
        __atomic_store_n(&rusp_hub_c(base, cons)->alive, (uint32_t)v, __ATOMIC_SEQ_CST); return 0;
      }
      intptr_t rusp_hub_alive(intptr_t base, intptr_t cons) { return __atomic_load_n(&rusp_hub_c(base, cons)->alive, __ATOMIC_ACQUIRE); }

      /* A stream name's bit in the consumers' filters (FNV-1a). */
      intptr_t rusp_hub_bit(const char *s) {
        uint64_t h = 1469598103934665603ULL;
        for (const unsigned char *p = (const unsigned char *)s; *p; p++) { h ^= *p; h *= 1099511628211ULL; }
        return (intptr_t)((h ^ (h >> 32)) & 255);
      }

      /* This consumer has subscribers for the stream whose bit is `bit`. */
      intptr_t rusp_hub_sub_add(intptr_t base, intptr_t cons, intptr_t bit) {
        rusp_hub_cons *c = rusp_hub_c(base, cons);
        __atomic_fetch_or(&c->bloom[(bit >> 6) & 3], 1ULL << (bit & 63), __ATOMIC_SEQ_CST);
        return 0;
      }

      /* Rebuilding a filter: rusp_hub_sub_stage(bit) for every stream still
         subscribed, between begin and commit (one consumer: its own loop). */
      static uint64_t rusp_hub_stage[4];
      intptr_t rusp_hub_sub_begin(void) { memset(rusp_hub_stage, 0, sizeof rusp_hub_stage); return 0; }
      intptr_t rusp_hub_sub_stage(intptr_t bit) { rusp_hub_stage[(bit >> 6) & 3] |= 1ULL << (bit & 63); return 0; }
      intptr_t rusp_hub_sub_commit(intptr_t base, intptr_t cons) {
        rusp_hub_cons *c = rusp_hub_c(base, cons);
        for (int i = 0; i < 4; i++) __atomic_store_n(&c->bloom[i], rusp_hub_stage[i], __ATOMIC_SEQ_CST);
        return 0;
      }

      /* Does consumer j, live and not `me`, want a record of a stream with
         bit `bit` (bit < 0: a framework record, which every live one takes)? */
      intptr_t rusp_hub_wants(intptr_t base, intptr_t me, intptr_t j, intptr_t bit) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        if (j < 0 || j >= (intptr_t)h->ncons || j == me) return 0;
        rusp_hub_cons *c = rusp_hub_c(base, j);
        if (!__atomic_load_n(&c->alive, __ATOMIC_ACQUIRE)) return 0;
        if (bit >= 0 && !(__atomic_load_n(&c->bloom[(bit >> 6) & 3], __ATOMIC_SEQ_CST) & (1ULL << (bit & 63)))) return 0;
        return 1;
      }

      /* How many consumers want it (rusp_hub_wants), over every consumer
         slot: a count, not a bit mask, so no slot past the 62nd is left out. */
      intptr_t rusp_hub_targets(intptr_t base, intptr_t me, intptr_t bit) {
        intptr_t n = (intptr_t)rusp_hub_h(base)->ncons, k = 0;
        for (intptr_t j = 0; j < n; j++) k += rusp_hub_wants(base, me, j, bit);
        return k;
      }

      /* Backpressure (EventLoop#bp_update): pad[0] of a consumer is 1 while
         its WebSockets have more queued than they are draining; producers
         hold the answers of requests that broadcast to it until it clears. */
      intptr_t rusp_hub_set_backlog(intptr_t base, intptr_t cons, intptr_t v) {
        __atomic_store_n(&rusp_hub_c(base, cons)->pad[0], (uint32_t)v, __ATOMIC_SEQ_CST);
        return 0;
      }

      /* 1 if a live consumer (other than `me`) that wants records of the
         stream with bit `bit` is backlogged. */
      intptr_t rusp_hub_backlogged(intptr_t base, intptr_t me, intptr_t bit) {
        intptr_t n = (intptr_t)rusp_hub_h(base)->ncons;
        for (intptr_t j = 0; j < n; j++)
          if (rusp_hub_wants(base, me, j, bit) && __atomic_load_n(&rusp_hub_c(base, j)->pad[0], __ATOMIC_ACQUIRE)) return 1;
        return 0;
      }

      /* Makes sure consumer `cons` looks at its rings soon. */
      intptr_t rusp_hub_wake(intptr_t base, intptr_t cons) {
        rusp_hub_cons *c = rusp_hub_c(base, cons);
        if (__atomic_exchange_n(&c->pending, 1, __ATOMIC_SEQ_CST)) return 0;
        if (c->wake_fd < 0) return 0;
        char x = 1;
        ssize_t w = write(c->wake_fd, &x, 1);
        (void)w;
        return 1;
      }

      /* The consumer is about to look: producers that publish from now on wake it again. */
      intptr_t rusp_hub_awake(intptr_t base, intptr_t cons) {
        __atomic_store_n(&rusp_hub_c(base, cons)->pending, 0, __ATOMIC_SEQ_CST);
        return 0;
      }

      /* Copies as much of s[off, len) as fits; answers the bytes taken. Wakes
         the consumer when anything was written; when not everything fit the
         ring is marked blocked, and the consumer wakes the producer once it
         has made room. */
      intptr_t rusp_hub_put(intptr_t base, intptr_t prod, intptr_t cons, const char *s, intptr_t off, intptr_t len) {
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
        return (intptr_t)n;
      }

      /* Copies up to cap waiting bytes of ring (prod -> cons) into buf. */
      intptr_t rusp_hub_get(intptr_t base, intptr_t cons, intptr_t prod, void *buf, intptr_t cap) {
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
            prod < (intptr_t)h->ncons)
          rusp_hub_wake(base, prod);
        return (intptr_t)n;
      }

      /* Producer `prod` starts afresh towards consumer `cons` (every
         consumer when cons < 0): what its ring holds up to the current head
         may end in half a record that will never be finished. */
      intptr_t rusp_hub_resync(intptr_t base, intptr_t prod, intptr_t cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        intptr_t from = cons < 0 ? 0 : cons, to = cons < 0 ? (intptr_t)h->ncons : cons + 1;
        for (intptr_t j = from; j < to; j++) {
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
      intptr_t rusp_hub_restarted(intptr_t base, intptr_t cons, intptr_t prod) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        rusp_hub_ring *r = rusp_hub_r(base, prod, cons);
        uint32_t e = __atomic_load_n(&r->epoch, __ATOMIC_SEQ_CST);
        if (e == r->seen) return 0;
        uint64_t sync = __atomic_load_n(&r->sync, __ATOMIC_SEQ_CST);
        if ((int64_t)(sync - r->tail) > 0) __atomic_store_n(&r->tail, sync, __ATOMIC_SEQ_CST);
        r->seen = e;
        if (__atomic_load_n(&r->blocked, __ATOMIC_SEQ_CST) && __atomic_exchange_n(&r->blocked, 0, __ATOMIC_SEQ_CST) &&
            prod < (intptr_t)h->ncons)
          rusp_hub_wake(base, prod);
        return 1;
      }

      /* Producer slots (workers, the job runner, the master, app children). */
      intptr_t rusp_hub_nprod(intptr_t base) { return (intptr_t)rusp_hub_h(base)->nprod; }

      /* A (re)started consumer: whatever its predecessor left unread is stale. */
      intptr_t rusp_hub_reset(intptr_t base, intptr_t cons) {
        rusp_hub_hdr *h = rusp_hub_h(base);
        for (intptr_t p = 0; p < (intptr_t)h->nprod; p++) {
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
      void *rusp_lazy_buf(void **slot, size_t n); /* native.rb */
      static char *rusp_hub_rd_p;
      const char *rusp_hub_get_bin(intptr_t base, intptr_t cons, intptr_t prod, intptr_t cap) {
        char *b = (char *)rusp_lazy_buf((void **)&rusp_hub_rd_p, 65536);
        if (cap > 65536) cap = 65536;
        intptr_t n = rusp_hub_get(base, cons, prod, b, cap);
        sp_ffi_bin_len = n > 0 ? (int)n : 0;
        return b;
      }

      /* ---- the cable message scanner, in C (Rusp::CableScanner#message) ----
         The same grammar as CableScanner#message_rb, decision for decision;
         see there. Results go into `tok` (int64 slots): [0] identifier
         offset, [1] its length, [2] data fields, [3] [4] the data string's
         bytes (offset, length; still escaped), [5] the action's key index
         (-1: not interned, -2: no action), [6] [7] its bytes, then 6 slots
         per field at 8 + 6j: key index (-1: not interned), key offset, key length, value
         type (0 string, 1 integer, 2 true, 3 false, 4 null), value (the
         integer, or the string's offset), string length. Keys are interned
         in `kt` (one table per scanner, mirrored by its @keys): an entry is
         a length byte and up to 39 bytes; new entries count only once the
         message is accepted. */
      #define RUSP_CS_KMAX 64
      #define RUSP_CS_KLEN 39
      typedef struct { int64_t count, prov; unsigned char k[RUSP_CS_KMAX][40]; } rusp_cs_keys;
      static inline intptr_t rusp_cs_ws(const unsigned char *b, intptr_t i, intptr_t e) {
        while (i < e) { unsigned char c = b[i]; if (!(c == 32 || c == 9 || c == 10 || c == 13)) break; i++; }
        return i;
      }
      static inline intptr_t rusp_cs_sp(const unsigned char *b, intptr_t i, intptr_t e) { while (i < e && b[i] == 32) i++; return i; }
      static inline int rusp_cs_same(const unsigned char *b, intptr_t p, intptr_t n, const char *s, intptr_t sn) {
        return n == sn && memcmp(b + p, s, (size_t)n) == 0;
      }
      static intptr_t rusp_cs_escape_end(const unsigned char *b, intptr_t i, intptr_t e) {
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
      static intptr_t rusp_cs_inner_end(const unsigned char *b, intptr_t i, intptr_t e) {
      #if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
        /* eight bytes at a time to the first that may end the string or
           refuse it (a backslash, a quote, a control byte, a non-ASCII
           one): the lowest flagged byte of each "has" test is exact */
        while (i + 8 <= e) {
          uint64_t x; memcpy(&x, b + i, 8);
          uint64_t q = x ^ 0x2222222222222222ULL, s = x ^ 0x5c5c5c5c5c5c5c5cULL;
          uint64_t m = (x & 0x8080808080808080ULL) |
                       ((x - 0x2020202020202020ULL) & ~x & 0x8080808080808080ULL) |
                       ((q - 0x0101010101010101ULL) & ~q & 0x8080808080808080ULL) |
                       ((s - 0x0101010101010101ULL) & ~s & 0x8080808080808080ULL);
          if (m) { i += __builtin_ctzll(m) >> 3; break; }
          i += 8;
        }
      #endif
        while (i < e) {
          unsigned char c = b[i];
          if (c == 92) return (i + 1 < e && b[i + 1] == 34) ? i : -1;
          if (c >= 128 || c < 32 || c == 34) return -1;
          i++;
        }
        return -1;
      }
      static intptr_t rusp_cs_key(rusp_cs_keys *kt, const unsigned char *b, intptr_t p, intptr_t n) {
        if (n > RUSP_CS_KLEN) return -1;
        for (intptr_t j = 0; j < kt->prov; j++)
          if (kt->k[j][0] == n && memcmp(kt->k[j] + 1, b + p, (size_t)n) == 0) return j;
        if (kt->prov >= RUSP_CS_KMAX) return -1;
        intptr_t j = kt->prov++;
        kt->k[j][0] = (unsigned char)n;
        memcpy(kt->k[j] + 1, b + p, (size_t)n);
        return j;
      }
      static intptr_t rusp_cs_data(const unsigned char *b, intptr_t p, intptr_t e, int64_t *tok, rusp_cs_keys *kt) {
        intptr_t i = p, nf = 0;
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
            intptr_t ks = i + 2;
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
              intptr_t vs = i + 2;
              i = rusp_cs_inner_end(b, vs, e);
              if (i < 0) return -1;
              f[3] = 0; f[4] = vs; f[5] = i - vs;
              i += 2;
            } else if (c == 45 || (c >= 48 && c <= 57)) {
              int neg = c == 45;
              if (neg) i++;
              intptr_t ds = i;
              while (i < e && b[i] >= 48 && b[i] <= 57) i++;
              intptr_t nd = i - ds;
              if (nd == 0 || nd > 19 || (nd > 1 && b[ds] == 48)) return -1;
              if (nd == 19 && memcmp(b + ds, "9223372036854775807", 19) > 0) return -1;
              if (i < e) { unsigned char d = b[i]; if (d == 46 || d == 101 || d == 69) return -1; }
              uint64_t v = 0;
              for (intptr_t k = ds; k < i; k++) v = v * 10 + (uint64_t)(b[k] - 48);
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
      intptr_t rusp_cable_scan(const void *buf, intptr_t p, intptr_t e, void *tokp, void *ktp) {
        const unsigned char *b = buf;
        int64_t *tok = tokp;
        rusp_cs_keys *kt = ktp;
        intptr_t i = p, dvs = 0, dve = 0;
        int cmd = 0, data = 0;
        kt->prov = kt->count;
        tok[0] = -1;
        if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
        if (!(i < e && b[i] == 123)) return 0;
        i++;
        for (;;) {
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          intptr_t ks = ++i;
          while (i < e) {
            unsigned char c = b[i];
            if (c == 34) break;
            if (c == 92 || c >= 128 || c < 32) return 0;
            i++;
          }
          if (!(i < e)) return 0;
          intptr_t kn = i - ks;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 58)) return 0;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          intptr_t vs = i + 1;
          if (rusp_cs_same(b, ks, kn, "data", 4)) {
            i = rusp_cs_data(b, vs, e, tok, kt);
            if (i < 0) return 0;
            dvs = vs; dve = i - 1;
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
            intptr_t vn = i - vs;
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
        /* the data's own bytes, and its action (the last one, as the Hash
           keeps it), interned with the keys */
        tok[3] = dvs; tok[4] = dve - dvs;
        tok[5] = -2; tok[6] = 0; tok[7] = 0;
        for (intptr_t j = tok[2] - 1; j >= 0; j--) {
          int64_t *f = tok + 8 + 6 * j;
          if (f[2] == 6 && memcmp(b + f[1], "action", 6) == 0) {
            if (f[3] != 0) return 0; /* data["action"].to_s: the generic path */
            tok[5] = rusp_cs_key(kt, b, f[4], f[5]); tok[6] = f[4]; tok[7] = f[5];
            break;
          }
        }
        kt->count = kt->prov;
        return 1;
      }

      /* A subscribe command, {"command":"subscribe","identifier":"..."}
         (the two keys in either order, nothing else; ASCII): 1 with the
         identifier's offset and length, still JSON-escaped, in tok[0..1]. */
      intptr_t rusp_cable_scan_sub(const void *buf, intptr_t p, intptr_t e, void *tokp) {
        const unsigned char *b = buf;
        int64_t *tok = tokp;
        intptr_t i = p;
        int cmd = 0;
        tok[0] = -1;
        if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
        if (!(i < e && b[i] == 123)) return 0;
        i++;
        for (;;) {
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          intptr_t ks = ++i;
          while (i < e && b[i] != 34) { if (b[i] == 92 || b[i] >= 128 || b[i] < 32) return 0; i++; }
          if (!(i < e)) return 0;
          intptr_t kn = i - ks;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 58)) return 0;
          i++;
          if (i < e && b[i] <= 32) i = rusp_cs_ws(b, i, e);
          if (!(i < e && b[i] == 34)) return 0;
          intptr_t vs = ++i;
          while (i < e) {
            unsigned char c = b[i];
            if (c == 34) break;
            if (c >= 128 || c < 32) return 0;
            if (c == 92) { i = rusp_cs_escape_end(b, i + 1, e); if (i < 0) return 0; }
            else i++;
          }
          if (!(i < e)) return 0;
          intptr_t vn = i - vs;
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
      intptr_t rusp_hub_head(const char *s, intptr_t off, intptr_t len) {
        intptr_t i = off, a = 0, b = 0, na = 0, nb = 0;
        while (i < len && s[i] >= '0' && s[i] <= '9' && na < 9) { a = a * 10 + (s[i] - '0'); i++; na++; }
        if (i >= len) return -1;
        if (s[i] != ':' || na == 0) return -2;
        i++;
        while (i < len && s[i] >= '0' && s[i] <= '9' && nb < 10) { b = b * 10 + (s[i] - '0'); i++; nb++; }
        if (i >= len) return -1;
        if (s[i] != 10 || nb == 0 || a >= (((intptr_t)1) << 24) || b >= (((intptr_t)1) << 32)) return -2;
        i++;
        return ((i - off) << 56) | (a << 32) | b;
      }

      intptr_t rusp_buf_eq(const void *buf, intptr_t off, const char *s, intptr_t n) {
        return memcmp((const char *)buf + off, s, (size_t)n) == 0;
      }

      /* WebSocket unmasking in place (WS.unmask): payload [p, p + n), key at m. */
      intptr_t rusp_ws_unmask(void *buf, intptr_t m, intptr_t p, intptr_t n) {
        unsigned char *b = buf;
        unsigned char key[4] = { b[m], b[m + 1], b[m + 2], b[m + 3] };
        uint32_t k32; memcpy(&k32, key, 4);
        uint64_t k64 = ((uint64_t)k32 << 32) | k32;
        intptr_t i = 0;
        for (; i + 8 <= n; i += 8) { uint64_t x; memcpy(&x, b + p + i, 8); x ^= k64; memcpy(b + p + i, &x, 8); }
        for (; i < n; i++) b[p + i] ^= key[i & 3];
        return 0;
      }

      /* A non-blocking, close-on-exec pipe: read end in the low 32 bits,
         write end above; -1 on failure. */
      intptr_t rusp_pipe2(void) {
        int fds[2];
        if (pipe(fds) < 0) return -1;
        for (int i = 0; i < 2; i++) { fcntl(fds[i], F_SETFL, O_NONBLOCK); fcntl(fds[i], F_SETFD, FD_CLOEXEC); }
        return (intptr_t)(((uint64_t)(uint32_t)fds[1] << 32) | (uint32_t)fds[0]);
      }

      intptr_t rusp_pipe(void *out) {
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
    ffi_func :rusp_hub_wants, [:long, :long, :long, :long], :long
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
    attr_reader :tok     #: IO::Buffer
    # The Hash message_rb (the interpreter's scanner) built.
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
    # scanner can take whole (then id_off/id_len and action are set, and
    # the data is in tok, or in a Hash under an interpreter). Compiled, the
    # bytes are scanned in C (CableNative.rusp_cable_scan, the grammar of
    # message_rb); the data Hash is built only if an action takes one
    # (table).
    #: (IO::Buffer, Integer, Integer) -> bool
    def message(b, p, e)
      return message_rb(b, p, e) if Native::INTERPRETED
      t = @tok
      kt = @ktab
      return false if CableNative.rusp_cable_scan(b, p, e, t, kt) != 1
      @id_off = t.get_value(:s64, 0)
      @id_len = t.get_value(:s64, 8)
      # the keys (and action names) the C table took with this message:
      # the same indexes here
      keys = @keys
      while keys.size < kt.get_value(:s64, 0)
        j = keys.size
        keys << kt.get_string(17 + j * 40, kt.get_value(:U8, 16 + j * 40)).force_encoding(Encoding::UTF_8).freeze
      end
      ai = t.get_value(:s64, 40)
      if ai == -2
        @action = ""
      elsif ai >= 0 && ai < keys.size
        @action = keys[ai]
      else
        @action = b.get_string(t.get_value(:s64, 48), t.get_value(:s64, 56)).force_encoding(Encoding::UTF_8)
      end
      true
    end

    # The data Hash of the message just scanned.
    #: (IO::Buffer) -> Hash[String, untyped]
    def table(b)
      return @data if Native::INTERPRETED
      t = @tok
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
      @data = h
      h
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
