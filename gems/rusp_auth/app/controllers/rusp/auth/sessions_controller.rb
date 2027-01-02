# Sign in and out (gem rusp_auth). `rusp generate auth:controllers sessions`
# writes app/controllers/sessions_controller.rb, a subclass to change it:
#
#   class SessionsController < Rusp::Auth::SessionsController
#     def create
#       super
#     end
#   end
class Rusp::Auth::SessionsController < ApplicationController
  rate_limit to: 10, within: 180, only: [:create]

  def new
    render "auth/sessions/new"
  end

  def create
    user = User.find_by(email: params[:email].to_s.strip.downcase)
    if user ? user.authenticate(params[:password].to_s) : Rusp::BCrypt.dummy_verify(params[:password].to_s)
      remember = params[:remember_me].to_s == "1"
      if two_factor_challenge_for?(user)
        start_two_factor_challenge(user, remember)
        redirect_to Rusp::Auth.path("/two_factor/challenge")
      else
        start_new_session_for(user, remember: remember)
        redirect_to after_sign_in_path_for(user), notice: "Signed in."
      end
    else
      @error = "Try another email address or password."
      render "auth/sessions/new", status: :unprocessable_entity
    end
  end

  def destroy
    terminate_session
    redirect_to after_sign_out_path_for(:user), notice: "Signed out.", status: :see_other
  end
end
