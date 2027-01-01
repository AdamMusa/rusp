# Rusp::Redis -- a Redis client (RESP2 and RESP3) over Rusp's own sockets
# (rusp/net) and TLS client (rusp/tls), for the Redis cache store, the
# Redis cable adapter, the Redis job queue and the shared rate
# limiter, and for apps that talk to Redis themselves:
#
#   r = Rusp.redis                                  # REDIS_URL, one connection per process
#   r.call("SET", "greeting", "hello", "PX", 60_000) # => "OK"
#   r.call("GET", "greeting")                        # => "hello"
#   r.call("INCRBY", "hits", 5)                      # => 5
#   r.pipeline([["INCR", "a"], ["PEXPIRE", "a", "1000"], ["GET", "a"]])   # one round trip
#   r.get("k"); r.set("k", "v", px: 1000, nx: true); r.del("k"); r.publish("ch", "msg")
#   Rusp::Redis.new("rediss://user:secret@cache.internal:6380/2", timeout: 2.0, protocol: 3)
#
# URL: redis://[[user]:password@]host[:port][/db] or rediss:// for TLS
# (Rusp's TLS 1.3 client: the server's chain is verified against the
# system trust store, or the PEM bundle in REDIS_CA_FILE, and its name
# against the host). A password alone is AUTH <password>; a user and a
# password are an ACL login (AUTH <user> <password>). `protocol: 3`
# (or REDIS_PROTOCOL=3) asks for RESP3 with HELLO 3 and falls back to
# RESP2 when the server does not know HELLO (Redis < 6). Replies come back
# as Ruby values: simple and bulk strings as String (binary-safe, tagged
# UTF-8), integers as Integer, nil, arrays (and RESP3 sets and pushes) as
# Array, RESP3 maps as Hash (keys as Strings), doubles as Float, booleans.
# An error reply raises Rusp::Redis::CommandError from `call`; in a
# pipeline it is returned in its slot (as redis-rb does), so one failed
# command does not hide the others' answers.
#
# The reply parser is bounded: a bulk string larger than RUSP_REDIS_MAX_BULK
# (default 64 MiB), an aggregate of more than 1,048,576 elements, nesting
# deeper than 32 or a line over 64 KiB is a ProtocolError, and the
# connection is dropped. It is fuzzed under ASan+UBSan (test/fuzz/parsers.rb
# resp).
#
# Connections: one per process (`Rusp.redis`), made on first use and
# again after a fork (its pid is recorded). A connection that was closed
# while idle (server restart, idle timeout) is noticed before a command is
# sent and replaced. A connection that breaks after a command was sent is
# replaced and the command sent again only when it is idempotent (reads
# such as GET, MGET, EXISTS, TTL, SCAN, PING; `call_retry` marks your own);
# otherwise it raises Rusp::Redis::ConnectionError, since the command may
# have run. `timeout:` (seconds, default 5, REDIS_TIMEOUT) bounds connecting
# and each wait for a reply (TimeoutError).
#
# Every call blocks the calling worker until Redis answers (a fraction of a
# millisecond on a local network). With RUSP_THREADS > 1 the per-process
# connection is shared under Rusp.synchronize. Only apps that use Redis
# (`Rusp.cache_store = :redis`, `Rusp.cable_adapter :redis`,
# `Rusp.job_queue :redis`, `Rusp.rate_limit_store :redis`, or
# Rusp::Redis / Rusp.redis in their code) compile this file.
# (core: net/tcp_client, net/tls, support/json -- the manifest's needs)

