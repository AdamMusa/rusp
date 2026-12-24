class SessionsController < ApplicationController
  rate_limit to: 10, within: 180, only: [:create]

  def new
  end

  def create
    user = User.find_by(email: params[:email].to_s.strip.downcase)
    if user ? user.authenticate(params[:password].to_s) : Facet::BCrypt.dummy_verify(params[:password].to_s)
      start_new_session_for(user)
      redirect_to after_authentication_url, notice: "Signed in."
    else
      @error = "Try another email address or password."
      render :new, status: :unprocessable_entity
    end
  end

  def destroy
    terminate_session
    redirect_to "/sign_in", notice: "Signed out.", status: :see_other
  end
end
