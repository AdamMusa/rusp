# The GCS storage service: Rusp::GCS as a Rusp::StorageService, registered
# as "gcs" (Rusp.storage_service :gcs). Split from gcs.rb so the client
# loads without the storage layer (unit tests, direct use).
module Rusp
  module GCS
    # The storage service registered as "gcs".
    class Service < StorageService
      #: (String, String, String) -> void
      def put(key, bytes, content_type)
        GCS.put(key, bytes, content_type)
        nil
      end

      #: (String) -> String?
      def get(key)
        GCS.get(key)
      end

      #: (String) -> bool
      def exists?(key)
        GCS.head?(key)
      end

      #: (String) -> void
      def delete(key)
        GCS.delete(key)
        nil
      end

      #: (String, Integer, String, String) -> String
      def url(key, expires_in, disposition, content_type)
        GCS.signed_url(key, expires_in, disposition: disposition, content_type: content_type)
      end

      # (the declared byte_size is signed as x-goog-content-length-range)
      #: (String, Integer, String, String, Integer) -> String
      def put_url(key, expires_in, content_type, checksum_b64, byte_size)
        GCS.signed_put_url(key, expires_in, content_type, byte_size)
      end

      #: (String, String, Integer) -> Hash[String, String]
      def put_headers(content_type, checksum_b64, byte_size)
        GCS.put_headers(content_type, byte_size)
      end

      #: () -> String
      def name
        "gcs"
      end
    end
  end

  Rusp.register_storage_service("gcs", GCS::Service.new)
end
