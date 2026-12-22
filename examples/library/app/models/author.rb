class Author < ApplicationRecord
  has_many :books, dependent: :destroy
  has_many :reviews, through: :books
  has_many :tags, through: :books
  has_many :comments, as: :commentable, dependent: :delete_all
  validates :name, presence: true

  scope :prolific, -> { where("books_count >= ?", 2) }
  scope :named, ->(prefix) { where("name LIKE ?", prefix + "%") }

  def self.alphabetical
    order(:name)
  end
end
