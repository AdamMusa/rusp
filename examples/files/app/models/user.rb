class User < ApplicationRecord
  include Facet::SecurePassword   # bcrypt (cost 12; FACET_BCRYPT_COST to change)

  has_one_attached :avatar
  has_many_attached :photos

  validates :name, presence: true
  validates :email, presence: true, uniqueness: true

  def as_json
    {
      id: id, name: name, email: email,
      avatar: avatar.attached? ? avatar.url : nil,
      photos: photos.map { |p| { filename: p.filename, url: p.url, byte_size: p.byte_size } }
    }
  end
end
