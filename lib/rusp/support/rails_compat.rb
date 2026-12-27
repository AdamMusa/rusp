# Rusp::RailsCompat -- token formats compatible with applications that use
# these formats, so Rusp can take over such an application's database and
# keep its users signed in:
#
#   # config/app.rb
#   Rusp::RailsCompat.enable!("myapp")      # GlobalID app name (the app's module name, underscored)
#
# With it on, under the same SECRET_KEY_BASE as the other application:
#
#   * cookies.signed[...] reads and writes signed cookies in that format
#     (a signed message, base64(JSON)--hex HMAC-SHA1, the "cookie.<name>"
#     purpose and expiry in the `_rails` envelope);
#   * record.signed_id / Model.find_signed are signed ids in that format
#     (HMAC-SHA256, purpose "<model>/<purpose>");
#   * record.to_gid_param / to_sgid / Rusp::RailsCompat.locate_sgid are GlobalID's
#     (rich-text attachments and mentions carry them);
#   * turbo_stream_from names records by GlobalID and signs stream names in
#     the format Turbo::StreamsChannel verifies (JSON, base64, HMAC-SHA256).
#
# Keys are derived per salt: PBKDF2-HMAC-SHA256 of
# SECRET_KEY_BASE, 1000 iterations, 64 bytes, per salt (cached per process).
# Expiry times are compared as their ISO 8601 UTC text, which sorts as time does.
require_relative "../crypto/base64"
require_relative "../crypto/digest"

