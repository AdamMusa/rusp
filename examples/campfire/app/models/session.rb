# A signed-in browser: the session_token cookie (signed in the original app's cookie format)
# holds the token; deleting the row signs that browser out.
class Session < ApplicationRecord
  ACTIVITY_REFRESH_RATE = 3600

  belongs_to :user

  before_create :assign_token

  def self.start!(user, user_agent:, ip_address:)
    create!(user_id: user.id, user_agent: user_agent, ip_address: ip_address, last_active_at: Clock.now_db)
  end

  # A secure token: 24 base58 characters.
  def self.generate_token
    alphabet = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
    bytes = SecureRandom.random_bytes(24)
    out = +""
    i = 0
    while i < 24
      out << alphabet[bytes.getbyte(i).to_i % 58].to_s
      i += 1
    end
    out
  end

  def resume(user_agent:, ip_address:)
    if last_active_at.to_s < Clock.db(Time.now.to_i - ACTIVITY_REFRESH_RATE)
      update_columns(user_agent: user_agent, ip_address: ip_address, last_active_at: Clock.now_db, updated_at: Clock.now_db)
    end
  end

  private

  def assign_token
    self.token = Session.generate_token if token.to_s.empty?
  end
end
