# A fake of the Google services Rusp::GCS talks to (CRuby; OpenSSL is
# only the checking side), on two local ports:
#
#   FakeGoogle.start(port, metadata_port)
#
# * POST /token -- the OAuth 2.0 JWT bearer grant: the assertion's RS256
#   signature is verified with the service account's public key, and its
#   iss / aud / scope / iat / exp checked;
# * the metadata server (metadata_port): /computeMetadata/v1/instance/
#   service-accounts/default/{token,email}, only with Metadata-Flavor: Google;
# * POST /v1/projects/-/serviceAccounts/<email>:signBlob -- IAM Credentials,
#   bearer token required;
# * the Cloud Storage XML API: PUT/GET/HEAD/DELETE /<bucket>/<object> with
#   a bearer token it issued, or with a V4 signed URL (GOOG4-RSA-SHA256)
#   whose canonical request it rebuilds from what it received and whose
#   signature it verifies; expiry, signed headers and
#   x-goog-if-generation-match: 0 are enforced.
#
# FakeGoogle::LOG collects [kind, detail, ok] for the tests to inspect.
require "socket"
require "openssl"
require "json"
require "base64"
require "uri"
require "time"

module FakeGoogle
  KEY = OpenSSL::PKey::RSA.new(2048)
  EMAIL = "rusp-test@rusp-test.iam.gserviceaccount.com"
  BUCKET = "rusp-gcs-test"
  OBJECTS = {}
  TYPES = {}
  TOKENS = {}
  LOG = Queue.new
  @token_life = 3600
  @token_count = 0
  @port = 0

  class << self
    attr_accessor :token_life, :token_count, :port
  end

  def self.key_json(port)
    JSON.generate("type" => "service_account", "project_id" => "rusp-test", "private_key_id" => "k1",
                  "private_key" => KEY.private_to_pem, "client_email" => EMAIL,
                  "token_uri" => "http://127.0.0.1:#{port}/token")
  end

  def self.b64u_decode(s) = Base64.urlsafe_decode64(s + "=" * ((4 - s.size % 4) % 4))

  def self.enc(s) = s.b.gsub(/[^A-Za-z0-9\-._~]/n) { |c| "%%%02X" % c.ord }

  def self.issue
    @token_count += 1
    t = "ya29.fake-#{@token_count}-#{rand(1 << 30)}"
    TOKENS[t] = Time.now.to_i + @token_life
    JSON.generate("access_token" => t, "expires_in" => @token_life, "token_type" => "Bearer")
  end

  def self.bearer_ok?(h)
    m = h["authorization"].to_s.match(/\ABearer (\S+)\z/)
    m && TOKENS[m[1]] && TOKENS[m[1]] > Time.now.to_i
  end

  # The JWT bearer grant (RFC 7523) as Google checks it.
  def self.token(body)
    f = URI.decode_www_form(body).to_h
    return [400, "{\"error\":\"unsupported_grant_type\"}"] unless f["grant_type"] == "urn:ietf:params:oauth:grant-type:jwt-bearer"
    parts = f["assertion"].to_s.split(".")
    return [400, "{\"error\":\"invalid_grant\"}"] unless parts.size == 3
    head = JSON.parse(b64u_decode(parts[0]))
    claims = JSON.parse(b64u_decode(parts[1]))
    ok = head["alg"] == "RS256" && head["kid"] == "k1" &&
         KEY.public_key.verify("SHA256", b64u_decode(parts[2]), parts[0] + "." + parts[1]) &&
         claims["iss"] == EMAIL && claims["aud"] == "http://127.0.0.1:#{@port}/token" &&
         claims["scope"].to_s.include?("devstorage") && claims["exp"].to_i - claims["iat"].to_i <= 3600 &&
         (claims["iat"].to_i - Time.now.to_i).abs < 300
    LOG << [:token, claims["iss"], ok]
    ok ? [200, issue] : [400, "{\"error\":\"invalid_grant\",\"error_description\":\"Invalid JWT Signature.\"}"]
  end

  # A V4 signed request: rebuilt and verified; nil when fine, else the error.
  def self.signed_error(verb, raw_path, raw_query, h)
    q = URI.decode_www_form(raw_query).to_h
    return "algorithm" unless q["X-Goog-Algorithm"] == "GOOG4-RSA-SHA256"
    cred = q["X-Goog-Credential"].to_s.split("/")
    return "credential" unless cred.size == 5 && cred[0] == EMAIL && cred[2] == "auto" && cred[3] == "storage" && cred[4] == "goog4_request"
    date = Time.strptime(q["X-Goog-Date"].to_s + "+0000", "%Y%m%dT%H%M%SZ%z") rescue nil
    return "date" if date.nil? || cred[1] != q["X-Goog-Date"].to_s[0, 8]
    exp = q["X-Goog-Expires"].to_i
    return "expires" if exp < 1 || exp > 604_800
    return "expired" if Time.now > date + exp
    return "not yet valid" if date > Time.now + 60
    signed = q["X-Goog-SignedHeaders"].to_s.split(";")
    return "host not signed" unless signed.include?("host")
    canon_q = q.reject { |k, _| k == "X-Goog-Signature" }.sort.map { |k, v| enc(k) + "=" + enc(v) }.join("&")
    ch = signed.map { |n| "#{n}:#{h[n].to_s.strip}\n" }.join
    creq = "#{verb}\n#{raw_path}\n#{canon_q}\n#{ch}\n#{signed.join(";")}\nUNSIGNED-PAYLOAD"
    sts = "GOOG4-RSA-SHA256\n#{q["X-Goog-Date"]}\n#{cred[1]}/auto/storage/goog4_request\n#{OpenSSL::Digest::SHA256.hexdigest(creq)}"
    sig = [q["X-Goog-Signature"].to_s].pack("H*")
    return "signature" unless KEY.public_key.verify("SHA256", sig, sts)
    nil
  end

  def self.reply(s, code, body = "", extra = {})
    s.write("HTTP/1.1 #{code} X\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n" +
            extra.map { |k, v| "#{k}: #{v}\r\n" }.join + "\r\n" + body)
  end

  def self.handle(s, metadata)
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
    if metadata
      return reply(s, 403, "Missing Metadata-Flavor:Google header") unless h["metadata-flavor"] == "Google"
      LOG << [:metadata, raw_path, true]
      case raw_path
      when "/computeMetadata/v1/instance/service-accounts/default/token" then return reply(s, 200, issue)
      when "/computeMetadata/v1/instance/service-accounts/default/email" then return reply(s, 200, EMAIL)
      else return reply(s, 404)
      end
    end
    return reply(s, *token(body)) if verb == "POST" && raw_path == "/token"
    if verb == "POST" && raw_path.end_with?(":signBlob")
      ok = bearer_ok?(h) && raw_path == "/v1/projects/-/serviceAccounts/#{enc(EMAIL)}:signBlob"
      LOG << [:sign_blob, raw_path, ok]
      return reply(s, 403, "{\"error\":{\"code\":403}}") unless ok
      payload = Base64.strict_decode64(JSON.parse(body)["payload"])
      return reply(s, 200, JSON.generate("keyId" => "k1", "signedBlob" => Base64.strict_encode64(KEY.sign("SHA256", payload))))
    end
    m = raw_path.match(%r{\A/#{BUCKET}/(.+)\z})
    return reply(s, 404, "NoSuchBucket") unless m
    name = URI.decode_www_form_component(m[1].gsub("+", "%2B"))
    if raw_query.include?("X-Goog-Signature=")
      err = signed_error(verb, raw_path, raw_query, h)
      LOG << [:signed, "#{verb} #{name}", err.nil?, err]
      return reply(s, 403, "<Error><Code>SignatureDoesNotMatch</Code><Message>#{err}</Message></Error>") if err
      q = URI.decode_www_form(raw_query).to_h
      case verb
      when "GET"
        return reply(s, 404, "NoSuchKey") unless OBJECTS.key?(name)
        return reply(s, 200, OBJECTS[name], "Content-Type" => q["response-content-type"] || TYPES[name],
                                            "Content-Disposition" => q["response-content-disposition"].to_s)
      when "PUT"
        if h["x-goog-if-generation-match"] == "0" && OBJECTS.key?(name)
          return reply(s, 412, "<Error><Code>PreconditionFailed</Code></Error>")
        end
        range = h["x-goog-content-length-range"].to_s
        unless range.empty?
          lo, hi = range.split(",").map(&:to_i)
          return reply(s, 400, "<Error><Code>EntityTooLarge</Code></Error>") unless body.bytesize.between?(lo, hi)
        end
        OBJECTS[name] = body
        TYPES[name] = h["content-type"].to_s
        return reply(s, 200)
      end
      return reply(s, 405)
    end
    ok = bearer_ok?(h)
    LOG << [:api, "#{verb} #{name}", ok]
    return reply(s, 401, "<Error><Code>AuthenticationRequired</Code></Error>") unless ok
    case verb
    when "PUT"
      OBJECTS[name] = body
      TYPES[name] = h["content-type"].to_s
      reply(s, 200)
    when "GET" then OBJECTS.key?(name) ? reply(s, 200, OBJECTS[name], "Content-Type" => TYPES[name].to_s) : reply(s, 404, "NoSuchKey")
    when "HEAD" then OBJECTS.key?(name) ? s.write("HTTP/1.1 200 OK\r\nContent-Length: #{OBJECTS[name].bytesize}\r\nConnection: close\r\n\r\n") : reply(s, 404)
    when "DELETE" then OBJECTS.delete(name) ? reply(s, 204) : reply(s, 404, "NoSuchKey")
    else reply(s, 405)
    end
  end

  def self.serve(port, metadata)
    srv = TCPServer.new("127.0.0.1", port)
    Thread.new do
      loop do
        c = srv.accept
        Thread.new(c) do |s|
          handle(s, metadata)
        rescue StandardError => e
          warn "fake google: #{e.class}: #{e.message}"
        ensure
          s.close rescue nil
        end
      end
    end
    srv
  end

  def self.start(port, metadata_port)
    @port = port
    [serve(port, false), serve(metadata_port, true)]
  end
end
