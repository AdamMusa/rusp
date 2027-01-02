class PostsController < ApplicationController
  allow_unauthenticated_access
  include Summaries

  def index
    @posts = Post.order(:id)
  end

  def summary
    @posts = Post.order(:id)
    @heading = "Blog"
  end
end
