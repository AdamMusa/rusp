# Rails application code that runs unchanged, under `rusp test`: an app
# `rusp new --skip-auth` writes, with a scaffold, given the shapes Rails
# apps are written in (found converting real apps with `rusp convert`):
#
# - a form object: a plain class with ActiveModel::Model / Validations (an
#   attribute called `name`, its own initialize), ActiveModel::Type::Boolean
# - every app/helpers module in every view; helpers that take a block and
#   capture it (capture, content_tag / link_to / tag.x with a block,
#   safe_join), <% x = capture do %>, tag.svg and the other elements
# - String#html_safe, Hash#to_json, ERB::Util.url_encode, image_path
# - Time.current, Date.current, 5.minutes.ago, beginning_of_month
# - a Hash kept in the session, params.fetch(:contact, {}).permit
# - form_for(...) do |f| with parentheses, f.button with a block,
#   f.check_box with options, value: on a field
# - a partial under app/views/layouts (render "layouts/header")
# - assert_select with ? values and [attr*=v]
# - Avo: app/avo/resources are the admin panel's resources, mount_avo its path
# - a partial whose name is not a Ruby name (_404.html.erb); a heredoc in
#   an output tag (<%= helper(<<~MD) %> ... MD)
# - an association extension (has_many :tags do def tag_with(*names) ... end end)
# - a concern that includes another, defined compactly (module Tracking::Counter)
# - jobs with ActiveJob's arguments (a record, a String, a keyword),
#   assert_enqueued_with, perform_enqueued_jobs, perform_now; travel_to/travel
# - delegate and try in a plain class, to_sentence, index_by, humanize,
#   parameterize, in?, symbolize_keys, 2.megabytes, Rails.application.key_generator
# - rate_limit only: :show (a Symbol); a teardown block before a private section
# - an enum whose values are Strings (%w[gold silver].index_by(&:itself))
# - a class body that reads a class of a file that sorts after it
# - STATUSES.each { |s| define_method(:"#{s}?") { status == s } } over a
#   literal constant (written out as defs)
# - pin_all_from "app/components", under: "controllers", to: "" (Stimulus
#   controllers beside view components)
# - config.x.payments.currency = "EUR" in an initializer, read back
#   through Rails.application.config.x and Rails.configuration.x
# - ActiveSupport::OrderedOptions.new in a test, with an upper-case name
# - t.foreign_key in create_table; Rails.root.join(...).children (a
#   Pathname); ActionController::Base.helpers.sanitize
#
# Fluxpinel runs the tests (no Spinel compile).
#
#   ruby test/rails_code_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "exe/rusp")
WORK = Dir.mktmpdir("rusp-rails-code")
APP = File.join(WORK, "shop")
ENV_RUSP = { "RUSP_SKIP_SPINEL_CHECK" => "1", "LANG" => "en_US.UTF-8" }.freeze
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, dir: APP)
  Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, *args, chdir: dir)
end

def write(rel, src)
  path = File.join(APP, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, src)
end

out, st = rusp("new", "shop", "--skip-auth", dir: WORK)
raise "rusp new failed:\n#{out}" unless st.success?
out, st = rusp("generate", "scaffold", "Post", "title:string", "body:text", "published:boolean")
raise "rusp generate failed:\n#{out}" unless st.success?

write("app/models/contact.rb", <<~RUBY)
  class Contact
    include ActiveModel::Model
    include ActiveModel::Validations

    attr_accessor :name, :email, :message

    validates :name, presence: true, length: { minimum: 2 }
    validates :email, presence: true, format: { with: URI::MailTo::EMAIL_REGEXP }
  end
RUBY
write("app/models/search_form.rb", <<~RUBY)
  class SearchForm
    include ActiveModel::Validations

    attr_reader :query

    validates :query, presence: true

    def initialize(query)
      @query = query
    end

    def terms
      query.to_s.split
    end
  end
