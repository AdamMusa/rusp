# Sign up (gem rusp_auth). `rusp generate auth:controllers registrations`
# writes a subclass; permitted_sign_up_params is the place for more fields.
class Rusp::Auth::RegistrationsController < ApplicationController
  rate_limit to: 10, within: 180, only: [:create]

  def new
    @user = User.new
    render "auth/registrations/new"
  end

  def create
    @user = User.new(permitted_sign_up_params)
    if @user.save
      send_email_confirmation(@user)
      start_new_session_for(@user)
      notice = Rusp::Auth.on?("confirmations") ? "Welcome! We sent you a link to confirm your email address." : "Welcome!"
      redirect_to after_sign_up_path_for(@user), notice: notice
    else
      render "auth/registrations/new", status: :unprocessable_entity
    end
  end

  def permitted_sign_up_params
    params.require(:user).permit(:email, :password, :password_confirmation)
  end
end
