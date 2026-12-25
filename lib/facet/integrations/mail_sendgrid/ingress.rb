# Action Mailbox's SendGrid ingress: Inbound Parse, with "POST the raw,
# full MIME message" checked, POSTs multipart/form-data whose `email`
# field is the message, to /facet/mailbox/sendgrid/inbound_emails. As in
# Rails, the URL carries HTTP Basic credentials
# (https://actionmailbox:PASSWORD@host/facet/mailbox/sendgrid/inbound_emails),
# checked in constant time against FACET_MAILBOX_PASSWORD.
#
#   # config/app.rb
#   Facet.mailbox_ingress :sendgrid
#   SENDGRID_INBOUND_PUBLIC_KEY=MFkwEwYH...   (optional, see below)
#
# Signed webhooks (optional): with SENDGRID_INBOUND_PUBLIC_KEY set (the
# base64 DER P-256 public key SendGrid shows for signed webhooks), the
# request must also carry X-Twilio-Email-Event-Webhook-Signature (base64
# DER ECDSA) over X-Twilio-Email-Event-Webhook-Timestamp + the raw request
# body, SHA-256, with a timestamp within SENDGRID_INBOUND_TOLERANCE seconds
# (default 600). This is SendGrid's signed Event Webhook scheme; set the
# key only if your account signs Inbound Parse requests.

module Facet
  class MailboxSendgridController < MailboxRelayController
    skip_forgery_protection

    def create
      return unless facet_ingress_password_ok?
      pk = ENV["SENDGRID_INBOUND_PUBLIC_KEY"].to_s
      unless pk.empty?
        tol = ENV["SENDGRID_INBOUND_TOLERANCE"].to_s
        ok = MailboxSendgridController.signed?(pk, request["x-twilio-email-event-webhook-timestamp"].to_s,
                                               request["x-twilio-email-event-webhook-signature"].to_s, request.body,
                                               Time.now.to_i, tol.empty? ? 600 : tol.to_i)
        unless ok
          render plain: "bad signature\n", status: :unauthorized
          return
        end
      end
      raw = params["email"].to_s
      if raw.empty?
        f = params.file("email")
        raw = f.read.to_s unless f.nil?
      end
      if raw.empty?
        render plain: "missing email (turn on \"POST the raw, full MIME message\")\n", status: :unprocessable_entity
        return
      end
      InboundEmail.receive(raw)
      head :no_content
    end

    # ECDSA P-256 / SHA-256 over timestamp + body, with a fresh timestamp.
    #: (String, String, String, String, Integer, Integer) -> bool
    def self.signed?(public_key_b64, ts, sig_b64, body, now, tolerance)
      return false unless ts.match?(/\A\d{1,12}\z/) && (now - ts.to_i).abs <= tolerance
      return false if sig_b64.empty? || sig_b64.bytesize > 200
      begin
        key = X509.public_key(X509.der(Base64.strict_decode64(public_key_b64.strip)))
        return false if key.rsa? || key.curve.size != 32
        X509.verify(key, X509::ECDSA, X509::SHA256, ts + body, Base64.strict_decode64(sig_b64.strip))
      rescue StandardError
        false
      end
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

  Facet.register_controller "Facet::MailboxSendgridController", MailboxSendgridController
  Facet.register_mailbox_ingress("sendgrid", "/facet/mailbox/sendgrid/inbound_emails", "facet/mailbox_sendgrid#create")
end
