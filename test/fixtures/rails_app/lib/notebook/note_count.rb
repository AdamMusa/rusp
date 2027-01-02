# Autoloaded from lib/ (config.autoload_lib): nothing requires it.
module Notebook
  module NoteCount
    def self.label(n)
      n == 1 ? "1 note" : "#{n} notes"
    end
  end
end