module Rusp
  module RailsCompat
    KEYS = {} # String => String (a constant's type comes from its value)
    $rusp_rails_app = ""

    #: (String) -> void
    def self.enable!(app_name)
      $rusp_rails_app = app_name.to_s
      nil
    end

    #: () -> bool
    def self.enabled?
      !$rusp_rails_app.empty?
    end

    #: () -> String
    def self.app_name
      $rusp_rails_app
    end

    # ---- keys ------------------------------------------------------------------------------

    # The key for a salt: PBKDF2-HMAC-SHA256(secret, salt, 1000, 64 bytes).
    #: (String) -> String
    def self.key(salt)
      secret = Rusp.secret
      ck = salt + "\0" + secret
      k = KEYS[ck]
      return k if k
      k = RailsCompat.pbkdf2_sha256(secret, salt, 1000, 64)
      Rusp.synchronize { KEYS[ck] = k }
      k
    end

    #: (String, String, Integer, Integer) -> String
    def self.pbkdf2_sha256(password, salt, iterations, length)
      out = "".b
      block = 1
      while out.bytesize < length
        u = Digest.hmac(2, password, salt.b + [block].pack("N"))
        t = u.bytes
        i = 1
        while i < iterations
          u = Digest.hmac(2, password, u)
          j = 0
          while j < 32
            t[j] = t[j] ^ u.getbyte(j).to_i
            j += 1
          end
          i += 1
        end
        out << t.pack("C*")
        block += 1
      end
      out.byteslice(0, length).to_s
    end

    # ---- MessageVerifier ---------------------------------------------------------------------

    #: (bool, String, String) -> String
    def self.mac(sha256, key, payload)
      Digest.hex(Digest.hmac(sha256 ? 2 : 1, key, payload))
    end

    #: (String, bool, bool) -> String
    def self.encode(json, urlsafe, padded)
      return Base64.strict_encode64(json) unless urlsafe
      Base64.urlsafe_encode64(json, padding: padded)
    end

    # Base64 of either alphabet, padded or not.
    #: (String) -> String?
    def self.decode(s)
      t = s.tr("-_", "+/")
      t += "=" * ((4 - t.bytesize % 4) % 4)
      Base64.strict_decode64(t)
    rescue ArgumentError
      nil
    end

    # The `_rails` envelope around a JSON value (message, purpose, expiry).
    #: (String, String, String) -> String
    def self.envelope(data_json, purpose, exp)
      return data_json if purpose.empty? && exp.empty?
      s = +"{\"_rails\":{\"data\":" + data_json
      s << ",\"exp\":" << JSON.generate(exp) unless exp.empty?
      s << ",\"pur\":" << JSON.generate(purpose) unless purpose.empty?
      s << "}}"
      s
    end

    #: (String, String, String, String, bool, bool, bool) -> String
    def self.generate(data_json, purpose, exp, salt, sha256, urlsafe, padded)
      payload = RailsCompat.encode(RailsCompat.envelope(data_json, purpose, exp), urlsafe, padded)
      payload + "--" + RailsCompat.mac(sha256, RailsCompat.key(salt), payload)
    end

    # The verified message's JSON text (the envelope's data, or a nested
    # message's), or nil: a bad signature, another purpose, an expired message.
    #: (String, String, String, bool) -> String?
    def self.verify(token, purpose, salt, sha256)
      n = sha256 ? 64 : 40
      i = token.bytesize - n - 2
      return nil if i <= 0 || token.byteslice(i, 2) != "--"
      payload = token.byteslice(0, i).to_s
      return nil unless Rusp.secure_compare(token.byteslice(i + 2, n).to_s, RailsCompat.mac(sha256, RailsCompat.key(salt), payload))
      raw = RailsCompat.decode(payload)
      return nil if raw.nil?
      RailsCompat.unwrap(raw.force_encoding(Encoding::UTF_8), purpose)
    end

    #: (String, String) -> String?
    def self.unwrap(raw, purpose)
      return (purpose.empty? ? raw : nil) unless raw.start_with?("{\"_rails\":")
      h = begin
        JSON.parse(raw)
      rescue JSON::ParserError
        nil
      end
      return nil unless h.is_a?(Hash)
      meta = h["_rails"]
      return nil unless meta.is_a?(Hash)
      pur = meta["pur"]
      return nil unless (pur.nil? ? "" : pur.to_s) == purpose
      exp = meta["exp"]
      return nil if !exp.nil? && exp.to_s <= RailsCompat.now_iso
      msg = meta["message"]
      unless msg.nil?
        inner = RailsCompat.decode(msg.to_s)
        return nil if inner.nil?
        return inner.force_encoding(Encoding::UTF_8)
      end
      data = meta["data"]
      data.nil? ? "null" : JSON.generate(data)
    end

    # ---- times -----------------------------------------------------------------------------

    # "2046-12-24T09:17:37.000Z": the envelope's expiry text.
    #: (Integer) -> String
    def self.iso(epoch)
      Time.at(epoch).utc.strftime("%Y-%m-%dT%H:%M:%S") + ".000Z"
    end

    #: () -> String
    def self.now_iso
      RailsCompat.iso(Time.now.to_i)
    end

    # ---- signed cookies (cookies.signed) -----------------------------------------------------

    # A signed cookie: the value as JSON, base64'd into the
    # envelope's message, purpose "cookie.<name>", HMAC-SHA1.
    #: (String, String, Integer) -> String
    def self.sign_cookie(name, value, expires_in)
      exp = expires_in > 0 ? RailsCompat.iso(Time.now.to_i + expires_in) : ""
      inner = Base64.strict_encode64(JSON.generate(value))
      env = +"{\"_rails\":{\"message\":" + JSON.generate(inner)
      env << ",\"exp\":" << JSON.generate(exp) unless exp.empty?
      env << ",\"pur\":" << JSON.generate("cookie." + name) << "}}"
      payload = Base64.strict_encode64(env)
      payload + "--" + RailsCompat.mac(false, RailsCompat.key("signed cookie"), payload)
    end

    # The cookie's String value, or nil.
    #: (String, String) -> String?
    def self.verify_cookie(name, raw)
      json = RailsCompat.verify(raw, "cookie." + name, "signed cookie", false)
      return nil if json.nil?
      v = begin
        JSON.parse(json)
      rescue JSON::ParserError
        nil
      end
      return nil if v.nil?
      v.to_s
    end

    # ---- record signed ids -------------------------------------------------------------------

    # "User", "avatar" -> "user/avatar"
    #: (String, String) -> String
    def self.model_purpose(model, purpose)
      m = Record.underscore(model)
      purpose.empty? ? m : m + "/" + purpose
    end

    #: (String, Integer, String, Integer) -> String
    def self.signed_id(model, id, purpose, expires_in)
      exp = expires_in > 0 ? RailsCompat.iso(Time.now.to_i + expires_in) : ""
      RailsCompat.generate(id.to_s, RailsCompat.model_purpose(model, purpose), exp, "active_record/signed_id", true, true, false)
    end

    # The id, or nil.
    #: (String, String, String) -> Integer?
    def self.verify_signed_id(model, token, purpose)
      json = RailsCompat.verify(token, RailsCompat.model_purpose(model, purpose), "active_record/signed_id", true)
      return nil if json.nil?
      s = json.delete("\"").strip
      return nil if s.empty? || !s.match?(/\A\d+\z/)
      s.to_i
    end

    # ---- GlobalID ----------------------------------------------------------------------------

    #: (String, Integer) -> String
    def self.gid(model, id)
      "gid://" + $rusp_rails_app + "/" + model + "/" + id.to_s
    end

    # to_gid_param: the GlobalID, URL-safe base64 without padding.
    #: (String, Integer) -> String
    def self.gid_param(model, id)
      Base64.urlsafe_encode64(RailsCompat.gid(model, id), padding: false)
    end

    # [model, id] from a GlobalID or its param, or nil.
    #: (String) -> Array[untyped]?
    def self.parse_gid(s)
      g = s
      unless g.start_with?("gid://")
        d = RailsCompat.decode(g)
        return nil if d.nil?
        g = d.force_encoding(Encoding::UTF_8)
      end
      q = g.index("?")
      g = g[0, q].to_s if q
      parts = g.split("/")
      return nil unless parts.size == 5 && parts[0] == "gid:" && parts[1] == "" && parts[2] == $rusp_rails_app
      return nil unless parts[4].to_s.match?(/\A\d+\z/)
      [parts[3].to_s, parts[4].to_s.to_i]
    end

    # to_sgid(for: purpose): HMAC-SHA1, URL-safe padded base64.
    #: (String, Integer, String) -> String
    def self.sgid(model, id, purpose)
      RailsCompat.generate(JSON.generate(RailsCompat.gid(model, id)), purpose, "", "signed_global_ids", false, true, true)
    end

    # [model, id] of a valid signed GlobalID, or nil.
    #: (String, String) -> Array[untyped]?
    def self.locate_sgid(token, purpose)
      json = RailsCompat.verify(token, purpose, "signed_global_ids", false)
      return nil if json.nil?
      v = begin
        JSON.parse(json)
      rescue JSON::ParserError
        nil
      end
      if v.is_a?(Hash) # GlobalID 0.x/1.0: {"gid":..,"purpose":..,"expires_at":..}
        return nil unless v["purpose"].to_s == purpose
        # (its own expiry, honoured too)
        exp = v["expires_at"]
        es = exp.nil? ? "" : exp.to_s
        return nil if !es.empty? && es != "null" && es <= RailsCompat.now_iso
        return RailsCompat.parse_gid(v["gid"].to_s)
      end
      v.is_a?(String) ? RailsCompat.parse_gid(v) : nil
    end

    # ---- Turbo stream names -----------------------------------------------------------------

    # A signed Turbo stream name: the name as JSON, base64, HMAC-SHA256.
    #: (String) -> String
    def self.sign_stream(name)
      payload = Base64.strict_encode64(JSON.generate(name))
      payload + "--" + RailsCompat.mac(true, RailsCompat.key("turbo/signed_stream_verifier_key"), payload)
    end

    #: (String) -> String?
    def self.verify_stream(signed)
      json = RailsCompat.verify(signed, "", "turbo/signed_stream_verifier_key", true)
      return nil if json.nil?
      v = begin
        JSON.parse(json)
      rescue JSON::ParserError
        nil
      end
      v.is_a?(String) ? v : nil
    end
  end
end
