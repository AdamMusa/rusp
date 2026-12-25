# The Mailgun mailbox ingress: Mailgun's "store and notify" / forward
# route POSTs the raw message as `body-mime` to
# /rusp/mailbox/mailgun/inbound_emails/mime with `timestamp`, `token` and
# `signature` = hex HMAC-SHA256(signing key, timestamp + token).
#
#   # config/app.rb
#   Rusp.mailbox_ingress :mailgun
#   MAILGUN_INGRESS_SIGNING_KEY=...   (Mailgun's "HTTP webhook signing key"; or MAILGUN_SIGNING_KEY)
#
# Refused with 401: a missing key, a malformed or wrong signature
# (compared in constant time), a timestamp more than 2 minutes away from
# now. A token already seen (Mailgun sends a fresh one
# per request) is answered 200 without storing the message again, so a
# captured request replayed within the window adds nothing and a retry by
# Mailgun stays idempotent. Tokens are kept 10 minutes in
# rusp_mailbox_tokens (shared by every worker and server on the database).
module Rusp
  module MailboxTokens
    # true the first time `token` is seen (claims it), false afterwards.
    #: (String) -> bool
    def self.claim(token)
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_mailbox_tokens (token #{DB.kind == 0 ? "TEXT" : "varchar(255)"} PRIMARY KEY, created_at bigint NOT NULL)")
      now = Time.now.to_i
      DB.execute("DELETE FROM rusp_mailbox_tokens WHERE created_at < ?", [now - 600]) if now % 16 == 0
      return false unless DB.execute("SELECT 1 AS x FROM rusp_mailbox_tokens WHERE token = ?", [token]).empty?
      begin
        DB.execute("INSERT INTO rusp_mailbox_tokens (token, created_at) VALUES (?, ?)", [token, now])
      rescue StandardError
        return false # another worker claimed it first (primary key)
      end
      true
    end
  end

  class MailboxMailgunController < MailboxRelayController
    skip_forgery_protection

    def create
      key = ENV["MAILGUN_INGRESS_SIGNING_KEY"].to_s
      key = ENV["MAILGUN_SIGNING_KEY"].to_s if key.empty?
      ts = params["timestamp"].to_s
      token = params["token"].to_s
      sig = params["signature"].to_s
      unless MailboxMailgunController.authentic?(key, ts, token, sig, Time.now.to_i)
        render plain: "unauthorized\n", status: :unauthorized
        return
      end
      raw = params["body-mime"].to_s
      if raw.empty?
        render plain: "missing body-mime\n", status: :unprocessable_entity
        return
      end
      InboundEmail.receive(raw) if MailboxTokens.claim("mailgun:" + token)
      head :no_content
    end

    # Mailgun's webhook signature (and a 2-minute freshness window).
    #: (String, String, String, String, Integer) -> bool
    def self.authentic?(key, ts, token, sig, now)
      # (a token fits the replay table's varchar(255) with its "mailgun:" prefix)
      return false if key.empty? || !ts.match?(/\A\d{1,12}\z/) || token.empty? || token.bytesize > 200
      return false unless sig.match?(/\A[0-9a-fA-F]{64}\z/)
      return false if (now - ts.to_i).abs > 120
      Rusp.secure_compare(Rusp.hmac_sha256_hex(key, ts + token), sig.downcase)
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

  Rusp.register_controller "Rusp::MailboxMailgunController", MailboxMailgunController
  Rusp.register_mailbox_ingress("mailgun", "/rusp/mailbox/mailgun/inbound_emails/mime", "rusp/mailbox_mailgun#create")
end
