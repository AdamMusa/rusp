class MessagesController < ApplicationController
  before_action :deny_bots
  before_action :set_room
  before_action :set_message, only: [:show, :edit, :update, :destroy]
  before_action :ensure_can_administer_message, only: [:edit, :update, :destroy]

  # GET /rooms/:room_id/messages?before=ID (or after=ID): a page of messages,
  # no layout. The same for every member, so cached per room and query.
  def index
    before = params[:before].to_s
    after = params[:after].to_s
    return if cache_page("messages:" + @room.id.to_s + ":" + before + ":" + after)
    msgs = if !before.empty?
             anchor = Message.find_by(id: before.to_i, room_id: @room.id)
             anchor.nil? ? [] : Message.page_before(@room.id, anchor)
           elsif !after.empty?
             anchor = Message.find_by(id: after.to_i, room_id: @room.id)
             anchor.nil? ? [] : Message.page_after(@room.id, anchor)
           else
             Message.last_page(@room.id)
           end
    if msgs.empty?
      head :no_content
    else
      render html: messages_html(msgs).to_s
    end
  end

  def create
    p = params.require(:message)
    attachment = nil
    f = p.file(:attachment)
    attachment = AvatarUploads.store(f) unless f.nil?
    @message = Message.post!(@room, current_user, p[:body].to_s, p[:client_message_id].to_s, attachment: attachment)
    html = message_html(@message).to_s
    MessageBroadcasts.created(@room, html)
    MessageBroadcasts.deliver_webhooks(@room, @message)
    MessageBroadcasts.push_later(@room, @message)
    render html: MessageBroadcasts.stream_html("append", @room.dom("messages"), html), content_type: Facet::TURBO_STREAM_CONTENT_TYPE
  end

  def show
    render html: message_html(@message).to_s
  end

  def edit
  end

  def update
    @message.update_body!(params.require(:message)[:body].to_s)
    MessageBroadcasts.replaced_presentation(@room, @message, presentation_div(@message))
    redirect_to "/rooms/" + @room.id.to_s + "/messages/" + @message.id.to_s
  end

  def destroy
    @message.destroy_fully!
    MessageBroadcasts.removed(@room, @message)
    render html: "<turbo-stream action=\"remove\" target=\"" + @message.dom_key + "\"></turbo-stream>", content_type: Facet::TURBO_STREAM_CONTENT_TYPE
  end

  private

  def set_room
    memo = RequestMemo.membership(current_user.id, params[:room_id].to_i)
    @room = memo.room
    @membership = memo.membership
    if @room.nil?
      if @action_name == "create"
        render "messages/room_not_found", layout: false
      else
        head :not_found
      end
    end
  end

  def set_message
    @message = Message.find_by(id: params[:id].to_i, room_id: @room.id)
    head :not_found if @message.nil?
  end

  def ensure_can_administer_message
    head :forbidden unless current_user.can_administer?(@message)
  end

  def presentation_div(m)
    "<div id=\"presentation_" + m.dom_key + "\" dir=\"auto\" data-reply-target=\"body\" data-messages-target=\"body\">\n  " + message_presentation(m) + "\n</div>\n"
  end
end
