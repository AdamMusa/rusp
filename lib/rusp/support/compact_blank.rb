# compact_blank: the elements (values) that are not blank? left. Loaded
# only for an app (or a gem) that calls it (cli/rusp.rb).
require_relative "core_ext"

class Array
  def compact_blank; reject { |x| x.respond_to?(:blank?) ? x.blank? : x.nil? }; end
end

class Hash
  def compact_blank; reject { |_k, v| v.respond_to?(:blank?) ? v.blank? : v.nil? }; end
end

class Array
  def compact_blank!; reject! { |x| x.respond_to?(:blank?) ? x.blank? : x.nil? }; self; end
end

class Hash
  def compact_blank!; reject! { |_k, v| v.respond_to?(:blank?) ? v.blank? : v.nil? }; self; end
end
