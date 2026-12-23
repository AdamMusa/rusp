class Author < ApplicationRecord
  has_many :posts, -> { order(:id) }, dependent: :destroy, inverse_of: :author
  has_many :published_posts, -> { where(published: true) }, class_name: "Post"
  has_many :comments, through: :posts
  has_one :profile, dependent: :destroy
  has_one :avatar, through: :profile

  validates :name, presence: true, length: { in: 2..40 }
  validates :email, uniqueness: { case_sensitive: false }, allow_nil: true, email: true

  normalizes :email, with: ->(email) { email.strip.downcase }

  scope :ranked, -> { order(rank: :desc, id: :asc) }
  scope :named_like, ->(prefix) { where("name LIKE ?", prefix + "%") }

  def self.alphabetical
    order(:name)
  end

  def display_name
    "#{name} <#{email}>"
  end
end
