class Document < ApplicationRecord
  default_scope { where(archived: false) }
  scope :named, ->(n) { where(name: n) }
end
