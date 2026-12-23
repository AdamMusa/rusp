class ExpiryValidator < ActiveModel::Validator
  def validate(record)
    return if record.ends_on.nil?
    record.errors.add(:base, "Ends on is too far away") if record.ends_on.to_s > "2100-01-01"
  end
end
