class TypingNotificationsChannel < Facet::Channel
  def subscribed
    m = RoomChannelSupport.membership(connection[:user_id].to_i, params["room_id"].to_i)
    room = m.nil? ? nil : Room.find_by(id: m.room_id)
    if room.nil?
      reject
      return
    end
    @typing_stream = "typing:" + RoomChannelSupport.stream(room)
    stream_from(@typing_stream)
  end

  def start(data)
    Facet.broadcast(@typing_stream.to_s, { "action" => "start", "user" => { "id" => connection[:user_id].to_i, "name" => connection[:user_name].to_s } })
  end

  def stop(data)
    Facet.broadcast(@typing_stream.to_s, { "action" => "stop", "user" => { "id" => connection[:user_id].to_i, "name" => connection[:user_name].to_s } })
  end
end
