class AccountsController < ApplicationController
  before_action :deny_bots
  before_action :ensure_can_administer, only: [:update]

  def edit
    @account = current_account
    users = User.where(status: current_user.can_administer? ? [0, 2] : [0]).where.not(role: User.roles["bot"]).ordered.to_a
    @administrators = users.select { |u| u.administrator? }
    @members = users.reject { |u| u.administrator? }
    @page_title = "Account settings"
  end

  def update
    a = current_account
    p = params.require(:account)
    a.name = p[:name].to_s if p.key?(:name) && !p[:name].to_s.strip.empty?
    s = p[:settings]
    unless s.nil?
      v = params.require(:account).require(:settings)[:restrict_room_creation_to_administrators].to_s
      a.restrict_room_creation_to_administrators = v == "true"
    end
    a.updated_at = Clock.now_db
    a.save
    f = p.file(:logo)
    unless f.nil?
      blob = AvatarUploads.store(f)
      ActiveStorageAttachment.attach("Account", a.id, "logo", blob) unless blob.nil?
    end
    redirect_to "/account/edit", notice: "✓"
  end
end
