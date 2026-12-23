class Photo < ApplicationRecord
  has_one :entry, as: :entryable
end
