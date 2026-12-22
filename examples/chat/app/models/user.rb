class User < ApplicationRecord
  include Facet::SecurePassword
  include Facet::HasApiTokens
  validates :email, presence: true, uniqueness: true, format: { with: /@/ }
end
