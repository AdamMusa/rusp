class Product < ApplicationRecord
  belongs_to :category, optional: true, touch: true # a product's edit expires its category's cached fragment
  validates :name, presence: true
end
