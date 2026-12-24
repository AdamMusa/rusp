class WelcomeController < ApplicationController
  before_action :deny_bots

  def show
    if Membership.where(user_id: current_user.id).exists?
      r = last_room_visited
      redirect_to "/rooms/" + r.id.to_s unless r.nil?
      return unless r.nil?
    end
    @page_title = "No rooms yet"
    @body_class = "sidebar"
  end
end
