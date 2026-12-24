# Room::PushMessageJob: Web Push to the members who want this message
# (everything, or mentions when mentioned) and are not looking at the room.
# Delivery needs VAPID-signed, aes128gcm-encrypted requests to the browser's
# push service; recorded here, sent when Facet gets Web Push.
class PushMessageJob < Facet::Job
  def perform(args)
    Facet.log("push: room #{args["room_id"]} message #{args["message_id"]}")
  end
end
