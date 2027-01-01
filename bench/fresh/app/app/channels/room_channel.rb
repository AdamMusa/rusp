class RoomChannel < ApplicationCable::Channel
  def subscribed
    stream_from "room"
  end

  # Reply to the sender only.
  def echo(data)
    transmit(data)
  end

  # Every subscriber of the room.
  def broadcast(data)
    Rusp.broadcast("room", data)
  end
end
