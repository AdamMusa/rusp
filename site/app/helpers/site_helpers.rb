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
  # (the install steps, kept as the README states them), or blocks n to
  # last as one.
  def install_step(n, last = -1)
    blocks = Guides.code_blocks("README.md", "Getting Started")
    code = +""
    i = n
    stop = last < n ? n : last
    while i <= stop
      code << blocks[i].to_s
      i += 1
    end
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

module Samples
  CHANNEL = <<~'RUBY'
    class ChatChannel < Rusp::Channel
      def subscribed
        reject if room.empty?
        stream_from "chat:#{room}"
      end

      # perform("speak", { body: "..." }) from the client
      def speak(data)
        Rusp.broadcast("chat:#{room}", { "body" => data["body"].to_s })
      end

      private

      def room
        params[:room].to_s
      end
    end
  RUBY

  LIVE = <<~'RUBY'
    class CounterLive < Rusp::Live
      def mount(params)
        @count = params[:start].to_i
      end

      def inc(params)               # rusp-click="inc"
        @count += (params[:by] || 1).to_i
      end
    end
  RUBY

  LIVE_VIEW = <<~'ERB'
    <button rusp-click="inc" rusp-value-by="10">+10</button>
    <output><%= @count %></output>
  ERB

  DEPLOY = <<~'SH'
    rusp build                       # writes bin/shop
    scp bin/shop server:/srv/shop/shop.new
    ssh server 'mv /srv/shop/shop.new /srv/shop/shop && systemctl reload shop'
  SH
end

# One section of the landing page: a short text beside its code.
class Feature
  attr_reader :kicker #: String
  attr_reader :heading #: String
  attr_reader :blurb #: String
  attr_reader :more_slug #: String
  attr_reader :more_label #: String
  attr_reader :samples #: Array[Array[String]]

  #: (String, String, String, String, String, Array[Array[String]]) -> void
  def initialize(kicker, heading, blurb, more_slug, more_label, samples)
    @kicker = kicker
    @heading = heading
    @blurb = blurb
    @more_slug = more_slug
    @more_label = more_label
    @samples = samples
  end

  FEATURES = [
    Feature.new("Familiar", "Rails you already know",
                "The same models, controllers, views, routes, migrations, jobs, mailers and channels, written the way " \
                "you write them today. The ActiveRecord::Migration and ActiveRecord::Base names work as aliases, and " \
                "rusp generate writes scaffolds, models, controllers and channels.",
                "coming-from-rails", "Coming from Rails",
                [["db/migrate/20261225090000_create_posts.rb", "ruby", Samples::MIGRATION],
                 ["app/models/post.rb", "ruby", Samples::MODEL],
                 ["config/routes.rb", "ruby", Samples::ROUTES]]),
    Feature.new("Controllers and views", "Filters, strong parameters, ERB",
                "Controllers with filters, strong parameters, sessions, cookies and flash; ERB views with layouts, " \
                "partials, components and form helpers. rusp build compiles every template into a Ruby method, so " \
                "nothing is parsed at run time.",
                "views-and-frontend", "Views and frontend",
                [["app/controllers/posts_controller.rb", "ruby", Samples::CONTROLLER],
                 ["app/views/posts/index.html.erb", "erb", Samples::VIEW]]),
    Feature.new("Real time", "Channels on the Action Cable protocol",
                "Channels speak the Action Cable wire protocol, so Action Cable clients connect unchanged, with the " \
                "Rails channel API: subscribed, stream_from, transmit and broadcasts that reach every worker and, " \
                "through the database or Redis, every server. The event-loop WebSocket server shares each " \
                "broadcast frame and corks writes. Presence tracks who is connected.",
                "channels-and-presence", "Channels and presence",
                [["app/channels/chat_channel.rb", "ruby", Samples::CHANNEL]]),
    Feature.new("Live components", "Server-rendered, updated in place",
                "A live component keeps its state on the server, re-renders when an event arrives over the " \
                "WebSocket and updates the page in place. Public methods are events; Turbo Streams and Frames " \
                "work too.",
                "live-components", "Live components and Turbo Streams",
                [["app/live/counter_live.rb", "ruby", Samples::LIVE],
                 ["app/live/counter_live.html.erb", "erb", Samples::LIVE_VIEW]]),
    Feature.new("Deploy", "One binary, zero-downtime reloads",
                "Your app and the framework compile to one executable: deploying is copying one file. On SIGHUP the " \
                "new build is checked before it takes over, the listening socket is never closed, and in-flight " \
                "requests finish on the old workers. A supervisor restarts any worker that crashes.",
                "deploy", "Deployment",
                [["deploy", "sh", Samples::DEPLOY]])
  ]
end
