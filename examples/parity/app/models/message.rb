class Message < ApplicationRecord
  has_one :entry, as: :entryable
end
