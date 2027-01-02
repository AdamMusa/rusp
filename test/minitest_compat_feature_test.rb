# Minitest-style tests under `rusp test`, unchanged: a scaffolded app whose
# test/ is replaced by the files an existing app has -- a test_helper that
# reopens ActiveSupport::TestCase (fixtures :all, parallelize), model tests
# (setup blocks, `test "..." do`, assert_difference with strings,
# assert_changes, assert_operator / assert_predicate / assert_respond_to
# with Symbols, assert_enqueued_jobs, assert_raises), the generated
# controller test of an existing app's scaffold (URL helpers, posts(:one))
# and integration tests with assert_select, `as: :json` and `xhr: true`
# requests read by request.headers["Accept"], ActiveModel::Type::Boolean,
# a model with turbo-rails' broadcasts_to, a controller concern
# (ActiveSupport::Concern) under the db tasks.
# Also: path:line, -n, --seed
# (the same order for the same seed), and gem "minitest" in the Gemfile's
# test group, provided by Rusp. One compile of the test binary.
#
#   ruby test/minitest_compat_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-minitest")
APP = File.join(WORK, "blog")
ENV_RUSP = { "RUSP_SKIP_SPINEL_CHECK" => "1" }.freeze
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, dir: APP)
  Open3.capture2e(ENV_RUSP, RUSP, *args, chdir: dir)
end

def write(rel, src)
  path = File.join(APP, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, src)
end

