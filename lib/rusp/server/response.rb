module Rusp
  STATUS_CODES = {
    continue: 100, ok: 200, created: 201, accepted: 202, non_authoritative_information: 203,
    no_content: 204, reset_content: 205, partial_content: 206,
    multiple_choices: 300, moved_permanently: 301, found: 302, see_other: 303, not_modified: 304,
    temporary_redirect: 307, permanent_redirect: 308,
    bad_request: 400, unauthorized: 401, payment_required: 402, forbidden: 403,
    not_found: 404, method_not_allowed: 405, not_acceptable: 406, request_timeout: 408, conflict: 409,
    gone: 410, length_required: 411, precondition_failed: 412, payload_too_large: 413,
    content_too_large: 413, uri_too_long: 414, unsupported_media_type: 415,
    range_not_satisfiable: 416, expectation_failed: 417, misdirected_request: 421,
    unprocessable_entity: 422, unprocessable_content: 422, locked: 423, precondition_required: 428,
    too_many_requests: 429, request_header_fields_too_large: 431, unavailable_for_legal_reasons: 451,
    internal_server_error: 500, not_implemented: 501, bad_gateway: 502,
    service_unavailable: 503, gateway_timeout: 504, http_version_not_supported: 505
  }

  REASONS = {
    100 => "Continue", 200 => "OK", 201 => "Created", 202 => "Accepted",
    203 => "Non-Authoritative Information", 204 => "No Content", 205 => "Reset Content",
    206 => "Partial Content", 300 => "Multiple Choices",
    301 => "Moved Permanently", 302 => "Found", 303 => "See Other", 304 => "Not Modified",
    307 => "Temporary Redirect", 308 => "Permanent Redirect",
    400 => "Bad Request", 401 => "Unauthorized", 402 => "Payment Required", 403 => "Forbidden",
    404 => "Not Found", 405 => "Method Not Allowed", 406 => "Not Acceptable", 408 => "Request Timeout",
    409 => "Conflict", 410 => "Gone", 411 => "Length Required", 412 => "Precondition Failed",
    413 => "Content Too Large", 414 => "URI Too Long", 415 => "Unsupported Media Type",
    416 => "Range Not Satisfiable", 417 => "Expectation Failed", 421 => "Misdirected Request",
    422 => "Unprocessable Content", 423 => "Locked", 428 => "Precondition Required",
    429 => "Too Many Requests", 431 => "Request Header Fields Too Large",
    451 => "Unavailable For Legal Reasons",
    500 => "Internal Server Error", 501 => "Not Implemented", 502 => "Bad Gateway",
    503 => "Service Unavailable", 504 => "Gateway Timeout", 505 => "HTTP Version Not Supported"
  }

  # Status lines for the common codes are literals (no table lookup).
  #: (Integer) -> String
  def self.status_line(code)
    case code
    when 200 then "HTTP/1.1 200 OK\r\n"
    when 201 then "HTTP/1.1 201 Created\r\n"
    when 204 then "HTTP/1.1 204 No Content\r\n"
    when 302 then "HTTP/1.1 302 Found\r\n"
    when 303 then "HTTP/1.1 303 See Other\r\n"
    when 304 then "HTTP/1.1 304 Not Modified\r\n"
    when 404 then "HTTP/1.1 404 Not Found\r\n"
    else "HTTP/1.1 " + code.to_s + " " + (REASONS[code] || "Unknown") + "\r\n"
    end
  end

  CT_PLAIN = "text/plain; charset=utf-8"
  CT_JSON = "application/json; charset=utf-8"
  CT_HTML = "text/html; charset=utf-8"

  # ---- security headers ----------------------------------------------------------
  #
  # Sent on every response by default. They are kept as one
  # precomputed string that Response#write_to appends with a single `<<`,
  # so they cost no Hash and no per-request work. Change them at boot:
  #
  #   Rusp.security_headers "X-Frame-Options" => "DENY", "Referrer-Policy" => nil
  #   Rusp.content_security_policy "default-src 'self'; img-src 'self' data:"
  #
  # RUSP_SECURITY_HEADERS=0 turns them all off. A header an action sets
  # itself (response.headers["X-Frame-Options"] = ...) replaces the default.
  #
  # Also by default: a baseline Content-Security-Policy that cannot
  # break a page's own scripts or styles (no <base> injection, no plugin
  # content) and a Permissions-Policy that turns off the powerful device
  # features until the app asks for them (Rusp.content_security_policy /
  # Rusp.permissions_policy, lib/rusp/security/csp.rb). With
  # RUSP_FORCE_SSL=1 (TLS terminated in front of the app), HSTS too.
  SECURITY_HEADERS = {
    "X-Content-Type-Options" => "nosniff",
    "X-Frame-Options" => "SAMEORIGIN",
    "Referrer-Policy" => "strict-origin-when-cross-origin",
    "Content-Security-Policy" => "base-uri 'self'; object-src 'none'",
    "Permissions-Policy" => "camera=(), microphone=(), geolocation=()"
  }
  if ENV["RUSP_FORCE_SSL"] == "1"
    SECURITY_HEADERS["Strict-Transport-Security"] = "max-age=63072000; includeSubDomains"
  end

  #: () -> String
  def self.security_header_lines
    return "" if ENV["RUSP_SECURITY_HEADERS"] == "0"
    s = +""
    SECURITY_HEADERS.each { |k, v| s << k << ": " << v << "\r\n" }
    s
  end

  $rusp_security_headers = Rusp.security_header_lines

  # Rusp.security_headers "X-Frame-Options" => "DENY"  (nil removes one)
  def self.security_headers(changes)
    changes.each do |k, v|
      if v.nil?
        SECURITY_HEADERS.delete(k.to_s)
      else
        SECURITY_HEADERS[k.to_s] = v.to_s
      end
    end
    $rusp_security_headers = Rusp.security_header_lines
  end

  # Rusp.content_security_policy / Rusp.permissions_policy: see
  # lib/rusp/security/csp.rb (a string, or the builder DSL).

  # ---- files and byte ranges -------------------------------------------------------

  MIME_TYPES = {
    ".html" => "text/html; charset=utf-8", ".htm" => "text/html; charset=utf-8",
    ".txt" => "text/plain; charset=utf-8", ".css" => "text/css; charset=utf-8",
    ".js" => "text/javascript; charset=utf-8", ".json" => "application/json",
    ".xml" => "application/xml", ".csv" => "text/csv; charset=utf-8", ".pdf" => "application/pdf",
    ".png" => "image/png", ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".gif" => "image/gif",
    ".webp" => "image/webp", ".avif" => "image/avif", ".heic" => "image/heic", ".svg" => "image/svg+xml",
    ".ico" => "image/x-icon", ".bmp" => "image/bmp", ".tif" => "image/tiff", ".tiff" => "image/tiff",
    ".mp4" => "video/mp4", ".webm" => "video/webm", ".mov" => "video/quicktime",
    ".mp3" => "audio/mpeg", ".wav" => "audio/wav", ".ogg" => "audio/ogg", ".m4a" => "audio/mp4",
    ".zip" => "application/zip", ".gz" => "application/gzip", ".tar" => "application/x-tar",
    ".woff" => "font/woff", ".woff2" => "font/woff2", ".wasm" => "application/wasm",
    ".md" => "text/markdown; charset=utf-8", ".doc" => "application/msword",
    ".docx" => "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".xlsx" => "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
  }

  #: (String) -> String
  def self.mime_type(filename)
    MIME_TYPES[File.extname(filename.to_s).downcase] || "application/octet-stream"
  end

  # Content types a browser may render in our origin's context. Anything
  # else uploaded by users is served as an attachment, so an uploaded
  # .html or .svg cannot run script on this origin.
  #: (String) -> bool
  def self.inline_safe_type?(type)
    t = type.split(";").first.to_s.strip.downcase
    return false if t == "image/svg+xml"
    t.start_with?("image/") || t.start_with?("video/") || t.start_with?("audio/") ||
      t == "application/pdf" || t == "text/plain"
  end

  # Content-Disposition with an ASCII fallback and the RFC 6266/5987
  # UTF-8 form, so any filename survives and none can inject a header.
  #: (String, String) -> String
  def self.content_disposition(disposition, filename)
    return disposition if filename.empty?
    ascii = filename.gsub(/[^ -~]/, "_").gsub(/["\\]/, "_")
    utf = filename.b.gsub(/[^A-Za-z0-9!$&#+\-.^_`|~]/n) { |c| "%%%02X" % c.ord }
    "#{disposition}; filename=\"#{ascii}\"; filename*=UTF-8''#{utf}"
  end

  # Does an If-None-Match header match this ETag? (weak comparison, RFC 9110 13.1.2)
  #: (String?, String) -> bool
  def self.etag_matches?(header, etag)
    return false if header.nil? || header.empty? || etag.empty?
    return true if header.strip == "*"
    want = etag.delete_prefix("W/")
    header.split(",").any? { |t| t.strip.delete_prefix("W/") == want }
  end

  # "bytes=a-b" -> [first, last] within `size`; [] when there is no usable
  # single range (serve the whole body); [-1, -1] when it cannot be satisfied.
  #: (String?, Integer) -> Array[Integer]
  def self.byte_range(header, size)
    none = [0]
    none.pop
    return none if header.nil?
    h = header.strip
    return none unless h.start_with?("bytes=")
    spec = h[6..].to_s.strip
    return none if spec.include?(",") # several ranges: answer with the whole body
    m = spec.match(/\A(\d*)-(\d*)\z/)
    return none if m.nil?
    a = m[1].to_s
    b = m[2].to_s
    return none if a.empty? && b.empty?
    if a.empty?
      n = Rusp.range_num(b, size)
      return [-1, -1] if n == 0 || size == 0
      n = size if n > size
      return [size - n, size - 1]
    end
    first = Rusp.range_num(a, size)
    last = b.empty? ? size - 1 : Rusp.range_num(b, size)
    last = size - 1 if last >= size
    return [-1, -1] if first >= size || last < first
    [first, last]
  end

  # A Range number: past 18 digits (leading zeros aside) it is past any
  # size, and Integer would overflow (a raise: a 500), so it reads as size + 1.
  #: (String, Integer) -> Integer
  def self.range_num(digits, size)
    i = 0
    i += 1 while i < digits.bytesize - 1 && digits.getbyte(i) == 48
    digits.bytesize - i > 18 ? size + 1 : digits.byteslice(i, digits.bytesize - i).to_s.to_i
  end

  MONTHS = %w[jan feb mar apr may jun jul aug sep oct nov dec]

  # "Tue, 22 Dec 2026 16:40:00 GMT" (IMF-fixdate, RFC 9110 5.6.7) -> Time.
  # (Not Time.httpdate: `require "time"` measurably slows the hot path.)
  #: (String) -> Time?
  def self.parse_httpdate(s)
    m = s.match(/(\d{1,2})[ -]([A-Za-z]{3})[ -](\d{2,4}) (\d\d):(\d\d):(\d\d)/)
    return nil if m.nil?
    mon = MONTHS.index(m[2].to_s.downcase)
    return nil if mon.nil?
    year = m[3].to_s.to_i
    year += 1900 if year < 100
    Time.utc(year, mon + 1, m[1].to_s.to_i, m[4].to_s.to_i, m[5].to_s.to_i, m[6].to_s.to_i)
  end

  class Response
    # (Content-Length digits are written in place by Escape.int_into. A
    # table of 4,096 small-number Strings used to be a GC root that every
    # collection walked.)

    attr_accessor :status #: Integer
    attr_accessor :content_type #: String

    # @rbs @body: String
    # @rbs @scratch: bool
    # @rbs @status: Integer
    # A body produced while it is written (lib/rusp/server/stream.rb): a
    # large file, a streaming action. nil for every other response.
    attr_accessor :stream #: Rusp::BodyStream?
    # @rbs @headers: Hash[String, String]?
    # @rbs @set_cookies: Array[String]?
    # @rbs @rusp_body_apart: bool

    #: () -> void
    def initialize
      @status = 200
      @body = ""
      @scratch = false
      @content_type = "text/plain; charset=utf-8"
      @headers = nil
      @set_cookies = nil
      @stream = nil
      @rusp_body_apart = false
    end

    # The body. One rendered into the event loop's scratch buffer becomes a
    # String of its own the first time anything reads it, so the loop can
    # reuse the buffer for the next request.
    #: () -> String
    def body
      if @scratch
        @scratch = false
        @body = @body.dup
      end
      @body
    end

    #: (String) -> void
    def body=(b)
      @body = b
      @scratch = false
    end

    # The body is the loop's scratch buffer (Request#rusp_scratch): no
    # String is made for it; write_to copies it into the output buffer.
    #: (String) -> void
    def rusp_scratch_body(buf)
      @body = buf
      @scratch = true
    end

    # The body as write_to sends it (the scratch buffer is not copied).
    #: () -> String
    def rusp_raw_body
      @body
    end

    # Fills the response with bytes (`data`, or the file at `path`), with
    # the headers a download needs: Content-Type, Content-Disposition,
    # ETag (If-None-Match -> 304), Accept-Ranges and single byte ranges
    # (Range -> 206, or 416 when unsatisfiable). A range is read from the
    # file alone, not the whole file.
    #: (Rusp::Request, String?, String?, String, String, String, String) -> void
    def deliver(request, data, path, type, disposition, filename, etag)
      @scratch = false
      size = data.nil? ? File.size(path.to_s) : data.bytesize
      # Only Strings go into the (typed) headers table: a local that also
      # held another type would be a converted copy (Spinel), and these
      # headers would be lost. Interpolation makes each one a String.
      h = headers
      h["Accept-Ranges"] = "bytes"
      h["ETag"] = "#{etag}" unless etag.empty?
      h["Content-Disposition"] = "#{Rusp.content_disposition(disposition, filename)}" unless disposition.empty?
      @content_type = type
      if Rusp.etag_matches?(request["if-none-match"], etag)
        @status = 304
        @body = ""
        return
      end
      first = 0
      last = size - 1
      range = request["range"]
      if range && (request.get? || request.head?)
        # If-Range: only honour the range if the client's copy is current.
        ir = request["if-range"]
        r = (ir.nil? || ir == etag) ? Rusp.byte_range(range, size) : Rusp.byte_range(nil, size)
        if r.size == 2
          if r[0] < 0
            @status = 416
            @body = ""
            @content_type = ""
            h["Content-Range"] = "bytes */#{size}"
            return
          end
          first = r[0]
          last = r[1]
          @status = 206
          h["Content-Range"] = "bytes #{first}-#{last}/#{size}"
        end
      end
      len = last - first + 1
      len = 0 if len < 0
      if data.nil? && len > FileStream::INLINE
        # A large file (or range) is read from disk as the socket drains.
        @stream = FileStream.new(path.to_s, first, len)
        @body = ""
        return
      end
      bytes = if data
                (first == 0 && len == size) ? data : data.byteslice(first, len).to_s
              elsif len == 0
                ""
              else
                IO.binread(path.to_s, len, first).to_s
              end
      # Bodies join the (UTF-8) output buffer: label the bytes UTF-8 so a
      # binary String with high bytes never meets UTF-8 text.
      @body = bytes.encoding == Encoding::UTF_8 ? bytes : bytes.dup.force_encoding(Encoding::UTF_8)
    end

    # Does it set a cookie (so far)?
    #: () -> bool
    def sets_cookies?
      !@set_cookies.nil?
    end

    # How many Set-Cookie lines so far.
    #: () -> Integer
    def cookie_count
      sc = @set_cookies
      sc.nil? ? 0 : sc.size
    end

    #: (String) -> void
    def add_cookie(line)
      sc = @set_cookies
      if sc.nil?
        sc = [line]
        @set_cookies = sc
      else
        sc << line
      end
    end

    #: () -> Hash[String, String]
    def headers
      h = @headers
      return h if h
      h = Params.table
      @headers = h
      h
    end

    # The codes of STATUS_CODES, in order (an Integer status is answered
    # from here, not as it came: see code_for).
    KNOWN_CODES = [100, 200, 201, 202, 203, 204, 205, 206, 300, 301, 302, 303, 304, 307, 308, 400, 401, 402, 403, 404, 405, 406, 408, 409, 410, 411, 412, 413, 414, 415, 416, 417, 421, 422, 423, 428, 429, 431, 451, 500, 501, 502, 503, 504, 505]

    # :ok -> 200, 404 -> 404. Every answer is an Integer literal or one read
    # from KNOWN_CODES, never the value given: a status arrives untyped, and
    # handing it back (or `.to_i` on it, whose candidates are every class's
    # to_i) would box the Integer Response keeps; STATUS_CODES' values are
    # boxed too (a Symbol-keyed Hash's). The Symbol arms are STATUS_CODES'
    # entries, one per line (test/typing_feature_test.rb checks they match).
    #: (untyped) -> Integer
    def self.code_for(status)
      return code_for_symbol(status) if status.is_a?(Symbol)
      KNOWN_CODES.each { |c| return c if status == c }
      # another three-digit code, as given (Rack passes any through)
      c = 100
      while c < 1000
        return c if status == c
        c += 1
      end
      raise ArgumentError, "unknown status: #{status.inspect}"
    end

    #: (Symbol) -> Integer
    def self.code_for_symbol(status)
      case status
      when :continue then 100
      when :ok then 200
      when :created then 201
      when :accepted then 202
      when :non_authoritative_information then 203
      when :no_content then 204
      when :reset_content then 205
      when :partial_content then 206
      when :multiple_choices then 300
      when :moved_permanently then 301
      when :found then 302
      when :see_other then 303
      when :not_modified then 304
      when :temporary_redirect then 307
      when :permanent_redirect then 308
      when :bad_request then 400
      when :unauthorized then 401
      when :payment_required then 402
      when :forbidden then 403
      when :not_found then 404
      when :method_not_allowed then 405
      when :not_acceptable then 406
      when :request_timeout then 408
      when :conflict then 409
      when :gone then 410
      when :length_required then 411
      when :precondition_failed then 412
      when :payload_too_large then 413
      when :content_too_large then 413
      when :uri_too_long then 414
      when :unsupported_media_type then 415
      when :range_not_satisfiable then 416
      when :expectation_failed then 417
      when :misdirected_request then 421
      when :unprocessable_entity then 422
      when :unprocessable_content then 422
      when :locked then 423
      when :precondition_required then 428
      when :too_many_requests then 429
      when :request_header_fields_too_large then 431
      when :unavailable_for_legal_reasons then 451
      when :internal_server_error then 500
      when :not_implemented then 501
      when :bad_gateway then 502
      when :service_unavailable then 503
      when :gateway_timeout then 504
      when :http_version_not_supported then 505
      else raise ArgumentError, "unknown status: #{status.inspect}"
      end
    end

    # The commonest response -- 200, no fields of its own, no cookies, kept
    # alive, a plain/JSON/HTML body -- from a head block the event loop
    # builds once a second (EventLoop#head_blocks: status line, Server and
    # Date, the security headers, Content-Type, "Content-Length: "): one
    # append instead of five. false: not that shape, use write_to.
    #: (String, Array[String]) -> bool
    def write_common_to(out, blocks)
      return false unless @status == 200 && @headers.nil? && @set_cookies.nil?
      ct = @content_type
      i = if ct.equal?(CT_JSON) || ct == CT_JSON
            1
          elsif ct.equal?(CT_PLAIN) || ct == CT_PLAIN
            0
          elsif ct.equal?(CT_HTML) || ct == CT_HTML
            2
          else
            -1
          end
      return false if i < 0
      out << blocks[i]
      b = @body
      n = b.bytesize
      Escape.int_into(out, n)
      out << "\r\n\r\n"
      out << b unless @rusp_body_apart
      @rusp_body_apart = false
      true
    end

    #: (String) -> Array[String]
    def self.head_blocks(date)
      sec = $rusp_security_headers
      [CT_PLAIN, CT_JSON, CT_HTML].map { |t| "HTTP/1.1 200 OK\r\n" + date + sec + "Content-Type: " + t + "\r\nContent-Length: " }
    end

    # Leaves a large body out of the output buffer: the event loop sends it
    # from its own bytes after the head (EventLoop#flush_apart), instead of
    # copying it behind the head. Only for a response that has a body to
    # send (not HEAD, not 204/304/1xx); true when the body is left out.
    #: (Integer, bool) -> bool
    def rusp_body_apart(min, head_only)
      code = @status
      return false if head_only || code == 204 || code == 304 || code < 200 || @body.bytesize < min
      @rusp_body_apart = true
      true
    end

    # Serializes the response straight onto the connection's output buffer:
    # no intermediate header string, one append per field.
    #: (String, String, bool, bool) -> String
    def write_to(out, date, keep_alive, head_only)
      code = @status
      out << Rusp.status_line(code)
      out << date # "Server: Rusp\r\nDate: ...\r\n", rebuilt once a second
      hs = @headers
      if hs.nil?
        out << $rusp_security_headers # one precomputed string
      else
        Response.security_lines_to(out, hs)
      end
      bodyless = code == 204 || code == 304 || code < 200
      unless bodyless
        ct = @content_type
        if ct == CT_PLAIN
          out << "Content-Type: text/plain; charset=utf-8\r\nContent-Length: "
        elsif ct == CT_JSON
          out << "Content-Type: application/json; charset=utf-8\r\nContent-Length: "
        elsif ct == CT_HTML
          out << "Content-Type: text/html; charset=utf-8\r\nContent-Length: "
        elsif ct.empty?
          out << "Content-Length: "
        else
          # (a type with CR/LF in it would inject header lines)
          out << "Content-Type: " << (Response.value_ok?(ct) ? ct : "application/octet-stream") << "\r\nContent-Length: "
        end
        n = @body.bytesize
        Escape.int_into(out, n)
      end
      sc = @set_cookies
      if hs.nil? && sc.nil? && keep_alive
        out << (bodyless ? "\r\n" : "\r\n\r\n")
      else
        out << "\r\n" unless bodyless
        # A field whose name or value would end the line (CR, LF) or the
        # head is dropped, never written: header injection and response
        # splitting through a value taken from the request (a redirect
        # target, an echoed id, an upload's type). See docs/security.md.
        hs.each { |k, v| out << k << ": " << v << "\r\n" if Response.field_ok?(k, v) } if hs
        sc.each { |c| out << "Set-Cookie: " << c << "\r\n" if Response.value_ok?(c) } if sc
        out << "Connection: close\r\n" unless keep_alive
        out << "\r\n"
      end
      apart = @rusp_body_apart
      @rusp_body_apart = false # (once: a response written again carries its body)
      out << @body unless head_only || bodyless || apart
      out
    end

    # The head of a response whose body is a stream: Content-Length when
    # the stream knows its length, else Transfer-Encoding: chunked (or
    # nothing, for an HTTP/1.0 client, whose body ends with the connection).
    #: (String, String, bool, Rusp::BodyStream) -> void
    def write_stream_head(out, date, keep_alive, st)
      out << Rusp.status_line(@status)
      out << date
      hs = @headers
      if hs.nil?
        out << $rusp_security_headers
      else
        Response.security_lines_to(out, hs)
      end
      ct = @content_type
      out << "Content-Type: " << (Response.value_ok?(ct) ? ct : "application/octet-stream") << "\r\n" unless ct.empty?
      if st.length >= 0
        out << "Content-Length: " << st.length.to_s << "\r\n"
      elsif !st.raw
        out << "Transfer-Encoding: chunked\r\n"
      end
      hs.each { |k, v| out << k << ": " << v << "\r\n" if Response.field_ok?(k, v) } if hs
      sc = @set_cookies
      sc.each { |c| out << "Set-Cookie: " << c << "\r\n" if Response.value_ok?(c) } if sc
      out << "Connection: close\r\n" unless keep_alive
      out << "\r\n"
    end

    # Outside an event loop (the in-process test client): runs the stream
    # to its end and makes its output the body. Waits are skipped.
    def materialize_stream
      st = @stream
      return if st.nil?
      st.raw = true
      out = +""
      n = 0
      until st.done
        st.pump(out)
        n += 1
        if n > 100_000
          st.abort
          break
        end
      end
      @body = out
      @scratch = false
      @stream = nil
    end

    # Can this be a field value? No CR, LF or NUL (RFC 9110 5.5).
    #: (String) -> bool
    def self.value_ok?(v)
      n = v.bytesize
      return true if HttpGuard.rusp_resp_value_ok(v, n) == 1
      Rusp.log("dropped a response header value holding CR, LF or NUL: #{v[0, 80].inspect}")
      false
    end

    # A field name is a token (no CR, LF, colon or whitespace) and its
    # value a field value.
    #: (String, String) -> bool
    def self.field_ok?(k, v)
      n = k.bytesize
      if HttpGuard.rusp_resp_name_ok(k, n) != 1
        Rusp.log("dropped a response header with an invalid name: #{k[0, 80].inspect}")
        return false
      end
      Response.value_ok?(v)
    end

    # The default security headers, minus any this response sets itself.
    #: (String, Hash[String, String]) -> void
    def self.security_lines_to(out, hs)
      return if $rusp_security_headers.empty?
      clash = false
      # (look the smaller table up in the larger: a response usually sets one
      # or two fields of its own, a Location or a Cache-Control)
      if hs.size < SECURITY_HEADERS.size
        hs.each_key { |k| clash = true if SECURITY_HEADERS.key?(k) }
      else
        SECURITY_HEADERS.each_key { |k| clash = true if hs.key?(k) }
      end
      unless clash
        out << $rusp_security_headers
        return
      end
      SECURITY_HEADERS.each { |k, v| out << k << ": " << v << "\r\n" unless hs.key?(k) }
    end
  end
end

require_relative "stream"
require_relative "../security/csp"
