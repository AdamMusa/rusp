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
# message or the whole inbox can be deleted. The list refreshes by itself
# when a new message arrives (the page polls <path>/poll every 2 seconds).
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
require_relative "../routing/mounts"
require_relative "../server/peer"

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
      r.get p, to: "rusp_mailbox#index"
      r.get p + "/poll", to: "rusp_mailbox#poll"
      r.post p + "/clear", to: "rusp_mailbox#clear"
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

    STYLE = "*{box-sizing:border-box}body{margin:0;font:14px/1.45 system-ui,sans-serif;color:#1d1d1f;background:#f5f5f7}" \
            "header{display:flex;align-items:center;gap:12px;padding:10px 16px;background:#1d1d1f;color:#fff}" \
            "header b{font-size:15px}header .n{opacity:.7}header form{margin-left:auto}" \
            "button{font:inherit;padding:5px 12px;border-radius:6px;border:1px solid #c7c7cc;background:#fff;cursor:pointer}" \
            "button.danger{color:#b00020}.wrap{display:flex;height:calc(100vh - 46px)}" \
            ".list{width:360px;overflow:auto;border-right:1px solid #ddd;background:#fff;margin:0;padding:0;list-style:none}" \
            ".list a{display:block;padding:10px 14px;border-bottom:1px solid #eee;color:inherit;text-decoration:none}" \
            ".list a.on{background:#e8f0fe}.list .s{font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}" \
            ".list .m{color:#6e6e73;font-size:12px}.msg{flex:1;overflow:auto;padding:16px 20px}" \
            ".msg dl{display:grid;grid-template-columns:90px 1fr;gap:2px 10px;margin:0 0 12px}.msg dt{color:#6e6e73}.msg dd{margin:0}" \
            ".tabs a{display:inline-block;padding:6px 12px;margin-right:4px;border-radius:6px 6px 0 0;background:#e5e5ea;color:inherit;text-decoration:none}" \
            ".tabs a.on{background:#fff;font-weight:600}.pane{background:#fff;border:1px solid #ddd;padding:12px;min-height:300px}" \
            "iframe{width:100%;height:60vh;border:0;background:#fff}pre{white-space:pre-wrap;word-break:break-word;margin:0}" \
            ".empty{padding:40px;color:#6e6e73;text-align:center}.att a{margin-right:12px}" \
            "@media (prefers-color-scheme:dark){body{background:#1c1c1e;color:#f2f2f7}.list,.pane{background:#2c2c2e;border-color:#3a3a3c}" \
            ".list a{border-color:#3a3a3c}.list a.on{background:#3a3a5c}.tabs a{background:#3a3a3c}.tabs a.on{background:#2c2c2e}" \
            "button{background:#3a3a3c;color:#f2f2f7;border-color:#48484a}button.danger{color:#ff8a80}a{color:#8ab4ff}.list a{color:inherit}}"

    # The page: the list on the left, the selected message (if any) on the right.
    #: (Array[String], Hash[String, String]?, String, String, String) -> String
    def self.page_html(ids, msg, tab, csrf, nonce)
      base = MailInbox.path
      sel = msg.nil? ? "" : msg["id"].to_s
      o = +"<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
      o << "<meta name=\"robots\" content=\"noindex\"><title>Mail (#{ids.size})</title><style>#{STYLE}</style></head><body>"
      o << "<header><b>Mail</b><span class=\"n\">#{ids.size} message(s), development only</span>"
      unless ids.empty?
        o << "<form method=\"post\" action=\"#{h(base)}/clear\" onsubmit=\"return confirm('Delete every message?')\">"
        o << "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\"><button class=\"danger\">Clear all</button></form>"
      end
      o << "</header><div class=\"wrap\"><ul class=\"list\" id=\"inbox-list\">"
      ids.first(500).each do |id|
        m = MailInbox.message(id)
        next if m.nil?
        on = id == sel ? " class=\"on\"" : ""
        o << "<li><a#{on} href=\"#{h(base)}/#{h(id)}\"><div class=\"s\">#{h(m["subject"].to_s.empty? ? "(no subject)" : m["subject"])}</div>"
        o << "<div class=\"m\">to #{h(m["to"])} · #{h(MailInbox.time_text(m["at"].to_s))}</div></a></li>"
      end
      o << "</ul><section class=\"msg\">"
      if msg.nil?
        o << "<div class=\"empty\">#{ids.empty? ? "No mail yet. Mail the app sends in development appears here." : "Pick a message."}</div>"
      else
        o << MailInbox.message_html(msg, tab, csrf)
      end
      o << "</section></div>"
      latest = ids.empty? ? "" : ids[0].to_s
      o << "<script nonce=\"#{h(nonce)}\">(function(){var latest=#{JSON.quote(latest)};setInterval(function(){" \
           "fetch(#{JSON.quote(base + "/poll")},{headers:{Accept:'application/json'}}).then(function(r){return r.json()})" \
           ".then(function(d){if(d.latest!==latest){location.reload()}}).catch(function(){})},2000)})()</script>"
      o << "</body></html>"
      o
    end

    #: (Hash[String, String], String, String) -> String
    def self.message_html(m, tab, csrf)
      base = MailInbox.path + "/" + m["id"].to_s
      o = +"<h2>#{h(m["subject"].to_s.empty? ? "(no subject)" : m["subject"])}</h2><dl>"
      [["From", "from"], ["To", "to"], ["Cc", "cc"], ["Bcc", "bcc"], ["Reply-To", "reply_to"]].each do |kv|
        v = m[kv[1].to_s].to_s
        o << "<dt>#{kv[0]}</dt><dd>#{h(v)}</dd>" unless v.empty?
      end
      o << "<dt>Date</dt><dd>#{h(MailInbox.time_text(m["at"].to_s))}</dd></dl>"
      atts = MailInbox.attachments(m)
      unless atts.empty?
        o << "<p class=\"att\">Attachments: "
        atts.each_with_index do |a, i|
          o << "<a href=\"#{h(base)}/attachments/#{i}\">#{h(a[0])}</a> <span class=\"m\">(#{h(a[1])}, #{a[2].to_s.bytesize} bytes)</span> "
        end
        o << "</p>"
      end
      has_html = !m["html"].to_s.empty?
      t = tab
      t = has_html ? "html" : "text" if t.empty? || (t == "html" && !has_html)
      o << "<nav class=\"tabs\">"
      o << "<a#{t == "html" ? " class=\"on\"" : ""} href=\"#{h(base)}?tab=html\">HTML</a>" if has_html
      o << "<a#{t == "text" ? " class=\"on\"" : ""} href=\"#{h(base)}?tab=text\">Text</a>"
      o << "<a#{t == "raw" ? " class=\"on\"" : ""} href=\"#{h(base)}?tab=raw\">Source</a>"
      o << "</nav><div class=\"pane\">"
      case t
      when "html"
        o << "<iframe sandbox=\"\" referrerpolicy=\"no-referrer\" src=\"#{h(base)}/html\" title=\"HTML part\"></iframe>"
      when "raw"
        o << "<pre>#{h(m["raw"])}</pre><p><a href=\"#{h(base)}/raw?download=1\">Download .eml</a></p>"
      else
        text = m["text"].to_s
        o << (text.empty? ? "<p class=\"m\">This message has no text part.</p>" : "<pre>#{h(text)}</pre>")
      end
      o << "</div><form method=\"post\" action=\"#{h(base)}\" style=\"margin-top:12px\"><input type=\"hidden\" name=\"_method\" value=\"delete\">"
      o << "<input type=\"hidden\" name=\"authenticity_token\" value=\"#{h(csrf)}\"><button class=\"danger\">Delete</button></form>"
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
        render html: MailInbox.page_html(ids, ids.empty? ? nil : MailInbox.message(ids[0].to_s), "#{params[:tab]}", "#{form_authenticity_token}",
                                    "#{content_security_policy_nonce}")
      end

      def inbox_show
        m = MailInbox.message("#{params[:id]}")
        return head(:not_found) if m.nil?
        @inbox_message = m
        @inbox_messages = MailInbox.message_ids
        return render("rusp_mailbox/show") if rusp_view?("rusp_mailbox/show")
        response.headers["Cache-Control"] = "no-store"
        render html: MailInbox.page_html(MailInbox.message_ids, m, "#{params[:tab]}", "#{form_authenticity_token}", "#{content_security_policy_nonce}")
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
