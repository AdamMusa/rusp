class PostsController < ApplicationController
  before_action :require_authentication, except: [:index, :show, :raw]
  before_action :set_post, only: [:show, :edit, :update, :destroy, :raw]
  verify_authorized except: [:index]

  def index
    @posts = Post.order(id: :desc).to_a
  end

  def show
    authorize @post
    @comments = Comment.where(post_id: @post.id).order(:id).to_a
  end

  def new
    @post = Post.new
    authorize @post
  end

  def create
    @post = Post.new(post_params)
    @post.user_id = current_user.id
    authorize @post
    if @post.save
      redirect_to @post, notice: "Post was successfully created."
    else
      render :new, status: :unprocessable_entity
    end
  end

  def edit
    authorize @post
  end

  # Forgot to authorize: verify_authorized turns this into an error.
  def raw
    render plain: @post.body.to_s
  end

  def update
    authorize @post
    if @post.update(post_params)
      redirect_to @post, notice: "Post was successfully updated.", status: :see_other
    else
      render :edit, status: :unprocessable_entity
    end
  end

  def destroy
    authorize @post
    @post.destroy
    redirect_to "/posts", notice: "Post was successfully destroyed.", status: :see_other
  end

  private

  def set_post
    @post = Post.find(params[:id])
  end

  def post_params
    params.require(:post).permit(:title, :body)
  end
end
