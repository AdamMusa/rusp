# Rusp::HTTP -- a small outbound HTTP/1.1 client, for webhooks, push services and APIs.
#
#   res = Rusp::HTTP.get("https://api.example.com/items", headers: { "Authorization" => "Bearer x" })
#   res.status        # => 200
#   res.ok?           # => true (2xx)
#   res.json          # => parsed body
#   res["content-type"]
#   Rusp::HTTP.post(url, json: { "event" => "paid" }, timeout: 5)
#   Rusp::HTTP.post(url, form: { "a" => "1" })
#   Rusp::HTTP.put(url, body: bytes, headers: { "Content-Type" => "image/png" })
#   Rusp::HTTP.delete(url)
#
# HTTPS goes through Rusp's own TLS client (rusp/tls: TLS 1.3, or 1.2
# with ECDHE and AES-GCM; X25519 or P-256; the server's certificate chain verified
# against the system trust store, hostname and validity dates checked).
# Sockets are Rusp's own (rusp/net). Redirects
# are followed (up to `redirects:`, default 5): 303 (and 301/302 after a
# POST) become a GET without a body, 307/308 keep method and body, and an
# Authorization header is not carried to another host. `timeout:` (seconds,
# default 10) bounds connecting and each wait for data. Failures raise
# Rusp::HTTP::Error (Rusp::HTTP::TimeoutError for timeouts,
# Rusp::HTTP::ConnectionError for a refused or broken connection).
# `retries: 3` tries an idempotent request again after a timeout, a broken
# connection, a 429, 502, 503 or 504, with backoff (perform_retrying).
#
# Calls block the calling process, so from a web worker they hold up its
# event loop: call slow services from a background job. The client (and its
# TLS stack) is not part of the default framework, to keep binaries that
# do not call out small: `require "rusp/net/http_client"` (in config/app.rb)
# where it is used.
require_relative "../support/json"
require_relative "tcp_client"
require_relative "tls"

