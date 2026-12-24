# Turbo stream of a room's messages, authorized at subscription: the stream
# name must be signed, name a room (by GlobalID) and the user be a member.
class RoomMessagesChannel < Facet::Channel
  def subscribed
    name = Facet::Turbo.verify_stream_name(params["signed_stream_name"].to_s)
    room_id = name.nil? ? 0 : RoomMessagesChannel.room_id_of(name)
    if room_id > 0 && !Membership.find_by(user_id: connection[:user_id].to_i, room_id: room_id).nil?
      stream_from(name.to_s)
    else
      reject
    end
  end

  def self.room_id_of(name)
    return 0 unless name.end_with?(":messages")
    ref = Facet::RailsCompat.parse_gid(name.delete_suffix(":messages"))
    return 0 if ref.nil?
    t = ref[0].to_s
    return 0 unless t == "Room" || t == "Rooms::Open" || t == "Rooms::Closed" || t == "Rooms::Direct"
    ref[1].to_i
  end
end
