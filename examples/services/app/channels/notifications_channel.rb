# Broadcast notifications for the signed-in user.
class NotificationsChannel < Facet::Channel
  def subscribed
    stream_from "notifications:User:#{connection[:user_id]}"
  end
end
