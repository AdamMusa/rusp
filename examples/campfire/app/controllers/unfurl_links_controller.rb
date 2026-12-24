# Link previews: Opengraph::Metadata.from_url fetches the page (public
# addresses only) and answers its og: title, description and image.
class UnfurlLinksController < ApplicationController
  before_action :deny_bots

  def create
    og = Unfurl.fetch(params[:url].to_s)
    if og.nil?
      head :no_content
    else
      render json: og
    end
  end
end
