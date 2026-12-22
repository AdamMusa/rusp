# CSRF protection from the browser's Sec-Fetch-Site header alone: no
# tokens in forms (Rails 8 / Campfire style).
class HeaderOnlyController < ApplicationController
  protect_from_forgery using: :header_only

  def create
    render plain: "accepted\n"
  end
end
