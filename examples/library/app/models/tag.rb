class Tag < ApplicationRecord
  has_many :taggings, dependent: :delete_all
  has_many :books, through: :taggings
  validates :name, presence: true, uniqueness: true

  def to_s
    name.to_s
  end
end
