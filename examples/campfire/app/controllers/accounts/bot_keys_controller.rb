class Accounts::BotKeysController < ApplicationController
  before_action :deny_bots
  before_action :ensure_can_administer

  def update
    b = User.find_by(id: params[:bot_id].to_i, role: User.roles["bot"], status: User.statuses["active"])
    return head(:not_found) if b.nil?
    b.update_columns(bot_token: User.generate_bot_token, updated_at: Clock.now_db)
    redirect_to "/account/bots"
  end
end
