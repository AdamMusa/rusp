class Note < ApplicationRecord
  validates :title, presence: true

  def shouted_title
    Shouty.shout(title)
  end
end
