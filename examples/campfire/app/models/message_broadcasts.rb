# What follows a new, changed or removed message: the room's live stream
# (Turbo Streams over Action Cable), unread notices to its members, bot
# webhooks and push notifications (Message::Broadcasts, Room#receive,
# MessagesController#deliver_webhooks_to_bots).
module MessageBroadcasts
  def self.stream_html(action, target, html)
    "<turbo-stream action=\"" + action + "\" target=\"" + target + "\"><template>" + html + "</template></turbo-stream>"
  end

  # broadcast_create: append to the room, then tell each member the room is active.
  def self.created(room, html)
    Facet.broadcast(room.stream_name("messages"), MessageBroadcasts.stream_html("append", room.dom("messages"), html))
    Membership.where(room_id: room.id).pluck(:user_id).each do |uid|
      Facet.broadcast("user_" + uid.to_s + "_unreads", { "roomId" => room.id.to_i })
    end
  end

  def self.replaced_presentation(room, message, presentation_html)
    t = "<turbo-stream action=\"replace\" target=\"presentation_" + message.dom_key + "\" maintain_scroll=\"true\"><template>" + presentation_html + "</template></turbo-stream>"
    Facet.broadcast(room.stream_name("messages"), t)
  end

  def self.removed(room, message)
    Facet.broadcast(room.stream_name("messages"), "<turbo-stream action=\"remove\" target=\"" + message.dom_key + "\"></turbo-stream>")
  end

  # Bots hear about messages in their direct rooms and messages mentioning them.
  def self.deliver_webhooks(room, message)
    ids = room.direct? ? room.user_ids : message.mentioned_user_ids
    return if ids.empty?
    User.where(id: ids, role: User.roles["bot"], status: User.statuses["active"]).to_a.each do |bot|
      next if bot.id == message.creator_id
      next if Webhook.find_by(user_id: bot.id).nil?
      BotWebhookJob.perform_later("bot_id" => bot.id.to_i, "message_id" => message.id.to_i)
    end
  end

  # Room::PushMessageJob, enqueued only when some subscription could get it.
  def self.push_later(room, message)
    cutoff = Clock.db(Time.now.to_i - Membership::CONNECTION_TTL)
    n = Facet::DB.value("SELECT COUNT(*) FROM push_subscriptions s JOIN memberships m ON m.user_id = s.user_id WHERE m.room_id = ? AND m.user_id <> ? " \
                        "AND m.involvement IN ('everything', 'mentions') AND (m.connected_at IS NULL OR m.connected_at < ?)",
                        [room.id, message.creator_id, cutoff])
    PushMessageJob.perform_later("room_id" => room.id.to_i, "message_id" => message.id.to_i) if n.to_i > 0
  end
end
