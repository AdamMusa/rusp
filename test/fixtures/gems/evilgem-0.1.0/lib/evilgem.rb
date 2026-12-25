require "evilgem/dsl"

module Evilgem
  def self.calc(expr)
    eval(expr)
  end

  def self.count_strings
    ObjectSpace.each_object(String).count
  end

  def self.plugin(name)
    require "evilgem/plugins/#{name}"
  end
end
