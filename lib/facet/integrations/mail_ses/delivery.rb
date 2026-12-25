# Amazon SES (API v2): POST /v2/email/outbound-emails with the raw RFC 822
# message (attachments and both parts as Facet built them), signed with
# AWS Signature Version 4 for the service "ses". Recipients (Bcc included,
# which the raw message does not carry) go in Destination.
#
#   Facet.mail_delivery :ses, region: "eu-west-1", configuration_set: "transactional"
#   AWS_REGION (or AWS_DEFAULT_REGION), AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY,
#   AWS_SESSION_TOKEN (temporary credentials), SES_ENDPOINT (default
#   https://email.<region>.amazonaws.com)

module Facet
  module MailAPI
    def self.ses(msg)
      region = MailAPI.setting("ses", "region", ["SES_REGION", "AWS_REGION", "AWS_DEFAULT_REGION"], "us-east-1")
      access = MailAPI.required("ses", "access_key_id", ["AWS_ACCESS_KEY_ID"], "SES")
      secret = MailAPI.required("ses", "secret_access_key", ["AWS_SECRET_ACCESS_KEY"], "SES")
      token = MailAPI.setting("ses", "session_token", ["AWS_SESSION_TOKEN"], "")
      base = MailAPI.base("ses", "SES_ENDPOINT", "https://email.#{region}.amazonaws.com")
      m = base.match(%r{\A(https?)://([^/]+)(.*)\z})
      raise Error, "SES: bad endpoint #{base}" if m.nil?
      host = m[2].to_s
      path = m[3].to_s + "/v2/email/outbound-emails"
      body = +"{\"FromEmailAddress\":#{MailAPI.j(msg.from)},\"Destination\":{\"ToAddresses\":#{MailAPI.emails_json(msg.to)}"
      body << ",\"CcAddresses\":#{MailAPI.emails_json(msg.cc)}" unless msg.cc.to_s.strip.empty?
      body << ",\"BccAddresses\":#{MailAPI.emails_json(msg.bcc)}" unless msg.bcc.to_s.strip.empty?
      body << "},\"Content\":{\"Raw\":{\"Data\":#{MailAPI.j(Base64.strict_encode64(msg.to_rfc822.b))}}}"
      cs = MailAPI.setting("ses", "configuration_set", ["SES_CONFIGURATION_SET"], "")
      body << ",\"ConfigurationSetName\":#{MailAPI.j(cs)}" unless cs.empty?
      body << "}"
      h = Params.table
      h["content-type"] = "application/json"
      auth = SigV4.sign("POST", host, path, "", h, body, "ses", region, access, secret, token)
      h.delete("host") # Facet::HTTP writes Host itself (the same value)
      h["authorization"] = auth
      MailAPI.post("SES", m[1].to_s + "://" + host + path, body, h)
      nil
    end
  end

  # The delivery method registered as "ses" (Facet.mail_delivery :ses).
  class SESDelivery < DeliveryMethod
    #: (Facet::Message) -> void
    def deliver(msg)
      MailAPI.ses(msg)
      nil
    end
  end

  Facet.register_delivery_method("ses", SESDelivery.new)
end
