# The active_storage_* tables, read and written as the original app does: blobs, attachments
# (polymorphic), variant records, and the Disk service's layout
# (files/<key[0,2]>/<key[2,2]>/<key>).
class ActiveStorageBlob < ApplicationRecord
  self.table_name = "active_storage_blobs"

  def self.root
    Storage.files_root
  end

  def path
    k = key.to_s
    ActiveStorageBlob.root + "/" + k[0, 2].to_s + "/" + k[2, 2].to_s + "/" + k
  end

  def image?
    content_type.to_s.start_with?("image/")
  end

  def video?
    content_type.to_s.start_with?("video/")
  end

  # metadata: {"identified":true,"width":640,"height":640,"analyzed":true}
  def width
    meta_int("width")
  end

  def height
    meta_int("height")
  end

  def meta_int(name)
    m = metadata.to_s
    i = m.index("\"" + name + "\":")
    return nil if i.nil?
    v = m[i + name.length + 3, 12].to_s
    d = v[/\A\d+/]
    d.nil? ? nil : d.to_i
  end

  # The processed variant's blob (the one variant record a Campfire blob has
  # per representation: avatars, logos and thumbnails make one each).
  def variant_blob(digest = nil)
    rel = ActiveStorageVariantRecord.where(blob_id: id)
    rel = rel.where(variation_digest: digest) if digest
    vr = rel.order(:id).first
    return nil if vr.nil?
    att = ActiveStorageAttachment.find_by(record_type: "ActiveStorage::VariantRecord", record_id: vr.id, name: "image")
    att.nil? ? nil : ActiveStorageBlob.find_by(id: att.blob_id)
  end

  # A video's poster: the preview image blob, then its variant.
  def preview_blob
    att = ActiveStorageAttachment.find_by(record_type: "ActiveStorage::Blob", record_id: id, name: "preview_image")
    att.nil? ? nil : ActiveStorageBlob.find_by(id: att.blob_id)
  end

  def self.generate_key
    alphabet = "abcdefghijklmnopqrstuvwxyz0123456789"
    bytes = SecureRandom.random_bytes(28)
    out = +""
    i = 0
    while i < 28
      out << alphabet[bytes.getbyte(i).to_i % 36].to_s
      i += 1
    end
    out
  end

  # Stores bytes as a new blob (Disk service).
  def self.create_from(data, filename:, content_type:)
    key = ActiveStorageBlob.generate_key
    b = ActiveStorageBlob.new(key: key, filename: filename, content_type: content_type, byte_size: data.bytesize,
                              checksum: Base64.strict_encode64(Digest::MD5.digest(data)), service_name: "local",
                              metadata: "{\"identified\":true}", created_at: Clock.now_db)
    dir = ActiveStorageBlob.root + "/" + key[0, 2].to_s + "/" + key[2, 2].to_s
    Storage.mkdir_p(dir)
    File.binwrite(dir + "/" + key, data)
    b.save!
    b
  end
end
