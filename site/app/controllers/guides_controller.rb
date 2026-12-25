class GuidesController < ApplicationController
  def index
    @section = "guides"
    @page_title = "Guides · Rusp"
    @description = "The Rusp guides: getting started, the basics, real time, data, security, operations and reference."
  end

  def show
    guide = Guides.find(params[:slug].to_s)
    if guide.nil?
      @page_title = "Page not found · Rusp"
      render "pages/not_found", status: 404
      return
    end
    @guide = guide
    @section = "guides"
    @body_class = "page guide-page"
    @page_title = guide.title + " · Rusp guides"
    @description = guide.summary
  end
end
