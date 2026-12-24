# Messages::BoostsController
class BoostsController < ApplicationController
  before_action :deny_bots
  before_action :set_message

  def index
    render html: boosts_html(@message, @message.dom_key, @message.id.to_s)
  end

  def new
  end

  def create
    content = params.require(:boost)[:content].to_s
    content = content[0, 16].to_s if content.length > 16
    @boost = Boosting.boost!(@message, current_user, content)
    redirect_to "/messages/" + @message.id.to_s + "/boosts"
  end

  def destroy
    b = Boost.find_by(id: params[:id].to_i, message_id: @message.id, booster_id: current_user.id)
    if b.nil?
      head :not_found
      return
    end
    Boosting.unboost!(@message, b)
    render html: "<turbo-stream action=\"remove\" target=\"boost_" + b.id.to_s + "\"></turbo-stream>", content_type: Facet::TURBO_STREAM_CONTENT_TYPE
  end

  private

  # Current.user.reachable_messages.find
  def set_message
    m = Message.find_by(id: params[:message_id].to_i)
    if m.nil? || Membership.find_by(user_id: current_user.id, room_id: m.room_id).nil?
      head :not_found
      return
    end
    @message = m
  end
end