RUBY
write("app/helpers/application_helper.rb", <<~RUBY)
  module ApplicationHelper
    def site_name = "Shop!"

    def card(title, &block)
      body = capture(&block)
      content_tag(:section, class: "card", data: { kind: "note" }) do
        safe_join([tag.h2(title), tag.div(body, class: "body")])
      end
    end

    def external_link_to(url, **options, &block)
      link_to(url, target: "_blank", **options) do
        safe_join([capture(&block), tag.span(" (new tab)", class: "sr-only")])
      end
    end

    def icon
      tag.svg(tag.path(d: "M4 10h12"), viewBox: "0 0 20 20", class: "icon")
    end

    def boxed
      tag.div(class: "box") { "<b>x</b>" }
    end
  end
RUBY
write("app/helpers/posts_helper.rb", <<~RUBY)
  module PostsHelper
    BADGE = '<span class="badge">new</span>'.html_safe

    def shout(s) = s.to_s.upcase
  end
RUBY
write("app/views/pages/_404.html.erb", "<p>not here</p>\n")
write("app/views/layouts/_banner.html.erb", "<div id=\"banner\"><%= site_name %></div>\n")
write("app/controllers/pages_controller.rb", <<~RUBY)
  class PagesController < ApplicationController
    include Tracking
    rate_limit to: 1000, within: 60, only: :show

    def show
      @contact = Contact.new(session[:contact] || {})
      @errors = session[:errors] || {}
      @json = { "a" => [1, nil], "b" => "x" }.to_json
      @today = Date.current.to_s
      @recent = 5.minutes.ago < Time.current
      @month_start = Time.current.beginning_of_month.day
      @visits_seen = @visits
    end

    def contact
      c = Contact.new(params.fetch(:contact, {}).permit(:name, :email))
      if c.valid?
        session[:contact] = nil
      else
        session[:contact] = { "name" => c.name, "email" => c.email }
        session[:errors] = c.errors.messages
      end
      redirect_to "/page"
    end
  end
RUBY
write("app/views/pages/show.html.erb", <<~ERB)
  <%= render "layouts/banner" %>
  <p id="stream"><%= turbo_stream.go_to("/next") %></p>
  <p id="heredoc"><%= [<<~TXT, "b"].join.strip.tr("\\n", "-")
    a
  TXT
  %></p>
  <p id="sh"><%= shout("hi") %> <%= site_name %> <%= PostsHelper::BADGE %></p>
  <%= card "Recent" do %>
    <% %w[a b].each do |x| %>
      <i><%= x %></i>
    <% end %>
  <% end %>
  <%= external_link_to "https://example.com", class: "ext" do %>Example<% end %>
  <%= boxed %>
  <%= icon %>
  <% note = capture do %><em>kept</em><% end %>
  <p id="note"><%= note %></p>
  <p id="json"><%= @json %></p>
  <p id="time"><%= @recent %> <%= @month_start %> <%= @today.size %></p>
  <a id="mail" href="mailto:x@y.z?subject=<%= ERB::Util.url_encode("Hi there") %>">m</a>
  <img id="logo" src="<%= image_path("logo.svg") %>">
  <p id="errors"><%= @errors.keys.sort.join(",") %></p>
  <p id="visits"><%= @visits_seen %></p>
  <%= form_for(@contact, as: :contact, url: "/contact", html: { id: "contact-form" }) do |f| %>
    <%= f.text_field :name %>
    <%= f.text_field :email, value: "fixed@example.com", data: { role: "email" } %>
    <%= f.check_box :name, { class: "agree" }, "yes", "no" %>
    <%= f.button class: "send" do %>Send <b>now</b><% end %>
  <% end %>
