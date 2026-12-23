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
      if Storage.remote?
        Storage.remote_put(key, bytes)
        return key
      end
      path = Storage.path_for(key)
      Storage.write_file(path, bytes) unless File.exist?(path)
      key
    end

    # ---- remote services (facet/storage/s3 redefines these) ---------------------

    # Is a remote service (S3) in use? Only when facet/storage/s3 is compiled
    # in (Facet.storage_service in config/app.rb) and selected.
    def self.remote?
      false
    end

    def self.remote_put(key, bytes)
      raise Error, "no remote storage service"
    end

    def self.remote_get(key)
      nil
    end

    def self.remote_exists?(key)
      false
    end

    def self.remote_delete(key)
      nil
    end

    # A short-lived direct URL of the stored bytes (presigned).
    def self.remote_url(key, expires_in, disposition, content_type)
      ""
    end

    # A local copy of a remote blob (variants are made from it): under
    # storage/cache, fetched once.
    #: (String) -> String
    def self.local_copy(key)
      path = "#{Storage.root}/cache/#{key[0, 2]}/#{key[2, 2]}/#{key}"
      unless File.exist?(path)
        bytes = Storage.remote_get(key)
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
      if Storage.remote?
        Storage.remote_put(Storage.remote_name(name), bytes.to_s)
        return true
      end
      Storage.write_file(Storage.named_path(name), bytes.to_s)
      true
    end

    def self.get(name)
      return Storage.remote_get(Storage.remote_name(name)) if Storage.remote?
      p = Storage.named_path(name)
      File.exist?(p) ? File.binread(p) : nil
    end

    def self.exists?(name)
      return Storage.remote_exists?(Storage.remote_name(name)) if Storage.remote?
      File.exist?(Storage.named_path(name))
    end

    def self.delete(name)
      if Storage.remote?
        Storage.remote_delete(Storage.remote_name(name))
        return true
      end
      p = Storage.named_path(name)
      File.delete(p) if File.exist?(p)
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

    # Which image tool to run: FACET_IMAGE_PROCESSOR (vips | magick |
    # convert | sips), else the first found on PATH.
    #: () -> String
    def self.processor
      p = $facet_image_processor
      return p unless p.empty?
      want = ENV["FACET_IMAGE_PROCESSOR"].to_s
      cands = want.empty? ? %w[vipsthumbnail magick convert sips] : [want == "vips" ? "vipsthumbnail" : want]
      found = "none"
      cands.each do |c|
        exe = Storage.which(c)
        unless exe.empty?
          found = exe
          break
        end
      end
      $facet_image_processor = found
      found
    end

    #: (String) -> String
    def self.which(cmd)
      return (File.executable?(cmd) ? cmd : "") if cmd.include?("/")
      ENV["PATH"].to_s.split(":").each do |dir|
        f = File.join(dir, cmd)
        return f if File.executable?(f) && !File.directory?(f)
      end
      ""
    end

    # Makes the variant file if it is not there yet; answers its path (or
    # nil if no image tool is available or the tool failed).
    #: (Facet::Blob, String) -> String?
    def self.process_variant(blob, spec)
      out = Storage.variant_path(blob, spec)
      return out if File.exist?(out)
      # Absolute paths: vipsthumbnail reads a relative -o against the input's directory.
      src = File.expand_path(blob.path)
      return nil unless File.exist?(src)
      m = spec.match(/resize=(\d+)x(\d+)/)
      return nil if m.nil?
      w = m[1].to_s.to_i
      h = m[2].to_s.to_i
      Storage.mkdir_p(File.dirname(out))
      tmp = File.expand_path(File.dirname(out) + "/tmp-" + SecureRandom.hex(6) + File.extname(out))
      tool = Storage.processor
      base = File.basename(tool)
      ok = false
      if base == "vipsthumbnail"
        ok = system(tool, src, "--size", "#{w}x#{h}>", "-o", tmp, out: File::NULL, err: File::NULL)
      elsif base == "magick" || base == "convert"
        ok = system(tool, src, "-auto-orient", "-resize", "#{w}x#{h}>", tmp, out: File::NULL, err: File::NULL)
      elsif base == "sips"
        ok = Storage.sips_resize(tool, src, tmp, w, h)
      end
      if ok && File.exist?(tmp)
        File.rename(tmp, out)
        out
      else
        File.delete(tmp) if File.exist?(tmp)
        nil
      end
    end

    # sips fits to one maximum dimension (-Z), so a box like 200x100 is
    # worked out from the image's size; it never enlarges.
    #: (String, String, String, Integer, Integer) -> bool
    def self.sips_resize(tool, src, dst, w, h)
      probe = dst + ".dims"
      system(tool, "-g", "pixelWidth", "-g", "pixelHeight", src, out: probe, err: File::NULL)
      text = File.exist?(probe) ? File.read(probe) : ""
      File.delete(probe) if File.exist?(probe)
      pw = text[/pixelWidth:\s*(\d+)/, 1].to_i
      ph = text[/pixelHeight:\s*(\d+)/, 1].to_i
      return false if pw <= 0 || ph <= 0
      scale = [w.to_f / pw, h.to_f / ph, 1.0].min
      nw = (pw * scale).round
      nh = (ph * scale).round
      nw = 1 if nw < 1
      nh = 1 if nh < 1
      fmt = case File.extname(dst).downcase
            when ".jpg" then "jpeg"
            when ".gif" then "gif"
            when ".webp" then "webp"
            else "png"
            end
      system(tool, "-s", "format", fmt, "-z", nh.to_s, nw.to_s, src, "--out", dst, out: File::NULL, err: File::NULL)
    end

    #: () -> String
    def self.now_s
      Time.now.utc.strftime("%Y-%m-%d %H:%M:%S")
    end
  end

  $facet_image_processor = ""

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
      Storage.remote? ? Storage.local_copy(@key) : Storage.path_for(@key)
    end

    def download
      return Storage.remote_get(@key).to_s if Storage.remote?
      File.binread(path)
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
      if Storage.remote?
        Storage.remote_delete(@key)
        cached = "#{Storage.root}/cache/#{@key[0, 2]}/#{@key[2, 2]}/#{@key}"
        File.delete(cached) if File.exist?(cached)
      else
        p = path
        File.delete(p) if File.exist?(p)
      end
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
    def attach(file = nil, data: nil, filename: nil, content_type: nil)
      b = if file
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
    def attach(file = nil, data: nil, filename: nil, content_type: nil)
      b = if file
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
      if spec.empty? && Storage.remote?
        # the bytes come straight from the bucket: a presigned URL for the
        # rest of this URL's lifetime (at least a minute)
        disp = Facet.inline_safe_type?(blob.content_type) ? disposition : "attachment"
        url = Storage.remote_url(blob.key, [exp - now, 60].max, Storage.content_disposition(disp, blob.filename), blob.content_type)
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
          r.body = "This file cannot be transformed (no image processor, or not an image).\n"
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
