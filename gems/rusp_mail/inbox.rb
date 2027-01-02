# The development mail inbox: in development, mail goes to an inbox the
# app serves (default /mail) instead of the log.
#
#   # config/routes.rb
#   mount Rusp::Mailbox => "/mail" if Rusp.env.development?
#
# Compiled in, the inbox is the default delivery method ("inbox"); the
# app's own choice (RUSP_MAIL_DELIVERY, config.action_mailer.delivery_method
# = :smtp, Rusp.mail_delivery) still wins. The inbox writes each message
# to tmp/mail_inbox/ (RUSP_MAIL_INBOX_DIR), one JSON file per message, so
# mail sent from the
# job runner and from any worker lands in the same place. The pages list
# the messages (newest first) and show each one as HTML (in a sandboxed
# frame), as text, as its raw RFC 5322 source, with its attachments; a
# message or the whole inbox can be deleted. The page is a live view
# (Rusp::ToolLive): a message delivered by any process (a worker, the job
# runner) appears in every open inbox at once, and the message, its
# HTML/text/source tabs and deletes change in place, without page loads.
#
# `rusp build` compiles this file into development builds only, when the
# routes mount Rusp::Mailbox: a release binary never contains it. Even
# compiled in, every page answers 404 unless RUSP_ENV is development and
# the client is on this machine (RUSP_DEV_NETWORKS allows others;
# RUSP_MAIL_INBOX=0 turns it off).
#
# The controller is RuspMailboxController (written by `rusp build`, or the
# app's own app/controllers/rusp_mailbox_controller.rb); its pages can be
# replaced by app/views/rusp_mailbox/index.html.erb and show.html.erb
# (@inbox_messages, @inbox_message).
require "rusp/routing/mounts" # (Rusp's core, from rusp's lib/ on the load path)
require "rusp/server/peer"

