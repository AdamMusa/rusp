module Railapi
  class Configuration
    DEFAULTS = {
      # the controller Railapi's own inherit from
      parent_controller: "::ApplicationController",
      version: nil
    }.freeze

    def parent_controller
      DEFAULTS[:parent_controller]
    end
  end
end
