# ActiveRecord::Base.while_preventing_writes { ... } in an app without a
# database (a single-file app whose gem calls it): there is no write to
# prevent, so the block just runs. An app with a database gets the real
# check (lib/rusp/record/prevent_writes.rb) instead. Loaded only then (cli/gems.rb).
module Rusp
  class Record
    def self.while_preventing_writes(enabled = true)
      yield
    end

    def self.preventing_writes?
      false
    end
  end
end

module ActiveRecord
  Base = Rusp::Record unless const_defined?(:Base)
end
