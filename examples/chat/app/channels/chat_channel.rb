class ChatChannel < Facet::Channel
  def subscribed
    reject if room.empty?
    stream_from "chat:#{room}"
  end

  # perform("speak", {body: "..."}) from the client
  def speak(data)
    Message.create(room: room, body: data["body"].to_s, user_id: connection[:user_id])
  end

  # perform("typing") -> everyone else sees an indicator
  def typing(data)
    Facet.broadcast("chat:#{room}", { "type" => "typing", "user_id" => connection[:user_id] })
  end

  private

  def room
    params[:room].to_s
  end
end
