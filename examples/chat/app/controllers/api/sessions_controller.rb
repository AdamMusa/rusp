module Api
end

class Api::SessionsController < ApplicationController
  before_action :authenticate_token!, only: [:show, :destroy]
  rate_limit to: 10, within: 60, only: [:create]

  # POST /api/login {"email": "...", "password": "..."} -> {"token": "..."}
  def create
    user = User.find_by(email: params[:email].to_s)
    if user ? user.authenticate(params[:password].to_s) : Facet::BCrypt.dummy_verify(params[:password].to_s)
      render json: user.create_token("login").as_json, status: :created
    else
      render json: { error: "Invalid email or password" }, status: :unauthorized
    end
  end

  def show
    render json: token_owner.as_json
  end

  def destroy
    current_token.destroy
    head :no_content
  end
end
