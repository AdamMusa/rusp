# Broadcast notifications for the signed-in user.
class NotificationsChannel < Rusp::Channel
  def subscribed
    stream_from "notifications:User:#{connection[:user_id]}"
  end
end
