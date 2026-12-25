# Who is in the room, across every worker process (Rusp::Presence).
class RoomChannel < Rusp::Channel
  def subscribed
    if room.empty?
      reject
      return
    end
    stream_from stream
    user = User.find_by(id: connection[:user_id].to_s.to_i)
    Rusp::Presence.track(stream, connection[:user_id].to_s, { "email" => user.nil? ? "" : user.email.to_s,
                                                                "pid" => Rusp::Native.rusp_getpid })
    transmit_presence_state(stream)
  end

  # perform("away") -> the meta changes for everyone
  def away(data)
    Rusp::Presence.update(stream, connection[:user_id].to_s, { "status" => "away" })
  end

  private

  def room
    params[:room].to_s
  end

  def stream
    "room:#{room}"
  end
end
