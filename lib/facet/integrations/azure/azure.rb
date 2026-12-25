# Facet::Azure -- Azure Blob Storage as a Facet::Storage service: the
# Blob REST API with Shared Key authorization, and service SAS URLs for
# downloads and direct uploads.
#
#   # config/app.rb (`facet build` compiles this integration in)
#   Facet.storage_service :azure
#
#   AZURE_STORAGE_ACCOUNT=myaccount
#   AZURE_STORAGE_ACCESS_KEY=<base64 account key>
#   AZURE_STORAGE_CONTAINER=uploads
#   (or AZURE_STORAGE_CONNECTION_STRING="DefaultEndpointsProtocol=https;AccountName=...;AccountKey=...;EndpointSuffix=core.windows.net")
#   AZURE_STORAGE_ENDPOINT=http://127.0.0.1:10000/devstoreaccount1    Azurite, sovereign clouds, tests
#   AZURE_STORAGE_PREFIX=uploads/                                      optional key prefix
#
#   Facet::Azure.put("a/b.txt", "bytes", "text/plain") / get / head? / delete
#   Facet::Azure.sas_url("a/b.txt", 300, permissions: "r", disposition: "attachment; filename=b.txt")
#
# Every call blocks the calling worker for one HTTPS round trip. The
# account key signs requests (HMAC-SHA256) and SAS tokens; it is never
# sent or logged. Blob URLs stay the app's signed /facet/storage/... URLs,
# which redirect to a read-only SAS URL.
module Facet
  module Azure
    class Error < Facet::Error; end

    VERSION = "2022-11-02" # x-ms-version and the SAS signed version

    # AZURE_STORAGE_CONNECTION_STRING's fields.
    #: () -> Hash[String, String]
    def self.connection
      h = Params.table
      ENV["AZURE_STORAGE_CONNECTION_STRING"].to_s.split(";").each do |part|
        i = part.index("=")
        next if i.nil?
        h[part[0, i].to_s.strip] = part[(i + 1)..].to_s.strip
      end
      h
    end

    #: (String, String) -> String
    def self.setting(env, field)
      v = ENV[env].to_s
      v.empty? ? Azure.connection[field].to_s : v
    end

    #: () -> String
    def self.account
      a = Azure.setting("AZURE_STORAGE_ACCOUNT", "AccountName")
      raise Error, "AZURE_STORAGE_ACCOUNT is not set" if a.empty?
      a
    end

    # The account key, decoded.
    #: () -> String
    def self.key
      k = Azure.setting("AZURE_STORAGE_ACCESS_KEY", "AccountKey")
      raise Error, "AZURE_STORAGE_ACCESS_KEY is not set" if k.empty?
      begin
        Base64.strict_decode64(k)
      rescue ArgumentError
        raise Error, "AZURE_STORAGE_ACCESS_KEY is not base64"
      end
    end

    #: () -> String
    def self.container
      c = ENV["AZURE_STORAGE_CONTAINER"].to_s
      raise Error, "AZURE_STORAGE_CONTAINER is not set" if c.empty?
      c
    end

    # [scheme, host, base path ("" or "/devstoreaccount1")]
    #: () -> Array[String]
    def self.endpoint
      ep = ENV["AZURE_STORAGE_ENDPOINT"].to_s
      ep = Azure.connection["BlobEndpoint"].to_s if ep.empty?
      if ep.empty?
        c = Azure.connection
        proto = c["DefaultEndpointsProtocol"].to_s
        proto = "https" if proto.empty?
        suffix = c["EndpointSuffix"].to_s
        suffix = "core.windows.net" if suffix.empty?
        return [proto, "#{Azure.account}.blob.#{suffix}", ""]
      end
      m = ep.match(/\A(https?):\/\/([^\/]+)(\/[^?#]*)?/)
      raise Error, "bad AZURE_STORAGE_ENDPOINT #{ep}" if m.nil?
      [m[1].to_s, m[2].to_s, m[3].to_s.sub(%r{/+\z}, "")]
    end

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

    # The URL path of a blob: [base path]/container/name (encoded).
    #: (String) -> String
    def self.path(key)
      Azure.endpoint[2] + "/" + Azure.container + "/" + Azure.uri_encode(Azure.prefix + key, false)
    end

    #: () -> String
    def self.prefix
      ENV["AZURE_STORAGE_PREFIX"].to_s
    end

    #: (Integer) -> String
    def self.http_date(t)
      Time.at(t).utc.strftime("%a, %d %b %Y %H:%M:%S GMT")
    end

    #: (Integer) -> String
    def self.iso(t)
      Time.at(t).utc.strftime("%Y-%m-%dT%H:%M:%SZ")
    end

    #: (String, String) -> String
    def self.hmac_b64(key, data)
      Base64.strict_encode64(Crypto.hmac_sha256(key, data))
    end

    # The Shared Key string to sign (Blob service, version 2015-02-21 and
    # later: an empty Content-Length for a zero-length body). headers:
    # lower-case names.
    #: (String, String, Hash[String, String], Hash[String, String]) -> String
    def self.string_to_sign(verb, path, headers, query)
      std = %w[content-encoding content-language content-length content-md5 content-type date if-modified-since
               if-match if-none-match if-unmodified-since range]
      out = verb + "\n"
      std.each do |n|
        v = headers[n].to_s
        v = "" if n == "content-length" && v == "0"
        out += v + "\n"
      end
      xms = headers.keys.select { |k| k.start_with?("x-ms-") }.sort
      xms.each { |k| out += k + ":" + headers[k].to_s.strip + "\n" }
      out += "/" + Azure.account + path
      query.keys.map(&:downcase).sort.each { |k| out += "\n" + k + ":" + query[k].to_s }
      out
    end

    # The Authorization header value for a request.
    #: (String, String, Hash[String, String], Hash[String, String]) -> String
    def self.authorization(verb, path, headers, query)
      "SharedKey #{Azure.account}:" + Azure.hmac_b64(Azure.key, Azure.string_to_sign(verb, path, headers, query))
    end

    #: (String, String, String, Hash[String, String]) -> Facet::HTTPResponse
    def self.request(verb, key, body, extra)
      ep = Azure.endpoint
      path = Azure.path(key)
      h = Params.table
      extra.each { |k, v| h[k.downcase] = v }
      h["x-ms-date"] = Azure.http_date(Time.now.to_i)
      h["x-ms-version"] = VERSION
      h["content-length"] = body.bytesize.to_s if verb == "PUT"
      auth = Azure.authorization(verb, path, h, Params.table)
      send = Params.table
      h.each { |k, v| send[k] = v unless k == "content-length" } # (Facet::HTTP sets Content-Length)
      send["Authorization"] = auth
      url = ep[0] + "://" + ep[1] + path
      begin
        case verb
        when "PUT" then HTTP.put(url, body: body, headers: send, timeout: 30, redirects: 0)
        when "DELETE" then HTTP.delete(url, headers: send, timeout: 30, redirects: 0)
        when "HEAD" then HTTP.head(url, headers: send, timeout: 30, redirects: 0)
        else HTTP.get(url, headers: send, timeout: 30, redirects: 0)
        end
      rescue HTTP::Error => e
        raise Error, "Azure #{verb} #{key}: #{e.message}"
      end
    end

    def self.put(key, bytes, content_type = "application/octet-stream")
      h = Params.table
      h["content-type"] = content_type.empty? ? "application/octet-stream" : content_type
      h["x-ms-blob-type"] = "BlockBlob"
      res = Azure.request("PUT", key, bytes.b, h)
      raise Error, "Azure PUT #{key}: HTTP #{res.status} #{res.body[0, 200]}" unless res.ok?
      true
    end

    def self.get(key)
      res = Azure.request("GET", key, "", Params.table)
      return nil if res.status == 404
      raise Error, "Azure GET #{key}: HTTP #{res.status}" unless res.ok?
      res.body.b
    end

    def self.head?(key)
      res = Azure.request("HEAD", key, "", Params.table)
      return false if res.status == 404
      raise Error, "Azure HEAD #{key}: HTTP #{res.status}" unless res.ok?
      true
    end

    def self.delete(key)
      res = Azure.request("DELETE", key, "", Params.table)
      raise Error, "Azure DELETE #{key}: HTTP #{res.status}" unless res.ok? || res.status == 404
      true
    end

    # A service SAS URL for one blob (signed version 2020-12-06 and later's
    # string to sign). permissions: "r" read, "c" create (a new blob only),
    # "w" write, "d" delete. The response headers can be set for reads.
    def self.sas_url(key, expires_in, permissions: "r", disposition: "", content_type: "", now: nil)
      t = now.nil? ? Time.now.to_i : now.to_i
      ep = Azure.endpoint
      se = Azure.iso(t + [[expires_in.to_i, 1].max, 604_800].min)
      st = Azure.iso(t - 300) # clock skew
      canonical = "/blob/" + Azure.account + "/" + Azure.container + "/" + Azure.prefix + key
      spr = ep[0] == "https" ? "https" : "https,http"
      sts = [permissions, st, se, canonical, "", "", spr, VERSION, "b", "", "", "", disposition, "", "", content_type].join("\n")
      sig = Azure.hmac_b64(Azure.key, sts)
      q = "sv=#{VERSION}&st=#{Azure.uri_encode(st, true)}&se=#{Azure.uri_encode(se, true)}&sr=b&sp=#{permissions}" \
          "&spr=#{Azure.uri_encode(spr, true)}"
      q += "&rscd=" + Azure.uri_encode(disposition, true) unless disposition.empty?
      q += "&rsct=" + Azure.uri_encode(content_type, true) unless content_type.empty?
      q += "&sig=" + Azure.uri_encode(sig, true)
      ep[0] + "://" + ep[1] + Azure.path(key) + "?" + q
    end

    # A direct upload's PUT target: create-only ("c": it cannot replace an
    # existing blob).
    #: (String, Integer) -> String
    def self.sas_put_url(key, expires_in)
      Azure.sas_url(key, expires_in, permissions: "c")
    end

    #: (String) -> Hash[String, String]
    def self.put_headers(content_type)
      h = Params.table
      h["Content-Type"] = content_type
      h["x-ms-blob-type"] = "BlockBlob"
      h
    end

    # The storage service registered as "azure".
    class Service < StorageService
      #: (String, String, String) -> void
      def put(key, bytes, content_type)
        Azure.put(key, bytes, content_type)
        nil
      end

      #: (String) -> String?
      def get(key)
        Azure.get(key)
      end

      #: (String) -> bool
      def exists?(key)
        Azure.head?(key)
      end

      #: (String) -> void
      def delete(key)
        Azure.delete(key)
        nil
      end

      #: (String, Integer, String, String) -> String
      def url(key, expires_in, disposition, content_type)
        Azure.sas_url(key, expires_in, permissions: "r", disposition: disposition, content_type: content_type)
      end

      #: (String, Integer, String, String) -> String
      def put_url(key, expires_in, content_type, checksum_b64)
        Azure.sas_put_url(key, expires_in)
      end

      #: (String, String) -> Hash[String, String]
      def put_headers(content_type, checksum_b64)
        Azure.put_headers(content_type)
      end

      #: () -> String
      def name
        "azure"
      end
    end
  end

  Facet.register_storage_service("azure", Azure::Service.new)
end
