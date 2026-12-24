class UsersController < ApplicationController
  before_action :set_user, only: [:show, :edit, :update, :destroy, :avatar, :purge_photos]

  def index
    @users = User.order(created_at: :desc).to_a
    respond_to do |format|
      format.html
      format.json { render json: @users.map(&:as_json) }
    end
  end

  def show
    return unless stale?(@user)
    respond_to do |format|
      format.html
      format.json { render json: @user.as_json }
    end
  end

  def new
    @user = User.new
  end

  def edit
  end

  def create
    @user = User.new(user_params)
    attach_files
    if @user.save
      session[:user_id] = @user.id.to_s
      respond_to do |format|
        format.html { redirect_to @user, notice: "Welcome, #{@user.name}." }
        format.json { render json: @user.as_json, status: :created }
      end
    else
      render :new, status: :unprocessable_entity
    end
  end

  def update
    @user.assign_attributes(user_params)
    attach_files
    if @user.save
      redirect_to @user, notice: "Saved.", status: :see_other
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    @user.destroy
    redirect_to users_path, notice: "Deleted.", status: :see_other
  end

  # The avatar as a thumbnail (resized on first request, then cached).
  def avatar
    return head(:not_found) unless @user.avatar.attached?
    size = params[:size] || "64x64"
    redirect_to @user.avatar.variant(resize: size).url
  end

  def purge_photos
    @user.photos.purge
    redirect_to @user, status: :see_other
  end

  private

  def set_user
    @user = User.find(params[:id])
  end

  def user_params
    params.require(:user).permit(:name, :email, :password)
  end

  def attach_files
    p = params.require(:user)
    file = p.file(:avatar)
    @user.avatar.attach(file) if file
    sid = file ? "" : p[:avatar].to_s # a direct upload's signed blob id
    @user.avatar.attach(signed_id: sid) unless sid.empty?
    @user.photos.attach_all(p.files(:photos))
  end
end
