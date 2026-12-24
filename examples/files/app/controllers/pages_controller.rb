class PagesController < ApplicationController
  skip_forgery_protection

  def home
  end

  # What the request says about itself.
  def info
    render json: {
      ip: request.ip, format: request.format.to_s, host: request.host_name,
      subdomain: request.subdomain, subdomains: request.subdomains, domain: request.domain,
      ssl: request.ssl?, url: request.url
    }
  end

  # Open-redirect protection: other hosts need allow_other_host: true.
  def go
    redirect_to params[:to].to_s, allow_other_host: params[:trust] == "1"
  end

  # Conditional GET plus explicit cache headers.
  def cached
    expires_in 60, public: true
    if stale?(etag: "cached-v1", last_modified: "2026-01-01 00:00:00")
      render plain: "fresh content\n"
    end
  end

  def show_cookies
    render json: { signed: cookies.signed[:sig], encrypted: cookies.encrypted[:enc], plain: cookies[:plain] }
  end

  def set_cookies
    cookies.signed[:sig] = params[:value].to_s
    cookies.encrypted.set(:enc, params[:value].to_s, expires_in: 3600)
    cookies[:plain] = params[:value].to_s
    head :no_content
  end

  # Facet::HTTP, for the test suite: only to local servers.
  def fetch
    url = params[:url].to_s
    return head(:forbidden) unless url.start_with?("http://127.0.0.1:")
    Facet::HTTP.public_only = params[:public_only] == "1"
    res = begin
      Facet::HTTP.get(url, timeout: (params[:timeout] || "5").to_f)
    ensure
      Facet::HTTP.public_only = false
    end
    render json: { status: res.status, body: res.body, type: res.content_type, url: res.url }
  rescue Facet::HTTP::TimeoutError => e
    render json: { error: "timeout", message: e.message }, status: :gateway_timeout
  rescue Facet::HTTP::Error => e
    render json: { error: "failed", message: e.message }, status: :bad_gateway
  end

  def stats
    render json: { users: User.count }
  end
end
