class Comment < ApplicationRecord
  belongs_to :post, counter_cache: true, inverse_of: :comments
  has_many :taggings, as: :taggable

  validates :body, presence: true
  validates :body, exclusion: { in: %w[spam], message: "%{value} is not allowed" }
end
