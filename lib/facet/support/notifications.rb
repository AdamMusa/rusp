# Notifications (Laravel notifications): one message, several channels.
#
#   class CommentPosted < Facet::Notification
#     queued                                  # deliver through the job runner
#
#     def initialize(comment)
#       @comment = comment
#     end
#
#     def via
#       [:database, :mail, :broadcast]
#     end
#
#     def to_database                         # stored as JSON in `notifications`
#       { "comment_id" => @comment.id, "body" => @comment.body }
#     end
#
#     def to_mail                             # a Facet::Message
#       mail to: notifiable.email, subject: "New comment", body: @comment.body
#     end
#
#     def to_broadcast                        # pushed to the user's stream
#       to_database                           # (the default)
#     end
#   end
#
#   class User < ApplicationRecord
#     include Facet::Notifiable
#   end
#
# More channels:
#
#     def via
#       [:webhook, :slack, :sms]
#     end
#
#     def to_webhook                          # POSTed as signed JSON from the job runner
#       webhook "https://example.com/hooks", { "event" => "comment.posted" }, secret: ENV["HOOK_SECRET"].to_s
#     end
#
#     def to_slack                            # a Slack incoming webhook (notifiable.slack_webhook_url
#       slack "New comment: #{@comment.body}" #  or SLACK_WEBHOOK_URL unless url: is given)
#     end
#
#     def to_channel(name)                    # any channel registered with Facet.notification_channel
#       { "to" => notifiable.phone, "text" => "New comment" }
#     end
#
#   Facet.notification_channel(:sms) { |notifiable, payload| SmsGateway.send(payload["to"], payload["text"]) }
#
#   user.notify(CommentPosted.new(comment))   # `notifiable` is the user
#   user.notifications.unread.count
#   user.notifications.unread.mark_as_read
#   user.notifications.first.data["body"]
#
# The broadcast channel sends {"type":"notification", ...} with
# Facet.broadcast to `user.notification_stream` ("notifications:User:5"
# unless the model overrides it): stream it from a channel that checks
# the connection's user. Queued notifications render their payloads when
# notify is called (so nothing needs serializing) and deliver them in the
# job runner; mail goes through the mail queue.
module Facet
  class CreateFacetNotifications < Migration
    def change
      create_table :notifications do |t|
        t.string :type, null: false
        t.string :notifiable_type, null: false
        t.integer :notifiable_id, null: false
        t.text :data
        t.datetime :read_at
        t.timestamps
      end
      add_index :notifications, [:notifiable_type, :notifiable_id]
    end
  end
  MIGRATIONS << CreateFacetNotifications.new(120, "create notifications")

  NOTIFICATION_QUEUED = {}
  NOTIFICATION_CHANNELS = {}

  # Facet.notification_channel(:sms) { |notifiable, payload| ... }: a channel of
  # your own; notifications that list it in `via` give their payload with
  # to_channel(:sms) (a Hash; it travels as JSON when queued).
  def self.notification_channel(name, &block)
    NOTIFICATION_CHANNELS[name.to_s] = block
  end

  # What to_webhook returns: POSTed as JSON (signed when there is a secret).
  class WebhookMessage
    attr_reader :url, :body, :secret, :headers

    def initialize(url, body, secret, headers)
      @url = url
      @body = body
      @secret = secret
      @headers = headers
    end
  end

  # What to_slack returns: a Slack incoming-webhook message.
  class SlackMessage
    attr_reader :text, :url, :blocks

    def initialize(text, url, blocks)
      @text = text
      @url = url
      @blocks = blocks
    end
  end

  class Notification
    attr_accessor :notifiable

    # Deliver through the job runner (Laravel's ShouldQueue).
    def self.queued(on = true)
      NOTIFICATION_QUEUED[name.to_s] = on
    end

    # The class and its ancestors by name (`facet build` defines it for
    # every notification class).
    FACET_LINEAGE = ["Facet::Notification"]

    def self.facet_lineage
      FACET_LINEAGE
    end

    def facet_lineage
      FACET_LINEAGE
    end

    def queued?
      facet_lineage.each do |n|
        v = NOTIFICATION_QUEUED[n]
        return v == true unless v.nil?
      end
      false
    end

    def via
      [:database]
    end

    def to_database
      {}
    end

    def to_mail
      nil
    end

    def to_broadcast
      to_database
    end

    def to_webhook
      nil
    end

    def to_slack
      nil
    end

    # The payload for a channel registered with Facet.notification_channel.
    def to_channel(name)
      to_database
    end

    # webhook url, { "event" => "x" }, secret: "...", headers: { "X-A" => "b" }
    def webhook(url, payload, secret: "", headers: nil)
      WebhookMessage.new(url.to_s, payload.is_a?(String) ? payload : JSON.generate(payload), secret.to_s,
                         headers.nil? ? "{}" : JSON.generate(headers))
    end

    # slack "text", url: "https://hooks.slack.com/...", blocks: [...]
    def slack(text, url: nil, blocks: nil)
      SlackMessage.new(text.to_s, url.nil? ? "" : url.to_s, blocks.nil? ? "" : JSON.generate(blocks))
    end

    # The `type` stored with database notifications.
    def notification_type
      facet_lineage[0]
    end

    # A Facet::Message, built with the mailer API.
    def mail(to:, subject:, body: "", html: nil, from: nil)
      Mailer.new.mail(to: to, subject: subject, body: body, html: html, from: from)
    end
  end

  # A row of the `notifications` table.
  class DatabaseNotification < Record
    self.table_name = "notifications"
    # `type` names the notification class, not a subclass (no STI)
    self.inheritance_column = nil

    def data
      raw = read_attribute("data").to_s
      return {} if raw.empty?
      v = JSON.parse(raw)
      v.is_a?(Hash) ? v : {}
    rescue JSON::ParserError
      {}
    end

    def notification_type
      read_attribute("type").to_s
    end

    def read_at
      read_attribute("read_at")
    end

    def read?
      !read_attribute("read_at").nil?
    end

    def unread?
      read_attribute("read_at").nil?
    end

    def mark_as_read
      update(read_at: Notifications.now_s) if unread?
      self
    end

    def mark_as_unread
      update(read_at: nil) if read?
      self
    end

    def as_json(**_opts)
      { "id" => id, "type" => notification_type, "data" => data, "read_at" => read_attribute("read_at"),
        "created_at" => read_attribute("created_at") }
    end
  end

  # user.notifications: a chainable view over the user's notifications,
  # newest first.
  class NotificationList
    include Enumerable

    def initialize(relation)
      @relation = relation
    end

    def unread
      NotificationList.new(@relation.where("read_at IS NULL"))
    end

    def read
      NotificationList.new(@relation.where("read_at IS NOT NULL"))
    end

    def of_type(type_name)
      NotificationList.new(@relation.where(type: type_name.to_s))
    end

    def limit(n)
      NotificationList.new(@relation.limit(n))
    end

    def find(id)
      n = @relation.where(id: id.to_i).first
      raise RecordNotFound, "Couldn't find notification #{id}" if n.nil?
      n
    end

    def to_a;    @relation.to_a; end
    def each(&block); @relation.to_a.each(&block); end
    def first;   @relation.first; end
    def count;   @relation.count; end
    def size;    @relation.count; end
    def empty?;  !@relation.exists?; end
    def any?;    @relation.exists?; end
    def as_json; @relation.to_a.map(&:as_json); end

    def mark_as_read
      @relation.where("read_at IS NULL").update_all(read_at: Notifications.now_s)
      nil
    end

    def destroy_all
      @relation.delete_all
    end
  end

  module Notifiable
    def notify(notification)
      Notifications.deliver(self, notification, notification.queued?)
    end

    def notify_now(notification)
      Notifications.deliver(self, notification, false)
    end

    def notifications
      NotificationList.new(DatabaseNotification.where(notifiable_type: self.class.name.to_s, notifiable_id: id).order(id: :desc))
    end

    def unread_notifications
      notifications.unread
    end

    # Where broadcast notifications go; override in the model if you like.
    def notification_stream
      "notifications:#{self.class.name}:#{id}"
    end

    # Where :slack notifications go unless they name a url (override per model).
    def slack_webhook_url
      ENV["SLACK_WEBHOOK_URL"].to_s
    end
  end

  module Notifications
    def self.now_s
      Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    end

    # Renders every channel's payload now; delivers now or in the runner.
    def self.deliver(notifiable, n, queued)
      ntype = n.notification_type
      ntype_owner = notifiable.class.name.to_s
      db = ""
      bc = ""
      msg = nil
      n.notifiable = notifiable
      http = [[""]]
      http.pop
      custom = [[""]]
      custom.pop
      n.via.each do |ch|
        case ch.to_s
        when "database" then db = JSON.generate(n.to_database)
        when "broadcast" then bc = JSON.generate(n.to_broadcast)
        when "mail" then msg = n.to_mail
        when "webhook"
          w = n.to_webhook
          http << [w.url, w.body, w.secret, w.headers] unless w.nil?
        when "slack"
          sm = n.to_slack
          unless sm.nil?
            url = sm.url.empty? ? notifiable.slack_webhook_url.to_s : sm.url
            raise Error, "#{ntype}: no Slack webhook URL (slack url:, slack_webhook_url or SLACK_WEBHOOK_URL)" if url.empty?
            payload = sm.blocks.empty? ? JSON.generate({ "text" => sm.text }) : "{\"text\":#{JSON.generate(sm.text)},\"blocks\":#{sm.blocks}}"
            http << [url, payload, "", "{}"]
          end
        else
          raise Error, "#{ntype}: unknown notification channel #{ch.inspect}" unless NOTIFICATION_CHANNELS.key?(ch.to_s)
          custom << [ch.to_s, JSON.generate(n.to_channel(ch.to_s))]
        end
      end
      # Webhooks always go through the job runner (an HTTP call per channel).
      http.each { |h| Notifications.deliver_http(h[0], h[1], h[2], h[3]) }
      custom.each do |c|
        if queued
          NotificationChannelJob.perform_later("channel" => c[0], "payload" => c[1], "notifiable_type" => ntype_owner,
                                               "notifiable_id" => notifiable.id)
        else
          NOTIFICATION_CHANNELS[c[0]].call(notifiable, JSON.parse(c[1]))
        end
      end
      stream = notifiable.notification_stream.to_s
      if queued
        NotificationDeliveryJob.perform_later("type" => ntype, "notifiable_type" => ntype_owner,
                                              "notifiable_id" => notifiable.id, "database" => db,
                                              "broadcast" => bc, "stream" => stream)
        msg.deliver_later if msg
      else
        deliver_rendered(ntype, ntype_owner, notifiable.id, db, bc, stream)
        msg.deliver_now if msg
      end
      nil
    end

    # :webhook / :slack delivery (facet/support/webhooks redefines it; `facet
    # build` loads that file when an app uses to_webhook or to_slack).
    def self.deliver_http(url, body, secret, headers_json)
      raise Error, "webhook and slack notifications need facet/support/webhooks (define to_webhook / to_slack, then facet build)"
    end

    def self.deliver_rendered(ntype, owner_type, owner_id, db, bc, stream)
      id = 0
      unless db.empty?
        rec = DatabaseNotification.create(type: ntype, notifiable_type: owner_type, notifiable_id: owner_id, data: db)
        id = rec.id.to_i
      end
      unless bc.empty?
        Facet.broadcast(stream, { "type" => "notification", "id" => id, "notification_type" => ntype,
                                  "data" => JSON.parse(bc) })
      end
      id
    end
  end

  class NotificationDeliveryJob < Job
    queue_as :notifications

    def perform(args)
      Notifications.deliver_rendered(args["type"].to_s, args["notifiable_type"].to_s, args["notifiable_id"].to_i,
                                     args["database"].to_s, args["broadcast"].to_s, args["stream"].to_s)
    end
  end

  # A queued notification's custom channel (Facet.notification_channel).
  class NotificationChannelJob < Job
    queue_as :notifications

    def perform(args)
      blk = NOTIFICATION_CHANNELS[args["channel"].to_s]
      raise Error, "no notification channel #{args["channel"]}" if blk.nil?
      owner = Record.model_class(args["notifiable_type"].to_s).find_by(id: args["notifiable_id"].to_i)
      blk.call(owner, JSON.parse(args["payload"].to_s))
    end
  end
end
