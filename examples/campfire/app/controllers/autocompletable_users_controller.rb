# Autocompletable::UsersController (see AccountUsersController on the name)
class AutocompletableUsersController < ApplicationController
  before_action :deny_bots

  def index
    q = params[:filter].to_s
    q = params[:query].to_s if q.empty?
    rel = User.where(status: User.statuses["active"])
    room_id = params[:room_id].to_s
    unless room_id.empty?
      return head(:not_found) if Membership.find_by(user_id: current_user.id, room_id: room_id.to_i).nil?
      rel = rel.where(id: Membership.where(room_id: room_id.to_i).pluck(:user_id))
    end
    rel = rel.where("name LIKE ?", "%" + q + "%") unless q.empty?
    @users = rel.ordered.limit(20).to_a
    if request["accept"].to_s.include?("application/json")
      render json: @users.map { |u| { "name" => Facet.escape_html(u.name.to_s), "value" => u.id.to_i, "avatar_url" => request.base_url.to_s + u.avatar_path, "sgid" => u.attachable_sgid } }
    else
      render "autocompletable_users/index", layout: false
    end
  end
end
