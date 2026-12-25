# SendGrid (Twilio): POST /v3/mail/send with a Bearer API key.
#
#   Facet.mail_delivery :sendgrid, api_key: ENV["SENDGRID_API_KEY"].to_s
#   SENDGRID_API_KEY, SENDGRID_API_BASE (default https://api.sendgrid.com;
#   https://api.eu.sendgrid.com for EU-pinned subusers)
module Facet
  module MailAPI
    # [{"email": ..., "name": ...}, ...]
    #: (String) -> String
    def self.sendgrid_list(list)
      "[" + MailAPI.addresses(list).map { |a| MailAPI.sendgrid_addr(a) }.join(",") + "]"
    end

    #: (Array[String]) -> String
    def self.sendgrid_addr(a)
      a[0].empty? ? "{\"email\":#{MailAPI.j(a[1])}}" : "{\"email\":#{MailAPI.j(a[1])},\"name\":#{MailAPI.j(a[0])}}"
    end

    def self.sendgrid(msg)
      key = MailAPI.required("sendgrid", "api_key", ["SENDGRID_API_KEY"], "SendGrid")
      base = MailAPI.base("sendgrid", "SENDGRID_API_BASE", "https://api.sendgrid.com")
      from = MailAPI.addresses(msg.from)
      raise Error, "SendGrid: no from address" if from.empty?
      b = +"{\"personalizations\":[{\"to\":#{MailAPI.sendgrid_list(msg.to)}"
      b << ",\"cc\":#{MailAPI.sendgrid_list(msg.cc)}" unless msg.cc.to_s.strip.empty?
      b << ",\"bcc\":#{MailAPI.sendgrid_list(msg.bcc)}" unless msg.bcc.to_s.strip.empty?
      b << "}],\"from\":#{MailAPI.sendgrid_addr(from[0])}"
      rto = MailAPI.addresses(msg.reply_to)
      b << ",\"reply_to\":#{MailAPI.sendgrid_addr(rto[0])}" unless rto.empty?
      b << ",\"subject\":#{MailAPI.j(msg.subject)},\"content\":["
      html = msg.html_part
      text = msg.text_part
      parts = [""]
      parts.clear
      parts << "{\"type\":\"text/plain\",\"value\":#{MailAPI.j(text)}}" unless text.empty? # text/plain must come first
      parts << "{\"type\":\"text/html\",\"value\":#{MailAPI.j(html)}}" unless html.empty?
      parts << "{\"type\":\"text/plain\",\"value\":\" \"}" if parts.empty?
      b << parts.join(",") << "]"
      unless msg.attachments.empty?
        atts = [""]
        atts.clear
        msg.attachments.each do |name, ctype, data|
          atts << "{\"content\":#{MailAPI.j(Base64.strict_encode64(data.b))},\"type\":#{MailAPI.j(ctype)}," \
                  "\"filename\":#{MailAPI.j(name)},\"disposition\":\"attachment\"}"
        end
        b << ",\"attachments\":[" << atts.join(",") << "]"
      end
      b << "}"
      h = Params.table
      h["Content-Type"] = "application/json"
      h["Authorization"] = "Bearer " + key
      MailAPI.post("SendGrid", base + "/v3/mail/send", b, h)
      nil
    end
  end

  # The delivery method registered as "sendgrid" (Facet.mail_delivery :sendgrid).
  class SendGridDelivery < DeliveryMethod
    #: (Facet::Message) -> void
    def deliver(msg)
      MailAPI.sendgrid(msg)
      nil
    end
  end

  Facet.register_delivery_method("sendgrid", SendGridDelivery.new)
end
