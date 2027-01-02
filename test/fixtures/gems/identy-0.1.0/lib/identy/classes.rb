module Identy
  PLAIN = [String, Integer, NilClass]
          .to_h { |c| [c, true] }.compare_by_identity.freeze

  def self.plain?(v)
    PLAIN[v.class] ? true : false
  end
end
