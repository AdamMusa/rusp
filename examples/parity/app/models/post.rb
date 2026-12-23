class Post < ApplicationRecord
  belongs_to :author, counter_cache: true, touch: true
  has_many :comments, dependent: :destroy, inverse_of: :post
  has_many :approved_comments, -> { where(approved: true) }, class_name: "Comment"
  has_many :taggings, as: :taggable, dependent: :destroy
  has_many :tags, through: :taggings
  has_one :latest_comment, -> { order(id: :desc) }, class_name: "Comment"

  accepts_nested_attributes_for :comments, allow_destroy: true, reject_if: :all_blank, limit: 5

  enum :status, { draft: 0, review: 1, live: 2 }, prefix: true, default: :draft
  alias_attribute :headline, :title

  validates :title, presence: true, length: { maximum: 120 }
  validates :title, uniqueness: { scope: :author_id }
  validates :views, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  scope :published, -> { where(published: true) }
  scope :with_views_over, ->(n) { where("views > ?", n) }

  before_validation :strip_title
  before_save :remember_save, if: :title_changed?
  after_create_commit :log_create
  after_save_commit :log_save
  after_update_commit -> { LOG << "update_commit #{title}" }
  after_destroy_commit { |post| LOG << "destroy_commit " + post.title.to_s.split.first.to_s }
  around_save :wrap_save
  after_rollback :log_rollback

  LOG = []

  private

  def strip_title
    self.title = title.to_s.strip if title
  end

  def remember_save
    LOG << "title changed to #{title}"
  end

  def log_create
    LOG << "create_commit #{title}"
  end

  def log_save
    LOG << "save_commit #{title}"
  end

  def log_rollback
    LOG << "rollback #{title}"
  end

  def wrap_save
    LOG << "around before"
    yield
    LOG << "around after"
  end
end
