# Password reset by a mailed link (gem rusp_auth).
class Rusp::Auth::PasswordsController < ApplicationController
  rate_limit to: 10, within: 180, only: [:create, :update]

  def new
    render "auth/passwords/new"
  end

  def create
    user = User.find_by(email: params[:email].to_s.strip.downcase)
    if user
      AuthenticationMailer.new.password_reset(user, auth_url(Rusp::Auth.path("/passwords/#{user.password_reset_token}/edit"))).deliver_later
    end
    redirect_to Rusp::Auth.path("/sign_in"), notice: "Password reset instructions sent (if a user with that email address exists)."
  end

  def edit
    @token = params[:token].to_s
    if User.find_by_password_reset_token(@token).nil?
      redirect_to Rusp::Auth.path("/passwords/new"), alert: "Password reset link is invalid or has expired."
    else
      render "auth/passwords/edit"
    end
  end

  def update
    @token = params[:token].to_s
    user = User.find_by_password_reset_token(@token)
    if user.nil?
      redirect_to Rusp::Auth.path("/passwords/new"), alert: "Password reset link is invalid or has expired."
      return
    end
    before = user.password_digest.to_s
    user.password = params[:password].to_s
    user.write_attribute("password_confirmation", params[:password_confirmation].to_s)
    if !user.valid?
      @error = user.errors.full_messages.join(", ")
      render "auth/passwords/edit", status: :unprocessable_entity
    elsif !user.reset_password_digest!(before)
      # a concurrent request used this link first
      redirect_to Rusp::Auth.path("/passwords/new"), alert: "Password reset link is invalid or has expired."
    else
      user.confirm_email! # the link proved the address
      user.sessions.destroy_all # signed out everywhere
      if Rusp::Auth::CONFIG.sign_in_after_reset == true
        start_new_session_for(user)
        redirect_to after_sign_in_path_for(user), notice: "Password has been reset.", status: :see_other
      else
        redirect_to Rusp::Auth.path("/sign_in"), notice: "Password has been reset.", status: :see_other
      end
    end
  end
end
