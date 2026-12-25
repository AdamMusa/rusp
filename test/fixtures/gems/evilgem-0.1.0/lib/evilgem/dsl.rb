module Evilgem
  class Config
    def method_missing(name, *args)
      @values ||= {}
      @values[name] = args.first
    end

    def respond_to_missing?(name, include_private = false)
      true
    end
  end
end
