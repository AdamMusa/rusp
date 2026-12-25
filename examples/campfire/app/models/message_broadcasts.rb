# What follows a new, changed or removed message: the room's live stream
# (Turbo Streams over the cable WebSocket), unread notices to its members, bot
# webhooks and push notifications (Message::Broadcasts, Room#receive,
# MessagesController#deliver_webhooks_to_bots).
module MessageBroadcasts
  def self.stream_html(action, target, html)
    "<turbo-stream action=\"" + action + "\" target=\"" + target + "\"><template>" + html + "</template></turbo-stream>"
  end

  # broadcast_create: append to the room, then tell each member the room is active.
  def self.created(room, html)
    Rusp.broadcast(room.stream_name("messages"), MessageBroadcasts.stream_html("append", room.dom("messages"), html))
    Membership.where(room_id: room.id).pluck(:user_id).each do |uid|
      Rusp.broadcast("user_" + uid.to_s + "_unreads", { "roomId" => room.id.to_i })
    end
  end

  def self.replaced_presentation(room, message, presentation_html)
    t = "<turbo-stream action=\"replace\" target=\"presentation_" + message.dom_key + "\" maintain_scroll=\"true\"><template>" + presentation_html + "</template></turbo-stream>"
    Rusp.broadcast(room.stream_name("messages"), t)
  end

  def self.removed(room, message)
    Rusp.broadcast(room.stream_name("messages"), "<turbo-stream action=\"remove\" target=\"" + message.dom_key + "\"></turbo-stream>")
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

  # Room::PushMessageJob sends Web Push (VAPID-signed, aes128gcm) to the
  # members involved in everything (or mentioned) who are not looking at the
  # room. Rusp has no Web Push client yet, so nothing is sent: push
  # subscriptions are stored and listed, not delivered to.
  def self.push_later(room, message)
    nil
  end
end
