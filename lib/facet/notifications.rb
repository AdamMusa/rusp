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
      n.via.each do |ch|
        case ch.to_s
        when "database" then db = JSON.generate(n.to_database)
        when "broadcast" then bc = JSON.generate(n.to_broadcast)
        when "mail" then msg = n.to_mail
        else raise Error, "#{ntype}: unknown notification channel #{ch.inspect}"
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
end
