class Rooms::ClosedsController < ApplicationController
  before_action :deny_bots
  before_action :set_room, only: [:show, :edit, :update]
  before_action :ensure_permission_to_create_rooms, only: [:new, :create]

  def show
    redirect_to "/rooms/" + @room.id.to_s
  end

  def new
    @room = Room.new(type: Room::CLOSED, name: "New room")
    @selected_users = []
    @unselected_users = User.where(status: User.statuses["active"]).ordered.to_a
    @page_title = "New chat room"
  end

  def create
    name = params.require(:room)[:name].to_s
    ids = grantee_ids
    ids << current_user.id.to_i unless ids.include?(current_user.id.to_i)
    room = Room.create_for(Room::CLOSED, name, current_user, ids)
    html = shared_room_link(room, false)
    room.user_ids.each do |uid|
      Facet.broadcast(Facet::RailsCompat.gid_param("User", uid.to_i) + ":rooms", "<turbo-stream action=\"prepend\" target=\"shared_rooms\"><template>" + html + "</template></turbo-stream>")
    end
    redirect_to "/rooms/" + room.id.to_s
  end

  def edit
    selected = @room.user_ids.map(&:to_i)
    all = User.where(status: User.statuses["active"]).ordered.to_a
    @selected_users = all.select { |u| selected.include?(u.id.to_i) }
    @unselected_users = all.reject { |u| selected.include?(u.id.to_i) }
    @room.type = Room::CLOSED
    @page_title = "Edit settings for " + @room.name.to_s
  end

  def update
    unless current_user.can_administer?(@room)
      head :forbidden
      return
    end
    name = params.require(:room)[:name].to_s
    ids = grantee_ids
    Room.transaction do
      @room.update_columns(name: name.strip.empty? ? @room.name : name, type: Room::CLOSED, updated_at: Clock.now_db)
      have = @room.user_ids.map(&:to_i)
      @room.grant_to(ids.reject { |i| have.include?(i) })
      @room.revoke_from(have.reject { |i| ids.include?(i) })
    end
    html = shared_room_link(@room, false)
    @room.user_ids.each do |uid|
      Facet.broadcast(Facet::RailsCompat.gid_param("User", uid.to_i) + ":rooms", "<turbo-stream action=\"replace\" target=\"" + @room.dom("list") + "\"><template>" + html + "</template></turbo-stream>")
    end
    redirect_to "/rooms/" + @room.id.to_s
  end

  private

  def grantee_ids
    params.values(:user_ids).map(&:to_i).uniq
  end

  def set_room
    m = Membership.find_by(user_id: current_user.id, room_id: params[:id].to_i)
    r = m.nil? ? nil : Room.find_by(id: m.room_id)
    @room = (r.nil? || r.direct?) ? nil : r
    redirect_to "/", alert: "Room not found or inaccessible" if @room.nil?
  end

  def ensure_permission_to_create_rooms
    head :forbidden unless can_create_rooms?
  end
end
