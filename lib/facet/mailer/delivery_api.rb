# Mail delivery through a provider's HTTP API (Action Mailer's
# delivery_method with the postmark-rails / resend / sendgrid /
# mailgun / aws-sdk-sesv2 gems), over Facet::HTTP and Facet's own TLS:
#
#   # config/app.rb (compiles the provider in and makes it the default
#   # delivery; FACET_MAIL_DELIVERY still overrides it at run time)
#   Facet.mail_delivery :postmark, api_token: ENV["POSTMARK_API_TOKEN"].to_s
#   Facet.mail_delivery :resend                       # RESEND_API_KEY
#   Facet.mail_delivery :sendgrid                     # SENDGRID_API_KEY (base_url: "https://api.eu.sendgrid.com")
#   Facet.mail_delivery :mailgun, domain: "mg.example.com"   # MAILGUN_API_KEY, MAILGUN_DOMAIN, MAILGUN_API_BASE
#   Facet.mail_delivery :ses, region: "eu-west-1"     # AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY (/ AWS_SESSION_TOKEN)
#   Facet.mail_delivery :postmark, env: "production"  # only when FACET_ENV is production
#
# An option given here wins over its environment variable. Every provider
# takes base_url: (or <PROVIDER>_API_BASE / SES_ENDPOINT) for EU regions,
# proxies and test servers.
#
# A delivery is one blocking HTTPS request (30 s timeout): `deliver_later`
# runs it in the job runner (MailDeliveryJob, retried 8 times); a
# `deliver_now` from a controller holds up that worker until the provider
# answers. A non-2xx answer raises Facet::Error (with the provider's
# status and the start of its error body, never the key).
module Facet
  MAIL_SETTINGS = {}
  MAIL_SETTINGS["provider"] = ""

  # Facet.mail_delivery :postmark, api_token: "...", base_url: "...", env: "production"
  def self.mail_delivery(name, api_token: nil, api_key: nil, domain: nil, region: nil, base_url: nil,
                         access_key_id: nil, secret_access_key: nil, session_token: nil,
                         message_stream: nil, configuration_set: nil, env: nil)
    n = name.to_s
    unless %w[ses postmark resend sendgrid mailgun smtp log file test].include?(n)
      raise ArgumentError, "Facet.mail_delivery: unknown delivery #{n.inspect} (ses, postmark, resend, sendgrid, mailgun, smtp, log, file, test)"
    end
    unless env.nil?
      cur = ENV["FACET_ENV"].to_s
      cur = "development" if cur.empty?
      return nil unless env.to_s.split(",").map(&:strip).include?(cur)
    end
    MAIL_SETTINGS["provider"] = n
    MAIL_SETTINGS[n + ".api_token"] = api_token.to_s unless api_token.nil?
    MAIL_SETTINGS[n + ".api_key"] = api_key.to_s unless api_key.nil?
    MAIL_SETTINGS[n + ".domain"] = domain.to_s unless domain.nil?
    MAIL_SETTINGS[n + ".region"] = region.to_s unless region.nil?
    MAIL_SETTINGS[n + ".base_url"] = base_url.to_s unless base_url.nil?
    MAIL_SETTINGS[n + ".access_key_id"] = access_key_id.to_s unless access_key_id.nil?
    MAIL_SETTINGS[n + ".secret_access_key"] = secret_access_key.to_s unless secret_access_key.nil?
    MAIL_SETTINGS[n + ".session_token"] = session_token.to_s unless session_token.nil?
    MAIL_SETTINGS[n + ".message_stream"] = message_stream.to_s unless message_stream.nil?
    MAIL_SETTINGS[n + ".configuration_set"] = configuration_set.to_s unless configuration_set.nil?
    $facet_mail_delivery = n
    nil
  end

  module MailAPI
    # The option `key` given to Facet.mail_delivery :<provider>, else the
    # first environment variable that is set, else `default`.
    #: (String, String, Array[String], String) -> String
    def self.setting(provider, key, envs, default)
      v = MAIL_SETTINGS[provider + "." + key].to_s
      return v unless v.empty?
      envs.each do |e|
        x = ENV[e].to_s
        return x unless x.empty?
      end
      default
    end

    #: (String, String, Array[String], String) -> String
    def self.required(provider, key, envs, label)
      v = MailAPI.setting(provider, key, envs, "")
      raise Error, "#{label}: #{envs.first} is not set" if v.empty?
      v
    end

    #: (String, String, String) -> String
    def self.base(provider, key_env, default)
      b = MailAPI.setting(provider, "base_url", [key_env], default)
      b.sub(%r{/+\z}, "")
    end

    # "Ada <ada@x.org>, b@y.org" -> [["Ada", "ada@x.org"], ["", "b@y.org"]]:
    # commas inside quotes or angle brackets do not split.
    #: (String) -> Array[Array[String]]
    def self.addresses(list)
      out = [["", ""]]
      out.clear
      parts = [""]
      parts.clear
      cur = +""
      quoted = false
      angle = false
      list.to_s.each_char do |c|
        if c == "\"" && !angle
          quoted = !quoted
        elsif c == "<" && !quoted
          angle = true
        elsif c == ">" && !quoted
          angle = false
        end
        if c == "," && !quoted && !angle
          parts << cur
          cur = +""
        else
          cur << c
        end
      end
      parts << cur
      parts.each do |p|
        s = p.strip
        next if s.empty?
        lt = s.rindex("<")
        if lt
          name = s[0, lt].to_s.strip
          name = name[1, name.length - 2].to_s if name.length >= 2 && name.start_with?("\"") && name.end_with?("\"")
          out << [name, Message.envelope(s)]
        else
          out << ["", Message.envelope(s)]
        end
      end
      out
    end

    # JSON array of strings: the bare addresses of a list.
    #: (String) -> String
    def self.emails_json(list)
      "[" + MailAPI.addresses(list).map { |a| JSON.generate(a[1]) }.join(",") + "]"
    end

    # JSON array of strings: the addresses as written ("Ada <ada@x.org>").
    #: (String) -> String
    def self.full_json(list)
      "[" + MailAPI.addresses(list).map { |a| JSON.generate(a[0].empty? ? a[1] : "#{a[0]} <#{a[1]}>") }.join(",") + "]"
    end

    #: (String) -> String
    def self.j(s)
      JSON.generate(s.to_s)
    end

    # POSTs and checks for a 2xx answer.
    #: (String, String, String, Hash[String, String]) -> Facet::HTTPResponse
    def self.post(provider, url, body, headers)
      res = begin
        HTTP.post(url, body: body, headers: headers, timeout: 30, redirects: 0)
      rescue HTTP::Error => e
        raise Error, "#{provider}: #{e.message}"
      end
      raise Error, "#{provider}: HTTP #{res.status}: #{res.body[0, 300]}" unless res.ok?
      res
    end

    # The provider methods, redefined by facet/mailer/delivery/<name>.rb
    # (each compiled in only when config/app.rb names it).
    def self.ses(msg)
      raise Error, "mail delivery ses is not compiled in (Facet.mail_delivery :ses in config/app.rb)"
    end

    def self.postmark(msg)
      raise Error, "mail delivery postmark is not compiled in (Facet.mail_delivery :postmark in config/app.rb)"
    end

    def self.resend(msg)
      raise Error, "mail delivery resend is not compiled in (Facet.mail_delivery :resend in config/app.rb)"
    end

    def self.sendgrid(msg)
      raise Error, "mail delivery sendgrid is not compiled in (Facet.mail_delivery :sendgrid in config/app.rb)"
    end

    def self.mailgun(msg)
      raise Error, "mail delivery mailgun is not compiled in (Facet.mail_delivery :mailgun in config/app.rb)"
    end
  end

  class Mailer
    #: (String, Facet::Message) -> void
    def self.deliver_api(mode, msg)
      case mode
      when "ses" then MailAPI.ses(msg)
      when "postmark" then MailAPI.postmark(msg)
      when "resend" then MailAPI.resend(msg)
      when "sendgrid" then MailAPI.sendgrid(msg)
      else MailAPI.mailgun(msg)
      end
      nil
    end
  end
end
