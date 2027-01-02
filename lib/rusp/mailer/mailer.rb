# Mailers.
#
#   class UserMailer < Rusp::Mailer
#     default from: "hello@example.com"
#
#     def welcome(user)
#       @user = user
#       attachments["terms.txt"] = "Be nice."
#       mail to: user.email, subject: "Welcome!"
#     end
#   end
#
#   app/views/user_mailer/welcome.html.erb   } both: multipart/alternative
#   app/views/user_mailer/welcome.text.erb   }
#   app/views/layouts/mailer.html.erb (+ mailer.text.erb), optional
#
#   UserMailer.welcome(user).deliver_now      # templates found by action name
#   UserMailer.welcome(user).deliver_later    # through the job queue
#   UserMailer.new.welcome(user)              # works too with body:/html: or template:
#
# Previews (development, or RUSP_MAIL_PREVIEWS=1): app/mailers/previews/
#   class UserMailerPreview < Rusp::MailerPreview
#     def welcome
#       UserMailer.welcome(User.new(name: "Ada", email: "ada@example.com"))
#     end
#   end
# then open /rusp/mailers.
#
# Delivery (RUSP_MAIL_DELIVERY): "log" (default; prints the message),
# "file" (tmp/mails/*.eml), "test" (Rusp::DELIVERIES) or "smtp"
# (SMTP_HOST, SMTP_PORT, SMTP_USER, SMTP_PASSWORD; AUTH PLAIN), over
# Rusp's own sockets (rusp/net). SMTP_TLS: "auto" (default: STARTTLS
# when the server offers it), "starttls"
# (required), "tls" (TLS from the first byte, port 465) or "off". TLS is
# Rusp's TLS client (rusp/tls: TLS 1.3, or 1.2 with ECDHE and AES-GCM for
# older mail servers), the server's certificate verified
# against the system trust store (SSL_CERT_FILE to use another).
# Other delivery methods (the HTTP APIs of SES, Postmark, Resend,
# SendGrid, Mailgun...) are integrations (lib/rusp/integrations/mail_*)
# that register a Rusp::DeliveryMethod; `Rusp.mail_delivery :postmark,
# api_token: ...` in config/app.rb compiles one in and makes it the default.
require_relative "../net/tcp_client"
require_relative "../net/tls"
require_relative "../server/peer" # development's previews: clients on this machine only

