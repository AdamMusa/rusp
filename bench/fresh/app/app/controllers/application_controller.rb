class ApplicationController < ActionController::Base
  # Forgery protection from the browser's Sec-Fetch-Site header (no tokens in forms).
  protect_from_forgery using: :header_only
end
