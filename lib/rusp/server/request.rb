require_relative "../security/http_guard"

module Rusp
  # One parsed HTTP/1.x request. Headers are kept as the raw header block
  # and parsed into a Hash only when a handler asks for them, so the hot
  # path (method, path, a few framing headers) never builds a Hash.
  class Request
    attr_reader :request_method #: String
    attr_reader :target #: String
    attr_reader :path #: String
    attr_reader :query_string #: String
    attr_reader :version #: String
    attr_reader :body #: String
    attr_accessor :keep_alive #: bool
    attr_accessor :path_params #: Hash[String, String]?
    attr_accessor :fd #: Integer
    # The event loop's scratch buffer while it serves this request (nil
    # elsewhere, e.g. App#call from tests): `render json:` serializes into
    # it, and the loop copies it into the output buffer before it parses
    # the next request (see Response#rusp_scratch_body).
    attr_accessor :rusp_scratch #: String?
    # A second one, for a template's own output while its layout writes
    # the body into rusp_scratch (Controller#render_template).
    attr_accessor :rusp_view_scratch #: String?
    # @rbs @raw: String
    # @rbs @head_off: Integer
    # @rbs @head_len: Integer
    # @rbs @headers: Hash[String, String]?
    # @rbs @content_type: String?
    # @rbs @format: Symbol?
    # @rbs @path_format: Symbol?
    # @rbs @multipart: Rusp::Multipart?

    # The header block is not copied: the request keeps the read buffer and
    # the block's offsets, and parses it only if a handler asks.
    #: (String, String, String, String, Integer, Integer, String, bool) -> void
    def initialize(verb, target, version, raw, head_off, head_len, body, keep_alive)
      @request_method = verb
      @target = target
      @version = version
      @raw = raw
      @head_off = head_off
      @head_len = head_len
      @body = body
      @keep_alive = keep_alive
      q = target.byteindex("?")
      if q
        @path = target.byteslice(0, q).to_s
        @query_string = target.byteslice(q + 1, target.bytesize - q - 1).to_s
      else
        @path = target
        @query_string = ""
      end
      @headers = nil
      @content_type = nil
      @path_params = nil
      @fd = -1
      @rusp_scratch = nil
      @rusp_view_scratch = nil
      @format = nil
      @path_format = nil
      @multipart = nil
    end

    #: () -> String
    def ip
      remote_ip
    end

    # ---- content negotiation -------------------------------------------------

    # The format the client asked for: the path suffix (/posts/1.json) if
    # the router stripped one, else the Accept header's first known type.
    # :html, :json, :xml, :text, :csv, :js (a browser's */* is :html).
    #: () -> Symbol
    def format
      f = @format
      return f if f
      f = :html
      Request.accept_formats(header("accept")).each do |a|
        next if a == :any
        f = a
        break
      end
      @format = f
      f
    end

    # Set by the router for a path suffix ("/posts/1.json").
    #: (Symbol) -> void
    def format=(f)
      @format = f
      @path_format = f
    end

    # What respond_to chooses from: the path suffix alone if there is
    # one, else the Accept header's formats in preference order.
    def path_format_or_accept
      pf = @path_format
      return [pf] if pf
      Request.accept_formats(header("accept"))
    end

    # Formats in the client's order of preference (q-values honoured; :any
    # for */*). A missing Accept header means anything.
    def self.accept_formats(accept)
      out = [:any]
      return out if accept.nil? || accept.strip.empty?
      out.pop
      keys = [0]
      keys.pop
      syms = [:any]
      syms.pop
      accept.split(",").each_with_index do |part, i|
        bits = part.split(";")
        type = bits[0].to_s.strip.downcase
        q = 1000
        bits.each do |b|
          b = b.strip
          if b.start_with?("q=")
            # clamped to 0..1 first: "q=3e300" made to_i raise (a 500 for
            # any client sending it; found by the parser fuzzer)
            qf = b[2..].to_s.to_f
            qf = 0.0 unless qf.finite? && qf > 0.0
            qf = 1.0 if qf > 1.0
            q = (qf * 1000).to_i
          end
        end
        next if q <= 0
        sym = Request.format_for_mime(type)
        next if sym.nil?
        # Higher q first, then the client's order: one integer sort key.
        key = (1000 - q) * 10_000 + i
        j = keys.size
        j -= 1 while j > 0 && keys[j - 1] > key
        keys.insert(j, key)
        syms.insert(j, sym)
      end
      syms.each { |s| out << s unless out.include?(s) }
      out
    end

    #: (String) -> Symbol?
    def self.format_for_mime(type)
      case type
      when "text/html", "application/xhtml+xml" then :html
      when "application/json", "text/json" then :json
      when "application/xml", "text/xml" then :xml
      when "text/plain" then :text
      when "text/csv" then :csv
      when "text/javascript", "application/javascript" then :js
      when "*/*" then :any
      end
    end

    # "/posts/1.json" -> :json (nil if the path has no known suffix).
    #: (String) -> Symbol?
    def self.path_format(path)
      dot = path.rindex(".")
      return nil if dot.nil? || path.index("/", dot)
      case path[(dot + 1)..]
      when "json" then :json
      when "html" then :html
      when "xml" then :xml
      when "txt" then :text
      when "csv" then :csv
      end
    end

    # ---- host, proxy and connection details -----------------------------------

    def ssl?
      ENV["RUSP_TRUST_PROXY"] == "1" && header("x-forwarded-proto").to_s.downcase == "https"
    end

    def protocol
      ssl? ? "https://" : "http://"
    end

    # The Host header without its port, lower-cased.
    #: () -> String
    def host_name
      h = header("host").to_s.strip.downcase
      if h.start_with?("[") # IPv6 literal
        e = h.index("]")
        return e ? h[0, e + 1] : h
      end
      c = h.index(":")
      c ? h[0, c] : h
    end

    #: () -> Integer
    def port
      h = header("host").to_s
      c = h.rindex(":")
      return (ssl? ? 443 : 80) if c.nil? || h.end_with?("]")
      h[(c + 1)..].to_s.to_i
    end

    def base_url
      protocol + header("host").to_s
    end

    def url
      base_url + @target
    end

    #: () -> String
    def original_url
      url
    end

    # Subdomains (tld_length 1): "a.b.example.com" -> ["a", "b"].
    #: (?Integer) -> Array[String]
    def subdomains(tld_length = 1)
      h = host_name
      none = [""]
      none.pop
      return none if h.empty? || h.match?(/\A[\d.]+\z/) || h.start_with?("[") || !h.include?(".")
      parts = h.split(".")
      keep = parts.size - (tld_length + 1)
      keep > 0 ? parts[0, keep] : none
    end

    #: (?Integer) -> String
    def subdomain(tld_length = 1)
      subdomains(tld_length).join(".")
    end

    #: (?Integer) -> String
    def domain(tld_length = 1)
      h = host_name
      return h if h.match?(/\A[\d.]+\z/) || !h.include?(".")
      parts = h.split(".")
      n = tld_length + 1
      parts.size > n ? parts[parts.size - n, n].join(".") : h
    end

    #: () -> Integer
    def content_length
      @body.bytesize
    end

    def media_type
      content_type
    end

    # A parameter of the Content-Type header: content_type_param("boundary").
    #: (String) -> String?
    def content_type_param(name)
      full = header("content-type")
      return nil if full.nil?
      full.split(";").each_with_index do |part, i|
        next if i == 0
        eq = part.index("=")
        next if eq.nil?
        next unless part[0, eq].to_s.strip.downcase == name
        v = part[(eq + 1)..].to_s.strip
        v = v[1, v.length - 2].to_s if v.length >= 2 && v.start_with?("\"") && v.end_with?("\"")
        return v
      end
      nil
    end

    # ---- multipart bodies (file uploads) ----------------------------------------

    #: () -> bool
    def multipart?
      content_type == "multipart/form-data"
    end

    # The parsed multipart/form-data body (fields and files), parsed on
    # first use. Raises BadRequest (-> 400) if the body is malformed.
    #: () -> Rusp::Multipart
    def multipart
      m = @multipart
      return m if m
      m = Multipart.parse(@body, content_type_param("boundary"))
      @multipart = m
      m
    end

    # Deletes the request's upload temp files (the app calls this once the
    # response is built; storage has copied anything it kept).
    #: () -> void
    def cleanup_uploads
      m = @multipart
      m.cleanup if m
    end

    # The client's IP. Behind a proxy, set RUSP_TRUST_PROXY=1 to use the
    # X-Forwarded-For address the proxy appended instead of the socket
    # peer: the last entry, or the RUSP_PROXY_HOPS-th from the end behind
    # a chain of trusted proxies. (The first entry is whatever the client
    # wrote: taking it let anyone pick their IP and walk around rate limits.)
    #: () -> String
    def remote_ip
      if ENV["RUSP_TRUST_PROXY"] == "1"
        fwd = header("x-forwarded-for")
        if fwd && !fwd.empty?
          list = fwd.split(",")
          hops = ENV["RUSP_PROXY_HOPS"].to_i
          hops = 1 if hops < 1
          i = list.size - hops
          i = 0 if i < 0
          return list[i].to_s.strip
        end
      end
      n = @fd >= 0 ? Native.rusp_peer_ip(@fd) : 0
      "#{(n >> 24) & 255}.#{(n >> 16) & 255}.#{(n >> 8) & 255}.#{n & 255}"
    end

    #: () -> bool
    def wants_json?
      a = header("accept").to_s
      a.include?("application/json") || content_type == "application/json" || @path.start_with?("/api/")
    end

    def get?;    @request_method == "GET"; end
    def head?;   @request_method == "HEAD"; end
    def post?;   @request_method == "POST"; end
    def put?;    @request_method == "PUT"; end
    def patch?;  @request_method == "PATCH"; end
    def delete?; @request_method == "DELETE"; end

    # Lower-cased header name => value.
    #: () -> Hash[String, String]
    def headers
      h = @headers
      return h if h
      h = Params.table
      @raw.byteslice(@head_off, @head_len).split("\r\n").each do |line|
        c = line.index(":")
        next unless c
        # Names and values are UTF-8 like the rest of the app's text (the
        # read buffer is binary), so echoed into a response they do not
        # clash with its UTF-8 body. Bytes that are not UTF-8 stay binary:
        # String methods raise on invalid UTF-8.
        h[Request.text(line[0, c].downcase)] = Request.text(line[(c + 1)..].to_s.strip)
      end
      @headers = h
      h
    end

    #: (String) -> String
    def self.text(s)
      return s if s.ascii_only?
      s.force_encoding(Encoding::UTF_8)
      s.force_encoding(Encoding::BINARY) unless s.valid_encoding?
      s
    end

    #: (untyped) -> String?
    def [](name)
      header(name.to_s.downcase)
    end

    # One header by its lower-case name, without building the Hash of all
    # of them: a native scan of the raw block finds the line and only its
    # value is copied (the same value `headers[name]` gives).
    #: (String) -> String?
    def header(name)
      h = @headers
      return h[name] if h
      return headers[name] if Native::INTERPRETED || !name.ascii_only?
      raw = @raw
      r = Native.rusp_header_find(raw, @head_off, @head_len, name, name.bytesize)
      return nil if r < 0
      Request.text(raw.byteslice(r >> 24, r & 0xFFFFFF).to_s.strip)
    end

    # The request target and the header lines a WebSocket keeps once its
    # handshake is done (CableConnection#rusp_connected): "target\n", then
    # each header line but Upgrade, Connection and Sec-WebSocket-*, with
    # its CRLF. Built in `buf` and copied out once (no Hash of headers).
    #: (IO::Buffer) -> String?
    def rusp_ws_head(buf)
      return nil if Native::INTERPRETED
      t = @target
      tn = t.bytesize
      return nil if tn + 1 > buf.size
      buf.set_string(t, 0)
      buf.set_value(:U8, tn, 10)
      n = Native.rusp_head_keep(@raw, @head_off, @head_len, buf, tn + 1, buf.size)
      return nil if n < 0
      Request.text(buf.get_string(0, n))
    end

    #: () -> String
    def content_type
      ct = @content_type
      return ct if ct
      ct = (header("content-type") || "").split(";").first.to_s.strip
      @content_type = ct
      ct
    end

    def user_agent;  header("user-agent"); end
    def host;        header("host"); end
    def json?;       content_type == "application/json"; end
    def xhr?;        header("x-requested-with") == "XMLHttpRequest"; end
    #: () -> Hash[String, String]
    def query_params
      h = Params.table
      Params.parse_query(@query_string, h)
    end
  end

  # Incremental HTTP/1.x parser. `parse` looks at `data` from `off` and
  # answers a Request, or nil with `status` saying why:
  #   1  the request is not complete yet (wait for more bytes)
  #   4xx/5xx  the bytes are not an acceptable request (answer and close)
  class Parser
    VERBS = ["GET", "POST", "HEAD", "PUT", "PATCH", "DELETE", "OPTIONS"]
    MAX_CHUNK_LINE = 4096

    attr_reader :status #: Integer
    attr_reader :next_off #: Integer
    # @rbs @max_header: Integer
    # @rbs @max_body: Integer
    # @rbs @dk_data: String?
    # @rbs @dk_start: Integer
    # @rbs @dk_pos: Integer
    # @rbs @dk_out: String

    #: (Integer, Integer) -> void
    def initialize(max_header_bytes, max_body_bytes)
      @max_header = max_header_bytes
      @max_body = max_body_bytes
      @status = 0
      @next_off = 0
      # Where dechunk stopped in a partial chunked body (see dechunk).
      @dk_data = nil
      @dk_start = 0
      @dk_pos = 0
      @dk_out = ""
      # Recent request targets, frozen and shared: a client that asks for
      # the same URL again (keep-alive, pipelining, polling) costs no String.
      @targets = [""]
      @targets.pop
      16.times { @targets << "" }
    end

    #: (String, Integer) -> Rusp::Request?
    def parse(data, off)
      @status = 0
      len = data.bytesize
      # Tolerate stray CRLFs between pipelined requests (RFC 9112 2.2).
      while off + 1 < len && data.getbyte(off) == 13 && data.getbyte(off + 1) == 10
        off += 2
      end
      # One native pass over the head: where it ends, whether it is well
      # formed (bare CR/LF, obs-fold, control bytes, malformed field lines:
      # 400 -- smuggling and response splitting, see Rusp::HttpGuard), and
      # the request line's CRLF and spaces. (Every argument a plain local:
      # with a constant among them Spinel handed C a copy of the read buffer.)
      mf = HttpGuard::MAX_FIELDS
      e = HttpGuard.rusp_head_parse(data, off, len, mf)
      if e < 0
        if e == -1
          @status = (len - off > @max_header) ? 431 : 1
          return nil
        end
        return refuse(e == -3 ? 431 : 400)
      end
      return refuse(431) if e - off > @max_header
      # Whether any header line may be a framing field: with none, the
      # header loop below is skipped entirely.
      info = HttpGuard.rusp_head_info
      framing = true
      if info >= 0
        le = off + (info & 0xFFFFF)
        r1 = (info >> 20) & 0xFFFFF
        r2 = (info >> 40) & 0xFFFFF
        return refuse(400) if r1 == 0xFFFFF || r1 == 0 || r2 == 0xFFFFF # no method, no target
        sp1 = off + r1
        sp2 = off + r2
        framing = (info >> 60) & 1 == 1
      else
        le = data.byteindex("\r\n", off).to_i
        s1 = data.byteindex(" ", off)
        return refuse(400) if s1.nil? || s1 > le || s1 == off # no method
        s2 = data.byteindex(" ", s1 + 1)
        return refuse(400) if s2.nil? || s2 > le
        sp1 = s1
        sp2 = s2
      end
      verb = intern_verb(data, off, sp1 - off)
      return refuse(400) if verb.nil?
      # The read buffer is binary (offsets are bytes); text handed to the
      # app is UTF-8.
      target = intern_target(data, sp1 + 1, sp2 - sp1 - 1)
      return refuse(400) if target.empty? || target.getbyte(0) != 47 && target != "*"
      # "HTTP/1.1" / "HTTP/1.0" checked in place: no String is built for it.
      return refuse(505) unless le - sp2 - 1 == 8 && data.getbyte(sp2 + 1) == 72 &&
                                data.getbyte(sp2 + 5) == 47 && data.getbyte(sp2 + 6) == 49 &&
                                data.getbyte(sp2 + 7) == 46
      minor = data.getbyte(sp2 + 8)
      return refuse(505) unless minor == 49 || minor == 48
      version = minor == 49 ? "HTTP/1.1" : "HTTP/1.0"

      # Scan header lines only for the framing fields; everything else is
      # left raw for Request#headers.
      keep_alive = minor == 49
      content_length = -1
      chunked = false
      pos = framing ? le + 2 : e
      while pos < e
        nl = data.byteindex("\r\n", pos)
        nl = e if nl.nil? || nl > e
        c0 = data.getbyte(pos)
        if c0 == 67 || c0 == 99 || c0 == 84 || c0 == 116 # C c T t
          colon = data.byteindex(":", pos)
          if colon && colon < nl
            name = data.byteslice(pos, colon - pos).downcase
            if name.end_with?(" ") || name.end_with?("\t")
              # "Content-Length : 5" must be rejected (RFC 9112 5.1): a
              # proxy that reads it differently would desync with us.
              bare = name.rstrip
              return refuse(400) if bare == "content-length" || bare == "transfer-encoding"
            end
            if name == "content-length"
              v = data.byteslice(colon + 1, nl - colon - 1).strip
              return refuse(400) unless Parser.digits?(v)
              # More digits than any body limit: too large (and no Bignum).
              return refuse(413) if v.bytesize > 15 && Parser.significant_digits(v) > 15
              return refuse(400) if content_length >= 0 && content_length != v.to_i
              content_length = v.to_i
            elsif name == "connection"
              v = data.byteslice(colon + 1, nl - colon - 1).strip.downcase
              if v.include?("close")
                keep_alive = false
              elsif v.include?("keep-alive")
                keep_alive = true
              end
            elsif name == "transfer-encoding"
              v = data.byteslice(colon + 1, nl - colon - 1).strip.downcase
              return refuse(501) unless v == "chunked"
              # A second Transfer-Encoding field ("chunked, chunked"), or one
              # in an HTTP/1.0 request, is faulty framing (RFC 9112 6.1):
              # what a proxy in front made of it is anyone's guess.
              return refuse(400) if chunked || minor == 48
              chunked = true
            end
          end
        end
        pos = nl + 2
      end
      # A request with both framings is a smuggling vector: refuse it.
      return refuse(400) if chunked && content_length >= 0

      body_start = e + 4
      body = ""
      if chunked
        body = dechunk(data, body_start)
        return nil if body.nil?
        body.force_encoding(Encoding::UTF_8)
      elsif content_length > 0
        return refuse(413) if content_length > @max_body
        if len - body_start < content_length
          @status = 1
          return nil
        end
        body = data.byteslice(body_start, content_length).force_encoding(Encoding::UTF_8)
        @next_off = body_start + content_length
      else
        @next_off = body_start
      end
      # No header fields at all ("GET / HTTP/1.0\r\n\r\n"): an empty block.
      Request.new(verb, target, version, data, le + 2, e > le ? e - le - 2 : 0, body, keep_alive)
    end

    private

    # The target data[off, off + n) as a (frozen) String: the same one as
    # last time when the bytes are the same.
    #: (String, Integer, Integer) -> String
    def intern_target(data, off, n)
      return data.byteslice(off, n).to_s.force_encoding(Encoding::UTF_8) if n > 96 || n == 0
      k = (n * 31 + data.getbyte(off + n - 1)) & 15
      t = @targets[k]
      return t if t.bytesize == n && Native.rusp_bytes_eq(data, off, t, n) == 1
      t = data.byteslice(off, n).to_s.force_encoding(Encoding::UTF_8).freeze
      @targets[k] = t
      t
    end

    # The common methods come back as literals, so they cost no allocation.
    # Any other must be a token (RFC 9110 5.6.2), else nil (a 400): raw
    # bytes in it would reach routing as a binary, non-UTF-8 String.
    #: (String, Integer, Integer) -> String?
    def intern_verb(data, off, n)
      c = data.getbyte(off)
      if n == 3 && c == 71 && data.getbyte(off + 1) == 69 && data.getbyte(off + 2) == 84
        return "GET"
      end
      i = 0
      nv = VERBS.size
      while i < nv
        v = VERBS[i]
        return v if v.bytesize == n && same_bytes?(data, off, v)
        i += 1
      end
      Parser.token_verb(data.byteslice(off, n).to_s)
    end

    # (The regular expressions live in methods of their own: a method that
    # uses one saves and restores the match registers on every call, and
    # parse runs for every request.)
    #: (String) -> String?
    def self.token_verb(m)
      return nil unless m.match?(/\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/)
      m.force_encoding(Encoding::UTF_8)
    end

    # Only ASCII digits, at least one?
    #: (String) -> bool
    def self.digits?(v)
      n = v.bytesize
      return false if n == 0
      i = 0
      while i < n
        c = v.getbyte(i)
        return false if c < 48 || c > 57
        i += 1
      end
      true
    end

    # The size on the chunk line data[pos, nl) (RFC 9112 7.1): hex digits
    # first (no leading whitespace), then optional BWS and `;` chunk
    # extensions without control bytes. -1 malformed, -2 more digits than
    # any body limit. Leniency here is a smuggling vector: " 5", or an
    # extension holding a bare LF ("5;\nX"), reads differently to a proxy
    # that ends lines at LF or skips leading spaces.
    #: (String, Integer, Integer) -> Integer
    def self.chunk_size(data, pos, nl)
      i = pos
      size = 0
      sig = 0
      while i < nl
        c = data.getbyte(i)
        v = if c >= 48 && c <= 57 then c - 48
            elsif c >= 97 && c <= 102 then c - 87
            elsif c >= 65 && c <= 70 then c - 55
            else -1
            end
        break if v < 0
        sig += 1 if sig > 0 || v > 0
        return -2 if sig > 15
        size = size * 16 + v
        i += 1
      end
      return -1 if i == pos
      i += 1 while i < nl && (data.getbyte(i) == 32 || data.getbyte(i) == 9)
      return size if i == nl
      return -1 unless data.getbyte(i) == 59 # ';'
      while i < nl
        c = data.getbyte(i)
        return -1 if (c < 32 && c != 9) || c == 127
        i += 1
      end
      size
    end

    # Digits after the leading zeros.
    #: (String) -> Integer
    def self.significant_digits(v)
      n = v.bytesize
      i = 0
      i += 1 while i < n && v.getbyte(i) == 48
      n - i
    end

    #: (String, Integer, String) -> bool
    def same_bytes?(data, off, lit)
      i = 0
      n = lit.bytesize
      while i < n
        return false if data.getbyte(off + i) != lit.getbyte(i)
        i += 1
      end
      true
    end

    def refuse(code)
      @status = code
      nil
    end

    # Chunked transfer coding (RFC 9112 7.1). Sets @next_off past the
    # trailer, or @status 1 when more bytes are needed.
    #: (String, Integer) -> String?
    #
    # A partial body is resumed where the last call stopped when `data` is
    # the same (in-place grown) buffer: walking every chunk again on each
    # read made a body of many small chunks cost quadratic time.
    def dechunk(data, pos)
      start = pos
      out = +""
      dk = @dk_data
      if dk && dk.equal?(data) && @dk_start == start && @dk_pos <= data.bytesize
        pos = @dk_pos
        out = @dk_out
      end
      @dk_data = nil
      len = data.bytesize
      while true
        line = pos
        nl = data.byteindex("\r\n", pos)
        # A chunk-size line (with extensions) is short; one that never ends
        # would otherwise grow the connection's buffer without bound.
        if (nl.nil? && len - pos > MAX_CHUNK_LINE) || (nl && nl - pos > MAX_CHUNK_LINE)
          @status = 400
          return nil
        end
        unless nl
          @status = 1
          return dechunk_pause(data, start, line, out)
        end
        size = Parser.chunk_size(data, pos, nl)
        if size < 0
          @status = size == -2 ? 413 : 400
          return nil
        end
        pos = nl + 2
        if size == 0
          t = data.byteindex("\r\n\r\n", pos - 2)
          # Trailer fields count against the header limit.
          if (t.nil? && len - pos > @max_header) || (t && t - pos > @max_header)
            @status = 431
            return nil
          end
          unless t
            @status = 1
            return dechunk_pause(data, start, line, out)
          end
          # Trailer fields are checked as strictly as the head (a bare LF
          # there let a LF-tolerant proxy end the message where Rusp did
          # not: "0\r\nX: y\n\nGET /admin ..." was one request to Rusp).
          if t > pos - 2
            mf = HttpGuard::MAX_FIELDS
            from = pos - 2
            tv = HttpGuard.rusp_head_valid(data, from, t, mf)
            if tv != 1
              @status = tv < 0 ? 431 : 400
              return nil
            end
          end
          @next_off = t + 4
          return out
        end
        if out.bytesize + size > @max_body
          @status = 413
          return nil
        end
        if len < pos + size + 2
          @status = 1
          return dechunk_pause(data, start, line, out)
        end
        # The chunk data must be followed by CRLF; anything else means the
        # framing is not what the client meant (or a smuggling attempt).
        unless data.getbyte(pos + size) == 13 && data.getbyte(pos + size + 1) == 10
          @status = 400
          return nil
        end
        out << data.byteslice(pos, size)
        pos += size + 2
      end
    end

    # Remembers where a partial chunked body stopped (the chunk line at
    # `line`, with `out` decoded so far); answers nil (more bytes needed).
    #: (String, Integer, Integer, String) -> String?
    def dechunk_pause(data, start, line, out)
      @dk_data = data
      @dk_start = start
      @dk_pos = line
      @dk_out = out
      nil
    end
  end
end
