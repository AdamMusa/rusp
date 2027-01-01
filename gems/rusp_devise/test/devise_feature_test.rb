# rusp_devise (gems/rusp_devise): an app written for Devise, unchanged,
# under `rusp test`: gem "devise" in the Gemfile, the users table Devise's
# generator writes, `devise :database_authenticatable, :registerable,
# :recoverable, :rememberable, :validatable`, `devise_for :users`, a
# controller behind `before_action :authenticate_user!` with the sign-up
# parameters permitted in ApplicationController, the initializer Devise
# writes (with `require "devise/orm/active_record"`), and tests that use
# Devise::Test::IntegrationHelpers and walk the flows: sign up, a wrong
# password, sign in, sign out, the reset-password mail and the reset.
#
# Fluxpinel runs the tests (no Spinel compile).
#
#   ruby gems/rusp_devise/test/devise_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("../../..", __dir__)
RUSP = File.join(ROOT, "exe/rusp")
WORK = Dir.mktmpdir("rusp-devise")
APP = File.join(WORK, "notes")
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

out, st = rusp("new", "notes", "--skip-auth", dir: WORK)
raise "rusp new failed:\n#{out}" unless st.success?
out, st = rusp("generate", "scaffold", "Note", "title:string", "user:references")
raise "rusp generate failed:\n#{out}" unless st.success?
File.write(File.join(APP, "Gemfile"), File.read(File.join(APP, "Gemfile")) + "\ngem \"devise\", \"~> 4.9\"\n")

write("db/migrate/20260101000000_devise_create_users.rb", <<~RUBY)
  class DeviseCreateUsers < ActiveRecord::Migration[8.1]
    def change
      create_table :users do |t|
        t.string :name
        t.string :email,              null: false, default: ""
        t.string :encrypted_password, null: false, default: ""
        t.string   :reset_password_token
        t.datetime :reset_password_sent_at
        t.datetime :remember_created_at
        t.timestamps null: false
      end
      add_index :users, :email,                unique: true
      add_index :users, :reset_password_token, unique: true
    end
  end
RUBY
notes = Dir.glob(File.join(APP, "db/migrate/*_create_notes.rb")).first
File.rename(notes, File.join(APP, "db/migrate/20260101000001_create_notes.rb"))
write("app/models/user.rb", <<~RUBY)
  class User < ApplicationRecord
    # Include default devise modules.
    devise :database_authenticatable, :registerable,
           :recoverable, :rememberable, :validatable
    has_many :notes, dependent: :destroy
  end
RUBY
write("config/initializers/devise.rb", <<~RUBY)
  Devise.setup do |config|
    config.mailer_sender = "please-change-me@example.com"
    require "devise/orm/active_record"
    config.case_insensitive_keys = [:email]
    config.strip_whitespace_keys = [:email]
    config.skip_session_storage = [:http_auth]
    config.stretches = Rails.env.test? ? 1 : 12
    config.reconfirmable = true
    config.expire_all_remember_me_on_sign_out = true
    config.password_length = 6..128
    config.email_regexp = /\\A[^@\\s]+@[^@\\s]+\\z/
    config.reset_password_within = 6.hours
    config.sign_out_via = :delete
    config.responder.error_status = :unprocessable_entity
    config.responder.redirect_status = :see_other
  end
RUBY
ctrl = File.read(File.join(APP, "app/controllers/application_controller.rb"))
File.write(File.join(APP, "app/controllers/application_controller.rb"), ctrl.sub(/^end\s*\z/, <<~RUBY))
    before_action :configure_permitted_parameters, if: :devise_controller?

    protected

    def configure_permitted_parameters
      devise_parameter_sanitizer.permit(:sign_up, keys: [:name])
    end
  end
