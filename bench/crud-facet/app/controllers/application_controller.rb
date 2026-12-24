class ApplicationController < Facet::Controller
  skip_forgery_protection # a JSON API benchmark
end
