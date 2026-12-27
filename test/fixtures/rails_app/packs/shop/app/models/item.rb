class Item < ApplicationRecord
  def label
    "#{name} (#{price_cents} cents)"
  end
end
