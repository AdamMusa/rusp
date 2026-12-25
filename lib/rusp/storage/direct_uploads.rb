# Direct uploads: the browser sends a file straight to
# storage -- the S3 bucket, or the app's disk service -- instead of through
# the form post, and the form carries only the blob's signed id.
#
#   # config/app.rb
#   Rusp.direct_uploads max_size: 100 * 1024 * 1024
#
#   <%# the form; the layout includes javascript_include_tag "rusp-direct-upload" %>
#   <%= f.file_field :avatar, direct_upload: true %>
#
#   # the controller: the field holds the signed blob id
#   @user.avatar.attach(signed_id: params[:user][:avatar]) unless params[:user][:avatar].to_s.empty?
#
# 1. The script asks POST /rusp/storage/direct_uploads (CSRF-protected,
#    as any form post) for a blob: filename, content type, byte size and
#    the SHA-256 of the bytes (computed in the browser). Rusp records the
#    blob under a random key of its own (the digest goes in its checksum
#    column) and answers with its signed id and where to PUT the bytes.
# 2. The browser PUTs the file there: a presigned S3 URL whose signature
#    covers the content type, the length and the SHA-256 checksum (S3
#    refuses other bytes), or, on the disk service,
#    /rusp/storage/direct/<signed token>, which checks the size and the
#    digest before it keeps anything.
#
# (Not content-addressed, unlike uploads through the app: with the digest
# as the key, anyone who knew a stored file's SHA-256 -- it is in the S3
# key of every presigned download -- could create a blob for it without
# the bytes, attach it and read the file for good, and keep it alive past
# the owner's purge. A blob's bytes are only ever ones its creator sent.)
# 3. The form is submitted with the signed id in place of the file.
#
# Upload tokens expire after 10 minutes. A blob nobody attaches stays
# until purged.
module Rusp
  module DirectUploads
    PATH = "/rusp/storage/direct_uploads"
    PUT_PREFIX = "/rusp/storage/direct/"
    TTL = 600

    # The blob for a planned upload, and where its bytes go.
    #: (String, String, Integer, String) -> Hash[String, untyped]
    def self.create(filename, content_type, byte_size, checksum)
      raise BadRequest, "checksum: the SHA-256 of the file, as 64 hex digits" unless checksum.match?(/\A[0-9a-fA-F]{64}\z/)
      max = $rusp_direct_upload_max
      raise BadRequest, "byte_size: 1 to #{max} bytes" if byte_size <= 0 || byte_size > max
      fname = UploadedFile.sanitize_filename(filename.empty? ? "file" : filename)
      ct = content_type.empty? ? Rusp.mime_type(fname) : content_type
      raise BadRequest, "content_type: one line" unless Response.value_ok?(ct)
      svc = Storage.service
      # A key of its own per upload on every service, never the digest:
      # nothing makes the client send the bytes, so with the digest as the
      # key anyone who knew a stored file's SHA-256 (it is in the S3 key of
      # every presigned download) could create a blob for it, attach it and
      # read the file for good, and keep it alive past the owner's purge.
      # The digest goes in `checksum`, which the PUT is checked against.
      key = "du" + SecureRandom.hex(31)
      now = Storage.now_s
      id = DB.synchronize do
        DB.execute("INSERT INTO storage_blobs (key, filename, content_type, byte_size, checksum, created_at) " \
                   "VALUES (?, ?, ?, ?, ?, ?)", [key, fname, ct, byte_size, checksum.downcase, now])
        DB.last_insert_row_id
      end
      blob = Blob.new(id.to_i, key, fname, ct, byte_size, now)
      url = ""
      headers = Params.table
      headers["Content-Type"] = ct
      unless svc.local?
        b64 = Base64.strict_encode64(DirectUploads.hex_to_bytes(checksum.downcase))
        headers = svc.put_headers(ct, b64, byte_size)
        url = svc.put_url(key, TTL, ct, b64, byte_size)
      else
        exp = Time.now.to_i + TTL
        payload = "#{blob.id}|#{exp}"
        url = PUT_PREFIX + Base64.urlsafe_encode64(payload, padding: false) + "--" + Storage.sign("direct|" + payload)
      end
      { "id" => blob.id, "key" => key, "filename" => fname, "content_type" => ct, "byte_size" => byte_size,
        "signed_id" => blob.signed_id, "direct_upload" => { "url" => url, "method" => "PUT", "headers" => headers } }
    end

    #: (String) -> String
    def self.hex_to_bytes(hex)
      out = "".b
      i = 0
      while i + 1 < hex.size
        out << hex[i, 2].to_s.to_i(16).chr
        i += 2
      end
      out
    end

    # PUT /rusp/storage/direct/<token> (the disk service): the bytes of a
    # blob created above, checked against its size and digest.
    #: (Rusp::Request) -> Rusp::Response
    def self.put(request)
      r = Response.new
      token = request.path[PUT_PREFIX.length..].to_s
      sep = token.rindex("--")
      return DirectUploads.fail(r, 404, "Not Found") if sep.nil?
      payload = begin
        Base64.urlsafe_decode64(token[0, sep].to_s).force_encoding(Encoding::UTF_8)
      rescue ArgumentError
        ""
      end
      sig = token[(sep + 2)..].to_s
      return DirectUploads.fail(r, 404, "Not Found") if payload.empty? || !Storage.signature_ok?("direct|" + payload, sig)
      parts = payload.split("|")
      return DirectUploads.fail(r, 404, "Not Found") unless parts.size == 2
      return DirectUploads.fail(r, 403, "This upload URL has expired") if parts[1].to_s.to_i < Time.now.to_i
      blob = Blob.find(parts[0].to_s.to_i)
      return DirectUploads.fail(r, 404, "Not Found") if blob.nil?
      body = request.body
      return DirectUploads.fail(r, 422, "The body is not #{blob.byte_size} bytes") if body.bytesize != blob.byte_size
      rows = DB.execute("SELECT checksum FROM storage_blobs WHERE id = ?", [blob.id])
      want = rows.empty? ? "" : rows[0]["checksum"].to_s
      return DirectUploads.fail(r, 422, "The body does not match the checksum") if want.empty? || Digest::SHA256.hexdigest(body) != want
      Storage.direct_upload_put(blob.key, body.b, blob.content_type)
      r.status = 204
      r.content_type = ""
      r
    end

    #: (Rusp::Response, Integer, String) -> Rusp::Response
    def self.fail(r, code, msg)
      r.status = code
      r.body = msg + "\n"
      r
    end
  end

  class Blob
    # A tamper-proof reference for forms and APIs (the blob's signed id).
    #: () -> String
    def signed_id
      Blob.sign_id(@id)
    end

    #: (Integer) -> String
    def self.sign_id(id)
      s = id.to_s
      s + "--" + Rusp.hmac_sha256_hex(Rusp.derive_key(Rusp.secret, "rusp blob signed id"), s)[0, 32]
    end

    # The blob of a signed id, or nil (forged, or another app's).
    #: (String) -> Rusp::Blob?
    def self.find_signed(signed)
      t = signed.to_s
      sep = t.index("--")
      return nil if sep.nil?
      idp = t[0, sep].to_s
      return nil unless idp.match?(/\A\d+\z/)
      sig = t[(sep + 2)..].to_s
      ok = false
      Rusp.secrets.each do |sec|
        ok = true if Rusp.secure_compare(sig, Rusp.hmac_sha256_hex(Rusp.derive_key(sec, "rusp blob signed id"), idp)[0, 32])
      end
      ok ? Blob.find(idp.to_i) : nil
    end

    #: (String) -> Rusp::Blob
    def self.find_signed!(signed)
      b = Blob.find_signed(signed)
      raise RecordNotFound, "no blob for that signed id" if b.nil?
      b
    end
  end

  # POST /rusp/storage/direct_uploads (JSON: {"blob": {...}} or the fields
  # at the top level). Hand-written dispatch: `rusp build` generates it
  # only for the app's controllers.
  class DirectUploadsController < Controller
    def create
      p = params
      b = p.key?("blob[checksum]") || p.key?("blob[filename]") ? p.require(:blob) : p # (params are flat: "blob[checksum]")
      res = DirectUploads.create(b[:filename].to_s, b[:content_type].to_s, b[:byte_size].to_s.to_i, b[:checksum].to_s)
      render json: res, status: :created
    end

    def self.rusp_action_id(name)
      name == "create" ? 0 : -1
    end

    def rusp_action(id)
      if id == 0
        create
      else
        rusp_no_action(id)
      end
      nil
    end
  end

  Rusp.register_controller "Rusp::DirectUploadsController", DirectUploadsController

  # Rusp.direct_uploads max_size: 50 * 1024 * 1024 (config/app.rb)
  def self.direct_uploads(max_size: 100 * 1024 * 1024)
    $rusp_direct_upload_max = max_size.to_i
    $rusp_direct_uploads = true
    nil
  end
end