ERB
out, st = rusp("generate", "model", "Tag", "name:string", "post:references")
raise "rusp generate model failed:\n#{out}" unless st.success?
# a model's body reads another model's constant (tag.rb sorts after post.rb)
tag_rb = File.read(File.join(APP, "app/models/tag.rb"))
File.write(File.join(APP, "app/models/tag.rb"), tag_rb.sub(/^(class Tag\b.*\n)/) { "#{$1}  NAME_RE = /\\A[a-z]+\\z/\n" })
post_rb = File.read(File.join(APP, "app/models/post.rb"))
File.write(File.join(APP, "app/models/post.rb"), post_rb.sub(/^(class Post\b.*\n)/) { "#{$1}#{<<~EXT}" })
    has_many :tags, dependent: :destroy do
      def tag_with(*names)
        post = proxy_association.owner
        transaction do
          names.each { |n| Tag.create!(name: n, post_id: post.id) }
        end
      end

      def names = pluck(:name).sort
    end
    TAG_FORMAT = Tag::NAME_RE
    MOODS = %w[hot cold].freeze
    MOODS.each { |m| define_method(:"\#{m}?") { title == m } }
    MOODS.each do |m|
      define_method("\#{m}_label") { "\#{m.upcase}: \#{title}" }
    end
    SIZES = {
      "short" => {
        max: 10
      },
      "long" => {
        max: 100
      }
    }.freeze
    def self.routes_file? = Rails.root.join("config", "routes.rb").exist?
    def self.routes_text = Rails.root.join("config/routes.rb").read
    SIZES.each do |size, opts|
      define_singleton_method(size) do
        where(title: size)
      end
    end
  EXT
write("app/controllers/concerns/tracking.rb", <<~RUBY)
  module Tracking
    extend ActiveSupport::Concern
    include Counter

    included do
      before_action :count_visit
    end
  end
RUBY
write("app/controllers/concerns/tracking/counter.rb", <<~RUBY)
  module Tracking::Counter
    private

    def count_visit
      @visits = 1
    end
  end
RUBY
out, st = rusp("generate", "model", "Badge", "kind:string")
raise "rusp generate model failed:\n#{out}" unless st.success?
write("app/models/badge.rb", "class Badge < ApplicationRecord\n  enum :kind, %w[gold silver].index_by(&:itself), default: :silver\nend\n")
FileUtils.rm_f(File.join(APP, "test/models/badge_test.rb"))
FileUtils.rm_f(File.join(APP, "test/fixtures/badges.yml"))
write("app/jobs/application_job.rb", "class ApplicationJob < ActiveJob::Base\nend\n")
write("app/jobs/stamp_job.rb", <<~RUBY)
  class StampJob < ApplicationJob
    def perform(post, suffix, upcase: false)
      t = "\#{post.title}-\#{suffix}"
      post.update!(title: upcase ? t.upcase : t)
    end
  end
RUBY
write("app/models/summary.rb", <<~RUBY)
  class Summary
    LIMIT = 2.megabytes
    attr_reader :post

    delegate :title, :body, to: :post
    delegate :name, to: :author, prefix: true, allow_nil: true

    def initialize(post)
      @post = post
    end

    def author = nil

    def line
      [title, body.try(:upcase), author.try(:name), author&.try(:email)].compact.to_sentence
    end

    def words = %w[b a].index_by(&:itself).keys.sort.map(&:humanize)
  end
RUBY
write("app/avo/resources/post.rb", <<~RUBY)
  class Avo::Resources::Post < Avo::BaseResource
    self.title = :title

    def fields
      field :id, as: :id
      field :title, as: :text
      field :body, as: :textarea
      field :excerpt, as: :text do
        record.body.to_s[0, 10]
      end
    end
  end
RUBY
write("app/assets/images/logo.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n")
# the Rails authentication generator's sign-in page: session_path is the
# app's route (an integration the app does not use defines one too)
write("app/controllers/sessions_controller.rb", <<~RUBY)
  class SessionsController < ApplicationController
    def new
    end
  end
RUBY
write("app/views/sessions/new.html.erb", <<~ERB)
  <%= form_with url: session_path do |form| %>
    <%= form.submit "Sign in" %>
  <% end %>
  <%= form_with url: "/page", method: :get do |f| %><%= submit_tag "Search", class: "s" %><% end %>
  <%= link_to "Forgot password?", new_session_path %>
