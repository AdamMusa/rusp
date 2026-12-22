class RegistrationsController < ApplicationController
  rate_limit to: 100, within: 180, only: [:create]

  def new
    @user = User.new
  end

  def create
    @user = User.new(params.require(:user).permit(:email, :password, :password_confirmation))
    if @user.save
      start_new_session_for(@user)
      redirect_to "/", notice: "Welcome! You have signed up."
    else
      render :new, status: :unprocessable_entity
    end
  end
end
