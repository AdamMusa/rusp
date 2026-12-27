module Railsy
  class Current < ActiveSupport::CurrentAttributes
    attribute :who, :seen
  end
end
