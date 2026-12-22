class RoomsController < ApplicationController
  before_action :set_room

  # GET /rooms/:id -- the page (app/views/rooms/show.html.erb).
  def show
    @messages = @room.latest_messages.to_a
  end

  # GET /rooms/:id/messages.json
  def messages
    render json: @room.latest_messages.to_json_with(only: [:id, :body, :created_at], include: { user: { only: [:id, :name] } })
  end

  private

  def set_room
    @room = Room.find(params[:id])
  end
end
