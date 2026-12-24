class PagesController < ApplicationController
  def home
  end

  def helpers
    @t0 = Time.utc(2026, 12, 22, 10, 5, 0)
    @products = Product.order(:name).limit(3).to_a
    @product = @products.first
    @page = Facet::PageInfo.new(current_page: (params[:page] || 3).to_i, total_pages: 9)
    @stamp = (params[:stamp] || "a").to_s
    @rendered_at = (Time.now.to_f * 1000).to_i.to_s
  end

  def i18n
    @t0 = Time.utc(2026, 12, 22, 10, 5, 0)
  end

  def live
  end

  def importmap
  end

  # Pushes to every CounterLive (any worker) through handle_info.
  def bump
    Facet::Live.broadcast("counter", { "by" => (params[:by] || "100").to_s })
    head :no_content
  end

  def mail
    UserMailer.welcome(params[:name].to_s, params[:email].to_s).deliver_now
    redirect_to "/", notice: t("mail.sent")
  end
end
