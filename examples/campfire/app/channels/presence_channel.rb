class PresenceChannel < Facet::Channel
  def subscribed
    m = RoomChannelSupport.membership(connection[:user_id].to_i, params["room_id"].to_i)
    room = m.nil? ? nil : Room.find_by(id: m.room_id)
    if room.nil?
      reject
      return
    end
    @room_id = room.id.to_i
    stream_from("presence:" + RoomChannelSupport.stream(room))
    m.present
    Facet.broadcast("user_" + connection[:user_id].to_s + "_reads", { "room_id" => @room_id })
  end

  def unsubscribed
    return if rejected?
    m = RoomChannelSupport.membership(connection[:user_id].to_i, @room_id.to_i)
    m.disconnected unless m.nil?
  end

  def refresh(data)
    m = RoomChannelSupport.membership(connection[:user_id].to_i, @room_id.to_i)
    m.refresh_connection unless m.nil?
  end
end
