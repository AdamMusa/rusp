class ApplicationController < Facet::Controller
  protect_from_forgery
  before_action :set_locale

  private

  # ?locale=fr for this request only (unknown locales are ignored)
  def set_locale
    self.locale = params[:locale] if params[:locale]
  end
end
