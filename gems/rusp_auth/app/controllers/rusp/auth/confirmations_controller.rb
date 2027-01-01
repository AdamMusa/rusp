# Email confirmation (gem rusp_auth): the link mailed at sign up, a page to
# ask for another, and `require_confirmed_email` to keep unconfirmed users
# out of a page.
class Rusp::Auth::ConfirmationsController < ApplicationController
  before_action :require_authentication, only: [:new, :create]
  rate_limit to: 5, within: 600, only: [:create]

  def new
    render "auth/confirmations/new"
  end

  def create
    if current_user.email_confirmed?
      redirect_to "/", notice: "Your email address is already confirmed."
    else
      send_email_confirmation(current_user)
      redirect_to Rusp::Auth.path("/confirmations/new"), notice: "We sent you a new confirmation link."
    end
  end

  def show
    user = User.find_by_email_confirmation_token(params[:token].to_s)
    if user.nil?
      redirect_to "/", alert: "That confirmation link is invalid or has expired."
    else
      user.confirm_email!
      redirect_to "/", notice: "Thanks! Your email address is confirmed."
    end
  end
end
