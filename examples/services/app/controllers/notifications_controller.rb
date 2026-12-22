class NotificationsController < ApplicationController
  before_action :require_authentication

  # GET /notifications (JSON)
  def index
    list = current_user.notifications
    render json: { "unread" => list.unread.count, "notifications" => list.limit(50).as_json }
  end

  # POST /notifications/read  (all) or with id
  def read
    if params[:id]
      current_user.notifications.find(params[:id]).mark_as_read
    else
      current_user.notifications.unread.mark_as_read
    end
    render json: { "unread" => current_user.notifications.unread.count }
  end
end
