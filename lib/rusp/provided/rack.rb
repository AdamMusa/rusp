# The parts of Rack's API that middleware and gems call, provided by Rusp
# (`gem "rack"`, or a gem depending on it, resolves here: cli/gems.rb), for
# the Rack chain lib/rusp/server/rack.rb runs. Loaded only when something
# requires "rack".
#
#   Rack::Request.new(env)    path, request_method, get?/post?..., params,
#                             get_header, xhr?, host, url, cookies, body
#   Rack::Response.new(body, status, headers)
#                             write, set_header, redirect, finish -> the triple
#   Rack::Utils               status_code, HTTP_STATUS_CODES, SYMBOL_TO_STATUS_CODE,
#                             parse_query / parse_nested_query (flat keys), escape,
#                             unescape, build_query
module Rack
  RELEASE = "3.1"

  def self.release
    RELEASE
  end

  module Utils
    SYMBOL_TO_STATUS_CODE = {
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

    HTTP_STATUS_CODES = {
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

    def self.status_code(status)
      return status.to_i if status.is_a?(String)
      Rusp::Response.code_for(status)
    end

    def self.escape(s)
      Rusp::Params.escape(s.to_s).gsub("%20", "+")
    end

    def self.escape_path(s)
      Rusp::Params.escape(s.to_s)
    end

    def self.unescape(s)
      Rusp::Params.unescape(s.to_s)
    end

    def self.parse_query(qs, sep = "&")
      Rusp::Params.parse_query(qs.to_s, {})
    end

    def self.parse_nested_query(qs, sep = "&")
      Rusp::Params.parse_query(qs.to_s, {})
    end

    def self.build_query(params)
      params.map { |k, v| "#{escape(k)}=#{escape(v)}" }.join("&")
    end
  end

  class Request
    attr_reader :env

    def initialize(env)
      @env = env
    end

    def get_header(name) = @env[name]
    def set_header(name, value) = (@env[name] = value)
    def has_header?(name) = @env.key?(name)
    def request_method = @env["REQUEST_METHOD"].to_s
    def path_info = @env["PATH_INFO"].to_s
    def path = @env["PATH_INFO"].to_s
    def fullpath = (q = query_string).empty? ? path : "#{path}?#{q}"
    def query_string = @env["QUERY_STRING"].to_s
    def host = @env["SERVER_NAME"].to_s
    def port = @env["SERVER_PORT"].to_s.to_i
    def scheme = @env["rack.url_scheme"].to_s
    def ssl? = scheme == "https"
    def url = "#{scheme}://#{host}#{fullpath}"
    def base_url = "#{scheme}://#{host}"
    def content_type = @env["CONTENT_TYPE"]
    def media_type = content_type.to_s.split(";").first.to_s.strip
    def xhr? = @env["HTTP_X_REQUESTED_WITH"] == "XMLHttpRequest"
    def user_agent = @env["HTTP_USER_AGENT"]
    def referer = @env["HTTP_REFERER"]
    def ip = @env["REMOTE_ADDR"]
    def get? = request_method == "GET"
    def post? = request_method == "POST"
    def put? = request_method == "PUT"
    def patch? = request_method == "PATCH"
    def delete? = request_method == "DELETE"
    def head? = request_method == "HEAD"
    def body = @env["rack.input"]
    def GET = Utils.parse_query(query_string)
    def params = self.GET

    def cookies
      out = {} #: Hash[String, String]
      @env["HTTP_COOKIE"].to_s.split(";").each do |pair|
        k, v = pair.strip.split("=", 2)
        out[k.to_s] = Utils.unescape(v.to_s) unless k.to_s.empty?
      end
      out
    end
  end

  class Response
    module Helpers
      def redirect? = [301, 302, 303, 307, 308].include?(status)
      def ok? = status == 200
      def not_found? = status == 404
      def successful? = status >= 200 && status < 300
      def client_error? = status >= 400 && status < 500
      def server_error? = status >= 500
      def location = headers["location"]
      def content_type = headers["content-type"]
    end

    include Helpers

    attr_accessor :status
    attr_reader :headers, :body

    def initialize(body = nil, status = 200, headers = {})
      @status = status.to_i
      @headers = {} #: Hash[String, String]
      headers.each { |k, v| @headers[k.to_s.downcase] = v.to_s }
      @body = [""].first(0)
      if body.is_a?(String)
        @body << body
      elsif !body.nil?
        body.each { |s| @body << s.to_s }
      end
    end

    def write(s)
      @body << s.to_s
      s
    end

    def set_header(k, v) = (@headers[k.to_s.downcase] = v.to_s)
    def get_header(k) = @headers[k.to_s.downcase]
    def delete_header(k) = @headers.delete(k.to_s.downcase)

    def redirect(target, status = 302)
      @status = status
      @headers["location"] = target.to_s
    end

    def finish
      [@status, @headers, @body]
    end

    alias to_a finish
  end
end
