# A custom attribute type: "$12.50" in, 1250 (cents) stored.
class MoneyType < ActiveRecord::Type::Value
  def cast(value)
    return nil if value.nil?
    return value if value.is_a?(Integer)
    (value.to_s.delete("$").to_f * 100).round
  end

  def serialize(value)
    value
  end
end
