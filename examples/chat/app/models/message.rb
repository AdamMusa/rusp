class Message < ApplicationRecord
  belongs_to :user
  validates :room, presence: true
  validates :body, presence: true, length: { maximum: 2000 }
  after_create :broadcast_created

  def as_json(**_opts)
    { "id" => id, "room" => room, "body" => body, "user_id" => user_id,
      "author" => user ? user.name.to_s : "", "created_at" => created_at }
  end

  private

  # Every new message, however it was created, reaches the room's
  # WebSocket subscribers on every worker.
  def broadcast_created
    Facet.broadcast("chat:#{room}", { "type" => "message", "message" => as_json })
  end
end
