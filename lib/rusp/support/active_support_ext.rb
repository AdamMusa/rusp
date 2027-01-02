# The collection and string conveniences an app's code calls,
# as plain reopened core classes, loaded by `rusp build` only when the
# app's code names one of them (gen_uses_as_ext?): each added method widens
# the calls of its name on every Array, Hash or String of the program, so
# an app that uses none of them is built without them.
#
#   %w[a b c].to_sentence                 # "a, b, and c"
#   posts.index_by(&:id), ids.index_with { |id| ... }, list.many?
#   list.excluding(x) / without, including, second, third, exclude?
#   hash.symbolize_keys, stringify_keys, deep_symbolize_keys, deep_stringify_keys,
#   deep_merge, deep_dup, to_query, with_indifferent_access (String keys)
#   "post_title".humanize / titleize, "Hello World!".parameterize,
#   "post".pluralize, "posts".singularize, "AdminUser".underscore,
#   "admin_user".camelize / dasherize, "Admin::User".demodulize,
#   "posts".classify, "Post".tableize, "a b c".truncate_words(2)
#   1.in?([1, 2]), "x".presence_in(%w[x y])
require_relative "core_ext"

class Array
  def to_sentence(words_connector: ", ", two_words_connector: " and ", last_word_connector: ", and ", locale: nil)
    case size
    when 0 then ""
    when 1 then self[0].to_s
    when 2 then "#{self[0]}#{two_words_connector}#{self[1]}"
    else "#{self[0, size - 1].map(&:to_s).join(words_connector)}#{last_word_connector}#{self[-1]}"
    end
  end

  def index_by
    out = {}
    each { |x| out[yield(x)] = x }
    out
  end

  def index_with(default = nil)
    out = {}
    each { |x| out[x] = block_given? ? yield(x) : default }
    out
  end

  def many?
    return count { |x| yield(x) } > 1 if block_given?
    size > 1
  end

  def excluding(*others)
    drop = others.flatten
    reject { |x| drop.include?(x) }
  end

  def without(*others)
    excluding(*others)
  end

  def including(*others)
    self + others.flatten
  end

  def second; self[1]; end
  def third; self[2]; end
  def exclude?(x); !include?(x); end

  def in_groups_of(n, fill_with = nil)
    groups = each_slice(n).to_a
    if fill_with != false && !groups.empty? && groups.last.size < n
      groups.last.concat([fill_with] * (n - groups.last.size))
    end
    groups
  end

  def extract_options!
    last.is_a?(Hash) ? pop : {}
  end
end

class Hash
  # A String key as the program's Symbol of that name (the table `rusp
  # build` writes, String#rusp_to_sym); a name the program never spells
  # stays a String.
  def self.rusp_symbol_key(k)
    return k unless k.is_a?(String)
    k.rusp_to_sym
  rescue ArgumentError
    k
  end

  def symbolize_keys
    out = {}
    each { |k, v| out[Hash.rusp_symbol_key(k)] = v }
    out
  end

  def stringify_keys
    out = {}
    each { |k, v| out[k.to_s] = v }
    out
  end

  def deep_symbolize_keys
    out = {}
    each { |k, v| out[Hash.rusp_symbol_key(k)] = v.is_a?(Hash) ? v.deep_symbolize_keys : v }
    out
  end

  def deep_stringify_keys
    out = {}
    each { |k, v| out[k.to_s] = v.is_a?(Hash) ? v.deep_stringify_keys : v }
    out
  end

  def deep_merge(other)
    out = dup
    other.each { |k, v| out[k] = out[k].is_a?(Hash) && v.is_a?(Hash) ? out[k].deep_merge(v) : v }
    out
  end

  def deep_dup
    out = {}
    each { |k, v| out[k] = v.is_a?(Hash) ? v.deep_dup : (v.is_a?(Array) ? v.map { |x| x.is_a?(Hash) ? x.deep_dup : x } : v) }
    out
  end

  # (String keys: a Hash whose keys a request or JSON gave)
  def with_indifferent_access
    stringify_keys
  end

  def exclude?(k); !key?(k); end

  def to_query(namespace = nil)
    map do |k, v|
      key = namespace.nil? ? k.to_s : "#{namespace}[#{k}]"
      v.is_a?(Hash) ? v.to_query(key) : Rusp::Params.escape(key) + "=" + Rusp::Params.escape(v.to_s)
    end.join("&")
  end
end

class String
  def humanize
    Rusp::Record.humanize(self)
  end

  def titleize
    Rusp::Record.humanize(Rusp::Record.underscore(self)).split(" ").map(&:capitalize).join(" ")
  end

  def parameterize(separator: "-", preserve_case: false)
    s = preserve_case ? self : downcase
    s = s.gsub(/[^a-zA-Z0-9\-_]+/, separator)
    two = separator + separator
    s = s.gsub(two, separator) while !separator.empty? && s.include?(two)
    s.delete_prefix(separator).delete_suffix(separator)
  end

  def pluralize(count = nil)
    return self if count == 1
    Rusp::Inflect.pluralize(self)
  end

  def singularize
    Rusp::Inflect.singularize(self)
  end

  def underscore
    Rusp::Record.underscore(self)
  end

  def camelize(first = :upper)
    c = Rusp::Inflect.camelize(self)
    first == :lower ? c[0].to_s.downcase + c[1..].to_s : c
  end

  def dasherize; tr("_", "-"); end
  def demodulize; split("::").last.to_s; end
  def classify; Rusp::Inflect.camelize(Rusp::Inflect.singularize(self)); end
  def tableize; Rusp::Inflect.pluralize(Rusp::Record.underscore(self)); end
  def exclude?(s); !include?(s); end
  def starts_with?(s); start_with?(s); end
  def ends_with?(s); end_with?(s); end

  def truncate_words(n, omission: "...")
    words = split
    words.size <= n ? self : words[0, n].join(" ") + omission
  end
end

class Object
  def in?(collection)
    collection.include?(self)
  end

  def presence_in(collection)
    collection.include?(self) ? self : nil
  end
end
