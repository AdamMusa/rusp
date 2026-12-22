class Book < ApplicationRecord
  belongs_to :author, counter_cache: true, touch: true
  belongs_to :publisher, optional: true
  has_many :reviews, dependent: :destroy
  has_many :taggings, dependent: :delete_all
  has_many :tags, through: :taggings
  has_and_belongs_to_many :categories
  has_many :comments, as: :commentable, dependent: :destroy

  enum :status, [:draft, :published, :archived]
  searchable :title, :summary
  paginates_per 10

  validates :title, presence: true, length: { maximum: 120 }

  scope :recent, -> { order(created_at: :desc, id: :desc) }
  scope :longer_than, ->(n) { where("pages > ?", n) }
  scope :featured_first, lambda {
    order(featured: :desc)
  }
  scope :titled, -> do
    where.not(title: nil)
  end

  before_save :normalize_title
  after_save :explode_on_request
  after_create_commit :remember_commit

  def self.cheap(limit = 10)
    where("price < ?", limit)
  end

  # Commits seen by this process (after_commit fires only once the
  # outermost transaction commits).
  COMMITS = []

  private

  def normalize_title
    write_attribute("title", title.to_s.strip)
  end

  # For the transaction checks: an after_save that raises rolls back the save.
  def explode_on_request
    raise Facet::Error, "boom from after_save" if title == "explode"
  end

  def remember_commit
    COMMITS << id.to_i
  end
end
