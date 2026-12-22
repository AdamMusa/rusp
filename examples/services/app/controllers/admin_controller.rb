class AdminController < ApplicationController
  before_action :require_authentication

  def index
    authorize_gate :admin
    render json: { "users" => User.count, "posts" => Post.count }
  end
end
