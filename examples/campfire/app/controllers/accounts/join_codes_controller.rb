class Accounts::JoinCodesController < ApplicationController
  before_action :deny_bots
  before_action :ensure_can_administer

  def create
    current_account.reset_join_code
    redirect_to "/account/edit"
  end
end
