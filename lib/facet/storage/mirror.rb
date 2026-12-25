# The mirror service (Active Storage's MirrorService): writes go to every
# service, reads come from the primary. For moving between providers
# without downtime, or keeping a second copy elsewhere.
#
#   # config/app.rb
#   Facet.storage_service :mirror, primary: :disk, mirrors: [:s3, :gcs]
#
# * put / delete: the primary first, then each mirror, in the calling
#   worker (a failure raises after the primary was written: the caller
#   sees it). Server-side uploads (attach, Facet::Storage.put) go this way.
# * get / exists? / url / local files / variants: the primary only.
# * Direct uploads go to the primary (the browser PUTs there); the copy
#   to the mirrors is made from the job runner (Facet::StorageMirrorJob,
#   queue "storage", retried with backoff), as Active Storage's
#   mirror_later does.
# * Facet::StorageMirror.sync(key) copies one blob from the primary to the
#   mirrors that lack it (e.g. a backfill job over existing blobs).
#
# The services named must be compiled in (each named in config/app.rb, so
# `facet build` loads their integrations); "disk" always is.
# FACET_STORAGE_SERVICE=mirror selects it at run time like any service, and
# FACET_STORAGE_PRIMARY / FACET_STORAGE_MIRRORS (comma-separated) override
# primary: and mirrors:.
require_relative "storage"

module Facet
  class MirrorService < StorageService
    # FACET_STORAGE_PRIMARY, else primary: in config/app.rb.
    #: () -> String
    def primary_name
      n = ENV["FACET_STORAGE_PRIMARY"].to_s
      n = $facet_storage_primary.to_s if n.empty?
      raise Error, "Facet.storage_service :mirror needs primary: (or FACET_STORAGE_PRIMARY)" if n.empty?
      n
    end

    #: () -> Facet::StorageService
    def primary
      Storage.service_named(primary_name)
    end

    # FACET_STORAGE_MIRRORS (comma-separated), else mirrors: in config/app.rb.
    #: () -> Array[Facet::StorageService]
    def mirrors
      out = [primary]
      out.clear
      env = ENV["FACET_STORAGE_MIRRORS"].to_s
      names = env.empty? ? STORAGE_MIRRORS : env.split(",").map(&:strip).reject(&:empty?)
      p = primary_name
      names.each { |m| out << Storage.service_named(m) unless m == p || m == "mirror" }
      out
    end

    #: (String, String, String) -> void
    def put(key, bytes, content_type)
      primary.put(key, bytes, content_type)
      mirrors.each { |m| m.put(key, bytes, content_type) }
      nil
    end

    #: (String) -> String?
    def get(key)
      primary.get(key)
    end

    #: (String) -> bool
    def exists?(key)
      primary.exists?(key)
    end

    #: (String) -> void
    def delete(key)
      primary.delete(key)
      mirrors.each { |m| m.delete(key) }
      nil
    end

    #: (String, Integer, String, String) -> String
    def url(key, expires_in, disposition, content_type)
      primary.url(key, expires_in, disposition, content_type)
    end

    #: (String, Integer, String, String) -> String
    def put_url(key, expires_in, content_type, checksum_b64)
      primary.put_url(key, expires_in, content_type, checksum_b64)
    end

    #: (String, String) -> Hash[String, String]
    def put_headers(content_type, checksum_b64)
      primary.put_headers(content_type, checksum_b64)
    end

    #: () -> bool
    def verifies_sha256?
      primary.verifies_sha256?
    end

    #: () -> bool
    def local?
      primary.local?
    end

    #: (String) -> String
    def local_path(key)
      primary.local_path(key)
    end

    #: () -> String
    def name
      "mirror"
    end
  end

  Facet.register_storage_service("mirror", MirrorService.new)

  module StorageMirror
    # Copies a blob from the primary to every mirror that lacks it; answers
    # how many copies were made.
    #: (String) -> Integer
    def self.sync(key)
      svc = Storage.service
      return 0 unless svc.is_a?(MirrorService)
      bytes = nil
      n = 0
      svc.mirrors.each do |m|
        next if m.exists?(key)
        bytes = svc.primary.get(key) if bytes.nil?
        raise Error, "mirror: #{key} is not on the primary" if bytes.nil?
        m.put(key, bytes.to_s, "application/octet-stream")
        n += 1
      end
      n
    end

    #: (String) -> void
    def self.later(key)
      Jobs.push("Facet::StorageMirrorJob", { "key" => key }, Time.now.to_i, "storage", 0, 0)
      nil
    end
  end

  class StorageMirrorJob < Job
    queue_as :storage
    retry_on attempts: 8, wait: :exponentially_longer

    def perform(args)
      StorageMirror.sync(args["key"].to_s)
    end
  end

  module Storage
    # A direct upload to the app: the primary now, the mirrors from the job runner.
    #: (String, String, String) -> void
    def self.direct_upload_put(key, bytes, content_type)
      svc = Storage.service
      if svc.is_a?(MirrorService)
        svc.primary.put(key, bytes, content_type)
        StorageMirror.later(key)
      else
        svc.put(key, bytes, content_type)
      end
    end

    # A blob attached by signed id (a direct upload to a bucket): mirrored later.
    #: (String) -> void
    def self.after_direct_attach(key)
      StorageMirror.later(key) if Storage.service.is_a?(MirrorService)
    end
  end
end
