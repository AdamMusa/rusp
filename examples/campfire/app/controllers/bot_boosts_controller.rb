class BotBoostsController < ApplicationController
  skip_forgery_protection
  skip_before_action :require_authentication

  def create
    bot = User.authenticate_bot(params[:bot_key].to_s)
    return head(:not_found) if bot.nil?
    m = Message.find_by(id: params[:message_id].to_i, room_id: params[:room_id].to_i)
    return head(:not_found) if m.nil? || Membership.find_by(user_id: bot.id, room_id: m.room_id).nil?
    content = request.body.to_s.dup.force_encoding(Encoding::UTF_8).strip
    return head(:unprocessable_content) if content.empty?
    b = Boosting.boost!(m, bot, content[0, 16].to_s)
    render json: { "id" => b.id.to_i, "content" => b.content.to_s }, status: :created
  end

  def destroy
    bot = User.authenticate_bot(params[:bot_key].to_s)
    return head(:not_found) if bot.nil?
    m = Message.find_by(id: params[:message_id].to_i, room_id: params[:room_id].to_i)
    return head(:not_found) if m.nil?
    b = Boost.find_by(id: params[:id].to_i, message_id: m.id, booster_id: bot.id)
    return head(:not_found) if b.nil?
    Boosting.unboost!(m, b)
    head :no_content
  end
end
