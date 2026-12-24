class Users::ProfilesController < ApplicationController
  before_action :deny_bots

  def show
    @user = current_user
    ms = Membership.where(user_id: current_user.id).to_a
    rooms = {}
    Room.where(id: ms.map(&:room_id)).to_a.each { |r| rooms[r.id.to_i] = r }
    @rooms = rooms
    ms = ms.select { |m| !rooms[m.room_id.to_i].nil? }.sort_by { |m| rooms[m.room_id.to_i].name.to_s.downcase }
    @direct_memberships = ms.select { |m| rooms[m.room_id.to_i].direct? }
    @shared_memberships = ms.select { |m| !rooms[m.room_id.to_i].direct? }
    @page_title = @user.name.to_s
  end

  def update
    u = current_user
    p = params.require(:user)
    now = Clock.now_db
    u.name = p[:name].to_s if p.key?(:name) && !p[:name].to_s.strip.empty?
    u.email_address = p[:email_address].to_s.strip.downcase if p.key?(:email_address) && !p[:email_address].to_s.strip.empty?
    u.bio = p[:bio].to_s if p.key?(:bio)
    u.password = p[:password].to_s if p.key?(:password) && !p[:password].to_s.empty?
    u.updated_at = now
    u.save
    f = p.file(:avatar)
    AvatarUploads.attach(u, f) unless f.nil?
    redirect_to "/users/me/profile", notice: f.nil? ? "✓" : "It may take up to 30 minutes to change everywhere."
  end
end
