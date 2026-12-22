class Room < ApplicationRecord
  has_many :messages

  # The newest `n` messages with their authors (two queries: the messages,
  # then their users).
  def latest_messages(n = 40)
    messages.includes(:user).order(created_at: :desc, id: :desc).limit(n)
  end
end
