class Book < ApplicationRecord
  belongs_to :author
  validates :title, presence: true
  scope :in_print, -> { where(in_print: true) }
  searchable :title, :notes
end
