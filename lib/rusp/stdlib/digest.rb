# `require "digest"`: Rusp's Digest (lib/rusp/crypto/digest.rb) with the
# rest of CRuby's digest API: Digest::SHA256.new and the other classes'
# instances (update, <<, digest, hexdigest, base64digest, file, reset),
# Digest::Class.file, Digest.hexencode. This directory is ahead of
# Spinel's packages on the build's feature path (cli/rusp.rb,
# stdlib_root), so the program has one Digest.
require_relative "../crypto/digest"

module Rusp
  module Digest
    # Digest.hexencode: a String's bytes as lowercase hex, two digits a
    # byte (CRuby's module function).
    #: (String) -> String
    def self.hexencode(bin)
      Digest.hex(bin)
    end

    # The methods a digest object has over its update, reset and finish
    # (CRuby's Digest::Instance mixin).
    module Instance
      def update(_data)
        raise RuntimeError, "#{self.class} does not implement update()"
      end

      def <<(data)
        update(data)
      end

      def reset
        raise RuntimeError, "#{self.class} does not implement reset()"
      end

      def block_length
        raise RuntimeError, "#{self.class} does not implement block_length()"
      end

      # With a String: its digest, the object reset before and after.
      # Without: the digest of what was given so far (the object keeps it).
      def digest(data = nil)
        return dup.digest! if data.nil? # (a copy: this object keeps its state)
        reset
        update(data)
        value = finish
        reset
        value
      end

      def digest!
        value = finish
        reset
        value
      end

      def hexdigest(data = nil)
        Digest.hex(digest(data))
      end

      def hexdigest!
        Digest.hex(digest!)
      end

      def base64digest(data = nil)
        Base64.strict_encode64(digest(data))
      end

      def base64digest!
        Base64.strict_encode64(digest!)
      end

      def digest_length
        digest.bytesize
      end

      def length
        digest_length
      end

      def size
        digest_length
      end

      # A fresh object of the same kind.
      def new
        clone.reset
      end

      # Feeds the file's bytes in 16 KB reads.
      def file(name)
        File.open(name.to_s, "rb") do |f|
          while (chunk = f.read(16_384))
            update(chunk)
          end
        end
        self
      end

      def to_s
        hexdigest
      end

      def inspect
        "#<#{self.class.name}: #{hexdigest}>"
      end

      def ==(other)
        return hexdigest == other.hexdigest if other.is_a?(Instance)
        other.is_a?(String) && hexdigest == other
      end

      private

      def finish
        raise RuntimeError, "#{self.class} does not implement finish()"
      end
    end

    # The base of digest classes written in Ruby (CRuby's Digest::Class):
    # the class methods over an instance's.
    class Class
      include Instance

      def self.digest(data, *args)
        new(*args).digest(data)
      end

      def self.hexdigest(data, *args)
        Digest.hex(digest(data, *args))
      end

      def self.base64digest(data, *args)
        Base64.strict_encode64(digest(data, *args))
      end

      def self.file(name, *args)
        new(*args).file(name)
      end
    end

    # The built-in digests (CRuby's Digest::Base): the running state is a
    # binary String the C above answers anew on each update, so a dup
    # keeps its own at no cost.
    class Base < Class
      def initialize
        raise NotImplementedError, "#{self.class} is an abstract class" if rusp_alg == 0
        @state = "".b
      end

      def update(data)
        s = data.to_str
        @state = Digest.rusp_digest_update_bin(rusp_alg, @state, @state.bytesize, s, s.bytesize).b
        self
      end

      def <<(data)
        update(data)
      end

      def reset
        @state = "".b
        self
      end

      def digest(data = nil)
        return finish if data.nil?
        @state = "".b
        Digest.raw(rusp_alg, data.to_str, 0)
      end

      def digest_length
        a = rusp_alg
        a == 1 ? 20 : a == 2 ? 32 : a == 3 ? 48 : a == 4 ? 64 : 16
      end

      def block_length
        a = rusp_alg
        a == 3 || a == 4 ? 128 : 64
      end

      private

      # rusp_digest's algorithm number (0: none, an abstract class).
      def rusp_alg
        0
      end

      def finish
        Digest.rusp_digest_final_bin(rusp_alg, @state, @state.bytesize).b
      end
    end

    class SHA1 < Base
      private

      def rusp_alg = 1
    end

    class SHA256 < Base
      private

      def rusp_alg = 2
    end

    class SHA384 < Base
      private

      def rusp_alg = 3
    end

    class SHA512 < Base
      private

      def rusp_alg = 4
    end

    class MD5 < Base
      private

      def rusp_alg = 5
    end
  end
end
