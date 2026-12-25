# Facet::Storage -- file attachments in the manner of Active Storage and
# Laravel's Storage facade.
#
#   class User < ApplicationRecord
#     has_one_attached :avatar
#     has_many_attached :photos
#   end
#
#   user.avatar.attach(params.require(:user).file(:avatar))
#   user.avatar.attached?                      # => true
#   user.avatar.url                            # signed, expiring URL
#   user.avatar.variant(resize: "100x100").url # resized on first request, then cached
#   user.photos.attach_all(params.require(:user).files(:photos))
#   user.avatar.purge
#
#   Facet::Storage.put("reports/q3.csv", csv)  # Laravel-style keyed files
#   Facet::Storage.get("reports/q3.csv")
#
# Files live on disk under FACET_STORAGE_PATH (default `storage/`) with
# content-addressed keys (the SHA-256 of the bytes), so identical uploads
# share one file. Blob and attachment rows live in two framework tables
# (storage_blobs, storage_attachments), created by a framework migration.
#
# Downloads go through /facet/storage/<signed token>/<filename>: the token
# (HMAC-SHA256 over blob id, variant, expiry and disposition) cannot be
# forged or extended, and expires (FACET_STORAGE_URL_TTL seconds, default
# 300; expiry is rounded up to a window so URLs stay cacheable). Responses
# carry Content-Type, Content-Disposition, ETag (304) and byte ranges (206).
# Content that a browser could execute (HTML, SVG, ...) is always served
# as an attachment.
#
# `facet build` generates the `avatar` / `photos` methods and the save and
# destroy hooks for each model that declares attachments (see
# compile_attachments in cli/facet.rb), so nothing here is metaprogrammed.
require_relative "../crypto/digest"
require_relative "../crypto/secure_random"
require_relative "image"

