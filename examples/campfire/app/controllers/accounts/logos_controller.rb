class Accounts::LogosController < ApplicationController
  skip_before_action :require_authentication, only: [:show]
  before_action :ensure_can_administer, only: [:destroy]

  def show
    a = current_account
    headers["Cache-Control"] = "max-age=300, public, stale-while-revalidate=604800"
    att = a.nil? ? nil : a.logo_attachment
    blob = att.nil? ? nil : att.blob
    if blob
      v = blob.variant_blob
      file = v.nil? ? blob : v
      if File.exist?(file.path)
        render body: File.binread(file.path), content_type: v.nil? ? file.content_type.to_s : "image/png"
        return
      end
    end
    redirect_to asset_url(params[:size].to_s == "small" ? "logos/app-icon-192.png" : "logos/app-icon.png")
  end

  def destroy
    ActiveStorageAttachment.where(record_type: "Account", record_id: current_account.id, name: "logo").delete_all
    current_account.update_columns(updated_at: Clock.now_db)
    redirect_to "/account/edit"
  end
end
