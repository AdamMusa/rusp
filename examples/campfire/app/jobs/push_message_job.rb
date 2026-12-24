# Room::PushMessageJob
class PushMessageJob < Facet::Job
  def perform(args)
    room = Room.find_by(id: args["room_id"].to_i)
    message = Message.find_by(id: args["message_id"].to_i)
    return if room.nil? || message.nil?
    MessagePusher.new(room, message).push
  end
end
