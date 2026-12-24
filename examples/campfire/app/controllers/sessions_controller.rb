class SessionsController < ApplicationController
  skip_before_action :require_authentication, only: [:new, :create]
  rate_limit to: 10, within: 180, only: [:create]

  def new
    if !User.exists?
      redirect_to "/first_run"
      return
    end
    @page_title = "Sign in"
  end

  def create
    user = User.find_by(email_address: params[:email_address].to_s.strip.downcase, status: User.statuses["active"])
    if !user.nil? && user.authenticate(params[:password].to_s)
      start_new_session_for(user)
      redirect_to post_authenticating_url
    else
      Facet::BCrypt.dummy_verify(params[:password].to_s) if user.nil?
      flash.now[:alert] = "Too many requests or unauthorized."
      @page_title = "Sign in"
      render :new, status: :unauthorized
    end
  end

  def destroy
    endpoint = params[:push_subscription_endpoint].to_s
    PushSubscription.where(endpoint: endpoint, user_id: current_user.id).delete_all unless endpoint.empty?
    terminate_current_session
    redirect_to "/"
  end
end
