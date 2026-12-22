class CommentsController < ApplicationController
  before_action :require_authentication

  def create
    post = Post.find(params[:post_id])
    authorize post, :comment?
    comment = Comment.new(body: params[:body].to_s, post_id: post.id, user_id: current_user.id)
    if comment.save
      redirect_to post, notice: "Comment posted.", status: :see_other
    else
      redirect_to post, alert: comment.errors.full_messages.join(", "), status: :see_other
    end
  end
end
