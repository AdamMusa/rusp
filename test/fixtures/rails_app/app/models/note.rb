class Note < ApplicationRecord
  validates :title, presence: true
  broadcasts_to ->(note) { "notes" }, inserts_by: :prepend

  def shouted_title
    Shouty.shout(title)
  end

  def word_count
    Set.new(StringIO.new(body.to_s).read.split).size
  end
end
