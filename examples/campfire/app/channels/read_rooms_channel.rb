class ReadRoomsChannel < Facet::Channel
  def subscribed
    stream_from("user_" + connection[:user_id].to_s + "_reads")
  end
end
