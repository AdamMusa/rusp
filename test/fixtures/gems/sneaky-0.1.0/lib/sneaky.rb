# A class macro whose define_method's value is the method's value: Spinel
# refuses it (the method would be found before the macro runs).
module Sneaky
  VERSION = "0.1.0"

  class Base
    def self.flag(v)
      # the define_method below is the method's value
      define_method(:flag) { v }
    end
  end

  class Sub < Base
    flag 1
  end
end
