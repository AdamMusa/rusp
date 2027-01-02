# The application layout an existing app brings (docs/migrating.md), in
# one scratch app: generators write the conventional paths (and the base
# classes they need when missing); routes drawn through
# Rails.application.routes.draw; ApplicationRecord < ActiveRecord::Base
# with primary_abstract_class; ApplicationController <
# ActionController::Base; ApplicationJob, ApplicationMailer (its subclasses
# inherit `default from:`), ApplicationCable::Connection with identified_by
# and ApplicationCable::Channel; Rails.env / root / application; test
# classes under ActiveSupport::TestCase; all compiled and run by `rusp
# test`; a lib/tasks/*.rake task listed by `rusp tasks` and run by `rusp
# NAME`; `rusp destroy` undoing the generators. No ports.
#
#   ruby test/compat_feature_test.rb
require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "open3"

ROOT = File.expand_path("..", __dir__)
RUSP = File.join(ROOT, "bin/rusp")
WORK = Dir.mktmpdir("rusp-compat")
APP = File.join(WORK, "shop")
Minitest.after_run { FileUtils.rm_rf(WORK) }

def rusp(*args, dir: APP)
  Open3.capture2e({ "RUSP_SKIP_SPINEL_CHECK" => "1" }, RUSP, *args, chdir: dir)
end

def write(rel, text)
  path = File.join(APP, rel)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, text)
end

SPINEL = File.exist?(File.join(ROOT, "cli/config.rb")) ? File.read(File.join(ROOT, "cli/config.rb"))[/^SPINEL = "([^"]*)"/, 1].to_s : ""
READY = File.executable?(RUSP) && File.executable?(SPINEL)

if READY
  out, st = rusp("new", "shop", dir: WORK)
  raise "rusp new failed:\n#{out}" unless st.success?
  rusp("generate", "scaffold", "Note", "title:string", "body:text")
  rusp("generate", "controller", "Reports", "summary")
  rusp("generate", "mailer", "Orders", "confirmation")
  rusp("generate", "job", "Restock")
  rusp("generate", "channel", "Chat", "speak")
end

