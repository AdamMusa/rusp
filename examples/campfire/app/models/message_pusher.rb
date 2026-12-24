# Room::MessagePusher and WebPush::Pool/Notification: a new message's Web Push
# notification for the room's members who are involved in everything (or in
# mentions, when mentioned) and not connected to the room, the author aside.
# Each subscription's notification carries the user's unread-room count as
# its badge; it is delivered only to an https endpoint of a browser vendor's
# push service (Push::Subscription#resolved_endpoint_ip), and a subscription
# the service says is gone is deleted.
class MessagePusher
  RELEVANT_SQL = "SELECT push_subscriptions.* FROM push_subscriptions " \
                 "INNER JOIN users ON users.id = push_subscriptions.user_id " \
                 "INNER JOIN memberships ON memberships.user_id = users.id " \
                 "WHERE memberships.room_id = ? AND memberships.involvement <> 'invisible' " \
                 "AND (memberships.connected_at IS NULL OR memberships.connected_at < ?) " \
                 "AND memberships.user_id <> ? AND memberships.involvement = ?"

  def initialize(room, message)
    @room = room
    @message = message
  end

  def push
    vapid = Campfire.vapid
    return if vapid.nil?
    text = payload_text
    title = text[0].to_s
    body = text[1].to_s
    cutoff = Clock.db(Time.now.to_i - Membership::CONNECTION_TTL)
    base = [@room.id.to_i, cutoff, @message.creator_id.to_i]
    deliver_all(PushSubscription.find_by_sql(RELEVANT_SQL + " ORDER BY push_subscriptions.id", base + ["everything"]), title, body, vapid)
    mentioned = mentionee_ids
    return if mentioned.empty?
    marks = mentioned.map { "?" }.join(", ")
    subs = PushSubscription.find_by_sql(RELEVANT_SQL + " AND push_subscriptions.user_id IN (" + marks + ") ORDER BY push_subscriptions.id",
                                        base + ["mentions"] + mentioned)
    deliver_all(subs, title, body, vapid)
  end

  private

  # build_direct_payload / build_shared_payload
  def payload_text
    creator = @message.creator
    name = creator.nil? ? "" : creator.name.to_s
    text = @message.plain_text_body.to_s
    if @room.direct?
      [name, text]
    else
      [@room.name.to_s, name + ": " + text]
    end
  end

  # Message#mentionees: the mentioned users who are in the room.
  def mentionee_ids
    ids = @message.mentioned_user_ids
    return [] if ids.empty?
    Membership.where(room_id: @room.id, user_id: ids).pluck(:user_id).map { |i| i.to_i }
  end

  def deliver_all(subscriptions, title, body, vapid)
    path = "/rooms/" + @room.id.to_s
    subscriptions.each do |sub|
      badge = Membership.where(user_id: sub.user_id).where("unread_at IS NOT NULL").count
      message = JSON.generate({ "title" => title, "options" => { "body" => body, "icon" => "/account/logo",
                                                                 "data" => { "path" => path, "badge" => badge } } })
      next unless PushSubscription.permitted_endpoint?(sub.endpoint)
      begin
        Facet::WebPush.deliver(endpoint: sub.endpoint.to_s, p256dh: sub.p256dh_key.to_s, auth: sub.auth_key.to_s,
                               message: message, vapid: vapid, urgency: "high")
      rescue Facet::WebPush::ExpiredSubscription
        PushSubscription.where(id: sub.id).delete_all
      rescue StandardError => e
        Facet.log("Error in WebPush delivery: #{e.class} #{e.message}")
      end
    end
  end
end
