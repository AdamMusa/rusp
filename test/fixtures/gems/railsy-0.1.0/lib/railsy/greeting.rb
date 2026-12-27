module Railsy
  module Greeting
    extend ActiveSupport::Concern

    included do
      def railsy_greeting
        "hello from #{self.class.name.underscore}"
      end
    end

    def railsy_blank?(value)
      value.blank? ? "blank" : "present"
    end
  end
end
