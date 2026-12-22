class PasswordsMailer < Facet::Mailer
  default from: "noreply@example.com"

  def reset(user, url)
    mail to: user.email, subject: "Reset your password",
         body: "You can reset your password within the next 15 minutes on this page:\n\n#{url}\n\n" \
               "If you didn't request a password reset, you can ignore this message."
  end
end
