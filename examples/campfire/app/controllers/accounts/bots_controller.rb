class Accounts::BotsController < ApplicationController
  before_action :deny_bots
  before_action :ensure_can_administer
  before_action :set_bot, only: [:edit, :update, :destroy]

  def index
    @bots = User.where(role: User.roles["bot"], status: User.statuses["active"]).ordered.to_a
    @page_title = "Chat bots"
  end

  def new
    @bot = User.new
    @page_title = "New chat bot"
  end

  def create
    p = params.require(:user)
    now = Clock.now_db
    bot = nil
    User.transaction do
      bot = User.create!(name: p[:name].to_s, bot_token: User.generate_bot_token, role: User.roles["bot"], created_at: now, updated_at: now)
      url = p[:webhook_url].to_s.strip
      Webhook.create!(user_id: bot.id, url: url, created_at: now, updated_at: now) unless url.empty?
    end
    f = p.file(:avatar)
    AvatarUploads.attach(bot, f) unless f.nil? || bot.nil?
    redirect_to "/account/bots"
  end

  def edit
    @page_title = "Edit bot"
  end

  def update
    p = params.require(:user)
    now = Clock.now_db
    User.transaction do
      @bot.name = p[:name].to_s unless p[:name].to_s.strip.empty?
      @bot.updated_at = now
      @bot.save
      url = p[:webhook_url].to_s.strip
      w = Webhook.find_by(user_id: @bot.id)
      if url.empty?
        w.destroy if w
      elsif w
        w.update_columns(url: url, updated_at: now)
      else
        Webhook.create!(user_id: @bot.id, url: url, created_at: now, updated_at: now)
      end
    end
    f = p.file(:avatar)
    AvatarUploads.attach(@bot, f) unless f.nil?
    redirect_to "/account/bots"
  end

  def destroy
    @bot.deactivate
    redirect_to "/account/bots"
  end

  private

  def set_bot
    @bot = User.find_by(id: params[:id].to_i, role: User.roles["bot"], status: User.statuses["active"])
    head :not_found if @bot.nil?
  end
end
