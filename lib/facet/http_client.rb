# Facet::HTTP -- an outbound HTTP/1.1 client (Laravel's Http facade, Ruby's
# Net::HTTP made small), for webhooks, push services and APIs.
#
#   res = Facet::HTTP.get("https://api.example.com/items", headers: { "Authorization" => "Bearer x" })
#   res.status        # => 200
#   res.ok?           # => true (2xx)
#   res.json          # => parsed body
#   res["content-type"]
#   Facet::HTTP.post(url, json: { "event" => "paid" }, timeout: 5)
#   Facet::HTTP.post(url, form: { "a" => "1" })
#   Facet::HTTP.put(url, body: bytes, headers: { "Content-Type" => "image/png" })
#   Facet::HTTP.delete(url)
#
# HTTPS goes through Spinel's openssl package (OpenSSL::SSL::SSLSocket,
# peer and hostname verified against the system trust store). Redirects
# are followed (up to `redirects:`, default 5): 303 (and 301/302 after a
# POST) become a GET without a body, 307/308 keep method and body, and an
# Authorization header is not carried to another host. `timeout:` (seconds,
# default 10) bounds connecting and each wait for data. Failures raise
# Facet::HTTP::Error (Facet::HTTP::TimeoutError for timeouts).
#
# Calls block the calling process, so from a web worker they hold up its
# event loop: call slow services from a background job. Loading this file
# links OpenSSL, and with it Spinel's threaded runtime, which is why it is
# not part of the default framework: `require "facet/http_client"` (in
# config/app.rb) where it is used.
require "socket"
require "openssl"
require "json"

