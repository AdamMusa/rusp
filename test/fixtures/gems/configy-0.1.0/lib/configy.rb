require "active_support"
require "configy/railtie" if defined?(Rails)

module Configy
  def self.greeting
    opts = Rails.configuration.configy
    "#{opts.greeting}, #{opts.name!} (#{opts.missing.inspect})"
  end
end
