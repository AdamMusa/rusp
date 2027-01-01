# average answers a BigDecimal (Post.average(:views) -> 0.925e1;
# grouped: { 1 => 0.125e2 }). `rusp build` adds this file, after
# `require "bigdecimal"` (Spinel's package), to an app whose code calls
# average; `rusp console` always has it.
module Rusp
  class Relation
    def self.average_value(v)
      v.nil? ? nil : BigDecimal(v.to_s)
    end
  end
end

# In JSON a BigDecimal is its digits as a String ({"average":"9.25"};
# null when it is not finite): a Float would lose the precision.
class BigDecimal
  def as_json(*_o)
    finite? ? to_s("F") : nil
  end

  def to_json(*_o)
    finite? ? "\"" + to_s("F") + "\"" : "null"
  end
end
