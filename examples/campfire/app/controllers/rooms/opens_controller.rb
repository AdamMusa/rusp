class Rooms::OpensController < ApplicationController
  before_action :deny_bots
  before_action :set_room, only: [:show, :edit, :update]
  before_action :ensure_permission_to_create_rooms, only: [:new, :create]

  def show
    redirect_to "/rooms/" + @room.id.to_s
  end

  def new
    @room = Room.new(type: Room::OPEN, name: "New room")
    @users = User.where(status: User.statuses["active"]).ordered.to_a
    @page_title = "New chat room"
  end

  def create
    name = params.require(:room)[:name].to_s
    room = Room.create_for(Room::OPEN, name, current_user, [current_user.id])
    # Rooms::Open grants itself to every active user once it is saved as open
    now = Clock.now_db
    User.where(status: User.statuses["active"]).pluck(:id).each { |uid| Membership.grant(room.id, uid, "mentions", now) }
    Facet.broadcast("rooms", "<turbo-stream action=\"prepend\" target=\"shared_rooms\"><template>" + shared_room_link(room, false) + "</template></turbo-stream>")
    redirect_to "/rooms/" + room.id.to_s
  end

  def edit
    @users = User.where(status: User.statuses["active"]).ordered.to_a
    @room.type = Room::OPEN
    @page_title = "Edit settings for " + @room.name.to_s
  end

  def update
    unless current_user.can_administer?(@room)
      head :forbidden
      return
    end
    was_open = @room.open?
    name = params.require(:room)[:name].to_s
    @room.update_columns(name: name.strip.empty? ? @room.name : name, type: Room::OPEN, updated_at: Clock.now_db)
    unless was_open
      now = Clock.now_db
      User.where(status: User.statuses["active"]).pluck(:id).each { |uid| Membership.grant(@room.id, uid, "mentions", now) }
    end
    Facet.broadcast("rooms", "<turbo-stream action=\"replace\" target=\"" + @room.dom("list") + "\"><template>" + shared_room_link(@room, false) + "</template></turbo-stream>")
    redirect_to "/rooms/" + @room.id.to_s
  end

  private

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
