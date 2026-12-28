class ApplicationController < Rusp::Controller
  protect_from_forgery

  inertia_share appName: "Notes"

  inertia_share do
    { user: session[:user].to_s }
  end
end
