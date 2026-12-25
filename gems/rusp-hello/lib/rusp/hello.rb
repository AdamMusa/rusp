# rusp-hello: the example first-party gem (gem "rusp-hello" in an app's
# Gemfile). A first-party gem may use Rusp's lib: `require "rusp/..."`
# resolves to the files the app already loads (rusp build adds Rusp's
# lib/ to Spinel's -I roots when the Gemfile names a first-party gem).
require "rusp/crypto/digest"
require "rusp/hello/version"

module Rusp
  module Hello
    # Rusp::Hello.greeting("Ada") -> "Hello, Ada! (rusp-hello 0.1.0, 6f1b...)"
    def self.greeting(name)
      "Hello, #{name}! (rusp-hello #{VERSION}, #{Rusp::Digest::SHA256.hexdigest(name)[0, 8]})"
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
