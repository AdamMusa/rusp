# Facet::GoogleAuth -- Google Cloud credentials, for the GCS service (and
# any other Google API an app calls through Facet::HTTP):
#
# 1. a service-account JSON key: GCS_CREDENTIALS_JSON (the JSON itself),
#    else the file GCS_CREDENTIALS or GOOGLE_APPLICATION_CREDENTIALS names.
#    Access tokens come from an RS256-signed JWT exchanged at the key's
#    token_uri (OAuth 2.0 JWT bearer grant, RFC 7523); signatures (V4
#    signed URLs) are made locally with the key (Facet::RSA, timing-safe C);
# 2. otherwise the GCE / Cloud Run / GKE metadata server
#    (GCE_METADATA_HOST, default metadata.google.internal): the instance's
#    service account gives the token, and signatures go through the IAM
#    Credentials API's signBlob (the account needs
#    roles/iam.serviceAccountTokenCreator on itself).
#
#   Facet::GoogleAuth.access_token            # "ya29...." (cached until a minute before it expires)
#   Facet::GoogleAuth.client_email            # the service account
#   Facet::GoogleAuth.sign(bytes)             # RSA-SHA256 (PKCS #1 v1.5) signature, raw bytes
#
# Tokens are cached per process and refreshed a minute before they
# expire. Every fetch is an HTTPS call that blocks the calling worker
# (about one an hour per process; signed URLs made with a key file need
# no call). The private key never leaves the process and is never logged.
# (Core libraries come from the manifest's `needs`: crypto/rsa, net/http_client.)

