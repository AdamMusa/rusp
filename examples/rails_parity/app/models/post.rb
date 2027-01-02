class Post < ApplicationRecord
  belongs_to :author
  has_many :comments, dependent: :destroy
  validates :title, presence: true

  scope :published, -> { where(published: true) }
  scope :popular, ->(n) { where("views >= ?", n) }

  def self.titles
    pluck(:title)
  end
end
