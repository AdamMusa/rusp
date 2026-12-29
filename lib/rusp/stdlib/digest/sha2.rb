# `require "digest/sha2"`: Digest::SHA256, SHA384 and SHA512 are part of
# Rusp's Digest (lib/rusp/crypto/digest.rb); this adds CRuby's
# Digest::SHA2, one object over the three:
#
#   Digest::SHA2.new(512).hexdigest("abc")
require_relative "../digest"

module Rusp
  module Digest
    class SHA2 < Class
      def initialize(bitlen = 256)
        @sha2 = case bitlen
                when 256 then SHA256.new
                when 384 then SHA384.new
                when 512 then SHA512.new
                else raise ArgumentError, "unsupported bit length: #{bitlen.inspect}"
                end
        @bitlen = bitlen
      end

      def update(data)
        @sha2.update(data)
        self
      end

      def <<(data)
        update(data)
      end

      def reset
        @sha2.reset
        self
      end

      def block_length
        @sha2.block_length
      end

      def digest_length
        @sha2.digest_length
      end

      def initialize_copy(other)
        super
        @sha2 = @sha2.clone
      end

      def inspect
        "#<#{self.class.name}:#{@bitlen} #{hexdigest}>"
      end

      private

      def finish
        @sha2.digest
      end
    end
  end
end
