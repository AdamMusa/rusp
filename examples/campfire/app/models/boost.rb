class Boost < ApplicationRecord
  belongs_to :message
  belongs_to :booster, class_name: "User"

  # The original app's `content.all_emoji?` (lib/rails_ext/string.rb): no letters, digits or punctuation.
  def all_emoji?
    Emoji.all_emoji?(content.to_s)
  end
end