ERB
# Action Mailer set up in an initializer, with Rails' SMTP keys
write("config/initializers/mail.rb", <<~RUBY)
  ActionMailer::Base.logger = nil
  ActionMailer::Base.delivery_method = Rails.env.test? ? :test : :smtp
  ActionMailer::Base.smtp_settings = { address: "smtp.shop.example", port: 587, domain: "shop.example.com",
                                       authentication: :plain, enable_starttls: true, open_timeout: 5 }
RUBY
# the app's own settings (config.x), set in an initializer both ways
write("config/initializers/payments.rb", <<~RUBY)
  Rails.application.config.x.payments.currency = "EUR"
  Rails.application.configure do
    config.x.signups_open = false
  end
RUBY
# Stimulus controllers beside view components, pinned as Rails apps pin them
write("app/components/badge/badge_controller.js", "export default class {}\n")
File.write(File.join(APP, "config/importmap.rb"), File.read(File.join(APP, "config/importmap.rb")) + "pin_all_from \"app/components\", under: \"controllers\", to: \"\"\n")
# a custom Turbo stream action, added as turbo-rails apps add them
write("app/helpers/stream_actions_helper.rb", <<~RUBY)
  module StreamActionsHelper
    def go_to(url)
      turbo_stream_action_tag(:go_to, url: url)
    end
  end

  Turbo::Streams::TagBuilder.prepend(StreamActionsHelper)
RUBY
# a plain class under a model's name, in the model's folder
write("app/models/post/headline.rb", "class Post::Headline\n  def self.of(post) = post.title.to_s.upcase\nend\n")
# a table constraint in create_table (t.foreign_key), as Rails' Active Storage migration writes it
write("db/migrate/20270101000009_create_shelves.rb", <<~RUBY)
  class CreateShelves < ActiveRecord::Migration[8.1]
    def change
      create_table :racks do |t|
        t.string :name
      end
      create_table :shelves do |t|
        t.bigint :rack_id, null: false
        t.foreign_key :racks, column: :rack_id
      end
    end
  end
RUBY
# Rails.root as a Pathname (its children), and the view helpers outside a request
write("app/services/config_listing.rb", <<~RUBY)
  class ConfigListing
    def self.names = Rails.root.join("config").children.map { |c| c.basename.to_s }.sort

    def self.clean(html) = ActionController::Base.helpers.sanitize(html)
  end
