class UnreadRoomsChannel < Facet::Channel
  def subscribed
    stream_from("user_" + connection[:user_id].to_s + "_unreads")
  end
end