module Facet
  module GoogleAuth
    class Error < Facet::Error; end

    SCOPE = "https://www.googleapis.com/auth/devstorage.read_write"

    @@loaded = false
    @@email = ""
    @@token_uri = ""
    @@key_id = ""
    @@key = nil
    @@token = ""
    @@token_exp = 0
    @@metadata = false

    # The parsed key file: [client_email, token_uri, private_key_id, PEM].
    # Raises GoogleAuth::Error on anything malformed (never echoing the key).
    #: (String) -> Array[String]
    def self.parse_credentials(text)
      raise Error, "Google credentials: not UTF-8 text" unless text.dup.force_encoding(Encoding::UTF_8).valid_encoding?
      v = begin
        JSON.parse_untrusted(text)
      rescue JSON::ParserError => e
        raise Error, "Google credentials: not JSON (#{e.message[0, 60]})"
      end
      raise Error, "Google credentials: not a JSON object" unless v.is_a?(Hash)
      type = v["type"].to_s
      raise Error, "Google credentials: type #{type[0, 40].inspect} is not supported (a service_account key is)" unless type == "service_account"
      email = v["client_email"].to_s
      pem = v["private_key"].to_s
      raise Error, "Google credentials: no client_email" if email.empty? || !email.include?("@")
      raise Error, "Google credentials: no private_key" if pem.empty?
      uri = v["token_uri"].to_s
      uri = "https://oauth2.googleapis.com/token" if uri.empty?
      raise Error, "Google credentials: token_uri must be http(s)" unless uri.start_with?("https://") || uri.start_with?("http://")
      [email, uri, v["private_key_id"].to_s, pem]
    end

    #: () -> String
    def self.credentials_text
      inline = ENV["GCS_CREDENTIALS_JSON"].to_s
      return inline unless inline.empty?
      path = ENV["GCS_CREDENTIALS"].to_s
      path = ENV["GOOGLE_APPLICATION_CREDENTIALS"].to_s if path.empty?
      return "" if path.empty?
      raise Error, "Google credentials: #{path} does not exist" unless File.exist?(path)
      File.read(path)
    end

    def self.load
      return if @@loaded
      text = GoogleAuth.credentials_text
      if text.empty?
        @@metadata = true
      else
        c = GoogleAuth.parse_credentials(text)
        @@email = c[0]
        @@token_uri = c[1]
        @@key_id = c[2]
        @@key = begin
          RSA::PrivateKey.from_pem(c[3])
        rescue RSA::Error => e
          raise Error, "Google credentials: #{e.message}"
        end
      end
      @@loaded = true
    end

    # Forgets the credentials and the token (tests; key rotation).
    def self.reset!
      @@loaded = false
      @@email = ""
      @@key = nil
      @@token = ""
      @@token_exp = 0
      @@metadata = false
    end

    #: () -> bool
    def self.metadata?
      GoogleAuth.load
      @@metadata
    end

    #: () -> String
    def self.metadata_base
      h = ENV["GCE_METADATA_HOST"].to_s
      h = "metadata.google.internal" if h.empty?
      "http://#{h}/computeMetadata/v1/instance/service-accounts/default"
    end

    #: (String) -> Facet::HTTPResponse
    def self.metadata_get(path)
      h = Params.table
      h["Metadata-Flavor"] = "Google"
      begin
        HTTP.get(GoogleAuth.metadata_base + path, headers: h, timeout: 5, redirects: 0)
      rescue HTTP::Error => e
        raise Error, "Google metadata server: #{e.message} (no GCS_CREDENTIALS / GOOGLE_APPLICATION_CREDENTIALS key either)"
      end
    end

    #: () -> String
    def self.client_email
      GoogleAuth.load
      if @@metadata && @@email.empty?
        res = GoogleAuth.metadata_get("/email")
        raise Error, "Google metadata server: HTTP #{res.status} for the service account" unless res.ok?
        @@email = res.body.strip
      end
      @@email
    end

    # base64url without padding
    #: (String) -> String
    def self.b64u(s)
      Base64.urlsafe_encode64(s, padding: false)
    end

    # The signed JWT a service account presents at its token_uri.
    #: (Integer) -> String
    def self.assertion(now)
      GoogleAuth.load
      key = @@key
      raise Error, "no service-account key" if key.nil?
      scope = ENV["GCS_SCOPE"].to_s
      scope = SCOPE if scope.empty?
      head = "{\"alg\":\"RS256\",\"typ\":\"JWT\"" + (@@key_id.empty? ? "" : ",\"kid\":" + JSON.generate(@@key_id)) + "}"
      claims = "{\"iss\":#{JSON.generate(@@email)},\"scope\":#{JSON.generate(scope)},\"aud\":#{JSON.generate(@@token_uri)}," \
               "\"iat\":#{now},\"exp\":#{now + 3600}}"
      signing = GoogleAuth.b64u(head) + "." + GoogleAuth.b64u(claims)
      signing + "." + GoogleAuth.b64u(key.sign_pkcs1(RSA::SHA256, signing))
    end

    # A valid access token (fetched when missing or within a minute of
    # expiring).
    #: () -> String
    def self.access_token
      GoogleAuth.load
      now = Time.now.to_i
      return @@token if !@@token.empty? && now < @@token_exp - 60
      res = if @@metadata
              GoogleAuth.metadata_get("/token")
            else
              begin
                HTTP.post(@@token_uri, form: { "grant_type" => "urn:ietf:params:oauth:grant-type:jwt-bearer",
                                               "assertion" => GoogleAuth.assertion(now) }, timeout: 10, redirects: 0)
              rescue HTTP::Error => e
                raise Error, "Google token request: #{e.message}"
              end
            end
      raise Error, "Google token request: HTTP #{res.status} #{res.body[0, 200]}" unless res.ok?
      v = begin
        JSON.parse_untrusted(res.body)
      rescue JSON::ParserError
        nil
      end
      raise Error, "Google token request: not a token response" unless v.is_a?(Hash)
      tok = v["access_token"].to_s
      raise Error, "Google token request: no access_token" if tok.empty? || tok.match?(/[\r\n]/)
      life = v["expires_in"].to_s.to_i
      life = 3600 if life <= 0
      @@token = tok
      @@token_exp = now + life
      tok
    end

    # RSA-SHA256 PKCS #1 v1.5 signature of bytes: with the key, or through
    # the IAM Credentials signBlob API on the metadata server's account.
    #: (String) -> String
    def self.sign(bytes)
      GoogleAuth.load
      key = @@key
      return key.sign_pkcs1(RSA::SHA256, bytes) unless key.nil?
      email = GoogleAuth.client_email
      base = ENV["GCS_IAM_ENDPOINT"].to_s
      base = "https://iamcredentials.googleapis.com" if base.empty?
      h = Params.table
      h["Authorization"] = "Bearer " + GoogleAuth.access_token
      res = begin
        HTTP.post(base.sub(%r{/+\z}, "") + "/v1/projects/-/serviceAccounts/" + Params.escape(email) + ":signBlob",
                  json: { "payload" => Base64.strict_encode64(bytes) }, headers: h, timeout: 10, redirects: 0)
      rescue HTTP::Error => e
        raise Error, "IAM signBlob: #{e.message}"
      end
      raise Error, "IAM signBlob: HTTP #{res.status} #{res.body[0, 200]}" unless res.ok?
      v = begin
        JSON.parse_untrusted(res.body)
      rescue JSON::ParserError
        nil
      end
      raise Error, "IAM signBlob: not a signBlob response" unless v.is_a?(Hash)
      sig = v["signedBlob"].to_s
      raise Error, "IAM signBlob: no signedBlob" if sig.empty?
      begin
        Base64.strict_decode64(sig)
      rescue ArgumentError
        raise Error, "IAM signBlob: signedBlob is not base64"
      end
    end
  end
end
