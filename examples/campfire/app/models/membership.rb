class Membership < ApplicationRecord
  CONNECTION_TTL = 60

  belongs_to :room
  belongs_to :user

  INVOLVEMENTS = %w[invisible nothing mentions everything]

  # Membership.insert_all, as Room#memberships.grant_to does it (no callbacks).
  def self.grant(room_id, user_id, involvement, now = Clock.now_db)
    Facet::DB.execute("INSERT OR IGNORE INTO memberships (room_id, user_id, involvement, connections, created_at, updated_at) VALUES (?, ?, ?, 0, ?, ?)",
                      [room_id, user_id, involvement, now, now])
  end

  def unread?
    !unread_at.nil?
  end

  def involved_in_invisible?
    involvement.to_s == "invisible"
  end

  def connected?
    c = connected_at
    !c.nil? && c.to_s >= Clock.db(Time.now.to_i - CONNECTION_TTL)
  end

  # PresenceChannel: present / absent / refresh (Membership::Connectable)
  def present
    n = connected? ? connections.to_i + 1 : 1
    now = Clock.now_db
    Facet::DB.execute("UPDATE memberships SET connections = ?, connected_at = ?, unread_at = NULL WHERE id = ?", [n, now, id])
  end

  def disconnected
    n = connected? ? connections.to_i - 1 : 0
    n = 0 if n < 0
    now = Clock.now_db
    if n < 1
      Facet::DB.execute("UPDATE memberships SET connections = ?, connected_at = NULL, updated_at = ? WHERE id = ?", [n, now, id])
    else
      Facet::DB.execute("UPDATE memberships SET connections = ?, updated_at = ? WHERE id = ?", [n, now, id])
    end
  end

  def refresh_connection
    now = Clock.now_db
    if connected?
      Facet::DB.execute("UPDATE memberships SET connected_at = ?, updated_at = ? WHERE id = ?", [now, now, id])
    else
      Facet::DB.execute("UPDATE memberships SET connections = connections + 1, connected_at = ?, updated_at = ? WHERE id = ?", [now, now, id])
    end
  end

  def read
    Facet::DB.execute("UPDATE memberships SET unread_at = NULL, updated_at = ? WHERE id = ?", [Clock.now_db, id])
  end
end
