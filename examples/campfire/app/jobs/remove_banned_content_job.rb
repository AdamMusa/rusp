class RemoveBannedContentJob < Facet::Job
  def perform(args)
    Message.where(creator_id: args["user_id"].to_i).to_a.each do |m|
      room = Room.find_by(id: m.room_id)
      m.destroy_fully!
      MessageBroadcasts.removed(room, m) unless room.nil?
    end
  end
end
