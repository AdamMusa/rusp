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
# - a partial whose name is not a Ruby name (_404.html.erb)
# - an association extension (has_many :tags do def tag_with(*names) ... end end)
# - a concern that includes another, defined compactly (module Tracking::Counter)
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
routes = File.read(File.join(APP, "config/routes.rb"))
File.write(File.join(APP, "config/routes.rb"), routes.sub(/^(Rusp\.routes do\n|Rails\.application\.routes\.draw do\n)/) { "#{$1}  get \"page\" => \"pages#show\"\n  post \"contact\" => \"pages#contact\"\n  mount_avo at: \"/backoffice\"\n" })
write("test/models/contact_test.rb", <<~RUBY)
  require "test_helper"

  class ContactTest < ActiveSupport::TestCase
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

    test "an association extension" do
      post = Post.create!(title: "T", body: "B")
      post.tags.tag_with("b", "a")
      assert_equal %w[a b], post.tags.names
      assert_equal 2, Tag.where(post_id: post.id).count
    end

    test "time and booleans as ActiveSupport has them" do
      assert 2.days.ago < Time.current
      assert 1.hour.from_now > Time.current
      assert_equal 1, Time.current.beginning_of_month.day
      assert_equal Date.today, Date.current
      assert_equal false, ActiveModel::Type::Boolean.new.cast("off")
    end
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

    test "Avo's resources are the admin panel's, at mount_avo's path" do
      get "/backoffice/posts"
      assert_includes [302, 303, 401, 403], response.status # (the panel, closed to a visitor)
      get "/avo/posts"
      assert_response :missing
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
