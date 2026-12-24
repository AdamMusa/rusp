# The messages created or edited since the page loaded (after a reconnect).
class Rooms::RefreshesController < ApplicationController
  before_action :deny_bots

  def show
    m = Membership.find_by(user_id: current_user.id, room_id: params[:room_id].to_i)
    @room = m.nil? ? nil : Room.find_by(id: m.room_id)
    return head(:not_found) if @room.nil?
    since = Clock.db(params[:since].to_i / 1000)
    created = Message.where(room_id: @room.id).where("created_at > ?", since).order(:created_at, :id).limit(Message::PAGE_SIZE).to_a
    ids = created.map(&:id)
    updated = Message.where(room_id: @room.id).where("updated_at > ?", since).where.not(id: ids).order(updated_at: :desc).limit(Message::PAGE_SIZE).to_a.reverse
    s = +""
    s << "<turbo-stream action=\"append\" target=\"" << @room.dom("messages") << "\"><template>" << messages_html(created).to_s << "</template></turbo-stream>" unless created.empty?
    updated.each { |u| s << "<turbo-stream action=\"replace\" target=\"" << u.dom_key << "\"><template>" << message_html(u).to_s << "</template></turbo-stream>" }
    render html: s, content_type: Facet::TURBO_STREAM_CONTENT_TYPE
  end
end
