class RoomsController < ApplicationController
  before_action :deny_bots
  before_action :set_room, only: [:show, :destroy]
  before_action :remember_last_room_visited, only: [:show]

  def index
    ids = Membership.where(user_id: current_user.id).order(:id).pluck(:room_id)
    if ids.empty?
      redirect_to "/"
    else
      redirect_to "/rooms/" + ids.last.to_s
    end
  end

  # The room page: authentication and membership are checked on every
  # request; the page itself comes from the page cache while nothing changed.
  def show
    at = params[:at].to_s.delete_prefix("@")
    return if cache_page("room:" + @room.id.to_s + ":" + current_user.id.to_s + ":" + at)
    first = at.empty? ? nil : Message.find_by(id: at.to_i, room_id: @room.id)
    @messages = first.nil? ? Message.last_page(@room.id) : Message.page_around(@room.id, first)
    @page_title = room_display_name(@room)
    @body_class = "sidebar"
  end

  def destroy
    unless current_user.can_administer?(@room)
      head :forbidden
      return
    end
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
    Facet::Turbo.broadcast_remove_to("rooms", target: list_id)
    redirect_to "/"
  end

  private

  def set_room
    id = params[:room_id].to_s
    id = params[:id].to_s if id.empty?
    memo = RequestMemo.membership(current_user.id, id.to_i)
    @room = memo.room
    @membership = memo.membership
    redirect_to "/", alert: "Room not found or inaccessible" if @room.nil?
  end
end
