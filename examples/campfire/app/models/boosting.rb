# Boosts and their broadcasts (Messages::BoostsController#broadcast_create /
# broadcast_remove); a boost touches its message, as belongs_to touch: true does.
module Boosting
  def self.boost!(message, user, content)
    now = Clock.now_db
    b = nil
    Boost.transaction do
      b = Boost.create!(message_id: message.id, booster_id: user.id, content: content, created_at: now, updated_at: now)
      message.update_columns(updated_at: now)
      Facet::DB.execute("UPDATE rooms SET updated_at = ? WHERE id = ?", [now, message.room_id])
    end
    room = Room.find_by(id: message.room_id)
    unless room.nil?
      html = Facet::Controller.new.boost_html(b, message)
      Facet.broadcast(room.stream_name("messages"),
                      "<turbo-stream action=\"append\" target=\"boosts_" + message.dom_key + "\" maintain_scroll=\"true\"><template>" + html + "</template></turbo-stream>")
    end
    b
  end

  def self.unboost!(message, boost)
    room = Room.find_by(id: message.room_id)
    Boost.transaction do
      boost.destroy
      message.update_columns(updated_at: Clock.now_db)
    end
    Facet.broadcast(room.stream_name("messages"), "<turbo-stream action=\"remove\" target=\"boost_" + boost.id.to_s + "\"></turbo-stream>") unless room.nil?
  end
end
