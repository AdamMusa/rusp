# `rusp convert` on an app whose users sign in with Devise
# (cli/convert_devise.rb): Rusp's own authentication takes Devise's place,
# at Devise's paths and route names, and the app's own tests, written for
# Devise, pass under `rusp test`:
#
# - `devise :database_authenticatable, ...` -> Rusp's User model, the
#   password length from Devise's initializer
# - encrypted_password -> password_digest (a migration): a user with a
#   Devise digest signs in with the same password
# - devise_for :users -> /users/sign_in, /users/sign_up, /users/password,
#   new_user_session_path, destroy_user_session_path, ...
# - authenticate_user!, user_signed_in?, current_user in actions and views
# - devise_parameter_sanitizer's sign-up keys -> the registrations controller
# - Devise's statuses (config.responder) and messages; the app's own
#   after_sign_in_path_for (with stored_location_for)
# - Devise::Test::IntegrationHelpers (sign_in users(:one), sign_out)
# - the app's own Devise sign-in page (and its shared partial) on Rusp's,
#   Devise's names mapped; its other Devise pages, gem, initializer and
#   locale left out; :lockable and the options of devise_for in CONVERSION.md
#
# Pagy, which Rusp's pagination replaces, is converted too: pagy(scope,
# limit:) -> scope.page(params[:page]).per(n), pagy_nav -> paginate; and
# ViewComponent's components (Rusp::Component, helpers., content); Avo's
# generated controllers left out; a config/ data file the code reads kept;
# the app's own settings (config.x) kept.
#
# Fluxpinel runs the tests (no Spinel compile).
#
#   ruby test/convert_devise_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "exe/rusp")
WORK = Dir.mktmpdir("rusp-convert-devise")
SRC = File.join(WORK, "memo-rails")
DEST = File.join(WORK, "memo")
ENV_RUSP = { "RUSP_SKIP_SPINEL_CHECK" => "1", "LANG" => "en_US.UTF-8", "RUSP_GEMS_PROBE_TIMEOUT" => "1" }.freeze
Minitest.after_run { FileUtils.rm_rf(WORK) }

# "password" with cost 4, as Devise's encryptor stores it (bcrypt)
DEVISE_DIGEST = "$2a$04$FM8BSsf4XdQSsqpsN3M6Mev8MwRsl8y224dXUgvzaXA5uZNMBtlTe"

