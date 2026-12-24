class UsersController < ApplicationController
  skip_before_action :require_authentication, only: [:new, :create]
  before_action :redirect_signed_in_user_to_root, only: [:new, :create]
  before_action :verify_join_code, only: [:new, :create]
  before_action :deny_bots, only: [:show]

  def new
    @page_title = "Sign up"
    @body_class = "signup"
  end

  def create
    p = params.require(:user)
    now = Clock.now_db
    user = User.create!(name: p[:name].to_s, email_address: p[:email_address].to_s.strip.downcase, password: p[:password].to_s,
                        role: User.roles["member"], created_at: now, updated_at: now)
    f = p.file(:avatar)
    AvatarUploads.attach(user, f) unless f.nil?
    start_new_session_for(user)
    redirect_to "/"
  rescue Facet::RecordNotUnique
    redirect_to "/session/new?email_address=" + Campfire.url_encode(params.require(:user)[:email_address].to_s)
  end

  def show
    @user = User.find_by(id: params[:id].to_i)
    if @user.nil?
      head :not_found
      return
    end
    @page_title = @user.name.to_s
  end

  private

  def verify_join_code
    a = current_account
    head :not_found if a.nil? || a.join_code.to_s != params[:join_code].to_s
  end
end
