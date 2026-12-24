class User < ApplicationRecord
  has_many :memberships, dependent: :delete_all
  has_many :sessions, dependent: :delete_all
  has_many :searches, dependent: :delete_all
  has_many :bans, dependent: :delete_all
  has_many :push_subscriptions, class_name: "PushSubscription", dependent: :delete_all
  has_one :webhook

  enum :role, %i[member administrator bot]
  enum :status, %i[active deactivated banned]

  has_secure_password validations: false

  after_create :grant_membership_to_open_rooms

  scope :ordered, -> { order(Arel.sql("LOWER(name)")) }

  def initials
    name.to_s.scan(/\b\w/).join
  end

  # "David – Programmer"
  def title
    b = bio.to_s
    b.strip.empty? ? name.to_s : name.to_s + " – " + b
  end

  def can_administer?(record = nil)
    return true if administrator?
    return false if record.nil?
    record.new_record? || record.creator_id == id
  end

  def to_param
    id.to_s
  end

  # ---- avatars ------------------------------------------------------------------

  def avatar_token
    signed_id(purpose: "avatar")
  end

  def self.from_avatar_token(token)
    find_signed(token, purpose: "avatar")
  end

  # /users/<avatar token>/avatar?v=<updated_at as a number>
  def avatar_path
    "/users/" + avatar_token + "/avatar?v=" + Clock.number(updated_at.to_s)
  end

  def avatar_attachment
    ActiveStorageAttachment.find_by(record_type: "User", record_id: id, name: "avatar")
  end

  # ---- mentions (Action Text attachables) ------------------------------------------

  def attachable_sgid
    Facet::RailsCompat.sgid("User", id.to_i, "attachable")
  end

  # ---- bots --------------------------------------------------------------------------

  def bot_key
    id.to_s + "-" + bot_token.to_s
  end

  def self.authenticate_bot(key)
    k = key.to_s.strip
    dash = k.index("-")
    return nil if dash.nil?
    User.find_by(id: k[0, dash].to_i, bot_token: k[(dash + 1)..].to_s, role: 2, status: 0)
  end

  def self.generate_bot_token
    SecureRandom.alphanumeric(12)
  end

  def webhook_url
    w = Webhook.find_by(user_id: id)
    w.nil? ? nil : w.url
  end

  # ---- transfers -----------------------------------------------------------------------

  TRANSFER_LINK_EXPIRY = 4 * 3600

  def transfer_id
    signed_id(purpose: "transfer", expires_in: TRANSFER_LINK_EXPIRY)
  end

  def self.find_by_transfer_id(id)
    find_signed(id, purpose: "transfer")
  end

  # ---- account lifecycle ---------------------------------------------------------------

  def deactivate
    User.transaction do
      direct_ids = Room.where(type: "Rooms::Direct").pluck(:id)
      Membership.where(user_id: id).where.not(room_id: direct_ids).delete_all
      PushSubscription.where(user_id: id).delete_all
      Search.where(user_id: id).delete_all
      Session.where(user_id: id).delete_all
      email = email_address.to_s
      email = email.sub("@", "-deactivated-" + SecureRandom.uuid + "@") unless email.empty?
      update_columns(status: User.statuses["deactivated"], email_address: email.empty? ? nil : email, updated_at: Clock.now_db)
    end
  end

  def ban!
    User.transaction do
      Session.where(user_id: id).pluck(:ip_address).compact.uniq.each do |ip|
        Ban.create!(user_id: id, ip_address: ip.to_s, created_at: Clock.now_db, updated_at: Clock.now_db) if Ban.public_ip?(ip)
      end
      Session.where(user_id: id).delete_all
      update_columns(status: User.statuses["banned"], updated_at: Clock.now_db)
    end
    RemoveBannedContentJob.perform_later("user_id" => id)
  end

  def unban!
    User.transaction do
      Ban.where(user_id: id).delete_all
      update_columns(status: User.statuses["active"], updated_at: Clock.now_db)
    end
  end

  private

  def grant_membership_to_open_rooms
    now = Clock.now_db
    Room.where(type: "Rooms::Open").pluck(:id).each do |room_id|
      Membership.grant(room_id, id, "mentions", now)
    end
  end
end
