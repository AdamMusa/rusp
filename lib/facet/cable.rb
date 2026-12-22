# Facet::Cable -- WebSockets (RFC 6455) speaking the Action Cable protocol,
# so any frontend can use the stock `@rails/actioncable` client (or ~40
# lines of plain JS), whatever framework it is built with.
#
#   Facet.routes { cable "/cable" }
#
#   class ChatChannel < Facet::Channel
#     actions :speak                     # client-callable methods
#
#     def subscribed
#       reject unless params[:room]
#       stream_from "room:#{params[:room]}"
#     end
#
#     def speak(data)
#       Facet.broadcast("room:#{params[:room]}", { body: data["body"] })
#     end
#   end
#
#   Facet.broadcast("room:1", { body: "hi" })   # from anywhere: a controller,
#                                               # a job, another worker
#
# Broadcasts reach subscribers in every worker process: each worker is
# connected to the supervisor by a socket pair, and the supervisor relays.
# Optional `class ApplicationConnection < Facet::CableConnection` with a
# `connect` method authenticates connections (cookies, session, params).
require "digest"
require "base64"

module Facet
  CHANNEL_ACTIONS = {}
  WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  WS_MAX_MESSAGE = 1024 * 1024

  class UnauthorizedConnection < Error; end

  # One WebSocket client: its upgrade request and its subscriptions.
  class CableConnection
    attr_reader :fd, :request, :subscriptions
    attr_accessor :frag, :frag_op

    def self.facet_build
      new
    end

    def facet_setup(fd, request)
      @fd = fd
      @request = request
      @subscriptions = {}
      @identifiers = {}
      @frag = +""
      @frag_op = 0
      @cookies = nil
      @session = nil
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

    def [](k);      @identifiers[k.to_s]; end
    def []=(k, v);  @identifiers[k.to_s] = v; end

    def params
      Params.wrap(@request.query_params)
    end

    def cookies
      c = @cookies
      return c if c
      c = Cookies.new(@request, Response.new)
      @cookies = c
      c
    end

    def session
      s = @session
      return s if s
      s = Session.new(cookies)
      @session = s
      s
    end
  end

  class Channel
    attr_reader :params, :connection, :identifier, :ident_json

    # Methods a client may invoke with `perform("speak", {...})`. Spinel
    # resolves computed method names among the names a program spells
    # out, so they are listed (`facet build` writes this line for you).
    def self.actions(*names)
      list = (CHANNEL_ACTIONS[name.to_s] ||= [])
      names.each { |n| list << n.to_s unless list.include?(n.to_s) }
    end

    def self.facet_build
      new
    end

    def facet_setup(connection, identifier, params, loop)
      @connection = connection
      @identifier = identifier
      @ident_json = JSON.generate(identifier) # escaped once, reused for every frame
      @params = params
      @loop = loop
      @rejected = false
      @streams = []
      @allowed = Facet.channel_actions(self.class)
    end

    def subscribed;   end
    def unsubscribed; end

    def reject
      @rejected = true
    end

    def rejected?; @rejected; end
    def streams;   @streams; end

    def stream_from(stream)
      s = stream.to_s
      return if @streams.include?(s)
      @streams << s
      @loop.cable_subscribe(s, self)
    end

    # stream_for @room -> "Room:5"
    def stream_for(record)
      stream_from("#{record.class.name}:#{record.to_param}")
    end

    def stop_all_streams
      @streams.each { |s| @loop.cable_unsubscribe(s, self) }
      @streams = []
    end

    # Sends to this subscriber only.
    def transmit(data)
      @loop.cable_transmit(@connection, @ident_json, data.is_a?(String) ? data : JSON.generate(data))
    end

    def facet_perform(data)
      action = data["action"].to_s
      if @allowed.include?(action)
        send(action.to_sym, data)
      else
        receive(data)
      end
    end

    # Messages without a declared action land here.
    def receive(data)
      Facet.log("#{self.class.name}: no action #{data["action"].inspect} (declare it with `actions`)")
    end
  end

  module WS
    # Server -> client frame (never masked).
    #: (Integer, String) -> String
    def self.frame(opcode, payload)
      out = "".b
      out << (0x80 | opcode).chr
      n = payload.bytesize
      if n < 126
        out << n.chr
      elsif n < 65_536
        out << 126.chr << ((n >> 8) & 255).chr << (n & 255).chr
      else
        out << 127.chr
        sh = 56
        while sh >= 0
          out << ((n >> sh) & 255).chr
          sh -= 8
        end
      end
      out << (payload.frozen? ? payload.b : payload.force_encoding(Encoding::BINARY))
      out
    end

    def self.accept_key(key)
      Base64.strict_encode64(Digest::SHA1.digest(key + WS_GUID))
    end

    # The JSON envelope Action Cable clients expect for a broadcast.
    # `ident_json` is the identifier already JSON-escaped (cached per
    # subscription).
    def self.message_frame(ident_json, payload_json)
      frame(1, "{\"identifier\":" + ident_json + ",\"message\":" + payload_json + "}")
    end
  end

  # From anywhere: delivers to local subscribers and, through the
  # supervisor, to every other worker's.
  def self.broadcast(stream, message)
    payload = JSON.generate(message)
    Telemetry.cable(7, stream.to_s) if $facet_telemetry # telemetry hook
    l = $facet_loop
    if l
      # Other workers first, so they deliver while this one does.
      l.hub_publish(stream.to_s, payload)
      l.cable_deliver(stream.to_s, payload)
    else
      Hub.publish_blocking(stream.to_s, payload)
    end
    nil
  end

  # Records between a worker and the supervisor:
  #   "<stream bytes>:<payload bytes>\n<stream><payload>"
  module Hub
    def self.record(stream, payload)
      "#{stream.bytesize}:#{payload.bytesize}\n" + stream + payload
    end

    # For processes without an event loop (the job runner).
    def self.publish_blocking(stream, payload)
      fd = $facet_hub_fd
      return if fd.nil? || fd < 0
      rec = record(stream, payload)
      off = 0
      tries = 0
      while off < rec.bytesize
        w = Native.facet_write(fd, rec, off, rec.bytesize - off)
        if w < 0
          break if w == -2 || tries > 2000
          tries += 1
          sleep 0.001
        else
          off += w
        end
      end
    end

    # Splits complete records off the front of `buf`; answers the offset
    # consumed and yields (stream, payload, raw_record).
    def self.each_record(buf)
      off = 0
      len = buf.bytesize
      while off < len
        nl = buf.index("\n", off)
        break unless nl
        head = buf.byteslice(off, nl - off)
        colon = head.index(":")
        break unless colon
        sl = head[0, colon].to_i
        pl = head[(colon + 1)..].to_i
        total = nl + 1 + sl + pl
        break if total > len
        yield buf.byteslice(nl + 1, sl).force_encoding(Encoding::UTF_8),
              buf.byteslice(nl + 1 + sl, pl).force_encoding(Encoding::UTF_8), buf.byteslice(off, total - off)
        off = total
      end
      off
    end
  end

  CHANNEL_CLASSES = {}
  CHANNEL_ACTION_CACHE = {}

  # The actions a channel class (and its ancestors) declared, computed once.
  def self.channel_actions(klass)
    key = klass.name.to_s
    list = CHANNEL_ACTION_CACHE[key]
    return list if list
    list = []
    c = klass
    while c
      own = CHANNEL_ACTIONS[c.name.to_s]
      own.each { |a| list << a } if own
      c = c.superclass
    end
    CHANNEL_ACTION_CACHE[key] = list
    list
  end

  # "ChatChannel" -> the class, only if it is a Facet::Channel.
  def self.channel_class(name)
    return nil if name.empty?
    k = CHANNEL_CLASSES[name]
    return k if k
    k = begin
      Object.const_get(name)
    rescue NameError
      nil
    end
    return nil if k.nil?
    c = k
    ok = false
    while c
      ok = true if c.name.to_s == "Facet::Channel"
      c = c.superclass
    end
    return nil unless ok
    CHANNEL_CLASSES[name] = k
    k
  end
end
