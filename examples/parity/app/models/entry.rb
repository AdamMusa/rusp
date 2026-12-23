class Entry < ApplicationRecord
  delegated_type :entryable, types: %w[Message Photo], dependent: :destroy
end
