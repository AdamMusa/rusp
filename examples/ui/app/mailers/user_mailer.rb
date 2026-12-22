class UserMailer < Facet::Mailer
  default from: "hello@facet.test"

  def welcome(name, email)
    @name = name
    attachments["welcome.txt"] = "Welcome aboard, #{name}!"
    mail to: email, subject: t("mail.welcome.subject", name: name)
  end
end
