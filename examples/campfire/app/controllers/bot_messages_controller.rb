# Messages::ByBotsController: POST the body (or an `attachment` file) to
# /rooms/:room_id/:bot_key/messages. Authenticated by the key in the path,
# so there is no browser session and no forgery check.
class BotMessagesController < ApplicationController
  skip_forgery_protection
  skip_before_action :require_authentication
  before_action :authenticate_bot
  before_action :set_room

  def index
    msgs = Message.last_page(@room.id)
    headers["X-Total-Count"] = Message.where(room_id: @room.id).count.to_s
    render json: msgs.map { |m| bot_json(m) }
  end

  def create
    f = params.file(:attachment)
    attachment = f.nil? ? nil : AvatarUploads.store(f)
    body = request.body.to_s
    body = "" unless f.nil?
    if attachment.nil? && body.strip.empty?
      head :unprocessable_content
      return
    end
    body = body.dup.force_encoding(Encoding::UTF_8)
    @message = Message.post!(@room, @bot, body, "", attachment: attachment)
    html = message_html(@message).to_s
    MessageBroadcasts.created(@room, html)
    MessageBroadcasts.deliver_webhooks(@room, @message)
    MessageBroadcasts.push_later(@room, @message)
    head :created, location: request.base_url.to_s + "/rooms/" + @room.id.to_s + "/messages/" + @message.id.to_s
  end

  def update
    m = Message.find_by(id: params[:id].to_i, room_id: @room.id)
    return head(:not_found) if m.nil?
    return head(:forbidden) unless m.creator_id == @bot.id
    m.update_body!(request.body.to_s.dup.force_encoding(Encoding::UTF_8))
    head :no_content
  end

  def destroy
    m = Message.find_by(id: params[:id].to_i, room_id: @room.id)
    return head(:not_found) if m.nil?
    return head(:forbidden) unless m.creator_id == @bot.id
    m.destroy_fully!
    MessageBroadcasts.removed(@room, m)
    head :no_content
  end

  private

  def authenticate_bot
    @bot = User.authenticate_bot(params[:bot_key].to_s)
    head :not_found if @bot.nil?
  end

  def set_room
    m = Membership.find_by(user_id: @bot.id, room_id: params[:room_id].to_i)
    @room = m.nil? ? nil : Room.find_by(id: m.room_id)
    head :not_found if @room.nil?
  end

  def bot_json(m)
    u = m.creator
    { "id" => m.id.to_i, "body" => { "html" => m.body_html, "plain" => m.plain_text_body }, "created_at" => Clock.iso8601(m.created_at.to_s),
      "creator" => { "id" => m.creator_id.to_i, "name" => u.nil? ? "" : u.name.to_s } }
  end
end
