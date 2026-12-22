module Api
end

class Api::UsersController < ApplicationController
  rate_limit to: 60, within: 60

  # POST /api/users {"email": ..., "name": ..., "password": ...} -> token
  def create
    user = User.new(email: params[:email], name: params[:name], password: params[:password])
    if params[:password].to_s.length < 8
      render json: { errors: { "password" => ["is too short (minimum is 8 characters)"] } }, status: :unprocessable_entity
    elsif user.save
      render json: user.create_token("signup").as_json, status: :created
    else
      render json: { errors: user.errors.to_h }, status: :unprocessable_entity
    end
  end
end
