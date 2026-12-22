class AdminController < ApplicationController
  http_basic_authenticate_with name: "admin", password: ENV["ADMIN_PASSWORD"] || "secret"

  def index
    render plain: "admin area: #{User.count} users\n"
  end
end
