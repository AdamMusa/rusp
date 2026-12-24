class ActiveStorageAttachment < ApplicationRecord
  self.table_name = "active_storage_attachments"

  def blob
    ActiveStorageBlob.find_by(id: blob_id)
  end

  def self.for(record_type, record_id, name)
    find_by(record_type: record_type, record_id: record_id, name: name)
  end

  def self.attach(record_type, record_id, name, blob)
    where(record_type: record_type, record_id: record_id, name: name).delete_all
    create!(record_type: record_type, record_id: record_id, name: name, blob_id: blob.id, created_at: Clock.now_db)
  end
end