def src(rel, text)
  path = File.join(SRC, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
end

src("Gemfile", <<~RUBY)
  source "https://rubygems.org"
  gem "rails", "~> 8.1.1"
  gem "sqlite3", ">= 2.1"
  gem "devise", "~> 4.9"
  gem "pagy", "~> 9.3"
  gem "avo", "~> 3.0"
  gem "view_component", "~> 3.0"
RUBY
src("config/application.rb", <<~RUBY)
  require_relative "boot"
  require "rails/all"
  Bundler.require(*Rails.groups)
  module MemoApp # (not Memo: the app has a Memo model, as Rails apps avoid)
    class Application < Rails::Application
      config.load_defaults 8.1
      config.x.memos.per_page = 2
    end
  end
RUBY
src("config/database.yml", "default: &default\n  adapter: sqlite3\ndevelopment:\n  <<: *default\n  database: storage/development.sqlite3\n" \
                           "test:\n  <<: *default\n  database: storage/test.sqlite3\n")
src("config/routes.rb", <<~RUBY)
  Rails.application.routes.draw do
    devise_for :users, path_names: { sign_in: "login" }
    resources :memos, only: [:index]
    authenticate :user, ->(u) { u.admin? } do
      mount_avo at: "/backoffice"
    end
    root "memos#index"
  end
RUBY
src("config/initializers/devise.rb", <<~RUBY)
  Devise.setup do |config|
    require "devise/orm/active_record"
    config.case_insensitive_keys = [:email]
    config.password_length = 6..128
    config.responder.error_status = :unprocessable_entity
    config.responder.redirect_status = :see_other
  end
RUBY
src("config/locales/devise.en.yml", "en:\n  devise:\n    sessions:\n      signed_in: \"Signed in successfully.\"\n")
src("app/models/application_record.rb", "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
src("app/models/user.rb", <<~RUBY)
  class User < ApplicationRecord
    # Include default devise modules.
    devise :database_authenticatable, :registerable,
           :recoverable, :rememberable, :validatable, :lockable

    def display_name
      name.to_s.empty? ? email : name
    end
  end
RUBY
src("app/controllers/application_controller.rb", <<~RUBY)
  class ApplicationController < ActionController::Base
    before_action :configure_permitted_parameters, if: :devise_controller?

    protected

    def configure_permitted_parameters
      devise_parameter_sanitizer.permit(:sign_up, keys: [:name])
    end

    def after_sign_in_path_for(resource)
      stored_location_for(resource) || memos_path
    end
  end
RUBY
src("app/controllers/memos_controller.rb", <<~RUBY)
  class MemosController < ApplicationController
    include Pagy::Backend
    before_action :authenticate_user!

    def index
      @who = current_user.display_name
      @pagy, @memos = pagy(Memo.order(:id), limit: 2)
    end
  end
RUBY
src("app/helpers/application_helper.rb", "module ApplicationHelper\n  include Pagy::Frontend\nend\n")
src("app/models/memo.rb", "class Memo < ApplicationRecord\n  def self.plans = JSON.parse(Rails.root.join(\"config/plans.json\").read)\nend\n")
src("config/plans.json", "{\"free\": 1}\n")
src("app/components/badge_component.rb", <<~RUBY)
  class BadgeComponent < ViewComponent::Base
    def initialize(label:)
      @label = label
    end

    def link = helpers.link_to(@label, "/memos", class: "badge-link")
  end
RUBY
src("app/components/badge_component.html.erb", "<span class=\"badge\"><%= link %> <%= content %></span>\n")
src("app/avo/resources/memo.rb", "class Avo::Resources::Memo < Avo::BaseResource\n  def fields\n    field :body, as: :text\n  end\nend\n")
src("app/controllers/avo/memos_controller.rb", "# generated by Avo\nclass Avo::MemosController < Avo::ResourcesController\nend\n")
src("db/migrate/20260101000001_create_memos.rb", "class CreateMemos < ActiveRecord::Migration[8.1]\n  def change\n    create_table :memos do |t|\n      t.string :body\n      t.timestamps\n    end\n  end\nend\n")
src("app/views/memos/index.html.erb", <<~ERB)
  <h1>Memos of <%= @who %></h1>
  <% @memos.each do |m| %><p class="memo"><%= m.body %></p><% end %>
  <p id="pages"><%= @pagy.page %>/<%= @pagy.pages %></p>
  <%= render BadgeComponent.new(label: "New") do %>inside<% end %>
  <%== pagy_nav(@pagy) if @pagy.pages > 1 %>
ERB
src("app/views/layouts/application.html.erb", <<~ERB)
  <!DOCTYPE html>
  <html><head><title>Memo</title></head><body>
  <% if user_signed_in? %>
    <p id="who"><%= current_user.email %></p>
    <%= button_to "Sign out", destroy_user_session_path, method: :delete %>
  <% else %>
    <%= link_to "Sign in", new_user_session_path, id: "sign-in" %>
    <%= link_to "Sign up", new_user_registration_path %>
  <% end %>
  <p id="alert"><%= flash[:alert] %></p>
  <%= yield %>
  </body></html>
ERB
src("app/views/devise/sessions/new.html.erb", <<~ERB)
  <h2>Log in</h2>
  <%= form_for(resource, as: resource_name, url: session_path(resource_name)) do |f| %>
    <%= f.email_field :email, autofocus: true %>
    <%= f.password_field :password %>
    <% if devise_mapping.rememberable? %><%= f.check_box :remember_me %><% end %>
    <%= f.submit "Log in" %>
  <% end %>
  <%= render "devise/shared/links" %>
ERB
src("app/views/devise/shared/_links.html.erb", <<~ERB)
  <%- if devise_mapping.registerable? && controller_name != "registrations" %>
    <%= link_to "Sign up", new_registration_path(resource_name), id: "links-sign-up" %>
  <% end %>
  <%- if devise_mapping.lockable? %><%= link_to "Unlock", new_unlock_path(resource_name) %><% end %>
ERB
src("app/views/devise/registrations/edit.html.erb", "<h2>Edit <%= resource_name.to_s.humanize %></h2>\n")
src("db/migrate/20260101000000_devise_create_users.rb", <<~RUBY)
  class DeviseCreateUsers < ActiveRecord::Migration[8.1]
    def change
      create_table :users do |t|
        t.string :email,              null: false, default: ""
        t.string :encrypted_password, null: false, default: ""
        t.string :reset_password_token
        t.datetime :reset_password_sent_at
        t.datetime :remember_created_at
        t.integer  :failed_attempts, default: 0, null: false
        t.datetime :locked_at
        t.string :name
        t.timestamps null: false
      end
      add_index :users, :email, unique: true
    end
  end
RUBY
src("test/test_helper.rb", <<~RUBY)
  ENV["RAILS_ENV"] ||= "test"
  require_relative "../config/environment"
  require "rails/test_help"

  class ActionDispatch::IntegrationTest
    include Devise::Test::IntegrationHelpers
  end

  module ActiveSupport
    class TestCase
      fixtures :all
    end
  end
RUBY
src("test/fixtures/users.yml", <<~YAML)
  one:
    email: one@example.com
    encrypted_password: "#{DEVISE_DIGEST}"
YAML
src("test/integration/memos_test.rb", <<~'RUBY')
  require "test_helper"

  class MemosTest < ActionDispatch::IntegrationTest
    test "a visitor is sent to sign in" do
      get memos_url
      assert_redirected_to new_user_session_path
      assert_equal "/users/sign_in", new_user_session_path
      get root_url
      assert_redirected_to "/users/sign_in"
    end

    test "sign_in from Devise's test helpers" do
      sign_in users(:one)
      get memos_url
      assert_response :success
      assert_select "h1", "Memos of one@example.com"
      assert_select "p#who", "one@example.com"
      sign_out :user
      get memos_url
      assert_response :redirect
    end

    test "the app's own Devise sign-in page, on Rusp's sign-in" do
      get new_user_session_path
      assert_response :success
      assert_select "h2", "Log in"
      assert_select "form[action=?] input[name=?]", "/users/sign_in", "user[email]"
      assert_select "input[name=?]", "user[remember_me]"
      assert_select "a#links-sign-up[href=?]", "/users/sign_up"
    end

    test "a Devise digest signs in with its password; a wrong one does not" do
      post user_session_path, params: { user: { email: "one@example.com", password: "nope" } }
      assert_response :unprocessable_entity
      assert_select "p#alert", "Invalid Email or password."
      assert_select "h2", "Log in"
      post user_session_path, params: { user: { email: "ONE@example.com", password: "password" } }
      assert_redirected_to "/memos" # (the app's after_sign_in_path_for)
      assert_response :see_other
      assert_equal "Signed in successfully.", flash[:notice]
      delete destroy_user_session_path
      assert_redirected_to "/"
      assert_equal "Signed out successfully.", flash[:notice]
    end

    test "a data file of config/ the app reads" do
      assert_equal 1, Memo.plans["free"]
      assert_equal 2, Rails.configuration.x.memos.per_page
    end

    test "Pagy's calls as Rusp's pagination" do
      %w[a b c].each { |b| Memo.create!(body: b) }
      sign_in users(:one)
      get memos_url(page: 2)
      assert_select "p.memo", 1
      assert_select "p.memo", "c"
      assert_select "p#pages", "2/2"
      assert_select "a[href*=?]", "page=1"
      assert_select "span.badge a.badge-link", "New" # (ViewComponent's component as Rusp's)
      assert_select "span.badge", /inside/
    end

    test "sign up with the sanitizer's extra key and Devise's password length" do
      assert_no_difference("User.count") do
        post user_registration_path, params: { user: { email: "cy@example.com", password: "12345", password_confirmation: "12345" } }
      end
      assert_response :unprocessable_entity
      assert_difference("User.count") do
        post user_registration_path, params: { user: { name: "Cy", email: "cy@example.com", password: "123456", password_confirmation: "123456" } }
      end
      assert_response :see_other
      assert_redirected_to "/memos" # (after_sign_up_path_for: after_sign_in_path_for)
      assert_equal "Welcome! You have signed up successfully.", flash[:notice]
      assert_equal "Cy", User.find_by(email: "cy@example.com").name
      get memos_url
      assert_select "h1", "Memos of Cy"
    end
  end
RUBY

OUT, STATUS = Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, "convert", SRC, DEST, "--no-check", chdir: WORK)

class ConvertDeviseTest < Minitest::Test
  def read(rel)
    File.read(File.join(DEST, rel))
  end

  def test_the_conversion
    assert STATUS.success?, OUT
    model = read("app/models/user.rb")
    assert_includes model, "include Rusp::SecurePassword"
    assert_includes model, "(minimum is 6 characters)\") if plain.length < 6"
    assert_includes model, "def display_name"
    refute_match(/^\s*devise\s+:/, model)
    mig = Dir.glob(File.join(DEST, "db/migrate/*_devise_users_to_rusp_authentication.rb")).first.to_s
    assert_includes File.read(mig), "rename_column :users, :encrypted_password, :password_digest"
    assert_empty Dir.glob(File.join(DEST, "db/migrate/*_create_users.rb")).reject { |f| f.include?("devise_create_users") }, "Rusp's users migration"
    refute_match(/^\s*gem "devise"/, read("Gemfile"))
    refute_match(/^\s*gem "pagy"/, read("Gemfile"))
    refute_match(/^\s*gem "avo"/, read("Gemfile"))
    assert_includes read("app/components/badge_component.rb"), "class BadgeComponent < Rusp::Component"
    refute File.exist?(File.join(DEST, "app/controllers/avo/memos_controller.rb")), "Avo's generated controller"
    assert_includes read("config/routes.rb"), 'mount Rusp::Admin => "/backoffice"'
    assert_includes read("app/controllers/memos_controller.rb"), "@memos = (Memo.order(:id)).page(params[:page]).per(2)"
    assert_includes read("config/application.rb"), "config.x.memos.per_page = 2"
    routes = read("config/routes.rb")
    refute_match(/^\s*devise_for/, routes)
    assert_includes routes, "as: \"new_user_session\""
    assert_includes read("test/test_helper.rb"), "include SignInHelpers"
    refute File.exist?(File.join(DEST, "config/initializers/devise.rb"))
    refute File.exist?(File.join(DEST, "config/locales/devise.en.yml"))
    assert_includes read("app/views/sessions/new.html.erb"), "form_for(@user, as: :user, url: user_session_path)"
    assert File.exist?(File.join(DEST, "app/views/devise/shared/_links.html.erb"))
    refute File.exist?(File.join(DEST, "app/views/devise/registrations/edit.html.erb"))
    refute File.exist?(File.join(DEST, "test/integration/authentication_test.rb")), "Rusp's own authentication test"
    report = read("CONVERSION.md")
    assert_includes report, "The app signed users in with Devise"
    assert_includes report, "Devise's :lockable"
    assert_includes report, "path_names:"
    assert_includes report, "app/views/devise/registrations/edit.html.erb"
    assert_includes report, "a controller of the Avo gem's"
  end

  def test_the_apps_tests_pass
    assert STATUS.success?, OUT
    out, st = Open3.capture2e(ENV_RUSP, RbConfig.ruby, RUSP, "test", chdir: DEST)
    assert st.success?, out
    assert_match "7 runs", out
    assert_match " 0 failures, 0 errors, 0 skips", out
  end
end
