# GET /users/<avatar token>/avatar: the processed square WebP variant (or the
# upload), a bot's default picture, or the initials on a colour as SVG.
class Users::AvatarsController < ApplicationController
  skip_before_action :require_authentication, only: [:show]

  COLORS = %w[#AF2E1B #CC6324 #3B4B59 #BFA07A #ED8008 #ED3F1C #BF1B1B #736B1E #D07B53
              #736356 #AD1D1D #BF7C2A #C09C6F #698F9C #7C956B #5D618F #3B3633 #67695E]

  def show
    user = User.from_avatar_token(params[:user_id].to_s)
    if user.nil?
      head :not_found
      return
    end
    return if cache_page("avatar:" + user.id.to_s)
    headers["Cache-Control"] = "max-age=1800, public, stale-while-revalidate=604800"
    att = user.avatar_attachment
    blob = att.nil? ? nil : att.blob
    if blob
      v = blob.variant_blob
      file = v.nil? ? blob : v
      ctype = v.nil? ? file.content_type.to_s : "image/webp"
      # (the upload as is only when it is a raster image: its type is the
      # uploader's, and this URL needs no login and is cached publicly -- an
      # HTML or SVG "avatar" would run script on this origin)
      if File.exist?(file.path) && ctype.start_with?("image/") && Facet.inline_safe_type?(ctype)
        render body: File.binread(file.path), content_type: ctype
        return
      end
    end
    if user.bot?
      redirect_to asset_url("default-bot-avatar.svg")
    else
      render body: initials_svg(user), content_type: "image/svg+xml"
    end
  end

  def destroy
    ActiveStorageAttachment.where(record_type: "User", record_id: current_user.id, name: "avatar").delete_all
    current_user.update_columns(updated_at: Clock.now_db)
    redirect_to "/users/me/profile"
  end

  private

  def initials_svg(user)
    color = COLORS[Facet::Gzip.crc32(user.id.to_s) % COLORS.size]
    initials = user.initials
    adjust = initials.length >= 3 ? "textLength=\"85%\" lengthAdjust=\"spacingAndGlyphs\"" : ""
    "<svg version=\"1.1\" xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"\n  viewBox=\"0 0 512 512\" class=\"avatar\" aria-hidden=\"true\">\n" \
      "  <defs>\n    <clipPath id=\"porthole\">\n      <circle cx=\"50%\" cy=\"50%\" r=\"50%\" />\n    </clipPath>\n  </defs>\n\n  <g>\n" \
      "    <rect width=\"100%\" height=\"100%\" rx=\"50\" fill=\"" + color.to_s + "\" />\n\n    <text x=\"50%\" y=\"50%\" fill=\"#FFFFFF\"\n      text-anchor=\"middle\" dy=\"0.35em\"\n      " +
      adjust + "\n      font-family=\"-apple-system, BlinkMacSystemFont, Segoe UI, Roboto, Helvetica, Arial, sans-serif\"\n      font-size=\"230\"\n      font-weight=\"800\"\n      letter-spacing=\"-5\">\n      " +
      Facet.escape_html(initials) + "\n    </text>\n  </g>\n</svg>\n"
  end
end
