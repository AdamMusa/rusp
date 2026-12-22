class User < ApplicationRecord
  include Facet::SecurePassword
  include Facet::Notifiable
  has_many :sessions, dependent: :destroy

  validates :email, presence: true, uniqueness: true, format: { with: /\A[^@\s]+@[^@\s]+\z/ }
  validate :password_is_acceptable
  before_validation :normalize_email
  after_create :welcome

  PASSWORD_RESET_TTL = 15 * 60

  # A signed, expiring token for a password reset link. It is bound to
  # the current password digest, so it stops working once used.
  def password_reset_token(expires_in = PASSWORD_RESET_TTL)
    data = "#{id}.#{Time.now.to_i + expires_in}"
    data + "." + User.password_reset_mac(data, password_digest.to_s)
  end

  def self.find_by_password_reset_token(token)
    parts = token.to_s.split(".")
    return nil unless parts.size == 3
    return nil if parts[1].to_i < Time.now.to_i
    user = find_by(id: parts[0].to_i)
    return nil if user.nil?
    data = parts[0].to_s + "." + parts[1].to_s
    Facet.secure_compare(parts[2].to_s, password_reset_mac(data, user.password_digest.to_s)) ? user : nil
  end

  def self.password_reset_mac(data, digest)
    Facet.hmac_sha256_hex(Facet.secret, "password_reset|" + data + "|" + digest)
  end

  private

  def welcome
    notify(WelcomeNotification.new)
  end

  def normalize_email
    self.email = email.to_s.strip.downcase
  end

  def password_is_acceptable
    plain = @password_plain
    if plain.nil?
      errors.add(:password, "can't be blank") if password_digest.to_s.empty?
      return
    end
    errors.add(:password, "is too short (minimum is 8 characters)") if plain.length < 8
    conf = read_attribute("password_confirmation")
    errors.add(:password_confirmation, "doesn't match Password") if !conf.nil? && conf.to_s != plain
  end
end
