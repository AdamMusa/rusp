# The one account of an installation (singleton_guard keeps it single).
class Account < ApplicationRecord
  before_create :assign_join_code

  def self.current
    first
  end

  # settings is a JSON column: {"restrict_room_creation_to_administrators": true}
  def restrict_room_creation_to_administrators?
    s = settings.to_s
    s.include?("\"restrict_room_creation_to_administrators\":true") || s.include?("\"restrict_room_creation_to_administrators\":\"true\"")
  end

  def restrict_room_creation_to_administrators=(value)
    self.settings = JSON.generate({ "restrict_room_creation_to_administrators" => value })
  end

  def reset_join_code
    update!(join_code: Account.generate_join_code)
  end

  def self.generate_join_code
    SecureRandom.alphanumeric(12).scan(/.{4}/).join("-")
  end

  def logo_attachment
    ActiveStorageAttachment.find_by(record_type: "Account", record_id: id, name: "logo")
  end

  private

  def assign_join_code
    self.join_code = Account.generate_join_code if join_code.to_s.empty?
  end
end