RUBY
# a class body that reads a class of a file loaded after it (alphabetically)
write("app/services/generators/a_table.rb", "module Generators\n  class ATable\n    ALL = { b: BItem }.freeze\n  end\nend\n")
write("app/services/generators/b_item.rb", "module Generators\n  class BItem\n    NAME = \"b\"\n  end\nend\n")
routes = File.read(File.join(APP, "config/routes.rb"))
File.write(File.join(APP, "config/routes.rb"), routes.sub(/^(Rusp\.routes do\n|Rails\.application\.routes\.draw do\n)/) { "#{$1}  resource :session, only: %i[new create]\n  get \"page\" => \"pages#show\"\n  post \"contact\" => \"pages#contact\"\n  mount_avo at: \"/backoffice\"\n" })
write("test/models/contact_test.rb", <<~RUBY)
  require "test_helper"

  class ContactTest < ActiveSupport::TestCase
    include ActiveJob::TestHelper

    teardown do
      @torn = true
    end

    test "a form object with an attribute called name validates" do
      c = Contact.new(name: "A", email: "x")
      assert_not c.valid?
      assert_includes c.errors.full_messages, "Name is too short (minimum is 2 characters)"
      assert_includes c.errors.full_messages, "Email is invalid"
      assert Contact.new(name: "Ann", email: "a@b.co").valid?
      assert_not Contact.new.persisted?
      assert_equal "Contact", Contact.model_name.name
    end

    test "a class with ActiveModel::Validations and its own initialize" do
      assert_equal ["Query can't be blank"], SearchForm.new(nil).tap(&:valid?).errors.full_messages
      f = SearchForm.new("a b")
      assert f.valid?
      assert_equal %w[a b], f.terms
    end

    test "a class body reads a class defined in a later file" do
      assert_equal "b", Generators::ATable::ALL[:b]::NAME
    end

    test "ActionMailer::Base's settings in an initializer" do
      assert_equal "shop.example.com", ENV["SMTP_DOMAIN"]
      assert_equal "starttls", ENV["SMTP_TLS"]
    end

    test "Rails.root.join(...).exist? and .read, a Pathname's methods" do
      assert Post.routes_file?
      assert_includes Post.routes_text, "resources :posts"
    end

    test "config.root is the app's directory" do
      assert_equal Dir.pwd, Rails.configuration.root.to_s
      assert_equal File.join(Dir.pwd, "tmp/cache"), "\#{Rails.configuration.root}/tmp/cache"
      assert Rails.configuration.root.join("app").to_s.end_with?("/app")
    end

    test "an enum of Strings: %w[...].index_by(&:itself)" do
      b = Badge.create!(kind: "gold")
      assert b.gold?
      assert_equal "silver", Badge.new.kind
      assert_equal "gold", Rusp::DB.execute("SELECT kind FROM badges WHERE id = ?", [b.id]).first["kind"]
    end

    test "a model's body reads another model's constant" do
      assert Post::TAG_FORMAT.match?("abc")
    end

    test "a plain class under a model's name" do
      assert_equal "HOT", Post::Headline.of(Post.new(title: "hot"))
    end

    test "define_method over a literal constant" do
      post = Post.new(title: "hot", body: "B")
      assert post.hot?
      assert_not post.cold?
      assert_equal "COLD: hot", post.cold_label
      Post.create!(title: "short", body: "B")
      assert_equal 1, Post.short.count
      assert_equal 0, Post.long.count
    end

    test "an association extension" do
      post = Post.create!(title: "T", body: "B")
      post.tags.tag_with("b", "a")
      assert_equal %w[a b], post.tags.names
      assert_equal 2, Tag.where(post_id: post.id).count
    end

    test "ActiveJob arguments: a record, a string and a keyword" do
      post = Post.create!(title: "a", body: "b")
      assert_enqueued_with(job: StampJob, args: [post, "x", { upcase: true }]) do
        StampJob.perform_later(post, "x", upcase: true)
      end
      perform_enqueued_jobs
      assert_equal "A-X", post.reload.title
      StampJob.perform_now(post, "y")
      assert_equal "A-X-y", post.reload.title
    end

    test "travel_to, travel, and back after the test" do
      travel_to Time.new(2030, 5, 6, 7, 8, 9) do
        assert_equal 2030, Time.now.year
        assert_equal 2030, Time.current.year
      end
      assert Time.now.year < 2030
      travel 3.days
      assert Time.now > Time.rusp_real_now + 2 * 86_400
    end

    test "delegate, try and ActiveSupport's conveniences in a plain class" do
      s = Summary.new(Post.new(title: "T", body: "b"))
      assert_equal "T and B", s.line
      assert_nil s.author_name
      assert_equal %w[A B], s.words
      assert_equal 2_097_152, Summary::LIMIT
      assert_equal 32, Rails.application.key_generator.generate_key("salt", 32).bytesize
      assert_equal "a, b, and c", %w[a b c].to_sentence
      assert_equal "hello-world", "Hello World!".parameterize
      assert "x".in?(%w[x y])
      assert_equal({ a: 1 }, { "a" => 1 }.symbolize_keys)
    end

    test "time and booleans as ActiveSupport has them" do
      assert 2.days.ago < Time.current
      assert 1.hour.from_now > Time.current
      assert_equal 1, Time.current.beginning_of_month.day
      assert_equal Date.today, Date.current
      assert_equal false, ActiveModel::Type::Boolean.new.cast(off_word)
    end

    private

    def off_word = "off"
  end
