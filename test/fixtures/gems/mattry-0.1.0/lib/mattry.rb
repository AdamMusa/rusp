require "active_support"

module Mattry
  mattr_accessor :greeting, default: "hi"
  mattr_reader :name, instance_reader: false
  @@name = "mattry"

  def self.text
    "#{greeting} from #{name}"
  end
end
