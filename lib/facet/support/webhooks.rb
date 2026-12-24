# Outgoing webhooks (spatie/laravel-webhook-server, Stripe-style signing)
# and the HTTP notification channels (:webhook, :slack) that use them:
#
#   Facet::Webhook.deliver("https://example.com/hooks", { "event" => "order.paid", "id" => 5 },
#                          secret: ENV["HOOK_SECRET"].to_s, headers: { "X-Tenant" => "acme" })
#   # -> enqueued; POSTed as JSON from the job runner, retried with
#   #    exponential backoff (6 attempts) until the receiver answers 2xx
#
#   # receiving one (any framework can check it the same way):
#   Facet::Webhook.verify(secret, request["facet-signature"], request.body)   # true / false
#
# Signed requests carry `Facet-Signature: t=<unix time>,v1=<hex HMAC-SHA256
# of "<t>.<body>">` (Stripe's scheme: the timestamp in the MAC stops
# replays; verify refuses signatures older than `tolerance:` seconds) and
# `Facet-Webhook-Id`, a unique id per delivery (the same on retries) for
# receivers to drop duplicates.
#
# Loaded by `facet build` when the app uses Facet::Webhook, to_webhook or
# to_slack (it needs Facet::HTTP, which is not in every binary).
module Facet
  module Webhook
    # Enqueues a delivery; answers the job id.
    def self.deliver(url, payload, secret: "", headers: nil)
      body = payload.is_a?(String) ? payload : JSON.generate(payload)
      h = headers.nil? ? "{}" : JSON.generate(headers)
      Jobs.push("Facet::WebhookDeliveryJob", { "url" => url.to_s, "body" => body, "secret" => secret.to_s,
                                               "headers" => h, "id" => SecureRandom.uuid },
                Time.now.to_i, "webhooks", 0, 0)
    end

    # "t=<unix>,v1=<hex>"
    #: (String, Integer, String) -> String
    def self.signature(secret, unix, body)
      "t=#{unix},v1=" + Facet.hmac_sha256_hex(secret, unix.to_s + "." + body)
    end

    # Is `header` (Facet-Signature) a valid signature of `body` under
    # `secret`, made within `tolerance` seconds?
    #: (String, String?, String, ?tolerance: Integer) -> bool
    def self.verify(secret, header, body, tolerance: 300)
      return false if header.nil? || secret.empty?
      t = ""
      v = ""
      header.to_s.split(",").each do |part|
        k, val = part.strip.split("=", 2)
        t = val.to_s if k == "t"
        v = val.to_s if k == "v1"
      end
      return false if t.empty? || v.empty?
      return false if (Time.now.to_i - t.to_i).abs > tolerance
      Facet.secure_compare(v, Facet.hmac_sha256_hex(secret, t + "." + body))
    end

    # One attempt (the job's); raises unless the receiver answers 2xx.
    def self.post(url, body, secret, headers_json, id)
      hdrs = { "Content-Type" => "application/json", "User-Agent" => "Facet-Webhook", "Facet-Webhook-Id" => id }
      extra = JSON.parse(headers_json.empty? ? "{}" : headers_json)
      extra.each { |k, x| hdrs[k.to_s] = x.to_s } if extra.is_a?(Hash)
      hdrs["Facet-Signature"] = Webhook.signature(secret, Time.now.to_i, body) unless secret.empty?
      res = HTTP.post(url, body: body, headers: hdrs, timeout: 10)
      raise HTTP::Error, "webhook #{url} answered #{res.status}" unless res.ok?
      res.status
    end
  end

  class WebhookDeliveryJob < Job
    queue_as :webhooks
    retry_on attempts: 6

    def perform(args)
      Webhook.post(args["url"].to_s, args["body"].to_s, args["secret"].to_s, args["headers"].to_s, args["id"].to_s)
    end
  end

  module Notifications
    # :webhook and :slack notification channels (see facet/support/notifications).
    def self.deliver_http(url, body, secret, headers_json)
      Webhook.deliver(url, body, secret: secret, headers: JSON.parse(headers_json))
    end
  end
end
