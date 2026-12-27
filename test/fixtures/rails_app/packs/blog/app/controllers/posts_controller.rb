class PostsController < ApplicationController
  include Summaries

  def index
    @posts = Post.order(:id)
  end

  def summary
    @posts = Post.order(:id)
    @heading = "Blog"
  end
end
