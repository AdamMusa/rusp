# The S3 storage service: Rusp::S3 as a Rusp::StorageService, registered
# as "s3" (Rusp.storage_service :s3). Split from s3.rb so the client
# loads without the storage layer (unit tests, direct use).
module Rusp
  module S3
    # The storage service registered as "s3" (Rusp::StorageService).
    class Service < StorageService
      #: (String, String, String) -> void
      def put(key, bytes, content_type)
        S3.put(key, bytes, content_type)
        nil
      end

      #: (String) -> String?
      def get(key)
        S3.get(key)
      end

      #: (String) -> bool
      def exists?(key)
        S3.head?(key)
      end

      #: (String) -> void
      def delete(key)
        S3.delete(key)
        nil
      end

      #: (String, Integer, String, String) -> String
      def url(key, expires_in, disposition, content_type)
        S3.presigned_url(key, expires_in, disposition: disposition, content_type: content_type)
      end

      # (signed over the length too: S3 refuses a body of another size)
      #: (String, Integer, String, String, Integer) -> String
      def put_url(key, expires_in, content_type, checksum_b64, byte_size)
        S3.presigned_put_url(key, expires_in, content_type, checksum_b64, byte_size)
      end

      # The signature covers the content type and S3's SHA-256 checksum header.
      #: (String, String, Integer) -> Hash[String, String]
      def put_headers(content_type, checksum_b64, byte_size)
        h = Params.table
        h["Content-Type"] = content_type
        h["x-amz-checksum-sha256"] = checksum_b64
        h
      end

      #: () -> bool
      def verifies_sha256?
        true
      end

      #: () -> String
      def name
        "s3"
      end
    end
  end

  Rusp.register_storage_service("s3", S3::Service.new)
end