module Rusp
  module MailInbox
    PATH = ["/mail"]
    ID_FORMAT = /\A\d{10,16}-[0-9a-f]{8}\z/

    # The folder the inbox keeps messages in.
    def self.dir
      d = ENV["RUSP_MAIL_INBOX_DIR"].to_s
      d.empty? ? "tmp/mail_inbox" : d
    end

    def self.path
      PATH[0]
    end

    def self.on?
      ENV["RUSP_ENV"] == "development" && ENV["RUSP_MAIL_INBOX"] != "0"
    end

    # ---- storage ------------------------------------------------------------------------

    #: (Rusp::Message) -> String
    def self.store(msg)
      d = MailInbox.dir
      Dir.mkdir("tmp") if d.start_with?("tmp/") && !Dir.exist?("tmp")
      Dir.mkdir(d) unless Dir.exist?(d)
      ms = (Time.now.to_f * 1000).to_i
      id = ms.to_s + "-" + SecureRandom.hex(4)
      rec = { "id" => id }
      rec["at"] = ms.to_s
      rec["from"] = msg.from.to_s
      rec["to"] = msg.to.to_s
      rec["cc"] = msg.cc.to_s
      rec["bcc"] = msg.bcc.to_s
      rec["reply_to"] = msg.reply_to.to_s
      rec["subject"] = msg.subject.to_s
      rec["html"] = msg.html_part.to_s
      rec["text"] = msg.text_part.to_s
      rec["attachments"] = msg.attachments.to_json
      rec["raw"] = msg.to_rfc822
      tmp = File.join(d, "." + id + ".tmp")
      File.write(tmp, JSON.generate(rec))
      File.rename(tmp, File.join(d, id + ".json")) # whole files only: a reader never sees half a message
      ToolLive.changed("mail", id) # open inboxes show it
      id
    end

    # Message ids, newest first.
    #: () -> Array[String]
    def self.message_ids
      d = MailInbox.dir
      out = [""]
      out.clear
      return out unless Dir.exist?(d)
      Dir.children(d).each do |f|
        next unless f.end_with?(".json")
        id = f.delete_suffix(".json")
        out << id if id.match?(ID_FORMAT)
      end
      out.sort.reverse
    end

    # One message as a Hash of Strings, or nil.
    #: (String) -> Hash[String, String]?
    def self.message(id)
      return nil unless id.match?(ID_FORMAT)
      f = File.join(MailInbox.dir, id + ".json")
      return nil unless File.exist?(f)
      parsed = begin
        JSON.parse(File.read(f))
      rescue => e
        Rusp.log_error(e, "mail inbox")
        nil
      end
      return nil unless parsed.is_a?(Hash)
      out = { "id" => id }
      %w[at from to cc bcc reply_to subject html text attachments raw].each { |k| out[k] = parsed[k].to_s }
      out
    end

    # [name, content type, bytes] of each attachment.
    #: (Hash[String, String]) -> Array[Array[String]]
    def self.attachments(m)
      out = [[""]]
      out.clear
      MailAttachments.from_json(m["attachments"].to_s).each { |n, t, d| out << [n.to_s, t.to_s, d.to_s] }
      out
    end

    def self.delete(id)
      return false unless id.match?(ID_FORMAT)
      f = File.join(MailInbox.dir, id + ".json")
      return false unless File.exist?(f)
      File.delete(f)
      ToolLive.changed("mail", id)
      true
    end

    def self.clear
      n = 0
      MailInbox.message_ids.each { |id| n += 1 if MailInbox.delete(id) }
      n
    end

    # ---- mounting -----------------------------------------------------------------------

    # `mount Rusp::Mailbox => "/mail"` (RUSP_MAIL_INBOX_PATH moves it).
    #: (Rusp::Router, String) -> void
    def self.draw(r, at)
      env = ENV["RUSP_MAIL_INBOX_PATH"].to_s
      p = Rusp.tool_path(env.empty? ? at : env, "/mail")
      PATH[0] = p
      return if ENV["RUSP_MAIL_INBOX"] == "0"
      Rusp.tool_mount_access(r, "mailbox") # an authenticate block or constraint around the mount line
      ToolShell.register("Mail", "mail", p)
      r.cable "#{p}/cable" # the inbox's live view (Rusp::ToolLive)
      r.get p, to: "rusp_mailbox#index"
      r.get p + "/poll", to: "rusp_mailbox#poll"
      r.post p + "/clear", to: "rusp_mailbox#clear"
      r.post p + "/test", to: "rusp_mailbox#send_test" # the empty inbox's "Send a test email"
      r.get p + "/:id", to: "rusp_mailbox#show"
      r.get p + "/:id/html", to: "rusp_mailbox#html"
      r.get p + "/:id/text", to: "rusp_mailbox#text"
      r.get p + "/:id/raw", to: "rusp_mailbox#raw"
      r.get p + "/:id/attachments/:index", to: "rusp_mailbox#attachment"
      r.delete p + "/:id", to: "rusp_mailbox#destroy"
      nil
    end

    # The delivery method config.action_mailer.delivery_method = :inbox names.
    class Delivery < DeliveryMethod
      #: (Rusp::Message) -> void
      def deliver(msg)
        if MailInbox.on?
          id = MailInbox.store(msg)
          Rusp.log("mail to=#{msg.to} subject=#{msg.subject.inspect} -> #{MailInbox.path}/#{id}")
        else
          Rusp.log("mail to=#{msg.to} subject=#{msg.subject.inspect} (the inbox is for development; set a delivery method)")
        end
        nil
      end
    end

    # ---- pages --------------------------------------------------------------------------

    def self.h(s)
      Rusp.escape_html(s.to_s)
    end

    #: (String) -> String
    def self.time_text(ms)
      t = ms.to_i / 1000
      t > 0 ? Time.at(t).strftime("%Y-%m-%d %H:%M:%S") : ""
    end

    # The empty inbox: what lands here, a test email to see it work, and how
    # the app sends one (snippet: a delivery through one of its mailers).
    #: (String, String) -> String
    def self.empty_html(csrf, snippet)
      base = MailInbox.path
      send = "<form method=\"post\" action=\"#{h(base)}/test\"><input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\">" \
             "<button type=\"submit\" class=\"btn primary\">#{ToolIcons.svg("send")}Send a test email</button></form>"
      ToolShell.blank(ToolArt.inbox, "Your inbox is empty",
                      "Mail your app sends in development lands here instead of going out, and shows up the moment it is delivered.",
                      send, snippet, ToolShell.docs("modules.md#mailbox"), "How the inbox works")
    end

    # The page: the list on the left, the selected message (if any) on the right.
    #: (Array[String], Hash[String, String]?, String, String, String) -> String
    def self.page_html(ids, msg, tab, csrf, snippet = "")
      base = MailInbox.path
      sel = msg.nil? ? "" : msg["id"].to_s
      nav = [["Inbox", "inbox", base, "1"]]
      top = "<span class=\"who\">#{ToolIcons.svg("mail")} #{ids.empty? ? "Development only" : "#{ids.size} message(s), development only"}</span>"
      unless ids.empty?
        top += "<form class=\"inline\" method=\"post\" action=\"#{h(base)}/clear\" onsubmit=\"return confirm('Delete every message?')\">" \
               "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\"><button class=\"btn danger\">#{ToolIcons.svg("trash")}Clear all</button></form>"
      end
      o = +""
      if ids.empty?
        o << MailInbox.empty_html(csrf, snippet)
      else
        o << "<div class=\"mailbox\"><ul class=\"mlist\" id=\"inbox-list\">"
        ids.first(500).each do |id|
          m = MailInbox.message(id)
          next if m.nil?
          on = id == sel ? " class=\"on\"" : ""
          o << "<li><a#{on} href=\"#{h(base)}/#{h(id)}\"><div class=\"s\">#{h(m["subject"].to_s.empty? ? "(no subject)" : m["subject"])}</div>"
          o << "<div class=\"m\">"
          o << "<span class=\"badge html\">#{ToolIcons.svg("code")}HTML</span>" unless m["html"].to_s.empty?
          o << "<span class=\"badge text\">#{ToolIcons.svg("file")}text</span>" unless m["text"].to_s.empty?
          n = MailAttachments.from_json(m["attachments"].to_s).size
          o << "<span class=\"badge\">#{ToolIcons.svg("paperclip")}#{n}</span>" if n > 0
          o << "<span>to #{h(m["to"])} · #{h(MailInbox.time_text(m["at"].to_s))}</span></div></a></li>"
        end
        o << "</ul><section class=\"msg\">"
        if msg.nil?
          o << ToolShell.empty("mail", "Pick a message.", "")
        else
          o << MailInbox.message_html(msg, tab, csrf)
        end
        o << "</section></div>"
      end
      ToolShell.layout("Mail (#{ids.size})", "Mail", "mail", base, nav, top, o, "", ToolLive.head_tags(base), ToolLive.root_open("mail", base)) +
        ToolLive.root_close + "</body></html>"
    end

    #: (Hash[String, String], String, String) -> String
    def self.message_html(m, tab, csrf)
      base = MailInbox.path + "/" + m["id"].to_s
      o = +"<div class=\"head\"><h2>#{h(m["subject"].to_s.empty? ? "(no subject)" : m["subject"])}</h2>"
      o << "<form class=\"inline\" method=\"post\" action=\"#{h(base)}\"><input type=\"hidden\" name=\"_method\" value=\"delete\">"
      o << "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\"><button class=\"icon-act danger\" title=\"Delete\" aria-label=\"Delete\">#{ToolIcons.svg("trash")}</button></form></div><dl>"
      [["From", "from"], ["To", "to"], ["Cc", "cc"], ["Bcc", "bcc"], ["Reply-To", "reply_to"]].each do |kv|
        v = m[kv[1].to_s].to_s
        o << "<dt>#{kv[0]}</dt><dd>#{h(v)}</dd>" unless v.empty?
      end
      o << "<dt>Date</dt><dd>#{h(MailInbox.time_text(m["at"].to_s))}</dd></dl>"
      atts = MailInbox.attachments(m)
      unless atts.empty?
        o << "<p class=\"att\">"
        atts.each_with_index do |a, i|
          o << "<a href=\"#{h(base)}/attachments/#{i}\">#{ToolIcons.svg("paperclip")}#{h(a[0])} <span class=\"muted\">(#{h(a[1])}, #{a[2].to_s.bytesize} bytes)</span></a>"
        end
        o << "</p>"
      end
      has_html = !m["html"].to_s.empty?
      t = tab
      t = has_html ? "html" : "text" if t.empty? || (t == "html" && !has_html)
      o << "<nav class=\"tabs\">"
      o << "<a#{t == "html" ? " class=\"on\" aria-current=\"page\"" : ""} href=\"#{h(base)}?tab=html\">HTML</a>" if has_html
      o << "<a#{t == "text" ? " class=\"on\" aria-current=\"page\"" : ""} href=\"#{h(base)}?tab=text\">Text</a>"
      o << "<a#{t == "raw" ? " class=\"on\" aria-current=\"page\"" : ""} href=\"#{h(base)}?tab=raw\">Source</a>"
      o << "</nav><div class=\"pane\">"
      case t
      when "html"
        o << "<iframe sandbox=\"\" referrerpolicy=\"no-referrer\" src=\"#{h(base)}/html\" title=\"HTML part\"></iframe>"
      when "raw"
        o << "<pre>#{h(m["raw"])}</pre><p><a class=\"btn\" href=\"#{h(base)}/raw?download=1\">#{ToolIcons.svg("download")}Download .eml</a></p>"
      else
        text = m["text"].to_s
        o << (text.empty? ? "<p class=\"muted\">This message has no text part.</p>" : "<pre>#{h(text)}</pre>")
      end
      o << "</div>"
      o
    end

    # The controller's actions (RuspMailboxController includes this).
    module Actions
      # before_action: development only, and only clients on this
      # machine (Rusp::Peer; RUSP_DEV_NETWORKS adds others).
      def rusp_mailbox_guard
        @rusp_authorized = true
        return if MailInbox.on? && Rusp.dev_client?(request)
        head(:not_found)
      end

      def inbox_index
        ids = MailInbox.message_ids
        @inbox_messages = ids
        return render("rusp_mailbox/index") if rusp_view?("rusp_mailbox/index")
        response.headers["Cache-Control"] = "no-store"
        render html: MailInbox.page_html(ids, ids.empty? ? nil : MailInbox.message(ids[0].to_s), "#{params[:tab]}", "#{form_authenticity_token}", inbox_snippet)
      end

      def inbox_show
        m = MailInbox.message("#{params[:id]}")
        return head(:not_found) if m.nil?
        @inbox_message = m
        @inbox_messages = MailInbox.message_ids
        return render("rusp_mailbox/show") if rusp_view?("rusp_mailbox/show")
        response.headers["Cache-Control"] = "no-store"
        render html: MailInbox.page_html(MailInbox.message_ids, m, "#{params[:tab]}", "#{form_authenticity_token}", inbox_snippet)
      end

      # The HTML part on its own, for the sandboxed frame: no scripts,
      # no forms, no requests but images.
      def inbox_html
        m = MailInbox.message("#{params[:id]}")
        return head(:not_found) if m.nil?
        response.headers["Content-Security-Policy"] = "sandbox; default-src 'none'; img-src data: http: https:; style-src 'unsafe-inline'"
        response.headers["Cache-Control"] = "no-store"
        render html: m["html"].to_s
      end

      def inbox_text
        m = MailInbox.message("#{params[:id]}")
        return head(:not_found) if m.nil?
        render plain: m["text"].to_s
      end

      def inbox_raw
        m = MailInbox.message("#{params[:id]}")
        return head(:not_found) if m.nil?
        if "#{params[:download]}" == "1"
          response.headers["Content-Disposition"] = "attachment; filename=\"#{m["id"]}.eml\""
          render body: m["raw"].to_s, content_type: "message/rfc822"
        else
          render plain: m["raw"].to_s
        end
      end

      def inbox_attachment
        m = MailInbox.message("#{params[:id]}")
        return head(:not_found) if m.nil?
        atts = MailInbox.attachments(m)
        i = "#{params[:index]}".to_i
        return head(:not_found) if i < 0 || i >= atts.size || !"#{params[:index]}".match?(/\A\d+\z/)
        a = atts[i]
        response.headers["Content-Disposition"] = "attachment; filename=\"#{MailAttachments.clean(a[0].to_s)}\""
        response.headers["X-Content-Type-Options"] = "nosniff"
        render body: a[2].to_s, content_type: a[1].to_s.empty? ? "application/octet-stream" : a[1].to_s
      end

      def inbox_destroy
        MailInbox.delete("#{params[:id]}")
        redirect_to MailInbox.path, notice: "Message deleted."
      end

      def inbox_clear
        n = MailInbox.clear
        redirect_to MailInbox.path, notice: "#{n} message(s) deleted."
      end

      # The empty inbox's snippet (rusp build writes one from the app's mailers).
      def inbox_snippet
        "UserMailer.welcome(user).deliver_later"
      end

      # "Send a test email": a sample message through the app's mail setup
      # (its delivery method and default sender), which lands in the inbox.
      def inbox_test
        from = MAILER_DEFAULTS["ApplicationMailer"] || MAILER_DEFAULTS["Rusp::Mailer"] || "noreply@localhost"
        text = "Hello from #{ToolShell.app_label}!\n\nThis is a test email, sent from the inbox at #{MailInbox.path}. " \
               "Mail your app sends in development lands here the same way.\n"
        html = "<!doctype html><html><body style=\"font:15px/1.6 system-ui,sans-serif;color:#1b1f24;max-width:520px;margin:24px auto;padding:0 16px\">" \
               "<h1 style=\"font-size:20px\">Hello from #{MailInbox.h(ToolShell.app_label)}!</h1>" \
               "<p>This is a test email, sent from the inbox at <code>#{MailInbox.h(MailInbox.path)}</code>.</p>" \
               "<p>Mail your app sends in development lands here the same way: open its HTML, its text or its source, " \
               "and download its attachments.</p></body></html>"
        Mailer.new.mail(to: "you@example.com", from: from, subject: "Test email from #{ToolShell.app_label}", body: text, html: html).deliver_now
        redirect_to MailInbox.path, notice: "Test email sent.", status: :see_other
      end

      # { "count": n, "latest": "id" }: what the page polls for.
      def inbox_poll
        ids = MailInbox.message_ids
        response.headers["Cache-Control"] = "no-store"
        render json: { "count" => ids.size.to_s, "latest" => ids.empty? ? "" : ids[0].to_s }
      end
    end
  end

  # `mount Rusp::Mailbox => "/mail"` in config/routes.rb.
  class Mailbox
    # Rusp::Mailbox.authenticate :admin -- deprecated: behind a signed-in
    # admin; `authenticate :user, ->(u) { u.admin? } do ... end` around the
    # mount line in config/routes.rb replaces it.
    def self.authenticate(who = :admin)
      Rusp.tool_login("mailbox")
    end

    #: (Rusp::Router, String) -> void
    def self.rusp_mount(r, at)
      MailInbox.draw(r, at)
    end
  end

  register_delivery_method("inbox", MailInbox::Delivery.new)
  # Mounted (and so in a development build), the inbox is where mail goes
  # unless the app chose otherwise: RUSP_MAIL_DELIVERY,
  # config.action_mailer.delivery_method or Rusp.mail_delivery win.
  $rusp_mail_delivery = "inbox" if $rusp_mail_delivery == "log"
end
