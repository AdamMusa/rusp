# The GCS storage service: Facet::GCS as a Facet::StorageService, registered
# as "gcs" (Facet.storage_service :gcs). Split from gcs.rb so the client
# loads without the storage layer (unit tests, direct use).
module Facet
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

      #: (String, Integer, String, String) -> String
      def put_url(key, expires_in, content_type, checksum_b64)
        GCS.signed_put_url(key, expires_in, content_type)
      end

      #: (String, String) -> Hash[String, String]
      def put_headers(content_type, checksum_b64)
        GCS.put_headers(content_type)
      end

      #: () -> String
      def name
        "gcs"
      end
    end
  end

  Facet.register_storage_service("gcs", GCS::Service.new)
end
