class PasswordsController < ApplicationController
  rate_limit to: 10, within: 180, only: [:create, :update]

  def new
  end

  def create
    user = User.find_by(email: params[:email].to_s.strip.downcase)
    if user
      url = "http://#{request.host}/passwords/#{user.password_reset_token}/edit"
      PasswordsMailer.new.reset(user, url).deliver_later
    end
    redirect_to "/sign_in", notice: "Password reset instructions sent (if a user with that email address exists)."
  end

  def edit
    @token = params[:token].to_s
    if User.find_by_password_reset_token(@token).nil?
      redirect_to "/passwords/new", alert: "Password reset link is invalid or has expired."
    end
  end

  def update
    @token = params[:token].to_s
    user = User.find_by_password_reset_token(@token)
    if user.nil?
      redirect_to "/passwords/new", alert: "Password reset link is invalid or has expired."
      return
    end
    user.password = params[:password].to_s
    user.write_attribute("password_confirmation", params[:password_confirmation].to_s)
    if user.save
      user.sessions.destroy_all # signed out everywhere
      redirect_to "/sign_in", notice: "Password has been reset.", status: :see_other
    else
      @error = user.errors.full_messages.join(", ")
      render :edit, status: :unprocessable_entity
    end
  end
end
