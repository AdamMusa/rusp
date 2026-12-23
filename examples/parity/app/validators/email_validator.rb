class EmailValidator < ActiveModel::EachValidator
  def validate_each(record, attribute, value)
    return if value.nil? || value.to_s.include?("@")
    record.errors.add(attribute, options[:message] || "is not an email")
  end
end
