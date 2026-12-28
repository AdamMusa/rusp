# The OpenSSL names a gem uses that Rusp implements itself
# (lib/rusp/crypto): a gem whose `require "openssl"` asks for no more is
# given this file instead of Spinel's openssl package (cli/lowering.rb,
# lower_openssl).
module OpenSSL
  module Random
    #: (Integer) -> String
    def self.random_bytes(n)
      Rusp::SecureRandom.random_bytes(n)
    end
  end
end
