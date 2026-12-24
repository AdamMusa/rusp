class Sessions::TransfersController < ApplicationController
  skip_before_action :require_authentication

  # A page that submits itself (PUT): the link works once opened in a browser,
  # and link previews (a GET) never sign anybody in.
  def show
    @transfer_id = params[:id].to_s
  end

  def update
    user = User.find_by_transfer_id(params[:id].to_s)
    if user.nil? || !user.active?
      head :bad_request
    else
      start_new_session_for(user)
      redirect_to post_authenticating_url
    end
  end
end
