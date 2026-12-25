# An uploaded avatar or logo: stored as an active_storage_blobs row (Disk layout)
# and attached as the original app does; served as uploaded (the original app serves a processed
# 512px WebP variant when one exists, and so does users/avatars#show).
module AvatarUploads
  def self.store(f)
    data = f.read
    return nil if data.empty?
    ct = f.content_type.to_s
    ct = "application/octet-stream" if ct.empty?
    ActiveStorageBlob.create_from(data, filename: f.original_filename.to_s, content_type: ct)
  end

  def self.attach(user, f)
    blob = AvatarUploads.store(f)
    return if blob.nil?
    ActiveStorageAttachment.attach("User", user.id, "avatar", blob)
    user.update_columns(updated_at: Clock.now_db)
  end
end