module Rusp
  class HTTPResponse
    attr_reader :status #: Integer
    attr_reader :headers #: Hash[String, String]
    attr_reader :body #: String
    attr_reader :url #: String

    #: (Integer, Hash[String, String], String, String) -> void
    def initialize(status, headers, body, url)
      @status = status
      @headers = headers
      @body = body
      @url = url
    end

    def [](name)
      @headers[name.to_s.downcase]
    end

    def ok?;            @status >= 200 && @status < 300; end
    def success?;       ok?; end
    def redirect?;      @status >= 300 && @status < 400; end
    def client_error?;  @status >= 400 && @status < 500; end
    def server_error?;  @status >= 500; end
    def content_type;   @headers["content-type"].to_s; end

    def json
      JSON.parse(@body)
    end

    def to_s
      @body
    end
  end

  # Rusp::HTTP.public_only = true: refuse to talk to loopback, private,
  # link-local (cloud metadata, 169.254.169.254), CGNAT and unspecified
  # addresses -- checked on the connected socket, so every redirect and
  # every DNS answer is covered. For fetching URLs users supply (webhooks,
  # link previews): server-side request forgery. Off by default (an app's
  # own services are often local).
  $rusp_http_public_only = ENV["RUSP_HTTP_PUBLIC_ONLY"] == "1"

  module HTTP
    class Error < Rusp::Error; end
    class TimeoutError < Error; end
    # The connection failed or broke (refused, reset, unreachable): the
    # request may be retried (retries:).
    class ConnectionError < Error; end

    def self.public_only=(v)
      $rusp_http_public_only = v == true
    end

    # Is the connected peer of fd a public address?
    #: (Integer) -> bool
    def self.public_peer?(fd)
      HTTPNative.rusp_peer_public(fd) == 1
    end

    def self.get(url, headers: nil, timeout: 10, redirects: 5, retries: 0)
      HTTP.request("GET", url, headers: headers, timeout: timeout, redirects: redirects, retries: retries)
    end

    def self.head(url, headers: nil, timeout: 10, redirects: 5, retries: 0)
      HTTP.request("HEAD", url, headers: headers, timeout: timeout, redirects: redirects, retries: retries)
    end

    def self.post(url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5, retries: 0)
      HTTP.request("POST", url, json: json, form: form, body: body, headers: headers, timeout: timeout, redirects: redirects, retries: retries)
    end

    def self.put(url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5, retries: 0)
      HTTP.request("PUT", url, json: json, form: form, body: body, headers: headers, timeout: timeout, redirects: redirects, retries: retries)
    end

    def self.patch(url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5, retries: 0)
      HTTP.request("PATCH", url, json: json, form: form, body: body, headers: headers, timeout: timeout, redirects: redirects, retries: retries)
    end

    def self.delete(url, json: nil, headers: nil, timeout: 10, redirects: 5, retries: 0)
      HTTP.request("DELETE", url, json: json, headers: headers, timeout: timeout, redirects: redirects, retries: retries)
    end

    def self.request(verb, url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5, retries: 0)
      hdrs = Params.table
      headers.each { |k, v| hdrs[k.to_s] = v.to_s } if headers
      payload = ""
      if !json.nil?
        payload = JSON.generate(json)
        hdrs["Content-Type"] = "application/json" unless HTTP.header?(hdrs, "content-type")
        hdrs["Accept"] = "application/json" unless HTTP.header?(hdrs, "accept")
      elsif !form.nil?
        payload = form.map { |k, v| Params.escape(k.to_s) + "=" + Params.escape(v.to_s) }.join("&")
        hdrs["Content-Type"] = "application/x-www-form-urlencoded" unless HTTP.header?(hdrs, "content-type")
      elsif !body.nil?
        payload = body.to_s
      end
      HTTP.perform_retrying(verb, url.to_s, hdrs, payload, timeout.to_f, redirects.to_i, retries.to_i)
    end

    # retries: n tries a failed request again up to n times, after 0.25,
    # 0.5, 1 ... s (with jitter, at most 30 s; a 429's or 503's Retry-After
    # in seconds when it gives one, up to the same cap). Retried: a timeout,
    # a connection refused or broken, and the answers 429, 502, 503 and 504
    # -- for GET, HEAD, PUT, DELETE and OPTIONS, and for any request that
    # carries an Idempotency-Key header (a POST without one could act twice).
    #: (String, String, Hash[String, String], String, Float, Integer, Integer) -> Rusp::HTTPResponse
    def self.perform_retrying(verb, url, hdrs, payload, timeout, redirects, retries)
      return HTTP.perform(verb, url, hdrs, payload, timeout, redirects) if retries <= 0 || !HTTP.idempotent?(verb, hdrs)
      attempt = 0
      while true
        wait = 0.0
        begin
          res = HTTP.perform(verb, url, hdrs.dup, payload, timeout, redirects) # (a redirect edits its headers)
          code = res.status
          return res unless attempt < retries && (code == 429 || code == 502 || code == 503 || code == 504)
          wait = HTTP.retry_wait(attempt, res["retry-after"].to_s)
        rescue TimeoutError, ConnectionError => e
          raise e unless attempt < retries
          wait = HTTP.retry_wait(attempt, "")
        end
        attempt += 1
        Kernel.sleep(wait)
      end
    end

    #: (String, Hash[String, String]) -> bool
    def self.idempotent?(verb, hdrs)
      %w[GET HEAD PUT DELETE OPTIONS].include?(verb) || HTTP.header?(hdrs, "idempotency-key")
    end

    # Seconds before try attempt + 1.
    #: (Integer, String) -> Float
    def self.retry_wait(attempt, retry_after)
      if retry_after.match?(/\A\d+\z/)
        s = retry_after.to_f
        return s > 30.0 ? 30.0 : s
      end
      base = 0.25 * (2**attempt)
      base = 30.0 if base > 30.0
      base / 2 + rand * base / 2
    end

    #: (Hash[String, String], String) -> bool
    def self.header?(h, name)
      h.each_key { |k| return true if k.downcase == name }
      false
    end

    # [scheme, host, port, path+query] of an absolute http(s) URL.
    #: (String) -> Array[String]
    def self.split_url(url)
      # Control bytes (CR/LF would split the request line into new header
      # lines) and backslashes are refused outright.
      raise Error, "URL contains control characters or a backslash: #{url[0, 200].inspect}" if url.match?(/[\x00-\x1f\x7f\\]/)
      m = url.match(/\A(https?):\/\/(\[[^\]]+\]|[^\/:?#]+)(?::(\d+))?([^#]*)/i)
      raise Error, "not an http(s) URL: #{url[0, 200]}" if m.nil?
      scheme = m[1].to_s.downcase
      host = m[2].to_s
      port = m[3].to_s
      port = scheme == "https" ? "443" : "80" if port.empty?
      path = m[4].to_s
      # "http://evil.com:x@allowed.com/" connected to evil.com while URI
      # (an app's allow-list check) saw allowed.com: no userinfo, and the
      # authority must end where the path begins.
      if host.include?("@") || !(path.empty? || path.start_with?("/") || path.start_with?("?"))
        raise Error, "unsupported URL (userinfo or a malformed authority): #{url[0, 200]}"
      end
      path = "/" + path if path.empty? || path.start_with?("?")
      [scheme, host, port, path.gsub(" ", "%20")]
    end

    # A Location header against the URL that sent it.
    #: (String, String) -> String
    def self.resolve(base, location)
      return location if location.match?(/\A[a-zA-Z][a-zA-Z0-9+.\-]*:\/\//)
      parts = HTTP.split_url(base)
      origin = "#{parts[0]}://#{parts[1]}:#{parts[2]}"
      return parts[0] + ":" + location if location.start_with?("//")
      return origin + location if location.start_with?("/")
      dir = parts[3].split("?").first.to_s
      dir = dir[0, (dir.rindex("/") || 0) + 1].to_s
      origin + dir + location
    end

    def self.perform(verb, url, hdrs, payload, timeout, redirects)
      current = url
      method = verb
      body = payload
      hops = 0
      first = HTTP.split_url(url)
      first_origin = first[0] + "://" + first[1].downcase + ":" + first[2]
      while true
        res = HTTP.once(method, current, hdrs, body, timeout)
        loc = res["location"]
        code = res.status
        return res unless loc && [301, 302, 303, 307, 308].include?(code) && hops < redirects
        hops += 1
        nxt = HTTP.resolve(current, loc.to_s)
        if code == 303 || ((code == 301 || code == 302) && method != "GET" && method != "HEAD")
          method = "GET" unless method == "HEAD"
          body = ""
          hdrs.delete("Content-Type")
          hdrs.delete("content-type")
        end
        np = HTTP.split_url(nxt)
        # Never from https down to http (the redirect would carry the
        # request, and its answer, in clear).
        raise Error, "refusing a redirect from https to http (#{nxt[0, 200]})" if current.downcase.start_with?("https:") && np[0] == "http"
        if np[0] + "://" + np[1].downcase + ":" + np[2] != first_origin
          hdrs.delete("Authorization")
          hdrs.delete("authorization")
          hdrs.delete("Cookie")
          hdrs.delete("cookie")
        end
        current = nxt
      end
    end

    # One request on a fresh connection (Connection: close).
    def self.once(verb, url, hdrs, payload, timeout)
      parts = HTTP.split_url(url)
      scheme = parts[0]
      host = parts[1]
      port = parts[2].to_i
      path = parts[3]
      bare = host.start_with?("[") ? host[1, host.length - 2].to_s : host
      sock = begin
        TCPClient.connect(bare, port, timeout)
      rescue Net::TimeoutError => e
        raise TimeoutError, e.message
      rescue Net::Error => e
        raise ConnectionError, e.message
      end
      begin
        if $rusp_http_public_only && !HTTP.public_peer?(sock.fd)
          raise Error, "refusing to connect to a private or loopback address (#{host}); Rusp::HTTP.public_only = false allows it"
        end
        conn = if scheme == "https"
                 begin
                   TLS::Connection.handshake(sock, bare, TLS.trust_store)
                 rescue TLS::Error => e
                   raise Error, "TLS handshake with #{host} failed: #{e.message}"
                 end
               else
                 HTTP::Plain.new(sock)
               end
        hostline = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? host : "#{host}:#{port}"
        req = +"#{verb} #{path} HTTP/1.1\r\nHost: #{hostline}\r\n"
        req << "User-Agent: Rusp/#{Rusp::VERSION}\r\n" unless HTTP.header?(hdrs, "user-agent")
        req << "Accept: */*\r\n" unless HTTP.header?(hdrs, "accept")
        req << "Accept-Encoding: identity\r\nConnection: close\r\n"
        hdrs.each do |k, v|
          raise Error, "header #{k} contains a line break" if k.match?(/[\r\n:]/) || v.match?(/[\r\n]/)
          req << k << ": " << v << "\r\n"
        end
        req << "Content-Length: #{payload.bytesize}\r\n" if !payload.empty? || %w[POST PUT PATCH].include?(verb)
        req << "\r\n"
        sock.deadline_in(timeout)
        conn.write(req.b + payload.b)
        HTTP.read_response(conn, sock, verb, url, timeout)
      rescue Net::TimeoutError
        raise TimeoutError, "timed out waiting for the response"
      rescue Net::Error => e
        raise ConnectionError, "#{host}: #{e.message}"
      rescue TLS::Error => e
        raise Error, "TLS error from #{host}: #{e.message}"
      ensure
        sock.close
      end
    end

    # Plain TCP behind the same two calls as a TLS connection.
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
        @sock.read_some(16_384)
      end
    end

    # Reads until the response is complete (Content-Length, chunked, or
    # the server closing); each wait for data is bounded by `timeout`.
    # Response limits: a hostile server must not exhaust memory.
    MAX_RESPONSE_HEAD = 64 * 1024
    MAX_RESPONSE_BODY = (ENV["RUSP_HTTP_MAX_BODY"] || (64 * 1024 * 1024).to_s).to_i

    def self.read_response(conn, sock, verb, url, timeout)
      buf = "".b
      head_end = -1
      scan = 0 # where the search for the end of the head resumes
      cpos = -1 # the next chunk-size line of a chunked body (-1: not yet)
      status = 0
      headers = Params.table
      need = -1 # body bytes expected (-1: until close)
      chunked = false
      bodyless = false
      while true
        if head_end >= 0
          have = buf.bytesize - head_end - 4
          break if bodyless
          break if need >= 0 && have >= need
          if chunked
            cpos = head_end + 4 if cpos < 0
            cpos = HTTP.chunk_walk(buf, cpos)
            break if cpos == -2
          end
          raise Error, "response body from #{url} is over #{MAX_RESPONSE_BODY} bytes" if have > MAX_RESPONSE_BODY
        end
        sock.deadline_in(timeout)
        chunk = conn.read_some
        break if chunk.nil? # closed
        buf << chunk
        if head_end < 0
          head_end = buf.index("\r\n\r\n".b, scan) || -1
          if head_end < 0
            raise Error, "response head from #{url} is over #{MAX_RESPONSE_HEAD} bytes" if buf.bytesize > MAX_RESPONSE_HEAD
            scan = buf.bytesize > 3 ? buf.bytesize - 3 : 0
            next
          end
          head = buf.byteslice(0, head_end).to_s.force_encoding(Encoding::UTF_8)
          lines = head.split("\r\n")
          sl = lines.shift.to_s
          m = sl.match(/\AHTTP\/1\.[01] (\d{3})/)
          raise Error, "bad response from #{url}: #{sl[0, 80]}" if m.nil?
          status = m[1].to_s.to_i
          lines.each do |line|
            c = line.index(":")
            next if c.nil?
            k = line[0, c].to_s.strip.downcase
            v = line[(c + 1)..].to_s.strip
            headers[k] = headers.key?(k) ? headers[k] + (k == "set-cookie" ? "\n" : ", ") + v : v
          end
          if status == 100
            buf = buf.byteslice(head_end + 4, buf.bytesize - head_end - 4).to_s.b
            head_end = -1
            scan = 0
            headers = Params.table
            next
          end
          bodyless = verb == "HEAD" || status == 204 || status == 304 || status < 200
          chunked = headers["transfer-encoding"].to_s.downcase.include?("chunked")
          cl = headers["content-length"]
          need = cl.to_i if cl && !chunked && cl.match?(/\A\d{1,18}\z/)
          raise Error, "response body from #{url} is over #{MAX_RESPONSE_BODY} bytes" if need > MAX_RESPONSE_BODY
        end
      end
      raise Error, "connection closed before the response from #{url}" if head_end < 0
      raw = buf.byteslice(head_end + 4, buf.bytesize - head_end - 4).to_s
      body = if bodyless
               +"" # (a new String: force_encoding below changes it)
             elsif chunked
               raise Error, "truncated chunked response from #{url}" unless cpos == -2
               HTTP.dechunk(raw)
             elsif need >= 0
               raise Error, "truncated response body from #{url}" if raw.bytesize < need
               raw.byteslice(0, need).to_s
             else
               raw
             end
      HTTPResponse.new(status, headers, body.force_encoding(Encoding::UTF_8), url)
    end

    # The size of the chunk whose size line is buf[pos, nl): strict hex
    # (to_i(16) took "-6", and a negative size walked backwards forever).
    #: (String, Integer, Integer) -> Integer
    def self.chunk_size(buf, pos, nl)
      t = buf.byteslice(pos, nl - pos).to_s.split(";").first.to_s.strip
      raise Error, "bad chunk size in response: #{t[0, 20].inspect}" unless t.match?(/\A[0-9a-fA-F]{1,15}\z/)
      t.to_i(16)
    end

    # Walks the complete chunks from pos: the position of the next
    # chunk-size line not yet complete, or -2 when the last chunk and the
    # trailer are in. Resumable, so a body costs one walk, not one per read.
    #: (String, Integer) -> Integer
    def self.chunk_walk(buf, pos)
      len = buf.bytesize
      while true
        nl = buf.index("\r\n".b, pos)
        if nl.nil?
          raise Error, "chunk size line too long" if len - pos > 4096
          return pos
        end
        size = HTTP.chunk_size(buf, pos, nl)
        if size == 0
          return buf.index("\r\n\r\n".b, nl).nil? ? pos : -2
        end
        return pos if nl + 2 + size + 2 > len
        pos = nl + 2 + size + 2
      end
    end

    # (kept for callers of the old name)
    #: (String, Integer) -> bool
    def self.chunked_complete?(buf, off)
      HTTP.chunk_walk(buf, off) == -2
    end

    #: (String) -> String
    def self.dechunk(raw)
      out = "".b
      pos = 0
      while true
        nl = raw.index("\r\n".b, pos)
        break if nl.nil?
        size = HTTP.chunk_size(raw, pos, nl)
        break if size == 0
        out << raw.byteslice(nl + 2, size).to_s
        pos = nl + 2 + size + 2
      end
      out
    end
  end
end

module Rusp
  module HTTPNative
    ffi_source <<-C
      #include <sys/types.h>
      #include <sys/socket.h>
      #include <netinet/in.h>
      #include <string.h>
      #include <stdint.h>

      static int rusp_v4_private(uint32_t a) {
        uint8_t b0 = (uint8_t)(a >> 24), b1 = (uint8_t)(a >> 16), b2 = (uint8_t)(a >> 8);
        return b0 == 0 || b0 == 10 || b0 == 127 || (b0 == 169 && b1 == 254) || (b0 == 172 && (b1 & 0xf0) == 16) ||
               (b0 == 192 && b1 == 168) || (b0 == 100 && (b1 & 0xc0) == 64) || b0 >= 224 ||
               (b0 == 192 && b1 == 0 && (b2 == 0 || b2 == 2)) ||   /* IETF protocol assignments, TEST-NET-1 */
               (b0 == 198 && (b1 & 0xfe) == 18) ||                 /* benchmarking 198.18.0.0/15 */
               (b0 == 198 && b1 == 51 && b2 == 100) || (b0 == 203 && b1 == 0 && b2 == 113); /* TEST-NET-2, -3 */
      }
      static uint32_t rusp_v4_at(const uint8_t *b) {
        return ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
      }

      /* 1 when the IPv6 address b[16] is public. Forms that carry an IPv4
         address are judged by it: a NAT64 or 6to4 gateway, or a stack that
         routes ::a.b.c.d, delivers to that address (64:ff9b::10.0.0.1 is
         10.0.0.1 behind DNS64). */
      static int rusp_v6_public(const uint8_t *b) {
        static const uint8_t mapped[12] = {0,0,0,0,0,0,0,0,0,0,0xff,0xff};
        static const uint8_t nat64[12] = {0,0x64,0xff,0x9b,0,0,0,0,0,0,0,0};
        static const uint8_t zero[12] = {0};
        if (memcmp(b, mapped, 12) == 0 || memcmp(b, nat64, 12) == 0 || memcmp(b, zero, 12) == 0)
          return !rusp_v4_private(rusp_v4_at(b + 12));   /* ::ffff:a.b.c.d, 64:ff9b::/96, ::a.b.c.d (:: and ::1 too) */
        if (b[0] == 0x20 && b[1] == 0x02) return !rusp_v4_private(rusp_v4_at(b + 2)); /* 2002::/16 6to4 */
        if (b[0] == 0 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b[4] == 0 && b[5] == 1) return 0; /* 64:ff9b:1::/48 local NAT64 */
        if (b[0] == 0x20 && b[1] == 0x01 && ((b[2] == 0 && b[3] == 0) || (b[2] == 0x0d && b[3] == 0xb8))) return 0; /* Teredo, documentation */
        if (b[0] == 0x01 && b[1] == 0 && b[2] == 0 && b[3] == 0 && b[4] == 0 && b[5] == 0 && b[6] == 0 && b[7] == 0) return 0; /* 100::/64 discard */
        if ((b[0] & 0xfe) == 0xfc) return 0;        /* fc00::/7 unique local */
        if (b[0] == 0xfe && (b[1] & 0x80) == 0x80) return 0; /* fe80::/10 link local, fec0::/10 site local */
        if (b[0] == 0xff) return 0;                 /* multicast */
        return 1;
      }

      /* 1 when fd's peer is a public address, 0 otherwise (or unknown). */
      intptr_t rusp_peer_public(intptr_t fd) {
        struct sockaddr_storage ss; socklen_t n = sizeof ss;
        memset(&ss, 0, sizeof ss);
        if (getpeername((int)fd, (struct sockaddr *)&ss, &n) < 0) return 0;
        if (ss.ss_family == AF_INET) {
          struct sockaddr_in *a = (struct sockaddr_in *)&ss;
          return !rusp_v4_private(ntohl(a->sin_addr.s_addr));
        }
        if (ss.ss_family == AF_INET6) return rusp_v6_public(((struct sockaddr_in6 *)&ss)->sin6_addr.s6_addr);
        return 0;
      }

      /* The same judgment of a raw address, 4 or 16 bytes (tests). */
      intptr_t rusp_ip_public(const char *a, intptr_t n) {
        if (n == 4) return !rusp_v4_private(rusp_v4_at((const uint8_t *)a));
        if (n == 16) return rusp_v6_public((const uint8_t *)a);
        return 0;
      }
    C

    ffi_func :rusp_peer_public, [:long], :long
    ffi_func :rusp_ip_public, [:str, :long], :long
  end
end
