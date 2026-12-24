class Users::BansController < ApplicationController
  before_action :deny_bots
  before_action :ensure_can_administer

  def create
    u = User.find_by(id: params[:user_id].to_i)
    return head(:not_found) if u.nil?
    u.ban!
    redirect_to "/users/" + u.id.to_s
  end

  def destroy
    u = User.find_by(id: params[:user_id].to_i)
    return head(:not_found) if u.nil?
    u.unban!
    redirect_to "/users/" + u.id.to_s
  end
end
