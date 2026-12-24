# The membership of the subscribing user in params[:room_id] (RoomChannel).
module RoomChannelSupport
  def self.membership(user_id, room_id)
    Membership.find_by(user_id: user_id, room_id: room_id)
  end

  # stream_for @room: the room's GlobalID param
  def self.stream(room)
    Facet::RailsCompat.gid_param(room.type.to_s, room.id.to_i)
  end
end
