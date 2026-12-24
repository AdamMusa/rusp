# Webhook, Slack and a custom (:sms) channel; the test runs the receivers.
class HookNotification < Facet::Notification
  def initialize(text)
    @text = text
  end

  def via
    [:webhook, :slack, :sms]
  end

  def to_webhook
    webhook ENV["HOOK_URL"].to_s + "/hooks", { "event" => "hook.test", "text" => @text, "user" => notifiable.email.to_s },
            secret: "hook-secret", headers: { "X-Tenant" => "acme" }
  end

  def to_slack
    slack "New: #{@text}", url: ENV["HOOK_URL"].to_s + "/slack", blocks: [{ "type" => "section", "text" => { "type" => "mrkdwn", "text" => @text } }]
  end

  def to_channel(name)
    { "to" => notifiable.email.to_s, "text" => @text }
  end
end
