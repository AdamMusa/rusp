class SessionsController < ApplicationController
  def new
  end

  def create
    user = User.find_by(email: params[:email].to_s)
    if user ? user.authenticate(params[:password].to_s) : Facet::BCrypt.dummy_verify(params[:password].to_s)
      reset_session
      session[:user_id] = user.id.to_s
      redirect_to "/me", notice: "Signed in."
    else
      @error = "Wrong email or password."
      render :new, status: :unprocessable_entity
    end
  end

  def show
    u = current_user
    render json: { user: u ? u.name : nil, digest_prefix: u ? u.password_digest.to_s[0, 7] : nil }
  end

  def destroy
    reset_session
    redirect_to "/", status: :see_other
  end
end
