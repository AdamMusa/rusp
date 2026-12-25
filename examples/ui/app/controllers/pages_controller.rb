class PagesController < ApplicationController
  def home
  end

  def helpers
    @t0 = Time.utc(2026, 12, 22, 10, 5, 0)
    @products = Product.order(:name).limit(3).to_a
    @product = @products.first
    @page = Rusp::PageInfo.new(current_page: (params[:page] || 3).to_i, total_pages: 9)
    @stamp = (params[:stamp] || "a").to_s
    @rendered_at = (Time.now.to_f * 1000).to_i.to_s
  end

  # The memory store, driven by the tests: op = write | read | fetch | delete | clear | sleep.
  def memo
    k = params[:k].to_s
    ver = params[:version].to_s
    vopt = ver.empty? ? nil : ver
    out = nil
    case params[:op].to_s
    when "write" then Rusp.cache.write(k, params[:v].to_s, version: vopt)
    when "read" then out = Rusp.cache.read(k, version: vopt)
    when "fetch" then out = Rusp.cache.fetch(k, version: vopt) { params[:v].to_s }
    when "delete" then Rusp.cache.delete(k)
    when "clear" then Rusp.cache.clear
    when "sleep" then sleep(params[:secs].to_f) # holds this worker (the test reaches the other one)
    end
    render json: { "value" => out, "pid" => Rusp::Native.rusp_getpid, "shared" => Rusp.cache.shared? }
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
    Rusp::Live.broadcast("counter", { "by" => (params[:by] || "100").to_s })
    head :no_content
  end

  def mail
    UserMailer.welcome(params[:name].to_s, params[:email].to_s).deliver_now
    redirect_to "/", notice: t("mail.sent")
  end
end
