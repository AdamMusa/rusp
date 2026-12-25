class User < ApplicationRecord
  include Rusp::SecurePassword
  include Rusp::HasApiTokens
  validates :email, presence: true, uniqueness: true, format: { with: /@/ }
end
