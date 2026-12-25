# Verifying incoming signed webhooks: a generic HMAC check and presets for
# Stripe and GitHub. Every comparison is constant-time; nothing is logged.
#
#   class StripeWebhooksController < ApplicationController
#     skip_forgery_protection
#     def create
#       return head(:bad_request) unless Rusp::Webhook.verify_stripe(request, ENV["STRIPE_WEBHOOK_SECRET"].to_s)
#       event = JSON.parse(request.body)
#       ...
#     end
#   end
#
#   Rusp::Webhook.verify_github(request, ENV["GITHUB_WEBHOOK_SECRET"].to_s)    # X-Hub-Signature-256
#   Rusp::Webhook.verify_hmac(request, secret, header: "X-Shopify-Hmac-Sha256", encoding: "base64")
#   Rusp::Webhook.verify_hmac(request, secret, header: "X-Signature", prefix: "sha256=",
#                              timestamp_header: "X-Timestamp", template: "{timestamp}.{body}", tolerance: 300)
#
# The payload-level forms (stripe_valid?(body, header, secret), github_valid?,
# hmac_valid?) do the same on strings. Always verify the raw body
# (request.body), before parsing it.
#
# Loaded by `rusp build` when the app calls verify_stripe, verify_github or
# verify_hmac (no HTTP client is pulled in).
module Rusp
  module Webhook
    # "sha1" 1, "sha256" 2, "sha384" 3, "sha512" 4 (Rusp::Digest's numbers).
    #: (String) -> Integer
    def self.hmac_alg(name)
      case name.to_s.downcase.delete("-")
      when "sha1" then 1
      when "sha256" then 2
      when "sha384" then 3
      when "sha512" then 4
      else raise ArgumentError, "webhook: unknown HMAC algorithm #{name} (sha1, sha256, sha384, sha512)"
      end
    end

    # The MAC of `data` as the sender writes it: "hex", "base64" or "base64url".
    #: (String, String, String, String) -> String
    def self.mac_text(secret, data, algorithm, encoding)
      mac = Digest.hmac(Webhook.hmac_alg(algorithm), secret, data)
      case encoding.to_s
      when "hex" then Digest.hex(mac)
      when "base64" then Base64.strict_encode64(mac)
      when "base64url" then Base64.strict_encode64(mac).tr("+/", "-_").delete("=")
      else raise ArgumentError, "webhook: unknown encoding #{encoding} (hex, base64, base64url)"
      end
    end

    # Is `signature` (as sent, after removing `prefix`) the HMAC of `payload`?
    #: (String, String, String?, ?algorithm: String, ?encoding: String, ?prefix: String) -> bool
    def self.hmac_valid?(secret, payload, signature, algorithm: "sha256", encoding: "hex", prefix: "")
      return false if secret.empty? || signature.nil?
      # Headers are bytes from the network: work on binary copies, so
      # invalid UTF-8 is just a mismatch, never an exception.
      sig = signature.to_s.b.strip
      pre = prefix.b
      unless pre.empty?
        return false unless sig.start_with?(pre)
        sig = sig.byteslice(pre.bytesize, sig.bytesize - pre.bytesize).to_s
      end
      sig = sig.downcase if encoding.to_s == "hex"
      sig = sig.delete("=") if encoding.to_s == "base64url"
      want = Webhook.mac_text(secret, payload, algorithm, encoding)
      Rusp.secure_compare(want.b, sig)
    end

    # The generic check on a request: the signature in `header`, over the
    # body or over `template` ("{timestamp}" and "{body}" replaced) when
    # the sender signs a timestamp too; with `timestamp_header`, a
    # timestamp (Unix seconds) more than `tolerance` seconds from now is
    # refused.
    def self.verify_hmac(request, secret, header:, algorithm: "sha256", encoding: "hex", prefix: "",
                         timestamp_header: "", template: "{body}", tolerance: 300, now: nil)
      Webhook.signed_payload_valid?(secret, request.body, request[header.to_s.downcase],
                                    timestamp_header.to_s.empty? ? "" : request[timestamp_header.to_s.downcase].to_s,
                                    algorithm, encoding, prefix, template, tolerance, now.nil? ? Time.now.to_i : now.to_i,
                                    !timestamp_header.to_s.empty?)
    end

    #: (String, String, String?, String, String, String, String, String, Integer, Integer, bool) -> bool
    def self.signed_payload_valid?(secret, body, sig, ts, algorithm, encoding, prefix, template, tolerance, now, timed)
      t = ts.b
      # A timestamp the signature does not cover proves nothing: anyone
      # replaying a captured request would send a fresh one.
      if timed && !template.include?("{timestamp}")
        raise ArgumentError, "webhook: timestamp_header given but the template does not sign {timestamp}"
      end
      if timed
        return false unless t.match?(/\A\d{1,12}\z/)
        return false if (now - t.to_i).abs > tolerance
      end
      data = template == "{body}" ? body : Webhook.fill(Webhook.fill(template.b, "{timestamp}", t), "{body}", body.b)
      Webhook.hmac_valid?(secret, data, sig, algorithm: algorithm, encoding: encoding, prefix: prefix)
    end

    # `template` with the first `key` replaced by `value` (bytes; no
    # backslash escapes, unlike String#sub).
    #: (String, String, String) -> String
    def self.fill(template, key, value)
      i = template.index(key.b)
      return template if i.nil?
      template.byteslice(0, i).to_s + value + template.byteslice(i + key.bytesize, template.bytesize - i - key.bytesize).to_s
    end

    # Stripe: `Stripe-Signature: t=1492774577,v1=5257a8...,v1=...` (one v1
    # per active secret during a roll); each v1 is hex HMAC-SHA256 of
    # "<t>.<body>". Valid when any v1 matches (all are compared) and t is
    # within `tolerance` seconds of now (Stripe's default 300).
    #: (String, String?, String, ?tolerance: Integer, ?now: Integer?) -> bool
    def self.stripe_valid?(payload, header, secret, tolerance: 300, now: nil)
      return false if header.nil? || secret.empty?
      h = header.to_s.b
      return false if h.bytesize > 8192
      t = ""
      sigs = [""]
      sigs.clear
      h.split(",").each do |part|
        kv = part.strip.split("=", 2)
        next unless kv.size == 2
        k = kv[0].to_s
        v = kv[1].to_s
        if k == "t"
          return false unless t.empty? # one timestamp only
          t = v
        elsif k == "v1"
          sigs << v.downcase if sigs.size < 8
        end
      end
      return false if sigs.empty? || !t.match?(/\A\d{1,12}\z/)
      cur = now.nil? ? Time.now.to_i : now.to_i
      return false if tolerance > 0 && (cur - t.to_i).abs > tolerance
      want = Webhook.mac_text(secret, t + "." + payload.b, "sha256", "hex").b
      ok = false
      sigs.each { |s| ok = true if Rusp.secure_compare(want, s) }
      ok
    end

    def self.verify_stripe(request, secret, tolerance: 300, now: nil)
      Webhook.stripe_valid?(request.body, request["stripe-signature"], secret, tolerance: tolerance, now: now)
    end

    # GitHub: `X-Hub-Signature-256: sha256=<hex HMAC-SHA256 of the body>`.
    # (The SHA-1 X-Hub-Signature header is not accepted.)
    #: (String, String?, String) -> bool
    def self.github_valid?(payload, header, secret)
      Webhook.hmac_valid?(secret, payload, header, algorithm: "sha256", encoding: "hex", prefix: "sha256=")
    end

    def self.verify_github(request, secret)
      Webhook.github_valid?(request.body, request["x-hub-signature-256"], secret)
    end
  end
end
