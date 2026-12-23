class Product < ApplicationRecord
  validates :name, presence: true
  validates! :quantity, numericality: { greater_than: 0 }
  attr_readonly :name
end
