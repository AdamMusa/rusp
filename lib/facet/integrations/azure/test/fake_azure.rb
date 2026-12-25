# A fake Azure Blob Storage endpoint (CRuby), path-style like Azurite:
#
#   FakeAzure.start(port)    # http://127.0.0.1:<port>/<account>/<container>/<blob>
#
# It rebuilds each request's Shared Key string to sign (Blob service,
# version 2015-02-21 and later) from what it received and checks the
# HMAC-SHA256 under the account key, or checks a service SAS (signed
# version 2020-12-06 and later: permissions, start, expiry, protocol,
# resource, response headers) on the query. Put Blob needs
# x-ms-blob-type: BlockBlob; a create-only SAS ("c") cannot overwrite.
# FakeAzure::LOG collects [kind, detail, ok].
require "socket"
require "openssl"
require "base64"
require "uri"
require "time"

module FakeAzure
  ACCOUNT = "devstoreaccount1"
  KEY_B64 = Base64.strict_encode64(Random.bytes(64))
  CONTAINER = "facet-test"
  OBJECTS = {}
  TYPES = {}
  LOG = Queue.new

  def self.key = Base64.strict_decode64(KEY_B64)

  def self.hmac(data) = Base64.strict_encode64(OpenSSL::HMAC.digest("SHA256", key, data))

  def self.shared_key_ok?(verb, raw_path, raw_query, h)
    m = h["authorization"].to_s.match(/\ASharedKey #{ACCOUNT}:(\S+)\z/)
    return false unless m
    return false unless h["x-ms-version"] && h["x-ms-date"]
    date = Time.httpdate(h["x-ms-date"]) rescue nil
    return false if date.nil? || (date - Time.now).abs > 900
    std = %w[content-encoding content-language content-length content-md5 content-type date if-modified-since
             if-match if-none-match if-unmodified-since range].map do |n|
      v = h[n].to_s
      n == "content-length" && v == "0" ? "" : v
    end
    xms = h.keys.select { |k| k.start_with?("x-ms-") }.sort.map { |k| "#{k}:#{h[k].strip}\n" }.join
    res = "/#{ACCOUNT}#{raw_path}"
    URI.decode_www_form(raw_query).sort.each { |k, v| res += "\n#{k.downcase}:#{v}" }
    sts = "#{verb}\n" + std.map { |v| v + "\n" }.join + xms + res
    OpenSSL.fixed_length_secure_compare(m[1], hmac(sts)) rescue false
  end

  # nil when the SAS allows `verb`, else why not.
  def self.sas_error(verb, name, raw_query)
    q = URI.decode_www_form(raw_query).to_h
    return "version" unless q["sv"].to_s >= "2020-12-06"
    return "resource" unless q["sr"] == "b"
    se = Time.iso8601(q["se"].to_s) rescue nil
    st = q["st"].to_s.empty? ? nil : (Time.iso8601(q["st"].to_s) rescue :bad)
    return "expiry" if se.nil? || se < Time.now
    return "start" if st == :bad || (st && st > Time.now)
    return "protocol" unless q["spr"].to_s.split(",").include?("http") # (this fake speaks http)
    want = { "GET" => "r", "HEAD" => "r", "PUT" => "cw", "DELETE" => "d" }[verb]
    return "permission" unless q["sp"].to_s.chars.any? { |c| want.include?(c) }
    canonical = "/blob/#{ACCOUNT}/#{CONTAINER}/#{name}"
    sts = [q["sp"], q["st"], q["se"], canonical, q["si"], q["sip"], q["spr"], q["sv"], q["sr"], q["snapshot"], q["ses"],
           q["rscc"], q["rscd"], q["rsce"], q["rscl"], q["rsct"]].map(&:to_s).join("\n")
    return "signature" unless (OpenSSL.fixed_length_secure_compare(q["sig"].to_s, hmac(sts)) rescue false)
    nil
  end

  def self.reply(s, code, body = "", extra = {})
    s.write("HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\nx-ms-request-id: 1\r\nConnection: close\r\n" +
            extra.map { |k, v| "#{k}: #{v}\r\n" }.join + "\r\n" + body)
  end

  def self.handle(s)
    line = s.gets or return
    verb, target = line.split(" ")
    h = {}
    while (l = s.gets) && l != "\r\n"
      k, v = l.split(":", 2)
      h[k.downcase] = v.to_s.strip
    end
    body = h["content-length"] ? s.read(h["content-length"].to_i).to_s : ""
    raw_path, raw_query = target.split("?", 2)
    raw_query ||= ""
    m = raw_path.match(%r{\A/#{ACCOUNT}/#{CONTAINER}/(.+)\z})
    return reply(s, 404, "<Error><Code>ContainerNotFound</Code></Error>") unless m
    name = URI.decode_www_form_component(m[1].gsub("+", "%2B"))
    q = URI.decode_www_form(raw_query).to_h
    if q.key?("sig")
      err = sas_error(verb, name, raw_query)
      LOG << [:sas, "#{verb} #{name}", err.nil?, err]
      return reply(s, 403, "<Error><Code>AuthenticationFailed</Code><AuthenticationErrorDetail>#{err}</AuthenticationErrorDetail></Error>") if err
      if verb == "PUT" && !q["sp"].to_s.include?("w") && OBJECTS.key?(name)
        return reply(s, 409, "<Error><Code>BlobAlreadyExists</Code></Error>") # a create-only SAS
      end
    else
      ok = shared_key_ok?(verb, raw_path, raw_query, h)
      LOG << [:shared_key, "#{verb} #{name}", ok]
      return reply(s, 403, "<Error><Code>AuthenticationFailed</Code></Error>") unless ok
    end
    case verb
    when "PUT"
      return reply(s, 400, "<Error><Code>MissingRequiredHeader</Code></Error>") unless h["x-ms-blob-type"] == "BlockBlob"
      OBJECTS[name] = body
      TYPES[name] = h["content-type"].to_s
      reply(s, 201)
    when "GET"
      return reply(s, 404, "<Error><Code>BlobNotFound</Code></Error>") unless OBJECTS.key?(name)
      reply(s, 200, OBJECTS[name], "Content-Type" => (q["rsct"] || TYPES[name]).to_s, "Content-Disposition" => q["rscd"].to_s)
    when "HEAD"
      OBJECTS.key?(name) ? s.write("HTTP/1.1 200 OK\r\nContent-Length: #{OBJECTS[name].bytesize}\r\nConnection: close\r\n\r\n") : reply(s, 404)
    when "DELETE" then OBJECTS.delete(name) ? reply(s, 202) : reply(s, 404, "<Error><Code>BlobNotFound</Code></Error>")
    else reply(s, 405)
    end
  end

  def self.start(port)
    srv = TCPServer.new("127.0.0.1", port)
    Thread.new do
      loop do
        c = srv.accept
        Thread.new(c) do |s|
          handle(s)
        rescue StandardError => e
          warn "fake azure: #{e.class}: #{e.message}"
        ensure
          s.close rescue nil
        end
      end
    end
    srv
  end
end
