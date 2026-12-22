# Mailers.
#
#   class UserMailer < Facet::Mailer
#     default from: "hello@example.com"
#     def welcome(user)
#       mail to: user.email, subject: "Welcome!", body: "Hi #{user.name}"
#     end
#   end
#
#   UserMailer.new.welcome(user).deliver_now
#   UserMailer.new.welcome(user).deliver_later    # through the job queue
#
# Delivery (FACET_MAIL_DELIVERY): "log" (default; prints the message),
# "file" (tmp/mails/*.eml), or "smtp" (SMTP_HOST, SMTP_PORT, SMTP_USER,
# SMTP_PASSWORD; plain SMTP with AUTH PLAIN).
require "socket"

module Facet
  MAILER_DEFAULTS = {}
  DELIVERIES = []

  class Message
    attr_reader :from, :to, :subject, :body, :content_type

    def initialize(from, to, subject, body, content_type)
      @from = from
      @to = to
      @subject = subject
      @body = body
      @content_type = content_type
    end

    def to_rfc822
      "From: #{@from}\r\nTo: #{@to}\r\nSubject: #{@subject}\r\nDate: #{Time.now.httpdate}\r\n" \
        "Message-ID: <#{SecureRandom.hex(12)}@facet>\r\nMIME-Version: 1.0\r\n" \
        "Content-Type: #{@content_type}; charset=utf-8\r\n\r\n" + @body.gsub(/\r?\n/, "\r\n")
    end

    def deliver_now
      Mailer.deliver(self)
      self
    end

    def deliver_later
      MailDeliveryJob.perform_later("from" => @from, "to" => @to, "subject" => @subject,
                                    "body" => @body, "content_type" => @content_type)
      self
    end
  end

  class Mailer
    def self.default(from: nil)
      MAILER_DEFAULTS[name.to_s] = from.to_s unless from.nil?
    end

    def mail(to:, subject:, body: "", html: nil, from: nil)
      sender = from || MAILER_DEFAULTS[self.class.name.to_s] || MAILER_DEFAULTS["Facet::Mailer"] || "noreply@localhost"
      if html
        Message.new(sender.to_s, to.to_s, subject.to_s, html.to_s, "text/html")
      else
        Message.new(sender.to_s, to.to_s, subject.to_s, body.to_s, "text/plain")
      end
    end

    def self.deliver(msg)
      mode = ENV["FACET_MAIL_DELIVERY"] || "log"
      case mode
      when "test"
        DELIVERIES << msg
      when "file"
        Dir.mkdir("tmp") unless Dir.exist?("tmp")
        Dir.mkdir("tmp/mails") unless Dir.exist?("tmp/mails")
        File.write("tmp/mails/#{Time.now.to_i}-#{SecureRandom.hex(4)}.eml", msg.to_rfc822)
      when "smtp"
        smtp(msg)
      else
        Facet.log("mail to=#{msg.to} subject=#{msg.subject.inspect}\n#{msg.body}")
      end
    end

    def self.smtp(msg)
      s = TCPSocket.new(ENV["SMTP_HOST"] || "127.0.0.1", (ENV["SMTP_PORT"] || "25").to_i)
      expect(s, "220")
      s.write("EHLO facet\r\n")
      expect(s, "250")
      user = ENV["SMTP_USER"]
      if user && !user.empty?
        token = Base64.strict_encode64("\0#{user}\0#{ENV["SMTP_PASSWORD"]}")
        s.write("AUTH PLAIN #{token}\r\n")
        expect(s, "235")
      end
      s.write("MAIL FROM:<#{msg.from}>\r\n")
      expect(s, "250")
      s.write("RCPT TO:<#{msg.to}>\r\n")
      expect(s, "25")
      s.write("DATA\r\n")
      expect(s, "354")
      s.write(msg.to_rfc822.gsub("\r\n.", "\r\n..") + "\r\n.\r\n")
      expect(s, "250")
      s.write("QUIT\r\n")
      s.close
    end

    def self.expect(s, code)
      line = s.gets.to_s
      line = s.gets.to_s while line[3] == "-"
      raise Error, "SMTP: expected #{code}, got #{line.strip}" unless line.start_with?(code)
    end
  end

  class MailDeliveryJob < Job
    retry_on attempts: 8

    def perform(args)
      Mailer.deliver(Message.new(args["from"].to_s, args["to"].to_s, args["subject"].to_s,
                                 args["body"].to_s, args["content_type"].to_s))
    end
  end
end
