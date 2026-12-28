class Note < ApplicationRecord
  validates :title, presence: true
  validates :title, length: { minimum: 3 }
end
