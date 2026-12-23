class RoomChannel < Facet::Channel
  def subscribed
    stream_from stream_name
  end

  def speak(data)
    Facet.broadcast(stream_name, data)
  end

  private

  def stream_name
    "room:#{params[:id]}"
  end
end
