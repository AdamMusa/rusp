module Hooky
  module Controller
    def hooky_greeting
      "hooked into #{self.class.name}"
    end
  end
end
