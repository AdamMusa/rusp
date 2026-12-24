# QrCodeController: /qr_code/<url, URL-safe base64> as SVG.
class QrCodesController < ApplicationController
  skip_before_action :require_authentication

  def show
    raw = Facet::RailsCompat.decode(params[:id].to_s)
    return head(:not_found) if raw.nil?
    headers["Cache-Control"] = "max-age=31536000, public"
    render body: Facet::QRCode.svg(raw.force_encoding(Encoding::UTF_8), size: 300, dark: "#000", light: "#fff"), content_type: "image/svg+xml"
  end
end
