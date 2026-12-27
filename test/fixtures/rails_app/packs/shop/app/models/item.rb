class Item < ApplicationRecord
  def label
    "#{name} (#{PriceFormatter.cents(price_cents)})"
  end
end
