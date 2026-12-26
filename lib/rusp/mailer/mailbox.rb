# Inbound email: received messages routed to mailbox classes.
#
#   # config/app.rb
#   Rusp.mailbox_routing /\Asupport@/i, to: :support      # -> SupportMailbox
#   Rusp.mailbox_routing "billing@example.com", to: :billing
#   Rusp.mailbox_routing :all, to: :catch_all
#
#   # app/mailboxes/support_mailbox.rb
#   class SupportMailbox < Rusp::Mailbox
#     def process
#       Ticket.create!(subject: mail.subject, from: mail.from.first, body: mail.text_body)
#       mail.attachments.each { |a| ... a.filename, a.content_type, a.body }
#       bounce_with "We could not read this" if mail.text_body.empty?   # status "bounced"
#     end
#   end
#
# Ingress: an SMTP relay (Postfix, Exim, a mail service's forwarding) POSTs
# the raw message (RFC 5322, `Content-Type: message/rfc822`) to
# /rusp/mailbox/relay with HTTP Basic credentials `actionmailbox` and
# RUSP_MAILBOX_PASSWORD. The
# message is stored (rusp_inbound_emails: raw, Message-ID, status) and
# routed by the job runner (a Rusp::MailboxJob): the first route whose
# matcher matches a To, Cc or Delivered-To address wins; no route marks it
# "bounced". A mailbox that raises marks it "failed" (with the error), and
# the job's retries apply. Rusp::InboundEmail.receive(raw) does the same
# from code (tests, a console).
#
# The parser reads what mail clients send: folded headers, multipart
# (nested), base64 and quoted-printable bodies, RFC 2047 encoded words in
# headers, filename= / name= (and RFC 2231 filename*=) for attachments,
# UTF-8 and ISO-8859-1 text.
#
# Anyone can email the domain, so everything here runs on hostile input
# (the relay password authenticates only the relay) and each cost is
# bounded: multiparts nest at most MAX_DEPTH deep (a deeper one is kept as
# one opaque part: the recursion has no stack guard), a message has at most
# MAX_PARTS parts (the rest are dropped), a header block at most
# MAX_HEADER_FIELDS fields, a header value at most MAX_WORDS encoded words
# (the rest stay as written), and repeated fields and encoded words are
# joined in linear time.
module Rusp
  class MailPart
    MAX_DEPTH = 16
    MAX_PARTS = 512
    MAX_HEADER_FIELDS = 1000
    MAX_WORDS = 1000

    attr_reader :headers #: Hash[String, String]
    attr_reader :body #: String
    attr_reader :parts

    #: (Hash[String, String], String) -> void
    def initialize(headers, body)
      @headers = headers
      @body = body
      @parts = []
    end

    #: (Rusp::MailPart) -> void
    def add_part(p)
      @parts << p
    end

    #: (String) -> Rusp::MailPart
    def self.parse(raw)
      MailPart.parse_part(raw, 0, [MAX_PARTS])
    end

    # One part, `depth` multiparts down; budget[0]: parts still allowed.
    #: (String, Integer, Array[Integer]) -> Rusp::MailPart
    def self.parse_part(raw, depth, budget)
      text = raw.b
      sep = text.index("\r\n\r\n")
      sep2 = text.index("\n\n")
      if sep.nil? || (!sep2.nil? && sep2 < sep)
        head = sep2.nil? ? text : text[0, sep2].to_s
        body = sep2.nil? ? "".b : text[(sep2 + 2)..].to_s
      else
        head = text[0, sep].to_s
        body = text[(sep + 4)..].to_s
      end
      headers = MailPart.parse_headers(head)
      ct = headers["content-type"] || "text/plain"
      if ct.downcase.start_with?("multipart/") && depth < MAX_DEPTH
        mp = MailPart.new(headers, "")
        boundary = MailPart.param(ct, "boundary")
        unless boundary.empty?
          MailPart.split_multipart(body, boundary, budget).each { |p| mp.add_part(MailPart.parse_part(p, depth + 1, budget)) }
        end
        return mp
      end
      MailPart.new(headers, MailPart.decode_body(body, headers["content-transfer-encoding"].to_s, ct))
    end

    # Header names lower-cased; folded lines joined; encoded words decoded;
    # repeated fields (To, Cc, Received) joined with ", ".
    #: (String) -> Hash[String, String]
    def self.parse_headers(head)
      h = Params.table
      name = ""
      val = +""
      fields = 0
      head.split(/\r?\n/).each do |line|
        if (line.start_with?(" ") || line.start_with?("\t")) && !name.empty?
          val << " " << line.strip
          next
        end
        MailPart.put_header(h, name, val) unless name.empty?
        fields += 1
        if fields > MAX_HEADER_FIELDS # the rest of the block is ignored
          name = ""
          break
        end
        i = line.index(":")
        if i.nil?
          name = ""
          next
        end
        name = line[0, i].to_s.strip.downcase
        val = +line[(i + 1)..].to_s.strip
      end
      MailPart.put_header(h, name, val) unless name.empty?
      h
    end

    #: (Hash[String, String], String, String) -> void
    def self.put_header(h, name, val)
      v = MailPart.decode_words(val)
      prev = h[name]
      if prev.nil?
        h[name] = +v
      else
        prev << ", " << v # in place: `prev + ", " + v` copied all the earlier values every time
      end
    end

    # The bodies between "--boundary" lines (the preamble and epilogue left out).
    # At most budget[0] of them, taken from the budget.
    #: (String, String, Array[Integer]) -> Array[String]
    def self.split_multipart(body, boundary, budget)
      out = [""]
      out.pop
      delim = "--" + boundary
      cur = nil
      body.split(/\r?\n/, -1).each do |line|
        if line.start_with?(delim)
          unless cur.nil?
            break if budget[0] <= 0
            budget[0] -= 1
            out << cur.to_s
          end
          break if line.start_with?(delim + "--")
          cur = +""
          next
        end
        next if cur.nil?
        cur << line << "\r\n"
      end
      out
    end

    # key="value" / key=value from a header like Content-Type.
    #: (String, String) -> String
    def self.param(header, key)
      m = header.match(Rusp.regexp(';\s*' + key + '\*?=\s*(?:"([^"]*)"|([^;\s]+))', true))
      return "" if m.nil?
      v = (m[1] || m[2]).to_s
      # RFC 2231: filename*=UTF-8''na%C3%AFve.txt
      if (x = v.match(/\A[\w-]+'[\w-]*'(.*)\z/))
        return Params.unescape(x[1].to_s)
      end
      v
    end

    #: (String, String, String) -> String
    def self.decode_body(body, encoding, ctype)
      e = encoding.strip.downcase
      bytes = if e == "base64"
                Base64.decode64(body.gsub(/\s+/, ""))
              elsif e == "quoted-printable"
                MailPart.qp_decode(body)
              else
                body
              end
      MailPart.to_utf8(bytes, MailPart.param(ctype, "charset"), ctype.downcase.start_with?("text/"))
    end

    #: (String) -> String
    def self.qp_decode(s)
      out = "".b
      lines = s.b.split(/\r?\n/, -1)
      lines.each_with_index do |line, i|
        soft = line.end_with?("=")
        l = soft ? line[0, line.size - 1].to_s : line
        j = 0
        while j < l.size
          c = l[j]
          if c == "=" && j + 2 < l.size && l[j + 1, 2].to_s.match?(/\A[0-9A-Fa-f]{2}\z/)
            out << l[j + 1, 2].to_s.to_i(16).chr
            j += 3
          else
            out << c.to_s
            j += 1
          end
        end
        out << "\r\n" unless soft || i == lines.size - 1
      end
      out
    end

    # Text in its charset as UTF-8 (UTF-8, US-ASCII and ISO-8859-1 /
    # Windows-1252 understood); other bytes stay as they are.
    #: (String, String, bool) -> String
    def self.to_utf8(bytes, charset, text)
      return bytes unless text
      cs = charset.downcase
      if cs == "iso-8859-1" || cs == "latin1" || cs == "windows-1252"
        out = "".b
        bytes.each_byte do |b|
          if b < 128
            out << b.chr
          else
            out << (0xC0 | (b >> 6)).chr << (0x80 | (b & 0x3F)).chr
          end
        end
        return out.force_encoding(Encoding::UTF_8)
      end
      s = bytes.dup.force_encoding(Encoding::UTF_8)
      s.valid_encoding? ? s : bytes
    end

    # RFC 2047: =?UTF-8?B?...?= and =?ISO-8859-1?Q?...?= in a header.
    # (A walk by byte offset: matching a regexp against the rest and slicing
    # it off after each word copied the rest every time -- quadratic.)
    #: (String) -> String
    def self.decode_words(v)
      return v unless v.include?("=?")
      b = v.b
      n = b.bytesize
      out = +""
      pos = 0  # the end of what is in out
      from = 0 # where to look for the next "=?"
      last_word = false
      words = 0
      while words < MAX_WORDS && (s = b.byteindex("=?", from))
        # =?charset?B|Q?data?=  (as /=\?([\w-]+)\?([bBqQ])\?([^?]*)\?=/)
        q1 = b.byteindex("?", s + 2)
        e = q1.nil? || q1 + 2 >= n ? nil : b.byteindex("?", q1 + 3)
        cs = q1.nil? ? "" : b.byteslice(s + 2, q1 - s - 2).to_s
        enc = q1.nil? || q1 + 1 >= n ? "" : b.byteslice(q1 + 1, 1).to_s
        if e.nil? || cs.empty? || !cs.match?(/\A[\w-]+\z/) || !"bBqQ".include?(enc) || enc.empty? ||
           b.byteslice(q1 + 2, 1) != "?" || b.byteslice(e + 1, 1) != "="
          from = s + 1
          next
        end
        pre = b.byteslice(pos, s - pos).to_s
        # whitespace between two encoded words is not part of the text
        out << pre unless last_word && pre.strip.empty?
        data = b.byteslice(q1 + 3, e - q1 - 3).to_s
        raw = enc.upcase == "B" ? Base64.decode64(data) : MailPart.qp_decode(data.tr("_", " "))
        out << MailPart.to_utf8(raw, cs, true)
        pos = e + 2
        from = pos
        last_word = true
        words += 1
      end
      out << b.byteslice(pos, n - pos).to_s
      out
    end

    # "text/plain" (no parameters, lower case).
    #: () -> String
    def content_type
      (@headers["content-type"] || "text/plain").split(";").first.to_s.strip.downcase
    end

    # Sanitized as an upload's is (no directories, no "..", no NUL or
    # control bytes): RFC 2231 and encoded words can spell any of them.
    #: () -> String
    def filename
      f = MailPart.param(@headers["content-disposition"].to_s, "filename")
      f = MailPart.param(@headers["content-type"].to_s, "name") if f.empty?
      f = MailPart.decode_words(f)
      f.empty? ? f : UploadedFile.sanitize_filename(f)
    end

    #: () -> bool
    def attachment?
      !filename.empty? || @headers["content-disposition"].to_s.downcase.start_with?("attachment")
    end

    #: () -> bool
    def multipart?
      !@parts.empty?
    end

    #: (String) -> String?
    def [](name)
      @headers[name.downcase]
    end

    # Every leaf part, depth first.
    #: () -> Array[Rusp::MailPart]
    def leaves
      out = [self].first(0)
      collect_leaves(out)
      out
    end

    def collect_leaves(out)
      if @parts.empty?
        out << self
      else
        @parts.each { |p| p.collect_leaves(out) }
      end
    end
  end

  # A received message, parsed.
  class InboundMail
    attr_reader :root #: Rusp::MailPart

    #: (String) -> void
    def initialize(raw)
      @root = MailPart.parse(raw)
    end

    #: (String) -> String?
    def [](name)
      @root[name]
    end

    def subject
      (@root["subject"] || "").to_s
    end

    def message_id
      (@root["message-id"] || "").to_s.delete("<>").strip
    end

    def from
      InboundMail.addresses(@root["from"])
    end

    def to
      InboundMail.addresses(@root["to"])
    end

    def cc
      InboundMail.addresses(@root["cc"])
    end

    # Every address the message was delivered for (To, Cc, Delivered-To,
    # X-Original-To).
    def recipients
      out = to + cc + InboundMail.addresses(@root["delivered-to"]) + InboundMail.addresses(@root["x-original-to"])
      out.uniq
    end

    # "Ann <ann@x.org>, bob@y.org" -> ["ann@x.org", "bob@y.org"]
    #: (String?) -> Array[String]
    def self.addresses(v)
      out = [""]
      out.pop
      return out if v.nil?
      v.scan(/[\w.!#$%&'*+\/=?^`{|}~-]+@[\w.-]+/).each { |a| out << a.to_s.downcase }
      out
    end

    def text_body
      part_text("text/plain")
    end

    def html_body
      part_text("text/html")
    end

    #: (String) -> String
    def part_text(ctype)
      @root.leaves.each { |p| return p.body if p.content_type == ctype && !p.attachment? }
      ""
    end

    def attachments
      @root.leaves.select(&:attachment?)
    end
  end

  # One stored message: a row of rusp_inbound_emails.
  class InboundEmail
    attr_reader :id, :status, :mailbox, :error

    def initialize(id, status, mailbox, error)
      @id = id
      @status = status
      @mailbox = mailbox
      @error = error
    end

    def self.setup!
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_inbound_emails (id #{DB.pk_sql}, message_id #{DB.kind == 0 ? "TEXT" : "varchar(255)"} NOT NULL, " \
                 "raw TEXT NOT NULL, status #{DB.kind == 0 ? "TEXT" : "varchar(16)"} NOT NULL, mailbox TEXT NOT NULL, " \
                 "error TEXT NOT NULL, created_at bigint NOT NULL, processed_at bigint NOT NULL DEFAULT 0)")
    end

    # Stores a raw message and queues its routing; answers the record.
    #: (String) -> Rusp::InboundEmail
    def self.receive(raw)
      InboundEmail.setup!
      mail = InboundMail.new(raw)
      DB.execute("INSERT INTO rusp_inbound_emails (message_id, raw, status, mailbox, error, created_at) VALUES (?, ?, 'pending', '', '', ?)",
                 [mail.message_id, Base64.strict_encode64(raw.b), Time.now.to_i])
      id = DB.last_insert_row_id.to_i
      MailboxJob.perform_later("id" => id)
      InboundEmail.new(id, "pending", "", "")
    end

    def self.find(id)
      InboundEmail.setup!
      rows = DB.execute("SELECT id, status, mailbox, error FROM rusp_inbound_emails WHERE id = ?", [id.to_i])
      return nil if rows.empty?
      r = rows[0]
      InboundEmail.new(r["id"].to_i, r["status"].to_s, r["mailbox"].to_s, r["error"].to_s)
    end

    #: (Integer) -> String
    def self.raw_of(id)
      rows = DB.execute("SELECT raw FROM rusp_inbound_emails WHERE id = ?", [id])
      rows.empty? ? "" : Base64.strict_decode64(rows[0]["raw"].to_s)
    end

    #: (Integer, String, String, String) -> void
    def self.mark(id, status, mailbox, error)
      DB.execute("UPDATE rusp_inbound_emails SET status = ?, mailbox = ?, error = ?, processed_at = ? WHERE id = ?",
                 [status, mailbox, error, Time.now.to_i, id])
    end

    # Routes and processes one stored message (the job runner).
    #: (Integer) -> void
    def self.process(id)
      raw = InboundEmail.raw_of(id)
      return if raw.empty?
      mail = InboundMail.new(raw)
      name = Rusp.mailbox_for(mail)
      if name.empty?
        InboundEmail.mark(id, "bounced", "", "no mailbox routes this message")
        return
      end
      box = Rusp.rusp_mailbox_for(name)
      raise Error, "unknown mailbox #{name} (not compiled into this binary)" if box.nil?
      InboundEmail.mark(id, "processing", name, "")
      begin
        box.rusp_receive(id, mail)
        InboundEmail.mark(id, box.bounced? ? "bounced" : "delivered", name, box.bounce_message)
      rescue => e
        InboundEmail.mark(id, "failed", name, "#{e.class}: #{e.message}")
        raise
      end
    end
  end

  class Mailbox
    attr_reader :mail, :inbound_email_id

    def initialize
      @mail = nil
      @inbound_email_id = 0
      @bounced = false
      @bounce_message = ""
    end

    #: (Integer, Rusp::InboundMail) -> void
    def rusp_receive(id, mail)
      @inbound_email_id = id
      @mail = mail
      process
    end

    def process
      nil
    end

    # The message is refused (status "bounced"); nothing is sent back.
    def bounce_with(message = "bounced")
      @bounced = true
      @bounce_message = message.to_s
      nil
    end

    def bounced?
      @bounced
    end

    def bounce_message
      @bounce_message
    end
  end

  class MailboxJob < Job
    queue_as :mailboxes
    retry_on attempts: 3

    def perform(args)
      InboundEmail.process(args["id"].to_i)
    end
  end

  # Ingresses other than the relay (Mailgun, Postmark, SendGrid webhooks)
  # are integrations: each registers its route and controller at load time
  # with Rusp.register_mailbox_ingress, and config/app.rb turns it on:
  #   Rusp.mailbox_ingress :mailgun
  MAILBOX_INGRESSES = {} # name -> [path, "controller#action"]

  #: (String, String, String) -> void
  def self.register_mailbox_ingress(name, path, target)
    MAILBOX_INGRESSES[name.to_s] = [path, target]
    nil
  end

  def self.mailbox_ingress(name)
    n = name.to_s
    $rusp_mailbox = true
    return nil if n == "relay"
    ing = MAILBOX_INGRESSES[n]
    raise ArgumentError, "Rusp.mailbox_ingress: #{n.inspect} is not compiled in (relay, or an integration's: #{MAILBOX_INGRESSES.keys.join(", ")})" if ing.nil?
    Rusp.mount_route("POST", ing[0].to_s, ing[1].to_s)
    nil
  end

  # [kind ("re", "address", "all"), Regexp source / address, mailbox class name]
  MAILBOX_ROUTES = [["", "", ""]]
  MAILBOX_ROUTES.pop
  MAILBOX_RES = [/x/]
  MAILBOX_RES.pop

  # Rusp.mailbox_routing /\Asupport@/i, to: :support (-> SupportMailbox),
  # "billing@example.com" (one address), :all (anything left).
  def self.mailbox_routing(matcher, to:)
    cls = Inflect.camelize(to.to_s) + "Mailbox"
    cls = to.to_s if to.to_s.end_with?("Mailbox")
    if matcher.is_a?(Regexp)
      MAILBOX_ROUTES << ["re", MAILBOX_RES.size.to_s, cls]
      MAILBOX_RES << matcher
    elsif matcher.to_s == "all"
      MAILBOX_ROUTES << ["all", "", cls]
    else
      MAILBOX_ROUTES << ["address", matcher.to_s.downcase, cls]
    end
    $rusp_mailbox = true
    nil
  end

  # The mailbox class name for a message ("" when no route matches).
  #: (Rusp::InboundMail) -> String
  def self.mailbox_for(mail)
    rcpts = mail.recipients
    MAILBOX_ROUTES.each do |r|
      case r[0]
      when "all" then return r[2]
      when "address" then return r[2] if rcpts.include?(r[1])
      else
        re = MAILBOX_RES[r[1].to_i]
        return r[2] if rcpts.any? { |a| !a.match(re).nil? }
      end
    end
    ""
  end

  # POST /rusp/mailbox/relay (HTTP Basic: actionmailbox / RUSP_MAILBOX_PASSWORD).
  class MailboxRelayController < Controller
    skip_forgery_protection

    # HTTP Basic `actionmailbox` / RUSP_MAILBOX_PASSWORD (the ingress
    # password), compared as digests in constant time; asks for credentials
    # and answers false when they do not match.
    def rusp_ingress_password_ok?
      pw = ENV["RUSP_MAILBOX_PASSWORD"].to_s
      cred = http_basic_credentials
      ok = !pw.empty? && !cred.nil? && Rusp.secure_compare(Digest::SHA256.hexdigest(cred[0]), Digest::SHA256.hexdigest("actionmailbox")) &&
           Rusp.secure_compare(Digest::SHA256.hexdigest(cred[1]), Digest::SHA256.hexdigest(pw))
      request_http_basic_authentication("Rusp Mailbox") unless ok
      ok
    end

    def create
      return unless rusp_ingress_password_ok?
      raw = request.body
      if raw.empty?
        render plain: "empty message\n", status: :unprocessable_entity
        return
      end
      InboundEmail.receive(raw)
      head :no_content
    end

    def self.rusp_action_id(name)
      name == "create" ? 0 : -1
    end

    def rusp_action(id)
      if id == 0
        create
      else
        rusp_no_action(id)
      end
      nil
    end
  end

  Rusp.register_controller "Rusp::MailboxRelayController", MailboxRelayController
end
