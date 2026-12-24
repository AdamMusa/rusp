class Rooms::DirectsController < ApplicationController
  before_action :deny_bots
  before_action :set_room, only: [:edit, :destroy]

  def new
    @room = Room.new(type: Room::DIRECT)
    render "rooms/directs/new", layout: false
  end

  def create
    ids = params.values(:user_ids).map(&:to_i)
    ids << current_user.id.to_i
    ids = User.where(id: ids.uniq).pluck(:id).map(&:to_i)
    room = Room.direct_for(ids)
    if room.nil?
      room = Room.create_for(Room::DIRECT, nil, current_user, ids)
      Membership.where(room_id: room.id).to_a.each do |m|
        u = User.find_by(id: m.user_id)
        next if u.nil?
        Facet.broadcast(Facet::RailsCompat.gid_param("User", u.id.to_i) + ":rooms",
                        "<turbo-stream action=\"prepend\" target=\"direct_rooms\"><template>" + direct_room_link(m, room, u) + "</template></turbo-stream>")
      end
    end
    redirect_to "/rooms/" + room.id.to_s
  end

  def edit
    @page_title = "Edit settings for " + room_display_name(@room)
  end

  def destroy
    room_id = @room.id
    list_id = @room.dom("list")
    Room.transaction do
      Message.where(room_id: room_id).pluck(:id).each do |mid|
        Boost.where(message_id: mid).delete_all
        RichText.where(record_type: "Message", record_id: mid).delete_all
        Facet::DB.execute("DELETE FROM message_search_index WHERE rowid = ?", [mid])
      end
      Message.where(room_id: room_id).delete_all
      Membership.where(room_id: room_id).delete_all
      @room.destroy
    end
    Facet.broadcast("rooms", "<turbo-stream action=\"remove\" target=\"" + list_id + "\"></turbo-stream>")
    redirect_to "/"
  end

  private

  def set_room
    m = Membership.find_by(user_id: current_user.id, room_id: params[:id].to_i)
    r = m.nil? ? nil : Room.find_by(id: m.room_id)
    @room = (r.nil? || !r.direct?) ? nil : r
    redirect_to "/", alert: "Room not found or inaccessible" if @room.nil?
  end
end
