module Mixnames
  class Prop
    def initialize(path, include_private = false)
      @paths = []
      prepend(path)
      @private = include_private
    end

    def prepend(path)
      @paths << "prepend:#{path}"
    end

    def paths
      @paths
    end

    def <=>(other)
      paths.size <=> other.paths.size
    end

    def self.included_names
      %w[a b]
    end
  end
end
