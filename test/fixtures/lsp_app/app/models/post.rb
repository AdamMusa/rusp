class Post < ApplicationRecord
  belongs_to :author
  has_many :comments, dependent: :destroy
  validates :title, presence: true
  scope :published, -> { where(published: true).order(created_at: :desc) }

  def summary
    body.to_s[0, 80]
  end
end
