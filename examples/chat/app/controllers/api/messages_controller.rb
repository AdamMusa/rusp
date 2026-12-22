module Api
end

class Api::MessagesController < ApplicationController
  before_action :authenticate_token!
  rate_limit to: 120, within: 60, only: [:create]

  # GET /api/messages?room=lobby
  def index
    msgs = Message.where(room: params[:room] || "lobby").order(id: :desc).limit(50).to_a.reverse
    render json: msgs.map(&:as_json)
  end

  # POST /api/messages {"message": {"room": "lobby", "body": "hi"}}
  def create
    attrs = params.require(:message).permit(:room, :body)
    message = Message.new(attrs)
    message.user_id = token_owner.id
    if message.save
      render json: message.as_json, status: :created
    else
      render json: { errors: message.errors.to_h }, status: :unprocessable_entity
    end
  end
end
