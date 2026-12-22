# Queued: rendered now, delivered by the job runner.
class WelcomeNotification < Facet::Notification
  queued

  def via
    [:database, :mail]
  end

  def to_database
    { "message" => "Welcome aboard!" }
  end

  def to_mail
    mail to: notifiable.email.to_s, subject: "Welcome!", body: "Thanks for signing up."
  end
end
