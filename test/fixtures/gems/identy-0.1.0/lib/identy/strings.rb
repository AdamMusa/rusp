module Identy
  SEEN = %w[a b].to_h { |s| [s, 1] }.compare_by_identity

  def self.seen(k)
    SEEN[k]
  end
end