module Rusp
  class Redis
    class Error < Rusp::Error; end
    class ConnectionError < Error; end
    class TimeoutError < ConnectionError; end
    class ProtocolError < Error; end
    class CommandError < Error; end

    MAX_DEPTH = 32
    MAX_ELEMS = 1_048_576
    MAX_LINE = 65_536

    # Commands that may be sent again after the connection broke mid-reply.
    IDEMPOTENT = %w[GET MGET EXISTS TTL PTTL TYPE STRLEN SCAN HGET HGETALL HMGET HEXISTS HLEN LRANGE LLEN SMEMBERS SISMEMBER
                    SCARD ZRANGE ZRANGEBYSCORE ZSCORE ZCARD ZCOUNT PING ECHO DBSIZE INFO SELECT AUTH HELLO GETRANGE KEYS]

    # ---- the reply parser (RESP2 + RESP3) -------------------------------------------------

    # Incremental: feed it bytes as they arrive; `read_one` answers whether
    # a complete reply is buffered, and leaves it in `value`. Pure Ruby
    # over a String, so it can be fuzzed without a socket.
    class Parser
      attr_reader :value #: untyped

      # @rbs @buf: String
      # @rbs @i: Integer
      # @rbs @short: bool
      # @rbs @max_bulk: Integer

      #: (?Integer) -> void
      def initialize(max_bulk = 0)
        @buf = "".b
        @i = 0
        @short = false
        @value = nil
        mb = max_bulk
        mb = (ENV["RUSP_REDIS_MAX_BULK"] || (64 * 1024 * 1024).to_s).to_i if mb <= 0
        @max_bulk = mb
      end

      #: (String) -> void
      def feed(data)
        if @i > 0 && (@i >= @buf.bytesize || @i > 65_536)
          @buf = @buf.byteslice(@i, @buf.bytesize - @i).to_s.b
          @i = 0
        end
        @buf << data.b
        nil
      end

      # Bytes received but not yet parsed into a reply.
      #: () -> bool
      def pending?
        @i < @buf.bytesize
      end

      #: () -> void
      def reset
        @buf = "".b
        @i = 0
        @value = nil
        nil
      end

      # Is a complete reply buffered? (Then it is in #value and consumed.)
      # Raises ProtocolError on malformed input.
      #: () -> bool
      def read_one
        return false if @i >= @buf.bytesize
        save = @i
        @short = false
        v = parse_value(0)
        if @short
          @i = save
          @value = nil
          return false
        end
        @value = v
        true
      end

      #: () -> Array[untyped]
      def self.new_array
        []
      end

      #: () -> Hash[String, untyped]
      def self.new_hash
        {}
      end

      # A strict decimal integer (at most 18 digits: no overflow).
      #: (String) -> Integer
      def int_of(s)
        raise ProtocolError, "bad integer in reply: #{s[0, 30].inspect}" unless s.match?(/\A-?\d{1,18}\z/)
        s.to_i
      end

      # The bytes [start, start + len) as a String tagged UTF-8 (unchanged).
      #: (Integer, Integer) -> String
      def text(start, len)
        @buf.byteslice(start, len).to_s.force_encoding(Encoding::UTF_8)
      end

      #: (Integer) -> untyped
      def parse_value(depth)
        raise ProtocolError, "reply nested deeper than #{MAX_DEPTH}" if depth > MAX_DEPTH
        n = @buf.bytesize
        if @i >= n
          @short = true
          return nil
        end
        nl = @buf.index("\r\n".b, @i + 1)
        if nl.nil?
          raise ProtocolError, "reply line over #{MAX_LINE} bytes" if n - @i > MAX_LINE
          @short = true
          return nil
        end
        raise ProtocolError, "reply line over #{MAX_LINE} bytes" if nl - @i > MAX_LINE
        type = @buf.getbyte(@i).to_i
        line = @buf.byteslice(@i + 1, nl - @i - 1).to_s
        start = @i + 1
        llen = nl - @i - 1
        case type
        when 43 # + simple string
          @i = nl + 2
          text(start, llen)
        when 45 # - error
          @i = nl + 2
          CommandError.new(text(start, llen))
        when 58 # : integer
          v = int_of(line)
          @i = nl + 2
          v
        when 36, 61, 33 # $ bulk string, = verbatim string, ! blob error
          len = int_of(line)
          if len < 0
            raise ProtocolError, "negative length" unless len == -1 && type == 36
            @i = nl + 2
            return nil
          end
          raise ProtocolError, "bulk reply of #{len} bytes is over the limit (#{@max_bulk})" if len > @max_bulk
          if nl + 2 + len + 2 > n
            @short = true
            return nil
          end
          raise ProtocolError, "bulk reply not followed by CRLF" unless @buf.getbyte(nl + 2 + len) == 13 && @buf.getbyte(nl + 3 + len) == 10
          @i = nl + 2 + len + 2
          if type == 61
            return text(nl + 2 + 4, len - 4) if len >= 4 && @buf.getbyte(nl + 5) == 58
            return text(nl + 2, len)
          end
          s = text(nl + 2, len)
          return CommandError.new(s) if type == 33
          s
        when 42, 126, 62 # * array, ~ set, > push
          cnt = int_of(line)
          @i = nl + 2
          if cnt < 0
            raise ProtocolError, "negative length" unless cnt == -1 && type == 42
            return nil
          end
          raise ProtocolError, "aggregate of #{cnt} elements is over the limit" if cnt > MAX_ELEMS
          a = Parser.new_array
          k = 0
          while k < cnt
            v = parse_value(depth + 1)
            return nil if @short
            a << v
            k += 1
          end
          a
        when 37, 124 # % map, | attribute
          cnt = int_of(line)
          @i = nl + 2
          raise ProtocolError, "bad map length" if cnt < 0
          raise ProtocolError, "map of #{cnt} entries is over the limit" if cnt > MAX_ELEMS / 2
          h = Parser.new_hash
          k = 0
          while k < cnt
            key = parse_value(depth + 1)
            return nil if @short
            v = parse_value(depth + 1)
            return nil if @short
            h[Redis.key_text(key)] = v
            k += 1
          end
          return h if type == 37
          # An attribute precedes the reply it describes; dropped. One level
          # deeper: at the same depth, a run of attributes (4 bytes each from
          # a hostile server) recursed without a limit -- a native stack
          # overflow, the worker gone.
          parse_value(depth + 1)
        when 95 # _ null
          raise ProtocolError, "bad null" unless llen == 0
          @i = nl + 2
          nil
        when 35 # # boolean
          @i = nl + 2
          return true if line == "t"
          return false if line == "f"
          raise ProtocolError, "bad boolean"
        when 44 # , double
          raise ProtocolError, "bad double" unless line.match?(/\A[-+]?(\d{1,40}(\.\d{0,40})?([eE][-+]?\d{1,4})?|inf|nan)\z/)
          @i = nl + 2
          return line if line.end_with?("inf") || line.end_with?("nan")
          line.to_f
        when 40 # ( big number
          raise ProtocolError, "bad big number" unless line.match?(/\A-?\d{1,4096}\z/)
          @i = nl + 2
          text(start, llen)
        else
          raise ProtocolError, "unknown reply type #{type}"
        end
      end
    end

    # A map key as a String.
    #: (untyped) -> String
    def self.key_text(k)
      return k if k.is_a?(String)
      return "" if k.nil?
      k.to_s
    end

    # The RESP request for one command.
    #: (Array[String]) -> String
    def self.encode(args)
      out = "*#{args.size}\r\n".b
      args.each do |a|
        s = a.b
        out << "$" << s.bytesize.to_s << "\r\n" << s << "\r\n"
      end
      out
    end

    # Plain TCP behind the same calls as a TLS connection.
    class Plain
      # @rbs @sock: Rusp::TCPClient

      #: (Rusp::TCPClient) -> void
      def initialize(sock)
        @sock = sock
      end

      #: (String) -> void
      def write(data)
        @sock.write(data)
      end

      #: () -> String?
      def read_some
        @sock.read_some(65_536)
      end

      #: () -> void
      def close
        nil
      end
    end

    # ---- a connection ---------------------------------------------------------------------

    attr_reader :host #: String
    attr_reader :port #: Integer
    attr_reader :db #: Integer
    attr_reader :owner_pid #: Integer
    attr_reader :protocol #: Integer

    #: (?String, ?timeout: Float, ?protocol: Integer) -> void
    def initialize(url = "", timeout: 0.0, protocol: 0)
      u = url.to_s
      u = ENV["REDIS_URL"].to_s if u.empty?
      u = "redis://127.0.0.1:6379" if u.empty?
      m = u.match(/\A(rediss?):\/\/(?:([^:@\/]*)(?::([^@\/]*))?@)?(\[[^\]]+\]|[^:\/?]+)(?::(\d+))?(?:\/(\d*))?(?:\?.*)?\z/)
      raise ArgumentError, "bad Redis URL (redis://[user:password@]host[:port][/db] or rediss://...)" if m.nil?
      @tls = m[1].to_s == "rediss"
      @user = Redis.unescape(m[2].to_s)
      @password = Redis.unescape(m[3].to_s)
      # "redis://secret@host" is a password, as redis-rb reads it.
      if @password.empty? && !@user.empty? && !u.include?(@user + ":")
        @password = @user
        @user = ""
      end
      h = m[4].to_s
      @host = h.start_with?("[") ? h[1, h.length - 2].to_s : h
      @port = m[5].to_s.empty? ? 6379 : m[5].to_s.to_i
      @db = m[6].to_s.empty? ? 0 : m[6].to_s.to_i
      t = timeout.to_f
      t = (ENV["REDIS_TIMEOUT"] || "5").to_f if t <= 0
      @timeout = t <= 0 ? 5.0 : t
      pr = protocol
      pr = (ENV["REDIS_PROTOCOL"] || "2").to_i if pr == 0
      @want_protocol = pr == 3 ? 3 : 2
      @protocol = 2
      @sock = nil
      @conn = nil
      @parser = Parser.new
      @owner_pid = Native.rusp_getpid
    end

    # %XX in a URL's userinfo.
    #: (String) -> String
    def self.unescape(s)
      return s unless s.include?("%")
      s.gsub(/%([0-9a-fA-F]{2})/) { $1.to_s.to_i(16).chr }
    end

    #: () -> bool
    def tls?
      @tls
    end

    #: () -> bool
    def connected?
      !@sock.nil?
    end

    # The socket's descriptor (-1 when not connected).
    #: () -> Integer
    def fd
      s = @sock
      s.nil? ? -1 : s.fd
    end

    #: () -> Float
    def timeout
      @timeout
    end

    # The trust store for rediss:// (REDIS_CA_FILE, else the system's).
    #: () -> Rusp::X509::TrustStore
    def trust_store
      ca = ENV["REDIS_CA_FILE"].to_s
      return TLS.trust_store if ca.empty?
      st = X509::TrustStore.new
      st.add_pem(File.read(ca))
      st
    end

    # Connects, logs in, selects the database.
    #: () -> void
    def connect
      close
      begin
        sock = TCPClient.connect(@host, @port, @timeout)
      rescue Net::TimeoutError => e
        raise TimeoutError, "Redis #{@host}:#{@port}: #{e.message}"
      rescue Net::Error => e
        raise ConnectionError, "Redis #{@host}:#{@port}: #{e.message}"
      end
      @sock = sock
      @parser.reset
      begin
        if @tls
          begin
            @conn = TLS::Connection.handshake(sock, @host, trust_store)
          rescue TLS::Error => e
            raise ConnectionError, "Redis TLS handshake with #{@host} failed: #{e.message}"
          end
        else
          @conn = Plain.new(sock)
        end
        @protocol = 2
        hello_done = false
        if @want_protocol == 3
          hello = ["HELLO", "3"]
          unless @password.empty?
            hello << "AUTH"
            hello << (@user.empty? ? "default" : @user)
            hello << @password
          end
          r = round_trip(hello)
          if r.is_a?(CommandError)
            msg = r.message.to_s
            # Redis < 6 does not know HELLO: RESP2 and AUTH below.
            raise CommandError, "Redis: #{msg}" unless msg.include?("unknown command") || msg.start_with?("ERR") || msg.start_with?("NOPROTO")
            raise CommandError, "Redis: #{msg}" if msg.include?("WRONGPASS") || msg.include?("NOAUTH")
          else
            @protocol = 3
            hello_done = true
          end
        end
        if !hello_done && !@password.empty?
          r = @user.empty? ? round_trip(["AUTH", @password]) : round_trip(["AUTH", @user, @password])
          raise CommandError, "Redis AUTH failed: #{r.message}" if r.is_a?(CommandError)
        end
        if @db > 0
          r = round_trip(["SELECT", @db.to_s])
          raise CommandError, "Redis SELECT #{@db} failed: #{r.message}" if r.is_a?(CommandError)
        end
      rescue Error => e
        close
        raise e
      end
      nil
    end

    #: () -> void
    def close
      c = @conn
      s = @sock
      @conn = nil
      @sock = nil
      begin
        c.close unless c.nil?
      rescue StandardError
        nil
      end
      s.close unless s.nil?
      @parser.reset
      nil
    end

    #: (String) -> void
    def write_raw(data)
      c = @conn
      s = @sock
      raise ConnectionError, "Redis: not connected" if c.nil? || s.nil?
      s.deadline_in(@timeout)
      begin
        c.write(data)
      rescue Net::TimeoutError => e
        close
        raise TimeoutError, "Redis: #{e.message}"
      rescue Net::Error, TLS::Error => e
        close
        raise ConnectionError, "Redis: #{e.message}"
      end
      nil
    end

    # The next reply (an error reply as a CommandError value).
    #: () -> untyped
    def read_reply
      while true
        begin
          return @parser.value if @parser.read_one
        rescue ProtocolError => e
          close
          raise e
        end
        c = @conn
        s = @sock
        raise ConnectionError, "Redis: not connected" if c.nil? || s.nil?
        s.deadline_in(@timeout)
        chunk = nil
        begin
          chunk = c.read_some
        rescue Net::TimeoutError
          close
          raise TimeoutError, "Redis: timed out waiting for a reply from #{@host}:#{@port}"
        rescue Net::Error, TLS::Error => e
          close
          raise ConnectionError, "Redis: #{e.message}"
        end
        if chunk.nil?
          close
          raise ConnectionError, "Redis: #{@host}:#{@port} closed the connection"
        end
        @parser.feed(chunk)
      end
    end

    #: (Array[String]) -> untyped
    def round_trip(args)
      write_raw(Redis.encode(args))
      read_reply
    end

    # Connected, and not closed by the server while idle (checked before a
    # command is sent, so a restart costs a reconnect, not an error).
    #: () -> void
    def ensure_connected
      if @owner_pid != Native.rusp_getpid
        # a forked child must not share its parent's socket
        @sock = nil
        @conn = nil
        @parser.reset
        @owner_pid = Native.rusp_getpid
      end
      close if stale?
      connect if @sock.nil?
      nil
    end

    # Did the server close this idle connection? An idle RESP connection
    # never has input waiting, except, over TLS 1.3, the session tickets a
    # server sends after the handshake (read and dropped here).
    #: () -> bool
    def stale?
      s = @sock
      c = @conn
      return false if s.nil? || c.nil?
      return false unless RedisNative.rusp_redis_readable(s.fd) == 1 || (c.is_a?(TLS::Connection) && c.rusp_buffered?)
      return true unless @tls
      s.deadline_in(0.005)
      begin
        data = c.read_some
        return true if data.nil?
        true # application data nobody asked for: start afresh
      rescue Net::TimeoutError
        false # only a ticket
      rescue Net::Error, TLS::Error
        true
      end
    end

    # One command; an error reply raises CommandError.
    #: (*untyped) -> untyped
    def call(*args)
      call_argv(args.map { |a| a.to_s }, false)
    end

    # The same, sent again after a broken connection even if the command
    # is not on the idempotent list (you know it is safe to repeat).
    #: (*untyped) -> untyped
    def call_retry(*args)
      call_argv(args.map { |a| a.to_s }, true)
    end

    #: (Array[String], bool) -> untyped
    def call_argv(argv, retry_ok)
      raise ArgumentError, "Redis: empty command" if argv.empty?
      v = nil
      Rusp.synchronize do
        ensure_connected
        begin
          v = round_trip(argv)
        rescue ConnectionError => e
          raise e unless retry_ok || IDEMPOTENT.include?(argv[0].upcase)
          connect
          v = round_trip(argv)
        end
      end
      raise CommandError, v.message.to_s if v.is_a?(CommandError)
      v
    end

    # Several commands in one round trip: the replies in order, an error
    # reply as a CommandError value in its slot.
    #: (Array[Array[untyped]]) -> Array[untyped]
    def pipeline(commands)
      out = Parser.new_array
      return out if commands.empty?
      req = "".b
      commands.each { |c| req << Redis.encode(c.map { |a| a.to_s }) }
      Rusp.synchronize do
        ensure_connected
        write_raw(req)
        k = 0
        while k < commands.size
          out << read_reply
          k += 1
        end
      end
      out
    end

    # ---- conveniences ---------------------------------------------------------------------

    def ping;              call("PING"); end
    def get(key);          call("GET", key); end
    def del(*keys);        call_argv(["DEL"] + keys.map { |k| k.to_s }, false); end
    def exists?(key);      call("EXISTS", key).to_i > 0; end
    def incrby(key, by);   call("INCRBY", key, by).to_i; end
    def expire(key, s);    call("EXPIRE", key, s); end
    def ttl(key);          call("TTL", key).to_i; end
    def publish(ch, msg);  call("PUBLISH", ch, msg).to_i; end

    def set(key, value, px: 0, ex: 0, nx: false, xx: false)
      a = ["SET", key.to_s, value.to_s]
      if px.to_i > 0
        a << "PX"
        a << px.to_i.to_s
      end
      if ex.to_i > 0
        a << "EX"
        a << ex.to_i.to_s
      end
      a << "NX" if nx
      a << "XX" if xx
      call_argv(a, false)
    end

    # ---- pub/sub (a dedicated connection) ------------------------------------------------

    # Sends SUBSCRIBE without waiting (the confirmations arrive as pushes).
    #: (Array[String]) -> void
    def subscribe_async(channels)
      ensure_connected
      write_raw(Redis.encode(["SUBSCRIBE"] + channels))
      nil
    end

    # Without blocking: are bytes waiting on the socket (or decoded and
    # buffered)?
    #: () -> bool
    def readable?
      s = @sock
      return false if s.nil?
      return true if @parser.pending?
      c = @conn
      return true if c.is_a?(TLS::Connection) && c.rusp_buffered?
      RedisNative.rusp_redis_readable(s.fd) == 1
    end

    # Replies (pub/sub messages) that can be had without waiting more than
    # `wait` seconds for the rest of one already arriving. Raises
    # ConnectionError when the server went away.
    #: (Float) -> Array[untyped]
    def drain(wait)
      out = Parser.new_array
      guard = 0
      while guard < 1000
        guard += 1
        begin
          if @parser.read_one
            out << @parser.value
            next
          end
        rescue ProtocolError => e
          close
          raise e
        end
        break unless readable?
        c = @conn
        s = @sock
        break if c.nil? || s.nil?
        s.deadline_in(wait)
        chunk = nil
        begin
          chunk = c.read_some
        rescue Net::TimeoutError
          break
        rescue Net::Error, TLS::Error => e
          close
          raise ConnectionError, "Redis: #{e.message}"
        end
        if chunk.nil?
          close
          raise ConnectionError, "Redis: #{@host}:#{@port} closed the connection"
        end
        @parser.feed(chunk)
      end
      out
    end
  end

  # Is there decoded or undecoded TLS input buffered in the connection?
  module RedisNative
    ffi_source <<~C
      #include <poll.h>
      #include <errno.h>
      /* 1 when fd has input waiting (or was closed: a read will say so). */
      intptr_t rusp_redis_readable(intptr_t fd) {
        struct pollfd p; p.fd = (int)fd; p.events = POLLIN; p.revents = 0;
        for (;;) {
          int r = poll(&p, 1, 0);
          if (r < 0 && errno == EINTR) continue;
          return r > 0 ? 1 : 0;
        }
      }
    C
    ffi_func :rusp_redis_readable, [:long], :long
  end

  module TLS
    class Connection
      # Records already read from the socket but not yet decrypted
      # (rusp/net/redis: the pub/sub reader must not wait on a socket that
      # has nothing more to say while a message sits here).
      #: () -> bool
      def rusp_buffered?
        !@raw.empty?
      end
    end
  end

  @@rusp_redis = nil

  # The process's shared connection (REDIS_URL), re-made after a fork.
  #: () -> Rusp::Redis
  def self.redis
    r = @@rusp_redis
    return r if !r.nil? && r.owner_pid == Native.rusp_getpid
    r = Redis.new("")
    @@rusp_redis = r
    r
  end
end
