# The mail of sign-up, password reset and magic links (gem rusp_auth). An
# app/mailers/authentication_mailer.rb of the app replaces it.
class AuthenticationMailer < Rusp::Mailer
  default from: "noreply@example.com"

  def password_reset(user, url)
    mail to: user.email, subject: "Reset your password",
         body: "You can reset your password within the next 15 minutes on this page:\n\n#{url}\n\n" \
               "If you didn't request a password reset, you can ignore this message."
  end

  def magic_link(user, url)
    mail to: user.email, subject: "Your sign-in link",
         body: "Open this link within 15 minutes to sign in:\n\n#{url}\n\n" \
               "If you didn't ask for it, you can ignore this message."
  end

  def email_confirmation(user, url)
    mail to: user.email, subject: "Confirm your email address",
         body: "Welcome! Please confirm your email address by opening this link (valid for 3 days):\n\n#{url}\n\n" \
               "If you didn't sign up, you can ignore this message."
  end
end
