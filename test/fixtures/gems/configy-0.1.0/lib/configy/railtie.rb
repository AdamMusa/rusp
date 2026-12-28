require "rails/railtie"

module Configy
  class Railtie < ::Rails::Railtie
    config.configy = ActiveSupport::OrderedOptions.new
    config.configy.greeting = "hello"

    initializer "configy.name" do |app|
      app.config.configy.name = "configy"
      nil
    end
  end
end
