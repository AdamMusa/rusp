class Rooms::InvolvementsController < ApplicationController
  before_action :deny_bots
  before_action :set_membership

  def show
    @involvement = @membership.involvement.to_s
    render "rooms/involvements/show", layout: false
  end

  def update
    was = @membership.involvement.to_s
    now_inv = params[:involvement].to_s
    now_inv = was unless Membership::INVOLVEMENTS.include?(now_inv)
    @membership.update_columns(involvement: now_inv, updated_at: Clock.now_db)
    unless @room.direct?
      stream = user_stream_name(current_user, "rooms")
      if now_inv == "invisible"
        Facet.broadcast(stream, "<turbo-stream action=\"remove\" target=\"" + @room.dom("list") + "\"></turbo-stream>")
      elsif was == "invisible"
        Facet.broadcast(stream, "<turbo-stream action=\"prepend\" target=\"shared_rooms\"><template>" + shared_room_link(@room, false) + "</template></turbo-stream>")
      end
    end
    redirect_to "/rooms/" + @room.id.to_s + "/involvement"
  end

  private

  def set_membership
    @membership = Membership.find_by(user_id: current_user.id, room_id: params[:room_id].to_i)
    @room = @membership.nil? ? nil : Room.find_by(id: @membership.room_id)
    head :not_found if @room.nil?
  end
end
