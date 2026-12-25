class Message < ApplicationRecord
  include Rusp::Broadcasts
  validates :body, presence: true
  after_create :announce
  after_destroy :retract

  private

  # Turbo Streams over the cable WebSocket to every page showing turbo_stream_from "messages"
  def announce
    broadcast_append_to "messages"            # renders messages/_message into #messages
  end

  def retract
    broadcast_remove_to "messages"            # removes #message_<id>
  end
end
