module Hooky
  module Controller
    extend ActiveSupport::Concern

    included do
      before_action :hooky_mark
    end

    def hooky_greeting
      "hooked into #{self.class.name}#{@hooky_mark}"
    end

    def hooky_mark
      @hooky_mark = ", marked by its before_action"
    end
  end
end
