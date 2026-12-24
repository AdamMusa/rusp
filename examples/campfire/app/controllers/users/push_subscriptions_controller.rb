class Users::PushSubscriptionsController < ApplicationController
  before_action :deny_bots

  def index
    @push_subscriptions = PushSubscription.where(user_id: current_user.id).to_a
    @page_title = "Push notification subscriptions"
  end

  def create
    p = params.require(:push_subscription)
    endpoint = p[:endpoint].to_s
    return head(:unprocessable_entity) unless PushSubscription.permitted_endpoint?(endpoint)
    s = PushSubscription.find_by(user_id: current_user.id, endpoint: endpoint, p256dh_key: p[:p256dh_key].to_s, auth_key: p[:auth_key].to_s)
    now = Clock.now_db
    if s
      s.update_columns(updated_at: now)
    else
      PushSubscription.create!(user_id: current_user.id, endpoint: endpoint, p256dh_key: p[:p256dh_key].to_s, auth_key: p[:auth_key].to_s,
                               user_agent: request.user_agent.to_s, created_at: now, updated_at: now)
    end
    head :ok
  end

  def destroy
    PushSubscription.where(user_id: current_user.id, id: params[:id].to_i).delete_all
    redirect_to "/users/me/push_subscriptions"
  end
end