RUBY
write("test/integration/page_test.rb", <<~RUBY)
  require "test_helper"

  class PageTest < ActionDispatch::IntegrationTest
    test "helpers, blocks and the core conveniences render" do
      get "/page"
      assert_response :success
      assert_select "#banner", "Shop!"
      assert_select "p#sh", /HI Shop!/
      assert_select "p#heredoc", "a-b" # (a heredoc in an output tag)
      assert_select "p#stream turbo-stream[action=go_to][url=?] template", "/next"
      assert_select "p#sh span.badge", "new"
      assert_select "section.card[data-kind=note] h2", "Recent"
      assert_select "section.card div.body i", 2
      assert_select "a.ext[target=_blank][href=?]", "https://example.com"
      assert_select "a.ext span.sr-only", "(new tab)"
      assert_select "div.box", "<b>x</b>"
      assert_select "svg.icon[viewBox=?] path[d=?]", "0 0 20 20", "M4 10h12"
      assert_select "p#note em", "kept"
      assert_select "p#json", '{"a":[1,null],"b":"x"}'
      assert_select "p#time", "true 1 10"
      assert_select "a#mail[href*=?]", "subject=Hi%20there"
      assert_select "img#logo[src^=/assets/logo]"
      assert_select "form#contact-form[action=?]", "/contact"
      assert_select "input[name=?][value=?][data-role=email]", "contact[email]", "fixed@example.com"
      assert_select "input[type=hidden][name=?][value=no]", "contact[name]"
      assert_select "input.agree[type=checkbox][value=yes]"
      assert_select "button.send[type=submit] b", "now"
      assert_select "p#visits", "1" # (a concern that includes a compact Tracking::Counter)
    end

    test "a route helper an unused integration also defines is the app's" do
      get "/session/new"
      assert_response :success
      assert_select "form[action=?]", "/session"
      assert_select "a[href=?]", "/session/new"
      assert_select "form[action=?] input[type=submit][name=commit][value=?]", "/session", "Sign in"
      assert_select "input.s[type=submit][name=commit][value=Search]"
    end

    test "a controller beside a view component is pinned and served" do
      get "/page"
      assert_includes response.body, '"controllers/badge/badge_controller"'
      get "/assets/badge/badge_controller.js"
      assert_response :success
      assert_includes response.body, "export default class"
    end

    test "Avo's resources are the admin panel's, at mount_avo's path" do
      get "/backoffice/posts"
      assert_includes [302, 303, 401, 403], response.status # (the panel, closed to a visitor)
      get "/avo/posts"
      assert_response :missing
    end

    test "config.x settings set in an initializer" do
      assert_equal "EUR", Rails.application.config.x.payments.currency
      assert_equal false, Rails.configuration.x.signups_open
      assert_nil Rails.application.config.x.payments.fee
    end

    test "Rails.root is a Pathname and the helpers work outside a request" do
      assert_includes ConfigListing.names, "routes.rb"
      assert_equal "<b>hi</b>", ConfigListing.clean("<b>hi</b><script>x</script>").to_s
      assert Rusp::DB.table_exists?("shelves")
    end

    test "a settings object the test makes" do
      o = ActiveSupport::OrderedOptions.new
      o.CLIENT_ID = "abc"
      o.region = "eu"
      assert_equal "abc", o.CLIENT_ID
      assert_equal "eu", o[:region]
      assert_nil o.missing_one
    end

    test "a Hash in the session and params.fetch with a default" do
      post "/contact", params: { contact: { name: "A", email: "bad" } }
      assert_redirected_to "/page"
      follow_redirect!
      assert_select "p#errors", "email,name"
      assert_select "input[name=?][value=A]", "contact[name]"
      post "/contact"
      assert_redirected_to "/page"
    end
  end
RUBY

class RailsCodeTest < Minitest::Test
  def test_the_app_code_runs_unchanged
    out, st = rusp("test")
    assert st.success?, out
    assert_match " 0 failures, 0 errors, 0 skips", out
  end
end
