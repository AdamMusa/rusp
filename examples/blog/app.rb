# A small JSON + HTML blog API showing the controller, model and view surface of Rusp.
#
#   bin/rusp build examples/blog/app.rb -o build/blog && RUSP_ENV=development build/blog
#   (`rusp build` generates the controllers' dispatch: no send, no const_get)
require_relative "../../lib/rusp"
require_relative "../../lib/rusp/server/threads" # in-memory store shared by several loops

# ---- models ----------------------------------------------------------------

class Post
  attr_accessor :id, :title, :body, :published

  def initialize(id, title, body)
    @id = id
    @title = title
    @body = body
    @published = false
  end

  def as_json
    { id: @id, title: @title, body: @body, published: @published }
  end
end

# A thread-safe in-memory table: every event loop shares it, so writes
# go through a Mutex.
class PostStore
  def initialize
    @posts = {}
    @next_id = 1
    @lock = Mutex.new
  end

  def all
    @lock.synchronize { @posts.values.map(&:as_json) }
  end

  def find(id)
    post = @lock.synchronize { @posts[id.to_i] }
    raise Rusp::RecordNotFound, "Couldn't find Post with 'id'=#{id}" if post.nil?
    post
  end

  def create(title, body)
    @lock.synchronize do
      post = Post.new(@next_id, title, body)
      @posts[post.id] = post
      @next_id += 1
      post
    end
  end

  def update(post, title, body)
    @lock.synchronize do
      post.title = title unless title.nil?
      post.body = body unless body.nil?
      post
    end
  end

  def delete(post)
    @lock.synchronize { @posts.delete(post.id) }
  end
end

POSTS = PostStore.new
POSTS.create("Hello Rusp", "Rails ergonomics, compiled to a native binary.")
POSTS.create("Second post", "Every event loop runs on its own core.")

# ---- controllers -----------------------------------------------------------

class ApplicationController < Rusp::Controller
  skip_forgery_protection # a JSON API (clients would authenticate with tokens)
  rescue_from Rusp::RecordNotFound, with: :not_found
  rescue_from Rusp::ParameterMissing, with: :bad_request

  private

  def not_found(error)
    render json: { error: error.message }, status: :not_found
  end

  def bad_request(error)
    render json: { error: error.message }, status: :bad_request
  end
end

class PagesController < ApplicationController
  def home
    items = POSTS.all.map { |p| "<li><a href=\"/posts/#{p[:id]}\">#{h(p[:title])}</a></li>" }.join
    render html: <<~HTML
      <!doctype html>
      <title>Rusp blog</title>
      <h1>Rusp blog</h1>
      <ul>#{items}</ul>
    HTML
  end
end

class PostsController < ApplicationController
  before_action :set_post, only: [:show, :update, :destroy, :publish]
  after_action :tag_response

  def index
    render json: POSTS.all
  end

  def show
    render json: @post.as_json
  end

  def create
    attrs = params.require(:post)
    post = POSTS.create(attrs.fetch(:title), attrs[:body] || "")
    render json: post.as_json, status: :created, location: "/posts/#{post.id}"
  end

  def update
    attrs = params.require(:post)
    POSTS.update(@post, attrs[:title], attrs[:body])
    render json: @post.as_json
  end

  def destroy
    POSTS.delete(@post)
    head :no_content
  end

  def publish
    @post.published = true
    render json: @post.as_json
  end

  def search
    q = params[:q].to_s.downcase
    render json: POSTS.all.select { |p| p[:title].to_s.downcase.include?(q) }
  end

  private

  def set_post
    @post = POSTS.find(params[:id])
  end

  def tag_response
    headers["X-Rusp-Action"] = action_name
  end
end

class CommentsController < ApplicationController
  def index
    post = POSTS.find(params[:post_id])
    render json: { post_id: post.id, comments: [] }
  end
end

module Admin
end

class Admin::StatsController < ApplicationController
  before_action :authenticate

  def show
    render json: { posts: POSTS.all.size, pid: Process.pid }
  end

  private

  def authenticate
    unless request["authorization"] == "Bearer secret"
      render json: { error: "unauthorized" }, status: :unauthorized
    end
  end
end