RUBY
nc = File.read(File.join(APP, "app/controllers/notes_controller.rb"))
File.write(File.join(APP, "app/controllers/notes_controller.rb"), nc.sub(/^(class NotesController\b.*\n)/) { "#{$1}  before_action :authenticate_user!\n" })
routes = File.read(File.join(APP, "config/routes.rb"))
File.write(File.join(APP, "config/routes.rb"), routes.sub(/^(Rusp\.routes do\n|Rails\.application\.routes\.draw do\n)/) { "#{$1}  devise_for :users\n  root \"notes#index\"\n" })
FileUtils.rm_rf(File.join(APP, "test"))
write("test/test_helper.rb", <<~RUBY)
  ENV["RAILS_ENV"] ||= "test"
  require_relative "../config/environment"
  require "rails/test_help"

  class ActionDispatch::IntegrationTest
    include Devise::Test::IntegrationHelpers
  end
RUBY
write("test/fixtures/users.yml", <<~YAML)
  ann:
    name: Ann
    email: ann@example.com
YAML
write("test/integration/devise_flows_test.rb", <<~RUBY)
  require "test_helper"

  class DeviseFlowsTest < ActionDispatch::IntegrationTest
    test "a page behind authenticate_user! sends a visitor to sign in, then back" do
      get "/notes"
      assert_redirected_to "/users/sign_in"
      assert_response :found
      assert_equal "You need to sign in or sign up before continuing.", flash[:alert]
      User.create!(email: "bob@example.com", password: "secret12", password_confirmation: "secret12")
      post "/users/sign_in", params: { user: { email: " BOB@example.com ", password: "secret12" } }
      assert_redirected_to "/notes"
      assert_response :see_other
      assert_equal "Signed in successfully.", flash[:notice]
      get "/notes"
      assert_response :success
    end

    test "sign up with the permitted extra field, then sign out" do
      get "/users/sign_up"
      assert_response :success
      assert_select "form[action=?] input[name=?]", "/users", "user[password_confirmation]"
      assert_difference("User.count") do
        post "/users", params: { user: { name: "Cy", email: "cy@example.com", password: "secret12", password_confirmation: "secret12" } }
      end
      assert_redirected_to "/"
      assert_response :see_other
      assert_equal "Welcome! You have signed up successfully.", flash[:notice]
      assert_equal "Cy", User.find_by(email: "cy@example.com").name
      delete "/users/sign_out"
      assert_redirected_to "/"
      get "/notes"
      assert_redirected_to "/users/sign_in"
    end

    test "validatable: a bad sign-up shows the errors" do
      assert_no_difference("User.count") do
        post "/users", params: { user: { email: "nope", password: "123", password_confirmation: "456" } }
      end
      assert_response :unprocessable_entity
      assert_select "#error_explanation li", /Email is invalid/
      assert_select "#error_explanation li", /Password is too short/
      assert_select "#error_explanation li", /Password confirmation doesn't match/
    end

    test "a wrong password is refused" do
      User.create!(email: "dee@example.com", password: "secret12", password_confirmation: "secret12")
      post "/users/sign_in", params: { user: { email: "dee@example.com", password: "wrong" } }
      assert_response :unprocessable_entity
      assert_select "form input[name=?][value=?]", "user[email]", "dee@example.com"
      assert_match "Invalid Email or password.", response.body
    end

    test "the reset-password mail and the reset" do
      u = User.create!(email: "eve@example.com", password: "secret12", password_confirmation: "secret12")
      assert_emails 1 do
        post "/users/password", params: { user: { email: "eve@example.com" } }
      end
      assert_redirected_to "/users/sign_in"
      token = ActionMailer::Base.deliveries.last.body.to_s[/reset_password_token=([\\w-]+)/, 1]
      assert token
      get "/users/password/edit?reset_password_token=\#{token}"
      assert_response :success
      put "/users/password", params: { user: { reset_password_token: token, password: "newpass99", password_confirmation: "newpass99" } }
      assert_redirected_to "/"
      assert u.reload.valid_password?("newpass99")
    end

    test "sign_in from the test helpers" do
      sign_in users(:ann)
      get "/notes"
      assert_response :success
      sign_out :user
      get "/notes"
      assert_redirected_to "/users/sign_in"
    end
  end
RUBY

class DeviseFeatureTest < Minitest::Test
  def test_a_devise_app_runs_unchanged
    out, st = rusp("test")
    assert st.success?, out
    assert_match "6 runs, ", out
    assert_match " 0 failures, 0 errors, 0 skips", out
  end
end
