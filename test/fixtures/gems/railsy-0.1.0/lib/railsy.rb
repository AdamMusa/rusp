require "active_support"
require "active_support/core_ext/object/blank"
require_relative "railsy/version"
require_relative "railsy/greeting"
require_relative "railsy/current"
require "railsy/railtie" if defined?(Rails)

module Railsy
  @booted = "no"

  class << self
    attr_accessor :booted
  end

  def self.deprecator
    @deprecator ||= ActiveSupport::Deprecation.new(VERSION, "Railsy")
  end
end
