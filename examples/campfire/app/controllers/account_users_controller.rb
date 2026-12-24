# Accounts::UsersController (a top-level name: Spinel conflates class methods of
# same-named classes in different namespaces, UsersController here)
class AccountUsersController < ApplicationController
  before_action :deny_bots
  before_action :ensure_can_administer, only: [:update, :destroy]

  def index
    redirect_to "/account/edit"
  end

  def update
    u = User.find_by(id: params[:id].to_i, status: User.statuses["active"])
    return head(:not_found) if u.nil?
    role = params.require(:user)[:role].to_s
    role = "member" unless role == "administrator"
    u.update_columns(role: User.roles[role], updated_at: Clock.now_db)
    redirect_to "/account/edit"
  end

  def destroy
    u = User.find_by(id: params[:id].to_i, status: User.statuses["active"])
    return head(:not_found) if u.nil?
    u.deactivate
    redirect_to "/account/edit"
  end
end
