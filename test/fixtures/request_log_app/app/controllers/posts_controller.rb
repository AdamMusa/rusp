class PostsController < ApplicationController
  skip_forgery_protection

  def index
    @posts = Post.order(:id).to_a
  end

  def show
    @post = Post.find(params[:id])
    @again = Post.find(params[:id]) # the same query: answered by the query cache
    Rusp.logger.info("showing post #{@post.id}")
  end

  def create
    fields = params.require(:post)
    post = Post.create(title: fields[:title].to_s, body: fields[:body].to_s, password_digest: params[:password].to_s)
    redirect_to "/posts/#{post.id}"
  end

  def boom
    raise ArgumentError, "kaboom"
  end

  def notify
    GreetJob.perform_later("name" => "ann")
    GreetJob.perform_now("name" => "bob")
    render plain: "ok"
  end

  def hello
    render plain: "hi"
  end
end
