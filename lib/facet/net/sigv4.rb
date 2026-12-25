# Facet::SigV4 -- AWS Signature Version 4 for any AWS service (SES, SNS,
# SQS, ...): the canonical request, the string to sign, the derived
# signing key and the Authorization header. Facet::S3 keeps its own copy
# (service "s3", presigned URLs); this one takes the service name.
#
#   h = { "content-type" => "application/json" }
#   auth = Facet::SigV4.sign("POST", "email.eu-west-1.amazonaws.com", "/v2/email/outbound-emails", "",
#                            h, body, "ses", "eu-west-1", key_id, secret, session_token)
#   # h now also holds host, x-amz-date, x-amz-content-sha256 (and
#   # x-amz-security-token); send them (but host, which Facet::HTTP writes
#   # itself) with "Authorization" => auth.
#
# Checked against the get-vanilla and IAM ListUsers examples of Amazon's
# SigV4 documentation (test/unit/integrations_test.rb).
module Facet
  module SigV4
    #: (String, String, String, String, String) -> String
    def self.signature(secret, date, region, service, string_to_sign)
      k = Crypto.hmac_sha256("AWS4" + secret, date)
      k = Crypto.hmac_sha256(k, region)
      k = Crypto.hmac_sha256(k, service)
      k = Crypto.hmac_sha256(k, "aws4_request")
      Digest.hex(Crypto.hmac_sha256(k, string_to_sign))
    end

    # The canonical request and the signed-header list. headers: lower-case
    # names (values trimmed, inner runs of spaces folded, as AWS does).
    #: (String, String, String, Hash[String, String], String) -> Array[String]
    def self.canonical(verb, path, query, headers, payload_hash)
      names = headers.keys.sort
      ch = names.map { |n| n + ":" + headers[n].to_s.strip.gsub(/ +/, " ") + "\n" }.join
      signed = names.join(";")
      [verb + "\n" + path + "\n" + query + "\n" + ch + "\n" + signed + "\n" + payload_hash, signed]
    end

    # The Authorization header for one request at `amzdate`
    # ("20150830T123600Z"); `headers` (lower-case names) must already hold
    # host and x-amz-date and every other header to be signed.
    #: (String, String, String, Hash[String, String], String, String, String, String, String, String) -> String
    def self.authorization(verb, path, query, headers, payload_hash, amzdate, service, region, access, secret)
      date = amzdate[0, 8].to_s
      creq = SigV4.canonical(verb, path, query, headers, payload_hash)
      scope = "#{date}/#{region}/#{service}/aws4_request"
      sts = "AWS4-HMAC-SHA256\n#{amzdate}\n#{scope}\n" + Digest::SHA256.hexdigest(creq[0])
      "AWS4-HMAC-SHA256 Credential=#{access}/#{scope}, SignedHeaders=#{creq[1]}, Signature=" +
        SigV4.signature(secret, date, region, service, sts)
    end

    #: (Time) -> String
    def self.amz_date(t)
      t.utc.strftime("%Y%m%dT%H%M%SZ")
    end

    # Signs a request now: adds host, x-amz-date, x-amz-content-sha256 and
    # (with temporary credentials) x-amz-security-token to `headers`
    # (lower-case names) and answers the Authorization value.
    def self.sign(verb, host, path, query, headers, body, service, region, access, secret, token = "", now: nil)
      t = now.nil? ? Time.now : now
      amzdate = SigV4.amz_date(t)
      payload_hash = Digest::SHA256.hexdigest(body)
      headers["host"] = host
      headers["x-amz-date"] = amzdate
      headers["x-amz-content-sha256"] = payload_hash
      headers["x-amz-security-token"] = token unless token.empty?
      SigV4.authorization(verb, path, query, headers, payload_hash, amzdate, service, region, access, secret)
    end
  end
end
