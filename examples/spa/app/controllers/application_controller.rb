class ApplicationController < Facet::Controller
  protect_from_forgery

  # Props every Inertia page gets.
  inertia_share appName: "Facet + React"

  # Shared props computed per request (the block runs in the controller).
  inertia_share do
    { auth: { user: current_user } }
  end

  def current_user
    name = session[:user].to_s
    name.empty? ? nil : { name: name }
  end

  def require_login
    redirect_to "/login" if session[:user].to_s.empty?
  end
end
