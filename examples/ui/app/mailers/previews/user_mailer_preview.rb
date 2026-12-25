# Shown at /rusp/mailers in development (or with RUSP_MAIL_PREVIEWS=1).
class UserMailerPreview < Rusp::MailerPreview
  def welcome
    UserMailer.welcome("Ada", "ada@example.com")
  end
end