module Facet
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

  module HTTP
    class Error < Facet::Error; end
    class TimeoutError < Error; end

    def self.get(url, headers: nil, timeout: 10, redirects: 5)
      HTTP.request("GET", url, headers: headers, timeout: timeout, redirects: redirects)
    end

    def self.head(url, headers: nil, timeout: 10, redirects: 5)
      HTTP.request("HEAD", url, headers: headers, timeout: timeout, redirects: redirects)
    end

    def self.post(url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5)
      HTTP.request("POST", url, json: json, form: form, body: body, headers: headers, timeout: timeout, redirects: redirects)
    end

    def self.put(url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5)
      HTTP.request("PUT", url, json: json, form: form, body: body, headers: headers, timeout: timeout, redirects: redirects)
    end

    def self.patch(url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5)
      HTTP.request("PATCH", url, json: json, form: form, body: body, headers: headers, timeout: timeout, redirects: redirects)
    end

    def self.delete(url, json: nil, headers: nil, timeout: 10, redirects: 5)
      HTTP.request("DELETE", url, json: json, headers: headers, timeout: timeout, redirects: redirects)
    end

    def self.request(verb, url, json: nil, form: nil, body: nil, headers: nil, timeout: 10, redirects: 5)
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
      HTTP.perform(verb, url.to_s, hdrs, payload, timeout.to_f, redirects.to_i)
    end

    #: (Hash[String, String], String) -> bool
    def self.header?(h, name)
      h.each_key { |k| return true if k.downcase == name }
      false
    end

    # [scheme, host, port, path+query] of an absolute http(s) URL.
    #: (String) -> Array[String]
    def self.split_url(url)
      m = url.match(/\A(https?):\/\/(\[[^\]]+\]|[^\/:?#]+)(?::(\d+))?([^#]*)/i)
      raise Error, "not an http(s) URL: #{url[0, 200]}" if m.nil?
      scheme = m[1].to_s.downcase
      host = m[2].to_s
      port = m[3].to_s
      port = scheme == "https" ? "443" : "80" if port.empty?
      path = m[4].to_s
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
      first_host = HTTP.split_url(url)[1].downcase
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
        if HTTP.split_url(nxt)[1].downcase != first_host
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
      deadline = Time.now.to_f + timeout
      sock = begin
        TCPSocket.new(bare, port, connect_timeout: timeout)
      rescue SystemCallError, SocketError => e
        raise Error, "cannot connect to #{host}:#{port}: #{e.message}"
      end
      ssl = nil
      begin
        if scheme == "https"
          ctx = OpenSSL::SSL::SSLContext.new
          ctx.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER)
          s = OpenSSL::SSL::SSLSocket.new(sock, ctx)
          s.hostname = bare
          s.sync_close = true
          begin
            s.connect
            s.post_connection_check(bare)
          rescue OpenSSL::SSL::SSLError => e
            raise Error, "TLS handshake with #{host} failed: #{e.message}"
          end
          ssl = s
        end
        hostline = (scheme == "https" && port == 443) || (scheme == "http" && port == 80) ? host : "#{host}:#{port}"
        req = +"#{verb} #{path} HTTP/1.1\r\nHost: #{hostline}\r\n"
        req << "User-Agent: Facet/#{Facet::VERSION}\r\n" unless HTTP.header?(hdrs, "user-agent")
        req << "Accept: */*\r\n" unless HTTP.header?(hdrs, "accept")
        req << "Accept-Encoding: identity\r\nConnection: close\r\n"
        hdrs.each do |k, v|
          raise Error, "header #{k} contains a line break" if k.match?(/[\r\n:]/) || v.match?(/[\r\n]/)
          req << k << ": " << v << "\r\n"
        end
        req << "Content-Length: #{payload.bytesize}\r\n" if !payload.empty? || %w[POST PUT PATCH].include?(verb)
        req << "\r\n"
        wire = req.b + payload.b
        if ssl
          ssl.syswrite(wire)
        else
          sock.write(wire)
        end
        HTTP.read_response(sock, ssl, verb, url, deadline)
      ensure
        if ssl
          begin
            ssl.sysclose
          rescue StandardError
            nil
          end
        end
        begin
          sock.close unless sock.closed?
        rescue StandardError
          nil
        end
      end
    end

    # Reads until the response is complete (Content-Length, chunked, or
    # the server closing), waiting at most until `deadline` for data.
    def self.read_response(sock, ssl, verb, url, deadline)
      buf = "".b
      head_end = -1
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
          break if chunked && HTTP.chunked_complete?(buf, head_end + 4)
        end
        chunk = HTTP.read_some(sock, ssl, deadline)
        break if chunk.nil? # closed
        buf << chunk
        if head_end < 0
          head_end = buf.index("\r\n\r\n".b) || -1
          next if head_end < 0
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
            headers = Params.table
            next
          end
          bodyless = verb == "HEAD" || status == 204 || status == 304 || status < 200
          chunked = headers["transfer-encoding"].to_s.downcase.include?("chunked")
          cl = headers["content-length"]
          need = cl.to_i if cl && !chunked && cl.match?(/\A\d+\z/)
        end
      end
      raise Error, "connection closed before the response from #{url}" if head_end < 0
      raw = buf.byteslice(head_end + 4, buf.bytesize - head_end - 4).to_s
      body = if bodyless
               ""
             elsif chunked
               HTTP.dechunk(raw)
             elsif need >= 0
               raise Error, "truncated response body from #{url}" if raw.bytesize < need
               raw.byteslice(0, need).to_s
             else
               raw
             end
      HTTPResponse.new(status, headers, body.force_encoding(Encoding::UTF_8), url)
    end

    # nil when the peer closed the connection.
    def self.read_some(sock, ssl, deadline)
      if ssl.nil? || ssl.pending == 0
        left = deadline - Time.now.to_f
        raise TimeoutError, "timed out waiting for the response" if left <= 0
        ready = IO.select([sock], nil, nil, left)
        raise TimeoutError, "timed out waiting for the response" if ready.nil?
      end
      begin
        ssl ? ssl.sysread(16_384).b : sock.readpartial(16_384).b
      rescue EOFError
        nil
      rescue SystemCallError => e
        raise Error, "read failed: #{e.message}"
      end
    end

    #: (String, Integer) -> bool
    def self.chunked_complete?(buf, off)
      pos = off
      len = buf.bytesize
      while true
        nl = buf.index("\r\n".b, pos)
        return false if nl.nil?
        size = buf.byteslice(pos, nl - pos).to_s.split(";").first.to_s.strip.to_i(16)
        pos = nl + 2
        if size == 0
          return !buf.index("\r\n\r\n".b, pos - 2).nil?
        end
        pos += size + 2
        return false if pos > len
      end
    end

    #: (String) -> String
    def self.dechunk(raw)
      out = "".b
      pos = 0
      while true
        nl = raw.index("\r\n".b, pos)
        break if nl.nil?
        size = raw.byteslice(pos, nl - pos).to_s.split(";").first.to_s.strip.to_i(16)
        break if size == 0
        out << raw.byteslice(nl + 2, size).to_s
        pos = nl + 2 + size + 2
      end
      out
    end
  end
end
