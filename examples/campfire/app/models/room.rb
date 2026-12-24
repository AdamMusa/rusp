# Rooms::Open, Rooms::Closed and Rooms::Direct share this table and model;
# the `type` column says which (single-table inheritance is off: the three
# differ only in a few predicates, and STI rows take the slower reader).
class Room < ApplicationRecord
  self.inheritance_column = nil

  OPEN = "Rooms::Open"
  CLOSED = "Rooms::Closed"
  DIRECT = "Rooms::Direct"

  scope :ordered_by_name, -> { order(Arel.sql("LOWER(name)")) }

  has_many :memberships, dependent: :delete_all
  has_many :messages

  def open?
    type.to_s == OPEN
  end

  def closed?
    type.to_s == CLOSED
  end

  def direct?
    type.to_s == DIRECT
  end

  def to_param
    id.to_s
  end

  # dom_id(room, :messages) -> "messages_rooms_closed_5" (the STI class's param key)
  def dom(prefix)
    prefix + "_" + type.to_s.downcase.sub("::", "_") + "_" + id.to_s
  end

  # turbo_stream_from @room, :messages: the room's GlobalID (its STI class) + ":messages"
  def stream_name(suffix)
    Facet::RailsCompat.gid_param(type.to_s, id.to_i) + ":" + suffix
  end

  # Rooms::Open -> "opens", for /rooms/opens/:id/edit
  def type_path
    open? ? "opens" : closed? ? "closeds" : "directs"
  end

  def default_involvement
    direct? ? "everything" : "mentions"
  end

  # The first room (Room.original): the welcome invitation shows there.
  def self.original_id
    r = Room.order(:created_at).limit(1).pluck(:id)
    r.empty? ? 0 : r[0].to_i
  end

  def user_ids
    Membership.where(room_id: id).pluck(:user_id)
  end

  def users
    User.where(id: user_ids)
  end

  def grant_to(user_ids, now = Clock.now_db)
    inv = default_involvement
    user_ids.each { |uid| Membership.grant(id, uid, inv, now) }
  end

  def revoke_from(user_ids)
    Membership.where(room_id: id, user_id: user_ids).delete_all
  end

  # A room and its first memberships, in one transaction.
  def self.create_for(type, name, creator, user_ids)
    room = nil
    transaction do
      now = Clock.now_db
      room = Room.create!(type: type, name: name, creator_id: creator.id, created_at: now, updated_at: now)
      room.grant_to(user_ids, now)
    end
    room
  end

  # The direct room of exactly these people, made on first use.
  def self.direct_for(user_ids)
    want = user_ids.map(&:to_i).uniq.sort
    Room.where(type: DIRECT).pluck(:id).each do |rid|
      have = Membership.where(room_id: rid).pluck(:user_id).map(&:to_i).sort
      return Room.find_by(id: rid) if have == want
    end
    nil
  end

  # The name this room shows `viewer` (direct rooms: the other people).
  def display_name(viewer_id)
    return name.to_s unless direct?
    names = User.where(id: user_ids).where.not(id: viewer_id).order(:id).pluck(:name).map(&:to_s)
    if names.empty?
      u = User.find_by(id: viewer_id)
      return u.nil? ? "" : u.name.to_s
    end
    Words.to_sentence(names)
  end
end
