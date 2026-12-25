# Mailgun: POST /v3/<domain>/messages.mime with the raw RFC 822 message as
# a multipart upload and every recipient (Bcc included) in `to`; HTTP
# Basic with "api" and the API key.
#
#   Facet.mail_delivery :mailgun, domain: "mg.example.com", base_url: "https://api.eu.mailgun.net"
#   MAILGUN_API_KEY, MAILGUN_DOMAIN, MAILGUN_API_BASE (default https://api.mailgun.net)
module Facet
  module MailAPI
    def self.mailgun(msg)
      key = MailAPI.required("mailgun", "api_key", ["MAILGUN_API_KEY"], "Mailgun")
      domain = MailAPI.required("mailgun", "domain", ["MAILGUN_DOMAIN"], "Mailgun")
      raise Error, "Mailgun: bad domain #{domain[0, 80].inspect}" unless domain.match?(/\A[A-Za-z0-9.\-]+\z/)
      base = MailAPI.base("mailgun", "MAILGUN_API_BASE", "https://api.mailgun.net")
      rcpts = [msg.to, msg.cc, msg.bcc].map { |l| MailAPI.addresses(l.to_s).map { |a| a[1] } }.flatten.join(",")
      boundary = "facet-" + SecureRandom.hex(16)
      b = +"--#{boundary}\r\nContent-Disposition: form-data; name=\"to\"\r\n\r\n#{rcpts}\r\n"
      b << "--#{boundary}\r\nContent-Disposition: form-data; name=\"message\"; filename=\"message.mime\"\r\n" \
           "Content-Type: message/rfc822\r\n\r\n"
      body = b.b + msg.to_rfc822.b + "\r\n--#{boundary}--\r\n".b
      h = Params.table
      h["Content-Type"] = "multipart/form-data; boundary=#{boundary}"
      h["Authorization"] = "Basic " + Base64.strict_encode64("api:" + key)
      MailAPI.post("Mailgun", base + "/v3/#{domain}/messages.mime", body, h)
      nil
    end
  end

  # The delivery method registered as "mailgun" (Facet.mail_delivery :mailgun).
  class MailgunDelivery < DeliveryMethod
    #: (Facet::Message) -> void
    def deliver(msg)
      MailAPI.mailgun(msg)
      nil
    end
  end

  Facet.register_delivery_method("mailgun", MailgunDelivery.new)
end
