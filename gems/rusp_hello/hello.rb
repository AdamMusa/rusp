# rusp_hello: the example first-party gem. Its integration.rusp loads
# version.rb, then this file, after the core library it needs
# (crypto/digest): no require here, as in every integration.
module Rusp
  module Hello
    # Rusp::Hello.greeting("Ada") -> "Hello, Ada! (rusp_hello 0.1.0, 6f1b...)"
    def self.greeting(name)
      "Hello, #{name}! (rusp_hello #{VERSION}, #{Rusp::Digest::SHA256.hexdigest(name)[0, 8]})"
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
