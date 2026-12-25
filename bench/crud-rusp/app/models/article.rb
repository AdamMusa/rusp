class Article < ApplicationRecord
  belongs_to :author
  validates :title, presence: true, length: { maximum: 200 }
end
