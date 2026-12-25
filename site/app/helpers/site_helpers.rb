# Helpers of the site's pages. They live on Rusp::Controller, where
# compiled templates run.
class Rusp::Controller
  # A code block with its file name above it, highlighted the way the
  # guides' code blocks are (Rusp::Markdown).
  def code_sample(file, lang, code)
    html = +"<figure class=\"sample\"><figcaption>" << Rusp.escape_html(file) << "</figcaption>"
    html << Rusp::Markdown.render("```" + lang + "\n" + code + "```\n") << "</figure>"
    Rusp.raw(html)
  end

  # The n-th shell code block of README.md's "Getting Started" section
  # (the install steps, kept as the README states them).
  def install_step(n)
    code = Guides.code_blocks("README.md", "Getting Started")[n].to_s
    Rusp.raw(Rusp::Markdown.render("```sh\n" + code + "```\n"))
  end

  # aria-current for the link to the page being shown.
  def current_attr(on)
    Rusp.raw(on ? " aria-current=\"page\"" : "")
  end
end

# The landing page's code sample: a migration, a model, routes, a controller and a view.
module Samples
  MIGRATION = <<~'RUBY'
    class CreatePosts < ActiveRecord::Migration
      def change
        create_table :posts do |t|
          t.string :title, null: false
          t.text :body
          t.boolean :published, default: false
          t.timestamps
        end
      end
    end
  RUBY

  ROUTES = <<~'RUBY'
    Rusp.routes do
      root "posts#index"
      resources :posts do
        resources :comments, only: [:create]
      end
    end
  RUBY

  MODEL = <<~'RUBY'
    class Post < ApplicationRecord
      has_many :comments, dependent: :destroy
      validates :title, presence: true, length: { maximum: 120 }
      scope :published, -> { where(published: true).order(created_at: :desc) }
    end
  RUBY

  CONTROLLER = <<~'RUBY'
    class PostsController < ApplicationController
      def index
        @posts = Post.published.limit(20).to_a
      end

      def create
        @post = Post.new(post_params)
        if @post.save
          redirect_to @post, notice: "Post was successfully created."
        else
          render :new, status: :unprocessable_entity
        end
      end

      private

      def post_params
        params.require(:post).permit(:title, :body, :published)
      end
    end
  RUBY

  VIEW = <<~'ERB'
    <h1>Posts</h1>
    <% @posts.each do |post| %>
      <article id="<%= dom_id(post) %>">
        <h2><%= link_to post.title, post %></h2>
        <p><%= truncate(post.body, length: 140) %></p>
      </article>
    <% end %>
  ERB
end
