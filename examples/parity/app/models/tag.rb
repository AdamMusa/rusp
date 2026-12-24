class Tag < ApplicationRecord
  has_many :taggings
  has_many :posts, through: :taggings, source: :taggable, source_type: "Post"
  validates :name, presence: true, uniqueness: true

  # A relation site (Facet::RelationSite): built once, copied per tag.
  def newest_taggings(n = 2)
    taggings.order(id: :desc).limit(n)
  end
end
