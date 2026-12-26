class PagesController < ApplicationController
  def home
    @page_title = "Rusp: a Ruby full-stack web framework built on top of Spinel"
    @description = "Rusp is a Ruby full-stack web framework built on top of Spinel. Your app and the framework compile to one native binary."
  end

  # Every path no route or file answers (the catch-all route).
  def not_found
    @page_title = "Page not found · Rusp"
    render :not_found, status: 404
  end
end
