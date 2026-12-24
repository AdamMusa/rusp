class Accounts::CustomStylesController < ApplicationController
  before_action :deny_bots
  before_action :ensure_can_administer

  def edit
    @account = current_account
    @page_title = "Custom styles"
  end

  def update
    a = current_account
    a.update_columns(custom_styles: params.require(:account)[:custom_styles].to_s, updated_at: Clock.now_db)
    redirect_to "/account/custom_styles/edit", notice: "✓"
  end
end
