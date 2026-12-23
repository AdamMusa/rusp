class Locker < ApplicationRecord
  has_many :keys, dependent: :restrict_with_exception
end
