# Postmark: POST /email with the server token (X-Postmark-Server-Token).
#
#   Facet.mail_delivery :postmark, api_token: ENV["POSTMARK_API_TOKEN"].to_s, message_stream: "outbound"
#   POSTMARK_API_TOKEN, POSTMARK_MESSAGE_STREAM, POSTMARK_API_BASE (default https://api.postmarkapp.com)
module Facet
  module MailAPI
    def self.postmark(msg)
      token = MailAPI.required("postmark", "api_token", ["POSTMARK_API_TOKEN"], "Postmark")
      base = MailAPI.base("postmark", "POSTMARK_API_BASE", "https://api.postmarkapp.com")
      b = +"{\"From\":#{MailAPI.j(msg.from)},\"To\":#{MailAPI.j(msg.to)}"
      b << ",\"Cc\":#{MailAPI.j(msg.cc)}" unless msg.cc.to_s.strip.empty?
      b << ",\"Bcc\":#{MailAPI.j(msg.bcc)}" unless msg.bcc.to_s.strip.empty?
      b << ",\"ReplyTo\":#{MailAPI.j(msg.reply_to)}" unless msg.reply_to.to_s.strip.empty?
      b << ",\"Subject\":#{MailAPI.j(msg.subject)}"
      html = msg.html_part
      text = msg.text_part
      b << ",\"HtmlBody\":#{MailAPI.j(html)}" unless html.empty?
      b << ",\"TextBody\":#{MailAPI.j(text)}" unless text.empty?
      b << ",\"MessageStream\":#{MailAPI.j(MailAPI.setting("postmark", "message_stream", ["POSTMARK_MESSAGE_STREAM"], "outbound"))}"
      unless msg.attachments.empty?
        atts = [""]
        atts.clear
        msg.attachments.each do |name, ctype, data|
          atts << "{\"Name\":#{MailAPI.j(name)},\"Content\":#{MailAPI.j(Base64.strict_encode64(data.b))},\"ContentType\":#{MailAPI.j(ctype)}}"
        end
        b << ",\"Attachments\":[" << atts.join(",") << "]"
      end
      b << "}"
      h = Params.table
      h["Accept"] = "application/json"
      h["Content-Type"] = "application/json"
      h["X-Postmark-Server-Token"] = token
      MailAPI.post("Postmark", base + "/email", b, h)
      nil
    end
  end

  # The delivery method registered as "postmark" (Facet.mail_delivery :postmark).
  class PostmarkDelivery < DeliveryMethod
    #: (Facet::Message) -> void
    def deliver(msg)
      MailAPI.postmark(msg)
      nil
    end
  end

  Facet.register_delivery_method("postmark", PostmarkDelivery.new)
end
