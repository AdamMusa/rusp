# Alternative names for Rusp's application object and cable classes, so
# an app's existing files read as written (docs/migrating.md):
#
#   Rails.application.routes.draw do ... end      # config/routes.rb: Rusp.routes
#   class Application < Rails::Application         # config/application.rb: Rusp::Application
#   Rails.application.config / .configure / .credentials
#   Rails.env, Rails.root, Rails.logger            # Rusp.env, the app directory, Rusp.logger
#   module ApplicationCable
#     class Connection < ActionCable::Connection::Base   # Rusp::CableConnection
#       identified_by :current_user                       # an accessor, delegated to channels by rusp build
#     end
#     class Channel < ActionCable::Channel::Base         # Rusp::Channel
#     end
#   end
#
# Plain constant aliases and forwarding methods: nothing is defined at
# run time. (ActiveRecord::Base and ActionController::Base are in
# record/active_record.rb and controller/api.rb, ActiveJob::Base in
# jobs/jobs.rb, ActionMailer::Base in mailer/mailer.rb.)
module Rusp
  class Application
    # Rails.application.routes.draw do ... end
    def self.routes
      RoutesDrawer.new
    end

    def self.credentials
      Rusp.credentials
    end

    def self.env
      Rusp.env
    end

    def self.root
      AppRoot.new
    end
  end

  # What Application.routes answers: its draw is Rusp.routes.
  class RoutesDrawer
    def draw(&block)
      Rusp.routes(&block)
    end
  end

  # The app's directory (the working directory the binary runs in):
  # root.join("storage", "x") is a path String.
  class AppRoot
    def join(*parts)
      File.join(Dir.pwd, *parts.map { |p| p.to_s })
    end

    def to_s
      Dir.pwd
    end
  end

  class CableConnection
    # identified_by :current_user -- an accessor for each name; `rusp
    # build` gives the app's channels a reader that asks the connection.
    def self.identified_by(*names)
      names.each { |n| attr_accessor n }
    end
  end
end

module Rails
  Application = Rusp::Application

  def self.application
    Rusp::Application
  end

  # Rails.configuration: Rails.application.config
  def self.configuration
    Rusp::Application.config
  end

  def self.env
    Rusp.env
  end

  def self.root
    Rusp::AppRoot.new
  end

  def self.logger
    Rusp.logger
  end
end

module ActionCable
  module Connection
    Base = Rusp::CableConnection
  end

  module Channel
    Base = Rusp::Channel
  end

  def self.server
    ActionCableServer.new
  end

  # ActionCable.server.broadcast(stream, data): Rusp.broadcast.
  class ActionCableServer
    def broadcast(stream, data)
      Rusp.broadcast(stream.to_s, data)
    end
  end
end