# around_action, with prepend_before_action and after_action in the same
# chain: the trail records the order they ran in.
class AroundController < ApplicationController
  prepend_before_action :first_mark
  around_action :timed
  around_action :guard, only: [:guarded]
  before_action :inner_mark
  after_action :after_mark

  def show
    @trail << "action"
    render json: { trail: @trail }
  end

  def guarded
    @trail << "action"
    render json: { trail: @trail }
  end

  def plain
    @trail << "plain"
  end

  private

  def first_mark
    @trail = ["first"]
  end

  def timed
    @trail << "timed:in"
    yield
    @trail << "timed:out"
    headers["X-Trail"] = @trail.join(",")
  end

  def guard
    if params[:ok] == "1"
      yield
    else
      render json: { halted: true }, status: :forbidden
    end
  end

  def inner_mark
    @trail << "inner"
  end

  def after_mark
    @trail << "after"
  end
end

# Request constraints: subdomains, a lambda, API versions.
class SitesController < ApplicationController
  def admin
    render plain: "admin area (#{request.subdomain})"
  end

  def public_site
    render plain: "public site"
  end

  def beta
    render plain: "beta"
  end

  def item
    render plain: "item #{params[:id]} for #{request.subdomain.empty? ? "everyone" : request.subdomain}"
  end
end

module V1
end

module V2
end

class V1::ItemsController < ApplicationController
  def index
    render json: { version: 1, items: ["a"] }
  end
end

class V2::ItemsController < ApplicationController
  def index
    render json: { version: 2, data: [{ name: "a" }] }
  end
end

# Signed URLs: links that carry a signature and an optional expiry.
class SignedController < ApplicationController
  require_valid_signature only: [:show]

  def link
    render plain: signed_url("/signed/#{params[:id]}?x=1", expires_in: (params[:ttl] || 60).to_i)
  end

  def show
    render plain: "signed #{params[:id]}"
  end
end

class CrashController < ApplicationController
  def boom
    raise "something went wrong in an action"
  end
end

# `render json:` whose argument goes on past its line. `rusp build`
# rewrites a one-line `render json: x` into a call without render's keyword
# handling; each form below must reach render whole (test/integration_test.rb).
class JsonFormsController < ApplicationController
  def chain
    render json: [3, 1, 2]
      .sort
  end

  def safe
    @rows = [{ n: 7 }, { n: 8 }]
    render json: @rows
      # (a comment between the lines still continues the call)
      &.first
  end

  def operator
    render json: [1] +
      [2]
  end

  def backslash
    render json: { n: 1 } \
      .merge(m: 2)
  end

  def comma
    render json: { made: true },
      status: :created
  end

  def heredoc
    render json: <<~JSON
      {"from": "heredoc"}
    JSON
  end

  def plain
    render json: { plain: true }
  end

  def status
    render json: { made: 1 }, status: :created
  end

  def in_block
    respond_to do |format|
      format.json { render json: { block: true } }
      format.html { render json: { block: "html" }, status: :accepted }
    end
  end
end

# ---- routes ------------------------------------------------------------------

Rusp.routes do
  root "pages#home"

  resources :posts do
    member do
      post :publish
    end
    collection do
      get :search
    end
    resources :comments, only: [:index]
  end

  namespace :admin do
    resource :stats, only: [:show]
  end

  get "/boom", to: "crash#boom"
  get "/json_forms/chain", to: "json_forms#chain"
  get "/json_forms/safe", to: "json_forms#safe"
  get "/json_forms/operator", to: "json_forms#operator"
  get "/json_forms/backslash", to: "json_forms#backslash"
  get "/json_forms/comma", to: "json_forms#comma"
  get "/json_forms/heredoc", to: "json_forms#heredoc"
  get "/json_forms/plain", to: "json_forms#plain"
  get "/json_forms/status", to: "json_forms#status"
  get "/json_forms/in_block", to: "json_forms#in_block"
  get "/around", to: "around#show"
  get "/signed/link/:id", to: "signed#link"
  get "/signed/:id", to: "signed#show"
  get "/around/guarded", to: "around#guarded"
  get "/around/plain", to: "around#plain"

  constraints(subdomain: "admin") do
    get "/where", to: "sites#admin"
  end
  get "/where", to: "sites#public_site"
  get "/beta", to: "sites#beta", constraints: ->(req) { req["x-beta"] == "1" }
  get "/beta", to: "sites#public_site"
  get "/items/:id", to: "sites#item", constraints: { subdomain: /\Aadm/, id: /\d+/ }
  get "/items/:slug", to: "sites#public_site"

  api_version 2 do
    get "/items", to: "items#index"
  end
  api_version 1, default: true do
    get "/items", to: "items#index"
  end
end

Rusp.run
