class CommentsController < ApplicationController
  before_action :set_post

  def index
    @comments = Comment.where(post_id: @post.id).order(:created_at).to_a
  end

  def create
    Comment.create!(post_id: @post.id, body: params[:body].to_s)
    redirect_to post_comments_path(@post)
  end

  private

  def set_post
    @post = Post.find(params[:post_id])
  end
end