if File.executable?(RUSP)
  out, st = rusp("new", "blog", dir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
  NEW_GEMFILE = File.read(File.join(APP, "Gemfile"))
  [%w[generate scaffold Post title:string body:text], %w[generate job Notify]].each do |a|
    out, st = rusp(*a)
    raise "rusp #{a.join(" ")} failed:\n#{out}" unless st.success?
  end
  FileUtils.rm_rf(File.join(APP, "test"))
  write("test/test_helper.rb", <<~RUBY)
    ENV["RAILS_ENV"] ||= "test"
    require_relative "../config/environment"
    require "rails/test_help"

    module ActiveSupport
      class TestCase
        # Run tests in parallel with specified workers
        parallelize(workers: :number_of_processors)

        # Set up all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
        fixtures :all

        def new_post(title = "Fresh")
          Post.new(title: title, body: "b")
        end
      end
    end
  RUBY
  write("test/fixtures/posts.yml", <<~YAML)
    one:
      title: MyString
      body: MyText

    two:
      title: MyString
      body: MyText
  YAML
  write("test/models/post_test.rb", <<~RUBY)
    require "test_helper"

    class PostTest < ActiveSupport::TestCase
      setup do
        @post = posts(:one)
      end

      teardown do
        @post = nil
      end

      test "fixtures load" do
        assert_equal 2, Post.count
        assert_not_nil @post
        assert_kind_of Post, @post
        assert_instance_of Post, @post
        assert_equal "MyString", @post.title
      end

      test "title is required" do
        assert_not new_post("").valid?
        assert_predicate @post, :valid?
        refute_predicate new_post(""), :valid?
        assert_operator Post.count, :>=, 2
        assert_respond_to @post, :title
        assert_in_delta 1.0, 1.0004, 0.001
        assert_match(/My/, @post.title)
        assert_no_match(/Nope/, @post.title)
      end

      test "creating and changing" do
        assert_difference "Post.count", 1 do
          new_post.save!
        end
        assert_difference ["Post.count", "Post.where(title: 'Two').count"], 1 do
          Post.create!(title: "Two", body: "b")
        end
        assert_no_difference("Post.count") { new_post("").save }
        assert_changes "@post.reload.title", from: "MyString", to: "Changed" do
          @post.update!(title: "Changed")
        end
        assert_no_changes "@post.reload.title" do
          @post.reload
        end
      end

      test "jobs and errors" do
        assert_enqueued_jobs 1 do
          NotifyJob.perform_later("id" => 1)
        end
        assert_no_enqueued_jobs { Post.count }
        assert_raises(ActiveRecord::RecordNotFound) { Post.find(0) }
      end

      test "a model with broadcasts_to saves, updates and destroys" do
        post = Post.create!(title: "T", body: "B")
        post.update!(title: "U")
        post.destroy
        assert_equal 0, Post.where(title: "U").count
      end

      test "boolean casts as ActiveModel's" do
        b = ActiveModel::Type::Boolean.new
        assert_equal false, b.cast("0")
        assert_equal false, b.cast("OFF")
        assert_equal false, b.cast(0)
        assert_equal true, b.cast("1")
        assert_equal true, b.cast("yes")
        assert_nil b.cast("")
        assert_nil ActiveRecord::Type::Boolean.new.cast(nil)
      end
    end
  RUBY
  # turbo-rails' broadcasts_to on the model, a partial for it, and a
  # controller concern written as Rails writes one
  post_rb = File.read(File.join(APP, "app/models/post.rb"))
  File.write(File.join(APP, "app/models/post.rb"), post_rb.sub(/^(class Post\b.*\n)/) { "#{$1}  broadcasts_to ->(post) { \"posts\" }, inserts_by: :prepend\n" })
  write("app/views/posts/_post.html.erb", "<div id=\"<%= dom_id post %>\"><%= post.title %></div>\n")
  write("app/controllers/concerns/trackable.rb", <<~RUBY)
    module Trackable
      extend ActiveSupport::Concern

      included do
        before_action :track
      end

      private

      def track
        @tracked = true
      end
    end
  RUBY
  ctrl = File.read(File.join(APP, "app/controllers/posts_controller.rb"))
  File.write(File.join(APP, "app/controllers/posts_controller.rb"), ctrl.sub(/^(class PostsController\b.*\n)/) { "#{$1}  include Trackable\n" })
  write("app/controllers/echo_controller.rb", <<~RUBY)
    class EchoController < ApplicationController
      def show
        render json: { "path" => request.path, "accept" => request.headers["Accept"].to_s,
                       "xhr" => request.headers["X-Requested-With"].to_s, "title" => params[:title].to_s }
      end
    end
  RUBY
  routes = File.read(File.join(APP, "config/routes.rb"))
  File.write(File.join(APP, "config/routes.rb"), routes.sub(/\A(.*?routes\.draw do\n|.*?Rusp\.routes do\n)/m) { "#{$1}  get \"echo\" => \"echo#show\"\n  post \"echo\" => \"echo#show\"\n" })
  write("test/integration/api_test.rb", <<~RUBY)
    require "test_helper"

    class ApiTest < ActionDispatch::IntegrationTest
      test "as: :json adds the format and Accept, and sends the params as JSON" do
        post "/echo", params: { title: "Hi" }, as: :json
        assert_response :success
        got = JSON.parse(response.body)
        assert_equal "/echo.json", got["path"]
        assert_equal "application/json", got["accept"]
        assert_equal "Hi", got["title"]
        get "/echo?title=Q", as: :json
        assert_equal "/echo.json", JSON.parse(response.body)["path"]
        assert_equal "Q", JSON.parse(response.body)["title"]
      end

      test "xhr: true marks the request" do
        get "/echo", xhr: true
        assert_equal "XMLHttpRequest", JSON.parse(response.body)["xhr"]
      end
    end
  RUBY
  write("test/controllers/posts_controller_test.rb", <<~RUBY)
    require "test_helper"

    class PostsControllerTest < ActionDispatch::IntegrationTest
      setup do
        @post = posts(:one)
      end

      test "should get index" do
        get posts_url
        assert_response :success
      end

      test "should get new" do
        get new_post_url
        assert_response :success
      end

      test "should create post" do
        assert_difference("Post.count") do
          post posts_url, params: { post: { body: @post.body, title: @post.title } }
        end

        assert_redirected_to post_url(Post.last)
      end

      test "should show post" do
        get post_url(@post)
        assert_response :success
      end

      test "should get edit" do
        get edit_post_url(@post)
        assert_response :success
      end

      test "should update post" do
        patch post_url(@post), params: { post: { body: @post.body, title: @post.title } }
        assert_redirected_to post_url(@post)
      end

      test "should destroy post" do
        assert_difference("Post.count", -1) do
          delete post_url(@post)
        end

        assert_redirected_to posts_url
      end
    end
  RUBY
  write("test/integration/browsing_test.rb", <<~RUBY)
    require "test_helper"

    class BrowsingTest < ActionDispatch::IntegrationTest
      test "index lists the posts" do
        get "/posts"
        assert_select "h1", "Posts"
        assert_select "h1", count: 1
        assert_select "table tbody tr", 2
        assert_select "tbody > tr > td", text: "MyText", minimum: 2
        assert_select "a[href='/posts/new']"
        assert_select "div.header a.button", "New post"
        assert_select "form#nope", false
      end

      test "the form names its fields" do
        get "/posts/new"
        assert_select "form input[name='post[title]']", 1
        assert_dom "textarea[name='post[body]']"
      end
    end
  RUBY
end

class MinitestCompatTest < Minitest::Test
  def setup
    skip "bin/rusp is not built (SPINEL=... cli/build.sh)" unless File.executable?(RUSP)
  end

  def test_a_the_tests_run_unchanged
    out, st = rusp("test")
    assert st.success?, out
    assert_match(/Run options: --seed \d+/, out)
    assert_match "17 runs, ", out # (its own: it replaces test/, the authentication tests rusp new writes included)
    assert_match " 0 failures, 0 errors, 0 skips", out
  end

  # the db tasks load the controllers' concerns: ActiveSupport::Concern is there
  def test_a2_db_tasks_with_a_concern
    out, st = rusp("db:migrate")
    assert st.success?, out
  end

  def test_b_line_name_and_seed
    out, st = rusp("test", "test/models/post_test.rb:20")
    assert st.success?, out
    assert_match "1 runs, ", out
    out, st = rusp("test", "-n", "/should_(get|show)/")
    assert st.success?, out
    assert_match "4 runs, ", out
    a, = rusp("test", "--seed", "42", "-v")
    b, = rusp("test", "--seed", "42", "-v")
    order = ->(o) { o.scan(/^(\w+#test_\w+) = /).flatten }
    assert_equal 17, order.call(a).size, a
    assert_equal order.call(a), order.call(b)
    c, = rusp("test", "--seed", "7", "-v")
    refute_equal order.call(a), order.call(c)
  end

  def test_c_minitest_in_the_gemfile_is_provided_by_rusp
    assert_match "group :test do\n  gem \"minitest\"", NEW_GEMFILE
    out, = rusp("gems:check", "--fast")
    assert_match "ok       minitest [test]: provided by Rusp: rusp test runs Minitest tests", out
  end
end
