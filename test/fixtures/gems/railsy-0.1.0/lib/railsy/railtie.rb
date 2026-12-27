require "rails/railtie"

module Railsy
  class Railtie < ::Rails::Railtie
    initializer "railsy.boot" do |app|
      Railsy.booted = "initializer ran"
      ActiveSupport.on_load(:action_controller) do
        Railsy.booted = "#{Railsy.booted}, hook ran#{self == ::ActionController::Base ? " on the controller base" : ""}"
        nil
      end
      ActiveSupport.on_load(:action_controller) do
        ActionController::Renderers.add :shout do |obj, options|
          render plain: "#{obj.to_s.upcase}!", status: options[:status] || 200
        end
      end
    end
  end
end
