module Facet
  STATUS_CODES = {
    continue: 100, ok: 200, created: 201, accepted: 202, no_content: 204,
    moved_permanently: 301, found: 302, see_other: 303, not_modified: 304,
    temporary_redirect: 307, permanent_redirect: 308,
    bad_request: 400, unauthorized: 401, payment_required: 402, forbidden: 403,
    not_found: 404, method_not_allowed: 405, not_acceptable: 406, conflict: 409,
    gone: 410, length_required: 411, payload_too_large: 413,
    unprocessable_entity: 422, unprocessable_content: 422, too_many_requests: 429,
    request_header_fields_too_large: 431,
    internal_server_error: 500, not_implemented: 501, bad_gateway: 502,
    service_unavailable: 503, http_version_not_supported: 505
  }

  REASONS = {
    100 => "Continue", 200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content",
    301 => "Moved Permanently", 302 => "Found", 303 => "See Other", 304 => "Not Modified",
    307 => "Temporary Redirect", 308 => "Permanent Redirect",
    400 => "Bad Request", 401 => "Unauthorized", 402 => "Payment Required", 403 => "Forbidden",
    404 => "Not Found", 405 => "Method Not Allowed", 406 => "Not Acceptable", 409 => "Conflict",
    410 => "Gone", 411 => "Length Required", 413 => "Content Too Large",
    422 => "Unprocessable Content", 429 => "Too Many Requests",
    431 => "Request Header Fields Too Large",
    500 => "Internal Server Error", 501 => "Not Implemented", 502 => "Bad Gateway",
    503 => "Service Unavailable", 505 => "HTTP Version Not Supported"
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

  class Response
    attr_accessor :status #: Integer
    attr_accessor :body #: String
    attr_accessor :content_type #: String
    # @rbs @headers: Hash[String, String]?
    # @rbs @set_cookies: Array[String]?

    #: () -> void
    def initialize
      @status = 200
      @body = ""
      @content_type = "text/plain; charset=utf-8"
      @headers = nil
      @set_cookies = nil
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

    #: (untyped) -> Integer
    def self.code_for(status)
      if status.is_a?(Integer)
        status
      else
        code = STATUS_CODES[status]
        raise ArgumentError, "unknown status: #{status.inspect}" if code.nil?
        code
      end
    end

    # Serializes the response straight onto the connection's output buffer:
    # no intermediate header string, one append per field.
    #: (String, String, bool, bool) -> String
    def write_to(out, date, keep_alive, head_only)
      code = @status
      out << Facet.status_line(code)
      out << date # "Server: Facet\r\nDate: ...\r\n", rebuilt once a second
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
          out << "Content-Type: " << ct << "\r\nContent-Length: "
        end
        out << @body.bytesize.to_s
      end
      hs = @headers
      sc = @set_cookies
      if hs.nil? && sc.nil? && keep_alive
        out << (bodyless ? "\r\n" : "\r\n\r\n")
      else
        out << "\r\n" unless bodyless
        hs.each { |k, v| out << k << ": " << v << "\r\n" } if hs
        sc.each { |c| out << "Set-Cookie: " << c << "\r\n" } if sc
        out << "Connection: close\r\n" unless keep_alive
        out << "\r\n"
      end
      out << @body unless head_only || bodyless
      out
    end
  end
end
