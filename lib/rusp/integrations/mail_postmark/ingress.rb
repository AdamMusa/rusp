# Action Mailbox's Postmark ingress: Postmark's inbound webhook POSTs JSON
# to /rusp/mailbox/postmark/inbound_emails. Turn on "Include raw email
# content in JSON payload": the message is taken from `RawEmail`. Postmark
# does not sign inbound webhooks; as in Rails, the URL carries HTTP Basic
# credentials (https://actionmailbox:PASSWORD@host/rusp/mailbox/postmark/inbound_emails),
# checked in constant time against RUSP_MAILBOX_PASSWORD.
#
#   # config/app.rb
#   Rusp.mailbox_ingress :postmark
module Rusp
  class MailboxPostmarkController < MailboxRelayController
    skip_forgery_protection

    def create
      return unless rusp_ingress_password_ok?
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

    def self.rusp_action_id(name)
      name == "create" ? 0 : -1
    end

    def rusp_action(id)
      if id == 0
        create
      else
        rusp_no_action(id)
      end
      nil
    end
  end

  Rusp.register_controller "Rusp::MailboxPostmarkController", MailboxPostmarkController
  Rusp.register_mailbox_ingress("postmark", "/rusp/mailbox/postmark/inbound_emails", "rusp/mailbox_postmark#create")
end
