require_relative "mixnames/prop"

module Mixnames
  autoload :Later,
           "mixnames/later"

  module Loud
    def defaults
      super.merge(loud: true)
    end
  end

  class Config
    def self.defaults
      { loud: false }
    end
  end
end

Mixnames::Config.singleton_class.prepend(Mixnames::Loud)
Mixnames::Prop.include Comparable
