class UserMailer < Rusp::Mailer
  default from: "hello@rusp.test"

  def welcome(name, email)
    @name = name
    attachments["welcome.txt"] = "Welcome aboard, #{name}!"
    mail to: email, subject: t("mail.welcome.subject", name: name)
  end
end
