require "tinyc/tinyc"

module Tinyc
  VERSION = "0.1.0"

  def self.sum(list)
    list.reduce(0) { |acc, x| add(acc, x) }
  end
end
