class ApplicationController < Facet::Controller
  # Browsers that send Sec-Fetch-Site are checked by it; others need the token.
  protect_from_forgery using: :header_or_legacy_token

  def current_user
    @current_user ||= session[:user_id] ? User.find_by(id: session[:user_id].to_i) : nil
  end
end
