class PwaController < ApplicationController
  skip_before_action :require_authentication
  skip_forgery_protection

  def manifest
    render "pwa/manifest", layout: false, content_type: "application/json"
  end

  def service_worker
    render "pwa/service_worker", layout: false, content_type: "text/javascript"
  end
end
