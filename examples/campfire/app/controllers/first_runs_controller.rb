class FirstRunsController < ApplicationController
  skip_before_action :require_authentication
  before_action :prevent_repeats

  FIRST_ROOM_NAME = "All Talk"

  def show
    @page_title = "Set up Campfire"
    @body_class = "signup"
  end

  def create
    p = params.require(:user)
    user = nil
    Account.transaction do
      now = Clock.now_db
      Account.create!(name: "Campfire", created_at: now, updated_at: now)
      user = User.create!(name: p[:name].to_s, email_address: p[:email_address].to_s.strip.downcase, password: p[:password].to_s,
                          role: User.roles["administrator"], created_at: now, updated_at: now)
      room = Room.create!(type: Room::OPEN, name: FIRST_ROOM_NAME, creator_id: user.id, created_at: now, updated_at: now)
      room.grant_to([user.id], now)
    end
    attach_avatar(user, p) unless user.nil?
    start_new_session_for(user)
    redirect_to "/"
  rescue Facet::RecordNotUnique
    redirect_to "/"
  end

  private

  def prevent_repeats
    redirect_to "/" if Account.exists?
  end

  def attach_avatar(user, p)
    f = p.file(:avatar)
    AvatarUploads.attach(user, f) unless f.nil?
  end
end
