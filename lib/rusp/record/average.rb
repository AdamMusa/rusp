# average answers a BigDecimal, as Rails does (Post.average(:views) ->
# 0.925e1; grouped: { 1 => 0.125e2 }). `rusp build` adds this file, and
# Spinel's bigdecimal package, to an app whose code calls average;
# `rusp console` always has it.
require "bigdecimal"

module Rusp
  class Relation
    def self.average_value(v)
      v.nil? ? nil : BigDecimal(v.to_s)
    end
  end
end
