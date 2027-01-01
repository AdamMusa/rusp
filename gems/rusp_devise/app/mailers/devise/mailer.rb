# Devise's mail: the reset-password and confirmation links (views in
# app/views/devise/mailer; an app's own app/views/devise/mailer wins).
class Devise::Mailer < Rusp::Mailer
  def reset_password_instructions(record, token, _opts = {})
    @resource = record
    @token = token
    @email = record.read_attribute("email").to_s
    mail to: @email, from: Devise.mailer_sender, subject: "Reset password instructions"
  end

  def confirmation_instructions(record, token, _opts = {})
    @resource = record
    @token = token
    @email = record.read_attribute("email").to_s
    mail to: @email, from: Devise.mailer_sender, subject: "Confirmation instructions"
  end
end
