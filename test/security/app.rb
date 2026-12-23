# The app test/security_feature_test.rb attacks: one endpoint per class of
# attack the framework must stop (it is not an example of good code: most
# actions pass request data straight to the API under test).
#   bin/facet build test/security/app.rb -o build/security
require_relative "../../lib/facet"

class ApplicationController < Facet::Controller
end

class SecController < ApplicationController
  skip_forgery_protection

  def ping
    render plain: "pong"
  end

  # The session: forged or foreign cookies must not be accepted.
  def whoami
    render plain: "user=#{session[:user_id]}"
  end

  def login
    session[:user_id] = params[:id].to_s
    render plain: "ok"
  end
end

Facet.routes do
  get "/ping", to: "sec#ping"
  get "/whoami", to: "sec#whoami"
  get "/login", to: "sec#login"
end

Facet.run
