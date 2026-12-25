# Action Mailbox's Postmark ingress: Postmark's inbound webhook POSTs JSON
# to /facet/mailbox/postmark/inbound_emails. Turn on "Include raw email
# content in JSON payload": the message is taken from `RawEmail`. Postmark
# does not sign inbound webhooks; as in Rails, the URL carries HTTP Basic
# credentials (https://actionmailbox:PASSWORD@host/facet/mailbox/postmark/inbound_emails),
# checked in constant time against FACET_MAILBOX_PASSWORD.
#
#   # config/app.rb
#   Facet.mailbox_ingress :postmark
module Facet
  class MailboxPostmarkController < MailboxRelayController
    skip_forgery_protection

    def create
      return unless facet_ingress_password_ok?
      raw = ""
      begin
        doc = JSON.parse(request.body)
        raw = doc["RawEmail"].to_s if doc.is_a?(Hash)
      rescue JSON::ParserError
        raw = ""
      end
      if raw.empty?
        render plain: "missing RawEmail (turn on \"Include raw email content in JSON payload\")\n", status: :unprocessable_entity
        return
      end
      InboundEmail.receive(raw)
      head :no_content
    end

    def self.facet_action_id(name)
      name == "create" ? 0 : -1
    end

    def facet_action(id)
      if id == 0
        create
      else
        facet_no_action(id)
      end
      nil
    end
  end

  Facet.register_controller "Facet::MailboxPostmarkController", MailboxPostmarkController
  Facet.register_mailbox_ingress("postmark", "/facet/mailbox/postmark/inbound_emails", "facet/mailbox_postmark#create")
end
