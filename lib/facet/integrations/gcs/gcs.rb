# Facet::GCS -- Google Cloud Storage as a Facet::Storage service, over
# the XML API with OAuth 2.0 bearer tokens (Facet::GoogleAuth), and V4
# signed URLs (GOOG4-RSA-SHA256) for downloads and direct uploads.
#
#   # config/app.rb (`facet build` compiles this integration in)
#   Facet.storage_service :gcs
#
#   GCS_BUCKET=my-app-uploads
#   GOOGLE_APPLICATION_CREDENTIALS=/etc/keys/sa.json   (or GCS_CREDENTIALS=..., or GCS_CREDENTIALS_JSON='{...}';
#                                                        none: the GCE / Cloud Run metadata server)
#   GCS_PREFIX=uploads/                                 optional key prefix
#   GCS_ENDPOINT=http://127.0.0.1:4443                  emulators and tests (STORAGE_EMULATOR_HOST works too)
#
#   Facet::GCS.put("a/b.txt", "bytes", "text/plain") / get / head? / delete
#   Facet::GCS.signed_url("a/b.txt", 300, disposition: "attachment; filename=b.txt")
#
# Every call blocks the calling worker for one HTTPS round trip (plus a
# token fetch about once an hour). Blob URLs stay the app's signed
# /facet/storage/... URLs, which redirect to a V4 signed URL; those are
# signed with the service account's key (about 5 ms of CPU for a 2048-bit
# key, timing-safe C) and cached per process for the minute they are
# valid in, so a busy blob costs one signature a minute.
module Facet
  module GCS
    class Error < Facet::Error; end

    URL_CACHE = {}
    URL_CACHE_MAX = 1024

    #: () -> String
    def self.bucket
      b = ENV["GCS_BUCKET"].to_s
      raise Error, "GCS_BUCKET is not set" if b.empty?
      b
    end

    #: () -> String
    def self.prefix
      ENV["GCS_PREFIX"].to_s
    end

    # [scheme, host]
    #: () -> Array[String]
    def self.endpoint
      ep = ENV["GCS_ENDPOINT"].to_s
      ep = ENV["STORAGE_EMULATOR_HOST"].to_s if ep.empty?
      return ["https", "storage.googleapis.com"] if ep.empty?
      ep = "http://" + ep unless ep.include?("://")
      m = ep.match(/\A(https?):\/\/([^\/]+)/)
      raise Error, "bad GCS_ENDPOINT #{ep}" if m.nil?
      [m[1].to_s, m[2].to_s]
    end

    # RFC 3986: unreserved bytes stay, the rest is %XX ("/" kept in paths).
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

    # "/bucket/object" (path-style, as signed URLs canonicalize it).
    #: (String) -> String
    def self.path(key)
      "/" + GCS.bucket + "/" + GCS.uri_encode(GCS.prefix + key, false)
    end

    #: (String, String, String, Hash[String, String]) -> Facet::HTTPResponse
    def self.request(verb, key, body, extra)
      ep = GCS.endpoint
      url = ep[0] + "://" + ep[1] + GCS.path(key)
      h = Params.table
      extra.each { |k, v| h[k] = v }
      h["Authorization"] = "Bearer " + GoogleAuth.access_token
      begin
        case verb
        when "PUT" then HTTP.put(url, body: body, headers: h, timeout: 30, redirects: 0)
        when "DELETE" then HTTP.delete(url, headers: h, timeout: 30, redirects: 0)
        when "HEAD" then HTTP.head(url, headers: h, timeout: 30, redirects: 0)
        else HTTP.get(url, headers: h, timeout: 30, redirects: 0)
        end
      rescue HTTP::Error => e
        raise Error, "GCS #{verb} #{key}: #{e.message}"
      end
    end

    def self.put(key, bytes, content_type = "application/octet-stream")
      h = Params.table
      h["Content-Type"] = content_type.empty? ? "application/octet-stream" : content_type
      res = GCS.request("PUT", key, bytes.b, h)
      raise Error, "GCS PUT #{key}: HTTP #{res.status} #{res.body[0, 200]}" unless res.ok?
      true
    end

    # The object's bytes, or nil when there is none.
    def self.get(key)
      res = GCS.request("GET", key, "", Params.table)
      return nil if res.status == 404
      raise Error, "GCS GET #{key}: HTTP #{res.status}" unless res.ok?
      res.body.b
    end

    def self.head?(key)
      res = GCS.request("HEAD", key, "", Params.table)
      return false if res.status == 404
      raise Error, "GCS HEAD #{key}: HTTP #{res.status}" unless res.ok?
      true
    end

    def self.delete(key)
      res = GCS.request("DELETE", key, "", Params.table)
      raise Error, "GCS DELETE #{key}: HTTP #{res.status}" unless res.ok? || res.status == 404
      true
    end

    # "20190201T190000Z"
    #: (Integer) -> String
    def self.stamp(t)
      Time.at(t).utc.strftime("%Y%m%dT%H%M%SZ")
    end

    # A V4 signed URL (GOOG4-RSA-SHA256): `verb` on `key` for `expires_in`
    # seconds (at most 7 days), signing `headers` (lower-case names; host is
    # always signed) and the extra query parameters. The date is the start
    # of the current minute and the lifetime is rounded up to a minute, so
    # the same request within a minute gives the same URL (cached).
    #: (String, String, Integer, Hash[String, String], Hash[String, String], Integer) -> String
    def self.sign_url(verb, key, expires_in, headers, query, now)
      ep = GCS.endpoint
      t0 = now - now % 60
      life = ((now + [expires_in, 1].max - t0 + 59) / 60) * 60
      life = 604_800 if life > 604_800
      datetime = GCS.stamp(t0)
      date = datetime[0, 8].to_s
      email = GoogleAuth.client_email
      scope = "#{date}/auto/storage/goog4_request"
      h = Params.table
      headers.each { |k, v| h[k.downcase] = v.to_s.strip }
      h["host"] = ep[1]
      names = h.keys.sort
      signed = names.join(";")
      q = Params.table
      query.each { |k, v| q[k] = v }
      q["X-Goog-Algorithm"] = "GOOG4-RSA-SHA256"
      q["X-Goog-Credential"] = email + "/" + scope
      q["X-Goog-Date"] = datetime
      q["X-Goog-Expires"] = life.to_s
      q["X-Goog-SignedHeaders"] = signed
      canonical_query = q.keys.sort.map { |k| GCS.uri_encode(k, true) + "=" + GCS.uri_encode(q[k].to_s, true) }.join("&")
      path = GCS.path(key)
      cache_key = verb + " " + path + "?" + canonical_query + " " + names.map { |n| n + ":" + h[n].to_s }.join("\n")
      hit = URL_CACHE[cache_key]
      return hit.to_s unless hit.nil?
      creq = verb + "\n" + path + "\n" + canonical_query + "\n" + names.map { |n| n + ":" + h[n].to_s + "\n" }.join + "\n" +
             signed + "\nUNSIGNED-PAYLOAD"
      sts = "GOOG4-RSA-SHA256\n#{datetime}\n#{scope}\n" + Digest::SHA256.hexdigest(creq)
      sig = GoogleAuth.sign(sts).unpack1("H*").to_s
      url = ep[0] + "://" + ep[1] + path + "?" + canonical_query + "&X-Goog-Signature=" + sig
      URL_CACHE.clear if URL_CACHE.size >= URL_CACHE_MAX
      URL_CACHE[cache_key] = url
      url
    end

    # A signed GET URL, with the response's Content-Disposition and
    # Content-Type set by the query (GCS honours response-content-*).
    def self.signed_url(key, expires_in, disposition: "", content_type: "", now: nil)
      q = Params.table
      q["response-content-disposition"] = disposition unless disposition.empty?
      q["response-content-type"] = content_type unless content_type.empty?
      GCS.sign_url("GET", key, expires_in.to_i, Params.table, q, now.nil? ? Time.now.to_i : now.to_i)
    end

    # A direct upload's PUT: the signature covers the content type and
    # x-goog-if-generation-match: 0 (create only: the URL cannot replace
    # an existing object).
    #: (String, Integer, String) -> String
    def self.signed_put_url(key, expires_in, content_type)
      GCS.sign_url("PUT", key, expires_in, GCS.put_headers(content_type), Params.table, Time.now.to_i)
    end

    #: (String) -> Hash[String, String]
    def self.put_headers(content_type)
      h = Params.table
      h["Content-Type"] = content_type
      h["x-goog-if-generation-match"] = "0"
      h
    end

    # The storage service registered as "gcs".
    class Service < StorageService
      #: (String, String, String) -> void
      def put(key, bytes, content_type)
        GCS.put(key, bytes, content_type)
        nil
      end

      #: (String) -> String?
      def get(key)
        GCS.get(key)
      end

      #: (String) -> bool
      def exists?(key)
        GCS.head?(key)
      end

      #: (String) -> void
      def delete(key)
        GCS.delete(key)
        nil
      end

      #: (String, Integer, String, String) -> String
      def url(key, expires_in, disposition, content_type)
        GCS.signed_url(key, expires_in, disposition: disposition, content_type: content_type)
      end

      #: (String, Integer, String, String) -> String
      def put_url(key, expires_in, content_type, checksum_b64)
        GCS.signed_put_url(key, expires_in, content_type)
      end

      #: (String, String) -> Hash[String, String]
      def put_headers(content_type, checksum_b64)
        GCS.put_headers(content_type)
      end

      #: () -> String
      def name
        "gcs"
      end
    end
  end

  Facet.register_storage_service("gcs", GCS::Service.new)
end
