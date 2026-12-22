# Shown at /facet/mailers in development (or with FACET_MAIL_PREVIEWS=1).
class UserMailerPreview < Facet::MailerPreview
  def welcome
    UserMailer.welcome("Ada", "ada@example.com")
  end
end
