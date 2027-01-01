require "rails"
require_relative "railapi/configuration"
require_relative "railapi/controller"

module Railapi
  def self.configuration
    @configuration ||= Configuration.new
  end
end