module Facet
  class CreateFacetStorage < Migration
    def change
      create_table :storage_blobs do |t|
        t.string :key, null: false
        t.string :filename, null: false
        t.string :content_type
        t.integer :byte_size, null: false
        t.string :checksum, null: false
        t.text :metadata
        t.datetime :created_at
      end
      add_index :storage_blobs, :key
      create_table :storage_attachments do |t|
        t.string :name, null: false
        t.string :record_type, null: false
        t.integer :record_id, null: false
        t.integer :blob_id, null: false
        t.datetime :created_at
      end
      add_index :storage_attachments, [:record_type, :record_id, :name]
      add_index :storage_attachments, :blob_id
    end
  end
  MIGRATIONS << CreateFacetStorage.new(7_000_100, "create storage blobs and attachments")

  # A storage service (Active Storage's ActiveStorage::Service): where blob
  # bytes live. The disk service below is built in; S3, Google Cloud
  # Storage, Azure Blob Storage and the like are integrations
  # (lib/facet/integrations/<name>/) that subclass this and register an
  # instance by name (Facet.register_storage_service). Every method may
  # block the calling worker on the network for a remote service.
  class StorageService
    # Stores bytes under key (overwriting).
    #: (String, String, String) -> void
    def put(key, bytes, content_type)
      raise Error, "#{name}: put is not supported"
    end

    # The bytes, or nil when there is no such object.
    #: (String) -> String?
    def get(key)
      nil
    end

    #: (String) -> bool
    def exists?(key)
      false
    end

    #: (String) -> void
    def delete(key)
      nil
    end

    # A short-lived URL a browser can GET the bytes from (signed), or ""
    # to serve them through the app.
    #: (String, Integer, String, String) -> String
    def url(key, expires_in, disposition, content_type)
      ""
    end

    # A direct upload's target: a signed URL the browser PUTs the bytes to.
    #: (String, Integer, String, String) -> String
    def put_url(key, expires_in, content_type, checksum_b64)
      raise Error, "#{name}: direct uploads are not supported"
    end

    # The headers that PUT must carry (they are part of the signature).
    #: (String, String) -> Hash[String, String]
    def put_headers(content_type, checksum_b64)
      h = Params.table
      h["Content-Type"] = content_type
      h
    end

    # Does the service refuse a direct upload whose bytes do not hash to
    # the SHA-256 given (S3's x-amz-checksum-sha256)? Blobs are
    # content-addressed; a service that cannot check gets a random key
    # per direct upload instead, so one upload can never replace another
    # blob's bytes.
    #: () -> bool
    def verifies_sha256?
      false
    end

    # Bytes on this machine's disk (local_path is then where).
    #: () -> bool
    def local?
      false
    end

    #: (String) -> String
    def local_path(key)
      ""
    end

    #: () -> String
    def name
      "service"
    end
  end

  # The built-in disk service: FACET_STORAGE_PATH (default storage/),
  # blobs sharded by the first bytes of their key, keyed files under files/.
  class DiskService < StorageService
    #: (String) -> String
    def local_path(key)
      return Storage.root + "/" + key if key.start_with?("files/")
      Storage.path_for(key)
    end

    #: (String, String, String) -> void
    def put(key, bytes, content_type)
      path = local_path(key)
      # content-addressed blobs never change; keyed files are overwritten
      Storage.write_file(path, bytes) unless !key.start_with?("files/") && File.exist?(path)
      nil
    end

    #: (String) -> String?
    def get(key)
      path = local_path(key)
      File.exist?(path) ? File.binread(path) : nil
    end

    #: (String) -> bool
    def exists?(key)
      File.exist?(local_path(key))
    end

    #: (String) -> void
    def delete(key)
      path = local_path(key)
      File.delete(path) if File.exist?(path)
      nil
    end

    #: () -> bool
    def local?
      true
    end

    #: () -> String
    def name
      "disk"
    end
  end

  STORAGE_SERVICES = {} # name -> Facet::StorageService

  # Integrations call this at load time: Facet.register_storage_service("gcs", GCS::Service.new)
  #: (String, Facet::StorageService) -> void
  def self.register_storage_service(name, service)
    STORAGE_SERVICES[name.to_s] = service
    nil
  end

  Facet.register_storage_service("disk", DiskService.new)

  module Storage
    PREFIX = "/facet/storage/"

    #: () -> String
    def self.root
      r = ENV["FACET_STORAGE_PATH"].to_s
      r = "storage" if r.empty?
      r.delete_suffix("/")
    end

    #: () -> Integer
    def self.url_ttl
      v = ENV["FACET_STORAGE_URL_TTL"].to_i
      v > 0 ? v : 300
    end

    #: (String) -> void
    def self.mkdir_p(dir)
      return if dir.empty? || dir == "." || dir == "/" || Dir.exist?(dir)
      Storage.mkdir_p(File.dirname(dir))
      Dir.mkdir(dir) unless Dir.exist?(dir)
    end

    # ---- the disk service: content-addressed blobs -------------------------------

    #: (String) -> String
    def self.path_for(key)
      "#{Storage.root}/#{key[0, 2]}/#{key[2, 2]}/#{key}"
    end

    # Writes bytes atomically (temp file + rename), so a reader never sees
    # half a file.
    #: (String, String) -> void
    def self.write_file(path, bytes)
      Storage.mkdir_p(File.dirname(path))
      tmp = path + ".tmp-" + SecureRandom.hex(6)
      File.open(tmp, "wb") { |f| f.write(bytes) }
      File.rename(tmp, path)
    end

    #: (String) -> String
    def self.upload(bytes)
      key = Digest::SHA256.hexdigest(bytes)
      Storage.service.put(key, bytes, "application/octet-stream")
      key
    end

    # ---- storage services (Active Storage's Service) -----------------------------------
    #
    # The disk service is built in. Others are integrations that subclass
    # StorageService and register an instance under a name at load time:
    #
    #   Facet.register_storage_service("gcs", Facet::GCS::Service.new)
    #
    # The service in use is FACET_STORAGE_SERVICE, else the one config/app.rb
    # names (Facet.storage_service :gcs), else "disk". Keys are blob keys
    # (the SHA-256 of the bytes) or "files/<path>" for keyed files.

    #: () -> String
    def self.service_name
      n = ENV["FACET_STORAGE_SERVICE"].to_s
      n = $facet_storage_service.to_s if n.empty?
      n.empty? ? "disk" : n
    end

    #: (String) -> Facet::StorageService
    def self.service_named(name)
      svc = STORAGE_SERVICES[name]
      raise Error, "storage service #{name.inspect} is not compiled in (name it with Facet.storage_service in config/app.rb)" if svc.nil?
      svc
    end

    #: () -> Facet::StorageService
    def self.service
      Storage.service_named(Storage.service_name)
    end

    # Are blob bytes somewhere other than this machine's disk?
    def self.remote?
      !Storage.service.local?
    end

    # (the hooks remote services used to redefine; kept for callers)
    def self.remote_put(key, bytes)
      Storage.service.put(key, bytes, "application/octet-stream")
    end

    def self.remote_get(key)
      Storage.service.get(key)
    end

    def self.remote_exists?(key)
      Storage.service.exists?(key)
    end

    def self.remote_delete(key)
      Storage.service.delete(key)
    end

    #: (String, Integer, String, String) -> String
    def self.remote_put_url(key, expires_in, content_type, checksum_b64)
      Storage.service.put_url(key, expires_in, content_type, checksum_b64)
    end

    def self.remote_url(key, expires_in, disposition, content_type)
      Storage.service.url(key, expires_in, disposition, content_type)
    end

    # The bytes of a direct upload to the app (the disk service, or a mirror
    # whose primary is the disk): the primary write; a mirror copies them
    # to its other services from the job runner (facet/storage/mirror
    # redefines this).
    #: (String, String, String) -> void
    def self.direct_upload_put(key, bytes, content_type)
      Storage.service.put(key, bytes, content_type)
    end

    # A direct upload's blob was attached (facet/storage/mirror copies it to
    # the mirrors from the job runner).
    #: (String) -> void
    def self.after_direct_attach(key)
      nil
    end

    # A local file with a blob's bytes: the disk service's own file, or a
    # copy of a remote blob under storage/cache, fetched once.
    #: (String) -> String
    def self.local_copy(key)
      svc = Storage.service
      return svc.local_path(key) if svc.local?
      path = "#{Storage.root}/cache/#{key[0, 2]}/#{key[2, 2]}/#{key}"
      unless File.exist?(path)
        bytes = svc.get(key)
        Storage.write_file(path, bytes.to_s) unless bytes.nil?
      end
      path
    end

    # ---- keyed files (Laravel's Storage::put / get) ------------------------------

    #: (String) -> String
    def self.named_path(name)
      clean = name.to_s.split("/").reject { |s| s.empty? || s == "." || s == ".." }.join("/")
      raise ArgumentError, "bad storage path #{name.inspect}" if clean.empty?
      "#{Storage.root}/files/#{clean}"
    end

    # The key of a named file in a remote bucket: "files/<path>".
    #: (String) -> String
    def self.remote_name(name)
      "files/" + Storage.named_path(name).delete_prefix(Storage.root + "/files/")
    end

    def self.put(name, bytes)
      Storage.service.put(Storage.remote_name(name), bytes.to_s, Facet.mime_type(name.to_s))
      true
    end

    def self.get(name)
      Storage.service.get(Storage.remote_name(name))
    end

    def self.exists?(name)
      Storage.service.exists?(Storage.remote_name(name))
    end

    def self.delete(name)
      Storage.service.delete(Storage.remote_name(name))
      true
    end

    def self.path(name)
      Storage.named_path(name)
    end

    # ---- signed URLs ----------------------------------------------------------------

    #: (String) -> String
    def self.sign(payload)
      key = Facet.derive_key(Facet.secret, "facet storage url")
      Facet.hmac_sha256_hex(key, payload)[0, 32]
    end

    #: (String, String) -> bool
    def self.signature_ok?(payload, sig)
      Facet.secrets.each do |sec|
        return true if Facet.secure_compare(sig, Facet.hmac_sha256_hex(Facet.derive_key(sec, "facet storage url"), payload)[0, 32])
      end
      false
    end

    # The URL of a blob (or one of its variants). Expiry is rounded up to
    # a multiple of the TTL, so a page rendered twice within a window
    # gets the same URL (and the browser's cache works).
    #: (Facet::Blob, String, Integer, String) -> String
    def self.url_for(blob, variant, expires_in, disposition)
      ttl = expires_in > 0 ? expires_in : Storage.url_ttl
      now = Time.now.to_i
      exp = (now / ttl + 2) * ttl
      payload = "#{blob.id}|#{variant}|#{exp}|#{disposition}"
      token = Base64.urlsafe_encode64(payload, padding: false) + "--" + Storage.sign(payload)
      name = variant.empty? ? blob.filename : Storage.variant_filename(blob, variant)
      PREFIX + token + "/" + Params.escape(name)
    end

    # `inline; filename="a.png"; filename*=UTF-8''a.png` (RFC 6266)
    #: (String, String) -> String
    def self.content_disposition(disposition, filename)
      ascii = filename.gsub(/[^\x20-\x7e]/, "_").gsub("\"", "'")
      "#{disposition}; filename=\"#{ascii}\"; filename*=UTF-8''#{Params.escape(filename)}"
    end

    # ---- variants --------------------------------------------------------------------

    # resize: "100x100" (fit within, never enlarge), format: "png"
    #: (String, String) -> String
    def self.variant_spec(resize, format)
      r = resize.strip.downcase
      raise ArgumentError, "resize must look like \"100x100\"" unless r.match?(/\A\d{1,5}x\d{1,5}\z/)
      f = format.strip.downcase
      raise ArgumentError, "unsupported variant format #{format}" unless f.empty? || %w[png jpg jpeg webp gif].include?(f)
      f.empty? ? "resize=#{r}" : "resize=#{r};format=#{f}"
    end

    #: (Facet::Blob, String) -> String
    def self.variant_ext(blob, spec)
      m = spec.match(/format=(\w+)/)
      return (m[1].to_s == "jpeg" ? "jpg" : m[1].to_s) if m
      ext = File.extname(blob.filename).downcase.delete_prefix(".")
      %w[png jpg jpeg webp gif].include?(ext) ? (ext == "jpeg" ? "jpg" : ext) : "png"
    end

    #: (Facet::Blob, String) -> String
    def self.variant_filename(blob, spec)
      base = File.basename(blob.filename, File.extname(blob.filename))
      "#{base}.#{Storage.variant_ext(blob, spec)}"
    end

    #: (Facet::Blob, String) -> String
    def self.variant_path(blob, spec)
      d = Digest::SHA256.hexdigest(spec)[0, 20]
      "#{Storage.root}/variants/#{blob.key[0, 2]}/#{blob.key}/#{d}.#{Storage.variant_ext(blob, spec)}"
    end

    # Makes the variant file if it is not there yet; answers its path (or
    # nil if the blob is not an image Facet::Image can read). The work is
    # done in the binary (lib/facet/storage/image.rb): no image tool runs.
    #: (Facet::Blob, String) -> String?
    def self.process_variant(blob, spec)
      out = Storage.variant_path(blob, spec)
      return out if File.exist?(out)
      src = blob.path
      return nil unless File.exist?(src)
      m = spec.match(/resize=(\d+)x(\d+)/)
      return nil if m.nil?
      w = m[1].to_s.to_i
      h = m[2].to_s.to_i
      data = Image.resize(File.binread(src), w, h, Storage.variant_ext(blob, spec))
      return nil if data.nil?
      Storage.write_file(out, data) # temp file + rename: a concurrent request never sees half a file
      out
    end

    #: () -> String
    def self.now_s
      Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    end
  end

  # A stored file: one row of storage_blobs.
  class Blob
    attr_reader :id #: Integer
    attr_reader :key #: String
    attr_reader :filename #: String
    attr_reader :content_type #: String
    attr_reader :byte_size #: Integer
    attr_reader :created_at #: String

    #: (Integer, String, String, String, Integer, String) -> void
    def initialize(id, key, filename, content_type, byte_size, created_at)
      @id = id
      @key = key
      @filename = filename
      @content_type = content_type
      @byte_size = byte_size
      @created_at = created_at
    end

    def self.from_row(r)
      Blob.new(r["id"].to_i, r["key"].to_s, r["filename"].to_s, r["content_type"].to_s, r["byte_size"].to_i,
               r["created_at"].to_s)
    end

    #: (Integer) -> Facet::Blob?
    def self.find(id)
      rows = DB.execute("SELECT * FROM storage_blobs WHERE id = ?", [id])
      rows.empty? ? nil : Blob.from_row(rows[0])
    end

    # Stores bytes and records a blob for them.
    #: (String, String, String) -> Facet::Blob
    def self.create_from_bytes(bytes, filename, content_type)
      fname = UploadedFile.sanitize_filename(filename)
      ct = content_type.empty? ? Facet.mime_type(fname) : content_type
      key = Storage.upload(bytes)
      now = Storage.now_s
      id = DB.synchronize do
        DB.execute("INSERT INTO storage_blobs (key, filename, content_type, byte_size, checksum, created_at) " \
                   "VALUES (?, ?, ?, ?, ?, ?)", [key, fname, ct, bytes.bytesize, key, now])
        DB.last_insert_row_id
      end
      Blob.new(id.to_i, key, fname, ct, bytes.bytesize, now)
    end

    #: (Facet::UploadedFile) -> Facet::Blob
    def self.create_from_upload(file)
      Blob.create_from_bytes(file.read, file.original_filename, file.content_type)
    end

    # A local file with the bytes (for a remote service: a cached copy).
    #: () -> String
    def path
      Storage.local_copy(@key)
    end

    def download
      Storage.service.get(@key).to_s
    end

    def checksum
      @key
    end

    def image?
      @content_type.start_with?("image/")
    end

    def to_s
      @filename
    end

    # url(expires_in: 600, disposition: "attachment")
    def url(expires_in: 0, disposition: "inline")
      Storage.url_for(self, "", expires_in.to_i, disposition.to_s == "attachment" ? "attachment" : "inline")
    end

    def download_url(expires_in: 0)
      url(expires_in: expires_in, disposition: "attachment")
    end

    def variant(resize:, format: "")
      Variant.new(self, Storage.variant_spec(resize.to_s, format.to_s))
    end

    # Deletes the blob, its attachments and (if no other blob shares the
    # bytes) the file and its variants.
    def purge
      DB.execute("DELETE FROM storage_attachments WHERE blob_id = ?", [@id])
      DB.execute("DELETE FROM storage_blobs WHERE id = ?", [@id])
      others = DB.execute("SELECT COUNT(*) AS n FROM storage_blobs WHERE key = ?", [@key])
      return nil unless others.empty? || others[0]["n"].to_i == 0
      Storage.service.delete(@key)
      cached = "#{Storage.root}/cache/#{@key[0, 2]}/#{@key[2, 2]}/#{@key}"
      File.delete(cached) if File.exist?(cached)
      vdir = "#{Storage.root}/variants/#{@key[0, 2]}/#{@key}"
      if Dir.exist?(vdir)
        Dir.glob(vdir + "/*").each { |f| File.delete(f) if File.file?(f) }
        Dir.rmdir(vdir)
      end
      nil
    end
  end

  # A transformed image: processed on first request (or `processed`),
  # then served from the cache under storage/variants.
  class Variant
    attr_reader :blob, :spec

    def initialize(blob, spec)
      @blob = blob
      @spec = spec
    end

    def url(expires_in: 0)
      Storage.url_for(@blob, @spec, expires_in.to_i, "inline")
    end

    def processed
      Storage.process_variant(@blob, @spec)
      self
    end

    def path
      Storage.variant_path(@blob, @spec)
    end

    def processed?
      File.exist?(path)
    end
  end

  # record.avatar (has_one_attached). Attaching to an unsaved record waits
  # for its save (the generated `save` calls facet_flush).
  class AttachedOne
    attr_reader :name

    def initialize(record, record_type, name)
      @record = record
      @record_type = record_type
      @name = name
      @blob = nil
      @loaded = false
      @pending = nil
    end

    # avatar.attach(uploaded_file) / avatar.attach(data: bytes, filename: "a.png")
    # Replaces (and purges) whatever was attached before.
    # attach(uploaded_file) / attach(data: bytes, filename:, content_type:) /
    # attach(signed_id: params[:user][:avatar]) (a direct upload's blob)
    def attach(file = nil, data: nil, filename: nil, content_type: nil, signed_id: nil)
      b = if !signed_id.nil?
            sb = Blob.find_signed!(signed_id.to_s)
            Storage.after_direct_attach(sb.key)
            sb
          elsif file
            Blob.create_from_upload(file)
          else
            Blob.create_from_bytes(data.to_s, (filename || "file").to_s, content_type.to_s)
          end
      attach_blob(b)
    end

    def attach_blob(b)
      if @record.persisted?
        old = blob
        DB.execute("DELETE FROM storage_attachments WHERE record_type = ? AND record_id = ? AND name = ?",
                   [@record_type, @record.id.to_i, @name])
        DB.execute("INSERT INTO storage_attachments (name, record_type, record_id, blob_id, created_at) VALUES (?, ?, ?, ?, ?)",
                   [@name, @record_type, @record.id.to_i, b.id, Storage.now_s])
        old.purge if old && old.id != b.id
        @pending = nil
      else
        @pending = b
      end
      @blob = b
      @loaded = true
      b
    end

    # Called by the generated save: attaches what waited for an id.
    def facet_flush
      pb = @pending
      attach_blob(pb) if pb && @record.persisted?
      nil
    end

    def blob
      return @blob if @loaded
      @loaded = true
      @blob = nil
      return nil unless @record.persisted?
      rows = DB.execute("SELECT b.* FROM storage_blobs b JOIN storage_attachments a ON a.blob_id = b.id " \
                        "WHERE a.record_type = ? AND a.record_id = ? AND a.name = ? ORDER BY a.id DESC LIMIT 1",
                        [@record_type, @record.id.to_i, @name])
      @blob = rows.empty? ? nil : Blob.from_row(rows[0])
      @blob
    end

    def attached?
      !blob.nil?
    end

    def filename;     b = blob; b ? b.filename : nil; end
    def content_type; b = blob; b ? b.content_type : nil; end
    def byte_size;    b = blob; b ? b.byte_size : 0; end
    def download;     b = blob; b ? b.download : nil; end

    def url(expires_in: 0, disposition: "inline")
      b = blob
      b ? b.url(expires_in: expires_in, disposition: disposition) : nil
    end

    def variant(resize:, format: "")
      b = blob
      raise Error, "#{@name} is not attached" if b.nil?
      b.variant(resize: resize, format: format)
    end

    # Removes the attachment and deletes the blob and its file.
    def purge
      b = blob
      b.purge if b
      @blob = nil
      @pending = nil
      nil
    end

    # The blobs a destroyed record leaves behind (the generated destroy
    # purges them once the record is gone).
    def facet_doomed
      b = blob
      b ? [b] : []
    end

    # Removes the attachment, keeping the blob.
    def detach
      if @record.persisted?
        DB.execute("DELETE FROM storage_attachments WHERE record_type = ? AND record_id = ? AND name = ?",
                   [@record_type, @record.id.to_i, @name])
      end
      @blob = nil
      @pending = nil
      nil
    end
  end

  # record.photos (has_many_attached).
  class AttachedMany
    attr_reader :name

    def initialize(record, record_type, name)
      @record = record
      @record_type = record_type
      @name = name
      @blobs = nil
      @pending = []
    end

    # photos.attach(uploaded_file) / photos.attach(data: bytes, filename: "a.png")
    # attach(uploaded_file) / attach(data: bytes, filename:, content_type:) /
    # attach(signed_id: params[:user][:avatar]) (a direct upload's blob)
    def attach(file = nil, data: nil, filename: nil, content_type: nil, signed_id: nil)
      b = if !signed_id.nil?
            sb = Blob.find_signed!(signed_id.to_s)
            Storage.after_direct_attach(sb.key)
            sb
          elsif file
            Blob.create_from_upload(file)
          else
            Blob.create_from_bytes(data.to_s, (filename || "file").to_s, content_type.to_s)
          end
      attach_blob(b)
    end

    # photos.attach_all(params.require(:post).files(:photos))
    def attach_all(files)
      files.each { |f| attach(f) }
      self
    end

    def attach_blob(b)
      if @record.persisted?
        DB.execute("INSERT INTO storage_attachments (name, record_type, record_id, blob_id, created_at) VALUES (?, ?, ?, ?, ?)",
                   [@name, @record_type, @record.id.to_i, b.id, Storage.now_s])
      else
        @pending << b
      end
      @blobs = nil
      b
    end

    def facet_flush
      return nil if @pending.empty? || !@record.persisted?
      list = @pending
      @pending = []
      list.each { |b| attach_blob(b) }
      nil
    end

    def blobs
      bs = @blobs
      return bs if bs
      bs = []
      if @record.persisted?
        DB.execute("SELECT b.* FROM storage_blobs b JOIN storage_attachments a ON a.blob_id = b.id " \
                   "WHERE a.record_type = ? AND a.record_id = ? AND a.name = ? ORDER BY a.id",
                   [@record_type, @record.id.to_i, @name]).each { |r| bs << Blob.from_row(r) }
      end
      @pending.each { |b| bs << b }
      @blobs = bs
      bs
    end

    def attached?;  !blobs.empty?; end
    def count;      blobs.size; end
    def size;       blobs.size; end
    def empty?;     blobs.empty?; end
    def [](i);      blobs[i]; end
    def first;      blobs.first; end
    def to_a;       blobs; end

    def each(&block)
      blobs.each(&block)
    end

    def map(&block)
      blobs.map(&block)
    end

    def facet_doomed
      blobs.dup
    end

    def purge
      blobs.each(&:purge)
      @blobs = nil
      @pending = []
      nil
    end
  end

  # Serves /facet/storage/<token>/<filename>.
  class StorageHook < RequestHook
    #: () -> String
    def prefix
      Storage::PREFIX
    end

    #: (Facet::Request) -> Facet::Response?
    def call(request)
      if $facet_direct_uploads && request.request_method == "PUT" && request.path.start_with?(DirectUploads::PUT_PREFIX)
        return DirectUploads.put(request) # facet/storage/direct_uploads (the disk service)
      end
      return nil if request.path == DirectUploads::PATH # the route (DirectUploadsController)
      r = Response.new
      unless request.get? || request.head?
        r.status = 405
        r.headers["Allow"] = "GET, HEAD"
        r.body = "Method Not Allowed\n"
        return r
      end
      rest = request.path[Storage::PREFIX.length..].to_s
      slash = rest.index("/")
      token = slash ? rest[0, slash].to_s : rest
      sep = token.rindex("--")
      return StorageHook.not_found(r) if sep.nil?
      payload = begin
        Base64.urlsafe_decode64(token[0, sep].to_s).force_encoding(Encoding::UTF_8)
      rescue ArgumentError
        ""
      end
      sig = token[(sep + 2)..].to_s
      return StorageHook.not_found(r) if payload.empty? || !Storage.signature_ok?(payload, sig)
      parts = payload.split("|", -1)
      return StorageHook.not_found(r) unless parts.size == 4
      exp = parts[2].to_s.to_i
      now = Time.now.to_i
      return StorageHook.not_found(r) if exp < now
      blob = Blob.find(parts[0].to_s.to_i)
      return StorageHook.not_found(r) if blob.nil?
      spec = parts[1].to_s
      disposition = parts[3].to_s == "attachment" ? "attachment" : "inline"
      svc = Storage.service
      url = ""
      if spec.empty? && !svc.local?
        # the bytes come straight from the bucket: a presigned URL for the
        # rest of this URL's lifetime (at least a minute)
        disp = Facet.inline_safe_type?(blob.content_type) ? disposition : "attachment"
        url = svc.url(blob.key, [exp - now, 60].max, Storage.content_disposition(disp, blob.filename), blob.content_type)
      end
      unless url.empty?
        r.status = 302
        r.headers["Location"] = url
        r.headers["Cache-Control"] = "private, max-age=#{[exp - now - 5, 0].max}"
        r.body = ""
        return r
      end
      path = blob.path
      ctype = blob.content_type
      fname = blob.filename
      etag = "\"" + blob.key[0, 32] + "\""
      unless spec.empty?
        vp = Storage.process_variant(blob, spec)
        if vp.nil?
          r.status = 422
          r.body = "This file cannot be transformed (not an image Facet can read).\n"
          return r
        end
        path = vp
        fname = Storage.variant_filename(blob, spec)
        ctype = Facet.mime_type(fname)
        etag = "\"" + blob.key[0, 16] + "-" + Digest::SHA256.hexdigest(spec)[0, 15] + "\""
      end
      return StorageHook.not_found(r) unless File.exist?(path)
      # Only types a browser renders inertly are shown inline.
      disposition = "attachment" unless Facet.inline_safe_type?(ctype)
      r.headers["Cache-Control"] = "private, max-age=#{exp - now}"
      r.deliver(request, nil, path, ctype, disposition, fname, etag)
      r
    end

    def self.not_found(r)
      r.status = 404
      r.body = "Not Found\n"
      r
    end
  end

  APP.hook = StorageHook.new
end

require_relative "direct_uploads"
