class ApplicationController < Rusp::Controller
  include Authentication
  protect_from_forgery
end
