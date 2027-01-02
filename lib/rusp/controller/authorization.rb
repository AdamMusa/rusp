# Permissions, groups and superusers: who may do what to which records.
#
# Every model has four permissions, "<table>.view", "<table>.add",
# "<table>.change" and "<table>.delete" ("posts.view" ...), registered by
# `rusp build` from app/models; an app declares its own with
#
#   Rusp::Authorization.permission "posts.publish", "Can publish posts"
#
# A user has a permission when one of their groups (roles) has it, or it
# was granted to them directly. A superuser (the users table's `admin`
# column, as `rusp new` creates it) has every permission. Groups and their
# members are edited on the admin's Groups page, or in code:
#
#   Rusp::Authorization.save_group(0, "Editors", ["posts.view", "posts.change"], [user.id.to_s])
#   Rusp::Authorization.grant(user, "posts.publish")
#
#   Rusp::Authorization.allowed?(user, "posts.change")     # true / false
#   has_permission?("posts.change")                         # in controllers and views (current_user)
#
# In a policy (app/policies, Rusp::Policy) the same check is
# `permission?("posts.change")`.
#
# Replacing the rules: `Rusp::Authorization.check_with { |user, permission| ... }`
# answers every check instead (several rules must all agree); the admin and
# has_permission? then ask only it. The tables (rusp_groups,
# rusp_group_permissions, rusp_user_groups, rusp_user_permissions) are
# created on first use.
#
# `rusp build` compiles this in with the admin, or when the app names
# Rusp::Authorization or has_permission?; it also writes the parts that
# know the app's users (tmp/rusp/modules.rb): who is a superuser, a user's id,
# the user list the Groups page offers.
module Rusp
  module Authorization
    ACTIONS = %w[view add change delete]
    CUSTOM_CODES = [""]
    CUSTOM_CODES.clear
    CUSTOM_LABELS = [""]
    CUSTOM_LABELS.clear
    MODEL_TABLES = [""]
    MODEL_TABLES.clear
    HOOKS = []
    READY = [false]

    # ---- the app's users (tmp/rusp/modules.rb redefines these) -----------------------------

    # Is u a superuser (every permission)?
    def self.superuser?(u)
      false
    end

    # u's id (0 for nobody).
    def self.user_id(u)
      0
    end

    # Is there at least one superuser? (The admin's login page says how to
    # make the first one when there is none.)
    def self.any_superuser?
      false
    end

    # [id, label] of the users the Groups page lists (up to 500).
    #: () -> Array[Array[String]]
    def self.user_choices
      out = [[""]]
      out.clear
      out
    end

    # ---- registry -----------------------------------------------------------------------

    # Rusp::Authorization.permission "posts.publish", "Can publish posts"
    #: (String, String) -> void
    def self.permission(code, label)
      c = code.to_s
      return if CUSTOM_CODES.include?(c)
      CUSTOM_CODES << c
      CUSTOM_LABELS << label.to_s
      nil
    end

    # A model's table, for its four permissions (tmp/rusp/modules.rb).
    def self.model(table)
      MODEL_TABLES << table.to_s unless MODEL_TABLES.include?(table.to_s)
      nil
    end

    # Every permission: [code, label], the models' first.
    #: () -> Array[Array[String]]
    def self.permissions
      out = [[""]]
      out.clear
      MODEL_TABLES.each do |t|
        ACTIONS.each { |a| out << [t + "." + a, "Can #{a} #{t.tr("_", " ")}"] }
      end
      CUSTOM_CODES.each_with_index { |c, i| out << [c, CUSTOM_LABELS[i].to_s] }
      out
    end

    def self.known?(code)
      Authorization.permissions.any? { |p| p[0] == code }
    end

    # Rusp::Authorization.check_with { |user, permission| ... }
    def self.check_with(&block)
      HOOKS << block
      nil
    end

    # ---- checks -------------------------------------------------------------------------

    # May user u use permission `code`?
    #: (untyped, String) -> bool
    def self.allowed?(u, code)
      return Authorization.hooks_allow?(u, code) unless HOOKS.empty?
      return false if u.nil?
      return true if Authorization.superuser?(u)
      Authorization.granted?(Authorization.user_id(u), code)
    end

    #: (untyped, String) -> bool
    def self.hooks_allow?(u, code)
      HOOKS.each do |hk|
        ok = begin
          hk.call(u, code) ? true : false
        rescue => e
          Rusp.log_error(e, "Rusp::Authorization.check_with")
          false
        end
        return false unless ok
      end
      true
    end

    # The permissions user u has (all of them for a superuser), for many
    # checks in one request.
    #: (untyped) -> Array[String]
    def self.permissions_of(u)
      out = [""]
      out.clear
      return out if u.nil?
      if Authorization.superuser?(u)
        Authorization.permissions.each { |p| out << p[0].to_s }
        return out
      end
      Authorization.codes_of(Authorization.user_id(u))
    end

    # Staff: may use the admin at all (a superuser, or any permission).
    #: (untyped) -> bool
    def self.staff?(u)
      return Authorization.hooks_allow?(u, "admin.access") unless HOOKS.empty?
      return false if u.nil?
      Authorization.superuser?(u) || !Authorization.codes_of(Authorization.user_id(u)).empty?
    end

    # ---- storage ------------------------------------------------------------------------

    def self.setup!
      return if READY[0]
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_groups (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE, created_at INTEGER NOT NULL)")
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_group_permissions (group_id INTEGER NOT NULL, permission TEXT NOT NULL, PRIMARY KEY (group_id, permission))")
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_user_groups (user_id INTEGER NOT NULL, group_id INTEGER NOT NULL, PRIMARY KEY (user_id, group_id))")
      DB.execute("CREATE TABLE IF NOT EXISTS rusp_user_permissions (user_id INTEGER NOT NULL, permission TEXT NOT NULL, PRIMARY KEY (user_id, permission))")
      READY[0] = true
      nil
    end

    #: (Integer, String) -> bool
    def self.granted?(uid, code)
      return false if uid <= 0
      Authorization.codes_of(uid).include?(code)
    end

    # The codes granted to user uid, directly or through a group.
    #: (Integer) -> Array[String]
    def self.codes_of(uid)
      out = [""]
      out.clear
      return out if uid <= 0
      Authorization.setup!
      DB.execute("SELECT permission FROM rusp_user_permissions WHERE user_id = ? UNION " \
                 "SELECT gp.permission FROM rusp_group_permissions gp JOIN rusp_user_groups ug ON ug.group_id = gp.group_id " \
                 "WHERE ug.user_id = ?", [uid, uid]).each { |r| out << r["permission"].to_s }
      out
    end

    # Rusp::Authorization.grant(user, "posts.publish") / revoke
    def self.grant(u, code)
      uid = Authorization.user_id(u)
      return false if uid <= 0
      Authorization.setup!
      DB.execute("INSERT OR IGNORE INTO rusp_user_permissions (user_id, permission) VALUES (?, ?)", [uid, code.to_s])
      true
    end

    def self.revoke(u, code)
      uid = Authorization.user_id(u)
      return false if uid <= 0
      Authorization.setup!
      DB.execute("DELETE FROM rusp_user_permissions WHERE user_id = ? AND permission = ?", [uid, code.to_s])
      true
    end

    # Puts user u in the group named name (created when missing).
    def self.add_to_group(u, name)
      uid = Authorization.user_id(u)
      return false if uid <= 0
      gid = Authorization.group_id(name.to_s)
      gid = Authorization.save_group(0, name.to_s, [""].first(0), [""].first(0)) if gid <= 0
      return false if gid <= 0
      DB.execute("INSERT OR IGNORE INTO rusp_user_groups (user_id, group_id) VALUES (?, ?)", [uid, gid])
      true
    end

    def self.group_id(name)
      Authorization.setup!
      rows = DB.execute("SELECT id FROM rusp_groups WHERE name = ?", [name])
      rows.empty? ? 0 : rows[0]["id"].to_i
    end

    # Every group: [id, name, member count, permission count].
    #: () -> Array[Array[String]]
    def self.groups
      Authorization.setup!
      out = [[""]]
      out.clear
      DB.execute("SELECT g.id, g.name, (SELECT COUNT(*) FROM rusp_user_groups ug WHERE ug.group_id = g.id) AS members, " \
                 "(SELECT COUNT(*) FROM rusp_group_permissions gp WHERE gp.group_id = g.id) AS perms FROM rusp_groups g ORDER BY g.name").each do |r|
        out << [r["id"].to_s, r["name"].to_s, r["members"].to_s, r["perms"].to_s]
      end
      out
    end

    # The group's name ("" when there is no such group).
    def self.group_name(id)
      Authorization.setup!
      rows = DB.execute("SELECT name FROM rusp_groups WHERE id = ?", [id.to_i])
      rows.empty? ? "" : rows[0]["name"].to_s
    end

    #: (Integer) -> Array[String]
    def self.group_permissions(id)
      Authorization.setup!
      out = [""]
      out.clear
      DB.execute("SELECT permission FROM rusp_group_permissions WHERE group_id = ? ORDER BY permission", [id.to_i]).each { |r| out << r["permission"].to_s }
      out
    end

    #: (Integer) -> Array[String]
    def self.group_members(id)
      Authorization.setup!
      out = [""]
      out.clear
      DB.execute("SELECT user_id FROM rusp_user_groups WHERE group_id = ? ORDER BY user_id", [id.to_i]).each { |r| out << r["user_id"].to_s }
      out
    end

    # Creates (id 0) or updates a group with exactly these permissions
    # (unknown codes are dropped) and members; answers its id, or 0 when
    # the name is empty or taken.
    #: (Integer, String, Array[String], Array[String]) -> Integer
    def self.save_group(id, name, codes, members)
      Authorization.setup!
      n = name.strip
      return 0 if n.empty? || n.length > 100
      other = Authorization.group_id(n)
      return 0 if other > 0 && other != id
      gid = id
      if gid <= 0
        DB.execute("INSERT INTO rusp_groups (name, created_at) VALUES (?, ?)", [n, Time.now.to_i])
        gid = Authorization.group_id(n)
      else
        return 0 if Authorization.group_name(gid).empty?
        DB.execute("UPDATE rusp_groups SET name = ? WHERE id = ?", [n, gid])
      end
      known = Authorization.permissions.map { |p| p[0].to_s }
      DB.execute("DELETE FROM rusp_group_permissions WHERE group_id = ?", [gid])
      codes.uniq.each do |c|
        DB.execute("INSERT INTO rusp_group_permissions (group_id, permission) VALUES (?, ?)", [gid, c]) if known.include?(c)
      end
      DB.execute("DELETE FROM rusp_user_groups WHERE group_id = ?", [gid])
      members.uniq.each do |m|
        DB.execute("INSERT INTO rusp_user_groups (user_id, group_id) VALUES (?, ?)", [m.to_i, gid]) if m.match?(/\A\d+\z/) && m.to_i > 0
      end
      gid
    end

    def self.delete_group(id)
      Authorization.setup!
      DB.execute("DELETE FROM rusp_group_permissions WHERE group_id = ?", [id.to_i])
      DB.execute("DELETE FROM rusp_user_groups WHERE group_id = ?", [id.to_i])
      DB.execute("DELETE FROM rusp_groups WHERE id = ?", [id.to_i])
      nil
    end
  end

  class Controller
    # allowed_to?(:update?, @post): the policy's answer (app/policies),
    # without raising, for showing or hiding a link; views too. Replacing
    # the policy layer: authorize, policy_scope, policy and this are plain
    # methods of Rusp::Controller, so a module that defines its own
    # (another authorization library, included in ApplicationController)
    # takes their place (docs/modules.md).
    def allowed_to?(query, record)
      policy(record).rusp_query(query.to_s) ? true : false
    end

    # has_permission?("posts.change"): the current user's permission (views too).
    def has_permission?(code)
      Rusp::Authorization.allowed?(current_user, code.to_s)
    end

    def current_user
      nil
    end
  end

  class Policy
    # permission?("posts.change"): the policy's user's permission.
    def permission?(code)
      Rusp::Authorization.allowed?(@user, code.to_s)
    end
  end
end
