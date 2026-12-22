class ApplicationController < Facet::Controller
  skip_forgery_protection # API clients authenticate with tokens
end