class CompatTest < Minitest::Test
  i_suck_and_my_tests_are_order_dependent!

  def setup
    skip "bin/rusp or Spinel missing (SPINEL=... cli/build.sh)" unless READY
  end

  def test_a_generators_write_the_conventional_paths
    %w[app/models/note.rb test/models/note_test.rb test/fixtures/notes.yml app/controllers/notes_controller.rb
       test/controllers/notes_controller_test.rb test/system/notes_test.rb
       app/controllers/reports_controller.rb app/views/reports/summary.html.erb test/controllers/reports_controller_test.rb
       app/mailers/application_mailer.rb app/mailers/orders_mailer.rb app/views/layouts/mailer.html.erb app/views/layouts/mailer.text.erb
       app/views/orders_mailer/confirmation.html.erb app/views/orders_mailer/confirmation.text.erb test/mailers/orders_mailer_test.rb
       app/jobs/application_job.rb app/jobs/restock_job.rb test/jobs/restock_job_test.rb
       app/channels/application_cable/connection.rb app/channels/application_cable/channel.rb app/channels/chat_channel.rb
       test/channels/chat_channel_test.rb].each { |f| assert File.exist?(File.join(APP, f)), f }
    assert_match "class Note < ApplicationRecord", File.read(File.join(APP, "app/models/note.rb"))
    assert_match "class OrdersMailer < ApplicationMailer", File.read(File.join(APP, "app/mailers/orders_mailer.rb"))
    assert_match "class ApplicationMailer < ActionMailer::Base", File.read(File.join(APP, "app/mailers/application_mailer.rb"))
    assert_match "class RestockJob < ApplicationJob", File.read(File.join(APP, "app/jobs/restock_job.rb"))
    assert_match "class ApplicationJob < ActiveJob::Base", File.read(File.join(APP, "app/jobs/application_job.rb"))
    assert_match "class ChatChannel < ApplicationCable::Channel", File.read(File.join(APP, "app/channels/chat_channel.rb"))
    assert_match "class Channel < ActionCable::Channel::Base", File.read(File.join(APP, "app/channels/application_cable/channel.rb"))
    assert_match "class NotesControllerTest < Rusp::IntegrationTest", File.read(File.join(APP, "test/controllers/notes_controller_test.rb"))
  end

  def test_b_the_alias_shapes_compile_and_run
    write("config/routes.rb", File.read(File.join(APP, "config/routes.rb")).sub("Rusp.routes do", "Rails.application.routes.draw do"))
    write("app/models/application_record.rb", "class ApplicationRecord < ActiveRecord::Base\n  primary_abstract_class\nend\n")
    write("app/controllers/application_controller.rb", "class ApplicationController < ActionController::Base\n  include Authentication\n  protect_from_forgery\nend\n") # (as rusp new writes it: its authentication tests run too)
    write("app/mailers/application_mailer.rb", "class ApplicationMailer < ActionMailer::Base\n  default from: \"shop@example.com\"\n  layout \"mailer\"\nend\n")
    write("app/channels/application_cable/connection.rb", <<~RUBY)
      module ApplicationCable
        class Connection < ActionCable::Connection::Base
          identified_by :current_user

          def connect
            self.current_user = cookies.signed["user"] || reject_unauthorized_connection
          end
        end
      end
    RUBY
    write("app/channels/chat_channel.rb", <<~RUBY)
      class ChatChannel < ApplicationCable::Channel
        def subscribed
          stream_from "chat"
        end

        def speak(data)
          ActionCable.server.broadcast("chat", { "from" => current_user.to_s, "body" => data["body"].to_s })
        end
      end
    RUBY
    # config/application.rb as an existing app writes its class line
    app_rb = File.join(APP, "config/application.rb")
    File.write(app_rb, File.read(app_rb).sub("class Application < Rusp::Application", "class Application < Rails::Application"))
    write("test/models/compat_test.rb", <<~RUBY)
      class CompatTest < ActiveSupport::TestCase
        test "application names" do
          assert Rails.env.test?
          assert_equal File.join(Dir.pwd, "storage"), Rails.root.join("storage")
          assert_equal Rusp::Application, Rails.application
          assert Shop::Application.new.is_a?(Rusp::Application)
        end

        test "cable names" do
          conn = ApplicationCable::Connection.new
          conn.current_user = "Ada"
          assert_equal "Ada", conn.current_user
          assert ChatChannel.new.is_a?(Rusp::Channel)
        end

        test "a mailer inherits ApplicationMailer's default from" do
          assert_equal "shop@example.com", OrdersMailer.confirmation("a@example.com").from
        end

        test "job base" do
          assert RestockJob.new.is_a?(Rusp::Job)
        end
      end
    RUBY
    out, st = rusp("test")
    assert st.success?, out
    assert_match(/(\d+) runs, \d+ assertions, 0 failures, 0 errors/, out)
    assert_operator out[/(\d+) runs/, 1].to_i, :>=, 15
    channels = File.read(File.join(APP, "tmp/rusp/channels.rb"))
    assert_match "when \"ChatChannel\" then ChatChannel.new", channels
    assert_match "Rusp.cable_connection { ApplicationCable::Connection.new }", channels
    assert_match "def current_user", channels # identified_by, readable in every channel
  end

  def test_c_rake_tasks
    write("lib/tasks/shop.rake", <<~RUBY)
      PREFIX = "notes"

      def label(n)
        "\#{PREFIX}: \#{n}"
      end

      namespace :shop do
        desc "Counts the notes"
        task count: :environment do
          puts label(Note.count) + " (\#{Rails.env})"
        end

        desc "Adds a note, then counts"
        task :add do
          Note.create!(title: "From a task", body: "x")
          Rake::Task["shop:count"].invoke
        end

        task all: [:add, :count]
      end
    RUBY
    out, st = rusp("tasks")
    assert st.success?, out
    assert_match(/rusp shop:count\s+# Counts the notes/, out)
    assert_match(/rusp shop:add\s+# Adds a note, then counts/, out)
    assert_match "rusp shop:all", out
    out, st = rusp("db:migrate")
    assert st.success?, out
    out, st = rusp("shop:all")
    assert st.success?, out
    assert_match "notes: 1 (development)", out
    assert_equal 1, out.scan("notes: ").size, "a task runs once, however many tasks need it"
    out, st = rusp("task", "nothing:here")
    refute st.success?
    assert_match "no task nothing:here", out
  end

  def test_d_destroy_mirrors_the_generators
    rusp("destroy", "mailer", "Orders")
    rusp("destroy", "job", "Restock")
    rusp("destroy", "channel", "Chat")
    rusp("destroy", "controller", "Reports")
    rusp("destroy", "scaffold", "Note")
    %w[app/mailers/orders_mailer.rb app/views/orders_mailer/confirmation.html.erb test/mailers/orders_mailer_test.rb
       app/jobs/restock_job.rb test/jobs/restock_job_test.rb app/channels/chat_channel.rb test/channels/chat_channel_test.rb
       app/controllers/reports_controller.rb test/controllers/reports_controller_test.rb
       app/models/note.rb test/controllers/notes_controller_test.rb test/system/notes_test.rb].each do |f|
      refute File.exist?(File.join(APP, f)), f
    end
    # the shared base classes stay
    %w[app/mailers/application_mailer.rb app/jobs/application_job.rb app/channels/application_cable/channel.rb].each do |f|
      assert File.exist?(File.join(APP, f)), f
    end
  end
end
