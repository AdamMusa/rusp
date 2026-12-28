module Hooky
  class Railtie < ::Rails::Railtie
    initializer "hooky.controller" do
      ActiveSupport.on_load(:action_controller) do
        include Controller
      end
    end
  end
end
