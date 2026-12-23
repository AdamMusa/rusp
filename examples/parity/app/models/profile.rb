class Profile < ApplicationRecord
  belongs_to :author
  has_one :avatar, dependent: :destroy
end
