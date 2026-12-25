# Resend: POST /emails with a Bearer API key.
#
#   Facet.mail_delivery :resend, api_key: ENV["RESEND_API_KEY"].to_s
#   RESEND_API_KEY, RESEND_API_BASE (default https://api.resend.com)
module Facet
  module MailAPI
    def self.resend(msg)
      key = MailAPI.required("resend", "api_key", ["RESEND_API_KEY"], "Resend")
      base = MailAPI.base("resend", "RESEND_API_BASE", "https://api.resend.com")
      b = +"{\"from\":#{MailAPI.j(msg.from)},\"to\":#{MailAPI.full_json(msg.to)}"
      b << ",\"cc\":#{MailAPI.full_json(msg.cc)}" unless msg.cc.to_s.strip.empty?
      b << ",\"bcc\":#{MailAPI.full_json(msg.bcc)}" unless msg.bcc.to_s.strip.empty?
      b << ",\"reply_to\":#{MailAPI.full_json(msg.reply_to)}" unless msg.reply_to.to_s.strip.empty?
      b << ",\"subject\":#{MailAPI.j(msg.subject)}"
      html = msg.html_part
      text = msg.text_part
      b << ",\"html\":#{MailAPI.j(html)}" unless html.empty?
      b << ",\"text\":#{MailAPI.j(text)}" unless text.empty?
      unless msg.attachments.empty?
        atts = [""]
        atts.clear
        msg.attachments.each do |name, ctype, data|
          atts << "{\"filename\":#{MailAPI.j(name)},\"content\":#{MailAPI.j(Base64.strict_encode64(data.b))},\"content_type\":#{MailAPI.j(ctype)}}"
        end
        b << ",\"attachments\":[" << atts.join(",") << "]"
      end
      b << "}"
      h = Params.table
      h["Content-Type"] = "application/json"
      h["Authorization"] = "Bearer " + key
      MailAPI.post("Resend", base + "/emails", b, h)
      nil
    end
  end

  # The delivery method registered as "resend" (Facet.mail_delivery :resend).
  class ResendDelivery < DeliveryMethod
    #: (Facet::Message) -> void
    def deliver(msg)
      MailAPI.resend(msg)
      nil
    end
  end

  Facet.register_delivery_method("resend", ResendDelivery.new)
end
