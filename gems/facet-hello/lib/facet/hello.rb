# facet-hello: the example first-party gem (gem "facet-hello" in an app's
# Gemfile). A first-party gem may use Facet's lib: `require "facet/..."`
# resolves to the files the app already loads (facet build adds Facet's
# lib/ to Spinel's -I roots when the Gemfile names a first-party gem).
require "facet/crypto/digest"
require "facet/hello/version"

module Facet
  module Hello
    # Facet::Hello.greeting("Ada") -> "Hello, Ada! (facet-hello 0.1.0, 6f1b...)"
    def self.greeting(name)
      "Hello, #{name}! (facet-hello #{VERSION}, #{Facet::Digest::SHA256.hexdigest(name)[0, 8]})"
    end

    # A class with instance methods, so the gem has something per-request
    # telemetry can time (docs/telemetry-and-dashboard.md).
    class Greeter
      def initialize(punct)
        @punct = punct
      end

      def greet(name)
        "Hello, " + name + @punct
      end
    end
  end
end
