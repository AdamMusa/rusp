# Uploaded blobs (the original app serves them under /rails/active_storage): the
# original, or its representation (a thumbnail variant, a video's poster).
# Readable by members of a room the file was posted in, and by its uploader.
class FilesController < ApplicationController
  before_action :deny_bots
  before_action :set_blob

  def show
    path = @blob.path
    return head(:not_found) unless File.exist?(path)
    disposition = params[:disposition].to_s == "attachment" ? "attachment" : "inline"
    # The type is the uploader's: only images, video, audio, PDF and plain
    # text are shown inline (as Active Storage's content_types_allowed_inline);
    # an uploaded text/html or SVG inline would run its script on this origin.
    disposition = "attachment" unless Rusp.inline_safe_type?(@blob.content_type.to_s)
    send_file path, type: @blob.content_type.to_s, disposition: disposition, filename: @blob.filename.to_s
  end

  def representation
    b = @blob
    b = b.preview_blob || b if b.video?
    v = b.variant_blob
    file = v.nil? ? b : v
    return head(:not_found) unless File.exist?(file.path)
    headers["Cache-Control"] = "max-age=31536000, private"
    disposition = Rusp.inline_safe_type?(file.content_type.to_s) ? "inline" : "attachment" # (the original, when there is no variant)
    send_file file.path, type: file.content_type.to_s, disposition: disposition, filename: file.filename.to_s
  end

  private

  def set_blob
    b = ActiveStorageBlob.find_by(id: params[:id].to_i, key: params[:key].to_s)
    return head(:not_found) if b.nil?
    att = ActiveStorageAttachment.find_by(blob_id: b.id, record_type: "Message")
    if att
      m = Message.find_by(id: att.record_id)
      return head(:not_found) if m.nil? || Membership.find_by(user_id: current_user.id, room_id: m.room_id).nil?
    end
    @blob = b
  end
end
