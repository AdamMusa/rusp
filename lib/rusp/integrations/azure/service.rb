# The Azure storage service: Rusp::Azure as a Rusp::StorageService, registered
# as "azure" (Rusp.storage_service :azure). Split from azure.rb so the client
# loads without the storage layer (unit tests, direct use).
module Rusp
  module Azure
    # The storage service registered as "azure".
    class Service < StorageService
      #: (String, String, String) -> void
      def put(key, bytes, content_type)
        Azure.put(key, bytes, content_type)
        nil
      end

      #: (String) -> String?
      def get(key)
        Azure.get(key)
      end

      #: (String) -> bool
      def exists?(key)
        Azure.head?(key)
      end

      #: (String) -> void
      def delete(key)
        Azure.delete(key)
        nil
      end

      #: (String, Integer, String, String) -> String
      def url(key, expires_in, disposition, content_type)
        Azure.sas_url(key, expires_in, permissions: "r", disposition: disposition, content_type: content_type)
      end

      # (a SAS cannot bind the length: the declared byte_size is not enforced)
      #: (String, Integer, String, String, Integer) -> String
      def put_url(key, expires_in, content_type, checksum_b64, byte_size)
        Azure.sas_put_url(key, expires_in)
      end

      #: (String, String, Integer) -> Hash[String, String]
      def put_headers(content_type, checksum_b64, byte_size)
        Azure.put_headers(content_type)
      end

      #: () -> String
      def name
        "azure"
      end
    end
  end

  Rusp.register_storage_service("azure", Azure::Service.new)
end
