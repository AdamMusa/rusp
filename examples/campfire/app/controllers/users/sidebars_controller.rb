class Users::SidebarsController < ApplicationController
  before_action :deny_bots
  DIRECT_PLACEHOLDERS = 20

  def show
    return if cache_page("sidebar:" + current_user.id.to_s)
    uid = current_user.id
    all = Membership.where(user_id: uid).where.not(involvement: "invisible").to_a
    rooms = {}
    Room.where(id: all.map(&:room_id)).to_a.each { |r| rooms[r.id.to_i] = r }
    @rooms = rooms
    directs = all.select { |m| r = rooms[m.room_id.to_i]; !r.nil? && r.direct? }
    @direct_memberships = directs.sort_by { |m| rooms[m.room_id.to_i].updated_at.to_s }.reverse
    others = all.select { |m| r = rooms[m.room_id.to_i]; !r.nil? && !r.direct? }
    @other_memberships = others.sort_by { |m| rooms[m.room_id.to_i].name.to_s.downcase }
    direct_room_ids = Room.where(type: Room::DIRECT, id: Membership.where(user_id: uid).pluck(:room_id)).pluck(:id)
    exclude = Membership.where(room_id: direct_room_ids).pluck(:user_id).map(&:to_i).uniq
    exclude << uid.to_i unless exclude.include?(uid.to_i)
    limit = DIRECT_PLACEHOLDERS - exclude.size
    limit = 0 if limit < 0
    @direct_placeholder_users = limit == 0 ? [] : User.where(status: User.statuses["active"]).where.not(id: exclude).order(:created_at).limit(limit).to_a
    render "users/sidebars/show"
  end
end
