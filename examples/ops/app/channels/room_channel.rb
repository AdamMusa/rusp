class RoomChannel < Rusp::Channel
  def subscribed
    stream_from stream_name
  end

  def speak(data)
    Rusp.broadcast(stream_name, data)
  end

  private

  def stream_name
    "room:#{params[:id]}"
  end
end
