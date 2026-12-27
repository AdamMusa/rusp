module ItemBadge
  def self.for(item)
    item.price_cents.to_i > 1000 ? "premium" : "basic"
  end
end
