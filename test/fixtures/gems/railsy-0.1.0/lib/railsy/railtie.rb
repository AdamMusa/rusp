require "rails/railtie"

module Railsy
  class Railtie < ::Rails::Railtie
    initializer "railsy.boot" do |app|
      Railsy.booted = "initializer ran"
      ActiveSupport.on_load(:action_controller) do
        Railsy.booted = "#{Railsy.booted}, hook ran on #{name}"
      end
    end
  end
end
