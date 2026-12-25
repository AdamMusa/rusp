# Facet::S3 -- the S3 storage service for Facet::Storage: Amazon S3 and
# the S3-compatible stores (Cloudflare R2, MinIO, Backblaze B2, DigitalOcean
# Spaces, Wasabi, Ceph), over Facet::HTTP with AWS Signature Version 4.
#
#   # config/app.rb (`facet build` compiles this integration in; FACET_STORAGE_SERVICE overrides the choice)
#   Facet.storage_service :s3                 # or :disk, and FACET_STORAGE_SERVICE=s3 in production
#
#   S3_BUCKET=my-app-uploads
#   S3_REGION=eu-west-1                      # default us-east-1 ("auto" for R2)
#   S3_ACCESS_KEY_ID=... S3_SECRET_ACCESS_KEY=...   (or AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY)
#   S3_ENDPOINT=https://<account>.r2.cloudflarestorage.com   # anything but AWS
#   S3_FORCE_PATH_STYLE=1                    # http://host/bucket/key (MinIO)
#   S3_PREFIX=uploads/                       # optional key prefix
#
# With it, attachments (`has_one_attached`...) and keyed files
# (`Facet::Storage.put/get/exists?/delete`) live in the bucket; blob URLs
# stay the app's signed /facet/storage/... URLs, which answer with a 302 to
# a short-lived presigned S3 URL (so access control and expiry stay the
# app's, and the bytes never pass through a worker). Variants are made from
# a local copy and cached locally, as with the disk service.
#
#   Facet::S3.put("a/b.txt", "bytes", "text/plain") / get / head? / delete
#   Facet::S3.presigned_url("a/b.txt", 300, disposition: "attachment; filename=b.txt")
module Facet
  module S3
    class Error < Facet::Error; end

    #: (String, String) -> String
    def self.env(a, b)
      v = ENV[a].to_s
      v.empty? ? ENV[b].to_s : v
    end

    def self.bucket
      b = ENV["S3_BUCKET"].to_s
      raise Error, "S3_BUCKET is not set" if b.empty?
      b
    end

    def self.region
      r = ENV["S3_REGION"].to_s
      r.empty? ? "us-east-1" : r
    end

    def self.access_key
      S3.env("S3_ACCESS_KEY_ID", "AWS_ACCESS_KEY_ID")
    end

    def self.secret_key
      S3.env("S3_SECRET_ACCESS_KEY", "AWS_SECRET_ACCESS_KEY")
    end

    def self.prefix
      ENV["S3_PREFIX"].to_s
    end

    # [scheme, host header value, path of the key]
    #: (String) -> Array[String]
    def self.locate(key)
      ep = ENV["S3_ENDPOINT"].to_s
      path_style = ENV["S3_FORCE_PATH_STYLE"].to_s == "1"
      full = S3.prefix + key
      if ep.empty?
        host = path_style ? "s3.#{S3.region}.amazonaws.com" : "#{S3.bucket}.s3.#{S3.region}.amazonaws.com"
        return ["https", host, path_style ? "/" + S3.bucket + "/" + S3.uri_encode(full, false) : "/" + S3.uri_encode(full, false)]
      end
      m = ep.match(/\A(https?):\/\/([^\/]+)/)
      raise Error, "bad S3_ENDPOINT #{ep}" if m.nil?
      scheme = m[1].to_s
      host = m[2].to_s
      if path_style
        [scheme, host, "/" + S3.bucket + "/" + S3.uri_encode(full, false)]
      else
        [scheme, S3.bucket + "." + host, "/" + S3.uri_encode(full, false)]
      end
    end

    # RFC 3986 unreserved stay; everything else is %XX (and "/" too, unless
    # it separates a path).
    #: (String, bool) -> String
    def self.uri_encode(s, slash)
      out = +""
      s.each_byte do |b|
        if (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 46 || b == 95 || b == 126
          out << b.chr
        elsif b == 47 && !slash
          out << "/"
        else
          out << "%" << b.to_s(16).upcase.rjust(2, "0")
        end
      end
      out
    end

    #: (String) -> String
    def self.hex_sha256(s)
      Digest::SHA256.hexdigest(s)
    end

    # The SigV4 signing key and signature of a string to sign.
    #: (String, String, String, String) -> String
    def self.signature(secret, date, region, string_to_sign)
      k = Crypto.hmac_sha256("AWS4" + secret, date)
      k = Crypto.hmac_sha256(k, region)
      k = Crypto.hmac_sha256(k, "s3")
      k = Crypto.hmac_sha256(k, "aws4_request")
      Digest.hex(Crypto.hmac_sha256(k, string_to_sign))
    end

    # The canonical request (SigV4 task 1). headers: lower-case names.
    #: (String, String, String, Hash[String, String], String) -> Array[String]
    def self.canonical(verb, path, query, headers, payload_hash)
      names = headers.keys.sort
      ch = names.map { |n| n + ":" + headers[n].to_s.strip + "\n" }.join
      signed = names.join(";")
      [verb + "\n" + path + "\n" + query + "\n" + ch + "\n" + signed + "\n" + payload_hash, signed]
    end

    # "20130524T000000Z" for a Time.
    def self.amz_date(t)
      t.utc.strftime("%Y%m%dT%H%M%SZ")
    end

    # The Authorization header for a request (and the x-amz headers it
    # signs, added to `headers`).
    #: (String, String, String, String, Hash[String, String], String, String, String, String, String) -> String
    def self.authorization(verb, host, path, query, headers, payload_hash, amzdate, region, access, secret)
      date = amzdate[0, 8].to_s
      h = Params.table
      headers.each { |k, v| h[k.downcase] = v }
      h["host"] = host
      h["x-amz-date"] = amzdate
      h["x-amz-content-sha256"] = payload_hash
      creq = S3.canonical(verb, path, query, h, payload_hash)
      scope = "#{date}/#{region}/s3/aws4_request"
      sts = "AWS4-HMAC-SHA256\n#{amzdate}\n#{scope}\n" + S3.hex_sha256(creq[0])
      "AWS4-HMAC-SHA256 Credential=#{access}/#{scope}, SignedHeaders=#{creq[1]}, Signature=" +
        S3.signature(secret, date, region, sts)
    end

    # A presigned GET URL (SigV4 query authentication), `expires_in`
    # seconds (at most 7 days).
    def self.presigned_url(key, expires_in, disposition: "", content_type: "", now: nil)
      loc = S3.locate(key)
      t = now.nil? ? Time.now : now
      amzdate = S3.amz_date(t)
      date = amzdate[0, 8].to_s
      scope = "#{date}/#{S3.region}/s3/aws4_request"
      q = Params.table
      q["X-Amz-Algorithm"] = "AWS4-HMAC-SHA256"
      q["X-Amz-Credential"] = S3.access_key + "/" + scope
      q["X-Amz-Date"] = amzdate
      q["X-Amz-Expires"] = [[expires_in.to_i, 1].max, 604_800].min.to_s
      q["X-Amz-SignedHeaders"] = "host"
      q["response-content-disposition"] = disposition unless disposition.empty?
      q["response-content-type"] = content_type unless content_type.empty?
      query = q.keys.sort.map { |k| S3.uri_encode(k, true) + "=" + S3.uri_encode(q[k].to_s, true) }.join("&")
      h = Params.table
      h["host"] = loc[1]
      creq = S3.canonical("GET", loc[2], query, h, "UNSIGNED-PAYLOAD")
      sts = "AWS4-HMAC-SHA256\n#{amzdate}\n#{scope}\n" + S3.hex_sha256(creq[0])
      "#{loc[0]}://#{loc[1]}#{loc[2]}?#{query}&X-Amz-Signature=" + S3.signature(S3.secret_key, date, S3.region, sts)
    end

    # A presigned PUT for a direct upload: the signature covers the content
    # type and the SHA-256 checksum header, so S3 takes only those bytes.
    #: (String, Integer, String, String) -> String
    def self.presigned_put_url(key, expires_in, content_type, checksum_b64, now: nil)
      loc = S3.locate(key)
      t = now.nil? ? Time.now : now
      amzdate = S3.amz_date(t)
      date = amzdate[0, 8].to_s
      scope = "#{date}/#{S3.region}/s3/aws4_request"
      q = Params.table
      q["X-Amz-Algorithm"] = "AWS4-HMAC-SHA256"
      q["X-Amz-Credential"] = S3.access_key + "/" + scope
      q["X-Amz-Date"] = amzdate
      q["X-Amz-Expires"] = [[expires_in.to_i, 1].max, 604_800].min.to_s
      q["X-Amz-SignedHeaders"] = "content-type;host;x-amz-checksum-sha256"
      query = q.keys.sort.map { |k| S3.uri_encode(k, true) + "=" + S3.uri_encode(q[k].to_s, true) }.join("&")
      h = Params.table
      h["content-type"] = content_type
      h["host"] = loc[1]
      h["x-amz-checksum-sha256"] = checksum_b64
      creq = S3.canonical("PUT", loc[2], query, h, "UNSIGNED-PAYLOAD")
      sts = "AWS4-HMAC-SHA256\n#{amzdate}\n#{scope}\n" + S3.hex_sha256(creq[0])
      "#{loc[0]}://#{loc[1]}#{loc[2]}?#{query}&X-Amz-Signature=" + S3.signature(S3.secret_key, date, S3.region, sts)
    end

    def self.request(verb, key, body, extra)
      loc = S3.locate(key)
      payload_hash = S3.hex_sha256(body)
      amzdate = S3.amz_date(Time.now)
      hdrs = Params.table
      extra.each { |k, v| hdrs[k] = v }
      auth = S3.authorization(verb, loc[1], loc[2], "", hdrs, payload_hash, amzdate, S3.region, S3.access_key, S3.secret_key)
      hdrs["x-amz-date"] = amzdate
      hdrs["x-amz-content-sha256"] = payload_hash
      hdrs["Authorization"] = auth
      url = "#{loc[0]}://#{loc[1]}#{loc[2]}"
      case verb
      when "PUT" then HTTP.put(url, body: body, headers: hdrs, timeout: 30, redirects: 0)
      when "DELETE" then HTTP.delete(url, headers: hdrs, timeout: 30, redirects: 0)
      when "HEAD" then HTTP.head(url, headers: hdrs, timeout: 30, redirects: 0)
      else HTTP.get(url, headers: hdrs, timeout: 30, redirects: 0)
      end
    end

    def self.put(key, bytes, content_type = "application/octet-stream")
      h = Params.table
      h["content-type"] = content_type.empty? ? "application/octet-stream" : content_type
      res = S3.request("PUT", key, bytes.b, h)
      raise Error, "S3 PUT #{key}: HTTP #{res.status} #{res.body[0, 200]}" unless res.ok?
      true
    end

    # The object's bytes, or nil when there is none.
    def self.get(key)
      res = S3.request("GET", key, "", Params.table)
      return nil if res.status == 404
      raise Error, "S3 GET #{key}: HTTP #{res.status}" unless res.ok?
      res.body.b
    end

    def self.head?(key)
      res = S3.request("HEAD", key, "", Params.table)
      return false if res.status == 404
      raise Error, "S3 HEAD #{key}: HTTP #{res.status}" unless res.ok?
      true
    end

    def self.delete(key)
      res = S3.request("DELETE", key, "", Params.table)
      raise Error, "S3 DELETE #{key}: HTTP #{res.status}" unless res.ok? || res.status == 404
      true
    end
  end

  module S3
    # The storage service registered as "s3" (Facet::StorageService).
    class Service < StorageService
      #: (String, String, String) -> void
      def put(key, bytes, content_type)
        S3.put(key, bytes, content_type)
        nil
      end

      #: (String) -> String?
      def get(key)
        S3.get(key)
      end

      #: (String) -> bool
      def exists?(key)
        S3.head?(key)
      end

      #: (String) -> void
      def delete(key)
        S3.delete(key)
        nil
      end

      #: (String, Integer, String, String) -> String
      def url(key, expires_in, disposition, content_type)
        S3.presigned_url(key, expires_in, disposition: disposition, content_type: content_type)
      end

      #: (String, Integer, String, String) -> String
      def put_url(key, expires_in, content_type, checksum_b64)
        S3.presigned_put_url(key, expires_in, content_type, checksum_b64)
      end

      # The signature covers the content type and S3's SHA-256 checksum header.
      #: (String, String) -> Hash[String, String]
      def put_headers(content_type, checksum_b64)
        h = Params.table
        h["Content-Type"] = content_type
        h["x-amz-checksum-sha256"] = checksum_b64
        h
      end

      #: () -> bool
      def verifies_sha256?
        true
      end

      #: () -> String
      def name
        "s3"
      end
    end
  end

  Facet.register_storage_service("s3", S3::Service.new)
end
