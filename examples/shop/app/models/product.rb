class Product < ApplicationRecord
  belongs_to :category
  has_many :reviews, dependent: :destroy
  has_one_attached :image

  enum :status, [:draft, :published, :archived]
  searchable :name, :description
  paginates_per 20

  validates :name, presence: true, length: { maximum: 80 }
  validates :price, numericality: { greater_than_or_equal_to: 0 }

  scope :in_stock, -> { where("stock > 0") }
  scope :newest, -> { order(created_at: :desc) }
end
