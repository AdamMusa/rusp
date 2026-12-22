class Comment < ApplicationRecord
  belongs_to :post
  belongs_to :user
  validates :body, presence: true
  after_create :announce

  private

  # Listeners decide what happens (app/listeners): notify the post's author,
  # count it.
  def announce
    Facet.events.emit("comment.posted", comment_id: id, post_id: post_id, user_id: user_id)
  end
end
