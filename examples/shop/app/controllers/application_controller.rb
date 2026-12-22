class ApplicationController < Facet::Controller
  include Authentication
  protect_from_forgery
end
