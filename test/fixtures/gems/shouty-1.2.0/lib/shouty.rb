require "tinydep"
require "shouty/version"

# Shouty.shout("hi") -> "HI!"
module Shouty
  def self.shout(s)
    Tinydep.bang(s.upcase)
  end

  def self.whisper(s)
    s.downcase + "..."
  end
end