module Rusp
  MAILER_DEFAULTS = {}
  DELIVERIES = []
  $rusp_mail_host = ""
  $rusp_mail_delivery = "log" # RUSP_MAIL_DELIVERY wins; Rusp.mail_delivery sets it

  # A way to deliver mail (the app's mail delivery method). log, file,
  # test and smtp are built in; integrations subclass this and register an
  # instance by name at load time: Rusp.register_delivery_method("postmark", ...).
  class DeliveryMethod
    #: (Rusp::Message) -> void
    def deliver(msg)
      raise Error, "deliver is not implemented"
    end
  end

  DELIVERY_METHODS = {} # name -> Rusp::DeliveryMethod
  # Options given to Rusp.mail_delivery, as "name.option" -> value
  # (MAIL_SETTINGS["postmark.api_token"]).
  MAIL_SETTINGS = {}
  MAIL_SETTINGS["provider"] = ""

  #: (String, Rusp::DeliveryMethod) -> void
  def self.register_delivery_method(name, method)
    DELIVERY_METHODS[name.to_s] = method
    nil
  end

  # config/app.rb: the default delivery method and its options.
  #   Rusp.mail_delivery :smtp
  #   Rusp.mail_delivery :postmark, api_token: ENV["POSTMARK_API_TOKEN"].to_s
  #   Rusp.mail_delivery :postmark, env: "production"     # only when RUSP_ENV is production
  # RUSP_MAIL_DELIVERY overrides the choice at run time.
  def self.mail_delivery(name, env: nil, **options)
    n = name.to_s
    unless %w[log file test smtp].include?(n) || DELIVERY_METHODS.key?(n)
      raise ArgumentError, "Rusp.mail_delivery: unknown delivery #{n.inspect} (log, file, test, smtp, or an integration's: #{DELIVERY_METHODS.keys.join(", ")})"
    end
    unless env.nil?
      cur = ENV["RUSP_ENV"].to_s
      cur = "development" if cur.empty?
      return nil unless env.to_s.split(",").map(&:strip).include?(cur)
    end
    MAIL_SETTINGS["provider"] = n
    options.each { |k, v| MAIL_SETTINGS[n + "." + k.to_s] = v.to_s }
    $rusp_mail_delivery = n
    nil
  end

  class Message
    attr_reader :from, :to, :subject, :body, :content_type, :html_body, :text_body, :cc, :bcc, :reply_to,
                :attachments
    # The mailer action that made it ("PasswordsMailer#reset") and its
    # arguments as text (Rusp.mailer_args_key), for assert_enqueued_email_with.
    attr_accessor :rusp_mailer, :rusp_mailer_args

    def initialize(from, to, subject, body, content_type, html_body: "", text_body: "", cc: "", bcc: "", reply_to: "",
                   attachments: nil)
      @from = from
      @to = to
      @subject = subject
      @body = body
      @content_type = content_type
      @html_body = html_body
      @text_body = text_body
      @cc = cc
      @bcc = bcc
      @reply_to = reply_to
      @attachments = attachments || MailAttachments.new
      @rusp_mailer = ""
      @rusp_mailer_args = ""
      # Header and SMTP injection: these become header lines and SMTP
      # commands (RCPT TO:<...>), so a line break in one -- an address or
      # subject taken from a form -- would add recipients, headers or a
      # whole new body to a message the app's domain signs.
      Message.check_header("from", from)
      Message.check_header("to", to)
      Message.check_header("cc", cc)
      Message.check_header("bcc", bcc)
      Message.check_header("reply_to", reply_to)
      Message.check_header("subject", subject)
      Message.check_header("content_type", content_type)
      [from, to, cc, bcc].each do |list|
        list.to_s.split(",").each do |a|
          raise ArgumentError, "mail: invalid address #{a.strip[0, 80].inspect}" if a.include?("<") && !a.strip.match?(/\A[^<>]*<[^<>]+>\z/)
        end
      end
    end

    #: (String, untyped) -> void
    def self.check_header(name, v)
      s = v.to_s
      return if s.index("\r").nil? && s.index("\n").nil? && s.index("\0").nil?
      raise ArgumentError, "mail: #{name} contains a line break (header injection refused)"
    end

    # The bare address of "Name <a@b>" or "a@b", for the SMTP envelope.
    #: (String) -> String
    def self.envelope(a)
      s = a.strip
      lt = s.rindex("<")
      s = s[(lt + 1)..].to_s.delete_suffix(">") if lt
      raise ArgumentError, "mail: invalid address #{s[0, 80].inspect}" if s.match?(/[<>\s]/)
      s
    end

    def multipart?
      (!@html_body.empty? && !@text_body.empty?) || !@attachments.empty?
    end

    # The html part, or the body of an html-only message.
    def html_part
      return @html_body unless @html_body.empty?
      @content_type == "text/html" ? @body : ""
    end

    def text_part
      return @text_body unless @text_body.empty?
      @content_type == "text/plain" ? @body : ""
    end

    def self.encode_header(v)
      v.ascii_only? ? v : "=?UTF-8?B?" + Base64.strict_encode64(v) + "?="
    end

    def self.crlf(s)
      s.gsub(/\r?\n/, "\r\n")
    end

    def to_rfc822
      h = +"From: #{@from}\r\nTo: #{@to}\r\n"
      h << "Cc: #{@cc}\r\n" unless @cc.empty?
      h << "Reply-To: #{@reply_to}\r\n" unless @reply_to.empty?
      h << "Subject: #{Message.encode_header(@subject)}\r\nDate: #{Time.now.httpdate}\r\n" \
           "Message-ID: <#{SecureRandom.hex(12)}@rusp>\r\nMIME-Version: 1.0\r\n"
      return h + "Content-Type: #{@content_type}; charset=utf-8\r\n\r\n" + Message.crlf(@body) unless multipart?
      text = text_part
      html = html_part
      alt = +""
      if !text.empty? && !html.empty?
        b = "alt-" + SecureRandom.hex(8)
        alt << "Content-Type: multipart/alternative; boundary=\"#{b}\"\r\n\r\n"
        alt << "--#{b}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n#{Message.crlf(text)}\r\n"
        alt << "--#{b}\r\nContent-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n#{Message.crlf(html)}\r\n"
        alt << "--#{b}--\r\n"
      else
        ct = html.empty? ? "text/plain" : "text/html"
        alt << "Content-Type: #{ct}; charset=utf-8\r\nContent-Transfer-Encoding: 8bit\r\n\r\n#{Message.crlf(html.empty? ? text : html)}\r\n"
      end
      return h + alt if @attachments.empty?
      mb = "mixed-" + SecureRandom.hex(8)
      out = h + "Content-Type: multipart/mixed; boundary=\"#{mb}\"\r\n\r\n--#{mb}\r\n" + alt
      @attachments.each do |name, ctype, data|
        out << "--#{mb}\r\nContent-Type: #{ctype}; name=\"#{name}\"\r\nContent-Transfer-Encoding: base64\r\n" \
               "Content-Disposition: attachment; filename=\"#{name}\"\r\n\r\n"
        out << Base64.strict_encode64(data).scan(/.{1,76}/).join("\r\n") << "\r\n"
      end
      out << "--#{mb}--\r\n"
      out
    end

    def deliver_now
      Mailer.deliver(self)
      self
    end

    def deliver_later
      MailDeliveryJob.perform_later("from" => @from, "to" => @to, "subject" => @subject,
                                    "body" => @body, "content_type" => @content_type,
                                    "html" => @html_body, "text" => @text_body, "cc" => @cc, "bcc" => @bcc,
                                    "reply_to" => @reply_to, "attachments" => @attachments.to_json,
                                    "mailer" => @rusp_mailer.to_s, "mailer_args" => @rusp_mailer_args.to_s)
      self
    end
  end

  # attachments["report.csv"] = csv_string  (content type from the extension)
  class MailAttachments
    TYPES = { ".txt" => "text/plain", ".csv" => "text/csv", ".pdf" => "application/pdf", ".png" => "image/png",
              ".jpg" => "image/jpeg", ".jpeg" => "image/jpeg", ".gif" => "image/gif", ".html" => "text/html",
              ".json" => "application/json", ".ics" => "text/calendar", ".zip" => "application/zip" }

    def initialize
      @names = []
      @types = []
      @data = []
    end

    # Attachment names and types become header parameters: no quotes,
    # backslashes or line breaks.
    #: (String) -> String
    def self.clean(s)
      s.to_s.gsub(/[\r\n\0"\\]/, "_")
    end

    def []=(name, content)
      n = MailAttachments.clean(name)
      @names << n
      @types << (TYPES[File.extname(n).downcase] || "application/octet-stream")
      @data << content.to_s
    end

    def add(name, ctype, data)
      @names << MailAttachments.clean(name)
      @types << MailAttachments.clean(ctype)
      @data << data
    end

    def each
      i = 0
      while i < @names.size
        yield @names[i], @types[i], @data[i]
        i += 1
      end
    end

    def names;  @names; end
    def empty?; @names.empty?; end
    def size;   @names.size; end

    def to_json
      list = []
      each { |n, t, d| list << [n, t, Base64.strict_encode64(d)] }
      JSON.generate(list)
    end

    def self.from_json(s)
      a = MailAttachments.new
      return a if s.nil? || s.empty?
      parsed = JSON.parse(s)
      parsed.each { |e| a.add(e[0].to_s, e[1].to_s, Base64.strict_decode64(e[2].to_s)) } if parsed.is_a?(Array)
      a
    end
  end

  # Mailers are controllers without a request: their templates see every
  # view helper (t, l, link_to, number_to_currency, named routes...).
  class Mailer < Controller
    # ActionMailer::Base.deliveries: the mail delivered so far (test delivery).
    def self.deliveries
      Rusp::DELIVERIES
    end

    # ActionMailer::Base.logger: Rusp's logger (mail is logged with the
    # rest); `logger = nil` (silencing the mailer's own lines) changes nothing.
    def self.logger
      Rusp.logger
    end

    def self.logger=(_logger)
      nil
    end

    # ActionMailer::Base.delivery_method = :smtp / .smtp_settings = { ... }
    # in an initializer: the settings config.action_mailer takes (an
    # environment variable set outside the app still wins).
    def self.delivery_method=(v)
      Mailer.rusp_setting("RUSP_MAIL_DELIVERY", v.to_s)
    end

    def self.smtp_settings=(h)
      h.each do |k, v|
        case k.to_s
        when "address", "host" then Mailer.rusp_setting("SMTP_HOST", v.to_s)
        when "port" then Mailer.rusp_setting("SMTP_PORT", v.to_s)
        when "user_name", "user" then Mailer.rusp_setting("SMTP_USER", v.to_s)
        when "password" then Mailer.rusp_setting("SMTP_PASSWORD", v.to_s)
        when "domain" then Mailer.rusp_setting("SMTP_DOMAIN", v.to_s)
        when "tls", "ssl" then Mailer.rusp_setting("SMTP_TLS", "tls") if v == true
        when "enable_starttls" then Mailer.rusp_setting("SMTP_TLS", "starttls") if v == true
        when "enable_starttls_auto" then Mailer.rusp_setting("SMTP_TLS", "off") if v == false && ENV["SMTP_TLS"].to_s.empty?
        when "authentication", "openssl_verify_mode", "open_timeout", "read_timeout" then nil
        else raise ArgumentError, "unknown smtp setting #{k} (address, port, user_name, password, domain, tls)"
        end
      end
    end

    #: (String, String) -> void
    def self.rusp_setting(var, value)
      ENV[var] = value if ENV[var].to_s.empty? && !value.empty?
    end

    attr_accessor :rusp_mailer_action, :rusp_mailer_args

    def self.default(from: nil, reply_to: nil)
      MAILER_DEFAULTS[name.to_s] = from.to_s unless from.nil?
      MAILER_DEFAULTS[name.to_s + "/reply_to"] = reply_to.to_s unless reply_to.nil?
    end

    # Host for *_url helpers in mail views: Rusp::Mailer.default_url_host = "example.com"
    def self.default_url_host=(h)
      $rusp_mail_host = h.to_s
    end

    def attachments
      a = @rusp_attachments
      return a if a
      a = MailAttachments.new
      @rusp_attachments = a
      a
    end

    def mail(to:, subject:, body: nil, html: nil, from: nil, cc: nil, bcc: nil, reply_to: nil, template: nil,
             layout: nil)
      msg = rusp_mail_message(to, subject, body, html, from, cc, bcc, reply_to, template, layout)
      msg.rusp_mailer = self.class.name.to_s + "#" + @rusp_mailer_action.to_s
      msg.rusp_mailer_args = @rusp_mailer_args.to_s
      msg
    end

    #: (untyped, untyped, untyped, untyped, untyped, untyped, untyped, untyped, untyped, untyped) -> Rusp::Message
    def rusp_mail_message(to, subject, body, html, from, cc, bcc, reply_to, template, layout)
      cname = self.class.name.to_s
      sender = from || MAILER_DEFAULTS[cname] || MAILER_DEFAULTS["Rusp::Mailer"] || "noreply@localhost"
      rto = reply_to || MAILER_DEFAULTS[cname + "/reply_to"] || ""
      atts = @rusp_attachments
      if !html.nil? || !body.nil?
        if html
          return Message.new(sender.to_s, to.to_s, subject.to_s, html.to_s, "text/html", html_body: html.to_s,
                             text_body: body.to_s, cc: cc.to_s, bcc: bcc.to_s, reply_to: rto.to_s, attachments: atts)
        end
        return Message.new(sender.to_s, to.to_s, subject.to_s, body.to_s, "text/plain", cc: cc.to_s, bcc: bcc.to_s,
                           reply_to: rto.to_s, attachments: atts)
      end
      action = (template || @rusp_mailer_action).to_s
      raise Error, "#{cname}#mail: no body and no template (call #{cname}.<action>(...) or pass template:)" if action.empty?
      rusp_mail_setup(action)
      dir = Record.underscore(cname)
      key = action.include?("/") ? action : dir + "/" + action
      lname = layout.nil? ? (LAYOUT_DECLS[cname] || "mailer") : layout.to_s
      html_out = rusp_mail_render(key, lname)
      text_out = rusp_mail_render(key + ".text", lname.empty? ? "" : lname + ".text")
      raise Error, "missing mail template app/views/#{key}.html.erb or .text.erb" if html_out.nil? && text_out.nil?
      h = html_out.to_s
      t = text_out.to_s
      main = h.empty? ? t : h
      Message.new(sender.to_s, to.to_s, subject.to_s, main, h.empty? ? "text/plain" : "text/html", html_body: h,
                  text_body: t, cc: cc.to_s, bcc: bcc.to_s, reply_to: rto.to_s, attachments: atts)
    end

    def rusp_mail_render(key, lname)
      return nil unless rusp_view?(key)
      content = +""
      rusp_view(key, content)
      return content if lname.empty? || !rusp_layout?(lname)
      out = +""
      rusp_layout(lname, out, content)
      out
    end

    # A synthetic request so *_url helpers and the rest of the view layer work.
    def rusp_mail_setup(action)
      host = $rusp_mail_host
      host = ENV["RUSP_MAIL_HOST"] || ENV["RUSP_HOST"] || "localhost" if host.empty?
      @request = Rusp.synthetic_request(host)
      @response = Response.new
      @controller_path = Record.underscore(self.class.name.to_s)
      @action_name = action
      @rendering_view = true
    end

    def self.deliver(msg)
      tm = $rusp_telemetry ? Telemetry.mail_start(msg.subject.to_s) : -2 # telemetry hook: mail span
      mt = $rusp_rl_on ? Native.rusp_now_us : 0
      mode = ENV["RUSP_MAIL_DELIVERY"] || $rusp_mail_delivery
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
        m = DELIVERY_METHODS[mode]
        if m.nil? # "log", and (as always) any name nothing provides
          Rusp.log("mail to=#{msg.to} subject=#{msg.subject.inspect}\n#{msg.body}")
        else
          m.deliver(msg) # an integration's (lib/rusp/integrations/mail_*)
        end
      end
      Telemetry.mail_stop(tm, msg.subject.to_s) if tm > -2 # telemetry hook
      RequestLog.mail(msg.subject.to_s, mt) if $rusp_rl_on
    end

    def self.smtp(msg)
      host = ENV["SMTP_HOST"] || "127.0.0.1"
      mode = (ENV["SMTP_TLS"] || "auto").downcase
      port = (ENV["SMTP_PORT"] || (mode == "tls" ? "465" : "25")).to_i
      s = SMTPConnection.new(TCPClient.connect(host, port, 30.0))
      begin
        s.secure(host) if mode == "tls"
        secured = mode == "tls"
        expect(s, "220")
        exts = ehlo(s)
        if mode == "starttls" || (mode == "auto" && exts.include?("STARTTLS"))
          raise Error, "SMTP: #{host} does not offer STARTTLS" unless exts.include?("STARTTLS")
          s.write("STARTTLS\r\n")
          expect(s, "220")
          s.secure(host)
          secured = true
          exts = ehlo(s)
        end
        user = ENV["SMTP_USER"]
        # STARTTLS stripping: under "auto", a man in the middle can remove
        # STARTTLS from the EHLO reply; never send the password in clear
        # unless SMTP_TLS=off says so.
        if user && !user.empty? && !secured && mode != "off"
          raise Error, "SMTP: #{host} offered no STARTTLS; refusing to send credentials in clear (SMTP_TLS=off allows it)"
        end
        if user && !user.empty?
          token = Base64.strict_encode64("\0#{user}\0#{ENV["SMTP_PASSWORD"]}")
          s.write("AUTH PLAIN #{token}\r\n")
          expect(s, "235")
        end
        s.write("MAIL FROM:<#{Message.envelope(msg.from.to_s)}>\r\n")
        expect(s, "250")
        rcpts = [msg.to, msg.cc, msg.bcc].join(",").split(",").map(&:strip).reject(&:empty?)
        rcpts.each do |r|
          s.write("RCPT TO:<#{Message.envelope(r)}>\r\n")
          expect(s, "25")
        end
        s.write("DATA\r\n")
        expect(s, "354")
        s.write(msg.to_rfc822.gsub("\r\n.", "\r\n..") + "\r\n.\r\n")
        expect(s, "250")
        s.write("QUIT\r\n")
      ensure
        s.close
      end
    rescue Net::Error => e
      raise Error, "SMTP: #{e.message}"
    rescue TLS::Error => e
      raise Error, "SMTP: TLS with #{ENV["SMTP_HOST"] || "127.0.0.1"} failed: #{e.message}"
    end

    # EHLO; answers the extension keywords the server lists (upcased).
    #: (Rusp::SMTPConnection) -> Array[String]
    def self.ehlo(s)
      helo = ENV["SMTP_DOMAIN"].to_s
      s.write("EHLO #{helo.empty? ? "rusp" : helo}\r\n")
      out = [""]
      out.clear
      while true
        line = s.gets.to_s
        raise Error, "SMTP: expected 250, got #{line.strip}" unless line.start_with?("250")
        out << line[4..].to_s.strip.split(" ").first.to_s.upcase
        break unless line[3] == "-"
      end
      out
    end

    #: (Rusp::SMTPConnection, String) -> void
    def self.expect(s, code)
      line = s.gets.to_s
      line = s.gets.to_s while line[3] == "-"
      raise Error, "SMTP: expected #{code}, got #{line.strip}" unless line.start_with?(code)
    end
  end

  # The SMTP session's byte stream: lines in, commands out.
  class SMTPConnection
    # @rbs @io: Rusp::TCPClient
    # @rbs @tls: Rusp::TLS::Connection?
    # @rbs @buf: String

    #: (Rusp::TCPClient) -> void
    def initialize(io)
      @io = io
      @tls = nil
      @buf = "".b
    end

    # Switches to TLS (STARTTLS, or SMTPS from the start). Anything the
    # server sent ahead of the handshake is refused (a command injected
    # before TLS must not be read as if it came over TLS).
    #: (String) -> void
    def secure(host)
      raise Error, "SMTP: data before the TLS handshake" unless @buf.empty?
      @io.deadline_in(30.0)
      @tls = TLS::Connection.handshake(@io, host, TLS.trust_store)
      nil
    end

    #: (String) -> void
    def write(data)
      @io.deadline_in(30.0)
      t = @tls
      if t
        t.write(data.b)
      else
        @io.write(data.b)
      end
    end

    #: () -> String?
    def read_chunk
      t = @tls
      t ? t.read_some : @io.read_some
    end

    # The next line (with its CRLF), or "" once the server closed.
    #: () -> String
    def gets
      @io.deadline_in(30.0)
      while true
        nl = @buf.index("\n")
        if nl
          line = @buf.byteslice(0, nl + 1).to_s
          @buf = @buf.byteslice(nl + 1, @buf.bytesize - nl - 1).to_s
          return line.force_encoding(Encoding::UTF_8)
        end
        chunk = read_chunk
        if chunk.nil?
          line = @buf
          @buf = "".b
          return line.force_encoding(Encoding::UTF_8)
        end
        @buf << chunk
      end
    end

    #: () -> void
    def close
      t = @tls
      t.close if t
      @io.close
    end
  end

  class MailDeliveryJob < Job
    retry_on attempts: 8

    def perform(args)
      Mailer.deliver(Message.new(args["from"].to_s, args["to"].to_s, args["subject"].to_s,
                                 args["body"].to_s, args["content_type"].to_s,
                                 html_body: args["html"].to_s, text_body: args["text"].to_s, cc: args["cc"].to_s,
                                 bcc: args["bcc"].to_s, reply_to: args["reply_to"].to_s,
                                 attachments: MailAttachments.from_json(args["attachments"].to_s)))
    end
  end

  # Base class for app/mailers/previews/*_preview.rb.
  class MailerPreview
  end

  # The preview registry; `rusp build` redefines these from the preview classes.
  def self.mail_previews
    []
  end

  def self.mail_preview(name)
    nil
  end

  # /rusp/mailers and /rusp/mailers/<mailer>/<action>[?part=html|text]
  class MailerPreviewsController < Controller
    layout false
    before_action :rusp_previews_enabled

    def index
      items = Rusp.mail_previews.map do |n|
        "<li><a href=\"/rusp/mailers/#{Rusp.escape_html(n)}\">#{Rusp.escape_html(n)}</a></li>"
      end.join
      render html: rusp_preview_page("Mailer previews", "<ul>#{items}</ul>")
    end

    def show
      name = params[:path].to_s
      msg = Rusp.mail_preview(name)
      if msg.nil?
        render plain: "no preview #{name}\n", status: 404
        return
      end
      part = params[:part].to_s
      if part == "html"
        render html: msg.html_part
      elsif part == "text"
        render plain: msg.text_part
      elsif part == "raw"
        render plain: msg.to_rfc822
      else
        hdr = [["From", msg.from], ["To", msg.to], ["Subject", msg.subject]]
        hdr << ["Cc", msg.cc] unless msg.cc.empty?
        hdr << ["Attachments", msg.attachments.names.join(", ")] unless msg.attachments.empty?
        dl = hdr.map { |kv| "<dt>#{kv[0]}</dt><dd>#{Rusp.escape_html(kv[1].to_s)}</dd>" }.join
        base = "/rusp/mailers/" + Rusp.escape_html(name)
        parts = +""
        parts << "<h2>HTML</h2><iframe src=\"#{base}?part=html\" style=\"width:100%;height:420px;border:1px solid #ddd\"></iframe>" unless msg.html_part.empty?
        parts << "<h2>Text</h2><pre>#{Rusp.escape_html(msg.text_part)}</pre>" unless msg.text_part.empty?
        render html: rusp_preview_page(name, "<dl>#{dl}</dl>#{parts}<p><a href=\"#{base}?part=raw\">raw</a> · <a href=\"/rusp/mailers\">all previews</a></p>")
      end
    end

    # Hand-written dispatch (`rusp build` generates it for app controllers).
    def self.rusp_action_id(name)
      case name
      when "index" then 0
      when "show" then 1
      else -1
      end
    end

    def rusp_action(id)
      case id
      when 0 then index
      when 1 then show
      else rusp_no_action(id)
      end
      nil
    end

    def self.rusp_callback_id(name)
      name == "rusp_previews_enabled" ? 0 : -1
    end

    def rusp_callback(id)
      id == 0 ? rusp_previews_enabled : rusp_no_callback(id)
    end

    private

    def rusp_previews_enabled
      return if ENV["RUSP_MAIL_PREVIEWS"] == "1" || (ENV["RUSP_ENV"] == "development" && Rusp.dev_client?(request)) # (a client on this machine)
      render plain: "Not Found\n", status: 404
    end

    def rusp_preview_page(title, body)
      "<!doctype html><html><head><meta charset=\"utf-8\"><title>#{Rusp.escape_html(title)}</title>" \
        "<style>body{font:15px/1.5 system-ui,sans-serif;max-width:900px;margin:24px auto;padding:0 16px}" \
        "dt{font-weight:600;float:left;width:110px}dd{margin:0 0 4px 110px}</style></head>" \
        "<body><h1>#{Rusp.escape_html(title)}</h1>#{body}</body></html>"
    end
  end
  CONTROLLERS["Rusp::MailerPreviewsController"] = MailerPreviewsController
end

# `class ApplicationMailer < ActionMailer::Base` (docs/migrating.md): the
# same class as Rusp::Mailer, under the name an app's mailers inherit.
module ActionMailer
  Base = Rusp::Mailer
end

module Rusp
  # A mailer inherits `default from:`/`reply_to:` and `layout` from its
  # superclass (an ApplicationMailer's): `rusp build` calls this, parents
  # first, for each mailer class whose superclass is the app's (tmp/rusp/mailers.rb),
  # so delivering a mail looks its class's name up once, as before.
  #: (String, String) -> void
  def self.mailer_inherit(child, parent)
    MAILER_DEFAULTS[child] = MAILER_DEFAULTS[parent] if !MAILER_DEFAULTS.key?(child) && MAILER_DEFAULTS.key?(parent)
    rt = parent + "/reply_to"
    MAILER_DEFAULTS[child + "/reply_to"] = MAILER_DEFAULTS[rt] if !MAILER_DEFAULTS.key?(child + "/reply_to") && MAILER_DEFAULTS.key?(rt)
    LAYOUT_DECLS[child] = LAYOUT_DECLS[parent] if !LAYOUT_DECLS.key?(child) && LAYOUT_DECLS.key?(parent)
    nil
  end
end
