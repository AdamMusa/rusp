# What a request learns about its viewer (session and user from the cookie;
# a membership and its room), kept per worker process with the database
# version it was read at. While Facet::DB.version has not moved, nothing in
# the database has changed, so the next request with the same cookie (or
# the same user and room) is answered from here: the same answer the
# queries would give, without them.
class SessionMemo
  attr_reader :version, :session, :user

  def initialize(version, session, user)
    @version = version
    @session = session
    @user = user
  end
end

class MembershipMemo
  attr_reader :version, :membership, :room

  def initialize(version, membership, room)
    @version = version
    @membership = membership
    @room = room
  end
end

module RequestMemo
  SESSIONS = {} #: Hash[String, SessionMemo]
  MEMBERSHIPS = {} #: Hash[String, MembershipMemo]
  LIMIT = 20_000

  def self.session(raw, version)
    m = SESSIONS[raw]
    m && m.version == version ? m : nil
  end

  def self.remember_session(raw, version, session, user)
    SESSIONS.clear if SESSIONS.size >= LIMIT
    SESSIONS[raw] = SessionMemo.new(version, session, user)
  end

  # The viewer's membership in room_id and the room (nil, nil when none).
  def self.membership(user_id, room_id)
    v = Facet::DB.version
    key = user_id.to_s + ":" + room_id.to_s
    m = MEMBERSHIPS[key]
    return m if m && m.version == v
    ms = Membership.find_by(user_id: user_id, room_id: room_id)
    room = ms.nil? ? nil : Room.find_by(id: ms.room_id)
    MEMBERSHIPS.clear if MEMBERSHIPS.size >= LIMIT
    m = MembershipMemo.new(v, ms, room)
    MEMBERSHIPS[key] = m
    m
  end
end
